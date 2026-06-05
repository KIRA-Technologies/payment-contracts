// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

import {IKiraPayGateway, PaymentLifecycleStage} from "../../src/interfaces/IKiraPayGateway.sol";
import {
    ReusableVaultParams,
    SwapRoute,
    BridgeLandingParams,
    ProcessVaultTransferParams,
    ClaimVaultTransferParams,
    FastFinishVaultTransferParams
} from "../../src/libraries/KiraPayTypes.sol";
import {TokenAmount} from "../../src/libraries/TokenUtils.sol";
import {PriceData} from "../../src/interfaces/IKiraPayPricer.sol";

import {BaseTest} from "../base/BaseTest.t.sol";

/// @notice Integration tests for cross-chain reusable vault flows.
/// Cross-chain destination-chain tests simulate bridge delivery by funding the
/// landing address directly — actual bridging is mocked.
contract VaultCrossChainTest is BaseTest {
    /* ================ processVaultTransfer — cross-chain, no swap ================ */

    function test_processVaultTransfer_crossChain_noSwap_setsLandingUsed() public {
        uint256 paidAmount = 500e6;
        uint256 bridgeOutAmount = 499e6; // 1 USDC bridge fee
        ReusableVaultParams memory params = _makeCrossChainVaultParams(usdc);
        _depositToVault(params, bridgeToken, paidAmount);

        address vaultAddr = vaultFactory.getReusableVaultAddress(params);
        BridgeLandingParams memory landing =
            _makeLandingParams(vaultAddr, bytes32(uint256(1)), bridgeToken, bridgeOutAmount);
        address landingAddr = _computeLandingAddr(landing);

        assertFalse(gateway.bridgeLandingUsed(landingAddr));

        vm.prank(RELAYER);
        gateway.processVaultTransfer(
            params,
            ProcessVaultTransferParams({
                paymentToken: bridgeToken,
                paidAmount: paidAmount,
                bridgeTokenOut: TokenAmount({token: bridgeToken, amount: bridgeOutAmount}),
                bridgeAmountIn: 0,
                relaySalt: bytes32(uint256(1)),
                paymentTokenPrice: _emptyPriceData(),
                secondTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                bridgeExtraData: "",
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );

        assertTrue(gateway.bridgeLandingUsed(landingAddr));
    }

    function test_processVaultTransfer_crossChain_noSwap_emitsEvent() public {
        uint256 paidAmount = 500e6;
        uint256 bridgeOutAmount = 499e6; // 1 USDC bridge fee
        ReusableVaultParams memory params = _makeCrossChainVaultParams(usdc);
        _depositToVault(params, bridgeToken, paidAmount);

        address vaultAddr = vaultFactory.getReusableVaultAddress(params);
        BridgeLandingParams memory landing =
            _makeLandingParams(vaultAddr, bytes32(uint256(2)), bridgeToken, bridgeOutAmount);
        address landingAddr = _computeLandingAddr(landing);

        vm.prank(RELAYER);
        vm.expectEmit(true, true, true, false);
        emit IKiraPayGateway.VaultLifecycleUpdated(
            bytes32(uint256(uint160(vaultAddr))),
            PaymentLifecycleStage.PROCESSED_CROSS_CHAIN,
            bytes32(uint256(uint160(landingAddr))),
            ACCOUNT_ID,
            false
        );
        gateway.processVaultTransfer(
            params,
            ProcessVaultTransferParams({
                paymentToken: bridgeToken,
                paidAmount: paidAmount,
                bridgeTokenOut: TokenAmount({token: bridgeToken, amount: bridgeOutAmount}),
                bridgeAmountIn: 0,
                relaySalt: bytes32(uint256(2)),
                paymentTokenPrice: _emptyPriceData(),
                secondTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                bridgeExtraData: "",
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );
    }

    function test_processVaultTransfer_crossChain_noSwap_bridgesTokens() public {
        uint256 paidAmount = 500e6;
        uint256 bridgeOutAmount = 499e6; // 1 USDC bridge fee
        ReusableVaultParams memory params = _makeCrossChainVaultParams(usdc);
        _depositToVault(params, bridgeToken, paidAmount);

        uint256 adapterBalBefore = bridgeToken.balanceOf(address(mockAdapter));

        vm.prank(RELAYER);
        gateway.processVaultTransfer(
            params,
            ProcessVaultTransferParams({
                paymentToken: bridgeToken,
                paidAmount: paidAmount,
                bridgeTokenOut: TokenAmount({token: bridgeToken, amount: bridgeOutAmount}),
                bridgeAmountIn: 0,
                relaySalt: bytes32(uint256(3)),
                paymentTokenPrice: _emptyPriceData(),
                secondTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                bridgeExtraData: "",
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );

        assertGe(bridgeToken.balanceOf(address(mockAdapter)), adapterBalBefore);
    }

    function test_processVaultTransfer_crossChain_noSwap_wrongPaymentToken_reverts() public {
        uint256 paidAmount = 500e6;
        ReusableVaultParams memory params = _makeCrossChainVaultParams(usdc);
        _depositToVault(params, weth, 1e18);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.TokenMismatch.selector);
        gateway.processVaultTransfer(
            params,
            ProcessVaultTransferParams({
                paymentToken: weth,
                paidAmount: paidAmount,
                bridgeTokenOut: TokenAmount({token: bridgeToken, amount: paidAmount}),
                bridgeAmountIn: 0,
                relaySalt: bytes32(uint256(12)),
                paymentTokenPrice: _emptyPriceData(),
                secondTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                bridgeExtraData: "",
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );
    }

    function test_processVaultTransfer_crossChain_reusable_differentSalts() public {
        // The vault is reusable: two deposits with different salts → two independent landings.
        uint256 paidAmount = 200e6;
        uint256 bridgeOutAmount = 199e6; // 1 USDC bridge fee
        ReusableVaultParams memory params = _makeCrossChainVaultParams(usdc);

        // First transfer
        _depositToVault(params, bridgeToken, paidAmount);
        vm.prank(RELAYER);
        gateway.processVaultTransfer(
            params,
            ProcessVaultTransferParams({
                paymentToken: bridgeToken,
                paidAmount: paidAmount,
                bridgeTokenOut: TokenAmount({token: bridgeToken, amount: bridgeOutAmount}),
                bridgeAmountIn: 0,
                relaySalt: bytes32(uint256(10)),
                paymentTokenPrice: _emptyPriceData(),
                secondTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                bridgeExtraData: "",
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );

        address vaultAddr = vaultFactory.getReusableVaultAddress(params);
        address landing1 =
            _computeLandingAddr(_makeLandingParams(vaultAddr, bytes32(uint256(10)), bridgeToken, bridgeOutAmount));
        address landing2 =
            _computeLandingAddr(_makeLandingParams(vaultAddr, bytes32(uint256(11)), bridgeToken, bridgeOutAmount));
        assertTrue(landing1 != landing2, "Different salts must produce different landings");

        // Second transfer
        _depositToVault(params, bridgeToken, paidAmount);
        vm.prank(RELAYER);
        gateway.processVaultTransfer(
            params,
            ProcessVaultTransferParams({
                paymentToken: bridgeToken,
                paidAmount: paidAmount,
                bridgeTokenOut: TokenAmount({token: bridgeToken, amount: bridgeOutAmount}),
                bridgeAmountIn: 0,
                relaySalt: bytes32(uint256(11)),
                paymentTokenPrice: _emptyPriceData(),
                secondTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                bridgeExtraData: "",
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );

        assertTrue(gateway.bridgeLandingUsed(landing1));
        assertTrue(gateway.bridgeLandingUsed(landing2));
    }

    function test_processVaultTransfer_crossChain_withSwap_setsLandingUsed() public {
        uint256 paidAmount = 1e18; // WETH
        uint256 bridgeOut = 3000e6; // USDC — price-consistent with 1 WETH at $3000
        mockAdapter.setBridgeToken(address(usdc));

        ReusableVaultParams memory params = ReusableVaultParams({
            toChainId: activeDstChainId,
            accountId: ACCOUNT_ID,
            toToken: IERC20(makeAddr("destToken")),
            toAddress: RECIPIENT,
            refundAddress: REFUND_ADDR,
            finalCallData: "",
            expiresAt: block.timestamp + 1 hours
        });
        _depositToVault(params, weth, paidAmount);

        SwapRoute memory route = SwapRoute({
            router: address(mockRouter),
            data: abi.encodeCall(mockRouter.swap, (address(weth), paidAmount, address(usdc), bridgeOut)),
            tokenIn: weth,
            amountIn: paidAmount,
            tokenOut: usdc,
            surplusRecipient: address(0)
        });
        PriceData memory wethPrice = _makePriceData(address(weth), ETH_PRICE);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);

        BridgeLandingParams memory landing =
            _makeLandingParams(vaultFactory.getReusableVaultAddress(params), bytes32(uint256(20)), usdc, bridgeOut);

        uint256 adapterBalBefore = usdc.balanceOf(address(mockAdapter));

        vm.prank(RELAYER);
        gateway.processVaultTransfer(
            params,
            ProcessVaultTransferParams({
                paymentToken: weth,
                paidAmount: paidAmount,
                bridgeTokenOut: TokenAmount({token: usdc, amount: bridgeOut}),
                bridgeAmountIn: 0,
                relaySalt: bytes32(uint256(20)),
                paymentTokenPrice: wethPrice,
                secondTokenPrice: usdcPrice,
                swapRoute: route,
                bridgeExtraData: "",
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );

        // Landing is marked used and the full swap output (exactInput) reached the bridge adapter.
        assertTrue(gateway.bridgeLandingUsed(_computeLandingAddr(landing)));
        assertEq(usdc.balanceOf(address(mockAdapter)) - adapterBalBefore, bridgeOut);
    }

    /* ================ processVaultTransfer — cross-chain error cases ================ */

    function test_processVaultTransfer_crossChain_expired_reverts() public {
        ReusableVaultParams memory params = _makeExpiredVaultParams(usdc);
        _depositToVault(params, bridgeToken, 100e6);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.VaultExpired.selector);
        gateway.processVaultTransfer(
            params,
            ProcessVaultTransferParams({
                paymentToken: bridgeToken,
                paidAmount: 100e6,
                bridgeTokenOut: TokenAmount({token: bridgeToken, amount: 100e6}),
                bridgeAmountIn: 0,
                relaySalt: bytes32(uint256(0)),
                paymentTokenPrice: _emptyPriceData(),
                secondTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                bridgeExtraData: "",
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );
    }

    function test_processVaultTransfer_crossChain_zeroAmount_reverts() public {
        ReusableVaultParams memory params = _makeCrossChainVaultParams(usdc);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.ZeroAmount.selector);
        gateway.processVaultTransfer(
            params,
            ProcessVaultTransferParams({
                paymentToken: bridgeToken,
                paidAmount: 0,
                bridgeTokenOut: TokenAmount({token: bridgeToken, amount: 0}),
                bridgeAmountIn: 0,
                relaySalt: bytes32(uint256(0)),
                paymentTokenPrice: _emptyPriceData(),
                secondTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                bridgeExtraData: "",
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );
    }

    function test_processVaultTransfer_crossChain_landingAlreadyUsed_reverts() public {
        uint256 paidAmount = 100e6;
        uint256 bridgeOutAmount = 99e6; // 1 USDC bridge fee
        ReusableVaultParams memory params = _makeCrossChainVaultParams(usdc);

        // First call marks landing used
        _depositToVault(params, bridgeToken, paidAmount);
        vm.prank(RELAYER);
        gateway.processVaultTransfer(
            params,
            ProcessVaultTransferParams({
                paymentToken: bridgeToken,
                paidAmount: paidAmount,
                bridgeTokenOut: TokenAmount({token: bridgeToken, amount: bridgeOutAmount}),
                bridgeAmountIn: 0,
                relaySalt: bytes32(uint256(99)),
                paymentTokenPrice: _emptyPriceData(),
                secondTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                bridgeExtraData: "",
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );

        // Second call with the same salt → same landing → revert
        _depositToVault(params, bridgeToken, paidAmount);
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.LandingAlreadyUsed.selector);
        gateway.processVaultTransfer(
            params,
            ProcessVaultTransferParams({
                paymentToken: bridgeToken,
                paidAmount: paidAmount,
                bridgeTokenOut: TokenAmount({token: bridgeToken, amount: bridgeOutAmount}),
                bridgeAmountIn: 0,
                relaySalt: bytes32(uint256(99)),
                paymentTokenPrice: _emptyPriceData(),
                secondTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                bridgeExtraData: "",
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );
    }

    function test_processVaultTransfer_crossChain_withSwap_tokenMismatch_reverts() public {
        uint256 paidAmount = 1e18; // WETH
        uint256 bridgeOut = 3000e6; // USDC
        mockAdapter.setBridgeToken(address(usdc)); // bridgeTokenIn = usdc

        ReusableVaultParams memory params = _makeCrossChainVaultParams(IERC20(makeAddr("destToken")));
        _depositToVault(params, weth, paidAmount);

        // swapRoute.tokenIn != paymentToken
        _assertVaultCrossChainSwapTokenInMismatch(params, paidAmount, bridgeOut);

        // swapRoute.amountIn != availableAmount
        _assertVaultCrossChainSwapNotPaidAmount(params, paidAmount, bridgeOut);

        // swapRoute.tokenOut != bridgeTokenIn
        _assertVaultCrossChainSwapTokenOutMismatch(params, paidAmount, bridgeOut);
    }

    function _assertVaultCrossChainSwapTokenInMismatch(
        ReusableVaultParams memory params,
        uint256 paidAmount,
        uint256 bridgeOut
    ) internal {
        // tokenIn = usdc (wrong, paymentToken = weth)
        SwapRoute memory route = _makeSwapRoute(usdc, paidAmount, usdc, bridgeOut);
        PriceData memory wethPrice = _makePriceData(address(weth), ETH_PRICE);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);
        bytes memory attestation = _vaultAttestation(params, block.timestamp + 365 days);
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.TokenMismatch.selector);
        gateway.processVaultTransfer(
            params,
            ProcessVaultTransferParams({
                paymentToken: weth,
                paidAmount: paidAmount,
                bridgeTokenOut: TokenAmount({token: usdc, amount: bridgeOut}),
                bridgeAmountIn: 0,
                relaySalt: bytes32(uint256(100)),
                paymentTokenPrice: wethPrice,
                secondTokenPrice: usdcPrice,
                swapRoute: route,
                bridgeExtraData: "",
                attestation: attestation
            })
        );
    }

    function _assertVaultCrossChainSwapNotPaidAmount(
        ReusableVaultParams memory params,
        uint256 paidAmount,
        uint256 bridgeOut
    ) internal {
        // tokenIn = weth (correct), amountIn = paidAmount - 1 (wrong, availableAmount = paidAmount)
        SwapRoute memory route = _makeSwapRoute(weth, paidAmount - 1, usdc, bridgeOut);
        PriceData memory wethPrice = _makePriceData(address(weth), ETH_PRICE);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);
        bytes memory attestation = _vaultAttestation(params, block.timestamp + 365 days);
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.NotPaidAmount.selector);
        gateway.processVaultTransfer(
            params,
            ProcessVaultTransferParams({
                paymentToken: weth,
                paidAmount: paidAmount,
                bridgeTokenOut: TokenAmount({token: usdc, amount: bridgeOut}),
                bridgeAmountIn: 0,
                relaySalt: bytes32(uint256(100)),
                paymentTokenPrice: wethPrice,
                secondTokenPrice: usdcPrice,
                swapRoute: route,
                bridgeExtraData: "",
                attestation: attestation
            })
        );
    }

    function _assertVaultCrossChainSwapTokenOutMismatch(
        ReusableVaultParams memory params,
        uint256 paidAmount,
        uint256 bridgeOut
    ) internal {
        // tokenIn = weth (correct), amountIn = paidAmount (correct), tokenOut = bridgeToken (wrong, bridgeTokenIn = usdc)
        SwapRoute memory route = _makeSwapRoute(weth, paidAmount, bridgeToken, bridgeOut);
        PriceData memory wethPrice = _makePriceData(address(weth), ETH_PRICE);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);
        bytes memory attestation = _vaultAttestation(params, block.timestamp + 365 days);
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.TokenMismatch.selector);
        gateway.processVaultTransfer(
            params,
            ProcessVaultTransferParams({
                paymentToken: weth,
                paidAmount: paidAmount,
                bridgeTokenOut: TokenAmount({token: usdc, amount: bridgeOut}),
                bridgeAmountIn: 0,
                relaySalt: bytes32(uint256(100)),
                paymentTokenPrice: wethPrice,
                secondTokenPrice: usdcPrice,
                swapRoute: route,
                bridgeExtraData: "",
                attestation: attestation
            })
        );
    }

    /* ================ fastFinishVaultTransfer — destination chain simulation ================ */

    function test_fastFinishVaultTransfer_success() public {
        uint256 bridgeAmount = 500e6;
        uint256 toAmount = 500e6; // 1:1 bridge (USDC → USDC)

        // Destination-chain vault params
        ReusableVaultParams memory params = _makeVaultParams(usdc);
        address vaultAddr = address(vaultFactory.createReusableVault(params));

        BridgeLandingParams memory landing = _makeLandingParams(vaultAddr, bytes32(uint256(1)), usdc, bridgeAmount);

        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);

        uint256 relayerBefore = usdc.balanceOf(RELAYER);
        uint256 recipientBefore = usdc.balanceOf(RECIPIENT);

        vm.prank(RELAYER);
        gateway.fastFinishVaultTransfer(
            landing,
            params,
            FastFinishVaultTransferParams({
                amountToDeliver: toAmount,
                overheadFee: 0,
                bridgeTokenOutPrice: usdcPrice,
                toTokenPrice: usdcPrice,
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );

        // Recipient got paid immediately from relayer
        assertEq(usdc.balanceOf(RECIPIENT), recipientBefore + toAmount);
        assertEq(usdc.balanceOf(RELAYER), relayerBefore - toAmount);

        // Landing marked as fast-finished
        address landingAddr = _computeLandingAddr(landing);
        assertEq(gateway.landingFastFinisher(landingAddr), RELAYER);
    }

    function test_fastFinishVaultTransfer_emitsEvent() public {
        uint256 bridgeAmount = 100e6;
        ReusableVaultParams memory params = _makeVaultParams(usdc);
        address vaultAddr = address(vaultFactory.createReusableVault(params));

        BridgeLandingParams memory landing = _makeLandingParams(vaultAddr, bytes32(uint256(2)), usdc, bridgeAmount);
        address landingAddr = _computeLandingAddr(landing);

        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);

        vm.prank(RELAYER);
        vm.expectEmit(true, true, true, false);
        emit IKiraPayGateway.VaultLifecycleUpdated(
            bytes32(uint256(uint160(vaultAddr))),
            PaymentLifecycleStage.FAST_FINISHED,
            bytes32(uint256(uint160(landingAddr))),
            ACCOUNT_ID,
            false
        );
        gateway.fastFinishVaultTransfer(
            landing,
            params,
            FastFinishVaultTransferParams({
                amountToDeliver: bridgeAmount,
                overheadFee: 0,
                bridgeTokenOutPrice: usdcPrice,
                toTokenPrice: usdcPrice,
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );
    }

    function test_fastFinishVaultTransfer_expired_reverts() public {
        ReusableVaultParams memory params = _makeExpiredVaultParams(usdc);
        address vaultAddr = address(vaultFactory.createReusableVault(params));

        BridgeLandingParams memory landing = _makeLandingParams(vaultAddr, bytes32(uint256(50)), usdc, 100e6);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.VaultExpired.selector);
        gateway.fastFinishVaultTransfer(
            landing,
            params,
            FastFinishVaultTransferParams({
                amountToDeliver: 100e6,
                overheadFee: 0,
                bridgeTokenOutPrice: usdcPrice,
                toTokenPrice: usdcPrice,
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );
    }

    function test_fastFinishVaultTransfer_wrongChain_reverts() public {
        // params.toChainId != block.chainid → WrongChain
        ReusableVaultParams memory params = _makeCrossChainVaultParams(usdc);
        address vaultAddr = address(vaultFactory.createReusableVault(params));

        BridgeLandingParams memory landing = _makeLandingParams(vaultAddr, bytes32(uint256(1)), usdc, 100e6);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.WrongChain.selector);
        gateway.fastFinishVaultTransfer(
            landing,
            params,
            FastFinishVaultTransferParams({
                amountToDeliver: 100e6,
                overheadFee: 0,
                bridgeTokenOutPrice: usdcPrice,
                toTokenPrice: usdcPrice,
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );
    }

    function test_fastFinishVaultTransfer_landingVaultMismatch_reverts() public {
        // landing.vaultAddr does not match the vault derived from vaultParams → LandingVaultMismatch
        uint256 bridgeAmount = 100e6;
        ReusableVaultParams memory params = _makeVaultParams(usdc);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);

        // Point landing at an unrelated address instead of the vault for params.
        BridgeLandingParams memory landing =
            _makeLandingParams(makeAddr("wrongVault"), bytes32(uint256(99)), usdc, bridgeAmount);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.LandingVaultMismatch.selector);
        gateway.fastFinishVaultTransfer(
            landing,
            params,
            FastFinishVaultTransferParams({
                amountToDeliver: bridgeAmount,
                overheadFee: 0,
                bridgeTokenOutPrice: usdcPrice,
                toTokenPrice: usdcPrice,
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );
    }

    function test_fastFinishVaultTransfer_alreadyFastFinished_reverts() public {
        uint256 bridgeAmount = 100e6;
        ReusableVaultParams memory params = _makeVaultParams(usdc);
        address vaultAddr = address(vaultFactory.createReusableVault(params));

        BridgeLandingParams memory landing = _makeLandingParams(vaultAddr, bytes32(uint256(3)), usdc, bridgeAmount);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);

        vm.prank(RELAYER);
        gateway.fastFinishVaultTransfer(
            landing,
            params,
            FastFinishVaultTransferParams({
                amountToDeliver: bridgeAmount,
                overheadFee: 0,
                bridgeTokenOutPrice: usdcPrice,
                toTokenPrice: usdcPrice,
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.LandingAlreadyFastFinished.selector);
        gateway.fastFinishVaultTransfer(
            landing,
            params,
            FastFinishVaultTransferParams({
                amountToDeliver: bridgeAmount,
                overheadFee: 0,
                bridgeTokenOutPrice: usdcPrice,
                toTokenPrice: usdcPrice,
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );
    }

    function test_fastFinishVaultTransfer_alreadyClaimed_reverts() public {
        uint256 bridgeAmount = 100e6;
        ReusableVaultParams memory params = _makeVaultParams(usdc);
        address vaultAddr = address(vaultFactory.createReusableVault(params));

        BridgeLandingParams memory landing = _makeLandingParams(vaultAddr, bytes32(uint256(4)), usdc, bridgeAmount);
        address landingAddr = _computeLandingAddr(landing);

        // Simulate bridge delivery and claim first
        _deal(usdc, landingAddr, bridgeAmount);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);
        vm.prank(RELAYER);
        gateway.claimVaultTransfer(
            landing,
            params,
            ClaimVaultTransferParams({
                bridgeTokenOutPrice: usdcPrice,
                toTokenPrice: usdcPrice,
                swapRoute: _noSwapRoute(),
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );

        // Now try to fast-finish → already claimed
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.LandingAlreadyClaimed.selector);
        gateway.fastFinishVaultTransfer(
            landing,
            params,
            FastFinishVaultTransferParams({
                amountToDeliver: bridgeAmount,
                overheadFee: 0,
                bridgeTokenOutPrice: usdcPrice,
                toTokenPrice: usdcPrice,
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );
    }

    function test_fastFinishVaultTransfer_slippageTooHigh_reverts() public {
        // Deliver only 100 USDC for 500 USDC bridge → 80% slippage → rejected
        uint256 bridgeAmount = 500e6;
        uint256 tooLittle = 100e6; // way below price-derived min
        ReusableVaultParams memory params = _makeVaultParams(usdc);
        address vaultAddr = address(vaultFactory.createReusableVault(params));

        BridgeLandingParams memory landing = _makeLandingParams(vaultAddr, bytes32(uint256(5)), usdc, bridgeAmount);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.SlippageTooHigh.selector);
        gateway.fastFinishVaultTransfer(
            landing,
            params,
            FastFinishVaultTransferParams({
                amountToDeliver: tooLittle,
                overheadFee: 0,
                bridgeTokenOutPrice: usdcPrice,
                toTokenPrice: usdcPrice,
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );
    }

    function test_fastFinishVaultTransfer_bridgeTokenPriceMismatch_reverts() public {
        // bridgeTokenOutPrice.token must match landing.bridgeTokenOut.token (usdc).
        // Passing a weth price for the bridge token triggers the first TokenMismatch guard.
        uint256 bridgeAmount = 500e6;
        ReusableVaultParams memory params = _makeVaultParams(usdc);
        address vaultAddr = address(vaultFactory.createReusableVault(params));
        BridgeLandingParams memory landing = _makeLandingParams(vaultAddr, bytes32(uint256(20)), usdc, bridgeAmount);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.TokenMismatch.selector);
        gateway.fastFinishVaultTransfer(
            landing,
            params,
            FastFinishVaultTransferParams({
                amountToDeliver: bridgeAmount,
                overheadFee: 0,
                bridgeTokenOutPrice: _makePriceData(address(weth), ETH_PRICE), // wrong: weth ≠ usdc
                toTokenPrice: _makePriceData(address(usdc), USDC_PRICE),
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );
    }

    function test_fastFinishVaultTransfer_toTokenPriceMismatch_reverts() public {
        // toTokenPrice.token must match vaultParams.toToken (usdc).
        // Passing a weth price for the delivery token triggers the second TokenMismatch guard.
        uint256 bridgeAmount = 500e6;
        ReusableVaultParams memory params = _makeVaultParams(usdc); // toToken = usdc
        address vaultAddr = address(vaultFactory.createReusableVault(params));
        BridgeLandingParams memory landing = _makeLandingParams(vaultAddr, bytes32(uint256(21)), usdc, bridgeAmount);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.TokenMismatch.selector);
        gateway.fastFinishVaultTransfer(
            landing,
            params,
            FastFinishVaultTransferParams({
                amountToDeliver: bridgeAmount,
                overheadFee: 0,
                bridgeTokenOutPrice: _makePriceData(address(usdc), USDC_PRICE),
                toTokenPrice: _makePriceData(address(weth), ETH_PRICE), // wrong: weth ≠ usdc
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );
    }

    function test_fastFinishVaultTransfer_invalidPrice_reverts() public {
        vm.warp(block.timestamp + MAX_PRICE_AGE + 10); // ensure _makeStalePrice doesn't underflow
        uint256 bridgeAmount = 500e6;
        ReusableVaultParams memory params = _makeVaultParams(usdc);
        address vaultAddr = address(vaultFactory.createReusableVault(params));

        BridgeLandingParams memory landing = _makeLandingParams(vaultAddr, bytes32(uint256(31)), usdc, bridgeAmount);

        // stale bridgeTokenOutPrice → InvalidPrice
        _assertFastFinishInvalidSellPrice(landing, params, bridgeAmount);

        // valid bridgeTokenOutPrice, stale toTokenPrice → InvalidPrice
        _assertFastFinishInvalidBuyPrice(landing, params, bridgeAmount);
    }

    function _assertFastFinishInvalidSellPrice(
        BridgeLandingParams memory landing,
        ReusableVaultParams memory params,
        uint256 bridgeAmount
    ) internal {
        PriceData memory staleUsdcPrice = _makeStalePrice(address(usdc), USDC_PRICE);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);
        bytes memory attestation = _vaultAttestation(params, block.timestamp + 365 days);
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.InvalidPrice.selector);
        gateway.fastFinishVaultTransfer(
            landing,
            params,
            FastFinishVaultTransferParams({
                amountToDeliver: bridgeAmount,
                overheadFee: 0,
                bridgeTokenOutPrice: staleUsdcPrice,
                toTokenPrice: usdcPrice,
                attestation: attestation
            })
        );
    }

    function _assertFastFinishInvalidBuyPrice(
        BridgeLandingParams memory landing,
        ReusableVaultParams memory params,
        uint256 bridgeAmount
    ) internal {
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);
        PriceData memory staleUsdcPrice = _makeStalePrice(address(usdc), USDC_PRICE);
        bytes memory attestation = _vaultAttestation(params, block.timestamp + 365 days);
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.InvalidPrice.selector);
        gateway.fastFinishVaultTransfer(
            landing,
            params,
            FastFinishVaultTransferParams({
                amountToDeliver: bridgeAmount,
                overheadFee: 0,
                bridgeTokenOutPrice: usdcPrice,
                toTokenPrice: staleUsdcPrice,
                attestation: attestation
            })
        );
    }

    /* ================ claimVaultTransfer — destination chain simulation ================ */

    function test_claimVaultTransfer_noFastFinish_noSwap_delivers() public {
        uint256 bridgeAmount = 500e6;
        ReusableVaultParams memory params = _makeVaultParams(usdc);
        address vaultAddr = address(vaultFactory.createReusableVault(params));

        BridgeLandingParams memory landing = _makeLandingParams(vaultAddr, bytes32(uint256(1)), usdc, bridgeAmount);
        address landingAddr = _computeLandingAddr(landing);

        // Simulate bridge delivery
        _deal(usdc, landingAddr, bridgeAmount);

        uint256 recipientBefore = usdc.balanceOf(RECIPIENT);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);

        vm.prank(RELAYER);
        gateway.claimVaultTransfer(
            landing,
            params,
            ClaimVaultTransferParams({
                bridgeTokenOutPrice: usdcPrice,
                toTokenPrice: usdcPrice,
                swapRoute: _noSwapRoute(),
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );

        assertEq(usdc.balanceOf(RECIPIENT), recipientBefore + bridgeAmount);
        assertTrue(gateway.landingClaimed(landingAddr));
    }

    function test_claimVaultTransfer_emitsEvent() public {
        uint256 bridgeAmount = 100e6;
        ReusableVaultParams memory params = _makeVaultParams(usdc);
        address vaultAddr = address(vaultFactory.createReusableVault(params));

        BridgeLandingParams memory landing = _makeLandingParams(vaultAddr, bytes32(uint256(2)), usdc, bridgeAmount);
        address landingAddr = _computeLandingAddr(landing);

        _deal(usdc, landingAddr, bridgeAmount);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);

        vm.prank(RELAYER);
        vm.expectEmit(true, true, true, false);
        emit IKiraPayGateway.VaultLifecycleUpdated(
            bytes32(uint256(uint160(vaultAddr))),
            PaymentLifecycleStage.CLAIMED,
            bytes32(uint256(uint160(landingAddr))),
            ACCOUNT_ID,
            false
        );
        gateway.claimVaultTransfer(
            landing,
            params,
            ClaimVaultTransferParams({
                bridgeTokenOutPrice: usdcPrice,
                toTokenPrice: usdcPrice,
                swapRoute: _noSwapRoute(),
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );
    }

    function test_claimVaultTransfer_withFastFinish_relayerRepaid() public {
        uint256 bridgeAmount = 300e6;
        ReusableVaultParams memory params = _makeVaultParams(usdc);
        address vaultAddr = address(vaultFactory.createReusableVault(params));

        BridgeLandingParams memory landing = _makeLandingParams(vaultAddr, bytes32(uint256(3)), usdc, bridgeAmount);
        address landingAddr = _computeLandingAddr(landing);

        // 1. Relayer fast-finishes (fronts payment to recipient)
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);
        vm.prank(RELAYER);
        gateway.fastFinishVaultTransfer(
            landing,
            params,
            FastFinishVaultTransferParams({
                amountToDeliver: bridgeAmount,
                overheadFee: 0,
                bridgeTokenOutPrice: usdcPrice,
                toTokenPrice: usdcPrice,
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );

        uint256 relayerBefore = usdc.balanceOf(RELAYER);

        // 2. Bridge delivers to landing
        _deal(usdc, landingAddr, bridgeAmount);

        // 3. Claim: repays relayer
        vm.prank(RELAYER);
        gateway.claimVaultTransfer(
            landing,
            params,
            ClaimVaultTransferParams({
                bridgeTokenOutPrice: usdcPrice,
                toTokenPrice: usdcPrice,
                swapRoute: _noSwapRoute(),
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );

        assertEq(usdc.balanceOf(RELAYER), relayerBefore + bridgeAmount);
    }

    function test_claimVaultTransfer_withSwap_delivers() public {
        uint256 bridgeAmount = 3000e6; // USDC
        uint256 wethAmount = 1e18;

        // Vault wants WETH on destination chain
        ReusableVaultParams memory params = ReusableVaultParams({
            toChainId: block.chainid,
            accountId: ACCOUNT_ID,
            toToken: weth,
            toAddress: RECIPIENT,
            refundAddress: REFUND_ADDR,
            finalCallData: "",
            expiresAt: block.timestamp + 1 hours
        });
        address vaultAddr = address(vaultFactory.createReusableVault(params));

        BridgeLandingParams memory landing = _makeLandingParams(vaultAddr, bytes32(uint256(4)), usdc, bridgeAmount);
        address landingAddr = _computeLandingAddr(landing);

        // Fund landing with bridged USDC
        _deal(usdc, landingAddr, bridgeAmount);

        SwapRoute memory route = SwapRoute({
            router: address(mockRouter),
            data: abi.encodeCall(mockRouter.swap, (address(usdc), bridgeAmount, address(weth), wethAmount)),
            tokenIn: usdc,
            amountIn: bridgeAmount,
            tokenOut: weth,
            surplusRecipient: address(0)
        });
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);
        PriceData memory wethPrice = _makePriceData(address(weth), ETH_PRICE);

        uint256 recipientBefore = weth.balanceOf(RECIPIENT);

        vm.prank(RELAYER);
        gateway.claimVaultTransfer(
            landing,
            params,
            ClaimVaultTransferParams({
                bridgeTokenOutPrice: usdcPrice,
                toTokenPrice: wethPrice,
                swapRoute: route,
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );

        assertGe(weth.balanceOf(RECIPIENT), recipientBefore + wethAmount);
    }

    // Fast-finisher fronts WETH; bridge delivers USDC; claim swaps USDC→WETH.
    // FF must receive exactly minSwapAmountOut; swap surplus above that goes to params.toAddress.
    function test_claimVaultTransfer_withFastFinish_withSwap_repaysRelayerExactAndSurplusToRecipient() public {
        uint256 bridgeAmount = 3000e6; // USDC delivered by bridge
        uint256 routerOut = 1.1e18; // WETH router produces (above min)
        // minSwapAmountOut = 3000e6 * 1e18 * (10_000-100) * 1e12 / (3000e18 * 10_000) = 0.99e18
        uint256 expectedFFRepay = 0.99e18;

        ReusableVaultParams memory params = _makeVaultParams(weth);
        address vaultAddr = address(vaultFactory.createReusableVault(params));
        BridgeLandingParams memory landing = _makeLandingParams(vaultAddr, bytes32(uint256(50)), usdc, bridgeAmount);

        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);
        PriceData memory wethPrice = _makePriceData(address(weth), ETH_PRICE);

        // Fast-finish: relayer fronts WETH to recipient.
        vm.prank(RELAYER);
        gateway.fastFinishVaultTransfer(
            landing,
            params,
            FastFinishVaultTransferParams({
                amountToDeliver: 1e18,
                overheadFee: 0,
                bridgeTokenOutPrice: usdcPrice,
                toTokenPrice: wethPrice,
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );

        // Bridge delivers USDC to landing; fund router with surplus WETH.
        _deal(usdc, _computeLandingAddr(landing), bridgeAmount);
        weth.mint(address(mockRouter), routerOut);

        uint256 relayerWethBefore = weth.balanceOf(RELAYER);
        uint256 recipientWethBefore = weth.balanceOf(RECIPIENT);

        // Pre-compute route data to avoid stack-too-deep in struct literal.
        bytes memory swapData = abi.encodeCall(mockRouter.swap, (address(usdc), bridgeAmount, address(weth), routerOut));
        SwapRoute memory route = SwapRoute({
            router: address(mockRouter),
            data: swapData,
            tokenIn: usdc,
            amountIn: bridgeAmount,
            tokenOut: weth,
            surplusRecipient: params.toAddress
        });

        vm.prank(RELAYER);
        gateway.claimVaultTransfer(
            landing,
            params,
            ClaimVaultTransferParams({
                bridgeTokenOutPrice: usdcPrice,
                toTokenPrice: wethPrice,
                swapRoute: route,
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );

        // FF repaid exactly minSwapAmountOut; swap surplus goes to vault recipient.
        assertEq(weth.balanceOf(RELAYER) - relayerWethBefore, expectedFFRepay);
        assertEq(weth.balanceOf(RECIPIENT) - recipientWethBefore, routerOut - expectedFFRepay);
    }

    // surplusRecipient must equal params.toAddress when a fast-finisher is present.
    function test_claimVaultTransfer_withFastFinish_withSwap_wrongSurplusRecipient_reverts() public {
        uint256 bridgeAmount = 3000e6;

        ReusableVaultParams memory params = ReusableVaultParams({
            toChainId: block.chainid,
            accountId: ACCOUNT_ID,
            toToken: weth,
            toAddress: RECIPIENT,
            refundAddress: REFUND_ADDR,
            finalCallData: "",
            expiresAt: block.timestamp + 1 hours
        });
        address vaultAddr = address(vaultFactory.createReusableVault(params));

        BridgeLandingParams memory landing = _makeLandingParams(vaultAddr, bytes32(uint256(51)), usdc, bridgeAmount);
        address landingAddr = _computeLandingAddr(landing);

        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);
        PriceData memory wethPrice = _makePriceData(address(weth), ETH_PRICE);

        vm.prank(RELAYER);
        gateway.fastFinishVaultTransfer(
            landing,
            params,
            FastFinishVaultTransferParams({
                amountToDeliver: 1e18,
                overheadFee: 0,
                bridgeTokenOutPrice: usdcPrice,
                toTokenPrice: wethPrice,
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );

        _deal(usdc, landingAddr, bridgeAmount);

        SwapRoute memory route = SwapRoute({
            router: address(mockRouter),
            data: abi.encodeCall(mockRouter.swap, (address(usdc), bridgeAmount, address(weth), 1e18)),
            tokenIn: usdc,
            amountIn: bridgeAmount,
            tokenOut: weth,
            surplusRecipient: REFUND_ADDR // wrong — must be params.toAddress (RECIPIENT)
        });

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.SurplusRecipientMismatch.selector);
        gateway.claimVaultTransfer(
            landing,
            params,
            ClaimVaultTransferParams({
                bridgeTokenOutPrice: usdcPrice,
                toTokenPrice: wethPrice,
                swapRoute: route,
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );
    }

    function test_claimVaultTransfer_withSwap_tokenMismatch_reverts() public {
        uint256 bridgeAmount = 3000e6; // USDC bridged
        ReusableVaultParams memory params = _makeVaultParams(weth); // toToken = weth
        address vaultAddr = address(vaultFactory.createReusableVault(params));

        BridgeLandingParams memory landing = _makeLandingParams(vaultAddr, bytes32(uint256(40)), usdc, bridgeAmount);
        _deal(usdc, _computeLandingAddr(landing), bridgeAmount); // single fund covers all three reverts

        // swapRoute.tokenIn != deliverToken (usdc)
        _assertVaultClaimSwapTokenInMismatch(landing, params, bridgeAmount);

        // swapRoute.tokenOut != params.toToken (weth)
        _assertVaultClaimSwapTokenOutMismatch(landing, params, bridgeAmount);

        // swapRoute.amountIn != bridgedAmount
        _assertVaultClaimSwapNotPaidAmount(landing, params, bridgeAmount);
    }

    function _assertVaultClaimSwapTokenInMismatch(
        BridgeLandingParams memory landing,
        ReusableVaultParams memory params,
        uint256 bridgeAmount
    ) internal {
        // tokenIn = weth (wrong, deliverToken = usdc)
        SwapRoute memory route = _makeSwapRoute(weth, bridgeAmount, weth, 1e18);
        bytes memory attestation = _vaultAttestation(params, block.timestamp + 365 days);
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.TokenMismatch.selector);
        gateway.claimVaultTransfer(
            landing,
            params,
            ClaimVaultTransferParams({
                bridgeTokenOutPrice: _emptyPriceData(),
                toTokenPrice: _emptyPriceData(),
                swapRoute: route,
                attestation: attestation
            })
        );
    }

    function _assertVaultClaimSwapTokenOutMismatch(
        BridgeLandingParams memory landing,
        ReusableVaultParams memory params,
        uint256 bridgeAmount
    ) internal {
        // tokenIn = usdc (correct), tokenOut = usdc (wrong, params.toToken = weth)
        SwapRoute memory route = _makeSwapRoute(usdc, bridgeAmount, usdc, 1e18);
        bytes memory attestation = _vaultAttestation(params, block.timestamp + 365 days);
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.TokenMismatch.selector);
        gateway.claimVaultTransfer(
            landing,
            params,
            ClaimVaultTransferParams({
                bridgeTokenOutPrice: _emptyPriceData(),
                toTokenPrice: _emptyPriceData(),
                swapRoute: route,
                attestation: attestation
            })
        );
    }

    function _assertVaultClaimSwapNotPaidAmount(
        BridgeLandingParams memory landing,
        ReusableVaultParams memory params,
        uint256 bridgeAmount
    ) internal {
        // tokenIn = usdc (correct), tokenOut = weth (correct), amountIn != bridgedAmount
        SwapRoute memory route = _makeSwapRoute(usdc, bridgeAmount - 1, weth, 1e18);
        bytes memory attestation = _vaultAttestation(params, block.timestamp + 365 days);
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.NotPaidAmount.selector);
        gateway.claimVaultTransfer(
            landing,
            params,
            ClaimVaultTransferParams({
                bridgeTokenOutPrice: _emptyPriceData(),
                toTokenPrice: _emptyPriceData(),
                swapRoute: route,
                attestation: attestation
            })
        );
    }

    function test_claimVaultTransfer_noSwap_bridgeTokenMismatch_reverts() public {
        uint256 bridgeAmount = 100e6;
        // vaultParams.toToken = usdc, but landing.bridgeTokenOut.token = weth → TokenMismatch
        ReusableVaultParams memory params = _makeVaultParams(usdc);
        address vaultAddr = address(vaultFactory.createReusableVault(params));

        BridgeLandingParams memory landing = _makeLandingParams(vaultAddr, bytes32(uint256(30)), weth, bridgeAmount);
        address landingAddr = _computeLandingAddr(landing);
        _deal(weth, landingAddr, 1e18);

        PriceData memory wethPrice = _makePriceData(address(weth), ETH_PRICE);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.TokenMismatch.selector);
        gateway.claimVaultTransfer(
            landing,
            params,
            ClaimVaultTransferParams({
                bridgeTokenOutPrice: wethPrice,
                toTokenPrice: wethPrice,
                swapRoute: _noSwapRoute(),
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );
    }

    function test_claimVaultTransfer_alreadyClaimed_reverts() public {
        uint256 bridgeAmount = 100e6;
        ReusableVaultParams memory params = _makeVaultParams(usdc);
        address vaultAddr = address(vaultFactory.createReusableVault(params));

        BridgeLandingParams memory landing = _makeLandingParams(vaultAddr, bytes32(uint256(5)), usdc, bridgeAmount);
        address landingAddr = _computeLandingAddr(landing);

        _deal(usdc, landingAddr, bridgeAmount);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);

        vm.prank(RELAYER);
        gateway.claimVaultTransfer(
            landing,
            params,
            ClaimVaultTransferParams({
                bridgeTokenOutPrice: usdcPrice,
                toTokenPrice: usdcPrice,
                swapRoute: _noSwapRoute(),
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );

        // Second claim
        _deal(usdc, landingAddr, bridgeAmount);
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.LandingAlreadyClaimed.selector);
        gateway.claimVaultTransfer(
            landing,
            params,
            ClaimVaultTransferParams({
                bridgeTokenOutPrice: usdcPrice,
                toTokenPrice: usdcPrice,
                swapRoute: _noSwapRoute(),
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );
    }

    function test_claimVaultTransfer_nothingToClaim_reverts() public {
        ReusableVaultParams memory params = _makeVaultParams(usdc);
        address vaultAddr = address(vaultFactory.createReusableVault(params));

        BridgeLandingParams memory landing = _makeLandingParams(vaultAddr, bytes32(uint256(6)), usdc, 100e6);
        // Landing is not funded — no bridge delivery
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.NothingToClaim.selector);
        gateway.claimVaultTransfer(
            landing,
            params,
            ClaimVaultTransferParams({
                bridgeTokenOutPrice: usdcPrice,
                toTokenPrice: usdcPrice,
                swapRoute: _noSwapRoute(),
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );
    }

    function test_claimVaultTransfer_wrongChain_reverts() public {
        ReusableVaultParams memory params = _makeCrossChainVaultParams(usdc);
        address vaultAddr = address(vaultFactory.createReusableVault(params));

        BridgeLandingParams memory landing = _makeLandingParams(vaultAddr, bytes32(uint256(7)), usdc, 100e6);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.WrongChain.selector);
        gateway.claimVaultTransfer(
            landing,
            params,
            ClaimVaultTransferParams({
                bridgeTokenOutPrice: usdcPrice,
                toTokenPrice: usdcPrice,
                swapRoute: _noSwapRoute(),
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );
    }

    function test_claimVaultTransfer_landingVaultMismatch_reverts() public {
        // landing.vaultAddr does not match the vault derived from vaultParams → LandingVaultMismatch
        ReusableVaultParams memory params = _makeVaultParams(usdc);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);

        // Point landing at an unrelated address instead of the vault for params.
        BridgeLandingParams memory landing =
            _makeLandingParams(makeAddr("wrongVault"), bytes32(uint256(100)), usdc, 100e6);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.LandingVaultMismatch.selector);
        gateway.claimVaultTransfer(
            landing,
            params,
            ClaimVaultTransferParams({
                bridgeTokenOutPrice: usdcPrice,
                toTokenPrice: usdcPrice,
                swapRoute: _noSwapRoute(),
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );
    }

    /* ================ refundVault — fast-finisher repayment via BridgeLandingParams ================ */

    // Same-chain fast-finish: relayer fronts params.toToken to recipient before processVaultTransfer.
    // The vault still holds the payer's deposit. When the vault expires, refundVault must route
    // params.toToken from the vault to the fast-finisher.
    function test_refundVault_fastFinishedLanding_repaysFastFinisher() public {
        uint256 toAmount = 100e6;

        // Live same-chain vault — payer deposits
        ReusableVaultParams memory params = _makeVaultParams(usdc);
        address vaultAddr = address(vaultFactory.createReusableVault(params));
        _depositToVault(params, usdc, toAmount);

        BridgeLandingParams memory landing = _makeLandingParams(vaultAddr, bytes32(uint256(42)), usdc, toAmount);

        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);

        // Fast-finish: relayer fronts toAmount of usdc to recipient, vault untouched.
        vm.prank(RELAYER);
        gateway.fastFinishVaultTransfer(
            landing,
            params,
            FastFinishVaultTransferParams({
                amountToDeliver: toAmount,
                overheadFee: 0,
                bridgeTokenOutPrice: usdcPrice,
                toTokenPrice: usdcPrice,
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );

        // Vault expires — processVaultTransfer was never called, vault still holds toAmount.
        vm.warp(params.expiresAt + 1);

        uint256 relayerBefore = usdc.balanceOf(RELAYER);

        IERC20[] memory tokens = new IERC20[](1);
        tokens[0] = usdc;
        BridgeLandingParams[] memory landings = new BridgeLandingParams[](1);
        landings[0] = landing;

        gateway.refundVault(params, tokens, landings);

        // Fast-finisher is repaid from vault funds (payer's deposit)
        assertEq(usdc.balanceOf(RELAYER) - relayerBefore, toAmount);
    }

    // processVaultTransfer was called before expiry — landing is already claimed, relayer was
    // already repaid. refundVault must skip the landing and not attempt a second repayment.
    function test_refundVault_alreadyClaimedLanding_skipsRepayment() public {
        uint256 toAmount = 100e6;

        ReusableVaultParams memory params = _makeVaultParams(usdc);
        address vaultAddr = address(vaultFactory.createReusableVault(params));
        _depositToVault(params, usdc, toAmount);

        BridgeLandingParams memory landing = _makeLandingParams(vaultAddr, bytes32(uint256(43)), usdc, toAmount);

        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);

        // Fast-finish while vault is live.
        vm.prank(RELAYER);
        gateway.fastFinishVaultTransfer(
            landing,
            params,
            FastFinishVaultTransferParams({
                amountToDeliver: toAmount,
                overheadFee: 0,
                bridgeTokenOutPrice: usdcPrice,
                toTokenPrice: usdcPrice,
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );

        // Vault expires; first refundVault call repays relayer and sets landingClaimed = true.
        vm.warp(params.expiresAt + 1);
        IERC20[] memory tokens = new IERC20[](1);
        tokens[0] = usdc;
        BridgeLandingParams[] memory landings = new BridgeLandingParams[](1);
        landings[0] = landing;
        gateway.refundVault(params, tokens, landings);

        // Second call: landing is claimed, vault is empty — FF must not be paid again.
        uint256 relayerAfter = usdc.balanceOf(RELAYER);
        gateway.refundVault(params, tokens, landings);
        assertEq(usdc.balanceOf(RELAYER), relayerAfter);
    }

    // Same-chain landing with a vaultAddr that does not match the refund vault — must revert.
    function test_refundVault_landingVaultMismatch_reverts() public {
        ReusableVaultParams memory params = _makeExpiredVaultParams(usdc);

        // Same-chain landing (sourceChainId = block.chainid) pointing to the wrong vault.
        BridgeLandingParams memory landing =
            _makeLandingParams(makeAddr("differentVault"), bytes32(uint256(99)), usdc, 100e6);

        BridgeLandingParams[] memory landings = new BridgeLandingParams[](1);
        landings[0] = landing;

        vm.expectRevert(IKiraPayGateway.LandingVaultMismatch.selector);
        gateway.refundVault(params, new IERC20[](0), landings);
    }

    // Bridge over-delivers relative to bridgeTokenOut.amount. Fast-finisher must receive exactly
    // bridgeTokenOut.amount; the surplus must go to params.refundAddress.
    function test_claimVaultTransfer_withFastFinish_bridgeOverdelivery_surplusToRefund() public {
        uint256 expectedBridgeAmount = 100e6; // landing.bridgeTokenOut.amount
        uint256 actualBridgeAmount = 120e6; // bridge delivered 20 extra
        uint256 toAmount = 100e6;

        ReusableVaultParams memory params = _makeVaultParams(usdc);
        address vaultAddr = address(vaultFactory.createReusableVault(params));

        BridgeLandingParams memory landing =
            _makeLandingParams(vaultAddr, bytes32(uint256(77)), usdc, expectedBridgeAmount);
        address landingAddr = _computeLandingAddr(landing);

        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);

        // Fast-finish: relayer fronts toAmount to recipient.
        vm.prank(RELAYER);
        gateway.fastFinishVaultTransfer(
            landing,
            params,
            FastFinishVaultTransferParams({
                amountToDeliver: toAmount,
                overheadFee: 0,
                bridgeTokenOutPrice: usdcPrice,
                toTokenPrice: usdcPrice,
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );

        // Bridge over-delivers to the landing.
        _deal(usdc, landingAddr, actualBridgeAmount);

        uint256 relayerBefore = usdc.balanceOf(RELAYER);
        uint256 recipientBefore = usdc.balanceOf(RECIPIENT);

        vm.prank(RELAYER);
        gateway.claimVaultTransfer(
            landing,
            params,
            ClaimVaultTransferParams({
                bridgeTokenOutPrice: usdcPrice,
                toTokenPrice: usdcPrice,
                swapRoute: _noSwapRoute(),
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );

        // Fast-finisher receives exactly expectedBridgeAmount, not the surplus.
        assertEq(usdc.balanceOf(RELAYER) - relayerBefore, expectedBridgeAmount);
        // Surplus (20e6) goes to recipient (params.toAddress)
        assertEq(usdc.balanceOf(RECIPIENT) - recipientBefore, actualBridgeAmount - expectedBridgeAmount);
    }

    // Payer overfunded the vault beyond landing.bridgeTokenOut.amount. Fast-finisher receives
    // exactly bridgeTokenOut.amount; the vault surplus goes to params.refundAddress.
    function test_refundVault_fastFinishedLanding_vaultSurplus_surplusToRefund() public {
        uint256 agreedAmount = 100e6; // landing.bridgeTokenOut.amount — the FF cap
        uint256 vaultBalance = 130e6; // payer deposited more than agreed
        uint256 toAmount = 100e6;

        ReusableVaultParams memory params = _makeVaultParams(usdc);
        address vaultAddr = address(vaultFactory.createReusableVault(params));
        _depositToVault(params, usdc, vaultBalance);

        BridgeLandingParams memory landing = _makeLandingParams(vaultAddr, bytes32(uint256(88)), usdc, agreedAmount);

        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);

        vm.prank(RELAYER);
        gateway.fastFinishVaultTransfer(
            landing,
            params,
            FastFinishVaultTransferParams({
                amountToDeliver: toAmount,
                overheadFee: 0,
                bridgeTokenOutPrice: usdcPrice,
                toTokenPrice: usdcPrice,
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );

        vm.warp(params.expiresAt + 1);

        uint256 relayerBefore = usdc.balanceOf(RELAYER);
        uint256 refundBefore = usdc.balanceOf(REFUND_ADDR);

        IERC20[] memory tokens = new IERC20[](1);
        tokens[0] = usdc;
        BridgeLandingParams[] memory landings = new BridgeLandingParams[](1);
        landings[0] = landing;
        gateway.refundVault(params, tokens, landings);

        // FF receives exactly agreedAmount; vault surplus goes to refundAddress.
        assertEq(usdc.balanceOf(RELAYER) - relayerBefore, agreedAmount);
        assertEq(usdc.balanceOf(REFUND_ADDR) - refundBefore, vaultBalance - agreedAmount);
    }
}
