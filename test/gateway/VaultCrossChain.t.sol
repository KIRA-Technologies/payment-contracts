// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

import {IKiraPayGateway} from "../../src/interfaces/IKiraPayGateway.sol";
import {ReusableVaultParams, SwapRoute, BridgeLandingParams} from "../../src/libraries/KiraPayTypes.sol";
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
        ReusableVaultParams memory params = _makeCrossChainVaultParams(usdc);
        _depositToVault(params, bridgeToken, paidAmount);

        address vaultAddr = vaultFactory.getReusableVaultAddress(params);
        BridgeLandingParams memory landing = _makeLandingParams(vaultAddr, bytes32(uint256(1)), bridgeToken, paidAmount);
        address landingAddr = _computeLandingAddr(landing);

        assertFalse(gateway.bridgeLandingUsed(landingAddr));

        vm.prank(RELAYER);
        gateway.processVaultTransfer(
            params,
            bridgeToken,
            paidAmount,
            TokenAmount({token: bridgeToken, amount: paidAmount}),
            bytes32(uint256(1)),
            _emptyPriceData(),
            _emptyPriceData(),
            _noSwapRoute(),
            "",
            _vaultAttestation(params, block.timestamp + 365 days)
        );

        assertTrue(gateway.bridgeLandingUsed(landingAddr));
    }

    function test_processVaultTransfer_crossChain_noSwap_emitsEvent() public {
        uint256 paidAmount = 500e6;
        ReusableVaultParams memory params = _makeCrossChainVaultParams(usdc);
        _depositToVault(params, bridgeToken, paidAmount);

        address vaultAddr = vaultFactory.getReusableVaultAddress(params);
        BridgeLandingParams memory landing = _makeLandingParams(vaultAddr, bytes32(uint256(2)), bridgeToken, paidAmount);
        address landingAddr = _computeLandingAddr(landing);

        vm.prank(RELAYER);
        vm.expectEmit(true, true, true, false);
        emit IKiraPayGateway.VaultTransferProcessed(vaultAddr, landingAddr, bytes32(uint256(2)));
        gateway.processVaultTransfer(
            params,
            bridgeToken,
            paidAmount,
            TokenAmount({token: bridgeToken, amount: paidAmount}),
            bytes32(uint256(2)),
            _emptyPriceData(),
            _emptyPriceData(),
            _noSwapRoute(),
            "",
            _vaultAttestation(params, block.timestamp + 365 days)
        );
    }

    function test_processVaultTransfer_crossChain_noSwap_bridgesTokens() public {
        uint256 paidAmount = 500e6;
        ReusableVaultParams memory params = _makeCrossChainVaultParams(usdc);
        _depositToVault(params, bridgeToken, paidAmount);

        uint256 adapterBalBefore = bridgeToken.balanceOf(address(mockAdapter));

        vm.prank(RELAYER);
        gateway.processVaultTransfer(
            params,
            bridgeToken,
            paidAmount,
            TokenAmount({token: bridgeToken, amount: paidAmount}),
            bytes32(uint256(3)),
            _emptyPriceData(),
            _emptyPriceData(),
            _noSwapRoute(),
            "",
            _vaultAttestation(params, block.timestamp + 365 days)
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
            weth,
            paidAmount,
            TokenAmount({token: bridgeToken, amount: paidAmount}),
            bytes32(uint256(12)),
            _emptyPriceData(),
            _emptyPriceData(),
            _noSwapRoute(),
            "",
            _vaultAttestation(params, block.timestamp + 365 days)
        );
    }

    function test_processVaultTransfer_crossChain_reusable_differentSalts() public {
        // The vault is reusable: two deposits with different salts → two independent landings.
        uint256 paidAmount = 200e6;
        ReusableVaultParams memory params = _makeCrossChainVaultParams(usdc);

        // First transfer
        _depositToVault(params, bridgeToken, paidAmount);
        vm.prank(RELAYER);
        gateway.processVaultTransfer(
            params,
            bridgeToken,
            paidAmount,
            TokenAmount({token: bridgeToken, amount: paidAmount}),
            bytes32(uint256(10)),
            _emptyPriceData(),
            _emptyPriceData(),
            _noSwapRoute(),
            "",
            _vaultAttestation(params, block.timestamp + 365 days)
        );

        address vaultAddr = vaultFactory.getReusableVaultAddress(params);
        address landing1 =
            _computeLandingAddr(_makeLandingParams(vaultAddr, bytes32(uint256(10)), bridgeToken, paidAmount));
        address landing2 =
            _computeLandingAddr(_makeLandingParams(vaultAddr, bytes32(uint256(11)), bridgeToken, paidAmount));
        assertTrue(landing1 != landing2, "Different salts must produce different landings");

        // Second transfer
        _depositToVault(params, bridgeToken, paidAmount);
        vm.prank(RELAYER);
        gateway.processVaultTransfer(
            params,
            bridgeToken,
            paidAmount,
            TokenAmount({token: bridgeToken, amount: paidAmount}),
            bytes32(uint256(11)),
            _emptyPriceData(),
            _emptyPriceData(),
            _noSwapRoute(),
            "",
            _vaultAttestation(params, block.timestamp + 365 days)
        );

        assertTrue(gateway.bridgeLandingUsed(landing1));
        assertTrue(gateway.bridgeLandingUsed(landing2));
    }

    function test_processVaultTransfer_crossChain_withSwap_setsLandingUsed() public {
        uint256 paidAmount = 1e18; // WETH
        uint256 bridgeOut = 3000e6; // USDC — price-consistent with 1 WETH at $3000
        mockAdapter.setBridgeInput(address(usdc), 3000e6);

        // Surplus from swap goes to params.toAddress (enforced by gateway)
        ReusableVaultParams memory params = ReusableVaultParams({
            toChainId: DEST_CHAIN_ID,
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
            surplusRecipient: RECIPIENT // must equal params.toAddress
        });
        PriceData memory wethPrice = _makePriceData(address(weth), ETH_PRICE);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);

        address vaultAddr = vaultFactory.getReusableVaultAddress(params);
        BridgeLandingParams memory landing = _makeLandingParams(vaultAddr, bytes32(uint256(20)), usdc, bridgeOut);
        address landingAddr = _computeLandingAddr(landing);

        vm.prank(RELAYER);
        gateway.processVaultTransfer(
            params,
            weth,
            paidAmount,
            TokenAmount({token: usdc, amount: bridgeOut}),
            bytes32(uint256(20)),
            wethPrice,
            usdcPrice,
            route,
            "",
            _vaultAttestation(params, block.timestamp + 365 days)
        );

        assertTrue(gateway.bridgeLandingUsed(landingAddr));
    }

    /* ================ processVaultTransfer — cross-chain error cases ================ */

    function test_processVaultTransfer_crossChain_expired_reverts() public {
        ReusableVaultParams memory params = _makeExpiredVaultParams(usdc);
        _depositToVault(params, bridgeToken, 100e6);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.VaultExpired.selector);
        gateway.processVaultTransfer(
            params,
            bridgeToken,
            100e6,
            TokenAmount({token: bridgeToken, amount: 100e6}),
            bytes32(uint256(0)),
            _emptyPriceData(),
            _emptyPriceData(),
            _noSwapRoute(),
            "",
            _vaultAttestation(params, block.timestamp + 365 days)
        );
    }

    function test_processVaultTransfer_crossChain_zeroAmount_reverts() public {
        ReusableVaultParams memory params = _makeCrossChainVaultParams(usdc);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.ZeroAmount.selector);
        gateway.processVaultTransfer(
            params,
            bridgeToken,
            0,
            TokenAmount({token: bridgeToken, amount: 0}),
            bytes32(uint256(0)),
            _emptyPriceData(),
            _emptyPriceData(),
            _noSwapRoute(),
            "",
            _vaultAttestation(params, block.timestamp + 365 days)
        );
    }

    function test_processVaultTransfer_crossChain_landingAlreadyUsed_reverts() public {
        uint256 paidAmount = 100e6;
        ReusableVaultParams memory params = _makeCrossChainVaultParams(usdc);

        // First call marks landing used
        _depositToVault(params, bridgeToken, paidAmount);
        vm.prank(RELAYER);
        gateway.processVaultTransfer(
            params,
            bridgeToken,
            paidAmount,
            TokenAmount({token: bridgeToken, amount: paidAmount}),
            bytes32(uint256(99)),
            _emptyPriceData(),
            _emptyPriceData(),
            _noSwapRoute(),
            "",
            _vaultAttestation(params, block.timestamp + 365 days)
        );

        // Second call with the same salt → same landing → revert
        _depositToVault(params, bridgeToken, paidAmount);
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.LandingAlreadyUsed.selector);
        gateway.processVaultTransfer(
            params,
            bridgeToken,
            paidAmount,
            TokenAmount({token: bridgeToken, amount: paidAmount}),
            bytes32(uint256(99)),
            _emptyPriceData(),
            _emptyPriceData(),
            _noSwapRoute(),
            "",
            _vaultAttestation(params, block.timestamp + 365 days)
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
            landing, params, toAmount, usdcPrice, usdcPrice, _vaultAttestation(params, block.timestamp + 365 days)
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
            landing, params, bridgeAmount, usdcPrice, usdcPrice, _vaultAttestation(params, block.timestamp + 365 days)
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
            landing, params, 100e6, usdcPrice, usdcPrice, _vaultAttestation(params, block.timestamp + 365 days)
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
            landing, params, bridgeAmount, usdcPrice, usdcPrice, _vaultAttestation(params, block.timestamp + 365 days)
        );

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.LandingAlreadyFastFinished.selector);
        gateway.fastFinishVaultTransfer(
            landing, params, bridgeAmount, usdcPrice, usdcPrice, _vaultAttestation(params, block.timestamp + 365 days)
        );
    }

    function test_fastFinishVaultTransfer_alreadyClaimed_reverts() public {
        uint256 bridgeAmount = 100e6;
        ReusableVaultParams memory params = _makeVaultParams(usdc);
        address vaultAddr = address(vaultFactory.createReusableVault(params));

        BridgeLandingParams memory landing = _makeLandingParams(vaultAddr, bytes32(uint256(4)), usdc, bridgeAmount);
        address landingAddr = _computeLandingAddr(landing);

        // Simulate bridge delivery and claim first
        usdc.mint(landingAddr, bridgeAmount);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);
        vm.prank(RELAYER);
        gateway.claimVaultTransfer(
            landing, params, usdcPrice, usdcPrice, _noSwapRoute(), _vaultAttestation(params, block.timestamp + 365 days)
        );

        // Now try to fast-finish → already claimed
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.LandingAlreadyClaimed.selector);
        gateway.fastFinishVaultTransfer(
            landing, params, bridgeAmount, usdcPrice, usdcPrice, _vaultAttestation(params, block.timestamp + 365 days)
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
            landing, params, tooLittle, usdcPrice, usdcPrice, _vaultAttestation(params, block.timestamp + 365 days)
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
        usdc.mint(landingAddr, bridgeAmount);

        uint256 recipientBefore = usdc.balanceOf(RECIPIENT);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);

        vm.prank(RELAYER);
        gateway.claimVaultTransfer(
            landing, params, usdcPrice, usdcPrice, _noSwapRoute(), _vaultAttestation(params, block.timestamp + 365 days)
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

        usdc.mint(landingAddr, bridgeAmount);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);

        vm.prank(RELAYER);
        vm.expectEmit(true, true, false, false);
        emit IKiraPayGateway.VaultTransferClaimed(landingAddr, RELAYER, false);
        gateway.claimVaultTransfer(
            landing, params, usdcPrice, usdcPrice, _noSwapRoute(), _vaultAttestation(params, block.timestamp + 365 days)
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
            landing, params, bridgeAmount, usdcPrice, usdcPrice, _vaultAttestation(params, block.timestamp + 365 days)
        );

        uint256 relayerBefore = usdc.balanceOf(RELAYER);

        // 2. Bridge delivers to landing
        usdc.mint(landingAddr, bridgeAmount);

        // 3. Claim: repays relayer
        vm.prank(RELAYER);
        gateway.claimVaultTransfer(
            landing, params, usdcPrice, usdcPrice, _noSwapRoute(), _vaultAttestation(params, block.timestamp + 365 days)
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
        usdc.mint(landingAddr, bridgeAmount);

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
            landing, params, usdcPrice, wethPrice, route, _vaultAttestation(params, block.timestamp + 365 days)
        );

        assertGe(weth.balanceOf(RECIPIENT), recipientBefore + wethAmount);
    }

    function test_claimVaultTransfer_alreadyClaimed_reverts() public {
        uint256 bridgeAmount = 100e6;
        ReusableVaultParams memory params = _makeVaultParams(usdc);
        address vaultAddr = address(vaultFactory.createReusableVault(params));

        BridgeLandingParams memory landing = _makeLandingParams(vaultAddr, bytes32(uint256(5)), usdc, bridgeAmount);
        address landingAddr = _computeLandingAddr(landing);

        usdc.mint(landingAddr, bridgeAmount);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);

        vm.prank(RELAYER);
        gateway.claimVaultTransfer(
            landing, params, usdcPrice, usdcPrice, _noSwapRoute(), _vaultAttestation(params, block.timestamp + 365 days)
        );

        // Second claim
        usdc.mint(landingAddr, bridgeAmount);
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.LandingAlreadyClaimed.selector);
        gateway.claimVaultTransfer(
            landing, params, usdcPrice, usdcPrice, _noSwapRoute(), _vaultAttestation(params, block.timestamp + 365 days)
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
            landing, params, usdcPrice, usdcPrice, _noSwapRoute(), _vaultAttestation(params, block.timestamp + 365 days)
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
            landing, params, usdcPrice, usdcPrice, _noSwapRoute(), _vaultAttestation(params, block.timestamp + 365 days)
        );
    }
}
