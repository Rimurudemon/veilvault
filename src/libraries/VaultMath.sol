// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {FixedPoint96} from "@uniswap/v4-core/src/libraries/FixedPoint96.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";

/// @title VaultMath
/// @notice Small helpers for valuing a vault's tokens and its shares.
/// @dev All values are expressed in units of token1 (e.g. USDC), using the pool's current price.
library VaultMath {
    /// @notice Fixed-point scale for per-share numbers (1e18 = 1 token unit per share).
    uint256 internal constant WAD = 1e18;

    /// @notice Value of `amount0` of token0 plus `amount1` of token1, in token1 units.
    /// @dev price = (sqrtPriceX96 / 2^96)^2. Two mulDivs avoid overflowing 256 bits.
    function valueInToken1(uint256 amount0, uint256 amount1, uint160 sqrtPriceX96)
        internal
        pure
        returns (uint256)
    {
        uint256 v0 = FullMath.mulDiv(
            FullMath.mulDiv(amount0, sqrtPriceX96, FixedPoint96.Q96), sqrtPriceX96, FixedPoint96.Q96
        );
        return v0 + amount1;
    }

    /// @notice Token amounts held by `liquidity` in [sqrtPriceA, sqrtPriceB] at `sqrtPriceX96`.
    /// @param roundUp Round up (what the pool charges to add liquidity) or down (what it is worth).
    function amountsForLiquidity(
        uint160 sqrtPriceX96,
        uint160 sqrtPriceA,
        uint160 sqrtPriceB,
        uint128 liquidity,
        bool roundUp
    ) internal pure returns (uint256 amount0, uint256 amount1) {
        if (liquidity == 0) return (0, 0);
        if (sqrtPriceX96 <= sqrtPriceA) {
            amount0 = SqrtPriceMath.getAmount0Delta(sqrtPriceA, sqrtPriceB, liquidity, roundUp);
        } else if (sqrtPriceX96 < sqrtPriceB) {
            amount0 = SqrtPriceMath.getAmount0Delta(sqrtPriceX96, sqrtPriceB, liquidity, roundUp);
            amount1 = SqrtPriceMath.getAmount1Delta(sqrtPriceA, sqrtPriceX96, liquidity, roundUp);
        } else {
            amount1 = SqrtPriceMath.getAmount1Delta(sqrtPriceA, sqrtPriceB, liquidity, roundUp);
        }
    }

    /// @notice `x * WAD / shares`, or 0 when there are no shares.
    function perShare(uint256 x, uint256 shares) internal pure returns (uint256) {
        return shares == 0 ? 0 : FullMath.mulDiv(x, WAD, shares);
    }

    /// @notice Absolute difference between two ticks.
    function tickDistance(int24 a, int24 b) internal pure returns (uint256) {
        return a >= b ? uint256(int256(a) - int256(b)) : uint256(int256(b) - int256(a));
    }

    function min(uint256 a, uint256 b) internal pure returns (uint256) {
        return a < b ? a : b;
    }

    function max(uint256 a, uint256 b) internal pure returns (uint256) {
        return a > b ? a : b;
    }
}
