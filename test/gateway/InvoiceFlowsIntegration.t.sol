// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

import {InvoiceState} from "../../src/interfaces/IKiraPayGateway.sol";
import {Invoice, SwapRoute, ClaimInvoiceParams} from "../../src/libraries/KiraPayTypes.sol";
import {TokenAmount} from "../../src/libraries/TokenUtils.sol";
import {PriceData} from "../../src/interfaces/IKiraPayPricer.sol";

import {IntegrationBaseTest} from "../base/IntegrationBaseTest.t.sol";
import {MockPaymentHandler} from "../base/MockContracts.sol";

/// @notice End-to-end invoice payment flow tests.
///
/// Each test covers a complete payment path — deposit, optional fast-finish,
/// processInvoice (or processInvoice → bridge out), and claim — rather than
/// testing a single gateway function in isolation.
///
/// -----------------------------------------------------------------
/// Running environments
/// -----------------------------------------------------------------
///   Default (no env vars):
///     forge test --match-contract InvoiceFlowIntegrationTest
///
///   Base mainnet fork:
///     BASE_RPC_URL=<rpc> FLOW_TEST_ENV=BASE_MAINNET forge test --match-contract InvoiceFlowIntegrationTest
///
///   Ethereum mainnet fork:
///     ETH_RPC_URL=<rpc> FLOW_TEST_ENV=ETH_MAINNET forge test --match-contract InvoiceFlowIntegrationTest
///
/// -----------------------------------------------------------------
/// Bridger mode
/// -----------------------------------------------------------------
///   On LOCAL: MockBridgeAdapter is used.
///   On fork environments: KiraAcrossBridger (set by IntegrationBaseTest.setUp())
///   replaces MockBridgeAdapter and points at the real SpokePool, so cross-chain
///   tests exercise the actual Across path.
///
/// -----------------------------------------------------------------
/// Cross-chain helpers
/// -----------------------------------------------------------------
///   Use _makeCrossChainInvoice() for all cross-chain invoices — it uses
///   activeDstChainId which is always != block.chainid in all three environments.
///
/// -----------------------------------------------------------------
/// Cross-chain simulation
/// -----------------------------------------------------------------
///   vm.chainId(activeDstChainId) is used mid-test to simulate switching to the
///   destination chain. OpenZeppelin's EIP-712 recomputes the domain separator
///   dynamically when block.chainid changes, so attestations generated after the
///   switch are valid for the destination-chain gateway calls.
///
///   Bridge delivery is simulated with deal(), which patches the vault balance
///   directly without requiring real cross-chain messaging.
// -----------------------------------------------------------------
contract InvoiceFlowIntegrationTest is IntegrationBaseTest {
    /* ====================================================================
       Path 1 — same-chain: swap WETH → USDC, with fast-finish (no surplus)

       deposit WETH → fastFinishInvoice (relayer fronts USDC) → processInvoice
       (swap WETH→USDC, relayer repaid from swap proceeds)

       The relayer fast-finishes immediately (delivers USDC from its own balance)
       while the vault holds WETH that still needs to be swapped.
       processInvoice then swaps WETH → USDC and repays the relayer.
    ==================================================================== */

    function test_flow_invoice_sameChain_fastFinish_then_process_noSurplus() public {
        uint256 wethIn = 1e18;
        uint256 toAmount = 3000e6; // USDC at ETH_PRICE ($3000/ETH) — satisfies slippage check

        Invoice memory invoice = _makeInvoice(usdc, toAmount);
        bytes32 invoiceHash = keccak256(abi.encode(invoice));
        bytes memory attestation = _invoiceAttestation(invoice, block.timestamp + 365 days);

        // 1. Payer deposits WETH into vault — invoice demands USDC, so a swap is required later.
        _depositToInvoice(invoice, weth, wethIn);

        // 2. Relayer fast-finishes: delivers toAmount of USDC to recipient immediately from its own balance.
        uint256 recipientBefore = usdc.balanceOf(RECIPIENT);
        uint256 relayerBefore = usdc.balanceOf(RELAYER);
        vm.prank(RELAYER);
        gateway.fastFinishInvoice(invoice, attestation, 0);

        assertEq(usdc.balanceOf(RECIPIENT), recipientBefore + toAmount);
        assertEq(gateway.invoiceFastFinisher(invoiceHash), RELAYER);

        // 3. Relayer processInvoice: sweeps WETH vault, swaps WETH→USDC, repays the fast finisher.
        //    Fast-finish repay path skips the fee; swapOut == toAmount so no surplus.
        _processInvoiceRepaySwap(invoice, wethIn, toAmount, attestation);

        // Relayer is fully repaid (net zero after fast-finish spend); state = COMPLETE.
        assertEq(usdc.balanceOf(RELAYER), relayerBefore);
        assertEq(uint256(gateway.invoiceStates(invoiceHash)), uint256(InvoiceState.COMPLETE));
    }

    /* ====================================================================
       Path 2 — same-chain: swap WETH → USDC, deliver via payment handler

       deposit WETH → processInvoice (swap + finalCall) → handler receives USDC
    ==================================================================== */

    function test_flow_invoice_sameChain_process_withSwap_withFinalCall() public {
        uint256 wethIn = 1e18; // WETH deposited by payer
        uint256 toAmount = 2990e6; // min USDC the invoice specifies for delivery
        uint256 swapOut = 3000e6; // mock router gives 3000 USDC; 10e6 surplus → recipientAddress

        // Encode payment handler as the delivery destination in finalCallData.
        bytes memory handlerCalldata = abi.encodeCall(MockPaymentHandler.handleERC20, (usdc, toAmount, ""));
        Invoice memory invoice = Invoice({
            toChainId: block.chainid,
            accountId: ACCOUNT_ID,
            recipientAddress: RECIPIENT,
            toToken: usdc,
            toAmount: toAmount,
            refundAddress: REFUND_ADDR,
            nonce: 1,
            expiresAt: block.timestamp + 1 hours,
            finalCallData: abi.encode(address(mockHandler), handlerCalldata)
        });

        // 1. Payer deposits WETH into vault.
        _depositToInvoice(invoice, weth, wethIn);
        uint256 handlerBefore = usdc.balanceOf(address(mockHandler));

        // 2. Relayer processInvoice: swaps WETH → USDC, forwards toAmount to payment handler via finalCall.
        _processSameChainSwapInvoice(invoice, wethIn, swapOut);

        // Handler received at least toAmount USDC; 10e6 surplus sent to refundAddress; state = COMPLETE.
        assertGe(usdc.balanceOf(address(mockHandler)) - handlerBefore, toAmount);
        assertEq(uint256(gateway.invoiceStates(keccak256(abi.encode(invoice)))), uint256(InvoiceState.COMPLETE));
    }

    function _processSameChainSwapInvoice(Invoice memory invoice, uint256 wethIn, uint256 swapOut) internal {
        bytes memory attestation = _invoiceAttestation(invoice, block.timestamp + 365 days);
        vm.prank(RELAYER);
        gateway.processInvoice(
            invoice,
            _processInvoiceParams(
                weth,
                TokenAmount({token: IERC20(address(0)), amount: 0}),
                0,
                _makePriceData(address(weth), ETH_PRICE),
                _makePriceData(address(usdc), USDC_PRICE),
                _makeSwapRoute(weth, wethIn, usdc, swapOut),
                "",
                attestation
            )
        );
    }

    /* ====================================================================
       Test 3 — cross-chain: process → fast-finish on dest → bridge delivers → claim (relayer repaid)
       ====================================================================
       SOURCE: deposit → processInvoice (PROCESSING, bridge out)
       DEST:   fastFinishInvoice (relayer fronts) → bridge delivery → claimInvoice (relayer repaid)
    ==================================================================== */

    function test_flow_invoice_crossChain_process_then_fastFinish_then_claim() public {
        uint256 toAmount = 100e6;
        // toToken = bridgeToken: the no-swap claim path requires bridgeTokenOut == toToken.
        // In LOCAL mode bridgeToken is a distinct mock; in fork mode bridgeToken = usdc — both work.
        Invoice memory invoice = _makeCrossChainInvoice(IERC20(address(bridgeToken)), toAmount);
        bytes32 invoiceHash = keccak256(abi.encode(invoice));
        address vaultAddr = invoiceFactory.getInvoiceAddress(invoice);

        // 1. Payer deposits bridgeToken into the vault on source chain.
        _depositToInvoice(invoice, bridgeToken, toAmount);

        // 2. Source-chain processInvoice: sweeps vault, bridges toAmount to destination vault.
        vm.prank(RELAYER);
        gateway.processInvoice(
            invoice,
            _processInvoiceParams(
                IERC20(address(bridgeToken)),
                TokenAmount({token: IERC20(address(bridgeToken)), amount: toAmount}),
                toAmount,
                _emptyPriceData(),
                _emptyPriceData(),
                _noSwapRoute(),
                _bridgeExtraData(),
                _invoiceAttestation(invoice, block.timestamp + 365 days)
            )
        );
        assertEq(uint256(gateway.invoiceStates(invoiceHash)), uint256(InvoiceState.PROCESSING));

        // 3. Simulate being on the destination chain; attestations generated after this call
        //    use the updated domain separator (block.chainid = activeDstChainId).
        vm.chainId(activeDstChainId);

        // 4. Provision relayer with bridgeToken for fast-finish delivery.
        //    (LOCAL: bridgeToken is a separate mock with no prior relayer balance;
        //     fork: deal resets to exact amount, approval is already max for usdc = bridgeToken.)
        deal(address(bridgeToken), RELAYER, toAmount);
        vm.prank(RELAYER);
        IERC20(address(bridgeToken)).approve(address(gateway), type(uint256).max);

        uint256 recipientBefore = IERC20(address(bridgeToken)).balanceOf(RECIPIENT);
        uint256 relayerBefore = IERC20(address(bridgeToken)).balanceOf(RELAYER);
        bytes memory destAttestation = _invoiceAttestation(invoice, block.timestamp + 365 days);

        // 5. Relayer fast-finishes on destination: delivers toAmount to recipient immediately.
        vm.prank(RELAYER);
        gateway.fastFinishInvoice(invoice, destAttestation, 0);
        assertEq(IERC20(address(bridgeToken)).balanceOf(RECIPIENT), recipientBefore + toAmount);

        // 6. Bridge delivers: fund vault with bridgeToken (simulates cross-chain transfer arriving).
        deal(address(bridgeToken), vaultAddr, toAmount);

        // 7. Relayer claimInvoice on destination: sweeps vault, repays fast finisher (no swap needed).
        vm.prank(RELAYER);
        gateway.claimInvoice(
            invoice,
            ClaimInvoiceParams({
                bridgeTokenOut: TokenAmount({token: IERC20(address(bridgeToken)), amount: toAmount}),
                bridgeTokenOutPrice: _emptyPriceData(),
                toTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                overheadFee: 0,
                attestation: destAttestation
            })
        );

        // Relayer is fully repaid (net zero after fast-finish spend); state = COMPLETE.
        assertEq(IERC20(address(bridgeToken)).balanceOf(RELAYER), relayerBefore);
        assertEq(uint256(gateway.invoiceStates(invoiceHash)), uint256(InvoiceState.COMPLETE));
    }

    /* ====================================================================
       Test 4 — cross-chain: process → bridge delivers → claim (no fast-finish, recipient paid)
       ====================================================================
       SOURCE: deposit → processInvoice (PROCESSING, bridge out)
       DEST:   bridge delivery → claimInvoice (recipient paid directly)
    ==================================================================== */

    function test_flow_invoice_crossChain_process_then_claim_noFastFinish() public {
        uint256 toAmount = 100e6;
        // toToken = bridgeToken for no-swap claim compatibility across all environments.
        Invoice memory invoice = _makeCrossChainInvoice(IERC20(address(bridgeToken)), toAmount);
        bytes32 invoiceHash = keccak256(abi.encode(invoice));
        address vaultAddr = invoiceFactory.getInvoiceAddress(invoice);

        // 1. Payer deposits bridgeToken into vault on source chain.
        _depositToInvoice(invoice, bridgeToken, toAmount);

        // 2. Source-chain processInvoice: sweeps vault and bridges to destination.
        vm.prank(RELAYER);
        gateway.processInvoice(
            invoice,
            _processInvoiceParams(
                IERC20(address(bridgeToken)),
                TokenAmount({token: IERC20(address(bridgeToken)), amount: toAmount}),
                toAmount,
                _emptyPriceData(),
                _emptyPriceData(),
                _noSwapRoute(),
                _bridgeExtraData(),
                _invoiceAttestation(invoice, block.timestamp + 365 days)
            )
        );
        assertEq(uint256(gateway.invoiceStates(invoiceHash)), uint256(InvoiceState.PROCESSING));

        // 3. Simulate being on the destination chain.
        vm.chainId(activeDstChainId);

        // 4. Bridge delivers: fund vault with bridgeToken.
        deal(address(bridgeToken), vaultAddr, toAmount);
        uint256 recipientBefore = IERC20(address(bridgeToken)).balanceOf(RECIPIENT);

        // 5. Relayer claimInvoice on destination: sweeps vault and delivers to recipient (no fast finisher).
        vm.prank(RELAYER);
        gateway.claimInvoice(
            invoice,
            ClaimInvoiceParams({
                bridgeTokenOut: TokenAmount({token: IERC20(address(bridgeToken)), amount: toAmount}),
                bridgeTokenOutPrice: _emptyPriceData(),
                toTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                overheadFee: 0,
                attestation: _invoiceAttestation(invoice, block.timestamp + 365 days)
            })
        );

        // Recipient received toAmount directly; state = COMPLETE.
        assertEq(IERC20(address(bridgeToken)).balanceOf(RECIPIENT), recipientBefore + toAmount);
        assertEq(uint256(gateway.invoiceStates(invoiceHash)), uint256(InvoiceState.COMPLETE));
    }

    /* ====================================================================
       Test 5 — cross-chain: process with WETH→USDC swap+bridge → claim with USDC→WETH swap
       ====================================================================
       SOURCE: deposit WETH → processInvoice (swap WETH→USDC, bridge USDC to dest)
       DEST:   bridge delivers USDC → claimInvoice (swap USDC→WETH, recipient gets WETH)
    ==================================================================== */

    function test_flow_invoice_crossChain_process_withSwap_then_claim_withSwap() public {
        uint256 wethIn = 1e18; // WETH deposited by payer on source chain
        uint256 usdcBridged = 3000e6; // USDC produced by source swap and delivered to dest vault
        uint256 toAmount = 1e18; // 1 WETH expected by invoice at destination

        // Configure bridge adapter so getBridgeTokenIn returns usdc for this test.
        mockAdapter.setBridgeToken(address(usdc));

        Invoice memory invoice = _makeCrossChainInvoice(weth, toAmount);
        bytes32 invoiceHash = keccak256(abi.encode(invoice));
        address vaultAddr = invoiceFactory.getInvoiceAddress(invoice);

        // 1. Payer deposits WETH into vault on source chain.
        _depositToInvoice(invoice, weth, wethIn);

        // 2. Source-chain processInvoice: swaps WETH → USDC via mock router, bridges USDC to dest vault.
        _processInvoiceSwapAndBridge(invoice, wethIn, usdcBridged);
        assertEq(uint256(gateway.invoiceStates(invoiceHash)), uint256(InvoiceState.PROCESSING));

        // 3. Simulate being on the destination chain.
        vm.chainId(activeDstChainId);

        // 4. Bridge delivers: fund dest vault with USDC (simulates cross-chain transfer arriving).
        deal(address(usdc), vaultAddr, usdcBridged);
        uint256 recipientWethBefore = weth.balanceOf(RECIPIENT);

        // 5. Relayer claimInvoice on destination: swaps USDC → WETH, delivers WETH to recipient.
        bytes memory destAttestation = _invoiceAttestation(invoice, block.timestamp + 365 days);
        vm.prank(RELAYER);
        gateway.claimInvoice(
            invoice,
            ClaimInvoiceParams({
                bridgeTokenOut: TokenAmount({token: usdc, amount: usdcBridged}),
                bridgeTokenOutPrice: _makePriceData(address(usdc), USDC_PRICE),
                toTokenPrice: _makePriceData(address(weth), ETH_PRICE),
                swapRoute: _makeSwapRoute(usdc, usdcBridged, weth, toAmount, RECIPIENT),
                overheadFee: 0,
                attestation: destAttestation
            })
        );

        // Recipient received at least toAmount WETH; state = COMPLETE.
        assertGe(weth.balanceOf(RECIPIENT), recipientWethBefore + toAmount);
        assertEq(uint256(gateway.invoiceStates(invoiceHash)), uint256(InvoiceState.COMPLETE));
    }

    /* ====================================================================
       Helpers
    ==================================================================== */

    /// @dev Same-chain processInvoice with WETH→USDC swap; repays fast finisher when one is recorded.
    function _processInvoiceRepaySwap(Invoice memory invoice, uint256 wethIn, uint256 usdcOut, bytes memory attestation)
        internal
    {
        PriceData memory wethPrice = _makePriceData(address(weth), ETH_PRICE);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);
        // A fast-finisher is always set before this helper is called; surplus goes to the invoice recipient.
        SwapRoute memory route = _makeSwapRoute(weth, wethIn, usdc, usdcOut, invoice.recipientAddress);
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

    /// @dev Isolated helper to avoid stack-too-deep in test_flow_invoice_crossChain_process_withSwap_then_claim_withSwap.
    function _processInvoiceSwapAndBridge(Invoice memory invoice, uint256 wethIn, uint256 usdcBridged) internal {
        PriceData memory wethPrice = _makePriceData(address(weth), ETH_PRICE);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);
        // Cross-chain: no final call at source; surplusRecipient = invoice.recipientAddress (merchant).
        SwapRoute memory route = _makeSwapRoute(weth, wethIn, usdc, usdcBridged, invoice.recipientAddress);
        bytes memory attestation = _invoiceAttestation(invoice, block.timestamp + 365 days);
        vm.prank(RELAYER);
        gateway.processInvoice(
            invoice,
            _processInvoiceParams(
                weth,
                TokenAmount({token: usdc, amount: usdcBridged}),
                usdcBridged, // bridgeAmountIn = min USDC from swap = what the bridge receives
                wethPrice,
                usdcPrice,
                route,
                _bridgeExtraData(),
                attestation
            )
        );
    }
}
