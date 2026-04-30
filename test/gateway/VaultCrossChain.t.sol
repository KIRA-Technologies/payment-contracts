// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

import {IKiraPayGateway} from "../../src/interfaces/IKiraPayGateway.sol";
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
        emit IKiraPayGateway.VaultTransferProcessed(vaultAddr, landingAddr, bytes32(uint256(2)));
        gateway.processVaultTransfer(
            params,
            ProcessVaultTransferParams({
                paymentToken: bridgeToken,
                paidAmount: paidAmount,
                bridgeTokenOut: TokenAmount({token: bridgeToken, amount: bridgeOutAmount}),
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
            userId: USER_ID,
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
            surplusRecipient: RECIPIENT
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
                relaySalt: bytes32(uint256(0)),
                paymentTokenPrice: _emptyPriceData(),
                secondTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                bridgeExtraData: "",
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );
    }

    function test_processVaultTransfer_crossChain_noSpread_reverts() public {
        // availableAmount == bridgeTokenOut.amount (no bridge fee spread) → InsufficientAmount
        uint256 paidAmount = 100e6;
        ReusableVaultParams memory params = _makeCrossChainVaultParams(usdc);
        _depositToVault(params, bridgeToken, paidAmount);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.InsufficientAmount.selector);
        gateway.processVaultTransfer(
            params,
            ProcessVaultTransferParams({
                paymentToken: bridgeToken,
                paidAmount: paidAmount,
                bridgeTokenOut: TokenAmount({token: bridgeToken, amount: paidAmount}), // equal, no spread
                relaySalt: bytes32(uint256(200)),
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
                relaySalt: bytes32(uint256(99)),
                paymentTokenPrice: _emptyPriceData(),
                secondTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                bridgeExtraData: "",
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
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
        vm.expectEmit(true, true, false, false);
        emit IKiraPayGateway.VaultTransferFastFinished(landingAddr, RELAYER, false);
        gateway.fastFinishVaultTransfer(
            landing,
            params,
            FastFinishVaultTransferParams({
                amountToDeliver: bridgeAmount,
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
                bridgeTokenOutPrice: _makePriceData(address(usdc), USDC_PRICE),
                toTokenPrice: _makePriceData(address(weth), ETH_PRICE), // wrong: weth ≠ usdc
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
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
        vm.expectEmit(true, true, false, false);
        emit IKiraPayGateway.VaultTransferClaimed(landingAddr, RELAYER, false);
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
            userId: USER_ID,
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
            surplusRecipient: RECIPIENT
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
}
