// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

/// @title MockERC20
/// @notice Test ERC20 token with configurable decimals and a rate-limited public faucet.
/// @dev Intended for testnets (e.g. Sepolia) only. Lets the AMM be exercised with tokens of
///      differing precision, such as a 6-decimal Mock USDC next to 18-decimal Mock WETH / Mock DAI.
///      Anyone may claim from the faucet once per `FAUCET_COOLDOWN`, up to `faucetCap()` per claim.
///      The owner may mint arbitrary amounts to seed liquidity pools.
contract MockERC20 is ERC20, Ownable {
    /// @notice Minimum time an address must wait between faucet claims.
    uint256 public constant FAUCET_COOLDOWN = 1 hours;

    /// @notice Maximum faucet claim per call, in whole tokens (scaled by `decimals()` in `faucetCap()`).
    uint256 public constant FAUCET_MAX_WHOLE_TOKENS = 10_000;

    /// @dev Number of decimals reported by `decimals()`, fixed at deployment.
    uint8 private immutable _customDecimals;

    /// @notice Timestamp of each address's most recent faucet claim (0 if never claimed).
    mapping(address account => uint256 timestamp) public lastFaucetClaim;

    /// @notice Emitted when `account` claims `amount` tokens from the faucet.
    /// @param account The address that received the tokens.
    /// @param amount The amount minted, in the token's smallest unit.
    event FaucetClaimed(address indexed account, uint256 amount);

    /// @notice Thrown when the caller claims from the faucet before their cooldown has elapsed.
    /// @param nextClaimTime The earliest timestamp at which the caller may claim again.
    error FaucetCooldownActive(uint256 nextClaimTime);

    /// @notice Thrown when a faucet claim exceeds the per-claim cap.
    /// @param requested The amount the caller asked for.
    /// @param maxAmount The maximum amount allowed per claim (`faucetCap()`).
    error FaucetAmountExceeded(uint256 requested, uint256 maxAmount);

    /// @notice Thrown when a mint or faucet claim is requested for zero tokens.
    error ZeroAmount();

    /// @notice Deploys the token and mints the initial supply to the owner.
    /// @param name The token name (e.g. "Mock USD Coin").
    /// @param symbol The token symbol (e.g. "mUSDC").
    /// @param decimals_ The number of decimals the token uses (e.g. 6 or 18).
    /// @param initialSupply The amount minted to `initialOwner`, in the token's smallest unit.
    /// @param initialOwner The address that becomes owner and receives `initialSupply`.
    constructor(
        string memory name,
        string memory symbol,
        uint8 decimals_,
        uint256 initialSupply,
        address initialOwner
    ) ERC20(name, symbol) Ownable(initialOwner) {
        _customDecimals = decimals_;
        if (initialSupply > 0) {
            _mint(initialOwner, initialSupply);
        }
    }

    /// @notice Mints up to `faucetCap()` tokens to the caller, at most once per `FAUCET_COOLDOWN`.
    /// @param amount The amount to mint, in the token's smallest unit.
    function faucet(uint256 amount) external {
        if (amount == 0) revert ZeroAmount();

        uint256 cap = faucetCap();
        if (amount > cap) revert FaucetAmountExceeded(amount, cap);

        uint256 last = lastFaucetClaim[msg.sender];
        if (last != 0 && block.timestamp < last + FAUCET_COOLDOWN) {
            revert FaucetCooldownActive(last + FAUCET_COOLDOWN);
        }

        lastFaucetClaim[msg.sender] = block.timestamp;
        _mint(msg.sender, amount);

        emit FaucetClaimed(msg.sender, amount);
    }

    /// @notice Mints `amount` tokens to `to`. Restricted to the owner.
    /// @dev Used during deployment to seed initial liquidity pools.
    /// @param to The recipient of the minted tokens.
    /// @param amount The amount to mint, in the token's smallest unit.
    function mint(address to, uint256 amount) external onlyOwner {
        if (amount == 0) revert ZeroAmount();
        _mint(to, amount);
    }

    /// @notice Returns the maximum amount claimable in a single faucet call.
    /// @return The cap, equal to `FAUCET_MAX_WHOLE_TOKENS * 10 ** decimals()`.
    function faucetCap() public view returns (uint256) {
        return FAUCET_MAX_WHOLE_TOKENS * 10 ** uint256(_customDecimals);
    }

    /// @notice Returns the number of decimals set at deployment.
    /// @return The token's decimals.
    function decimals() public view override returns (uint8) {
        return _customDecimals;
    }
}
