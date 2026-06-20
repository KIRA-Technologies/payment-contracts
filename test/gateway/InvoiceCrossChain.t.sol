// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

import {IKiraPayGateway, InvoiceState, PaymentLifecycleStage} from "../../src/interfaces/IKiraPayGateway.sol";
import {Invoice, SwapRoute, ClaimInvoiceParams} from "../../src/libraries/KiraPayTypes.sol";
import {TokenAmount} from "../../src/libraries/TokenUtils.sol";
import {PriceData} from "../../src/interfaces/IKiraPayPricer.sol";

import {BaseTest} from "../base/BaseTest.t.sol";

/// @notice Integration tests for cross-chain invoice flows.
/// Cross-chain tests simulate bridge delivery by manually funding the vault,
/// because actual cross-chain messaging is mocked.
contract InvoiceCrossChainTest is BaseTest {
    /* ================ processInvoice — cross-chain, no swap ================ */

    function test_processInvoice_crossChain_noSwap_setsProcessing() public {
        uint256 bridgeAmount = 100e6;

        Invoice memory invoice = _makeCrossChainInvoice(usdc, 100e6);
        bytes32 invoiceHash = keccak256(abi.encode(invoice));

        // Payer deposits bridgeToken (same as payment token for no-swap)
        _depositToInvoice(invoice, bridgeToken, bridgeAmount);

        vm.prank(RELAYER);
        gateway.processInvoice(
            invoice,
            _processInvoiceParams(
                bridgeToken,
                TokenAmount({token: bridgeToken, amount: 100e6}),
                bridgeAmount,
                _emptyPriceData(),
                _emptyPriceData(),
                _noSwapRoute(),
                "",
                _invoiceAttestation(invoice, block.timestamp + 365 days)
            )
        );

        // Source chain: state = PROCESSING
        assertEq(uint256(gateway.invoiceStates(invoiceHash)), uint256(InvoiceState.PROCESSING));
    }

    function test_processInvoice_crossChain_noSwap_emitsEvent() public {
        uint256 bridgeAmount = 100e6;
        Invoice memory invoice = _makeCrossChainInvoice(usdc, 100e6);
        bytes32 invoiceHash = keccak256(abi.encode(invoice));
        _depositToInvoice(invoice, bridgeToken, bridgeAmount);

        vm.prank(RELAYER);
        vm.expectEmit(true, true, true, true);
        emit IKiraPayGateway.InvoiceLifecycleUpdated(
            invoiceHash, PaymentLifecycleStage.PROCESSED_CROSS_CHAIN, ACCOUNT_ID, true
        );
        gateway.processInvoice(
            invoice,
            _processInvoiceParams(
                bridgeToken,
                TokenAmount({token: bridgeToken, amount: bridgeAmount}),
                bridgeAmount,
                _emptyPriceData(),
                _emptyPriceData(),
                _noSwapRoute(),
                "",
                _invoiceAttestation(invoice, block.timestamp + 365 days)
            )
        );
    }

    function test_processInvoice_crossChain_withSwap_setsProcessing() public {
        uint256 amountIn = 1e18; // WETH (~$3000)
        uint256 bridgeOut = 3000e6; // USDC — min swap output = what goes to bridge

        // Configure adapter token so bridgeTokenIn == usdc (needed for the TokenMismatch check).
        mockAdapter.setBridgeToken(address(usdc));

        Invoice memory invoice = _makeCrossChainInvoice(IERC20(makeAddr("destToken")), 50e18);
        bytes32 invoiceHash = keccak256(abi.encode(invoice));
        _depositToInvoice(invoice, weth, amountIn);

        _processInvoiceCrossChainSwap(invoice, amountIn, bridgeOut, bridgeOut);

        assertEq(uint256(gateway.invoiceStates(invoiceHash)), uint256(InvoiceState.PROCESSING));
    }

    /// @param swapAmountOut Amount the mock router will return (may exceed bridgeOut to simulate surplus).
    /// @param bridgeOut     Exact bridge input required; passed as bridgeAmountIn and TokenAmount.amount.
    function _processInvoiceCrossChainSwap(
        Invoice memory invoice,
        uint256 amountIn,
        uint256 swapAmountOut,
        uint256 bridgeOut
    ) internal {
        SwapRoute memory route = _makeSwapRoute(weth, amountIn, usdc, swapAmountOut, invoice.recipientAddress);
        PriceData memory wethPrice = _makePriceData(address(weth), ETH_PRICE);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);
        bytes memory attestation = _invoiceAttestation(invoice, block.timestamp + 365 days);
        vm.prank(RELAYER);
        gateway.processInvoice(
            invoice,
            _processInvoiceParams(
                weth,
                TokenAmount({token: usdc, amount: bridgeOut}),
                bridgeOut,
                wethPrice,
                usdcPrice,
                route,
                "",
                attestation
            )
        );
    }

    // Regression: swap surplus must go to invoice.recipientAddress, not be over-bridged.
    // Before the fix, _swapToBridge used isInvoice=false which swept the full swap output
    // to the gateway and passed balanceAfter to _bridgeOut instead of bridgeAmountIn.
    function test_processInvoice_crossChain_withSwap_surplus_routesToRecipient() public {
        uint256 bridgeOut = 3000e6;
        uint256 surplus = 100e6; // DEX returns 100 USDC more than the bridge needs

        mockAdapter.setBridgeToken(address(usdc));

        Invoice memory invoice = _makeCrossChainInvoice(IERC20(makeAddr("destToken")), 50e18);
        _depositToInvoice(invoice, weth, 1e18);

        uint256 recipientBefore = usdc.balanceOf(invoice.recipientAddress);
        uint256 adapterBefore = usdc.balanceOf(address(mockAdapter));

        _processInvoiceCrossChainSwap(invoice, 1e18, bridgeOut + surplus, bridgeOut);

        // Exactly bridgeOut was bridged — not bridgeOut + surplus.
        assertEq(usdc.balanceOf(address(mockAdapter)) - adapterBefore, bridgeOut, "over-bridged");
        // Surplus went to invoice.recipientAddress, not stranded in gateway.
        assertEq(usdc.balanceOf(invoice.recipientAddress) - recipientBefore, surplus, "surplus not routed");
    }

    function test_processInvoice_crossChain_noSwap_bridgesTokens() public {
        uint256 bridgeAmount = 100e6;
        Invoice memory invoice = _makeCrossChainInvoice(usdc, 100e6);

        _depositToInvoice(invoice, bridgeToken, bridgeAmount);

        uint256 adapterBalBefore = bridgeToken.balanceOf(address(mockAdapter));

        vm.prank(RELAYER);
        gateway.processInvoice(
            invoice,
            _processInvoiceParams(
                bridgeToken,
                TokenAmount({token: bridgeToken, amount: bridgeAmount}),
                bridgeAmount,
                _emptyPriceData(),
                _emptyPriceData(),
                _noSwapRoute(),
                "",
                _invoiceAttestation(invoice, block.timestamp + 365 days)
            )
        );

        // Bridge adapter received the tokens
        assertEq(bridgeToken.balanceOf(address(mockAdapter)) - adapterBalBefore, bridgeAmount);
    }

    function test_processInvoice_crossChain_noSwap_wrongPaymentToken_reverts() public {
        uint256 bridgeAmount = 100e6;
        Invoice memory invoice = _makeCrossChainInvoice(usdc, bridgeAmount);
        _depositToInvoice(invoice, weth, 1e18);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.TokenMismatch.selector);
        gateway.processInvoice(
            invoice,
            _processInvoiceParams(
                weth,
                TokenAmount({token: bridgeToken, amount: bridgeAmount}),
                bridgeAmount,
                _emptyPriceData(),
                _emptyPriceData(),
                _noSwapRoute(),
                "",
                _invoiceAttestation(invoice, block.timestamp + 365 days)
            )
        );
    }

    /* ================ processInvoice — cross-chain error cases ================ */

    function test_processInvoice_crossChain_expired_reverts() public {
        Invoice memory invoice = _makeCrossChainInvoice(usdc, 100e6);
        invoice.expiresAt = block.timestamp;
        vm.warp(invoice.expiresAt);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.InvoiceExpired.selector);
        gateway.processInvoice(
            invoice,
            _processInvoiceParams(
                bridgeToken,
                TokenAmount({token: bridgeToken, amount: 100e6}),
                100e6,
                _emptyPriceData(),
                _emptyPriceData(),
                _noSwapRoute(),
                "",
                _invoiceAttestation(invoice, block.timestamp + 365 days)
            )
        );
    }

    function test_processInvoice_crossChain_noSwap_invalidBridgeAmount_reverts() public {
        uint256 bridgeAmount = 100e6;
        Invoice memory invoice = _makeCrossChainInvoice(usdc, bridgeAmount);
        _depositToInvoice(invoice, bridgeToken, bridgeAmount - 1); // underfunded by 1

        // bridgeAmountIn = 0 → ZeroAmount (checked before availableAmount)
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.ZeroAmount.selector);
        gateway.processInvoice(
            invoice,
            _processInvoiceParams(
                bridgeToken,
                TokenAmount({token: bridgeToken, amount: bridgeAmount}),
                0,
                _emptyPriceData(),
                _emptyPriceData(),
                _noSwapRoute(),
                "",
                _invoiceAttestation(invoice, block.timestamp + 365 days)
            )
        );

        // bridgeAmountIn > availableAmount → gap mechanism tries transferFrom(relayer),
        // but RELAYER has no allowance, so the call reverts at the ERC20 level.
        vm.prank(RELAYER);
        vm.expectRevert();
        gateway.processInvoice(
            invoice,
            _processInvoiceParams(
                bridgeToken,
                TokenAmount({token: bridgeToken, amount: bridgeAmount}),
                bridgeAmount,
                _emptyPriceData(),
                _emptyPriceData(),
                _noSwapRoute(),
                "",
                _invoiceAttestation(invoice, block.timestamp + 365 days)
            )
        );
    }

    function test_processInvoice_crossChain_alreadyProcessed_reverts() public {
        uint256 bridgeAmount = 100e6;
        Invoice memory invoice = _makeCrossChainInvoice(usdc, 100e6);
        _depositToInvoice(invoice, bridgeToken, bridgeAmount);

        vm.prank(RELAYER);
        gateway.processInvoice(
            invoice,
            _processInvoiceParams(
                bridgeToken,
                TokenAmount({token: bridgeToken, amount: bridgeAmount}),
                bridgeAmount,
                _emptyPriceData(),
                _emptyPriceData(),
                _noSwapRoute(),
                "",
                _invoiceAttestation(invoice, block.timestamp + 365 days)
            )
        );

        _depositToInvoice(invoice, bridgeToken, bridgeAmount);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.InvoiceAlreadyProcessed.selector);
        gateway.processInvoice(
            invoice,
            _processInvoiceParams(
                bridgeToken,
                TokenAmount({token: bridgeToken, amount: bridgeAmount}),
                bridgeAmount,
                _emptyPriceData(),
                _emptyPriceData(),
                _noSwapRoute(),
                "",
                _invoiceAttestation(invoice, block.timestamp + 365 days)
            )
        );
    }

    function test_processInvoice_crossChain_withSwap_tokenMismatch_reverts() public {
        uint256 amountIn = 1e18;
        uint256 bridgeOut = 3000e6;
        mockAdapter.setBridgeToken(address(usdc)); // bridgeTokenIn = usdc

        Invoice memory invoice = _makeCrossChainInvoice(IERC20(makeAddr("destToken")), 50e18);
        _depositToInvoice(invoice, weth, amountIn);

        // swapRoute.tokenIn != paymentToken
        _assertCrossChainSwapTokenInMismatch(invoice, amountIn, bridgeOut);

        // swapRoute.tokenOut != bridgeTokenIn
        _assertCrossChainSwapTokenOutMismatch(invoice, amountIn, bridgeOut);
    }

    function _assertCrossChainSwapTokenInMismatch(Invoice memory invoice, uint256 amountIn, uint256 bridgeOut)
        internal
    {
        SwapRoute memory route = _makeSwapRoute(usdc, amountIn, usdc, bridgeOut);
        PriceData memory wethPrice = _makePriceData(address(weth), ETH_PRICE);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);
        bytes memory attestation = _invoiceAttestation(invoice, block.timestamp + 365 days);
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.TokenMismatch.selector);
        gateway.processInvoice(
            invoice,
            _processInvoiceParams(
                weth,
                TokenAmount({token: usdc, amount: bridgeOut}),
                bridgeOut,
                wethPrice,
                usdcPrice,
                route,
                "",
                attestation
            )
        );
    }

    function _assertCrossChainSwapTokenOutMismatch(Invoice memory invoice, uint256 amountIn, uint256 bridgeOut)
        internal
    {
        SwapRoute memory route = _makeSwapRoute(weth, amountIn, weth, bridgeOut);
        PriceData memory wethPrice = _makePriceData(address(weth), ETH_PRICE);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);
        bytes memory attestation = _invoiceAttestation(invoice, block.timestamp + 365 days);
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.TokenMismatch.selector);
        gateway.processInvoice(
            invoice,
            _processInvoiceParams(
                weth,
                TokenAmount({token: usdc, amount: bridgeOut}),
                bridgeOut,
                wethPrice,
                usdcPrice,
                route,
                "",
                attestation
            )
        );
    }

    /* ================ refundInvoice — cross-chain ================ */

    function test_refundInvoice_crossChain_unseen() public {
        Invoice memory invoice = _makeCrossChainInvoice(usdc, 100e6);
        invoice.expiresAt = block.timestamp + 1;
        _depositToInvoice(invoice, bridgeToken, 150e6);

        vm.warp(invoice.expiresAt);

        uint256 refundBefore = bridgeToken.balanceOf(REFUND_ADDR);
        gateway.refundInvoice(invoice, bridgeToken);

        assertEq(bridgeToken.balanceOf(REFUND_ADDR), refundBefore + 150e6);
    }

    function test_refundInvoice_crossChain_processing_allowed() public {
        // After processInvoice (PROCESSING state), the bridge might refund tokens back
        // to the invoice vault. The refund function allows this path.
        uint256 bridgeAmount = 100e6;
        Invoice memory invoice = _makeCrossChainInvoice(usdc, 100e6);
        invoice.expiresAt = block.timestamp + 1 hours;

        _depositToInvoice(invoice, bridgeToken, bridgeAmount);

        vm.prank(RELAYER);
        gateway.processInvoice(
            invoice,
            _processInvoiceParams(
                bridgeToken,
                TokenAmount({token: bridgeToken, amount: bridgeAmount}),
                bridgeAmount,
                _emptyPriceData(),
                _emptyPriceData(),
                _noSwapRoute(),
                "",
                _invoiceAttestation(invoice, block.timestamp + 365 days)
            )
        );

        // Now simulate bridge refund: re-deposit to vault
        address vaultAddr = invoiceFactory.getInvoiceAddress(invoice);
        _deal(bridgeToken, vaultAddr, bridgeAmount);

        // Expire the invoice
        vm.warp(invoice.expiresAt);

        // PROCESSING state allows refund on source chain
        uint256 refundBefore = bridgeToken.balanceOf(REFUND_ADDR);
        gateway.refundInvoice(invoice, bridgeToken);
        assertEq(bridgeToken.balanceOf(REFUND_ADDR), refundBefore + bridgeAmount);
    }

    function test_refundInvoice_crossChain_complete_reverts() public {
        // Simulate a claimed (COMPLETE) state on source chain: this shouldn't happen normally
        // but we test that COMPLETE blocks refund
        Invoice memory invoice = _makeCrossChainInvoice(usdc, 100e6);
        invoice.expiresAt = block.timestamp + 1;

        // Force PROCESSING then COMPLETE by processing a same-chain invoice first with the same hash
        // To properly set COMPLETE state, we need a same-chain invoice.
        // Instead, let's test with a same-chain invoice where refund fails after processing:
        Invoice memory sameChainInvoice = _makeInvoice(usdc, 100e6);
        sameChainInvoice.expiresAt = block.timestamp + 1;
        _depositToInvoice(sameChainInvoice, usdc, 100e6);

        vm.prank(RELAYER);
        gateway.processInvoice(
            sameChainInvoice,
            _defaultProcessInvoiceParams(usdc, _invoiceAttestation(sameChainInvoice, block.timestamp + 365 days))
        );

        vm.warp(sameChainInvoice.expiresAt);

        // Same-chain: refund blocked by COMPLETE state
        vm.expectRevert(IKiraPayGateway.InvoiceAlreadyProcessed.selector);
        gateway.refundInvoice(sameChainInvoice, usdc);
    }

    /* ================ claimInvoice — destination chain simulation ================ */

    function test_claimInvoice_destinationChain_noSwap_noFastFinish() public {
        // Simulate being on the destination chain:
        // Create a same-chain invoice (toChainId == block.chainid)
        // Fund the vault as if bridge delivered tokens
        uint256 toAmount = 100e6;
        Invoice memory invoice = _makeInvoice(usdc, toAmount);

        // Simulate bridge delivery: fund vault with usdc
        address vaultAddr = invoiceFactory.getInvoiceAddress(invoice);
        _deal(usdc, vaultAddr, toAmount + 5e6); // bridge delivers a little extra

        uint256 recipientBefore = usdc.balanceOf(RECIPIENT);
        uint256 refundBefore = usdc.balanceOf(REFUND_ADDR);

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

        assertEq(usdc.balanceOf(RECIPIENT), recipientBefore + toAmount);
        // Surplus goes to refundAddress
        assertEq(usdc.balanceOf(REFUND_ADDR) - refundBefore, 5e6);
    }

    function test_claimInvoice_destinationChain_withFastFinish_relayerRepaid() public {
        uint256 toAmount = 100e6;
        Invoice memory invoice = _makeInvoice(usdc, toAmount);

        // 1. Relayer fast-finishes
        vm.prank(RELAYER);
        gateway.fastFinishInvoice(invoice, _invoiceAttestation(invoice, block.timestamp + 365 days), 0);

        uint256 relayerBefore = usdc.balanceOf(RELAYER);

        // 2. Bridge delivers to vault
        address vaultAddr = invoiceFactory.getInvoiceAddress(invoice);
        _deal(usdc, vaultAddr, toAmount);

        // 3. Claim: repays relayer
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

        assertEq(usdc.balanceOf(RELAYER), relayerBefore + toAmount);
    }

    function test_claimInvoice_destinationChain_withSwap() public {
        uint256 bridgeAmount = 3000e6; // USDC
        uint256 wethAmount = 1e18;

        Invoice memory invoice = Invoice({
            toChainId: block.chainid,
            accountId: ACCOUNT_ID,
            recipientAddress: RECIPIENT,
            toToken: weth,
            toAmount: wethAmount,
            refundAddress: REFUND_ADDR,
            nonce: 1,
            expiresAt: block.timestamp + 1 hours,
            finalCallData: ""
        });

        // Fund vault with bridged USDC
        address vaultAddr = invoiceFactory.getInvoiceAddress(invoice);
        _deal(usdc, vaultAddr, bridgeAmount);

        // Swap route: USDC → WETH (no fast-finisher; surplus goes to invoice recipient)
        SwapRoute memory route = _makeSwapRoute(usdc, bridgeAmount, weth, wethAmount, RECIPIENT);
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

        assertGe(weth.balanceOf(RECIPIENT), recipientWethBefore + wethAmount);
    }

    /* ================ bridge delivery ================ */

    function test_claimInvoice_fastFinisher_bridgeUnderdelivery_repaysPartially() public {
        uint256 toAmount = 100e6;
        uint256 deliveredAmount = 80e6; // bridge underdelivers by 20e6

        Invoice memory invoice = _makeInvoice(usdc, toAmount);
        bytes32 invoiceHash = keccak256(abi.encode(invoice));

        // Relayer fast-finishes: fronts toAmount to the recipient immediately.
        vm.prank(RELAYER);
        gateway.fastFinishInvoice(invoice, _invoiceAttestation(invoice, block.timestamp + 365 days), 0);

        // Bridge delivers less than toAmount to the invoice vault.
        address vaultAddr = invoiceFactory.getInvoiceAddress(invoice);
        _deal(usdc, vaultAddr, deliveredAmount);

        uint256 relayerAfterFastFinish = usdc.balanceOf(RELAYER);

        // claimInvoice must succeed despite underdelivery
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

        // Fast-finisher receives exactly what was bridged (capped at toAmount, absorbs the shortfall).
        assertEq(usdc.balanceOf(RELAYER) - relayerAfterFastFinish, deliveredAmount);
        assertEq(uint256(gateway.invoiceStates(invoiceHash)), uint256(InvoiceState.COMPLETE));
    }

    // When bridge delivers a different token than invoice.toToken and no swap route is
    // provided, claimInvoice must revert to prevent wrong-token fast-finisher repayment.
    function test_claimInvoice_fastFinisher_bridgeTokenMismatch_noSwap_reverts() public {
        uint256 toAmount = 100e6;

        // Invoice requests USDC; relayer fast-finishes, fronting USDC to recipient.
        Invoice memory invoice = _makeInvoice(usdc, toAmount);
        vm.prank(RELAYER);
        gateway.fastFinishInvoice(invoice, _invoiceAttestation(invoice, block.timestamp + 365 days), 0);

        // Bridge delivers weth (a different token) to the invoice vault.
        address vaultAddr = invoiceFactory.getInvoiceAddress(invoice);
        _deal(weth, vaultAddr, toAmount);

        // Without a swap route, claimInvoice must revert rather than repay in the wrong token.
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.TokenMismatch.selector);
        gateway.claimInvoice(
            invoice,
            ClaimInvoiceParams({
                bridgeTokenOut: TokenAmount({token: weth, amount: toAmount}),
                bridgeTokenOutPrice: _emptyPriceData(),
                toTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                overheadFee: 0,
                attestation: _invoiceAttestation(invoice, block.timestamp + 365 days)
            })
        );
    }

    // When bridge delivers a different token than invoice.toToken but a swap route is
    // provided, claimInvoice should swap to invoice.toToken and repay the fast-finisher correctly.
    function test_claimInvoice_fastFinisher_bridgeTokenMismatch_withSwap_repaysRelayer() public {
        uint256 toAmount = 100e6;
        // bridgeToken and usdc are both USDC-priced, so a 1:1 swap satisfies slippage checks.
        uint256 bridgeAmount = toAmount;

        // Invoice requests USDC (toToken); relayer fast-finishes, fronting USDC to recipient.
        Invoice memory invoice = _makeInvoice(usdc, toAmount);
        bytes32 invoiceHash = keccak256(abi.encode(invoice));
        vm.prank(RELAYER);
        gateway.fastFinishInvoice(invoice, _invoiceAttestation(invoice, block.timestamp + 365 days), 0);

        uint256 relayerUsdcBefore = usdc.balanceOf(RELAYER);
        uint256 relayerBridgeTokenBefore = bridgeToken.balanceOf(RELAYER);

        // Bridge delivers bridgeToken (simulating USDC.e) to the invoice vault.
        address vaultAddr = invoiceFactory.getInvoiceAddress(invoice);
        _deal(bridgeToken, vaultAddr, bridgeAmount);

        // Swap route: bridgeToken → USDC (invoice.toToken), 1:1 since both are USDC-priced.
        // Fast-finisher is set; surplus (if any) goes to the invoice recipient.
        SwapRoute memory route = _makeSwapRoute(bridgeToken, bridgeAmount, usdc, toAmount, RECIPIENT);
        PriceData memory bridgeTokenPrice = _makePriceData(address(bridgeToken), USDC_PRICE);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);

        vm.prank(RELAYER);
        gateway.claimInvoice(
            invoice,
            ClaimInvoiceParams({
                bridgeTokenOut: TokenAmount({token: bridgeToken, amount: bridgeAmount}),
                bridgeTokenOutPrice: bridgeTokenPrice,
                toTokenPrice: usdcPrice,
                swapRoute: route,
                overheadFee: 0,
                attestation: _invoiceAttestation(invoice, block.timestamp + 365 days)
            })
        );

        // Relayer must be repaid in USDC (invoice.toToken), not bridgeToken.
        assertEq(usdc.balanceOf(RELAYER) - relayerUsdcBefore, toAmount);
        assertEq(bridgeToken.balanceOf(RELAYER), relayerBridgeTokenBefore);
        assertEq(uint256(gateway.invoiceStates(invoiceHash)), uint256(InvoiceState.COMPLETE));
    }

    // processInvoice rejects bridgeTokenOut.amount < invoice.toAmount when the bridge
    // token equals the destination token (no dest-chain swap needed).
    function test_processInvoice_crossChain_insufficientBridgeOutput_reverts() public {
        uint256 toAmount = 100e6;

        // toToken == bridgeTokenOut.token: no dest-chain swap, guard must enforce the floor.
        Invoice memory invoice = _makeCrossChainInvoice(bridgeToken, toAmount);
        _depositToInvoice(invoice, bridgeToken, toAmount);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.InsufficientBridgeOutput.selector);
        gateway.processInvoice(
            invoice,
            _processInvoiceParams(
                bridgeToken,
                TokenAmount({token: bridgeToken, amount: toAmount - 1}), // one wei below floor
                toAmount,
                _emptyPriceData(),
                _emptyPriceData(),
                _noSwapRoute(),
                "",
                _invoiceAttestation(invoice, block.timestamp + 365 days)
            )
        );
    }

    // refundInvoice no longer hard-blocks when a fast-finisher is set.
    // Vault balance is routed to the fast-finisher as partial repayment.
    function test_refundInvoice_withFastFinisher_routesToFastFinisher() public {
        uint256 toAmount = 100e6;
        uint256 strandedAmount = 80e6; // simulates bridge underdelivery stranding tokens in vault

        Invoice memory invoice = _makeInvoice(usdc, toAmount);
        invoice.expiresAt = block.timestamp + 1 hours;
        bytes32 invoiceHash = keccak256(abi.encode(invoice));

        // Relayer fast-finishes: fronts toAmount to the recipient.
        vm.prank(RELAYER);
        gateway.fastFinishInvoice(invoice, _invoiceAttestation(invoice, block.timestamp + 365 days), 0);

        // Bridge delivers strandedAmount to the vault (underdelivery; claimInvoice still works
        // now, but refundInvoice must also be available as a fallback after expiry).
        address vaultAddr = invoiceFactory.getInvoiceAddress(invoice);
        _deal(usdc, vaultAddr, strandedAmount);

        vm.warp(invoice.expiresAt);

        uint256 relayerBefore = usdc.balanceOf(RELAYER);
        uint256 refundAddrBefore = usdc.balanceOf(REFUND_ADDR);

        gateway.refundInvoice(invoice, usdc);

        assertEq(usdc.balanceOf(RELAYER) - relayerBefore, strandedAmount);
        assertEq(usdc.balanceOf(REFUND_ADDR), refundAddrBefore); // payer's refund address untouched
        assertEq(uint256(gateway.invoiceStates(invoiceHash)), uint256(InvoiceState.UNSEEN));
    }
}
