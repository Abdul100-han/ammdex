// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title AmmMath
/// @notice Pure math helpers for the constant-product AMM (`x * y = k`, 0.30% swap fee).
/// @dev All functions are `internal`, so they are inlined into the calling contract and need no
///      separate deployment or linking. Fee constants are shared with `DexPair` so the swap
///      invariant and the quoting helpers can never drift apart.
library AmmMath {
    /// @notice Denominator of the swap fee, in parts per thousand.
    uint256 internal constant FEE_DENOMINATOR = 1000;

    /// @notice Swap fee numerator: 3 / 1000 = 0.30%.
    uint256 internal constant FEE_NUMERATOR = 3;

    /// @notice Thrown when an input amount is zero.
    error AmmMathInsufficientInputAmount();

    /// @notice Thrown when an output amount is zero.
    error AmmMathInsufficientOutputAmount();

    /// @notice Thrown when a reserve is zero or the requested output drains a reserve.
    error AmmMathInsufficientLiquidity();

    /// @notice Integer square root, rounded down.
    /// @dev Delegates to OpenZeppelin's `Math.sqrt`.
    /// @param y The value to take the square root of.
    /// @return The largest integer `z` such that `z * z <= y`.
    function sqrt(uint256 y) internal pure returns (uint256) {
        return Math.sqrt(y);
    }

    /// @notice Returns the smaller of two values.
    /// @param a First value.
    /// @param b Second value.
    /// @return The minimum of `a` and `b`.
    function min(uint256 a, uint256 b) internal pure returns (uint256) {
        return a < b ? a : b;
    }

    /// @notice Given an amount of one asset and the pair's reserves, returns the equivalent amount
    ///         of the other asset at the current price (no fee). Useful when adding liquidity.
    /// @param amountA Amount of asset A.
    /// @param reserveA Reserve of asset A.
    /// @param reserveB Reserve of asset B.
    /// @return amountB The amount of asset B worth `amountA` at the current ratio, rounded down.
    function quote(uint256 amountA, uint256 reserveA, uint256 reserveB) internal pure returns (uint256 amountB) {
        if (amountA == 0) revert AmmMathInsufficientInputAmount();
        if (reserveA == 0 || reserveB == 0) revert AmmMathInsufficientLiquidity();
        amountB = Math.mulDiv(amountA, reserveB, reserveA);
    }

    /// @notice Maximum output amount for an exact input, after the 0.30% fee.
    /// @dev `out = in * 997 * rOut / (rIn * 1000 + in * 997)`, rounded down, which always satisfies
    ///      `DexPair`'s fee-adjusted invariant.
    /// @param amountIn Exact amount of the input asset sent to the pair.
    /// @param reserveIn Reserve of the input asset.
    /// @param reserveOut Reserve of the output asset.
    /// @return amountOut The largest output the pair will accept for `amountIn`.
    function getAmountOut(uint256 amountIn, uint256 reserveIn, uint256 reserveOut)
        internal
        pure
        returns (uint256 amountOut)
    {
        if (amountIn == 0) revert AmmMathInsufficientInputAmount();
        if (reserveIn == 0 || reserveOut == 0) revert AmmMathInsufficientLiquidity();
        uint256 amountInWithFee = amountIn * (FEE_DENOMINATOR - FEE_NUMERATOR);
        uint256 numerator = amountInWithFee * reserveOut;
        uint256 denominator = reserveIn * FEE_DENOMINATOR + amountInWithFee;
        amountOut = numerator / denominator;
    }

    /// @notice Minimum input amount needed to receive an exact output, after the 0.30% fee.
    /// @dev `in = rIn * out * 1000 / ((rOut - out) * 997) + 1`, rounded up.
    /// @param amountOut Exact amount of the output asset wanted.
    /// @param reserveIn Reserve of the input asset.
    /// @param reserveOut Reserve of the output asset.
    /// @return amountIn The smallest input the pair will accept for `amountOut`.
    function getAmountIn(uint256 amountOut, uint256 reserveIn, uint256 reserveOut)
        internal
        pure
        returns (uint256 amountIn)
    {
        if (amountOut == 0) revert AmmMathInsufficientOutputAmount();
        if (reserveIn == 0 || reserveOut == 0 || amountOut >= reserveOut) revert AmmMathInsufficientLiquidity();
        uint256 numerator = reserveIn * amountOut * FEE_DENOMINATOR;
        uint256 denominator = (reserveOut - amountOut) * (FEE_DENOMINATOR - FEE_NUMERATOR);
        amountIn = numerator / denominator + 1;
    }
}
