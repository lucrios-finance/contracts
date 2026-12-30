// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.28;

import {IUniswapV3Pool} from "@uniswap/v3-core/contracts/interfaces/IUniswapV3Pool.sol";
import {TickMath} from "@uniswap/v3-core/contracts/libraries/TickMath.sol";
import {FullMath} from "@uniswap/v3-core/contracts/libraries/FullMath.sol";

/// The average price of a v3 pool and the math of what an amount is worth at
/// it.
///
/// A library with public functions: it is deployed separately and the executor
/// calls it by `delegatecall`. It stays out of the executor's bytecode, which
/// would exceed the 24 KB limit (EIP-170). It keeps no state.
library TwapPrice {
    /// The value of `amountIn` of `tokenIn`, in `tokenOut`, at the window's
    /// average price, without fee or price impact. This is the reference that
    /// stops a compromised operator from moving the price within a block,
    /// executing against the user and undoing it: the average price of a window
    /// does not move with one swap.
    function quoteAtTwap(address pool, uint32 window, address tokenIn, address tokenOut, uint256 amountIn)
        public
        view
        returns (uint256)
    {
        uint32[] memory secondsAgos = new uint32[](2);
        secondsAgos[0] = window;
        (int56[] memory tickCumulatives,) = IUniswapV3Pool(pool).observe(secondsAgos);

        int56 delta = tickCumulatives[1] - tickCumulatives[0];
        int56 span = int56(uint56(window));
        int24 meanTick = int24(delta / span);
        // Rounds down for negative ticks too.
        if (delta < 0 && (delta % span != 0)) meanTick--;
        return quoteAtTick(meanTick, tokenIn, tokenOut, amountIn);
    }

    /// The value of `amountIn` of `tokenIn`, in `tokenOut`, at the tick's
    /// price.
    function quoteAtTick(int24 tick, address tokenIn, address tokenOut, uint256 amountIn)
        public
        pure
        returns (uint256)
    {
        uint160 sqrtRatioX96 = TickMath.getSqrtRatioAtTick(tick);
        // sqrtRatio² is the price of token0 in token1, in Q192. Above 2^128 the
        // square overflows 256 bits, so the precision is reduced to Q128.
        if (sqrtRatioX96 <= type(uint128).max) {
            uint256 ratioX192 = uint256(sqrtRatioX96) * sqrtRatioX96;
            return tokenIn < tokenOut
                ? FullMath.mulDiv(ratioX192, amountIn, 1 << 192)
                : FullMath.mulDiv(1 << 192, amountIn, ratioX192);
        }
        uint256 ratioX128 = FullMath.mulDiv(sqrtRatioX96, sqrtRatioX96, 1 << 64);
        return tokenIn < tokenOut
            ? FullMath.mulDiv(ratioX128, amountIn, 1 << 128)
            : FullMath.mulDiv(1 << 128, amountIn, ratioX128);
    }
}
