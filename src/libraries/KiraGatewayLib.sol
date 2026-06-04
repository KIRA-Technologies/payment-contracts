// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {Clones} from "openzeppelin-contracts/contracts/proxy/Clones.sol";
import {ECDSA} from "openzeppelin-contracts/contracts/utils/cryptography/ECDSA.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

import {IKiraBridger} from "../interfaces/IKiraBridger.sol";
import {IKiraPayGateway} from "../interfaces/IKiraPayGateway.sol";
import {IKiraPayPricer, PriceData} from "../interfaces/IKiraPayPricer.sol";
import {IKiraSwapExecutor} from "../interfaces/IKiraSwapExecutor.sol";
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

    /// @notice Same-chain invoice processing inputs.
    struct ProcessInvoiceSameChainParams {
        IERC20 paymentToken;
        address fastFinisher;
        PriceData paymentTokenPrice;
        PriceData secondTokenPrice;
        SwapRoute swapRoute;
        uint256 availableAmount;
    }

    /// @notice Destination-chain `claimInvoice` path inputs.
    struct ClaimInvoiceBridgedParams {
        TokenAmount bridgeTokenOut;
        address fastFinisher;
        uint256 availableAmount;
    }

    /// @notice Cross-chain invoice processing inputs.
    /// @dev `bridgeAmountIn` is the exact source-side amount to send into the bridge, computed off-chain via the bridge API
    ///      so that exactly `bridgeTokenOut.amount` arrives at the destination.
    struct ProcessInvoiceCrossChainParams {
        bytes32 flowId;
        address invoiceVaultAddr;
        IERC20 paymentToken;
        TokenAmount bridgeTokenOut;
        uint256 bridgeAmountIn;
        PriceData paymentTokenPrice;
        PriceData secondTokenPrice;
        SwapRoute swapRoute;
        bytes bridgeExtraData;
        uint256 availableAmount;
    }

    /// @notice Cross-chain reusable-vault processing inputs.
    struct ProcessVaultTransferCrossChainParams {
        bytes32 flowId;
        IERC20 paymentToken;
        TokenAmount bridgeTokenOut;
        address landingAddr;
        PriceData paymentTokenPrice;
        PriceData secondTokenPrice;
        SwapRoute swapRoute;
        bytes bridgeExtraData;
        uint256 availableAmount;
    }

    /// @notice Same-chain reusable-vault processing inputs.
    struct ProcessVaultTransferSameChainParams {
        IERC20 paymentToken;
        address fastFinisher;
        PriceData paymentTokenPrice;
        PriceData secondTokenPrice;
        SwapRoute swapRoute;
        uint256 availableAmount;
    }

    /* ================ Invoice ================ */

    /// @notice Processes the invoice on the same chain.
    /// @dev `params.fastFinisher` is pre-read by gateway from `invoiceFastFinisher[invoiceHash]`.
    ///      Non-zero means a relayer already front-ran delivery; repay them instead.
    ///      Gateway must set `invoiceStates[invoiceHash] = COMPLETE` before calling.
    function processInvoiceSameChain(
        GatewayConfig memory cfg,
        Invoice calldata invoice,
        ProcessInvoiceSameChainParams calldata params
    ) public returns (uint256 paymentTokenConsumed, bool finalCallSuccess) {
        // Confirm no token mismatch.
        require(
            address(params.paymentToken) == address(invoice.toToken) || params.swapRoute.router != address(0),
            IKiraPayGateway.TokenMismatch()
        );

        // Get the delivery target (either the fast finisher or the recipient address) and call data.
        address deliveryTarget = params.fastFinisher != address(0) ? params.fastFinisher : invoice.recipientAddress;
        // Get the call data for the final call.
        bytes memory callData = params.fastFinisher != address(0) ? bytes("") : invoice.finalCallData;

        if (params.swapRoute.router != address(0)) {
            // ---- With swap ------//

            // Sanity checks.
            require(address(params.swapRoute.tokenIn) == address(params.paymentToken), IKiraPayGateway.TokenMismatch());
            require(address(params.swapRoute.tokenOut) == address(invoice.toToken), IKiraPayGateway.TokenMismatch());

            // Validate the surplus recipient
            if (callData.length == 0) {
                require(
                    params.swapRoute.surplusRecipient == invoice.recipientAddress,
                    IKiraPayGateway.SurplusRecipientMismatch()
                );
            }

            uint256 toAmount = invoice.toAmount;
            bool collectFee = params.fastFinisher == address(0);
            bytes32 accountId = invoice.accountId;

            (, finalCallSuccess) = _handleSwapAndFinalCall(
                cfg,
                params.paymentTokenPrice,
                params.secondTokenPrice,
                params.swapRoute,
                params.availableAmount,
                deliveryTarget,
                toAmount,
                callData,
                true,
                collectFee,
                accountId
            );

            // Set the payment token consumed.
            paymentTokenConsumed = params.swapRoute.amountIn;
        } else {
            // ---- No swap ------//

            // Collect the protocol fee if no fast finisher.
            uint256 netAmount = invoice.toAmount;
            if (params.fastFinisher == address(0)) {
                netAmount = collectFeeFromGateway(cfg, invoice.toToken, invoice.toAmount, false, invoice.accountId);
            }

            // Deliver the funds to the recipient or to the payment handler.
            finalCallSuccess = deliver(cfg, invoice.toToken, deliveryTarget, callData, netAmount);

            // Set the payment token consumed.
            paymentTokenConsumed = invoice.toAmount;
        }
    }

    /// @notice Processes the invoice on the cross-chain.
    /// @dev `params.invoiceVaultAddr` is used as bridge toAddress and refundAddress so bridged funds
    ///      land at the invoice vault on the destination chain.
    ///      Gateway must set `invoiceStates[invoiceHash] = PROCESSING` before calling.
    /// @dev `params.bridgeAmountIn` is the exact source-side amount to send into the bridge, computed off-chain via the bridge API
    function processInvoiceCrossChain(
        GatewayConfig memory cfg,
        Invoice calldata invoice,
        ProcessInvoiceCrossChainParams calldata params
    ) public returns (uint256 paymentTokenConsumed, bool finalCallSuccess) {
        require(params.bridgeAmountIn > 0, IKiraPayGateway.ZeroAmount());

        // When no dest-chain swap is needed, the bridge must deliver at least invoice.toAmount
        // or the destination claim will be underfunded
        if (address(params.bridgeTokenOut.token) == address(invoice.toToken)) {
            require(params.bridgeTokenOut.amount >= invoice.toAmount, IKiraPayGateway.InsufficientBridgeOutput());
        }

        // Resolve the source-chain token the bridge expects for this destination token.
        address bridgeTokenIn = cfg.kiraBridger.getBridgeTokenIn(invoice.toChainId, params.bridgeTokenOut.token);
        // Exact source-side amount to send into the bridge for the target destination output.
        uint256 inAmount = params.bridgeAmountIn;
        // Token currently held by the gateway and transferred into the bridge.
        // Defaults to paymentToken; updated to bridgeTokenIn after swap when a route is provided.
        IERC20 bridgeToken = params.paymentToken;
        // Get the amount processed.
        uint256 amountProcessed = inAmount;

        if (params.swapRoute.router != address(0)) {
            // ---- With swap ------//

            // Sanity checks.
            require(address(params.swapRoute.tokenIn) == address(params.paymentToken), IKiraPayGateway.TokenMismatch());
            require(address(params.swapRoute.tokenOut) == bridgeTokenIn, IKiraPayGateway.TokenMismatch());

            // Validate the surplus recipient
            require(
                params.swapRoute.surplusRecipient == invoice.recipientAddress,
                IKiraPayGateway.SurplusRecipientMismatch()
            );

            // Handle the swap and final call.
            (amountProcessed, finalCallSuccess) = _handleSwapAndFinalCall(
                cfg,
                params.paymentTokenPrice,
                params.secondTokenPrice,
                params.swapRoute,
                params.availableAmount,
                address(this), // gateway (address(this) == gateway)
                inAmount,
                bytes(""),
                true,
                false,
                bytes32(0)
            );

            // Set the bridge token and payment token consumed.
            bridgeToken = IERC20(bridgeTokenIn);
            paymentTokenConsumed = params.swapRoute.amountIn;
        } else {
            // ---- No swap ------//

            // Confirm no token mismatch.
            require(address(params.paymentToken) == bridgeTokenIn, IKiraPayGateway.TokenMismatch());
            require(params.availableAmount >= inAmount, IKiraPayGateway.InsufficientAmount());

            // Set the payment token consumed.
            paymentTokenConsumed = inAmount;
            // No final call at source side; bridge initiated successfully.
            finalCallSuccess = true;
        }

        // Bridge the funds to the destination chain.
        _bridgeOut(
            cfg,
            params.flowId,
            invoice.toChainId,
            params.invoiceVaultAddr,
            params.bridgeTokenOut,
            params.invoiceVaultAddr,
            params.bridgeExtraData,
            bridgeToken,
            amountProcessed
        );
    }

    /// @notice Settles a claimed invoice: repay fast-finisher, swap, or direct delivery.
    /// @dev `params.fastFinisher` is pre-read from `invoiceFastFinisher[invoiceHash]` by the gateway.
    ///      Gateway must set `invoiceStates[h] = COMPLETE` and sweep vault funds before calling.
    function claimInvoiceBridged(
        GatewayConfig memory cfg,
        Invoice calldata invoice,
        ClaimInvoiceBridgedParams calldata params,
        PriceData calldata bridgeTokenOutPrice,
        PriceData calldata toTokenPrice,
        SwapRoute calldata swapRoute
    ) public returns (uint256 paymentTokenConsumed, bool finalCallSuccess) {
        if (swapRoute.router != address(0)) {
            // ---- With swap ------//
            // With FF: swap output goes to fast-finisher (no fee, no final call)
            // No FF: swap output goes to recipient (fee + final call)
            require(address(swapRoute.tokenIn) == address(params.bridgeTokenOut.token), IKiraPayGateway.TokenMismatch());
            require(address(swapRoute.tokenOut) == address(invoice.toToken), IKiraPayGateway.TokenMismatch());

            bool hasFastFinisher = params.fastFinisher != address(0);
            address swapRecipient = hasFastFinisher ? params.fastFinisher : invoice.recipientAddress;
            uint256 toAmount = invoice.toAmount;
            uint256 available = params.availableAmount;
            bytes memory callData = hasFastFinisher ? bytes("") : invoice.finalCallData;
            bool collectFee = !hasFastFinisher;
            bytes32 accountId = invoice.accountId;

            // Validate the surplus recipient
            if (callData.length == 0) {
                require(
                    swapRoute.surplusRecipient == invoice.recipientAddress, IKiraPayGateway.SurplusRecipientMismatch()
                );
            }

            (, finalCallSuccess) = _handleSwapAndFinalCall(
                cfg,
                bridgeTokenOutPrice,
                toTokenPrice,
                swapRoute,
                available,
                swapRecipient,
                toAmount,
                callData,
                true,
                collectFee,
                accountId
            );
            paymentTokenConsumed = swapRoute.amountIn;
        } else {
            // ---- No swap ------//
            require(address(params.bridgeTokenOut.token) == address(invoice.toToken), IKiraPayGateway.TokenMismatch());

            if (params.fastFinisher != address(0)) {
                // Repay the fast finisher.
                uint256 repayAmount =
                    params.availableAmount < invoice.toAmount ? params.availableAmount : invoice.toAmount;
                TokenUtils.transfer(invoice.toToken, payable(params.fastFinisher), repayAmount);
                paymentTokenConsumed = repayAmount;
                finalCallSuccess = true;
            } else {
                address recipient = invoice.recipientAddress;
                bytes32 accountId = invoice.accountId;
                bytes memory finalCallData = invoice.finalCallData;
                uint256 netAmount = collectFeeFromGateway(cfg, invoice.toToken, invoice.toAmount, true, accountId);
                finalCallSuccess = deliver(cfg, invoice.toToken, recipient, finalCallData, netAmount);
                paymentTokenConsumed = invoice.toAmount;
            }
        }
    }

    /* ================ Reusable vault ================ */

    /// @notice Processes the vault transfer on the same chain.
    /// @dev `processParams.fastFinisher` is pre-read by gateway from `landingFastFinisher[landingAddr]`.
    ///      Gateway must set `landingClaimed[landingAddr] = true` before calling.
    function processVaultTransferSameChain(
        GatewayConfig memory cfg,
        ReusableVaultParams calldata params,
        ProcessVaultTransferSameChainParams calldata processParams
    ) public returns (bool finalCallSuccess) {
        // Confirm no token mismatch.
        require(
            address(processParams.paymentToken) == address(params.toToken)
                || processParams.swapRoute.router != address(0),
            IKiraPayGateway.TokenMismatch()
        );

        // Get the delivery target (either the fast finisher or the recipient address) and call data.
        address deliveryTarget =
            processParams.fastFinisher != address(0) ? processParams.fastFinisher : params.toAddress;
        // Get the call data for the final call.
        bytes memory callData = processParams.fastFinisher != address(0) ? bytes("") : params.finalCallData;

        if (processParams.swapRoute.router != address(0)) {
            // ---- With swap ------//

            // Sanity checks.
            require(
                address(processParams.swapRoute.tokenIn) == address(processParams.paymentToken),
                IKiraPayGateway.TokenMismatch()
            );
            require(processParams.swapRoute.amountIn == processParams.availableAmount, IKiraPayGateway.NotPaidAmount());
            require(
                address(processParams.swapRoute.tokenOut) == address(params.toToken), IKiraPayGateway.TokenMismatch()
            );

            bytes32 accountId = params.accountId;
            bool hasFastFinisher = processParams.fastFinisher != address(0);

            // Validate the surplus recipient
            if (hasFastFinisher) {
                require(
                    processParams.swapRoute.surplusRecipient == params.toAddress,
                    IKiraPayGateway.SurplusRecipientMismatch()
                );
            }

            // Handle the swap and final call.
            (, finalCallSuccess) = _handleSwapAndFinalCall(
                cfg,
                processParams.paymentTokenPrice,
                processParams.secondTokenPrice,
                processParams.swapRoute,
                processParams.availableAmount,
                deliveryTarget,
                0,
                callData,
                hasFastFinisher, // vault flow reuses the invoice branch: true caps at price floor (FF), false sends full balance
                !hasFastFinisher,
                accountId
            );
        } else {
            // ---- No swap ------//

            // Collect the protocol fee if no fast finisher.
            uint256 netAmount = processParams.availableAmount;
            if (processParams.fastFinisher == address(0)) {
                netAmount =
                    collectFeeFromGateway(cfg, params.toToken, processParams.availableAmount, false, params.accountId);
            }

            // Deliver the funds to the recipient or to the payment handler.
            finalCallSuccess = deliver(cfg, params.toToken, deliveryTarget, callData, netAmount);
        }
    }

    /// @dev `processParams.landingAddr` is the pre-computed deterministic landing clone address.
    ///      Gateway must set `bridgeLandingUsed[landingAddr] = true` before calling.
    ///
    function processVaultTransferCrossChain(
        GatewayConfig memory cfg,
        ReusableVaultParams calldata params,
        ProcessVaultTransferCrossChainParams calldata processParams
    ) public returns (uint256 paymentTokenConsumed, bool finalCallSuccess) {
        // Resolve the source-chain token the bridge expects for this destination token.
        address bridgeTokenIn = cfg.kiraBridger.getBridgeTokenIn(params.toChainId, processParams.bridgeTokenOut.token);
        // Token currently held by the gateway and transferred into the bridge.
        // Defaults to paymentToken; updated to bridgeTokenIn after swap when a route is provided.
        IERC20 bridgeToken = processParams.paymentToken;
        // Get the amount processed.
        uint256 amountProcessed = processParams.availableAmount;
        // Set the payment token consumed.
        paymentTokenConsumed = processParams.availableAmount;

        if (processParams.swapRoute.router != address(0)) {
            // ---- With swap ------//

            // Sanity checks.
            require(
                address(processParams.swapRoute.tokenIn) == address(processParams.paymentToken),
                IKiraPayGateway.TokenMismatch()
            );
            require(processParams.swapRoute.amountIn == processParams.availableAmount, IKiraPayGateway.NotPaidAmount());
            require(address(processParams.swapRoute.tokenOut) == bridgeTokenIn, IKiraPayGateway.TokenMismatch());

            // Handle the swap and final call.
            // minSwapAmountOut = 0: defer to slippage floor. Full swap output is bridged.
            (amountProcessed, finalCallSuccess) = _handleSwapAndFinalCall(
                cfg,
                processParams.paymentTokenPrice,
                processParams.secondTokenPrice,
                processParams.swapRoute,
                processParams.availableAmount,
                address(this), // gateway (address(this) == gateway)
                0,
                bytes(""),
                false,
                false,
                bytes32(0)
            );

            // Set the bridge token and payment token consumed.
            bridgeToken = IERC20(bridgeTokenIn);
            paymentTokenConsumed = processParams.swapRoute.amountIn;
        } else {
            // ---- No swap ------//

            // Confirm no token mismatch.
            require(address(processParams.paymentToken) == bridgeTokenIn, IKiraPayGateway.TokenMismatch());
            // Input must exceed output.
            require(
                processParams.availableAmount > processParams.bridgeTokenOut.amount,
                IKiraPayGateway.InsufficientAmount()
            );
            // No final call at source side; bridge initiated successfully.
            finalCallSuccess = true;
        }

        // Bridge the funds to the destination chain.
        _bridgeOut(
            cfg,
            processParams.flowId,
            params.toChainId,
            processParams.landingAddr,
            processParams.bridgeTokenOut,
            params.refundAddress,
            processParams.bridgeExtraData,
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
        uint256 bridgeTokenOutAmount,
        PriceData calldata bridgeTokenOutPrice,
        PriceData calldata toTokenPrice,
        SwapRoute calldata swapRoute
    ) public returns (bool finalCallSuccess) {
        if (swapRoute.router != address(0)) {
            // ---- With swap (bridge token != params.toToken) ------//
            // With FF: swap output goes to fast-finisher (no fee, no final call)
            // No FF: swap output goes to recipient (fee + final call)
            require(address(swapRoute.tokenIn) == address(deliverToken), IKiraPayGateway.TokenMismatch());
            require(address(swapRoute.tokenOut) == address(params.toToken), IKiraPayGateway.TokenMismatch());
            require(swapRoute.amountIn == bridgedAmount, IKiraPayGateway.NotPaidAmount());

            bool hasFastFinisher = fastFinisher != address(0);
            address swapRecipient = hasFastFinisher ? fastFinisher : params.toAddress;
            bytes memory callData = hasFastFinisher ? bytes("") : params.finalCallData;
            bytes32 accountId = params.accountId;

            // Validate the surplus recipient
            if (hasFastFinisher) {
                require(swapRoute.surplusRecipient == params.toAddress, IKiraPayGateway.SurplusRecipientMismatch());
            }

            (, finalCallSuccess) = _handleSwapAndFinalCall(
                cfg,
                bridgeTokenOutPrice,
                toTokenPrice,
                swapRoute,
                bridgedAmount,
                swapRecipient,
                0, // minSwapAmountOut: 0 = use price-derived floor in both FF and no-FF paths
                callData,
                hasFastFinisher, // vault flow reuses the invoice branch: true caps at price floor (FF), false sends full balance
                !hasFastFinisher,
                accountId
            );
        } else {
            // ---- No swap: tokens must match ------//

            require(address(deliverToken) == address(params.toToken), IKiraPayGateway.TokenMismatch());

            if (fastFinisher != address(0)) {
                // Repay the fast-finisher in params.toToken, capped at bridgeTokenOutAmount.
                uint256 repayAmount = bridgedAmount < bridgeTokenOutAmount ? bridgedAmount : bridgeTokenOutAmount;
                TokenUtils.transfer(params.toToken, payable(fastFinisher), repayAmount);
                uint256 surplus = bridgedAmount - repayAmount;
                if (surplus > 0) {
                    TokenUtils.transfer(params.toToken, payable(params.toAddress), surplus);
                }
                finalCallSuccess = true;
            } else {
                address recipient = params.toAddress;
                bytes memory finalCallData = params.finalCallData;
                bytes32 accountId = params.accountId;
                uint256 netAmount = collectFeeFromGateway(cfg, params.toToken, bridgedAmount, true, accountId);
                finalCallSuccess = deliver(cfg, params.toToken, recipient, finalCallData, netAmount);
            }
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

    /// @notice Computes the salt for the landing clone address.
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

    /// @notice Derives the deterministic landing clone address from the salt.
    function landingAddressFromSalt(address impl, bytes32 salt) public view returns (address) {
        return Clones.predictDeterministicAddress(impl, salt);
    }

    /// @notice Derives the deterministic landing clone address and its CREATE2 salt from params.
    function landingAddress(address impl, BridgeLandingParams calldata landing)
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
        bytes32 accountId
    ) internal returns (uint256 netAmount) {
        netAmount = amountBeforeFee;
        if (address(cfg.feeManager) == address(0)) return netAmount;
        uint256 fee = cfg.feeManager.computeFee(amountBeforeFee, isRouted, accountId);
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
    ) internal returns (bool finalCallSuccess) {
        if (finalCallData.length > 0) {
            TokenUtils.transfer(token, payable(address(cfg.executor)), toAmount);
            finalCallSuccess = cfg.executor.executeFinalCall(finalCallData, token, toAmount, payable(recipient));
        } else {
            TokenUtils.transfer(token, payable(recipient), toAmount);
            finalCallSuccess = true;
        }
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

    /* ================ Attestation verification ================ */

    /// @notice Verifies an EIP-712 attestation signature.
    function verifyAttestation(bytes32 digest, bytes memory sig, address expectedSigner) public pure {
        address recovered = ECDSA.recover(digest, sig);
        require(recovered == expectedSigner, IKiraPayGateway.InvalidAttestation());
    }

    /* ================ Private functions ================ */

    /// @notice Handles the swap and final call.
    function _handleSwapAndFinalCall(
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
        bytes32 accountId
    ) private returns (uint256 amountProcessed, bool finalCallSuccess) {
        // Sanity checks.
        require(cfg.pricer.validatePrice(sellPrice), IKiraPayGateway.InvalidPrice());
        require(cfg.pricer.validatePrice(buyPrice), IKiraPayGateway.InvalidPrice());
        require(availableAmount >= route.amountIn, IKiraPayGateway.InsufficientAmount());
        require(address(route.tokenOut) == address(buyPrice.token), IKiraPayGateway.TokenMismatch());

        // Resolve the minimum swap output amount.
        minSwapAmountOut = _resolveMinSwapAmountOut(cfg, sellPrice, buyPrice, route.amountIn, minSwapAmountOut);

        // Transfer the input token to the swap & final call executor.
        TokenUtils.transfer(route.tokenIn, payable(address(cfg.executor)), route.amountIn);
        (amountProcessed, finalCallSuccess) = cfg.executor
            .swapAndTransfer(
                IKiraSwapExecutor.SwapAndTransferParams({
                    route: route,
                    minSwapAmountOut: minSwapAmountOut,
                    recipient: recipient,
                    finalCallData: finalCallData,
                    isInvoice: isInvoice,
                    collectFee: collectFee,
                    accountId: accountId
                })
            );
    }

    /// @dev Computes and validates effective min swap output.
    function _resolveMinSwapAmountOut(
        GatewayConfig memory cfg,
        PriceData calldata sellPrice,
        PriceData calldata buyPrice,
        uint256 amountIn,
        uint256 minSwapAmountOut
    ) private view returns (uint256 resolvedMinSwapAmountOut) {
        // Compute the minimum swap output amount.
        TokenAmount memory minOut = SwapMath.computeMinSwapOutput(sellPrice, buyPrice, amountIn, cfg.defaultSlippageBps);
        // If no minimum swap output amount is provided, return the computed minimum.
        if (minSwapAmountOut == 0) {
            return minOut.amount;
        }
        require(minSwapAmountOut >= minOut.amount, IKiraPayGateway.SlippageTooHigh());
        return minSwapAmountOut;
    }

    /// @notice Bridges `bridgedAmount` of `bridgeToken` to `toAddress` on `toChainId`.
    function _bridgeOut(
        GatewayConfig memory cfg,
        bytes32 flowId,
        uint256 toChainId,
        address toAddress,
        TokenAmount calldata bridgeTokenOut,
        address refundAddress,
        bytes memory extraData,
        IERC20 bridgeToken,
        uint256 bridgedAmount
    ) private {
        // Transfer the bridge token to the bridge executor and call the bridge adapter.
        TokenUtils.transfer(bridgeToken, payable(address(cfg.kiraBridger)), bridgedAmount);
        cfg.kiraBridger
            .sendToChain(
                toChainId,
                toAddress,
                bridgeTokenOut,
                address(bridgeToken),
                bridgedAmount,
                refundAddress,
                flowId,
                extraData
            );
    }
}
