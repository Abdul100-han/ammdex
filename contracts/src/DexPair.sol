// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {AmmMath} from "./AmmMath.sol";

/// @title DexPair
/// @notice Constant-product (`x * y = k`) liquidity pool for one pair of ERC20 tokens, with a
///         0.30% swap fee that accrues to liquidity providers. The pool's LP shares are this
///         contract's own ERC20 token.
/// @dev Low-level contract in the style of Uniswap V2: callers (usually a router) must transfer
///      tokens to the pair *before* calling `mint`, `burn` or `swap` in the same transaction. The
///      pair measures what it received by comparing its token balances with its stored reserves.
///      Calling these functions directly from an EOA in a separate transaction lets anyone
///      front-run and take the deposited tokens; always go through a contract.
///
///      Design choices:
///      - `factory` is immutable (the deployer). `token0`/`token1` are set once through
///        `initialize` rather than being `immutable`, because immutables can only be assigned in
///        the constructor; keeping the constructor argument-free gives every pair the same
///        init code, so a factory can deploy pairs at deterministic CREATE2 addresses.
///      - `MINIMUM_LIQUIDITY` is minted to `DEAD_ADDRESS` (0x…dEaD), not `address(0)`:
///        OpenZeppelin v5 `ERC20._mint` reverts with `ERC20InvalidReceiver(address(0))`. No key is
///        known for 0x…dEaD, so the shares are locked for good and still count toward
///        `totalSupply`, which is what stops the first depositor from inflating the share price.
///      - Reserves are `uint112` so that `reserve0`, `reserve1` and `blockTimestampLast` fit in a
///        single storage slot; any balance above `type(uint112).max` reverts with `Overflow`.
///      - Tokens are moved with `SafeERC20`, so tokens that return no boolean also work.
///        Fee-on-transfer tokens work with `swap` because amounts are read from balances.
///        Rebasing tokens are not supported.
contract DexPair is ERC20, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ---------------------------------------------------------------------
    // Constants
    // ---------------------------------------------------------------------

    /// @notice LP shares locked forever on the first deposit, so that `totalSupply` never returns
    ///         to zero and the price of one share cannot be inflated by the first depositor.
    uint256 public constant MINIMUM_LIQUIDITY = 1000;

    /// @notice Address that receives `MINIMUM_LIQUIDITY`. Used instead of `address(0)` because
    ///         OpenZeppelin v5 ERC20 refuses to mint to the zero address.
    address public constant DEAD_ADDRESS = 0x000000000000000000000000000000000000dEaD;

    // ---------------------------------------------------------------------
    // Storage
    // ---------------------------------------------------------------------

    /// @notice The factory that deployed this pair; the only address allowed to call `initialize`.
    address public immutable factory;

    /// @notice The first token of the pair (by convention, the lower address).
    address public token0;

    /// @notice The second token of the pair (by convention, the higher address).
    address public token1;

    /// @dev Reserve of `token0` as of the last `_update`. Packed with `reserve1` and
    ///      `blockTimestampLast` into one slot.
    uint112 private reserve0;

    /// @dev Reserve of `token1` as of the last `_update`.
    uint112 private reserve1;

    /// @dev `block.timestamp` of the last `_update`, truncated to 32 bits.
    uint32 private blockTimestampLast;

    // ---------------------------------------------------------------------
    // Events
    // ---------------------------------------------------------------------

    /// @notice Emitted when liquidity is added.
    /// @param sender The caller of `mint` (usually a router).
    /// @param amount0 Amount of `token0` deposited.
    /// @param amount1 Amount of `token1` deposited.
    /// @param to The recipient of the LP shares.
    /// @param liquidity The number of LP shares minted to `to`.
    event Mint(address indexed sender, uint256 amount0, uint256 amount1, address indexed to, uint256 liquidity);

    /// @notice Emitted when liquidity is removed.
    /// @param sender The caller of `burn` (usually a router).
    /// @param amount0 Amount of `token0` returned.
    /// @param amount1 Amount of `token1` returned.
    /// @param to The recipient of the underlying tokens.
    /// @param liquidity The number of LP shares burned.
    event Burn(address indexed sender, uint256 amount0, uint256 amount1, address indexed to, uint256 liquidity);

    /// @notice Emitted on every swap.
    /// @param sender The caller of `swap` (usually a router).
    /// @param amount0In Amount of `token0` received by the pair.
    /// @param amount1In Amount of `token1` received by the pair.
    /// @param amount0Out Amount of `token0` sent to `to`.
    /// @param amount1Out Amount of `token1` sent to `to`.
    /// @param to The recipient of the output tokens.
    event Swap(
        address indexed sender,
        uint256 amount0In,
        uint256 amount1In,
        uint256 amount0Out,
        uint256 amount1Out,
        address indexed to
    );

    /// @notice Emitted whenever the stored reserves change.
    /// @param reserve0 The new reserve of `token0`.
    /// @param reserve1 The new reserve of `token1`.
    event Sync(uint112 reserve0, uint112 reserve1);

    // ---------------------------------------------------------------------
    // Errors
    // ---------------------------------------------------------------------

    /// @notice Thrown when a caller other than `factory` calls `initialize`.
    error Forbidden();

    /// @notice Thrown when `initialize` is called after the pair is already initialized.
    error AlreadyInitialized();

    /// @notice Thrown when `initialize` gets a zero address or two identical tokens.
    error InvalidTokens();

    /// @notice Thrown when `mint` is called without depositing both tokens.
    error InsufficientInputAmount();

    /// @notice Thrown when a deposit would mint zero LP shares, or too few to cover
    ///         `MINIMUM_LIQUIDITY` on the first deposit.
    error InsufficientLiquidityMinted();

    /// @notice Thrown when burning the LP shares held by the pair would return zero of either token.
    error InsufficientLiquidityBurned();

    /// @notice Thrown when `swap` is called with both output amounts equal to zero.
    error InsufficientOutputAmount();

    /// @notice Thrown when a requested output is not strictly less than its reserve.
    error InsufficientLiquidity();

    /// @notice Thrown when `swap`'s recipient is one of the pair's own tokens.
    error InvalidTo();

    /// @notice Thrown when `swap` receives no input tokens.
    error InsufficientSwapInput();

    /// @notice Thrown when a swap would break the fee-adjusted constant-product invariant.
    error InvariantViolated();

    /// @notice Thrown when a token balance does not fit in `uint112`.
    error Overflow();

    // ---------------------------------------------------------------------
    // Setup
    // ---------------------------------------------------------------------

    /// @notice Deploys an uninitialized pair and records the deployer as `factory`.
    constructor() ERC20("DEX LP Token", "DEX-LP") {
        factory = msg.sender;
    }

    /// @notice Sets the pair's two tokens. Callable once, by `factory` only.
    /// @param token0_ The first token (the factory is expected to pass the lower address).
    /// @param token1_ The second token.
    function initialize(address token0_, address token1_) external {
        if (msg.sender != factory) revert Forbidden();
        if (token0 != address(0)) revert AlreadyInitialized();
        if (token0_ == address(0) || token1_ == address(0) || token0_ == token1_) revert InvalidTokens();
        token0 = token0_;
        token1 = token1_;
    }

    // ---------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------

    /// @notice Returns the stored reserves and the timestamp of their last update.
    /// @return reserve0_ Reserve of `token0`.
    /// @return reserve1_ Reserve of `token1`.
    /// @return blockTimestampLast_ `block.timestamp` (mod 2**32) of the last reserve update.
    function getReserves() public view returns (uint112 reserve0_, uint112 reserve1_, uint32 blockTimestampLast_) {
        reserve0_ = reserve0;
        reserve1_ = reserve1;
        blockTimestampLast_ = blockTimestampLast;
    }

    // ---------------------------------------------------------------------
    // Liquidity
    // ---------------------------------------------------------------------

    /// @notice Mints LP shares for the tokens deposited into the pair since the last reserve update.
    /// @dev Transfer both tokens to the pair first, in the same transaction.
    ///      First deposit: `sqrt(amount0 * amount1) - MINIMUM_LIQUIDITY`, with `MINIMUM_LIQUIDITY`
    ///      locked at `DEAD_ADDRESS`.
    ///      Later deposits: `min(amount0 * totalSupply / reserve0, amount1 * totalSupply / reserve1)`.
    ///      Tokens deposited beyond the current ratio are not refunded; they go to all LPs.
    /// @param to The recipient of the LP shares.
    /// @return liquidity The number of LP shares minted to `to`.
    function mint(address to) external nonReentrant returns (uint256 liquidity) {
        (uint112 _reserve0, uint112 _reserve1,) = getReserves();
        (uint256 balance0, uint256 balance1) = _balances();

        uint256 amount0 = balance0 - _reserve0;
        uint256 amount1 = balance1 - _reserve1;
        if (amount0 == 0 || amount1 == 0) revert InsufficientInputAmount();

        uint256 _totalSupply = totalSupply();
        if (_totalSupply == 0) {
            // Both amounts are below 2**112 (checked in _balances), so the product fits in uint256.
            liquidity = AmmMath.sqrt(amount0 * amount1);
            if (liquidity <= MINIMUM_LIQUIDITY) revert InsufficientLiquidityMinted();
            unchecked {
                liquidity -= MINIMUM_LIQUIDITY;
            }
            _mint(DEAD_ADDRESS, MINIMUM_LIQUIDITY);
        } else {
            liquidity = AmmMath.min(
                Math.mulDiv(amount0, _totalSupply, _reserve0), Math.mulDiv(amount1, _totalSupply, _reserve1)
            );
            if (liquidity == 0) revert InsufficientLiquidityMinted();
        }

        _mint(to, liquidity);
        _update(balance0, balance1);
        emit Mint(msg.sender, amount0, amount1, to, liquidity);
    }

    /// @notice Burns all LP shares held by the pair and sends the matching share of both reserves
    ///         to `to`.
    /// @dev Transfer LP shares to the pair first, in the same transaction. Returns
    ///      `liquidity * balance / totalSupply` of each token, rounded down.
    /// @param to The recipient of the underlying tokens.
    /// @return amount0 Amount of `token0` sent to `to`.
    /// @return amount1 Amount of `token1` sent to `to`.
    function burn(address to) external nonReentrant returns (uint256 amount0, uint256 amount1) {
        address _token0 = token0;
        address _token1 = token1;
        (uint256 balance0, uint256 balance1) = _balances();
        uint256 liquidity = balanceOf(address(this));

        uint256 _totalSupply = totalSupply();
        amount0 = Math.mulDiv(liquidity, balance0, _totalSupply);
        amount1 = Math.mulDiv(liquidity, balance1, _totalSupply);
        if (amount0 == 0 || amount1 == 0) revert InsufficientLiquidityBurned();

        _burn(address(this), liquidity);
        IERC20(_token0).safeTransfer(to, amount0);
        IERC20(_token1).safeTransfer(to, amount1);

        (balance0, balance1) = _balances();
        _update(balance0, balance1);
        emit Burn(msg.sender, amount0, amount1, to, liquidity);
    }

    // ---------------------------------------------------------------------
    // Swap
    // ---------------------------------------------------------------------

    /// @notice Sends the requested output tokens to `to`, provided the pair has received enough
    ///         input to keep the fee-adjusted constant product from decreasing.
    /// @dev Transfer the input tokens to the pair first, in the same transaction (or use
    ///      `AmmMath.getAmountOut` to size the output). Outputs are sent before inputs are
    ///      measured, then the pair checks
    ///      `(balance0 * 1000 - amount0In * 3) * (balance1 * 1000 - amount1In * 3) >= reserve0 * reserve1 * 1000**2`.
    /// @param amount0Out Amount of `token0` to send to `to`.
    /// @param amount1Out Amount of `token1` to send to `to`.
    /// @param to The recipient of the output tokens; must not be `token0` or `token1`.
    function swap(uint256 amount0Out, uint256 amount1Out, address to) external nonReentrant {
        if (amount0Out == 0 && amount1Out == 0) revert InsufficientOutputAmount();
        (uint112 _reserve0, uint112 _reserve1,) = getReserves();
        if (amount0Out >= _reserve0 || amount1Out >= _reserve1) revert InsufficientLiquidity();

        {
            // Scoped to keep the stack shallow (avoids "stack too deep" without via-IR).
            address _token0 = token0;
            address _token1 = token1;
            if (to == _token0 || to == _token1) revert InvalidTo();
            if (amount0Out > 0) IERC20(_token0).safeTransfer(to, amount0Out);
            if (amount1Out > 0) IERC20(_token1).safeTransfer(to, amount1Out);
        }

        (uint256 balance0, uint256 balance1) = _balances();

        // Whatever the pair holds above (reserve - output) was paid in by the caller.
        uint256 amount0In = balance0 > _reserve0 - amount0Out ? balance0 - (_reserve0 - amount0Out) : 0;
        uint256 amount1In = balance1 > _reserve1 - amount1Out ? balance1 - (_reserve1 - amount1Out) : 0;
        if (amount0In == 0 && amount1In == 0) revert InsufficientSwapInput();

        {
            // amountIn <= balance, so no underflow. Balances are below 2**112, so each adjusted
            // balance is below 2**122 and the product is below 2**244: no overflow.
            uint256 balance0Adjusted = balance0 * AmmMath.FEE_DENOMINATOR - amount0In * AmmMath.FEE_NUMERATOR;
            uint256 balance1Adjusted = balance1 * AmmMath.FEE_DENOMINATOR - amount1In * AmmMath.FEE_NUMERATOR;
            if (
                balance0Adjusted * balance1Adjusted
                    < uint256(_reserve0) * uint256(_reserve1) * (AmmMath.FEE_DENOMINATOR ** 2)
            ) revert InvariantViolated();
        }

        _update(balance0, balance1);
        emit Swap(msg.sender, amount0In, amount1In, amount0Out, amount1Out, to);
    }

    // ---------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------

    /// @notice Sends any token balance above the stored reserves to `to`, making balances match
    ///         reserves again. Recovers tokens sent to the pair by mistake.
    /// @param to The recipient of the excess tokens.
    function skim(address to) external nonReentrant {
        address _token0 = token0;
        address _token1 = token1;
        uint256 excess0 = IERC20(_token0).balanceOf(address(this)) - reserve0;
        uint256 excess1 = IERC20(_token1).balanceOf(address(this)) - reserve1;
        if (excess0 > 0) IERC20(_token0).safeTransfer(to, excess0);
        if (excess1 > 0) IERC20(_token1).safeTransfer(to, excess1);
    }

    /// @notice Sets the stored reserves to the pair's current token balances.
    /// @dev Recovers from donations, or from a token whose balance changed outside the pair.
    function sync() external nonReentrant {
        (uint256 balance0, uint256 balance1) = _balances();
        _update(balance0, balance1);
    }

    /// @dev Reads the pair's current balance of both tokens.
    ///      Reverts with `Overflow` if either balance does not fit in `uint112`, before any
    ///      arithmetic that could otherwise overflow.
    /// @return balance0 The pair's balance of `token0`.
    /// @return balance1 The pair's balance of `token1`.
    function _balances() private view returns (uint256 balance0, uint256 balance1) {
        balance0 = IERC20(token0).balanceOf(address(this));
        balance1 = IERC20(token1).balanceOf(address(this));
        if (balance0 > type(uint112).max || balance1 > type(uint112).max) revert Overflow();
    }

    /// @dev Writes new reserves and the current block timestamp, then emits `Sync`.
    /// @param balance0 New reserve of `token0`; must fit in `uint112`.
    /// @param balance1 New reserve of `token1`; must fit in `uint112`.
    function _update(uint256 balance0, uint256 balance1) private {
        if (balance0 > type(uint112).max || balance1 > type(uint112).max) revert Overflow();
        // casting to 'uint112' is safe because both balances were bounds-checked just above
        // forge-lint: disable-next-line(unsafe-typecast)
        (uint112 r0, uint112 r1) = (uint112(balance0), uint112(balance1));
        reserve0 = r0;
        reserve1 = r1;
        // truncating to 'uint32' is intended: the timestamp wraps modulo 2**32, as in Uniswap V2
        // forge-lint: disable-next-line(unsafe-typecast)
        blockTimestampLast = uint32(block.timestamp);
        emit Sync(r0, r1);
    }
}
