// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {Clones} from "openzeppelin-contracts/contracts/proxy/Clones.sol";
import {ECDSA} from "openzeppelin-contracts/contracts/utils/cryptography/ECDSA.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

import {IKiraBridger} from "../interfaces/IKiraBridger.sol";
import {IKiraPayGateway} from "../interfaces/IKiraPayGateway.sol";
import {IKiraPayPricer, PriceData} from "../interfaces/IKiraPayPricer.sol";
import {IKiraSwapExecutor} from "../interfaces/IKiraSwapExecutor.sol";
import {IKiraUserRegistry} from "../interfaces/IKiraUserRegistry.sol";
import {IProtocolFeeManager} from "../interfaces/IProtocolFeeManager.sol";
import {SwapMath} from "./SwapMath.sol";
import {TokenAmount, TokenUtils} from "./TokenUtils.sol";
import {Invoice, ReusableVaultParams, BridgeLandingParams, SwapRoute} from "./KiraPayTypes.sol";

/// @notice Shared swap / delivery / bridge / fee / processing helpers for `KiraPayGateway`.
library KiraGatewayLib {
    /// @notice Infra snapshot passed into every settlement helper
    struct GatewayConfig {
        IKiraSwapExecutor executor;
        IKiraPayPricer pricer;
        IKiraBridger kiraBridger;
        IProtocolFeeManager feeManager;
        uint256 defaultSlippageBps;
    }

    /* ================ Invoice ================ */

    /// @notice Processes the invoice on the same chain.
    /// @param fastFinisher Pre-read by gateway from `invoiceFastFinisher[invoiceHash]`.
    ///                     Non-zero means a relayer already front-ran delivery; repay them instead.
    ///                     Gateway must set `invoiceStates[invoiceHash] = COMPLETE` before calling.
    function processInvoiceSameChain(
        GatewayConfig memory cfg,
        Invoice calldata invoice,
        IERC20 paymentToken,
        address fastFinisher,
        PriceData calldata paymentTokenPrice,
        PriceData calldata secondTokenPrice,
        SwapRoute calldata swapRoute,
        uint256 availableAmount
    ) public returns (uint256 paymentTokenConsumed, bool finalCallSuccess) {
        // Confirm no token mismatch.
        require(
            address(paymentToken) == address(invoice.toToken) || swapRoute.router != address(0),
            IKiraPayGateway.TokenMismatch()
        );

        // Get the delivery target and call data.
        address deliveryTarget = fastFinisher != address(0) ? fastFinisher : invoice.recipientAddress;
        bytes memory callData = fastFinisher != address(0) ? bytes("") : invoice.finalCallData;

        if (swapRoute.router != address(0)) {
            // Sanity checks.
            require(address(swapRoute.tokenIn) == address(paymentToken), IKiraPayGateway.TokenMismatch());
            require(address(swapRoute.tokenOut) == address(invoice.toToken), IKiraPayGateway.TokenMismatch());

            // Handle the swap and final call.
            (, finalCallSuccess) = handleSwapAndFinalCall(
                cfg,
                paymentTokenPrice,
                secondTokenPrice,
                swapRoute,
                availableAmount,
                deliveryTarget,
                invoice.toAmount,
                callData,
                true,
                fastFinisher == address(0),
                invoice.userId
            );

            // Set the payment token consumed.
            paymentTokenConsumed = swapRoute.amountIn;
        } else {
            // Collect the protocol fee if no fast finisher.
            uint256 netAmount = invoice.toAmount;
            if (fastFinisher == address(0)) {
                netAmount = collectFeeFromGateway(cfg, invoice.toToken, invoice.toAmount, false, invoice.userId);
            }

            // Deliver the funds to the recipient or to the payment handler.
            finalCallSuccess = deliver(cfg, invoice.toToken, deliveryTarget, callData, netAmount);

            // Set the payment token consumed.
            paymentTokenConsumed = invoice.toAmount;
        }
    }

    /// @notice Processes the invoice on the cross-chain.
    /// @param invoiceVaultAddr Address of the deployed invoice vault — used as bridge toAddress
    ///                         and refundAddress so bridged funds land at the vault on dest chain.
    ///                         Gateway must set `invoiceStates[invoiceHash] = PROCESSING` before calling.
    function processInvoiceCrossChain(
        GatewayConfig memory cfg,
        Invoice calldata invoice,
        address invoiceVaultAddr,
        IERC20 paymentToken,
        TokenAmount calldata bridgeTokenOut,
        PriceData calldata paymentTokenPrice,
        PriceData calldata secondTokenPrice,
        SwapRoute calldata swapRoute,
        bytes calldata bridgeExtraData,
        uint256 availableAmount
    ) public returns (uint256 paymentTokenConsumed, bool finalCallSuccess) {
        // Get the bridge token in and amount.
        (address bridgeTokenIn, uint256 inAmount) = cfg.kiraBridger.getBridgeTokenIn(invoice.toChainId, bridgeTokenOut);
        IERC20 bridgeToken = paymentToken;
        uint256 amountProcessed = inAmount;

        if (swapRoute.router != address(0)) {
            // Sanity checks.
            require(address(swapRoute.tokenIn) == address(paymentToken), IKiraPayGateway.TokenMismatch());
            require(address(swapRoute.tokenOut) == bridgeTokenIn, IKiraPayGateway.TokenMismatch());

            // Handle the swap and final call.
            (amountProcessed, finalCallSuccess) = handleSwapAndFinalCall(
                cfg,
                paymentTokenPrice,
                secondTokenPrice,
                swapRoute,
                availableAmount,
                address(this), // gateway (address(this) == gateway)
                inAmount,
                bytes(""),
                true,
                false,
                bytes32(0)
            );

            // Set the bridge token and payment token consumed.
            bridgeToken = IERC20(bridgeTokenIn);
            paymentTokenConsumed = swapRoute.amountIn;
        } else {
            // Confirm no token mismatch.
            require(address(paymentToken) == bridgeTokenIn, IKiraPayGateway.TokenMismatch());
            require(availableAmount >= inAmount, IKiraPayGateway.InsufficientAmount());

            // Set the payment token consumed.
            paymentTokenConsumed = inAmount;
        }

        // Bridge the funds to the destination chain.
        bridgeOut(
            cfg,
            invoice.toChainId,
            invoiceVaultAddr,
            bridgeTokenOut,
            invoiceVaultAddr,
            bridgeExtraData,
            bridgeToken,
            amountProcessed
        );
    }

    /// @notice Settles a claimed invoice: repay fast-finisher, swap, or direct delivery.
    /// @param fastFinisher Pre-read from `invoiceFastFinisher[invoiceHash]` by the gateway.
    ///                     Gateway must set `invoiceStates[h] = COMPLETE` and sweep vault funds before calling.
    function claimInvoiceBridged(
        GatewayConfig memory cfg,
        Invoice calldata invoice,
        TokenAmount calldata bridgeTokenOut,
        address fastFinisher,
        PriceData calldata bridgeTokenOutPrice,
        PriceData calldata toTokenPrice,
        SwapRoute calldata swapRoute,
        uint256 availableAmount
    ) public returns (uint256 paymentTokenConsumed, bool finalCallSuccess) {
        if (fastFinisher != address(0)) {
            // ---- Invoice fast-finished ------//

            // Repay the fast finisher.
            TokenUtils.transfer(bridgeTokenOut.token, payable(fastFinisher), invoice.toAmount);

            // Set the payment token consumed.
            paymentTokenConsumed = invoice.toAmount;
        } else if (swapRoute.router != address(0)) {
            // ---- No fast finisher, with swap ------//

            // Sanity checks.
            require(address(swapRoute.tokenIn) == address(bridgeTokenOut.token), IKiraPayGateway.TokenMismatch());
            require(address(swapRoute.tokenOut) == address(invoice.toToken), IKiraPayGateway.TokenMismatch());

            // Handle the swap and final call.
            (, finalCallSuccess) = handleSwapAndFinalCall(
                cfg,
                bridgeTokenOutPrice,
                toTokenPrice,
                swapRoute,
                availableAmount,
                invoice.recipientAddress,
                invoice.toAmount,
                invoice.finalCallData,
                true,
                true,
                invoice.userId
            );

            // Set the payment token consumed.
            paymentTokenConsumed = swapRoute.amountIn;
        } else {
            // ---- No fast finisher, no swap ------//

            // Confirm no token mismatch.
            require(address(bridgeTokenOut.token) == address(invoice.toToken), IKiraPayGateway.TokenMismatch());

            // Collect the protocol fee.
            uint256 netAmount = collectFeeFromGateway(cfg, invoice.toToken, invoice.toAmount, true, invoice.userId);

            // Deliver the funds to the recipient or to the payment handler.
            finalCallSuccess = deliver(cfg, invoice.toToken, invoice.recipientAddress, invoice.finalCallData, netAmount);

            // Set the payment token consumed.
            paymentTokenConsumed = invoice.toAmount;
        }
    }

    /* ================ Reusable vault ================ */

    /// @notice Processes the vault transfer on the same chain.
    /// @param fastFinisher Pre-read by gateway from `landingFastFinisher[landingAddr]`.
    ///                     Gateway must set `landingClaimed[landingAddr] = true` before calling.
    function processVaultTransferSameChain(
        GatewayConfig memory cfg,
        ReusableVaultParams calldata params,
        IERC20 paymentToken,
        address fastFinisher,
        PriceData calldata paymentTokenPrice,
        PriceData calldata secondTokenPrice,
        SwapRoute calldata swapRoute,
        uint256 availableAmount
    ) public returns (bool finalCallSuccess) {
        // Confirm no token mismatch.
        require(
            address(paymentToken) == address(params.toToken) || swapRoute.router != address(0),
            IKiraPayGateway.TokenMismatch()
        );

        // Get the delivery target and call data.
        address deliveryTarget = fastFinisher != address(0) ? fastFinisher : params.toAddress;
        bytes memory callData = fastFinisher != address(0) ? bytes("") : params.finalCallData;

        if (swapRoute.router != address(0)) {
            // Sanity checks.
            require(address(swapRoute.tokenIn) == address(paymentToken), IKiraPayGateway.TokenMismatch());
            require(swapRoute.amountIn == availableAmount, IKiraPayGateway.NotPaidAmount());
            require(address(swapRoute.tokenOut) == address(params.toToken), IKiraPayGateway.TokenMismatch());

            // Handle the swap and final call.
            (, finalCallSuccess) = handleSwapAndFinalCall(
                cfg,
                paymentTokenPrice,
                secondTokenPrice,
                swapRoute,
                availableAmount,
                deliveryTarget,
                0,
                callData,
                false,
                fastFinisher == address(0),
                params.userId
            );
        } else {
            // Collect the protocol fee if no fast finisher.
            uint256 netAmount = availableAmount;
            if (fastFinisher == address(0)) {
                netAmount = collectFeeFromGateway(cfg, params.toToken, availableAmount, false, params.userId);
            }

            // Deliver the funds to the recipient or to the payment handler.
            finalCallSuccess = deliver(cfg, params.toToken, deliveryTarget, callData, netAmount);
        }
    }

    /// @param landingAddr Pre-computed deterministic landing clone address.
    ///                     Gateway must set `bridgeLandingUsed[landingAddr] = true` before calling.
    ///                     Surplus (availableAmount − paymentTokenConsumed) is returned to gateway for refund handling.
    ///
    function processVaultTransferCrossChain(
        GatewayConfig memory cfg,
        ReusableVaultParams calldata params,
        IERC20 paymentToken,
        TokenAmount calldata bridgeTokenOut,
        address landingAddr,
        PriceData calldata paymentTokenPrice,
        PriceData calldata secondTokenPrice,
        SwapRoute calldata swapRoute,
        bytes calldata bridgeExtraData,
        uint256 availableAmount
    ) public returns (uint256 paymentTokenConsumed, bool finalCallSuccess) {
        // Get the bridge token in and amount.
        (address bridgeTokenIn, uint256 inAmount) = cfg.kiraBridger.getBridgeTokenIn(params.toChainId, bridgeTokenOut);
        require(availableAmount >= inAmount, IKiraPayGateway.InsufficientAmount());

        IERC20 bridgeToken = paymentToken;
        uint256 amountProcessed = inAmount;
        paymentTokenConsumed = inAmount;

        if (swapRoute.router != address(0)) {
            // Sanity checks.
            require(address(swapRoute.tokenIn) == address(paymentToken), IKiraPayGateway.TokenMismatch());
            require(swapRoute.amountIn == availableAmount, IKiraPayGateway.NotPaidAmount());
            require(swapRoute.surplusRecipient == params.toAddress, IKiraPayGateway.SurplusRecipientMismatch());
            require(address(swapRoute.tokenOut) == bridgeTokenIn, IKiraPayGateway.TokenMismatch());

            // Handle the swap and final call.
            (amountProcessed, finalCallSuccess) = handleSwapAndFinalCall(
                cfg,
                paymentTokenPrice,
                secondTokenPrice,
                swapRoute,
                availableAmount,
                address(this), // gateway (address(this) == gateway)
                inAmount,
                bytes(""),
                false,
                false,
                bytes32(0)
            );

            // Set the bridge token and payment token consumed.
            bridgeToken = IERC20(bridgeTokenIn);
            paymentTokenConsumed = swapRoute.amountIn;
        } else {
            // Confirm no token mismatch.
            require(address(paymentToken) == bridgeTokenIn, IKiraPayGateway.TokenMismatch());
        }

        // Bridge the funds to the destination chain.
        bridgeOut(
            cfg,
            params.toChainId,
            landingAddr,
            bridgeTokenOut,
            params.refundAddress,
            bridgeExtraData,
            bridgeToken,
            amountProcessed
        );
    }

    /// @notice Settles bridged vault funds: repay fast-finisher, swap, or direct delivery.
    /// @param fastFinisher Pre-read from `landingFastFinisher[landingAddr]` by the gateway.
    ///                     Gateway must set `landingClaimed[a] = true` and pull funds from landing before calling.
    ///
    function claimVaultTransferBridged(
        GatewayConfig memory cfg,
        ReusableVaultParams calldata params,
        IERC20 deliverToken,
        address fastFinisher,
        uint256 bridgedAmount,
        PriceData calldata bridgeTokenOutPrice,
        PriceData calldata toTokenPrice,
        SwapRoute calldata swapRoute
    ) public returns (bool finalCallSuccess) {
        if (fastFinisher != address(0)) {
            // ---- Vault fast-finished ------//

            // Repay the fast finisher.
            TokenUtils.transfer(deliverToken, payable(fastFinisher), bridgedAmount);
        } else if (swapRoute.router != address(0)) {
            // ---- No fast finisher, with swap ------//

            // Sanity checks.
            require(address(swapRoute.tokenIn) == address(deliverToken), IKiraPayGateway.TokenMismatch());
            require(address(swapRoute.tokenOut) == address(params.toToken), IKiraPayGateway.TokenMismatch());
            require(swapRoute.amountIn == bridgedAmount, IKiraPayGateway.NotPaidAmount());

            // Handle the swap and final call.
            (, finalCallSuccess) = handleSwapAndFinalCall(
                cfg,
                bridgeTokenOutPrice,
                toTokenPrice,
                swapRoute,
                bridgedAmount,
                params.toAddress,
                0,
                params.finalCallData,
                false,
                true,
                params.userId
            );
        } else {
            // ---- No fast finisher, no swap ------//

            // Confirm no token mismatch.
            require(address(deliverToken) == address(params.toToken), IKiraPayGateway.TokenMismatch());

            // Collect the protocol fee.
            uint256 netAmount = collectFeeFromGateway(cfg, params.toToken, bridgedAmount, true, params.userId);

            // Deliver the funds to the recipient or to the payment handler.
            finalCallSuccess = deliver(cfg, params.toToken, params.toAddress, params.finalCallData, netAmount);
        }
    }

    /* ================ Validation ================ */

    /// @notice Validates the invoice.
    function validateInvoice(Invoice calldata invoice) public pure {
        require(invoice.recipientAddress != address(0), IKiraPayGateway.InvalidRecipient());
        require(invoice.refundAddress != address(0), IKiraPayGateway.InvalidRecipient());
        require(invoice.toAmount > 0, IKiraPayGateway.ZeroAmount());
        require(invoice.expiresAt != 0, IKiraPayGateway.InvalidExpiry());
    }

    /// @notice Validates the reusable vault.
    function validateVaultParams(ReusableVaultParams calldata params) public pure {
        require(params.toAddress != address(0), IKiraPayGateway.InvalidRecipient());
        require(params.refundAddress != address(0), IKiraPayGateway.InvalidRecipient());
        require(params.expiresAt != 0, IKiraPayGateway.InvalidExpiry());
    }

    /* ================ Landing address helpers ================ */

    function landingSalt(
        address vaultAddr,
        bytes32 relaySalt,
        IERC20 bridgeToken,
        uint256 bridgeAmount,
        uint256 sourceChainId
    ) public pure returns (bytes32 salt) {
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            mstore(ptr, vaultAddr)
            mstore(add(ptr, 0x20), relaySalt)
            mstore(add(ptr, 0x40), bridgeToken)
            mstore(add(ptr, 0x60), bridgeAmount)
            mstore(add(ptr, 0x80), sourceChainId)
            salt := keccak256(ptr, 0xa0)
        }
    }

    function landingAddressFromSalt(address impl, bytes32 salt) public view returns (address) {
        return Clones.predictDeterministicAddress(impl, salt);
    }

    /// @notice Derives the deterministic landing clone address and its CREATE2 salt from params.
    function landingAddress(address impl, BridgeLandingParams memory landing)
        public
        view
        returns (address addr, bytes32 salt)
    {
        salt = landingSalt(
            landing.vaultAddr,
            landing.relaySalt,
            landing.bridgeTokenOut.token,
            landing.bridgeTokenOut.amount,
            landing.sourceChainId
        );
        addr = landingAddressFromSalt(impl, salt);
    }

    /* ================ Fee collection ================ */

    /// @notice Collects the protocol fee from the gateway.
    function collectFeeFromGateway(
        GatewayConfig memory cfg,
        IERC20 token,
        uint256 amountBeforeFee,
        bool isRouted,
        bytes32 userId
    ) public returns (uint256 netAmount) {
        netAmount = amountBeforeFee;
        if (address(cfg.feeManager) == address(0)) return netAmount;
        uint256 fee = cfg.feeManager.computeFee(amountBeforeFee, isRouted, userId);
        if (fee == 0) return netAmount;
        TokenUtils.transfer(token, payable(address(cfg.feeManager)), fee);
        netAmount = amountBeforeFee - fee;
    }

    /* ================ Delivery ================ */

    /// @notice Delivers `toAmount` of `token` to `recipient`, optionally via a payment handler.
    /// @dev finalCallData format: abi.encode(address handlerTo, bytes handlerCalldata).
    ///      If empty, tokens are transferred directly to recipient.
    function deliver(
        GatewayConfig memory cfg,
        IERC20 token,
        address recipient,
        bytes memory finalCallData,
        uint256 toAmount
    ) public returns (bool finalCallSuccess) {
        if (finalCallData.length > 0) {
            TokenUtils.transfer(token, payable(address(cfg.executor)), toAmount);
            finalCallSuccess = cfg.executor.executeFinalCall(finalCallData, token, toAmount, payable(recipient));
        } else {
            TokenUtils.transfer(token, payable(recipient), toAmount);
            finalCallSuccess = true;
        }
    }

    /* ================ Bridge out ================ */

    /// @notice Bridges `bridgedAmount` of `bridgeToken` to `toAddress` on `toChainId`.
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

    /* ================ Swap and final call ================ */

    /// @notice Validates the minimum delivery amount.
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

    /// @notice Handles the swap and final call.
    function handleSwapAndFinalCall(
        GatewayConfig memory cfg,
        PriceData calldata sellPrice,
        PriceData calldata buyPrice,
        SwapRoute calldata route,
        uint256 availableAmount,
        address recipient,
        uint256 minSwapAmountOut,
        bytes memory finalCallData,
        bool isInvoice,
        bool collectFee,
        bytes32 userId
    ) public returns (uint256 amountProcessed, bool finalCallSuccess) {
        // Sanity checks.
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

        TokenUtils.transfer(route.tokenIn, payable(address(cfg.executor)), route.amountIn);
        (amountProcessed, finalCallSuccess) = cfg.executor
            .swapAndTransfer(route, minSwapAmountOut, recipient, finalCallData, isInvoice, collectFee, userId);
    }

    /* ================ Attestation verification ================ */

    /// @notice Verifies an EIP-712 attestation signature and checks the user is active.
    function verifyAttestation(
        bytes32 digest,
        bytes memory sig,
        address expectedSigner,
        IKiraUserRegistry userRegistry,
        bytes32 userId
    ) public view {
        address recovered = ECDSA.recover(digest, sig);
        require(recovered == expectedSigner, IKiraPayGateway.InvalidAttestation());
        require(userRegistry.isActive(userId), IKiraPayGateway.UserNotActive());
    }
}
