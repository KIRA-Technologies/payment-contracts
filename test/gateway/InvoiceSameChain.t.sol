// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

import {IKiraPayGateway, InvoiceState} from "../../src/interfaces/IKiraPayGateway.sol";
import {FeeConfig} from "../../src/interfaces/IProtocolFeeManager.sol";
import {Invoice, SwapRoute} from "../../src/libraries/KiraPayTypes.sol";
import {TokenAmount} from "../../src/libraries/TokenUtils.sol";
import {PriceData} from "../../src/interfaces/IKiraPayPricer.sol";

import {BaseTest} from "../base/BaseTest.t.sol";
import {MockPaymentHandler, MockSwapRouter} from "../base/MockContracts.sol";

/// @notice Integration tests for same-chain invoice payment flows.
contract InvoiceSameChainTest is BaseTest {
    /* ================ processInvoice — same chain, no swap ================ */

    function test_processInvoice_sameChain_noSwap_erc20_basic() public {
        uint256 toAmount = 100e6;
        Invoice memory invoice = _makeInvoice(usdc, toAmount);

        // Payer deposits exactly toAmount (no fee configured)
        _depositToInvoice(invoice, usdc, toAmount);

        uint256 recipientBefore = usdc.balanceOf(RECIPIENT);

        vm.prank(RELAYER);
        gateway.processInvoice(
            invoice,
            usdc,
            TokenAmount({token: IERC20(address(0)), amount: 0}),
            _emptyPriceData(),
            _emptyPriceData(),
            _noSwapRoute(),
            "",
            _invoiceAttestation(invoice, block.timestamp + 365 days)
        );

        assertEq(usdc.balanceOf(RECIPIENT), recipientBefore + toAmount);
        assertEq(usdc.balanceOf(address(gateway)), 0);
    }

    function test_processInvoice_sameChain_noSwap_setsStateComplete() public {
        uint256 toAmount = 100e6;
        Invoice memory invoice = _makeInvoice(usdc, toAmount);
        bytes32 invoiceHash = keccak256(abi.encode(invoice));
        _depositToInvoice(invoice, usdc, toAmount);

        assertEq(uint256(gateway.invoiceStates(invoiceHash)), uint256(InvoiceState.UNSEEN));

        vm.prank(RELAYER);
        gateway.processInvoice(
            invoice,
            usdc,
            TokenAmount({token: IERC20(address(0)), amount: 0}),
            _emptyPriceData(),
            _emptyPriceData(),
            _noSwapRoute(),
            "",
            _invoiceAttestation(invoice, block.timestamp + 365 days)
        );

        assertEq(uint256(gateway.invoiceStates(invoiceHash)), uint256(InvoiceState.COMPLETE));
    }

    function test_processInvoice_sameChain_noSwap_emitsEvent() public {
        uint256 toAmount = 100e6;
        Invoice memory invoice = _makeInvoice(usdc, toAmount);
        bytes32 invoiceHash = keccak256(abi.encode(invoice));
        _depositToInvoice(invoice, usdc, toAmount);

        address vaultAddr = invoiceFactory.getInvoiceAddress(invoice);

        vm.prank(RELAYER);
        vm.expectEmit(true, true, false, true);
        emit IKiraPayGateway.InvoiceProcessed(invoiceHash, vaultAddr, InvoiceState.COMPLETE, true);
        gateway.processInvoice(
            invoice,
            usdc,
            TokenAmount({token: IERC20(address(0)), amount: 0}),
            _emptyPriceData(),
            _emptyPriceData(),
            _noSwapRoute(),
            "",
            _invoiceAttestation(invoice, block.timestamp + 365 days)
        );
    }

    function test_processInvoice_sameChain_noSwap_surplusToRefund() public {
        uint256 toAmount = 100e6;
        uint256 deposit = 150e6; // 50e6 surplus
        Invoice memory invoice = _makeInvoice(usdc, toAmount);
        _depositToInvoice(invoice, usdc, deposit);

        uint256 refundBefore = usdc.balanceOf(REFUND_ADDR);

        vm.prank(RELAYER);
        gateway.processInvoice(
            invoice,
            usdc,
            TokenAmount({token: IERC20(address(0)), amount: 0}),
            _emptyPriceData(),
            _emptyPriceData(),
            _noSwapRoute(),
            "",
            _invoiceAttestation(invoice, block.timestamp + 365 days)
        );

        // Recipient gets toAmount, surplus goes to refundAddress
        assertEq(usdc.balanceOf(RECIPIENT), toAmount);
        assertEq(usdc.balanceOf(REFUND_ADDR), refundBefore + 50e6);
    }

    function test_processInvoice_sameChain_noSwap_ethPayment() public {
        uint256 toAmount = 1 ether;
        Invoice memory invoice = Invoice({
            toChainId: block.chainid,
            userId: USER_ID,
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
            IERC20(address(0)),
            TokenAmount({token: IERC20(address(0)), amount: 0}),
            _emptyPriceData(),
            _emptyPriceData(),
            _noSwapRoute(),
            "",
            _invoiceAttestation(invoice, block.timestamp + 365 days)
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

        // Build swap route: WETH → USDC, with minOut = toAmount
        SwapRoute memory route = _makeSwapRoute(weth, amountIn, usdc, amountOut);

        // Valid price data for slippage check
        PriceData memory wethPrice = _makePriceData(address(weth), ETH_PRICE);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);

        vm.prank(RELAYER);
        gateway.processInvoice(
            invoice,
            weth,
            TokenAmount({token: IERC20(address(0)), amount: 0}),
            wethPrice,
            usdcPrice,
            route,
            "",
            _invoiceAttestation(invoice, block.timestamp + 365 days)
        );

        // Recipient should get at least toAmount
        assertGe(usdc.balanceOf(RECIPIENT), toAmount);
        // WETH vault is empty
        assertEq(weth.balanceOf(invoiceFactory.getInvoiceAddress(invoice)), 0);
    }

    function test_processInvoice_sameChain_withSwap_setsStateComplete() public {
        uint256 amountIn = 1e18;
        uint256 toAmount = 2990e6;
        Invoice memory invoice = _makeInvoice(usdc, toAmount);
        bytes32 invoiceHash = keccak256(abi.encode(invoice));

        _depositToInvoice(invoice, weth, amountIn);
        SwapRoute memory route = _makeSwapRoute(weth, amountIn, usdc, 3000e6);
        PriceData memory wethPrice = _makePriceData(address(weth), ETH_PRICE);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);

        vm.prank(RELAYER);
        gateway.processInvoice(
            invoice,
            weth,
            TokenAmount({token: IERC20(address(0)), amount: 0}),
            wethPrice,
            usdcPrice,
            route,
            "",
            _invoiceAttestation(invoice, block.timestamp + 365 days)
        );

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
        SwapRoute memory route = _makeSwapRoute(weth, amountIn, usdc, 3000e6);
        PriceData memory wethPrice = _makePriceData(address(weth), ETH_PRICE);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);

        vm.prank(RELAYER);
        gateway.processInvoice(
            invoice,
            weth,
            TokenAmount({token: IERC20(address(0)), amount: 0}),
            wethPrice,
            usdcPrice,
            route,
            "",
            _invoiceAttestation(invoice, block.timestamp + 365 days)
        );

        // Handler received the tokens
        assertGe(usdc.balanceOf(address(mockHandler)), toAmount);
    }

    function test_processInvoice_sameChain_noSwap_withFinalCall() public {
        uint256 toAmount = 100e6;
        bytes memory handlerCalldata = abi.encodeCall(MockPaymentHandler.handleERC20, (usdc, toAmount, ""));
        bytes memory finalCallData = abi.encode(address(mockHandler), handlerCalldata);

        Invoice memory invoice = Invoice({
            toChainId: block.chainid,
            userId: USER_ID,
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
            invoice,
            usdc,
            TokenAmount({token: IERC20(address(0)), amount: 0}),
            _emptyPriceData(),
            _emptyPriceData(),
            _noSwapRoute(),
            "",
            _invoiceAttestation(invoice, block.timestamp + 365 days)
        );

        assertEq(usdc.balanceOf(address(mockHandler)), toAmount);
    }

    /* ================ processInvoice — error cases ================ */

    function test_processInvoice_expired_reverts() public {
        Invoice memory invoice = _makeExpiredInvoice(usdc, 100e6);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.InvoiceExpired.selector);
        gateway.processInvoice(
            invoice,
            usdc,
            TokenAmount({token: IERC20(address(0)), amount: 0}),
            _emptyPriceData(),
            _emptyPriceData(),
            _noSwapRoute(),
            "",
            _invoiceAttestation(invoice, block.timestamp + 365 days)
        );
    }

    function test_processInvoice_alreadyProcessed_reverts() public {
        Invoice memory invoice = _makeInvoice(usdc, 100e6);
        _depositToInvoice(invoice, usdc, 100e6);

        vm.prank(RELAYER);
        gateway.processInvoice(
            invoice,
            usdc,
            TokenAmount({token: IERC20(address(0)), amount: 0}),
            _emptyPriceData(),
            _emptyPriceData(),
            _noSwapRoute(),
            "",
            _invoiceAttestation(invoice, block.timestamp + 365 days)
        );

        // Deposit again and try to process again
        _depositToInvoice(invoice, usdc, 100e6);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.InvoiceAlreadyProcessed.selector);
        gateway.processInvoice(
            invoice,
            usdc,
            TokenAmount({token: IERC20(address(0)), amount: 0}),
            _emptyPriceData(),
            _emptyPriceData(),
            _noSwapRoute(),
            "",
            _invoiceAttestation(invoice, block.timestamp + 365 days)
        );
    }

    function test_processInvoice_zeroAmount_reverts() public {
        Invoice memory invoice = _makeInvoice(usdc, 100e6);
        // No deposit → amount = 0

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.ZeroAmount.selector);
        gateway.processInvoice(
            invoice,
            usdc,
            TokenAmount({token: IERC20(address(0)), amount: 0}),
            _emptyPriceData(),
            _emptyPriceData(),
            _noSwapRoute(),
            "",
            _invoiceAttestation(invoice, block.timestamp + 365 days)
        );
    }

    function test_processInvoice_zeroExpiry_reverts() public {
        Invoice memory invoice = _makeInvoice(usdc, 100e6);
        invoice.expiresAt = 0;

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.InvalidExpiry.selector);
        gateway.processInvoice(
            invoice,
            usdc,
            TokenAmount({token: IERC20(address(0)), amount: 0}),
            _emptyPriceData(),
            _emptyPriceData(),
            _noSwapRoute(),
            "",
            _invoiceAttestation(invoice, block.timestamp + 365 days)
        );
    }

    function test_processInvoice_zeroRecipient_reverts() public {
        Invoice memory invoice = _makeInvoice(usdc, 100e6);
        invoice.recipientAddress = address(0);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.InvalidRecipient.selector);
        gateway.processInvoice(
            invoice,
            usdc,
            TokenAmount({token: IERC20(address(0)), amount: 0}),
            _emptyPriceData(),
            _emptyPriceData(),
            _noSwapRoute(),
            "",
            _invoiceAttestation(invoice, block.timestamp + 365 days)
        );
    }

    function test_processInvoice_tokenMismatch_noSwapNoSameToken_reverts() public {
        Invoice memory invoice = _makeInvoice(usdc, 100e6);
        _depositToInvoice(invoice, weth, 1e18);

        // No swap, but paymentToken != toToken → TokenMismatch
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.TokenMismatch.selector);
        gateway.processInvoice(
            invoice,
            weth,
            TokenAmount({token: IERC20(address(0)), amount: 0}),
            _emptyPriceData(),
            _emptyPriceData(),
            _noSwapRoute(),
            "",
            _invoiceAttestation(invoice, block.timestamp + 365 days)
        );
    }

    function test_processInvoice_slippageTooHigh_reverts() public {
        // SlippageTooHigh triggers when invoice.toAmount < price-derived minimum output.
        // 1 WETH at $3000 with 1% slippage → min 2970 USDC.
        // Setting invoice.toAmount = 100 USDC means the relayer accepts 96.7% slippage → rejected.
        uint256 amountIn = 1e18;
        Invoice memory invoice = _makeInvoice(usdc, 100e6);
        _depositToInvoice(invoice, weth, amountIn);

        SwapRoute memory route = _makeSwapRoute(weth, amountIn, usdc, 100e6);
        PriceData memory wethPrice = _makePriceData(address(weth), ETH_PRICE);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.SlippageTooHigh.selector);
        gateway.processInvoice(
            invoice,
            weth,
            TokenAmount({token: IERC20(address(0)), amount: 0}),
            wethPrice,
            usdcPrice,
            route,
            "",
            _invoiceAttestation(invoice, block.timestamp + 365 days)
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
        vm.expectEmit(true, true, false, false);
        emit IKiraPayGateway.InvoiceFastFinished(invoiceHash, RELAYER, false);
        gateway.fastFinishInvoice(invoice, _invoiceAttestation(invoice, block.timestamp + 365 days));

        // Recipient received payment from relayer
        assertEq(usdc.balanceOf(RECIPIENT), recipientBefore + toAmount);
        // Relayer recorded as fast finisher
        assertEq(gateway.invoiceFastFinisher(invoiceHash), RELAYER);
    }

    function test_fastFinishInvoice_setsFastFinisher() public {
        Invoice memory invoice = _makeInvoice(usdc, 100e6);
        bytes32 invoiceHash = keccak256(abi.encode(invoice));

        vm.prank(RELAYER);
        gateway.fastFinishInvoice(invoice, _invoiceAttestation(invoice, block.timestamp + 365 days));

        assertEq(gateway.invoiceFastFinisher(invoiceHash), RELAYER);
    }

    function test_fastFinishInvoice_wrongChain_reverts() public {
        // Invoice for a different chain
        Invoice memory invoice = _makeCrossChainInvoice(usdc, 100e6);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.WrongChain.selector);
        gateway.fastFinishInvoice(invoice, _invoiceAttestation(invoice, block.timestamp + 365 days));
    }

    function test_fastFinishInvoice_expired_reverts() public {
        Invoice memory invoice = _makeExpiredInvoice(usdc, 100e6);
        // Force expiresAt to something valid but then warp past it
        invoice.toChainId = block.chainid;
        invoice.expiresAt = block.timestamp + 1;
        vm.warp(invoice.expiresAt);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.InvoiceExpired.selector);
        gateway.fastFinishInvoice(invoice, _invoiceAttestation(invoice, block.timestamp + 365 days));
    }

    function test_fastFinishInvoice_alreadyFastFinished_reverts() public {
        Invoice memory invoice = _makeInvoice(usdc, 100e6);

        vm.prank(RELAYER);
        gateway.fastFinishInvoice(invoice, _invoiceAttestation(invoice, block.timestamp + 365 days));

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.InvoiceAlreadyFastFinished.selector);
        gateway.fastFinishInvoice(invoice, _invoiceAttestation(invoice, block.timestamp + 365 days));
    }

    function test_fastFinishInvoice_alreadyClaimed_reverts() public {
        Invoice memory invoice = _makeInvoice(usdc, 100e6);

        // Manually fund vault and process (mark as COMPLETE)
        _depositToInvoice(invoice, usdc, 100e6);
        vm.prank(RELAYER);
        gateway.processInvoice(
            invoice,
            usdc,
            TokenAmount({token: IERC20(address(0)), amount: 0}),
            _emptyPriceData(),
            _emptyPriceData(),
            _noSwapRoute(),
            "",
            _invoiceAttestation(invoice, block.timestamp + 365 days)
        );

        // Now fastFinish should fail because it's already COMPLETE
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.InvoiceAlreadyClaimed.selector);
        gateway.fastFinishInvoice(invoice, _invoiceAttestation(invoice, block.timestamp + 365 days));
    }

    /* ================ claimInvoice — no fast finish ================ */

    function test_claimInvoice_noSwap_noFastFinish_delivers() public {
        uint256 toAmount = 100e6;
        Invoice memory invoice = _makeInvoice(usdc, toAmount);
        bytes32 invoiceHash = keccak256(abi.encode(invoice));

        // Simulate bridge delivery: fund the invoice vault
        address vaultAddr = invoiceFactory.getInvoiceAddress(invoice);
        usdc.mint(vaultAddr, toAmount);

        uint256 recipientBefore = usdc.balanceOf(RECIPIENT);

        vm.prank(RELAYER);
        vm.expectEmit(true, true, false, false);
        emit IKiraPayGateway.InvoiceClaimed(invoiceHash, RELAYER, false);
        gateway.claimInvoice(
            invoice,
            TokenAmount({token: usdc, amount: toAmount}),
            _emptyPriceData(),
            _emptyPriceData(),
            _noSwapRoute(),
            _invoiceAttestation(invoice, block.timestamp + 365 days)
        );

        assertEq(usdc.balanceOf(RECIPIENT), recipientBefore + toAmount);
        assertEq(uint256(gateway.invoiceStates(invoiceHash)), uint256(InvoiceState.COMPLETE));
    }

    function test_claimInvoice_withFastFinish_repaysRelayer() public {
        uint256 toAmount = 100e6;
        Invoice memory invoice = _makeInvoice(usdc, toAmount);

        // Fast-finish first
        vm.prank(RELAYER);
        gateway.fastFinishInvoice(invoice, _invoiceAttestation(invoice, block.timestamp + 365 days));

        // Bridge delivers funds to vault
        address vaultAddr = invoiceFactory.getInvoiceAddress(invoice);
        usdc.mint(vaultAddr, toAmount);

        uint256 relayerBefore = usdc.balanceOf(RELAYER);

        vm.prank(RELAYER);
        gateway.claimInvoice(
            invoice,
            TokenAmount({token: usdc, amount: toAmount}),
            _emptyPriceData(),
            _emptyPriceData(),
            _noSwapRoute(),
            _invoiceAttestation(invoice, block.timestamp + 365 days)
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
            userId: USER_ID,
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
        usdc.mint(vaultAddr, bridgeAmount);

        SwapRoute memory route = _makeSwapRoute(usdc, bridgeAmount, weth, swapAmountOut);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);
        PriceData memory wethPrice = _makePriceData(address(weth), ETH_PRICE);

        uint256 recipientWethBefore = weth.balanceOf(RECIPIENT);

        vm.prank(RELAYER);
        gateway.claimInvoice(
            invoice,
            TokenAmount({token: usdc, amount: bridgeAmount}),
            usdcPrice,
            wethPrice,
            route,
            _invoiceAttestation(invoice, block.timestamp + 365 days)
        );

        assertGe(weth.balanceOf(RECIPIENT), recipientWethBefore + swapAmountOut);
    }

    function test_claimInvoice_alreadyClaimed_reverts() public {
        uint256 toAmount = 100e6;
        Invoice memory invoice = _makeInvoice(usdc, toAmount);
        address vaultAddr = invoiceFactory.getInvoiceAddress(invoice);

        usdc.mint(vaultAddr, toAmount);

        vm.prank(RELAYER);
        gateway.claimInvoice(
            invoice,
            TokenAmount({token: usdc, amount: toAmount}),
            _emptyPriceData(),
            _emptyPriceData(),
            _noSwapRoute(),
            _invoiceAttestation(invoice, block.timestamp + 365 days)
        );

        // Try to claim again
        usdc.mint(vaultAddr, toAmount);
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.InvoiceAlreadyClaimed.selector);
        gateway.claimInvoice(
            invoice,
            TokenAmount({token: usdc, amount: toAmount}),
            _emptyPriceData(),
            _emptyPriceData(),
            _noSwapRoute(),
            _invoiceAttestation(invoice, block.timestamp + 365 days)
        );
    }

    function test_claimInvoice_nothingToClaim_reverts() public {
        Invoice memory invoice = _makeInvoice(usdc, 100e6);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.NothingToClaim.selector);
        gateway.claimInvoice(
            invoice,
            TokenAmount({token: usdc, amount: 100e6}),
            _emptyPriceData(),
            _emptyPriceData(),
            _noSwapRoute(),
            _invoiceAttestation(invoice, block.timestamp + 365 days)
        );
    }

    function test_claimInvoice_wrongChain_reverts() public {
        Invoice memory invoice = _makeCrossChainInvoice(usdc, 100e6);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.WrongChain.selector);
        gateway.claimInvoice(
            invoice,
            TokenAmount({token: usdc, amount: 100e6}),
            _emptyPriceData(),
            _emptyPriceData(),
            _noSwapRoute(),
            _invoiceAttestation(invoice, block.timestamp + 365 days)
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
            userId: USER_ID,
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
            invoice,
            usdc,
            TokenAmount({token: IERC20(address(0)), amount: 0}),
            _emptyPriceData(),
            _emptyPriceData(),
            _noSwapRoute(),
            "",
            _invoiceAttestation(invoice, block.timestamp + 365 days)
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

        // Anyone can call refundInvoice (no access control)
        vm.prank(makeAddr("anyone"));
        gateway.refundInvoice(invoice, usdc);

        assertEq(usdc.balanceOf(REFUND_ADDR), 100e6);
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

        vm.prank(RELAYER);
        gateway.processInvoice(
            invoice,
            usdc,
            TokenAmount({token: IERC20(address(0)), amount: 0}),
            _emptyPriceData(),
            _emptyPriceData(),
            _noSwapRoute(),
            "",
            _invoiceAttestation(invoice, block.timestamp + 365 days)
        );

        assertEq(usdc.balanceOf(RECIPIENT), recipientBefore + toAmount - expectedFee);
        assertEq(usdc.balanceOf(address(feeManager)), collectorBefore + expectedFee);
    }

    function test_processInvoice_sameChain_withSwap_withRoutedFee() public {
        uint16 routedFeeBps = 50; // 0.5%
        _setFeeConfig(10, routedFeeBps);

        uint256 amountIn = 1e18;
        uint256 toAmount = 2990e6;
        uint256 amountOut = 3000e6; // 10 USDC surplus to refund address
        uint256 expectedFee = (toAmount * uint256(routedFeeBps)) / 10_000;

        Invoice memory invoice = _makeInvoice(usdc, toAmount);
        _depositToInvoice(invoice, weth, amountIn);

        SwapRoute memory route = _makeSwapRoute(weth, amountIn, usdc, amountOut);
        PriceData memory wethPrice = _makePriceData(address(weth), ETH_PRICE);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);

        uint256 recipientBefore = usdc.balanceOf(RECIPIENT);
        uint256 refundBefore = usdc.balanceOf(REFUND_ADDR);
        uint256 collectorBefore = usdc.balanceOf(address(feeManager));

        vm.prank(RELAYER);
        gateway.processInvoice(
            invoice,
            weth,
            TokenAmount({token: IERC20(address(0)), amount: 0}),
            wethPrice,
            usdcPrice,
            route,
            "",
            _invoiceAttestation(invoice, block.timestamp + 365 days)
        );

        assertEq(usdc.balanceOf(address(gateway)), 0);
        assertEq(usdc.balanceOf(RECIPIENT), recipientBefore + toAmount - expectedFee);
        assertEq(usdc.balanceOf(REFUND_ADDR), refundBefore + (amountOut - toAmount));
        assertEq(usdc.balanceOf(address(feeManager)), collectorBefore + expectedFee);
    }

    /* ================ Helpers ================ */

    function _setFeeConfig(uint16 baseBps, uint16 routedBps) internal {
        vm.prank(OWNER);
        feeManager.setUserFeeConfig(USER_ID, baseBps, routedBps);
    }
}

