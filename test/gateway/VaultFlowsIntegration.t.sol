// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

import {
    ReusableVaultParams,
    SwapRoute,
    BridgeLandingParams,
    ClaimVaultTransferParams,
    FastFinishVaultTransferParams
} from "../../src/libraries/KiraPayTypes.sol";
import {TokenAmount} from "../../src/libraries/TokenUtils.sol";
import {PriceData} from "../../src/interfaces/IKiraPayPricer.sol";

import {IntegrationBaseTest} from "../base/IntegrationBaseTest.t.sol";

/// @notice End-to-end reusable vault payment flow tests.
///
/// Each test covers a complete payment path — deposit, optional fast-finish,
/// processVaultTransfer (or processVaultTransfer → bridge out), and claim.
///
/// -----------------------------------------------------------------
/// Running environments
/// -----------------------------------------------------------------
///   Default (no env vars):
///     forge test --match-contract VaultFlowIntegrationTest
///
///   Base mainnet fork:
///     BASE_RPC_URL=<rpc> FLOW_TEST_ENV=BASE_MAINNET forge test --match-contract VaultFlowIntegrationTest
///
///   Ethereum mainnet fork:
///     ETH_RPC_URL=<rpc> FLOW_TEST_ENV=ETH_MAINNET forge test --match-contract VaultFlowIntegrationTest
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
///   Use _makeCrossChainVaultParams() for all cross-chain vaults — it uses
///   activeDstChainId which is always != block.chainid in all three environments.
///
/// -----------------------------------------------------------------
/// Cross-chain simulation
/// -----------------------------------------------------------------
///   BridgeLandingParams must be constructed BEFORE vm.chainId() because its
///   sourceChainId field captures the source chain — the landing address derivation
///   uses it and must stay consistent across process / fastFinish / claim calls.
///
///   Bridge delivery to the landing address is simulated with deal(), which patches
///   the token balance directly without real cross-chain messaging.
// -----------------------------------------------------------------
contract VaultFlowIntegrationTest is IntegrationBaseTest {
    /* ====================================================================
       Test 1 — same-chain: vault reused for two independent payments
       ====================================================================
       deposit → process (salt 0) → deposit again → process (salt 1) → both deliveries confirmed
    ==================================================================== */

    function test_flow_vault_sameChain_reuse_two_payments() public {
        uint256 payment1 = 500e6;
        uint256 payment2 = 300e6;

        // Same-chain vault paying out in USDC; attestation shared across both transfers.
        ReusableVaultParams memory params = _makeVaultParams(usdc);
        bytes memory attestation = _vaultAttestation(params, block.timestamp + 365 days);

        // 1. Payer makes first deposit into vault.
        _depositToVault(params, usdc, payment1);
        uint256 recipientBefore = usdc.balanceOf(RECIPIENT);

        // 2. Relayer processes first transfer (relaySalt = 0) → recipient gets payment1.
        vm.prank(RELAYER);
        gateway.processVaultTransfer(
            params,
            _defaultProcessVaultTransferParams(
                usdc, payment1, TokenAmount({token: IERC20(address(0)), amount: 0}), bytes32(0), attestation
            )
        );
        assertEq(usdc.balanceOf(RECIPIENT), recipientBefore + payment1);

        // 3. Payer deposits again — vault is reusable, same address accepts new funds.
        _depositToVault(params, usdc, payment2);

        // 4. Relayer processes second transfer with a distinct relaySalt to derive a new landing.
        //    Re-using salt 0 would revert with LandingAlreadyClaimed.
        vm.prank(RELAYER);
        gateway.processVaultTransfer(
            params,
            _defaultProcessVaultTransferParams(
                usdc, payment2, TokenAmount({token: IERC20(address(0)), amount: 0}), bytes32(uint256(1)), attestation
            )
        );

        // Both payments delivered; cumulative balance matches.
        assertEq(usdc.balanceOf(RECIPIENT), recipientBefore + payment1 + payment2);
    }

    /* ====================================================================
       Test 2 — cross-chain: process → fast-finish on dest → bridge delivers → claim (relayer repaid)
       ====================================================================
       SOURCE: deposit → processVaultTransfer (landing marked used, bridge out)
       DEST:   fastFinishVaultTransfer (relayer fronts) → bridge delivery → claimVaultTransfer (relayer repaid)
    ==================================================================== */

    function test_flow_vault_crossChain_process_then_fastFinish_then_claim() public {
        // bridgeAmount = source input; bridgeDelivered = destination output after bridge fee.
        // The FF delivers exactly bridgeDelivered, the recipient bears the fee.
        uint256 bridgeAmount = 100e6;
        uint256 bridgeDelivered = 99e6; // bridgeTokenOut.amount
        bytes32 relaySalt = bytes32(uint256(42));

        // toToken = bridgeToken for no-swap claim: works in LOCAL (distinct mock) and fork (usdc = bridgeToken).
        ReusableVaultParams memory params = _makeCrossChainVaultParams(IERC20(address(bridgeToken)));
        address reusableVaultAddr = vaultFactory.getReusableVaultAddress(params);

        // Pre-compute landing using source-chain block.chainid — must be captured before vm.chainId().
        // Landing salt includes bridgeTokenOut.amount (bridgeDelivered), matching processVaultTransfer below.
        BridgeLandingParams memory landing =
            _makeLandingParams(reusableVaultAddr, relaySalt, IERC20(address(bridgeToken)), bridgeDelivered);
        address landingAddr = _computeLandingAddr(landing);

        // 1. Payer deposits bridgeToken into vault on source chain.
        _depositToVault(params, bridgeToken, bridgeAmount);

        // 2. Source-chain processVaultTransfer: sweeps vault and bridges bridgeToken to landing address.
        vm.prank(RELAYER);
        gateway.processVaultTransfer(
            params,
            _crossChainVaultTransferParams(
                IERC20(address(bridgeToken)),
                bridgeAmount,
                TokenAmount({token: IERC20(address(bridgeToken)), amount: bridgeDelivered}),
                relaySalt,
                _vaultAttestation(params, block.timestamp + 365 days)
            )
        );
        assertTrue(gateway.bridgeLandingUsed(landingAddr));

        // 3. Simulate being on the destination chain; attestations and price signatures generated
        //    after this call use the updated block.chainid (= activeDstChainId).
        vm.chainId(activeDstChainId);

        // 4. Provision relayer with exactly bridgeDelivered — the FF delivers only what they will recover.
        //    (LOCAL: deal sets balance + approve; fork: deal resets to exact amount, approval unchanged.)
        deal(address(bridgeToken), RELAYER, bridgeDelivered);
        vm.prank(RELAYER);
        IERC20(address(bridgeToken)).approve(address(gateway), type(uint256).max);

        uint256 recipientBefore = IERC20(address(bridgeToken)).balanceOf(RECIPIENT);
        uint256 relayerBefore = IERC20(address(bridgeToken)).balanceOf(RELAYER);
        bytes memory destAttestation = _vaultAttestation(params, block.timestamp + 365 days);

        // 5. Relayer fast-finishes on destination: delivers exactly bridgeDelivered to recipient.
        //    amountToDeliver = bridgeTokenOut.amount so the FF breaks even; the 1e6 bridge fee is
        //    reflected in the recipient receiving 99e6 rather than the full 100e6 source amount.
        PriceData memory bridgeTokenPrice = _makePriceData(address(bridgeToken), USDC_PRICE);
        vm.prank(RELAYER);
        gateway.fastFinishVaultTransfer(
            landing,
            params,
            FastFinishVaultTransferParams({
                amountToDeliver: bridgeDelivered,
                overheadFee: 0,
                bridgeTokenOutPrice: bridgeTokenPrice,
                toTokenPrice: bridgeTokenPrice, // toToken = bridgeToken, same price
                attestation: destAttestation
            })
        );
        assertEq(IERC20(address(bridgeToken)).balanceOf(RECIPIENT), recipientBefore + bridgeDelivered);
        assertEq(gateway.landingFastFinisher(landingAddr), RELAYER);

        // 6. Bridge delivers bridgeDelivered to landing (the agreed amount after its 1e6 fee).
        deal(address(bridgeToken), landingAddr, bridgeDelivered);

        // 7. Relayer claimVaultTransfer: deploys landing clone if needed, sweeps it, repays fast finisher.
        //    Fast-finish path does not use price data.
        vm.prank(RELAYER);
        gateway.claimVaultTransfer(
            landing,
            params,
            ClaimVaultTransferParams({
                bridgeTokenOutPrice: _emptyPriceData(),
                toTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                overheadFee: 0,
                attestation: destAttestation
            })
        );

        // Relayer recovers exactly bridgeDelivered — they break even.
        // The bridge fee is borne by the recipient (who receives 99e6 instead of 100e6).
        assertEq(IERC20(address(bridgeToken)).balanceOf(RELAYER), relayerBefore);
        assertTrue(gateway.landingClaimed(landingAddr));
    }

    /* ====================================================================
       Test 3 — cross-chain: process with WETH→USDC swap+bridge → claim with USDC→WETH swap
       ====================================================================
       SOURCE: deposit WETH → processVaultTransfer (swap WETH→USDC, bridge USDC to landing)
       DEST:   landing funded with USDC → claimVaultTransfer (swap USDC→WETH, recipient gets WETH)
    ==================================================================== */

    function test_flow_vault_crossChain_process_withSwap_then_claim_withSwap() public {
        uint256 wethIn = 1e18; // WETH deposited by payer on source chain
        uint256 usdcBridged = 3000e6; // USDC produced by source swap and delivered to landing
        uint256 wethOut = 1e18; // WETH expected at destination
        bytes32 relaySalt = bytes32(uint256(99));

        // Configure bridge adapter so getBridgeTokenIn returns usdc for this test.
        mockAdapter.setBridgeToken(address(usdc));

        // toToken = weth on destination chain.
        ReusableVaultParams memory params = _makeCrossChainVaultParams(weth);
        address reusableVaultAddr = vaultFactory.getReusableVaultAddress(params);

        // Pre-compute landing using source-chain block.chainid and the bridged USDC amount.
        BridgeLandingParams memory landing = _makeLandingParams(reusableVaultAddr, relaySalt, usdc, usdcBridged);
        address landingAddr = _computeLandingAddr(landing);

        // 1. Payer deposits WETH into vault on source chain.
        _depositToVault(params, weth, wethIn);

        // 2. Source-chain processVaultTransfer: swaps WETH → USDC, bridges USDC to landing.
        _processVaultSwapAndBridge(params, wethIn, usdcBridged, relaySalt);
        assertTrue(gateway.bridgeLandingUsed(landingAddr));

        // 3. Simulate being on the destination chain.
        vm.chainId(activeDstChainId);

        // 4. Bridge delivers: fund landing with USDC (simulates cross-chain transfer arriving).
        deal(address(usdc), landingAddr, usdcBridged);
        uint256 recipientWethBefore = weth.balanceOf(RECIPIENT);

        // 5. Relayer claimVaultTransfer: swaps USDC → WETH from landing, delivers WETH to recipient.
        _claimVaultWithSwap(landing, params, usdcBridged, wethOut);

        // Recipient received at least wethOut WETH; landing is claimed.
        assertGe(weth.balanceOf(RECIPIENT), recipientWethBefore + wethOut);
        assertTrue(gateway.landingClaimed(landingAddr));
    }

    /* ====================================================================
       Helpers — isolated to avoid stack-too-deep in complex swap flow tests
    ==================================================================== */

    /// @dev Source-chain processVaultTransfer with WETH→USDC swap+bridge for Test 3.
    function _processVaultSwapAndBridge(
        ReusableVaultParams memory params,
        uint256 wethIn,
        uint256 usdcBridged,
        bytes32 relaySalt
    ) internal {
        _processVaultSwapAndBridgeInner(
            params, wethIn, usdcBridged, relaySalt, _vaultAttestation(params, block.timestamp + 365 days)
        );
    }

    function _processVaultSwapAndBridgeInner(
        ReusableVaultParams memory params,
        uint256 wethIn,
        uint256 usdcBridged,
        bytes32 relaySalt,
        bytes memory attestation
    ) internal {
        PriceData memory wethPrice = _makePriceData(address(weth), ETH_PRICE);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);
        SwapRoute memory route = SwapRoute({
            router: address(mockRouter),
            data: abi.encodeCall(mockRouter.swap, (address(weth), wethIn, address(usdc), usdcBridged)),
            tokenIn: weth,
            amountIn: wethIn,
            tokenOut: usdc,
            surplusRecipient: address(0)
        });
        vm.prank(RELAYER);
        gateway.processVaultTransfer(
            params,
            _processVaultTransferParams(
                weth,
                wethIn,
                TokenAmount({token: usdc, amount: usdcBridged}),
                relaySalt,
                wethPrice,
                usdcPrice,
                route,
                _bridgeExtraData(),
                attestation
            )
        );
    }

    /// @dev Destination-chain claimVaultTransfer with USDC→WETH swap for Test 3.
    ///      swapRoute.amountIn must equal bridgedAmount (NotPaidAmount guard in the lib).
    function _claimVaultWithSwap(
        BridgeLandingParams memory landing,
        ReusableVaultParams memory params,
        uint256 usdcBridged,
        uint256 wethOut
    ) internal {
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);
        PriceData memory wethPrice = _makePriceData(address(weth), ETH_PRICE);
        SwapRoute memory route = SwapRoute({
            router: address(mockRouter),
            data: abi.encodeCall(mockRouter.swap, (address(usdc), usdcBridged, address(weth), wethOut)),
            tokenIn: usdc,
            amountIn: usdcBridged,
            tokenOut: weth,
            surplusRecipient: address(0)
        });
        vm.prank(RELAYER);
        gateway.claimVaultTransfer(
            landing,
            params,
            ClaimVaultTransferParams({
                bridgeTokenOutPrice: usdcPrice,
                toTokenPrice: wethPrice,
                swapRoute: route,
                overheadFee: 0,
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );
    }
}
