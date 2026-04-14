// SPDX-License-Identifier: GPL-3.0-or-later
// Adapted from Daimo's DaimoPayPricer.sol
// https://github.com/daimo-eth/sdk/tree/master/packages/contract
// Original authors: Daimo, Inc.

pragma solidity ^0.8.28;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {PriceData} from "../interfaces/IKiraPayPricer.sol";
import {TokenUtils, TokenAmount} from "./TokenUtils.sol";

/// @title SwapMath
/// @notice Pure mathematical functions for computing swap outputs based on
///         USD price feeds. All functions are stateless and overflow-safe.
library SwapMath {
    error SlippageTooHigh();
    error SellPriceZero();
    error BuyPriceZero();

    /// @notice Compute the amount of buy token that can be purchased with a
    ///         given amount of sell token, based on USD prices and slippage.
    /// @dev Formula:
    ///      buyAmount = (sellAmount / 10^sellDecimals * sellPriceUsd)
    ///                  / buyPriceUsd * 10^buyDecimals
    ///                  * (10_000 - maxSlippage) / 10_000
    ///
    ///      Simplified to minimize rounding errors:
    ///      buyAmount = (sellAmount * sellPriceUsd * (10_000 - maxSlippage) * 10^buyDecimals)
    ///                  / (buyPriceUsd * 10_000 * 10^sellDecimals)
    ///
    /// @param sellTokenPrice Price data for the token being sold
    /// @param buyTokenPrice Price data for the token being bought
    /// @param sellAmount Amount of sell token (in token's native decimals)
    /// @param maxSlippage Maximum slippage in basis points (e.g., 50 = 0.5%)
    /// @return TokenAmount struct containing the buy token and computed amount
    function computeMinSwapOutput(
        PriceData memory sellTokenPrice,
        PriceData memory buyTokenPrice,
        uint256 sellAmount,
        uint256 maxSlippage
    ) internal view returns (TokenAmount memory) {
        require(maxSlippage <= 10_000, SlippageTooHigh());
        require(sellTokenPrice.priceUsd > 0, SellPriceZero());
        require(buyTokenPrice.priceUsd > 0, BuyPriceZero());

        uint256 sellDecimals = TokenUtils.getDecimals(sellTokenPrice.token);
        uint256 buyDecimals = TokenUtils.getDecimals(buyTokenPrice.token);

        uint256 slippageFactor = 10_000 - maxSlippage;

        uint256 sellValueUsd = sellAmount * sellTokenPrice.priceUsd;
        uint256 sellValueWithSlippage = sellValueUsd * slippageFactor;

        uint256 buyAmount;
        if (buyDecimals >= sellDecimals) {
            uint256 decimalDiff = buyDecimals - sellDecimals;
            uint256 numerator = sellValueWithSlippage * (10 ** decimalDiff);
            uint256 denominator = buyTokenPrice.priceUsd * 10_000;
            buyAmount = numerator / denominator;
        } else {
            uint256 decimalDiff = sellDecimals - buyDecimals;
            uint256 denominator = buyTokenPrice.priceUsd * 10_000 * (10 ** decimalDiff);
            buyAmount = sellValueWithSlippage / denominator;
        }

        return TokenAmount({token: IERC20(buyTokenPrice.token), amount: buyAmount});
    }
}
