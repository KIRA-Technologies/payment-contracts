// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

import {InvoiceState} from "../../src/interfaces/IKiraPayGateway.sol";
import {Invoice, ClaimInvoiceParams, SwapRoute} from "../../src/libraries/KiraPayTypes.sol";
import {PriceData} from "../../src/interfaces/IKiraPayPricer.sol";
import {TokenAmount} from "../../src/libraries/TokenUtils.sol";
import {KiraAcrossBridger} from "../../src/core/KiraAcrossBridger.sol";
import {V3SpokePoolInterface} from "../../src/bridgers/V3SpokePoolInterface.sol";

import {IntegrationBaseTest} from "../base/IntegrationBaseTest.t.sol";

/// @notice End-to-end invoice flow using a real Across API quote on a Base mainnet fork.
///
/// Tests that processInvoice correctly calls SpokePool.depositV3 with real API-derived
/// parameters, then simulates destination-chain claim via vm.chainId + deal().
///
/// -----------------------------------------------------------------
/// Running
/// -----------------------------------------------------------------
///   BASE_RPC_URL=<rpc> FLOW_TEST_ENV=BASE_MAINNET forge test \
///     --match-contract InvoiceAcrossIntegrationTest -vvv
///
/// Skipped automatically when FLOW_TEST_ENV is not BASE_MAINNET.
///
/// -----------------------------------------------------------------
/// Quote source
/// -----------------------------------------------------------------
///   Across /swap/approval API
///
/// -----------------------------------------------------------------
/// Bridge flow
/// -----------------------------------------------------------------
///   SOURCE (Base, chainId 8453):
///     Payer vault holds 10 USDC (Base) → processInvoice → real SpokePool.depositV3
///
///   DESTINATION (simulated as Ethereum via vm.chainId + deal):
///     Vault funded with the bridge output amount → claimInvoice → recipient paid.
contract InvoiceAcrossIntegrationTest is IntegrationBaseTest {
    /* ================ Quote constants ================ */
    // Decoded from swapTx.data in the Across /swap/approval API response.

    /// USDC deposited on Base (exactInput amount bridged to the SpokePool).
    uint256 internal constant BRIDGE_IN_AMOUNT = 10_000_000; // 10 USDC

    /// USDC guaranteed to arrive on Ethereum (outputAmount from the quote).
    uint256 internal constant BRIDGE_OUT_AMOUNT = 9_902_676; // ~9.9 USDC

    /// quoteTimestamp decoded from depositV3 calldata (slot 8).
    uint32 internal constant QUOTE_TIMESTAMP = 1_777_530_647;

    /// fillDeadline decoded from depositV3 calldata (slot 9): quoteTimestamp + ~68 min.
    uint32 internal constant FILL_DEADLINE = 1_777_534_775;

    /// exclusiveRelayer decoded from depositV3 calldata (slot 7).
    address internal constant EXCLUSIVE_RELAYER = 0x394311A6Aaa0D8E3411D8b62DE4578D41322d1bD;

    /// exclusivityDeadline decoded from depositV3 calldata (slot 10).
    /// Value 18 is already in the past relative to QUOTE_TIMESTAMP → no exclusivity enforced.
    uint32 internal constant EXCLUSIVITY_DL = 18;

    /* ================ Swap+Bridge quote constants (WETH → USDC on ETH) ================ */
    // Across /swap/approval API, anyToBridgeable, exactInput.
    //
    // The origin swap (WETH → USDC via SushiSwap/LiFi) is performed by MockSwapRouter in
    // this test — the KiraPay executor supports any whitelisted router and the key assertion
    // is the real SpokePool.depositV3 call, not the specific DEX used for the swap.

    /// WETH in the payer vault on Base (exactInput to the origin swap).
    uint256 internal constant WSWAP_WETH_IN = 10_000_000_000_000_000; // 0.01 WETH

    /// USDC forwarded to the SpokePool after the origin swap (bridge inputAmount).
    /// = steps.bridge.inputAmount = swap minOutputAmount.
    uint256 internal constant WSWAP_BRIDGE_IN = 22_873_404; // ~22.87 USDC

    /// USDC guaranteed to arrive on Ethereum (bridge outputAmount).
    /// = steps.bridge.outputAmount = quote minOutputAmount.
    uint256 internal constant WSWAP_BRIDGE_OUT = 22_767_871; // ~22.77 USDC

    /// quoteTimestamp decoded from swapTx.data (SwapAndBridge → depositV3 params).
    uint32 internal constant WSWAP_QUOTE_TS = 1_777_705_403;

    /// fillDeadline decoded from swapTx.data: quoteTimestamp + ~2 hours.
    uint32 internal constant WSWAP_FILL_DEADLINE = 1_777_712_603;

    /// exclusiveRelayer decoded from swapTx.data.
    address internal constant WSWAP_EXCLUSIVE_RELAYER = 0xeF1eC136931Ab5728B0783FD87D109c9D15D31F1;

    /// exclusivityDeadline (relative seconds from block.timestamp, same semantics as EXCLUSIVITY_DL).
    uint32 internal constant WSWAP_EXCLUSIVITY_DL = 18;

    /// Implied ETH price from the quote (~$2287/ETH: 0.01 WETH → 22873404 USDC).
    /// computeMinSwapOutput at DEFAULT_SLIPPAGE_BPS=100: 2287 * 9900 = 22641300 ≤ WSWAP_BRIDGE_IN.
    /// Using ETH_PRICE ($3000) would give a floor of 29700000 > WSWAP_BRIDGE_IN → revert.
    uint256 internal constant WSWAP_ETH_PRICE = 2287e18;

    /* ================ Native ETH bridge constants (ETH → WETH on Ethereum) ================ */
    // 0.01 ETH on Base bridged directly to WETH on Ethereum via Across.
    // No origin swap — exercises KiraAcrossBridger._depositNative (bridgeTokenIn == address(0)).
    // ExtraData reuses WSWAP_* timestamps so vm.warp(WSWAP_QUOTE_TS) applies to both tests.
    // Note: SpokePool.depositV3 does not validate output amounts at deposit time — any positive
    // amount is accepted. The ~1% fee is illustrative; real quotes would differ.

    /// Native ETH swept from the invoice vault and forwarded to the SpokePool as msg.value.
    uint256 internal constant NETH_BRIDGE_IN = 10_000_000_000_000_000; // 0.01 ETH

    /// WETH guaranteed to arrive on Ethereum (illustrative ~1% bridge fee).
    uint256 internal constant NETH_BRIDGE_OUT = 9_900_000_000_000_000; // 0.0099 WETH

    /* ================ Setup ================ */

    function setUp() public override {
        super.setUp();

        // super.setUp() deploys KiraAcrossBridger with route:
        //   bridgeTokenIn  = USDC_BASE  bridgeTokenOut = USDC_BASE  (single-fork simplification)
        //
        // Replace with the real cross-chain route for this test:
        //   bridgeTokenIn  = USDC on Base (0x833589...)
        //   bridgeTokenOut = USDC on Ethereum (0xA0b869...)
        //
        // The SpokePool will see outputToken = USDC_ETH, which is correct for Base → Ethereum.
        if (currentEnv == TestingEnv.BASE_MAINNET) {
            _deployAcrossBridger(SPOKE_POOL_ON_BASE, activeDstChainId, USDC_ON_BASE, USDC_ON_ETH);
        }
    }

    /* ================ Helpers ================ */

    /// @notice ABI-encodes KiraAcrossBridger.ExtraData for the native ETH bridge test.
    ///         Reuses WSWAP quote timestamps — SpokePool validates only quoteTimestamp recency.
    function _nativeEthBridgeExtraData() internal pure returns (bytes memory) {
        return abi.encode(
            KiraAcrossBridger.ExtraData({
                exclusiveRelayer: WSWAP_EXCLUSIVE_RELAYER,
                quoteTimestamp: WSWAP_QUOTE_TS,
                fillDeadline: WSWAP_FILL_DEADLINE,
                exclusivityDeadline: WSWAP_EXCLUSIVITY_DL,
                message: ""
            })
        );
    }

    /// @notice ABI-encodes KiraAcrossBridger.ExtraData for the swap+bridge quote.
    function _swapBridgeExtraData() internal pure returns (bytes memory) {
        return abi.encode(
            KiraAcrossBridger.ExtraData({
                exclusiveRelayer: WSWAP_EXCLUSIVE_RELAYER,
                quoteTimestamp: WSWAP_QUOTE_TS,
                fillDeadline: WSWAP_FILL_DEADLINE,
                exclusivityDeadline: WSWAP_EXCLUSIVITY_DL,
                message: ""
            })
        );
    }

    /// @notice ABI-encodes KiraAcrossBridger.ExtraData from the real API quote.
    ///         quoteTimestamp and fillDeadline are taken verbatim from the Across response.
    ///         vm.warp(QUOTE_TIMESTAMP) must be called before processInvoice so the SpokePool
    ///         accepts the quote (block.timestamp - quoteTimestamp must be within depositQuoteTimeBuffer).
    function _acrossBridgeExtraData() internal pure returns (bytes memory) {
        return abi.encode(
            KiraAcrossBridger.ExtraData({
                exclusiveRelayer: EXCLUSIVE_RELAYER,
                quoteTimestamp: QUOTE_TIMESTAMP,
                fillDeadline: FILL_DEADLINE,
                exclusivityDeadline: EXCLUSIVITY_DL, // 18 < QUOTE_TIMESTAMP → no exclusivity
                message: "" // empty — confirmed from decoded depositV3 calldata
            })
        );
    }

    /* ================ Test flows ================ */

    /// @notice Full invoice flow with a real Across API quote.
    ///
    /// SOURCE (Base fork):
    ///   1. Payer vault funded with BRIDGE_IN_AMOUNT (10 USDC) via deal().
    ///   2. processInvoice → gateway sweeps vault → calls real SpokePool.depositV3:
    ///        inputToken  = USDC_BASE   inputAmount  = 10_000_000
    ///        outputToken = USDC_ETH    outputAmount =  9_902_676
    ///      Invoice transitions to PROCESSING.
    ///
    /// DESTINATION (Base fork pretending to be Ethereum via vm.chainId):
    ///   3. Bridge delivery simulated with deal() of USDC_BASE (stand-in for USDC_ETH).
    ///   4. claimInvoice → sweeps vault, delivers to recipient. State = COMPLETE.
    function test_flow_invoice_acrossBridge_processAndClaim() public {
        if (currentEnv != TestingEnv.BASE_MAINNET) {
            vm.skip(true);
            return;
        }

        // Warp to quoteTimestamp so the real SpokePool's depositQuoteTimeBuffer check passes:
        //   require(block.timestamp - quoteTimestamp <= depositQuoteTimeBuffer)
        // Setting block.timestamp == quoteTimestamp gives a difference of 0, always within the buffer.
        vm.warp(QUOTE_TIMESTAMP);

        // ----------------------------------------------------------------
        // SOURCE CHAIN: Base (chainId 8453)
        // ----------------------------------------------------------------

        // invoice.toToken = USDC_BASE is used so the destination claim simulation works on the
        // Base fork (0xA0b869... USDC_ETH is not a live ERC20 here).
        // The SpokePool outputToken is USDC_ETH regardless — that is passed via bridgeTokenOut.
        Invoice memory invoice = Invoice({
            toChainId: activeDstChainId, // 1 (Ethereum)
            userId: USER_ID,
            recipientAddress: RECIPIENT,
            toToken: usdc, // USDC_BASE: stand-in for destination simulation
            toAmount: BRIDGE_OUT_AMOUNT, // ~9.9 USDC — what the recipient receives
            refundAddress: REFUND_ADDR,
            nonce: 42,
            expiresAt: FILL_DEADLINE, // expires when the Across fill window closes
            finalCallData: ""
        });
        bytes32 invoiceHash = keccak256(abi.encode(invoice));
        address vaultAddr = invoiceFactory.getInvoiceAddress(invoice);

        // Fund the vault with the bridge input amount.
        // processInvoice will sweep this and send it to the SpokePool as inputAmount.
        deal(USDC_ON_BASE, vaultAddr, BRIDGE_IN_AMOUNT);

        bytes memory attestation = _invoiceAttestation(invoice, block.timestamp + 365 days);

        vm.prank(RELAYER);
        gateway.processInvoice(
            invoice,
            _processInvoiceParams(
                usdc, // paymentToken: USDC on Base (swept from vault)
                // bridgeTokenOut.token = USDC_ETH — passed verbatim to SpokePool as outputToken.
                // bridgeTokenOut.amount = BRIDGE_OUT_AMOUNT — passed as outputAmount to SpokePool.
                TokenAmount({token: IERC20(USDC_ON_ETH), amount: BRIDGE_OUT_AMOUNT}),
                BRIDGE_IN_AMOUNT, // bridgeAmountIn: exactInput from the API quote
                _emptyPriceData(),
                _emptyPriceData(),
                _noSwapRoute(),
                _acrossBridgeExtraData(),
                attestation
            )
        );

        // Invoice moves to PROCESSING: SpokePool.depositV3 was called.
        assertEq(uint256(gateway.invoiceStates(invoiceHash)), uint256(InvoiceState.PROCESSING));

        // ----------------------------------------------------------------
        // DESTINATION CHAIN: simulate Ethereum (chainId 1)
        // ----------------------------------------------------------------

        vm.chainId(activeDstChainId); // block.chainid = 1

        // Simulate bridge delivery: Across relayer has filled the deposit and sent
        // BRIDGE_OUT_AMOUNT to the invoice vault on Ethereum.
        // On the Base fork, deal() patches USDC_BASE storage — the same token as invoice.toToken,
        // so the no-swap claim path can deliver it directly to the recipient.
        deal(address(usdc), vaultAddr, BRIDGE_OUT_AMOUNT);
        uint256 recipientBefore = usdc.balanceOf(RECIPIENT);

        // Claim: sweep vault, deliver USDC to recipient.
        bytes memory destAttestation = _invoiceAttestation(invoice, block.timestamp + 365 days);
        vm.prank(RELAYER);
        gateway.claimInvoice(
            invoice,
            ClaimInvoiceParams({
                bridgeTokenOut: TokenAmount({token: usdc, amount: BRIDGE_OUT_AMOUNT}),
                bridgeTokenOutPrice: _emptyPriceData(),
                toTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                attestation: destAttestation
            })
        );

        assertEq(usdc.balanceOf(RECIPIENT), recipientBefore + BRIDGE_OUT_AMOUNT);
        assertEq(uint256(gateway.invoiceStates(invoiceHash)), uint256(InvoiceState.COMPLETE));
    }

    /// @notice Full invoice flow: native ETH on Base bridged directly to WETH on Ethereum.
    ///
    /// This test exercises KiraAcrossBridger._depositNative — the branch reached when
    /// bridgeTokenIn == address(0). The full native-ETH-sentinel path through the stack:
    ///   KiraInvoice (receive ETH) → KiraPayGateway (sweep via TokenUtils.transferBalance)
    ///   → KiraGatewayLib._bridgeOut (TokenUtils.transfer IERC20(0)) → KiraBridger
    ///   → KiraAcrossBridger.sendToChain{value} → _depositNative
    ///   → SpokePool.depositV3{value}(inputToken: WETH_ON_BASE, outputToken: WETH_ON_ETH)
    ///
    /// Note: bridgeTokenIn == address(0) is exclusive with origin-swap flows. After a swap
    /// the bridge input is always an ERC20 (USDC in the swap+bridge test), so bridgeTokenIn
    /// is the USDC address there. The two branches are mutually exclusive by design.
    ///
    /// SOURCE (Base fork):
    ///   1. Payer vault funded with NETH_BRIDGE_IN (0.01 ETH) via vm.deal().
    ///   2. processInvoice → gateway sweeps vault → real SpokePool.depositV3{value}:
    ///        inputToken  = WETH_ON_BASE   inputAmount  = 10_000_000_000_000_000
    ///        outputToken = WETH_ON_ETH    outputAmount =  9_900_000_000_000_000
    ///      Invoice transitions to PROCESSING.
    ///
    /// DESTINATION (Base fork pretending to be Ethereum via vm.chainId):
    ///   3. Bridge delivery simulated with deal() of WETH_ON_BASE (stand-in for WETH_ON_ETH).
    ///   4. claimInvoice → sweeps vault, delivers WETH to recipient. State = COMPLETE.
    function test_flow_invoice_acrossBridge_nativeEth_processAndClaim() public {
        if (currentEnv != TestingEnv.BASE_MAINNET) {
            vm.skip(true);
            return;
        }

        // Override the USDC route set in setUp with a native ETH → WETH route.
        // bridgeTokenIn = address(0)  → KiraAcrossBridger._depositNative on the source side.
        // bridgeTokenOut = WETH_ON_ETH → SpokePool outputToken delivered on Ethereum.
        _deployAcrossBridger(SPOKE_POOL_ON_BASE, activeDstChainId, address(0), WETH_ON_ETH);

        // Verify the constructor stored the route correctly and getBridgeTokenIn reflects it.
        (address storedIn, address storedOut) = acrossBridger.bridgeRouteMapping(activeDstChainId);
        assertEq(storedIn, address(0));
        assertEq(storedOut, WETH_ON_ETH);
        assertEq(acrossBridger.getBridgeTokenIn(activeDstChainId, IERC20(WETH_ON_ETH)), address(0));

        vm.warp(WSWAP_QUOTE_TS);

        // ----------------------------------------------------------------
        // SOURCE CHAIN: Base (chainId 8453)
        // ----------------------------------------------------------------

        // invoice.toToken = weth (WETH_ON_BASE) as stand-in for the destination simulation.
        // The real destination token is WETH_ON_ETH but that address has no live storage on
        // the Base fork, so WETH_ON_BASE is used as a proxy for the claim step below.
        Invoice memory invoice = Invoice({
            toChainId: activeDstChainId, // 1 (Ethereum)
            userId: USER_ID,
            recipientAddress: RECIPIENT,
            toToken: weth, // WETH_ON_BASE: stand-in for destination simulation
            toAmount: NETH_BRIDGE_OUT,
            refundAddress: REFUND_ADDR,
            nonce: 44,
            expiresAt: WSWAP_FILL_DEADLINE,
            finalCallData: ""
        });
        bytes32 invoiceHash = keccak256(abi.encode(invoice));
        address vaultAddr = invoiceFactory.getInvoiceAddress(invoice);

        // Fund the vault with native ETH.
        // processInvoice sweeps it and forwards it to the SpokePool as msg.value.
        vm.deal(vaultAddr, NETH_BRIDGE_IN);

        bytes memory attestation = _invoiceAttestation(invoice, block.timestamp + 365 days);

        vm.prank(RELAYER);
        gateway.processInvoice(
            invoice,
            _processInvoiceParams(
                IERC20(address(0)), // paymentToken = native ETH
                // bridgeTokenOut.token = WETH_ON_ETH — passed verbatim to SpokePool as outputToken.
                // bridgeTokenOut.amount = NETH_BRIDGE_OUT — passed as outputAmount to SpokePool.
                TokenAmount({token: IERC20(WETH_ON_ETH), amount: NETH_BRIDGE_OUT}),
                NETH_BRIDGE_IN, // bridgeAmountIn = ETH input forwarded as msg.value
                _emptyPriceData(), // no swap → no price validation
                _emptyPriceData(),
                _noSwapRoute(),
                _nativeEthBridgeExtraData(),
                attestation
            )
        );

        // Invoice moves to PROCESSING: SpokePool.depositV3{value} was called.
        assertEq(uint256(gateway.invoiceStates(invoiceHash)), uint256(InvoiceState.PROCESSING));

        // ----------------------------------------------------------------
        // DESTINATION CHAIN: simulate Ethereum (chainId 1)
        // ----------------------------------------------------------------

        vm.chainId(activeDstChainId); // block.chainid = 1

        // Simulate Across relayer delivery: WETH arrives at the invoice vault on Ethereum.
        // On the Base fork, deal() patches WETH_ON_BASE storage — same as invoice.toToken,
        // so the no-swap claim path can deliver it directly to the recipient.
        deal(address(weth), vaultAddr, NETH_BRIDGE_OUT);
        uint256 recipientBefore = weth.balanceOf(RECIPIENT);

        bytes memory destAttestation = _invoiceAttestation(invoice, block.timestamp + 365 days);
        vm.prank(RELAYER);
        gateway.claimInvoice(
            invoice,
            ClaimInvoiceParams({
                bridgeTokenOut: TokenAmount({token: weth, amount: NETH_BRIDGE_OUT}),
                bridgeTokenOutPrice: _emptyPriceData(),
                toTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                attestation: destAttestation
            })
        );

        assertEq(weth.balanceOf(RECIPIENT), recipientBefore + NETH_BRIDGE_OUT);
        assertEq(uint256(gateway.invoiceStates(invoiceHash)), uint256(InvoiceState.COMPLETE));
    }

    /* ================ Test branch coverage ================ */

    /// @notice Constructor reverts when toChainIds and bridgeRoutes arrays have different lengths.
    ///         Runs in all environments — no fork state required.
    function test_constructor_revertsOnMismatchedRouteLengths() public {
        uint256[] memory chainIds = new uint256[](2);
        chainIds[0] = 1;
        chainIds[1] = 8453;

        KiraAcrossBridger.AcrossBridgeRoute[] memory routes = new KiraAcrossBridger.AcrossBridgeRoute[](1);
        routes[0] = KiraAcrossBridger.AcrossBridgeRoute({bridgeTokenIn: address(0), bridgeTokenOut: address(0)});

        vm.expectRevert(KiraAcrossBridger.WrongBridgeRoutesLength.selector);
        new KiraAcrossBridger(V3SpokePoolInterface(address(0)), address(0), address(0), chainIds, routes);
    }

    /// @notice getBridgeTokenIn reverts when no route is registered for the requested chainId.
    function test_getBridgeTokenIn_revertsOnRouteNotFound() public {
        KiraAcrossBridger bridger = _makeSimpleBridger(1, address(usdc), address(usdc));
        vm.expectRevert(KiraAcrossBridger.BridgeRouteNotFound.selector);
        bridger.getBridgeTokenIn(999, IERC20(address(usdc)));
    }

    /// @notice getBridgeTokenIn reverts when the requested bridgeTokenOut doesn't match the route.
    function test_getBridgeTokenIn_revertsOnBadBridgeToken() public {
        KiraAcrossBridger bridger = _makeSimpleBridger(1, address(usdc), address(usdc));
        vm.expectRevert(KiraAcrossBridger.BadBridgeToken.selector);
        bridger.getBridgeTokenIn(1, IERC20(address(weth)));
    }

    /// @notice sendToChain reverts when toChainId equals the current chain.
    function test_sendToChain_revertsOnSameChain() public {
        KiraAcrossBridger bridger = _makeSimpleBridger(1, address(usdc), address(usdc));
        vm.expectRevert(KiraAcrossBridger.SameChain.selector);
        bridger.sendToChain(
            block.chainid,
            address(0),
            TokenAmount({token: IERC20(address(usdc)), amount: 1}),
            address(usdc),
            1,
            address(0),
            ""
        );
    }

    /// @notice sendToChain reverts when bridgeTokenOut.amount is zero.
    function test_sendToChain_revertsOnZeroAmount() public {
        KiraAcrossBridger bridger = _makeSimpleBridger(activeDstChainId, address(usdc), address(usdc));
        vm.expectRevert(KiraAcrossBridger.ZeroAmount.selector);
        bridger.sendToChain(
            activeDstChainId,
            address(0),
            TokenAmount({token: IERC20(address(usdc)), amount: 0}),
            address(usdc),
            0,
            address(0),
            ""
        );
    }

    /// @notice _validateRoute reverts with BridgeRouteNotFound when no route is registered for toChainId.
    function test_sendToChain_revertsOnRouteNotFound() public {
        // Register a route for activeDstChainId + 99; call with activeDstChainId which has no route.
        KiraAcrossBridger bridger = _makeSimpleBridger(activeDstChainId + 99, address(usdc), address(usdc));
        vm.expectRevert(KiraAcrossBridger.BridgeRouteNotFound.selector);
        bridger.sendToChain(
            activeDstChainId,
            address(0),
            TokenAmount({token: IERC20(address(usdc)), amount: 1}),
            address(usdc),
            1,
            address(0),
            ""
        );
    }

    /// @notice _validateRoute reverts with BadBridgeToken when bridgeTokenOut.token doesn't match the route.
    function test_sendToChain_revertsOnBadBridgeTokenOut() public {
        KiraAcrossBridger bridger = _makeSimpleBridger(activeDstChainId, address(usdc), address(usdc));
        vm.expectRevert(KiraAcrossBridger.BadBridgeToken.selector);
        bridger.sendToChain(
            activeDstChainId,
            address(0),
            TokenAmount({token: IERC20(address(weth)), amount: 1}), // weth != route.bridgeTokenOut (usdc)
            address(usdc),
            1,
            address(0),
            ""
        );
    }

    /// @notice _validateRoute reverts with BadBridgeToken when bridgeTokenIn doesn't match the route.
    function test_sendToChain_revertsOnBadBridgeTokenIn() public {
        KiraAcrossBridger bridger = _makeSimpleBridger(activeDstChainId, address(usdc), address(usdc));
        vm.expectRevert(KiraAcrossBridger.BadBridgeToken.selector);
        bridger.sendToChain(
            activeDstChainId,
            address(0),
            TokenAmount({token: IERC20(address(usdc)), amount: 1}), // correct tokenOut
            address(weth), // weth != route.bridgeTokenIn (usdc)
            1,
            address(0),
            ""
        );
    }

    /// @notice _depositNative reverts when msg.value doesn't equal inAmount.
    ///         Requires valid ExtraData so abi.decode succeeds before _depositNative is entered.
    function test_sendToChain_revertsOnETHAmountMismatch() public {
        // Route with bridgeTokenIn = address(0) so _depositNative is called.
        KiraAcrossBridger bridger = _makeSimpleBridger(activeDstChainId, address(0), address(usdc));
        bytes memory extraData = abi.encode(
            KiraAcrossBridger.ExtraData({
                exclusiveRelayer: address(0),
                quoteTimestamp: 0,
                fillDeadline: 0,
                exclusivityDeadline: 0,
                message: ""
            })
        );
        vm.expectRevert(KiraAcrossBridger.ETHAmountMismatch.selector);
        bridger.sendToChain{value: 0}( // msg.value=0 != inAmount=1
            activeDstChainId,
            address(0),
            TokenAmount({token: IERC20(address(usdc)), amount: 1}),
            address(0),
            1, // inAmount
            address(0),
            extraData
        );
    }

    /* ================ Helpers ================ */

    /// @notice Deploys a KiraAcrossBridger with a single route for `chainId`.
    ///         Sets KIRA_BRIDGER = address(this) so the test contract can call sendToChain directly.
    ///         Uses address(0) for SpokePool/wrappedNativeToken — constructor assigns without calling out.
    function _makeSimpleBridger(uint256 chainId, address tokenIn, address tokenOut)
        private
        returns (KiraAcrossBridger)
    {
        uint256[] memory chainIds = new uint256[](1);
        chainIds[0] = chainId;
        KiraAcrossBridger.AcrossBridgeRoute[] memory routes = new KiraAcrossBridger.AcrossBridgeRoute[](1);
        routes[0] = KiraAcrossBridger.AcrossBridgeRoute({bridgeTokenIn: tokenIn, bridgeTokenOut: tokenOut});
        return new KiraAcrossBridger(V3SpokePoolInterface(address(0)), address(this), address(0), chainIds, routes);
    }
}
