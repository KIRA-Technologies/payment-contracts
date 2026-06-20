// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

import {IKiraPayGateway, InvoiceState, PaymentLifecycleStage} from "../../src/interfaces/IKiraPayGateway.sol";
import {Invoice, SwapRoute, ClaimInvoiceParams, ProcessInvoiceParams} from "../../src/libraries/KiraPayTypes.sol";
import {TokenAmount} from "../../src/libraries/TokenUtils.sol";
import {PriceData} from "../../src/interfaces/IKiraPayPricer.sol";

import {BaseTest} from "../base/BaseTest.t.sol";
import {MockPaymentHandler} from "../base/MockContracts.sol";

/// @notice Integration tests for same-chain invoice payment flows.
contract InvoiceSameChainTest is BaseTest {
    struct RoutedFeeAmounts {
        uint256 amountIn;
        uint256 toAmount;
        uint256 amountOut;
        uint256 expectedFee;
    }

    struct RoutedFeeBalances {
        uint256 gatewayBefore;
        uint256 recipientBefore;
        uint256 refundBefore;
        uint256 collectorBefore;
    }

    /* ================ processInvoice — same chain, no swap ================ */

    function test_processInvoice_sameChain_noSwap_erc20_basic() public {
        uint256 toAmount = 100e6;
        Invoice memory invoice = _makeInvoice(usdc, toAmount);

        // Payer deposits exactly toAmount (no fee configured)
        _depositToInvoice(invoice, usdc, toAmount);

        uint256 recipientBefore = usdc.balanceOf(RECIPIENT);
        uint256 gatewayBefore = usdc.balanceOf(address(gateway));

        // Verify that the invoic is UNSEEN
        assertEq(uint256(gateway.invoiceStates(keccak256(abi.encode(invoice)))), uint256(InvoiceState.UNSEEN));

        vm.prank(RELAYER);
        gateway.processInvoice(
            invoice, _defaultProcessInvoiceParams(usdc, _invoiceAttestation(invoice, block.timestamp + 365 days))
        );

        assertEq(usdc.balanceOf(RECIPIENT), recipientBefore + toAmount);
        assertEq(usdc.balanceOf(address(gateway)), gatewayBefore);
    }

    function test_processInvoice_sameChain_noSwap_setsStateComplete() public {
        uint256 toAmount = 100e6;
        Invoice memory invoice = _makeInvoice(usdc, toAmount);
        bytes32 invoiceHash = keccak256(abi.encode(invoice));
        _depositToInvoice(invoice, usdc, toAmount);

        assertEq(uint256(gateway.invoiceStates(invoiceHash)), uint256(InvoiceState.UNSEEN));

        vm.prank(RELAYER);
        gateway.processInvoice(
            invoice, _defaultProcessInvoiceParams(usdc, _invoiceAttestation(invoice, block.timestamp + 365 days))
        );

        assertEq(uint256(gateway.invoiceStates(invoiceHash)), uint256(InvoiceState.COMPLETE));
    }

    function test_processInvoice_sameChain_noSwap_emitsEvent() public {
        uint256 toAmount = 100e6;
        Invoice memory invoice = _makeInvoice(usdc, toAmount);
        bytes32 invoiceHash = keccak256(abi.encode(invoice));
        _depositToInvoice(invoice, usdc, toAmount);

        vm.prank(RELAYER);
        vm.expectEmit(true, true, true, true);
        emit IKiraPayGateway.InvoiceLifecycleUpdated(
            invoiceHash, PaymentLifecycleStage.PROCESSED_SAME_CHAIN, ACCOUNT_ID, true
        );
        gateway.processInvoice(
            invoice, _defaultProcessInvoiceParams(usdc, _invoiceAttestation(invoice, block.timestamp + 365 days))
        );
    }

    function test_processInvoice_sameChain_noSwap_surplusToRefund() public {
        uint256 toAmount = 100e6;
        uint256 deposit = 150e6; // 50e6 surplus
        Invoice memory invoice = _makeInvoice(usdc, toAmount);
        _depositToInvoice(invoice, usdc, deposit);

        uint256 recipientBefore = usdc.balanceOf(RECIPIENT);
        uint256 refundBefore = usdc.balanceOf(REFUND_ADDR);

        vm.prank(RELAYER);
        gateway.processInvoice(
            invoice, _defaultProcessInvoiceParams(usdc, _invoiceAttestation(invoice, block.timestamp + 365 days))
        );

        // Recipient gets toAmount, surplus goes to refundAddress
        assertEq(usdc.balanceOf(RECIPIENT) - recipientBefore, toAmount);
        assertEq(usdc.balanceOf(REFUND_ADDR), refundBefore + 50e6);
    }

    function test_processInvoice_sameChain_noSwap_ethPayment() public {
        uint256 toAmount = 1 ether;
        Invoice memory invoice = Invoice({
            toChainId: block.chainid,
            accountId: ACCOUNT_ID,
            recipientAddress: RECIPIENT,
            toToken: IERC20(address(0)),
            toAmount: toAmount,
            refundAddress: REFUND_ADDR,
            nonce: 1,
            expiresAt: block.timestamp + 1 hours,
            finalCallData: ""
        });

        _depositEthToInvoice(invoice, toAmount);

        uint256 recipientBefore = RECIPIENT.balance;

        vm.prank(RELAYER);
        gateway.processInvoice(
            invoice,
            _defaultProcessInvoiceParams(IERC20(address(0)), _invoiceAttestation(invoice, block.timestamp + 365 days))
        );

        assertEq(RECIPIENT.balance, recipientBefore + toAmount);
    }

    /* ================ processInvoice — same chain, with swap ================ */

    function test_processInvoice_sameChain_withSwap_erc20() public {
        uint256 amountIn = 1e18; // 1 WETH
        uint256 toAmount = 2990e6; // 2990 USDC
        uint256 amountOut = 3000e6; // router gives 3000 USDC (surplus = 10e6)

        Invoice memory invoice = _makeInvoice(usdc, toAmount);
        _depositToInvoice(invoice, weth, amountIn);
        uint256 wethVaultBefore = weth.balanceOf(invoiceFactory.getInvoiceAddress(invoice));
        uint256 recipientBefore = usdc.balanceOf(RECIPIENT);

        _processInvoiceWethToUsdc(invoice, amountIn, amountOut);

        // Recipient should get at least toAmount
        assertGe(usdc.balanceOf(RECIPIENT) - recipientBefore, toAmount);
        // WETH vault is empty
        assertEq(weth.balanceOf(invoiceFactory.getInvoiceAddress(invoice)), wethVaultBefore - amountIn);
    }

    function test_processInvoice_sameChain_withSwap_setsStateComplete() public {
        uint256 amountIn = 1e18;
        uint256 toAmount = 2990e6;
        Invoice memory invoice = _makeInvoice(usdc, toAmount);
        bytes32 invoiceHash = keccak256(abi.encode(invoice));

        _depositToInvoice(invoice, weth, amountIn);
        _processInvoiceWethToUsdc(invoice, amountIn, 3000e6);

        assertEq(uint256(gateway.invoiceStates(invoiceHash)), uint256(InvoiceState.COMPLETE));
    }

    function test_processInvoice_sameChain_withSwap_withFinalCall() public {
        uint256 amountIn = 1e18;
        uint256 toAmount = 2990e6;
        Invoice memory invoice = _makeInvoice(usdc, toAmount);

        // Encode finalCallData
        bytes memory handlerCalldata = abi.encodeCall(MockPaymentHandler.handleERC20, (usdc, toAmount, ""));
        invoice.finalCallData = abi.encode(address(mockHandler), handlerCalldata);

        _depositToInvoice(invoice, weth, amountIn);
        uint256 handlerBefore = usdc.balanceOf(address(mockHandler));

        vm.prank(RELAYER);
        gateway.processInvoice(
            invoice,
            _processInvoiceParams(
                weth,
                TokenAmount({token: IERC20(address(0)), amount: 0}),
                0,
                _makePriceData(address(weth), ETH_PRICE),
                _makePriceData(address(usdc), USDC_PRICE),
                _makeSwapRoute(weth, amountIn, usdc, 3000e6),
                "",
                _invoiceAttestation(invoice, block.timestamp + 365 days)
            )
        );

        // Handler received the tokens
        assertGe(usdc.balanceOf(address(mockHandler)) - handlerBefore, toAmount);
    }

    function test_processInvoice_sameChain_withSwap_nativeEthToErc20() public {
        uint256 amountIn = 1e18; // 1 ETH
        uint256 toAmount = 2990e6; // 2990 USDC required by invoice
        uint256 amountOut = 3000e6; // router pays out 3000 USDC (10 USDC surplus)

        Invoice memory invoice = _makeInvoice(usdc, toAmount);
        _depositEthToInvoice(invoice, amountIn);

        uint256 recipientBefore = usdc.balanceOf(RECIPIENT);
        uint256 refundBefore = usdc.balanceOf(REFUND_ADDR);

        // Build the ETH → USDC calldata that exercises the native-ETH branch:
        //   (bool success,) = params.route.router.call{value: params.route.amountIn}(params.route.data)
        bytes memory swapData = mockRouter.buildSwapEthData(address(usdc), amountOut);
        SwapRoute memory route = SwapRoute({
            router: address(mockRouter),
            data: swapData,
            tokenIn: IERC20(address(0)), // native ETH — triggers the {value: amountIn} branch
            amountIn: amountIn,
            tokenOut: usdc,
            surplusRecipient: RECIPIENT // no fast-finisher: surplus goes to invoice recipient
        });

        PriceData memory ethPrice = _makePriceData(address(0), ETH_PRICE);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);
        bytes memory attestation = _invoiceAttestation(invoice, block.timestamp + 365 days);

        vm.prank(RELAYER);
        gateway.processInvoice(
            invoice,
            _processInvoiceParams(
                IERC20(address(0)), // paymentToken = native ETH
                TokenAmount({token: IERC20(address(0)), amount: 0}),
                0,
                ethPrice,
                usdcPrice,
                route,
                "",
                attestation
            )
        );

        // Recipient receives full swap output (toAmount + surplus); refund address gets nothing
        assertEq(usdc.balanceOf(RECIPIENT) - recipientBefore, amountOut);
        assertEq(usdc.balanceOf(REFUND_ADDR) - refundBefore, 0);
    }

    function test_processInvoice_sameChain_noSwap_withFinalCall() public {
        uint256 toAmount = 100e6;
        bytes memory handlerCalldata = abi.encodeCall(MockPaymentHandler.handleERC20, (usdc, toAmount, ""));
        bytes memory finalCallData = abi.encode(address(mockHandler), handlerCalldata);
        uint256 handlerBalanceBefore = usdc.balanceOf(address(mockHandler));

        Invoice memory invoice = Invoice({
            toChainId: block.chainid,
            accountId: ACCOUNT_ID,
            recipientAddress: RECIPIENT,
            toToken: usdc,
            toAmount: toAmount,
            refundAddress: REFUND_ADDR,
            nonce: 2,
            expiresAt: block.timestamp + 1 hours,
            finalCallData: finalCallData
        });

        _depositToInvoice(invoice, usdc, toAmount);

        vm.prank(RELAYER);
        gateway.processInvoice(
            invoice, _defaultProcessInvoiceParams(usdc, _invoiceAttestation(invoice, block.timestamp + 365 days))
        );

        assertEq(usdc.balanceOf(address(mockHandler)) - handlerBalanceBefore, toAmount);
    }

    /* ================ processInvoice — error cases ================ */

    function test_processInvoice_expired_reverts() public {
        Invoice memory invoice = _makeExpiredInvoice(usdc, 100e6);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.InvoiceExpired.selector);
        gateway.processInvoice(
            invoice, _defaultProcessInvoiceParams(usdc, _invoiceAttestation(invoice, block.timestamp + 365 days))
        );
    }

    function test_processInvoice_alreadyProcessed_reverts() public {
        Invoice memory invoice = _makeInvoice(usdc, 100e6);
        _depositToInvoice(invoice, usdc, 100e6);

        vm.prank(RELAYER);
        gateway.processInvoice(
            invoice, _defaultProcessInvoiceParams(usdc, _invoiceAttestation(invoice, block.timestamp + 365 days))
        );

        // Deposit again and try to process again
        _depositToInvoice(invoice, usdc, 100e6);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.InvoiceAlreadyProcessed.selector);
        gateway.processInvoice(
            invoice, _defaultProcessInvoiceParams(usdc, _invoiceAttestation(invoice, block.timestamp + 365 days))
        );
    }

    function test_processInvoice_zeroAmount_reverts() public {
        Invoice memory invoice = _makeInvoice(usdc, 100e6);
        // No deposit → amount = 0

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.ZeroAmount.selector);
        gateway.processInvoice(
            invoice, _defaultProcessInvoiceParams(usdc, _invoiceAttestation(invoice, block.timestamp + 365 days))
        );
    }

    function test_processInvoice_zeroToAmount_reverts() public {
        // invoice.toAmount = 0 → ZeroAmount in validateInvoice (distinct from empty-vault ZeroAmount above)
        Invoice memory invoice = _makeInvoice(usdc, 0);
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.ZeroAmount.selector);
        gateway.processInvoice(
            invoice, _defaultProcessInvoiceParams(usdc, _invoiceAttestation(invoice, block.timestamp + 365 days))
        );
    }

    function test_processInvoice_zeroExpiry_reverts() public {
        Invoice memory invoice = _makeInvoice(usdc, 100e6);
        invoice.expiresAt = 0;

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.InvalidExpiry.selector);
        gateway.processInvoice(
            invoice, _defaultProcessInvoiceParams(usdc, _invoiceAttestation(invoice, block.timestamp + 365 days))
        );
    }

    function test_processInvoice_invalidRecipient_reverts() public {
        // recipientAddress = address(0)
        Invoice memory invoice = _makeInvoice(usdc, 100e6);
        invoice.recipientAddress = address(0);
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.InvalidRecipient.selector);
        gateway.processInvoice(
            invoice, _defaultProcessInvoiceParams(usdc, _invoiceAttestation(invoice, block.timestamp + 365 days))
        );

        // refundAddress = address(0)
        invoice = _makeInvoice(usdc, 100e6);
        invoice.refundAddress = address(0);
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.InvalidRecipient.selector);
        gateway.processInvoice(
            invoice, _defaultProcessInvoiceParams(usdc, _invoiceAttestation(invoice, block.timestamp + 365 days))
        );
    }

    function test_processInvoice_tokenMismatch_noSwapNoSameToken_reverts() public {
        Invoice memory invoice = _makeInvoice(usdc, 100e6);
        _depositToInvoice(invoice, weth, 1e18);

        // No swap, but paymentToken != toToken → TokenMismatch
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.TokenMismatch.selector);
        gateway.processInvoice(
            invoice, _defaultProcessInvoiceParams(weth, _invoiceAttestation(invoice, block.timestamp + 365 days))
        );
    }

    function test_processInvoice_withSwap_tokenMismatch_reverts() public {
        uint256 amountIn = 1e18;
        Invoice memory invoice = _makeInvoice(usdc, 2990e6);
        _depositToInvoice(invoice, weth, amountIn);

        // swapRoute.tokenIn != paymentToken
        _assertSwapTokenInMismatch(invoice, amountIn);

        // swapRoute.tokenOut != invoice.toToken
        _assertSwapTokenOutMismatch(invoice, amountIn);

        // route tokens correct, buyPrice.token != route.tokenOut → TokenMismatch in _handleSwapAndFinalCall
        _assertHandleSwapBuyPriceTokenMismatch(invoice, amountIn);
    }

    function _assertSwapTokenInMismatch(Invoice memory invoice, uint256 amountIn) internal {
        SwapRoute memory route = _makeSwapRoute(usdc, amountIn, usdc, 2990e6);
        PriceData memory wethPrice = _makePriceData(address(weth), ETH_PRICE);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);
        bytes memory attestation = _invoiceAttestation(invoice, block.timestamp + 365 days);
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.TokenMismatch.selector);
        gateway.processInvoice(
            invoice,
            _processInvoiceParams(
                weth,
                TokenAmount({token: IERC20(address(0)), amount: 0}),
                0,
                wethPrice,
                usdcPrice,
                route,
                "",
                attestation
            )
        );
    }

    function _assertSwapTokenOutMismatch(Invoice memory invoice, uint256 amountIn) internal {
        SwapRoute memory route = _makeSwapRoute(weth, amountIn, bridgeToken, 2990e6);
        PriceData memory wethPrice = _makePriceData(address(weth), ETH_PRICE);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);
        bytes memory attestation = _invoiceAttestation(invoice, block.timestamp + 365 days);
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.TokenMismatch.selector);
        gateway.processInvoice(
            invoice,
            _processInvoiceParams(
                weth,
                TokenAmount({token: IERC20(address(0)), amount: 0}),
                0,
                wethPrice,
                usdcPrice,
                route,
                "",
                attestation
            )
        );
    }

    function test_processInvoice_withSwap_invalidPrice_reverts() public {
        vm.warp(block.timestamp + MAX_PRICE_AGE + 10); // ensure _makeStalePrice doesn't underflow
        uint256 amountIn = 1e18;
        Invoice memory invoice = _makeInvoice(usdc, 2990e6);
        _depositToInvoice(invoice, weth, amountIn);

        // stale paymentTokenPrice → InvalidPrice
        _assertHandleSwapInvalidSellPrice(invoice, amountIn);

        // valid paymentTokenPrice, stale secondTokenPrice → InvalidPrice
        _assertHandleSwapInvalidBuyPrice(invoice, amountIn);
    }

    function test_processInvoice_withSwap_relayerGapCoversShortfall_succeeds() public {
        // Phase 1 gap mechanism: when swapRoute.amountIn > vault balance, the difference
        // is pulled atomically from the relayer (msg.sender) via transferFrom.
        _processInvoice_gap_helper();
    }

    function _processInvoice_gap_helper() internal {
        uint256 deposit = 0.5e18;
        uint256 routeAmountIn = 1e18; // gap = 0.5 WETH from relayer
        Invoice memory invoice = _makeInvoice(usdc, 2990e6);
        _depositToInvoice(invoice, weth, deposit);

        uint256 relayerBalBefore = weth.balanceOf(RELAYER);

        vm.prank(RELAYER);
        gateway.processInvoice(
            invoice,
            _processInvoiceParams(
                weth,
                TokenAmount({token: IERC20(address(0)), amount: 0}),
                0,
                _makePriceData(address(weth), ETH_PRICE),
                _makePriceData(address(usdc), USDC_PRICE),
                _makeSwapRoute(weth, routeAmountIn, usdc, 2990e6, RECIPIENT),
                "",
                _invoiceAttestation(invoice, block.timestamp + 365 days)
            )
        );

        assertEq(weth.balanceOf(RELAYER), relayerBalBefore - (routeAmountIn - deposit), "relayer gap not pulled");
    }

    function test_processInvoice_slippageTooHigh_reverts() public {
        // SlippageTooHigh triggers when invoice.toAmount < price-derived minimum output.
        // 1 WETH at $3000 with 1% slippage → min 2970 USDC.
        // Setting invoice.toAmount = 100 USDC means the relayer accepts 96.7% slippage → rejected.
        uint256 amountIn = 1e18;
        Invoice memory invoice = _makeInvoice(usdc, 100e6);
        _depositToInvoice(invoice, weth, amountIn);

        SwapRoute memory route = _makeSwapRoute(weth, amountIn, usdc, 100e6, RECIPIENT);
        PriceData memory wethPrice = _makePriceData(address(weth), ETH_PRICE);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.SlippageTooHigh.selector);
        gateway.processInvoice(
            invoice,
            _processInvoiceParams(
                weth,
                TokenAmount({token: IERC20(address(0)), amount: 0}),
                0,
                wethPrice,
                usdcPrice,
                route,
                "",
                _invoiceAttestation(invoice, block.timestamp + 365 days)
            )
        );
    }

    /* ================ fastFinishInvoice ================ */

    function test_fastFinishInvoice_success() public {
        uint256 toAmount = 100e6;
        Invoice memory invoice = _makeInvoice(usdc, toAmount);
        bytes32 invoiceHash = keccak256(abi.encode(invoice));

        // Relayer funds recipient immediately
        uint256 recipientBefore = usdc.balanceOf(RECIPIENT);

        vm.prank(RELAYER);
        vm.expectEmit(true, true, true, false);
        emit IKiraPayGateway.InvoiceLifecycleUpdated(
            invoiceHash, PaymentLifecycleStage.FAST_FINISHED, ACCOUNT_ID, false
        );
        gateway.fastFinishInvoice(invoice, _invoiceAttestation(invoice, block.timestamp + 365 days), 0);

        // Recipient received payment from relayer
        assertEq(usdc.balanceOf(RECIPIENT), recipientBefore + toAmount);
        // Relayer recorded as fast finisher
        assertEq(gateway.invoiceFastFinisher(invoiceHash), RELAYER);
    }

    function test_fastFinishInvoice_setsFastFinisher() public {
        Invoice memory invoice = _makeInvoice(usdc, 100e6);
        bytes32 invoiceHash = keccak256(abi.encode(invoice));

        vm.prank(RELAYER);
        gateway.fastFinishInvoice(invoice, _invoiceAttestation(invoice, block.timestamp + 365 days), 0);

        assertEq(gateway.invoiceFastFinisher(invoiceHash), RELAYER);
    }

    function test_fastFinishInvoice_wrongChain_reverts() public {
        // Invoice for a different chain
        Invoice memory invoice = _makeCrossChainInvoice(usdc, 100e6);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.WrongChain.selector);
        gateway.fastFinishInvoice(invoice, _invoiceAttestation(invoice, block.timestamp + 365 days), 0);
    }

    function test_fastFinishInvoice_expired_reverts() public {
        Invoice memory invoice = _makeExpiredInvoice(usdc, 100e6);
        // Force expiresAt to something valid but then warp past it
        invoice.toChainId = block.chainid;
        invoice.expiresAt = block.timestamp + 1;
        vm.warp(invoice.expiresAt);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.InvoiceExpired.selector);
        gateway.fastFinishInvoice(invoice, _invoiceAttestation(invoice, block.timestamp + 365 days), 0);
    }

    function test_fastFinishInvoice_alreadyFastFinished_reverts() public {
        Invoice memory invoice = _makeInvoice(usdc, 100e6);

        vm.prank(RELAYER);
        gateway.fastFinishInvoice(invoice, _invoiceAttestation(invoice, block.timestamp + 365 days), 0);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.InvoiceAlreadyFastFinished.selector);
        gateway.fastFinishInvoice(invoice, _invoiceAttestation(invoice, block.timestamp + 365 days), 0);
    }

    function test_fastFinishInvoice_alreadyClaimed_reverts() public {
        Invoice memory invoice = _makeInvoice(usdc, 100e6);

        // Manually fund vault and process (mark as COMPLETE)
        _depositToInvoice(invoice, usdc, 100e6);
        vm.prank(RELAYER);
        gateway.processInvoice(
            invoice, _defaultProcessInvoiceParams(usdc, _invoiceAttestation(invoice, block.timestamp + 365 days))
        );

        // Now fastFinish should fail because it's already COMPLETE
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.InvoiceAlreadyClaimed.selector);
        gateway.fastFinishInvoice(invoice, _invoiceAttestation(invoice, block.timestamp + 365 days), 0);
    }

    /* ================ claimInvoice — no fast finish ================ */

    function test_claimInvoice_noSwap_noFastFinish_delivers() public {
        uint256 toAmount = 100e6;
        Invoice memory invoice = _makeInvoice(usdc, toAmount);
        bytes32 invoiceHash = keccak256(abi.encode(invoice));

        // Simulate bridge delivery: fund the invoice vault
        address vaultAddr = invoiceFactory.getInvoiceAddress(invoice);
        _deal(usdc, vaultAddr, toAmount);

        uint256 recipientBefore = usdc.balanceOf(RECIPIENT);

        vm.prank(RELAYER);
        vm.expectEmit(true, true, true, false);
        emit IKiraPayGateway.InvoiceLifecycleUpdated(invoiceHash, PaymentLifecycleStage.CLAIMED, ACCOUNT_ID, false);
        gateway.claimInvoice(
            invoice,
            ClaimInvoiceParams({
                bridgeTokenOut: TokenAmount({token: usdc, amount: toAmount}),
                bridgeTokenOutPrice: _emptyPriceData(),
                toTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                overheadFee: 0,
                attestation: _invoiceAttestation(invoice, block.timestamp + 365 days)
            })
        );

        assertEq(usdc.balanceOf(RECIPIENT), recipientBefore + toAmount);
        assertEq(uint256(gateway.invoiceStates(invoiceHash)), uint256(InvoiceState.COMPLETE));
    }

    function test_claimInvoice_withFastFinish_repaysRelayer() public {
        uint256 toAmount = 100e6;
        Invoice memory invoice = _makeInvoice(usdc, toAmount);

        // Fast-finish first
        vm.prank(RELAYER);
        gateway.fastFinishInvoice(invoice, _invoiceAttestation(invoice, block.timestamp + 365 days), 0);

        // Bridge delivers funds to vault
        address vaultAddr = invoiceFactory.getInvoiceAddress(invoice);
        _deal(usdc, vaultAddr, toAmount);

        uint256 relayerBefore = usdc.balanceOf(RELAYER);

        vm.prank(RELAYER);
        gateway.claimInvoice(
            invoice,
            ClaimInvoiceParams({
                bridgeTokenOut: TokenAmount({token: usdc, amount: toAmount}),
                bridgeTokenOutPrice: _emptyPriceData(),
                toTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                overheadFee: 0,
                attestation: _invoiceAttestation(invoice, block.timestamp + 365 days)
            })
        );

        // Relayer gets repaid the bridged funds
        assertEq(usdc.balanceOf(RELAYER), relayerBefore + toAmount);
    }

    function test_claimInvoice_withSwap_delivers() public {
        uint256 bridgeAmount = 3000e6; // USDC delivered by bridge
        uint256 swapAmountOut = 1e18; // 1 WETH

        // Invoice wants 1 WETH (expressed in WETH's 18-decimal units)
        Invoice memory invoice = Invoice({
            toChainId: block.chainid,
            accountId: ACCOUNT_ID,
            recipientAddress: RECIPIENT,
            toToken: weth,
            toAmount: swapAmountOut,
            refundAddress: REFUND_ADDR,
            nonce: 1,
            expiresAt: block.timestamp + 1 hours,
            finalCallData: ""
        });

        // Fund vault with bridge token (USDC) as if bridge delivered it
        address vaultAddr = invoiceFactory.getInvoiceAddress(invoice);
        _deal(usdc, vaultAddr, bridgeAmount);

        SwapRoute memory route = _makeSwapRoute(usdc, bridgeAmount, weth, swapAmountOut, RECIPIENT);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);
        PriceData memory wethPrice = _makePriceData(address(weth), ETH_PRICE);

        uint256 recipientWethBefore = weth.balanceOf(RECIPIENT);

        vm.prank(RELAYER);
        gateway.claimInvoice(
            invoice,
            ClaimInvoiceParams({
                bridgeTokenOut: TokenAmount({token: usdc, amount: bridgeAmount}),
                bridgeTokenOutPrice: usdcPrice,
                toTokenPrice: wethPrice,
                swapRoute: route,
                overheadFee: 0,
                attestation: _invoiceAttestation(invoice, block.timestamp + 365 days)
            })
        );

        assertGe(weth.balanceOf(RECIPIENT), recipientWethBefore + swapAmountOut);
    }

    function test_claimInvoice_withSwap_tokenMismatch_reverts() public {
        uint256 bridgeAmount = 3000e6;
        uint256 swapAmountOut = 1e18;

        Invoice memory invoice = Invoice({
            toChainId: block.chainid,
            accountId: ACCOUNT_ID,
            recipientAddress: RECIPIENT,
            toToken: weth,
            toAmount: swapAmountOut,
            refundAddress: REFUND_ADDR,
            nonce: 1,
            expiresAt: block.timestamp + 1 hours,
            finalCallData: ""
        });

        // One deposit covers both assertions — each revert rolls back the sweep.
        _deal(usdc, invoiceFactory.getInvoiceAddress(invoice), bridgeAmount);

        // swapRoute.tokenIn != bridgeTokenOut.token
        _assertClaimSwapTokenInMismatch(invoice, bridgeAmount);

        // swapRoute.tokenOut != invoice.toToken
        _assertClaimSwapTokenOutMismatch(invoice, bridgeAmount);
    }

    function test_claimInvoice_noSwap_bridgeTokenMismatch_reverts() public {
        uint256 bridgeAmount = 100e6;
        // invoice.toToken = usdc, bridgeTokenOut.token = weth → TokenMismatch in no-swap branch
        Invoice memory invoice = _makeInvoice(usdc, bridgeAmount);
        _deal(weth, invoiceFactory.getInvoiceAddress(invoice), 1e18);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.TokenMismatch.selector);
        gateway.claimInvoice(
            invoice,
            ClaimInvoiceParams({
                bridgeTokenOut: TokenAmount({token: weth, amount: 1e18}),
                bridgeTokenOutPrice: _emptyPriceData(),
                toTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                overheadFee: 0,
                attestation: _invoiceAttestation(invoice, block.timestamp + 365 days)
            })
        );
    }

    function _assertClaimSwapTokenInMismatch(Invoice memory invoice, uint256 bridgeAmount) internal {
        // tokenIn = weth, but bridgeTokenOut.token = usdc → TokenMismatch
        SwapRoute memory route = _makeSwapRoute(weth, bridgeAmount, weth, invoice.toAmount);
        bytes memory attestation = _invoiceAttestation(invoice, block.timestamp + 365 days);
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.TokenMismatch.selector);
        gateway.claimInvoice(
            invoice,
            ClaimInvoiceParams({
                bridgeTokenOut: TokenAmount({token: usdc, amount: bridgeAmount}),
                bridgeTokenOutPrice: _emptyPriceData(),
                toTokenPrice: _emptyPriceData(),
                swapRoute: route,
                overheadFee: 0,
                attestation: attestation
            })
        );
    }

    function _assertClaimSwapTokenOutMismatch(Invoice memory invoice, uint256 bridgeAmount) internal {
        // tokenIn = usdc (correct), tokenOut = bridgeToken (wrong, invoice.toToken = weth)
        SwapRoute memory route = _makeSwapRoute(usdc, bridgeAmount, bridgeToken, invoice.toAmount);
        bytes memory attestation = _invoiceAttestation(invoice, block.timestamp + 365 days);
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.TokenMismatch.selector);
        gateway.claimInvoice(
            invoice,
            ClaimInvoiceParams({
                bridgeTokenOut: TokenAmount({token: usdc, amount: bridgeAmount}),
                bridgeTokenOutPrice: _emptyPriceData(),
                toTokenPrice: _emptyPriceData(),
                swapRoute: route,
                overheadFee: 0,
                attestation: attestation
            })
        );
    }

    function test_claimInvoice_alreadyClaimed_reverts() public {
        uint256 toAmount = 100e6;
        Invoice memory invoice = _makeInvoice(usdc, toAmount);
        address vaultAddr = invoiceFactory.getInvoiceAddress(invoice);

        _deal(usdc, vaultAddr, toAmount);

        vm.prank(RELAYER);
        gateway.claimInvoice(
            invoice,
            ClaimInvoiceParams({
                bridgeTokenOut: TokenAmount({token: usdc, amount: toAmount}),
                bridgeTokenOutPrice: _emptyPriceData(),
                toTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                overheadFee: 0,
                attestation: _invoiceAttestation(invoice, block.timestamp + 365 days)
            })
        );

        // Try to claim again
        _deal(usdc, vaultAddr, toAmount);
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.InvoiceAlreadyClaimed.selector);
        gateway.claimInvoice(
            invoice,
            ClaimInvoiceParams({
                bridgeTokenOut: TokenAmount({token: usdc, amount: toAmount}),
                bridgeTokenOutPrice: _emptyPriceData(),
                toTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                overheadFee: 0,
                attestation: _invoiceAttestation(invoice, block.timestamp + 365 days)
            })
        );
    }

    function test_claimInvoice_nothingToClaim_reverts() public {
        Invoice memory invoice = _makeInvoice(usdc, 100e6);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.NothingToClaim.selector);
        gateway.claimInvoice(
            invoice,
            ClaimInvoiceParams({
                bridgeTokenOut: TokenAmount({token: usdc, amount: 100e6}),
                bridgeTokenOutPrice: _emptyPriceData(),
                toTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                overheadFee: 0,
                attestation: _invoiceAttestation(invoice, block.timestamp + 365 days)
            })
        );
    }

    function test_claimInvoice_wrongChain_reverts() public {
        Invoice memory invoice = _makeCrossChainInvoice(usdc, 100e6);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.WrongChain.selector);
        gateway.claimInvoice(
            invoice,
            ClaimInvoiceParams({
                bridgeTokenOut: TokenAmount({token: usdc, amount: 100e6}),
                bridgeTokenOutPrice: _emptyPriceData(),
                toTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                overheadFee: 0,
                attestation: _invoiceAttestation(invoice, block.timestamp + 365 days)
            })
        );
    }

    /* ================ refundInvoice ================ */

    function test_refundInvoice_success_erc20() public {
        Invoice memory invoice = _makeExpiredInvoice(usdc, 100e6);
        invoice.toChainId = block.chainid;
        invoice.expiresAt = block.timestamp + 1;

        _depositToInvoice(invoice, usdc, 150e6);

        vm.warp(invoice.expiresAt); // expire

        uint256 refundBefore = usdc.balanceOf(REFUND_ADDR);
        gateway.refundInvoice(invoice, usdc);

        assertEq(usdc.balanceOf(REFUND_ADDR), refundBefore + 150e6);
    }

    function test_refundInvoice_success_eth() public {
        Invoice memory invoice = Invoice({
            toChainId: block.chainid,
            accountId: ACCOUNT_ID,
            recipientAddress: RECIPIENT,
            toToken: IERC20(address(0)),
            toAmount: 1 ether,
            refundAddress: REFUND_ADDR,
            nonce: 1,
            expiresAt: block.timestamp + 1,
            finalCallData: ""
        });

        _depositEthToInvoice(invoice, 2 ether);
        vm.warp(invoice.expiresAt);

        uint256 refundBefore = REFUND_ADDR.balance;
        gateway.refundInvoice(invoice, IERC20(address(0)));

        assertEq(REFUND_ADDR.balance, refundBefore + 2 ether);
    }

    function test_refundInvoice_notExpired_reverts() public {
        Invoice memory invoice = _makeInvoice(usdc, 100e6);
        _depositToInvoice(invoice, usdc, 100e6);

        vm.expectRevert(IKiraPayGateway.InvoiceNotExpired.selector);
        gateway.refundInvoice(invoice, usdc);
    }

    function test_refundInvoice_alreadyProcessed_sameChain_reverts() public {
        Invoice memory invoice = _makeInvoice(usdc, 100e6);
        invoice.expiresAt = block.timestamp + 1;
        _depositToInvoice(invoice, usdc, 100e6);

        vm.prank(RELAYER);
        gateway.processInvoice(
            invoice, _defaultProcessInvoiceParams(usdc, _invoiceAttestation(invoice, block.timestamp + 365 days))
        );

        // Invoice is COMPLETE — can't refund
        vm.warp(invoice.expiresAt);
        vm.expectRevert(IKiraPayGateway.InvoiceAlreadyProcessed.selector);
        gateway.refundInvoice(invoice, usdc);
    }

    function test_refundInvoice_calledByAnyone() public {
        Invoice memory invoice = _makeExpiredInvoice(usdc, 100e6);
        invoice.toChainId = block.chainid;
        invoice.expiresAt = block.timestamp + 1;
        _depositToInvoice(invoice, usdc, 100e6);

        vm.warp(invoice.expiresAt);
        uint256 refundBefore = usdc.balanceOf(REFUND_ADDR);

        // Anyone can call refundInvoice (no access control)
        vm.prank(makeAddr("anyone"));
        gateway.refundInvoice(invoice, usdc);

        assertEq(usdc.balanceOf(REFUND_ADDR) - refundBefore, 100e6);
    }

    /* ================ Fee tests ================ */

    function test_processInvoice_sameChain_noSwap_withBaseFee() public {
        uint16 baseFeeBps = 30; // 0.3%
        _setFeeConfig(baseFeeBps, 50);

        uint256 toAmount = 1000e6;
        uint256 expectedFee = (toAmount * baseFeeBps) / 10_000; // 3e6
        uint256 totalDeposit = toAmount + expectedFee;

        Invoice memory invoice = _makeInvoice(usdc, toAmount);
        _depositToInvoice(invoice, usdc, totalDeposit);

        uint256 collectorBefore = usdc.balanceOf(address(feeManager));
        uint256 recipientBefore = usdc.balanceOf(RECIPIENT);

        vm.expectEmit(true, false, false, true);
        emit IKiraPayGateway.FeeCollected(address(usdc), expectedFee, 0);
        vm.prank(RELAYER);
        gateway.processInvoice(
            invoice, _defaultProcessInvoiceParams(usdc, _invoiceAttestation(invoice, block.timestamp + 365 days))
        );

        assertEq(usdc.balanceOf(RECIPIENT), recipientBefore + toAmount - expectedFee);
        assertEq(usdc.balanceOf(address(feeManager)), collectorBefore + expectedFee);
    }

    function test_processInvoice_sameChain_withSwap_withRoutedFee() public {
        uint16 routedFeeBps = 50; // 0.5%
        _setFeeConfig(10, routedFeeBps);

        RoutedFeeAmounts memory amounts = RoutedFeeAmounts({
            amountIn: 1e18,
            toAmount: 2990e6,
            amountOut: 3000e6, // 10 USDC surplus to refund address
            expectedFee: 0
        });
        amounts.expectedFee = (amounts.toAmount * uint256(routedFeeBps)) / 10_000;

        Invoice memory invoice = _makeInvoice(usdc, amounts.toAmount);
        _depositToInvoice(invoice, weth, amounts.amountIn);

        SwapRoute memory route = _makeSwapRoute(weth, amounts.amountIn, usdc, amounts.amountOut, RECIPIENT);
        PriceData memory wethPrice = _makePriceData(address(weth), ETH_PRICE);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);
        bytes memory attestation = _invoiceAttestation(invoice, block.timestamp + 365 days);

        RoutedFeeBalances memory balances = RoutedFeeBalances({
            gatewayBefore: usdc.balanceOf(address(gateway)),
            recipientBefore: usdc.balanceOf(RECIPIENT),
            refundBefore: usdc.balanceOf(REFUND_ADDR),
            collectorBefore: usdc.balanceOf(address(feeManager))
        });

        vm.expectEmit(true, false, false, true);
        emit IKiraPayGateway.FeeCollected(address(usdc), amounts.expectedFee, 0);
        vm.prank(RELAYER);
        gateway.processInvoice(
            invoice,
            _processInvoiceParams(
                weth,
                TokenAmount({token: IERC20(address(0)), amount: 0}),
                0,
                wethPrice,
                usdcPrice,
                route,
                "",
                attestation
            )
        );

        assertEq(usdc.balanceOf(address(gateway)), balances.gatewayBefore);
        // Recipient gets full swap output minus fee (surplus no longer diverted to refund address)
        assertEq(usdc.balanceOf(RECIPIENT), balances.recipientBefore + amounts.amountOut - amounts.expectedFee);
        assertEq(usdc.balanceOf(REFUND_ADDR), balances.refundBefore);
        assertEq(usdc.balanceOf(address(feeManager)), balances.collectorBefore + amounts.expectedFee);
    }

    function test_processInvoice_sameChain_noSwap_overheadFee_usesBaseBpsAndAddsToFee() public {
        // Same-chain no-swap is a direct delivery: isRouted is always false → baseBps applies.
        // protocolFee is computed on (toAmount - overheadFee) so routing costs are excluded from the bps basis.
        // totalFee = (baseBps * (toAmount - overheadFee) / 10_000) + overheadFee.
        uint16 baseBps = 30;
        uint16 routedBps = 50;
        _setFeeConfig(baseBps, routedBps);

        uint256 toAmount = 1000e6;
        uint256 overheadFee = 5e6;
        // baseBps always applies on same-chain no-swap regardless of overheadFee.
        uint256 bpsFee = ((toAmount - overheadFee) * uint256(baseBps)) / 10_000; // 2.985e6
        uint256 totalFee = bpsFee + overheadFee; // 7.985e6

        Invoice memory invoice = _makeInvoice(usdc, toAmount);
        _depositToInvoice(invoice, usdc, toAmount);

        uint256 recipientBefore = usdc.balanceOf(RECIPIENT);
        uint256 collectorBefore = usdc.balanceOf(address(feeManager));

        ProcessInvoiceParams memory params =
            _defaultProcessInvoiceParams(usdc, _invoiceAttestation(invoice, block.timestamp + 365 days));
        params.overheadFee = overheadFee;

        vm.prank(RELAYER);
        gateway.processInvoice(invoice, params);

        assertEq(usdc.balanceOf(RECIPIENT) - recipientBefore, toAmount - totalFee, "recipient net");
        assertEq(usdc.balanceOf(address(feeManager)) - collectorBefore, totalFee, "feeManager total");
    }

    function test_processInvoice_sameChain_withSwap_overheadFee_deductedFromSwapOutput() public {
        // Swap path: executor applies routedBps on (toAmount - overheadFee), then adds overheadFee.
        // Surplus above the invoice cap routes to RECIPIENT.
        // toAmount must satisfy the price-derived minimum: 1 WETH at $3000 with 1% slippage → floor 2970e6.
        uint16 routedBps = 100; // 1%
        _setFeeConfig(10, routedBps);

        uint256 toAmount = 3000e6; // >= 2970e6 price floor ✓
        uint256 swapAmountOut = 3100e6; // router returns 100e6 above toAmount
        uint256 overheadFee = 5e6;
        // Fee basis is (toAmount - overheadFee); overhead excluded from bps computation.
        uint256 bpsFee = ((toAmount - overheadFee) * uint256(routedBps)) / 10_000; // 29.95e6
        uint256 totalFee = bpsFee + overheadFee; // 34.95e6
        // Recipient = (toAmount - totalFee) direct + 100e6 surplus = swapAmountOut - totalFee.
        uint256 expectedRecipient = swapAmountOut - totalFee;

        Invoice memory invoice = _makeInvoice(usdc, toAmount);
        _depositToInvoice(invoice, weth, 1e18);

        uint256 recipientBefore = usdc.balanceOf(RECIPIENT);
        uint256 collectorBefore = usdc.balanceOf(address(feeManager));

        _processInvoiceWethToUsdcWithOverhead(invoice, 1e18, swapAmountOut, overheadFee);

        assertEq(usdc.balanceOf(RECIPIENT) - recipientBefore, expectedRecipient, "recipient net");
        assertEq(usdc.balanceOf(address(feeManager)) - collectorBefore, totalFee, "feeManager total");
    }

    function test_claimInvoice_noSwap_overheadFee_addedToRoutedFee() public {
        // claimInvoice is always a bridged settlement, so isRouted = true regardless of overhead.
        // protocolFee basis = toAmount - overheadFee; totalFee = protocolFee + overheadFee.
        uint16 routedBps = 50;
        _setFeeConfig(10, routedBps);

        uint256 toAmount = 1000e6;
        uint256 overheadFee = 3e6;
        uint256 bpsFee = ((toAmount - overheadFee) * uint256(routedBps)) / 10_000; // 4.985e6
        uint256 totalFee = bpsFee + overheadFee; // 7.985e6

        Invoice memory invoice = _makeInvoice(usdc, toAmount);
        _deal(usdc, invoiceFactory.getInvoiceAddress(invoice), toAmount);

        uint256 recipientBefore = usdc.balanceOf(RECIPIENT);
        uint256 collectorBefore = usdc.balanceOf(address(feeManager));

        vm.prank(RELAYER);
        gateway.claimInvoice(
            invoice,
            ClaimInvoiceParams({
                bridgeTokenOut: TokenAmount({token: usdc, amount: toAmount}),
                bridgeTokenOutPrice: _emptyPriceData(),
                toTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                overheadFee: overheadFee,
                attestation: _invoiceAttestation(invoice, block.timestamp + 365 days)
            })
        );

        assertEq(usdc.balanceOf(RECIPIENT) - recipientBefore, toAmount - totalFee, "recipient net");
        assertEq(usdc.balanceOf(address(feeManager)) - collectorBefore, totalFee, "feeManager total");
    }

    function test_fastFinishInvoice_overheadFee_feesChargedAtFastFinishTime() public {
        // Overhead is charged at fast-finish time from the relayer's fronted amount.
        // isRouted = true because overheadFee > 0. Relayer spends toAmount; recipient and
        // feeManager split it; the subsequent claimInvoice repays the relayer without charging fees again.
        uint16 routedBps = 50;
        _setFeeConfig(10, routedBps);

        uint256 toAmount = 1000e6;
        uint256 overheadFee = 3e6;
        uint256 bpsFee = ((toAmount - overheadFee) * uint256(routedBps)) / 10_000; // 4.985e6 — routed because overhead > 0
        uint256 totalFee = bpsFee + overheadFee; // 7.985e6

        Invoice memory invoice = _makeInvoice(usdc, toAmount);

        uint256 recipientBefore = usdc.balanceOf(RECIPIENT);
        uint256 collectorBefore = usdc.balanceOf(address(feeManager));
        uint256 relayerBefore = usdc.balanceOf(RELAYER);

        vm.expectEmit(true, false, false, true);
        emit IKiraPayGateway.FeeCollected(address(usdc), bpsFee, overheadFee);
        vm.prank(RELAYER);
        gateway.fastFinishInvoice(invoice, _invoiceAttestation(invoice, block.timestamp + 365 days), overheadFee);

        assertEq(usdc.balanceOf(RECIPIENT) - recipientBefore, toAmount - totalFee, "recipient net");
        assertEq(usdc.balanceOf(address(feeManager)) - collectorBefore, totalFee, "feeManager total");
        // Relayer fronts the full gross amount; fee is carved out before delivery.
        assertEq(relayerBefore - usdc.balanceOf(RELAYER), toAmount, "relayer spent");
    }

    function test_claimInvoice_withSwap_overheadFee_deductedFromSwapOutput() public {
        // Bridge delivers USDC; claimInvoice swaps USDC→WETH via _swapAndSettleInvoiceClaim →
        // _collectFeeFromExecutor. Fee base = invoice.toAmount (isInvoice=true), overhead added on top.
        uint16 routedBps = 50;
        _setFeeConfig(10, routedBps);
        uint256 bridgeAmount = 3000e6;
        uint256 swapOut = 1.1e18; // 0.1e18 surplus above invoice.toAmount
        uint256 overheadFee = 5e15; // 0.005 WETH
        uint256 feeExpected = ((1e18 - overheadFee) * uint256(routedBps)) / 10_000 + overheadFee; // 4.975e15 + 5e15 = 9.975e15

        Invoice memory invoice = _makeInvoice(weth, 1e18);
        _deal(usdc, invoiceFactory.getInvoiceAddress(invoice), bridgeAmount);

        uint256 recipientBefore = weth.balanceOf(RECIPIENT);
        uint256 collectorBefore = weth.balanceOf(address(feeManager));

        _claimInvoiceUsdcToWethWithOverhead(invoice, bridgeAmount, swapOut, overheadFee);

        // Surplus above invoice.toAmount flows to surplusRecipient (RECIPIENT); total = swapOut - fee.
        assertEq(weth.balanceOf(address(feeManager)) - collectorBefore, feeExpected, "feeManager total");
        assertEq(weth.balanceOf(RECIPIENT) - recipientBefore, swapOut - feeExpected, "recipient net");
    }

    function test_claimInvoice_withFastFinish_overheadFee_noDoubleCharge() public {
        // Overhead is charged once at fast-finish time. When the bridge delivers and claimInvoice
        // is called with a fast-finisher present, vault funds repay the relayer with no additional
        // fee — even if overheadFee is non-zero in ClaimInvoiceParams.
        uint16 routedBps = 50;
        _setFeeConfig(10, routedBps);
        uint256 toAmount = 1000e6;
        uint256 overheadFee = 3e6;
        uint256 totalFee = ((toAmount - overheadFee) * uint256(routedBps)) / 10_000 + overheadFee; // 4.985e6 + 3e6 = 7.985e6

        Invoice memory invoice = _makeInvoice(usdc, toAmount);
        bytes memory attestation = _invoiceAttestation(invoice, block.timestamp + 365 days);

        // Phase 1: fast-finish charges fee once from relayer's fronted amount.
        vm.prank(RELAYER);
        gateway.fastFinishInvoice(invoice, attestation, overheadFee);
        uint256 collectorAfterFF = usdc.balanceOf(address(feeManager));
        assertEq(collectorAfterFF, totalFee, "fee charged at FF");

        // Phase 2: bridge delivers; claim repays relayer with no additional fee.
        _deal(usdc, invoiceFactory.getInvoiceAddress(invoice), toAmount);
        uint256 relayerBefore = usdc.balanceOf(RELAYER);

        vm.prank(RELAYER);
        gateway.claimInvoice(
            invoice,
            ClaimInvoiceParams({
                bridgeTokenOut: TokenAmount({token: usdc, amount: toAmount}),
                bridgeTokenOutPrice: _emptyPriceData(),
                toTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                overheadFee: overheadFee, // present but must NOT be charged again in FF repay path
                attestation: attestation
            })
        );

        assertEq(usdc.balanceOf(RELAYER) - relayerBefore, toAmount, "relayer repaid full amount");
        assertEq(usdc.balanceOf(address(feeManager)), collectorAfterFF, "no double fee during claim");
    }

    function test_processInvoice_sameChain_noSwap_feeTooHigh_reverts() public {
        // When overhead alone equals the invoice amount, require(fee < amountBeforeFee) in
        // collectFeeFromGateway reverts with FeeTooHigh.
        uint256 toAmount = 100e6;
        Invoice memory invoice = _makeInvoice(usdc, toAmount);
        _depositToInvoice(invoice, usdc, toAmount);

        ProcessInvoiceParams memory params =
            _defaultProcessInvoiceParams(usdc, _invoiceAttestation(invoice, block.timestamp + 365 days));
        params.overheadFee = toAmount; // overhead alone = full amount → fee >= toAmount

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.FeeTooHigh.selector);
        gateway.processInvoice(invoice, params);
    }

    /* ================ Helpers ================ */

    function _assertHandleSwapBuyPriceTokenMismatch(Invoice memory invoice, uint256 amountIn) internal {
        // route.tokenOut = usdc (correct, passes pre-check), buyPrice.token = weth → TokenMismatch in _handleSwapAndFinalCall
        SwapRoute memory route = _makeSwapRoute(weth, amountIn, usdc, 2990e6, RECIPIENT);
        PriceData memory wethPrice = _makePriceData(address(weth), ETH_PRICE);
        bytes memory attestation = _invoiceAttestation(invoice, block.timestamp + 365 days);
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.TokenMismatch.selector);
        gateway.processInvoice(
            invoice,
            _processInvoiceParams(
                weth,
                TokenAmount({token: IERC20(address(0)), amount: 0}),
                0,
                wethPrice,
                wethPrice, // buyPrice.token = weth ≠ route.tokenOut (usdc)
                route,
                "",
                attestation
            )
        );
    }

    function _assertHandleSwapInvalidSellPrice(Invoice memory invoice, uint256 amountIn) internal {
        SwapRoute memory route = _makeSwapRoute(weth, amountIn, usdc, 2990e6, RECIPIENT);
        PriceData memory staleSellPrice = _makeStalePrice(address(weth), ETH_PRICE);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);
        bytes memory attestation = _invoiceAttestation(invoice, block.timestamp + 365 days);
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.InvalidPrice.selector);
        gateway.processInvoice(
            invoice,
            _processInvoiceParams(
                weth,
                TokenAmount({token: IERC20(address(0)), amount: 0}),
                0,
                staleSellPrice,
                usdcPrice,
                route,
                "",
                attestation
            )
        );
    }

    function _assertHandleSwapInvalidBuyPrice(Invoice memory invoice, uint256 amountIn) internal {
        SwapRoute memory route = _makeSwapRoute(weth, amountIn, usdc, 2990e6, RECIPIENT);
        PriceData memory wethPrice = _makePriceData(address(weth), ETH_PRICE);
        PriceData memory staleBuyPrice = _makeStalePrice(address(usdc), USDC_PRICE);
        bytes memory attestation = _invoiceAttestation(invoice, block.timestamp + 365 days);
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.InvalidPrice.selector);
        gateway.processInvoice(
            invoice,
            _processInvoiceParams(
                weth,
                TokenAmount({token: IERC20(address(0)), amount: 0}),
                0,
                wethPrice,
                staleBuyPrice,
                route,
                "",
                attestation
            )
        );
    }

    function _setFeeConfig(uint16 baseBps, uint16 routedBps) internal {
        vm.prank(OWNER);
        feeManager.setAccountFeeConfig(ACCOUNT_ID, baseBps, routedBps);
    }

    /// @dev Isolated to avoid stack-too-deep when calling processInvoice with swap params inline.
    function _processInvoiceWethToUsdc(Invoice memory invoice, uint256 amountIn, uint256 amountOut) internal {
        PriceData memory wethPrice = _makePriceData(address(weth), ETH_PRICE);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);
        SwapRoute memory route = _makeSwapRoute(weth, amountIn, usdc, amountOut, invoice.recipientAddress);
        bytes memory attestation = _invoiceAttestation(invoice, block.timestamp + 365 days);
        vm.prank(RELAYER);
        gateway.processInvoice(
            invoice,
            _processInvoiceParams(
                weth,
                TokenAmount({token: IERC20(address(0)), amount: 0}),
                0,
                wethPrice,
                usdcPrice,
                route,
                "",
                attestation
            )
        );
    }

    /// @dev Same as _processInvoiceWethToUsdc but with a non-zero overheadFee.
    function _processInvoiceWethToUsdcWithOverhead(
        Invoice memory invoice,
        uint256 amountIn,
        uint256 amountOut,
        uint256 overheadFee
    ) internal {
        PriceData memory wethPrice = _makePriceData(address(weth), ETH_PRICE);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);
        SwapRoute memory route = _makeSwapRoute(weth, amountIn, usdc, amountOut, invoice.recipientAddress);
        bytes memory attestation = _invoiceAttestation(invoice, block.timestamp + 365 days);
        ProcessInvoiceParams memory params = _processInvoiceParams(
            weth, TokenAmount({token: IERC20(address(0)), amount: 0}), 0, wethPrice, usdcPrice, route, "", attestation
        );
        params.overheadFee = overheadFee;
        vm.prank(RELAYER);
        gateway.processInvoice(invoice, params);
    }

    /// @dev Isolated to avoid stack-too-deep: invoice pays WETH, bridge delivers USDC, swap USDC→WETH.
    function _claimInvoiceUsdcToWethWithOverhead(
        Invoice memory invoice,
        uint256 bridgeAmount,
        uint256 swapOut,
        uint256 overheadFee
    ) internal {
        SwapRoute memory route = _makeSwapRoute(usdc, bridgeAmount, weth, swapOut, RECIPIENT);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);
        PriceData memory wethPrice = _makePriceData(address(weth), ETH_PRICE);
        vm.prank(RELAYER);
        gateway.claimInvoice(
            invoice,
            ClaimInvoiceParams({
                bridgeTokenOut: TokenAmount({token: usdc, amount: bridgeAmount}),
                bridgeTokenOutPrice: usdcPrice,
                toTokenPrice: wethPrice,
                swapRoute: route,
                overheadFee: overheadFee,
                attestation: _invoiceAttestation(invoice, block.timestamp + 365 days)
            })
        );
    }
}

