// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.28;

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
        uint256 overheadFee;
    }

    /// @notice Destination-chain `claimInvoice` path inputs.
    struct ClaimInvoiceBridgedParams {
        TokenAmount bridgeTokenOut;
        address fastFinisher;
        uint256 availableAmount;
        uint256 overheadFee;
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
        uint256 overheadFee;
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

        bool hasFastFinisher = params.fastFinisher != address(0);

        if (params.swapRoute.router != address(0)) {
            // ---- With swap ------//

            // Sanity checks.
            require(address(params.swapRoute.tokenIn) == address(params.paymentToken), IKiraPayGateway.TokenMismatch());
            require(address(params.swapRoute.tokenOut) == address(invoice.toToken), IKiraPayGateway.TokenMismatch());

            // Validate the surplus recipient
            if (hasFastFinisher || invoice.finalCallData.length == 0) {
                require(
                    params.swapRoute.surplusRecipient == invoice.recipientAddress,
                    IKiraPayGateway.SurplusRecipientMismatch()
                );
            }

            if (hasFastFinisher) {
                // Repay the fast-finisher — no fee
                (, finalCallSuccess) = _swapAndRepayFF(
                    cfg,
                    params.paymentTokenPrice,
                    params.secondTokenPrice,
                    params.swapRoute,
                    params.availableAmount,
                    params.fastFinisher,
                    invoice.toAmount
                );
            } else {
                // Normal delivery: collect fee and run final call
                (, finalCallSuccess) = _swapAndSettle(
                    cfg,
                    params.paymentTokenPrice,
                    params.secondTokenPrice,
                    params.swapRoute,
                    params.availableAmount,
                    invoice.recipientAddress,
                    invoice.toAmount,
                    invoice.finalCallData,
                    invoice.accountId,
                    params.overheadFee
                );
            }

            // Set the payment token consumed.
            paymentTokenConsumed = params.swapRoute.amountIn;
        } else {
            // ---- No swap ------//

            // Collect the protocol fee (plus overhead) if no fast finisher.
            // isRouted derives from overheadFee presence: overhead implies routing occurred.
            uint256 netAmount = invoice.toAmount;
            if (!hasFastFinisher) {
                bool isRouted = params.overheadFee > 0;
                netAmount = collectFeeFromGateway(
                    cfg, invoice.toToken, invoice.toAmount, isRouted, invoice.accountId, params.overheadFee
                );
            }

            address target = hasFastFinisher ? params.fastFinisher : invoice.recipientAddress;
            bytes memory fc = hasFastFinisher ? bytes("") : invoice.finalCallData;

            // Deliver the funds to the recipient or to the payment handler.
            finalCallSuccess = deliver(cfg, invoice.toToken, target, fc, netAmount);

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

            // Swap on source side; output lands at gateway for bridging.
            (amountProcessed, finalCallSuccess) = _swapToBridge(
                cfg,
                params.paymentTokenPrice,
                params.secondTokenPrice,
                params.swapRoute,
                params.availableAmount,
                inAmount,
                true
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

            // Validate the surplus recipient
            if (hasFastFinisher || invoice.finalCallData.length == 0) {
                require(
                    swapRoute.surplusRecipient == invoice.recipientAddress, IKiraPayGateway.SurplusRecipientMismatch()
                );
            }

            if (hasFastFinisher) {
                // Repay the fast-finisher — no fee
                (, finalCallSuccess) = _swapAndRepayFF(
                    cfg,
                    bridgeTokenOutPrice,
                    toTokenPrice,
                    swapRoute,
                    params.availableAmount,
                    params.fastFinisher,
                    invoice.toAmount
                );
            } else {
                // Normal delivery: collect fee and run final call
                finalCallSuccess =
                    _swapAndSettleInvoiceClaim(cfg, invoice, params, bridgeTokenOutPrice, toTokenPrice, swapRoute);
            }
            paymentTokenConsumed = swapRoute.amountIn;
        } else {
            // ---- No swap ------//
            require(address(params.bridgeTokenOut.token) == address(invoice.toToken), IKiraPayGateway.TokenMismatch());

            if (params.fastFinisher != address(0)) {
                // Repay the fast finisher — no fee collection
                uint256 repayAmount =
                    params.availableAmount < invoice.toAmount ? params.availableAmount : invoice.toAmount;
                TokenUtils.transfer(invoice.toToken, payable(params.fastFinisher), repayAmount);
                paymentTokenConsumed = repayAmount;
                finalCallSuccess = true;
            } else {
                // isRouted = true: cross-chain bridging
                uint256 netAmount = collectFeeFromGateway(
                    cfg, invoice.toToken, invoice.toAmount, true, invoice.accountId, params.overheadFee
                );
                finalCallSuccess =
                    deliver(cfg, invoice.toToken, invoice.recipientAddress, invoice.finalCallData, netAmount);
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

            if (processParams.fastFinisher != address(0)) {
                require(
                    processParams.swapRoute.surplusRecipient == params.toAddress,
                    IKiraPayGateway.SurplusRecipientMismatch()
                );
                // Repay the fast-finisher — no fee
                (, finalCallSuccess) = _swapAndRepayFF(
                    cfg,
                    processParams.paymentTokenPrice,
                    processParams.secondTokenPrice,
                    processParams.swapRoute,
                    processParams.availableAmount,
                    processParams.fastFinisher,
                    0
                );
            } else {
                // Normal delivery: collect fee and run final call.
                // minSwapAmountOut = 0: send full swap output to recipient
                (, finalCallSuccess) = _swapAndSettle(
                    cfg,
                    processParams.paymentTokenPrice,
                    processParams.secondTokenPrice,
                    processParams.swapRoute,
                    processParams.availableAmount,
                    params.toAddress,
                    0,
                    params.finalCallData,
                    params.accountId,
                    processParams.overheadFee
                );
            }
        } else {
            // ---- No swap ------//

            // Collect the protocol fee (plus overhead) if no fast finisher.
            uint256 netAmount = processParams.availableAmount;
            if (processParams.fastFinisher == address(0)) {
                bool isRouted = processParams.overheadFee > 0;
                netAmount = collectFeeFromGateway(
                    cfg,
                    params.toToken,
                    processParams.availableAmount,
                    isRouted,
                    params.accountId,
                    processParams.overheadFee
                );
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

            // Swap on source side; output lands at gateway for bridging
            (amountProcessed, finalCallSuccess) = _swapToBridge(
                cfg,
                processParams.paymentTokenPrice,
                processParams.secondTokenPrice,
                processParams.swapRoute,
                processParams.availableAmount,
                0,
                false
            );

            // Set the bridge token and payment token consumed.
            bridgeToken = IERC20(bridgeTokenIn);
            paymentTokenConsumed = processParams.swapRoute.amountIn;
        } else {
            // ---- No swap ------//

            // Confirm no token mismatch.
            require(address(processParams.paymentToken) == bridgeTokenIn, IKiraPayGateway.TokenMismatch());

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
        SwapRoute calldata swapRoute,
        uint256 overheadFee
    ) public returns (bool finalCallSuccess) {
        if (swapRoute.router != address(0)) {
            // ---- With swap (bridge token != params.toToken) ------//
            // With FF: swap output goes to fast-finisher (no fee, no final call)
            // No FF: swap output goes to recipient (fee + final call)
            require(address(swapRoute.tokenIn) == address(deliverToken), IKiraPayGateway.TokenMismatch());
            require(address(swapRoute.tokenOut) == address(params.toToken), IKiraPayGateway.TokenMismatch());
            require(swapRoute.amountIn == bridgedAmount, IKiraPayGateway.NotPaidAmount());

            if (fastFinisher != address(0)) {
                // Repay the fast-finisher — no fee, capped at price floor.
                require(swapRoute.surplusRecipient == params.toAddress, IKiraPayGateway.SurplusRecipientMismatch());
                (, finalCallSuccess) =
                    _swapAndRepayFF(cfg, bridgeTokenOutPrice, toTokenPrice, swapRoute, bridgedAmount, fastFinisher, 0);
            } else {
                // Normal delivery: collect fee and run final call.
                finalCallSuccess = _swapAndSettleVaultClaim(
                    cfg, params, bridgedAmount, bridgeTokenOutPrice, toTokenPrice, swapRoute, overheadFee
                );
            }
        } else {
            // ---- No swap: tokens must match ------//

            require(address(deliverToken) == address(params.toToken), IKiraPayGateway.TokenMismatch());

            if (fastFinisher != address(0)) {
                // Repay the fast-finisher in params.toToken — no fee
                uint256 repayAmount = bridgedAmount < bridgeTokenOutAmount ? bridgedAmount : bridgeTokenOutAmount;
                TokenUtils.transfer(params.toToken, payable(fastFinisher), repayAmount);
                uint256 surplus = bridgedAmount - repayAmount;
                if (surplus > 0) {
                    TokenUtils.transfer(params.toToken, payable(params.toAddress), surplus);
                }
                finalCallSuccess = true;
            } else {
                // isRouted = true: cross-chain bridging
                uint256 netAmount =
                    collectFeeFromGateway(cfg, params.toToken, bridgedAmount, true, params.accountId, overheadFee);
                finalCallSuccess = deliver(cfg, params.toToken, params.toAddress, params.finalCallData, netAmount);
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

    /// @notice Collects the protocol fee plus relayer overhead from the gateway.
    /// @param overheadFee Swap/bridge cost estimate added on top of the bps protocol fee.
    function collectFeeFromGateway(
        GatewayConfig memory cfg,
        IERC20 token,
        uint256 amountBeforeFee,
        bool isRouted,
        bytes32 accountId,
        uint256 overheadFee
    ) internal returns (uint256 netAmount) {
        netAmount = amountBeforeFee;
        if (address(cfg.feeManager) == address(0)) {
            require(overheadFee == 0, IKiraPayGateway.FeeManagerNotSet());
            return netAmount;
        }
        // compute the protocol fee
        uint256 protocolFee = cfg.feeManager.computeFee(amountBeforeFee, isRouted, accountId);
        uint256 fee = protocolFee + overheadFee;
        if (fee == 0) return netAmount;
        require(fee < amountBeforeFee, IKiraPayGateway.FeeTooHigh());
        TokenUtils.transfer(token, payable(address(cfg.feeManager)), fee);
        emit IKiraPayGateway.FeeCollected(address(token), protocolFee, overheadFee);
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

    /* ================ Private swap helpers ================ */

    function _validateSwapInputs(
        GatewayConfig memory cfg,
        PriceData calldata sellPrice,
        PriceData calldata buyPrice,
        SwapRoute calldata route,
        uint256 availableAmount
    ) private view {
        require(cfg.pricer.validatePrice(sellPrice), IKiraPayGateway.InvalidPrice());
        require(cfg.pricer.validatePrice(buyPrice), IKiraPayGateway.InvalidPrice());
        require(availableAmount >= route.amountIn, IKiraPayGateway.InsufficientAmount());
        require(address(route.tokenOut) == address(buyPrice.token), IKiraPayGateway.TokenMismatch());
    }

    /// @dev Source-side bridge swap: output lands at gateway, no fee, no final call.
    /// @param isInvoice true for invoice paths — caps the gateway transfer at minSwapAmountOut and
    ///                  routes swap surplus to swapRoute.surplusRecipient (user). false for vault
    ///                  paths — sweeps the full swap output to the gateway with no surplus split.
    function _swapToBridge(
        GatewayConfig memory cfg,
        PriceData calldata sellPrice,
        PriceData calldata buyPrice,
        SwapRoute calldata route,
        uint256 availableAmount,
        uint256 minSwapAmountOut,
        bool isInvoice
    ) private returns (uint256 amountProcessed, bool success) {
        _validateSwapInputs(cfg, sellPrice, buyPrice, route, availableAmount);
        minSwapAmountOut = _resolveMinSwapAmountOut(cfg, sellPrice, buyPrice, route.amountIn, minSwapAmountOut);
        TokenUtils.transfer(route.tokenIn, payable(address(cfg.executor)), route.amountIn);
        (amountProcessed, success) = cfg.executor
            .swapAndTransfer(
                IKiraSwapExecutor.SwapAndTransferParams({
                    route: route,
                    minSwapAmountOut: minSwapAmountOut,
                    recipient: address(this),
                    finalCallData: bytes(""),
                    isInvoice: isInvoice,
                    collectFee: false,
                    accountId: bytes32(0),
                    overheadFee: 0
                })
            );
    }

    /// @dev Swap and repay a fast-finisher: capped output, no fee, no final call.
    /// @dev `isInvoice` her means: cap the transfer at `minSwapAmountOut` and
    ///      sweep any surplus to `surplusRecipient`. Both invoices and vaults isInvoice = true.
    function _swapAndRepayFF(
        GatewayConfig memory cfg,
        PriceData calldata sellPrice,
        PriceData calldata buyPrice,
        SwapRoute calldata route,
        uint256 availableAmount,
        address fastFinisher,
        uint256 minSwapAmountOut
    ) private returns (uint256 amountProcessed, bool success) {
        _validateSwapInputs(cfg, sellPrice, buyPrice, route, availableAmount);
        minSwapAmountOut = _resolveMinSwapAmountOut(cfg, sellPrice, buyPrice, route.amountIn, minSwapAmountOut);
        TokenUtils.transfer(route.tokenIn, payable(address(cfg.executor)), route.amountIn);
        (amountProcessed, success) = cfg.executor
            .swapAndTransfer(
                IKiraSwapExecutor.SwapAndTransferParams({
                    route: route,
                    minSwapAmountOut: minSwapAmountOut,
                    recipient: fastFinisher,
                    finalCallData: bytes(""),
                    isInvoice: true,
                    collectFee: false,
                    accountId: bytes32(0),
                    overheadFee: 0
                })
            );
    }

    /// @dev Swap, collect fee + overhead, and deliver to recipient.
    /// @param minSwapAmountOut Pass `toAmount` for invoice paths (caps output); 0 for vault paths (sends full balance).
    function _swapAndSettle(
        GatewayConfig memory cfg,
        PriceData calldata sellPrice,
        PriceData calldata buyPrice,
        SwapRoute calldata route,
        uint256 availableAmount,
        address recipient,
        uint256 minSwapAmountOut,
        bytes memory finalCallData,
        bytes32 accountId,
        uint256 overheadFee
    ) private returns (uint256 amountProcessed, bool success) {
        _validateSwapInputs(cfg, sellPrice, buyPrice, route, availableAmount);
        // Capture invoice intent before _resolveMinSwapAmountOut overwrites minSwapAmountOut
        // with the price-derived floor: 0 means vault (full balance), >0 means invoice (cap at amount).
        bool isInvoice = minSwapAmountOut > 0;
        minSwapAmountOut = _resolveMinSwapAmountOut(cfg, sellPrice, buyPrice, route.amountIn, minSwapAmountOut);
        TokenUtils.transfer(route.tokenIn, payable(address(cfg.executor)), route.amountIn);
        (amountProcessed, success) = cfg.executor
            .swapAndTransfer(
                IKiraSwapExecutor.SwapAndTransferParams({
                    route: route,
                    minSwapAmountOut: minSwapAmountOut,
                    recipient: recipient,
                    finalCallData: finalCallData,
                    isInvoice: isInvoice,
                    collectFee: true,
                    accountId: accountId,
                    overheadFee: overheadFee
                })
            );
    }

    /// @dev Invoice bridge-claim settle path (no fast-finisher): collect fee + overhead, deliver to recipient.
    function _swapAndSettleInvoiceClaim(
        GatewayConfig memory cfg,
        Invoice calldata invoice,
        ClaimInvoiceBridgedParams calldata params,
        PriceData calldata sellPrice,
        PriceData calldata buyPrice,
        SwapRoute calldata route
    ) private returns (bool success) {
        _validateSwapInputs(cfg, sellPrice, buyPrice, route, params.availableAmount);
        uint256 minOut = _resolveMinSwapAmountOut(cfg, sellPrice, buyPrice, route.amountIn, invoice.toAmount);
        TokenUtils.transfer(route.tokenIn, payable(address(cfg.executor)), route.amountIn);
        (, success) = cfg.executor
            .swapAndTransfer(
                IKiraSwapExecutor.SwapAndTransferParams({
                    route: route,
                    minSwapAmountOut: minOut,
                    recipient: invoice.recipientAddress,
                    finalCallData: invoice.finalCallData,
                    isInvoice: true,
                    collectFee: true,
                    accountId: invoice.accountId,
                    overheadFee: params.overheadFee
                })
            );
    }

    /// @dev Vault bridge-claim settle path: collect fee + overhead, deliver full swap output.
    function _swapAndSettleVaultClaim(
        GatewayConfig memory cfg,
        ReusableVaultParams calldata params,
        uint256 bridgedAmount,
        PriceData calldata sellPrice,
        PriceData calldata buyPrice,
        SwapRoute calldata route,
        uint256 overheadFee
    ) private returns (bool success) {
        _validateSwapInputs(cfg, sellPrice, buyPrice, route, bridgedAmount);
        uint256 minOut = _resolveMinSwapAmountOut(cfg, sellPrice, buyPrice, route.amountIn, 0);
        TokenUtils.transfer(route.tokenIn, payable(address(cfg.executor)), route.amountIn);
        (, success) = cfg.executor
            .swapAndTransfer(
                IKiraSwapExecutor.SwapAndTransferParams({
                    route: route,
                    minSwapAmountOut: minOut,
                    recipient: params.toAddress,
                    finalCallData: params.finalCallData,
                    isInvoice: false,
                    collectFee: true,
                    accountId: params.accountId,
                    overheadFee: overheadFee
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
        TokenAmount memory minOut = SwapMath.computeMinSwapOutput(sellPrice, buyPrice, amountIn, cfg.defaultSlippageBps);
        if (minSwapAmountOut == 0) return minOut.amount;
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
