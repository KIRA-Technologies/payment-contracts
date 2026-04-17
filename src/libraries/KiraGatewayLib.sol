// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

import {IKiraBridger} from "../interfaces/IKiraBridger.sol";
import {FeeConfig, IKiraPayGateway} from "../interfaces/IKiraPayGateway.sol";
import {IKiraPayPricer, PriceData} from "../interfaces/IKiraPayPricer.sol";
import {IKiraSwapExecutor} from "../interfaces/IKiraSwapExecutor.sol";
import {SwapRoute} from "./KiraPayTypes.sol";
import {SwapMath} from "./SwapMath.sol";
import {TokenAmount, TokenUtils} from "./TokenUtils.sol";

/// @notice Shared swap / delivery / bridge / fee helpers for `KiraPayGateway` (invoice + vault flows).
library KiraGatewayLib {
    /// @notice Infra snapshot for one settlement path (avoids repeated storage reads in hot code).
    struct GatewayConfig {
        IKiraSwapExecutor executor;
        IKiraPayPricer pricer;
        IKiraBridger kiraBridger;
        uint256 defaultSlippageBps;
    }

    /**
     * @notice Transfers `amount` of `token` to the fee collector and emits ProtocolFeeCollected.
     * @dev Caller must ensure `fc.collector != address(0)` before calling.
     */
    function collectFee(FeeConfig memory fc, IERC20 token, uint256 amount) internal {
        TokenUtils.transfer(token, payable(fc.collector), amount);
        emit IKiraPayGateway.ProtocolFeeCollected(address(token), amount);
    }

    /**
     * @notice Delivers an explicit `amount` of `token` to `recipient`,
     *         optionally via a payment handler decoded from `finalCallData`.
     * @dev finalCallData format: abi.encode(address handlerTo, bytes handlerCalldata).
     *      If finalCallData is empty, tokens are transferred directly to recipient.
     * @param token          Token to deliver (address(0) = native ETH).
     * @param recipient      Recipient of the payment.
     * @param finalCallData  Optional calldata for the payment handler.
     * @param toAmount       Amount required by the invoice or vault.
     */
    function deliver(
        GatewayConfig memory cfg,
        IERC20 token,
        address recipient,
        bytes memory finalCallData,
        uint256 toAmount
    ) internal returns (bool finalCallSuccess) {
        if (finalCallData.length > 0) {
            TokenUtils.transfer(token, payable(address(cfg.executor)), toAmount);
            finalCallSuccess = cfg.executor.executeFinalCall(finalCallData, token, toAmount, payable(recipient));
        } else {
            TokenUtils.transfer(token, payable(recipient), toAmount);
            // No final-call executed; set true to indicate no failure occurred.
            finalCallSuccess = true;
        }
    }

    /**
     * @notice Transfers an explicit amount of bridge input tokens from the gateway to KiraBridger
     *         and initiates the bridge transfer.
     * @param toChainId      Destination chain ID.
     * @param toAddress      Recipient on the destination chain.
     * @param bridgeTokenOut Token and amount to deliver on destination.
     * @param refundAddress  Where to refund tokens if the bridge fails.
     * @param extraData      Bridge-specific parameters.
     * @param bridgeToken    Token to send to bridger.
     * @param bridgedAmount  Amount of bridgeToken to forward. Must already be held by the gateway.
     */
    function bridgeOut(
        GatewayConfig memory cfg,
        uint256 toChainId,
        address toAddress,
        TokenAmount calldata bridgeTokenOut,
        address refundAddress,
        bytes calldata extraData,
        IERC20 bridgeToken,
        uint256 bridgedAmount
    ) internal {
        TokenUtils.transfer(bridgeToken, payable(address(cfg.kiraBridger)), bridgedAmount);
        cfg.kiraBridger
            .sendToChain(
                toChainId, toAddress, bridgeTokenOut, address(bridgeToken), bridgedAmount, refundAddress, extraData
            );
    }

    /**
     * @notice Validates two price feeds and checks that `amountToDeliver` meets the
     *         price-floor minimum. Reverts with SlippageTooHigh if not.
     * @param cfg             Gateway config (pricer + defaultSlippageBps).
     * @param sellPrice       Signed price for the input token.
     * @param buyPrice        Signed price for the output token.
     * @param inputAmount     Amount of sell token being exchanged.
     * @param amountToDeliver Proposed delivery amount that must meet the price floor.
     */
    function validateMinDelivery(
        GatewayConfig memory cfg,
        PriceData calldata sellPrice,
        PriceData calldata buyPrice,
        uint256 inputAmount,
        uint256 amountToDeliver
    ) public view {
        require(cfg.pricer.validatePrice(sellPrice), IKiraPayGateway.InvalidPrice());
        require(cfg.pricer.validatePrice(buyPrice), IKiraPayGateway.InvalidPrice());
        TokenAmount memory minOut =
            SwapMath.computeMinSwapOutput(sellPrice, buyPrice, inputAmount, cfg.defaultSlippageBps);
        require(amountToDeliver >= minOut.amount, IKiraPayGateway.SlippageTooHigh());
    }

    /**
     * @notice Validates price data, checks the swap route's minimum output against the
     *         price-derived floor, transfers tokens to the executor, and executes the swap.
     * @param sellPrice   Signed price for the sell token (swapRoute.tokenIn).
     * @param buyPrice    Signed price for the buy token (must match swapRoute.tokenOut).
     * @param route       Swap route; router must be non-zero; `route.tokenOut` is the expected output token.
     * @param availableAmount  Amount being swept to the Gateway.
     * @param recipient       The recipient of the swap tokenOut.
     * @param minSwapAmountOut Caller-specified minimum swap output. Pass 0 to use the
     *                         gateway's own price-floor (computed from defaultSlippageBps).
     * @param finalCallData   The final call data if any.
     * @param isInvoice       Whether the transfer is an invoice transfer.
     * @return amountProcessed  — returns the amount received from the swap.
     */
    function handleSwapAndFinalCall(
        GatewayConfig memory cfg,
        PriceData calldata sellPrice,
        PriceData calldata buyPrice,
        SwapRoute calldata route,
        uint256 availableAmount,
        address recipient,
        uint256 minSwapAmountOut,
        bytes memory finalCallData,
        bool isInvoice
    ) public returns (uint256 amountProcessed, bool finalCallSuccess) {
        require(cfg.pricer.validatePrice(sellPrice), IKiraPayGateway.InvalidPrice());
        require(cfg.pricer.validatePrice(buyPrice), IKiraPayGateway.InvalidPrice());
        require(availableAmount >= route.amountIn, IKiraPayGateway.InsufficientAmount());
        require(address(route.tokenOut) == address(buyPrice.token), IKiraPayGateway.TokenMismatch());

        TokenAmount memory minOut =
            SwapMath.computeMinSwapOutput(sellPrice, buyPrice, route.amountIn, cfg.defaultSlippageBps);

        if (minSwapAmountOut == 0) {
            minSwapAmountOut = minOut.amount;
        } else {
            require(minSwapAmountOut >= minOut.amount, IKiraPayGateway.SlippageTooHigh());
        }

        // Transfer the amountIn of the swap route to the executor.
        TokenUtils.transfer(route.tokenIn, payable(address(cfg.executor)), route.amountIn);
        (amountProcessed, finalCallSuccess) =
            cfg.executor.swapAndTransfer(route, minSwapAmountOut, recipient, finalCallData, isInvoice);
    }
}
