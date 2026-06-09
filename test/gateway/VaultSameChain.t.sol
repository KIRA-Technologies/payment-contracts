// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

import {IKiraPayGateway, PaymentLifecycleStage} from "../../src/interfaces/IKiraPayGateway.sol";
import {
    ReusableVaultParams,
    BridgeLandingParams,
    SwapRoute,
    ProcessVaultTransferParams,
    FastFinishVaultTransferParams
} from "../../src/libraries/KiraPayTypes.sol";
import {TokenAmount} from "../../src/libraries/TokenUtils.sol";
import {PriceData} from "../../src/interfaces/IKiraPayPricer.sol";

import {BaseTest} from "../base/BaseTest.t.sol";
import {MockPaymentHandler, MockSwapRouter} from "../base/MockContracts.sol";

/// @notice Integration tests for same-chain reusable vault payment flows.
contract VaultSameChainTest is BaseTest {
    /* ================ processVaultTransfer — same chain, no swap ================ */

    function test_processVaultTransfer_sameChain_noSwap_delivers() public {
        uint256 paidAmount = 500e6;
        ReusableVaultParams memory params = _makeVaultParams(usdc);

        _depositToVault(params, usdc, paidAmount);

        uint256 recipientBefore = usdc.balanceOf(RECIPIENT);

        vm.prank(RELAYER);
        vm.expectEmit(false, false, false, false);
        emit IKiraPayGateway.VaultLifecycleUpdated(
            bytes32(0), PaymentLifecycleStage.PROCESSED_SAME_CHAIN, bytes32(0), ACCOUNT_ID, false
        );
        gateway.processVaultTransfer(
            params,
            ProcessVaultTransferParams({
                paymentToken: usdc,
                paidAmount: paidAmount,
                bridgeTokenOut: TokenAmount({token: IERC20(address(0)), amount: 0}),
                bridgeAmountIn: 0,
                relaySalt: bytes32(0),
                paymentTokenPrice: _emptyPriceData(),
                secondTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                overheadFee: 0,
                bridgeExtraData: "",
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );

        assertEq(usdc.balanceOf(RECIPIENT), recipientBefore + paidAmount);
    }

    function test_processVaultTransfer_sameChain_noSwap_reusable() public {
        uint256 paidAmount = 300e6;
        ReusableVaultParams memory params = _makeVaultParams(usdc);
        address vaultAddr = vaultFactory.getReusableVaultAddress(params);

        // First transfer
        _deal(usdc, vaultAddr, paidAmount);
        vm.prank(RELAYER);
        gateway.processVaultTransfer(
            params,
            ProcessVaultTransferParams({
                paymentToken: usdc,
                paidAmount: paidAmount,
                bridgeTokenOut: TokenAmount({token: IERC20(address(0)), amount: 0}),
                bridgeAmountIn: 0,
                relaySalt: bytes32(0),
                paymentTokenPrice: _emptyPriceData(),
                secondTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                overheadFee: 0,
                bridgeExtraData: "",
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );

        // Second transfer with a new deposit — must use a distinct relaySalt.
        _deal(usdc, vaultAddr, paidAmount);
        uint256 recipientBefore = usdc.balanceOf(RECIPIENT);
        vm.prank(RELAYER);
        gateway.processVaultTransfer(
            params,
            ProcessVaultTransferParams({
                paymentToken: usdc,
                paidAmount: paidAmount,
                bridgeTokenOut: TokenAmount({token: IERC20(address(0)), amount: 0}),
                bridgeAmountIn: 0,
                relaySalt: bytes32(uint256(1)),
                paymentTokenPrice: _emptyPriceData(),
                secondTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                overheadFee: 0,
                bridgeExtraData: "",
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );

        assertEq(usdc.balanceOf(RECIPIENT), recipientBefore + paidAmount);
    }

    function test_processVaultTransfer_sameChain_noSwap_eth() public {
        uint256 paidAmount = 1 ether;
        ReusableVaultParams memory params = ReusableVaultParams({
            toChainId: block.chainid,
            accountId: ACCOUNT_ID,
            toToken: IERC20(address(0)),
            toAddress: RECIPIENT,
            refundAddress: REFUND_ADDR,
            finalCallData: "",
            expiresAt: block.timestamp + 1 hours
        });

        address vaultAddr = vaultFactory.getReusableVaultAddress(params);
        vm.deal(vaultAddr, paidAmount);

        uint256 recipientBefore = RECIPIENT.balance;

        vm.prank(RELAYER);
        gateway.processVaultTransfer(
            params,
            ProcessVaultTransferParams({
                paymentToken: IERC20(address(0)),
                paidAmount: paidAmount,
                bridgeTokenOut: TokenAmount({token: IERC20(address(0)), amount: 0}),
                bridgeAmountIn: 0,
                relaySalt: bytes32(0),
                paymentTokenPrice: _emptyPriceData(),
                secondTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                overheadFee: 0,
                bridgeExtraData: "",
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );

        assertEq(RECIPIENT.balance, recipientBefore + paidAmount);
    }

    /* ================ processVaultTransfer — same chain, with swap ================ */

    function test_processVaultTransfer_sameChain_withSwap_delivers() public {
        uint256 paidAmount = 3000e6; // USDC
        uint256 wethOut = 1e18; // WETH to deliver

        ReusableVaultParams memory params = _makeVaultParams(weth);
        _depositToVault(params, usdc, paidAmount);

        // Route: USDC → WETH
        SwapRoute memory route = SwapRoute({
            router: address(mockRouter),
            data: abi.encodeCall(MockSwapRouter.swap, (address(usdc), paidAmount, address(weth), wethOut)),
            tokenIn: usdc,
            amountIn: paidAmount,
            tokenOut: weth,
            surplusRecipient: address(0)
        });

        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);
        PriceData memory wethPrice = _makePriceData(address(weth), ETH_PRICE);

        uint256 recipientWethBefore = weth.balanceOf(RECIPIENT);

        vm.prank(RELAYER);
        gateway.processVaultTransfer(
            params,
            ProcessVaultTransferParams({
                paymentToken: usdc,
                paidAmount: paidAmount,
                bridgeTokenOut: TokenAmount({token: IERC20(address(0)), amount: 0}),
                bridgeAmountIn: 0,
                relaySalt: bytes32(0),
                paymentTokenPrice: usdcPrice,
                secondTokenPrice: wethPrice,
                swapRoute: route,
                overheadFee: 0,
                bridgeExtraData: "",
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );

        assertGe(weth.balanceOf(RECIPIENT), recipientWethBefore + wethOut);
    }

    function test_processVaultTransfer_sameChain_withSwap_withFinalCall() public {
        uint256 paidAmount = 3000e6; // USDC
        uint256 wethOut = 1e18; // WETH to process through handler
        bytes memory handlerCalldata = abi.encodeCall(MockPaymentHandler.handleERC20, (weth, wethOut, ""));
        bytes memory finalCallData = abi.encode(address(mockHandler), handlerCalldata);

        ReusableVaultParams memory params = ReusableVaultParams({
            toChainId: block.chainid,
            accountId: ACCOUNT_ID,
            toToken: weth,
            toAddress: RECIPIENT,
            refundAddress: REFUND_ADDR,
            finalCallData: finalCallData,
            expiresAt: block.timestamp + 1 hours
        });
        _depositToVault(params, usdc, paidAmount);

        SwapRoute memory route = SwapRoute({
            router: address(mockRouter),
            data: abi.encodeCall(MockSwapRouter.swap, (address(usdc), paidAmount, address(weth), wethOut)),
            tokenIn: usdc,
            amountIn: paidAmount,
            tokenOut: weth,
            surplusRecipient: address(0)
        });

        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);
        PriceData memory wethPrice = _makePriceData(address(weth), ETH_PRICE);
        uint256 handlerBefore = weth.balanceOf(address(mockHandler));

        vm.prank(RELAYER);
        gateway.processVaultTransfer(
            params,
            ProcessVaultTransferParams({
                paymentToken: usdc,
                paidAmount: paidAmount,
                bridgeTokenOut: TokenAmount({token: IERC20(address(0)), amount: 0}),
                bridgeAmountIn: 0,
                relaySalt: bytes32(0),
                paymentTokenPrice: usdcPrice,
                secondTokenPrice: wethPrice,
                swapRoute: route,
                overheadFee: 0,
                bridgeExtraData: "",
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );

        assertEq(weth.balanceOf(address(mockHandler)) - handlerBefore, wethOut);
    }

    function test_processVaultTransfer_sameChain_withSwap_withFinalCall_refundsOnFailure() public {
        uint256 paidAmount = 3000e6; // USDC
        uint256 wethOut = 1e18; // WETH swapped amount
        bytes memory handlerCalldata = abi.encodeCall(MockPaymentHandler.handleERC20, (weth, wethOut, ""));
        bytes memory finalCallData = abi.encode(address(mockHandler), handlerCalldata);

        ReusableVaultParams memory params = ReusableVaultParams({
            toChainId: block.chainid,
            accountId: ACCOUNT_ID,
            toToken: weth,
            toAddress: RECIPIENT,
            refundAddress: REFUND_ADDR,
            finalCallData: finalCallData,
            expiresAt: block.timestamp + 1 hours
        });
        _depositToVault(params, usdc, paidAmount);

        SwapRoute memory route = SwapRoute({
            router: address(mockRouter),
            data: abi.encodeCall(MockSwapRouter.swap, (address(usdc), paidAmount, address(weth), wethOut)),
            tokenIn: usdc,
            amountIn: paidAmount,
            tokenOut: weth,
            surplusRecipient: address(0)
        });

        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);
        PriceData memory wethPrice = _makePriceData(address(weth), ETH_PRICE);
        uint256 recipientBefore = weth.balanceOf(RECIPIENT);
        uint256 handlerBefore = weth.balanceOf(address(mockHandler));
        mockHandler.setRevert(true);

        vm.prank(RELAYER);
        gateway.processVaultTransfer(
            params,
            ProcessVaultTransferParams({
                paymentToken: usdc,
                paidAmount: paidAmount,
                bridgeTokenOut: TokenAmount({token: IERC20(address(0)), amount: 0}),
                bridgeAmountIn: 0,
                relaySalt: bytes32(0),
                paymentTokenPrice: usdcPrice,
                secondTokenPrice: wethPrice,
                swapRoute: route,
                overheadFee: 0,
                bridgeExtraData: "",
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );

        assertEq(weth.balanceOf(address(mockHandler)) - handlerBefore, 0);
        assertEq(weth.balanceOf(RECIPIENT) - recipientBefore, wethOut);
    }

    function test_processVaultTransfer_sameChain_withSwap_amountInMustEqualAvailable() public {
        uint256 paidAmount = 3000e6;
        ReusableVaultParams memory params = _makeVaultParams(weth);
        _depositToVault(params, usdc, paidAmount);

        // Route has wrong amountIn (less than paidAmount = available after fee)
        SwapRoute memory route = SwapRoute({
            router: address(mockRouter),
            data: abi.encodeCall(MockSwapRouter.swap, (address(usdc), paidAmount - 1, address(weth), 1e18)),
            tokenIn: usdc,
            amountIn: paidAmount - 1, // wrong
            tokenOut: weth,
            surplusRecipient: address(0)
        });

        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);
        PriceData memory wethPrice = _makePriceData(address(weth), ETH_PRICE);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.NotPaidAmount.selector);
        gateway.processVaultTransfer(
            params,
            ProcessVaultTransferParams({
                paymentToken: usdc,
                paidAmount: paidAmount,
                bridgeTokenOut: TokenAmount({token: IERC20(address(0)), amount: 0}),
                bridgeAmountIn: 0,
                relaySalt: bytes32(0),
                paymentTokenPrice: usdcPrice,
                secondTokenPrice: wethPrice,
                swapRoute: route,
                overheadFee: 0,
                bridgeExtraData: "",
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );
    }

    function test_processVaultTransfer_sameChain_withSwap_tokenMismatch_reverts() public {
        uint256 paidAmount = 3000e6;
        ReusableVaultParams memory params = _makeVaultParams(weth); // toToken = weth
        _depositToVault(params, usdc, paidAmount); // paymentToken = usdc

        // swapRoute.tokenIn != paymentToken
        _assertVaultSwapTokenInMismatch(params, paidAmount);

        // swapRoute.tokenOut != params.toToken
        _assertVaultSwapTokenOutMismatch(params, paidAmount);
    }

    /* ================ processVaultTransfer — same chain, with fast-finish ================ */

    function test_processVaultTransfer_sameChain_withFastFinish_withSwap_repaysFFAtPriceFloorNoFee() public {
        // Same-chain FF+swap path in processVaultTransferSameChain: fast-finisher fronts toToken
        // to recipient; processVaultTransfer sweeps paymentToken, swaps, repays FF at the price
        // floor (no fee — fee was charged at fastFinishVaultTransfer time).
        uint256 paidAmount = 3000e6; // USDC payer deposits
        uint256 routerOut = 1.1e18; // WETH the mock router produces
        // Price floor = 3000 USDC * (10_000-100)/10_000 / $3000 per WETH = 0.99e18 WETH
        uint256 expectedRepay = 0.99e18;

        ReusableVaultParams memory vaultParams = _makeVaultParams(weth);
        // Fund vault before deployment — processVaultTransfer deploys it via createReusableVault.
        address vaultAddr = _depositToVault(vaultParams, usdc, paidAmount);

        // Landing params match what processVaultTransfer will use to derive landingAddr
        // (relaySalt=0, bridgeTokenOut={address(0), 0} for same-chain, sourceChainId=block.chainid).
        BridgeLandingParams memory landing = _makeLandingParams(vaultAddr, bytes32(0), IERC20(address(0)), 0);

        // Phase 1: fast-finisher fronts 1e18 WETH to recipient (no fee: default 0 bps, overheadFee=0).
        // bridgeTokenOutPrice token must match landing.bridgeTokenOut.token (address(0) for same-chain).
        // inputAmount=0 → price floor check trivially passes.
        {
            PriceData memory nullBridgePrice = _makePriceData(address(0), 1e18);
            PriceData memory wethPriceFF = _makePriceData(address(weth), ETH_PRICE);
            vm.prank(RELAYER);
            gateway.fastFinishVaultTransfer(
                landing,
                vaultParams,
                FastFinishVaultTransferParams({
                    amountToDeliver: 1e18,
                    overheadFee: 0,
                    bridgeTokenOutPrice: nullBridgePrice,
                    toTokenPrice: wethPriceFF,
                    attestation: _vaultAttestation(vaultParams, block.timestamp + 365 days)
                })
            );
        }

        uint256 relayerBefore = weth.balanceOf(RELAYER);
        uint256 recipientBefore = weth.balanceOf(RECIPIENT);
        uint256 collectorBefore = weth.balanceOf(address(feeManager));

        // Phase 2: sweep USDC vault, swap USDC→WETH, repay FF capped at price floor.
        _processVaultSameChainFFWithSwap(vaultParams, paidAmount, routerOut);

        // FF repaid exactly at price floor (0.99e18), not the full 1e18 fronted — slippage absorbed by relayer.
        assertEq(weth.balanceOf(RELAYER) - relayerBefore, expectedRepay, "FF repaid at price floor");
        // Swap surplus above floor goes to params.toAddress (RECIPIENT), not the FF.
        assertEq(weth.balanceOf(RECIPIENT) - recipientBefore, routerOut - expectedRepay, "surplus to recipient");
        // No fee collected from this path (collectFee=false in _swapAndRepayFF).
        assertEq(weth.balanceOf(address(feeManager)), collectorBefore, "no fee in FF repay path");
    }

    /* ================ processVaultTransfer — with finalCallData ================ */

    function test_processVaultTransfer_sameChain_noSwap_withFinalCall() public {
        uint256 paidAmount = 100e6;
        bytes memory handlerCalldata = abi.encodeCall(MockPaymentHandler.handleERC20, (usdc, paidAmount, ""));
        bytes memory finalCallData = abi.encode(address(mockHandler), handlerCalldata);

        ReusableVaultParams memory params = ReusableVaultParams({
            toChainId: block.chainid,
            accountId: ACCOUNT_ID,
            toToken: usdc,
            toAddress: RECIPIENT,
            refundAddress: REFUND_ADDR,
            finalCallData: finalCallData,
            expiresAt: block.timestamp + 1 hours
        });

        _depositToVault(params, usdc, paidAmount);
        uint256 handlerBefore = usdc.balanceOf(address(mockHandler));

        vm.prank(RELAYER);
        gateway.processVaultTransfer(
            params,
            ProcessVaultTransferParams({
                paymentToken: usdc,
                paidAmount: paidAmount,
                bridgeTokenOut: TokenAmount({token: IERC20(address(0)), amount: 0}),
                bridgeAmountIn: 0,
                relaySalt: bytes32(0),
                paymentTokenPrice: _emptyPriceData(),
                secondTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                overheadFee: 0,
                bridgeExtraData: "",
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );

        assertEq(usdc.balanceOf(address(mockHandler)) - handlerBefore, paidAmount);
    }

    /* ================ processVaultTransfer — error cases ================ */

    function test_processVaultTransfer_expired_reverts() public {
        ReusableVaultParams memory params = _makeExpiredVaultParams(usdc);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.VaultExpired.selector);
        gateway.processVaultTransfer(
            params,
            ProcessVaultTransferParams({
                paymentToken: usdc,
                paidAmount: 100e6,
                bridgeTokenOut: TokenAmount({token: IERC20(address(0)), amount: 0}),
                bridgeAmountIn: 0,
                relaySalt: bytes32(0),
                paymentTokenPrice: _emptyPriceData(),
                secondTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                overheadFee: 0,
                bridgeExtraData: "",
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );
    }

    function test_processVaultTransfer_zeroAmount_reverts() public {
        ReusableVaultParams memory params = _makeVaultParams(usdc);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.ZeroAmount.selector);
        gateway.processVaultTransfer(
            params,
            ProcessVaultTransferParams({
                paymentToken: usdc,
                paidAmount: 0,
                bridgeTokenOut: TokenAmount({token: IERC20(address(0)), amount: 0}),
                bridgeAmountIn: 0,
                relaySalt: bytes32(0),
                paymentTokenPrice: _emptyPriceData(),
                secondTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                overheadFee: 0,
                bridgeExtraData: "",
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );
    }

    function test_processVaultTransfer_zeroExpiry_reverts() public {
        ReusableVaultParams memory params = _makeVaultParams(usdc);
        params.expiresAt = 0;

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.InvalidExpiry.selector);
        gateway.processVaultTransfer(
            params,
            ProcessVaultTransferParams({
                paymentToken: usdc,
                paidAmount: 100e6,
                bridgeTokenOut: TokenAmount({token: IERC20(address(0)), amount: 0}),
                bridgeAmountIn: 0,
                relaySalt: bytes32(0),
                paymentTokenPrice: _emptyPriceData(),
                secondTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                overheadFee: 0,
                bridgeExtraData: "",
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );
    }

    function test_processVaultTransfer_invalidRecipient_reverts() public {
        // toAddress = address(0)
        ReusableVaultParams memory params = _makeVaultParams(usdc);
        params.toAddress = address(0);
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.InvalidRecipient.selector);
        gateway.processVaultTransfer(
            params,
            ProcessVaultTransferParams({
                paymentToken: usdc,
                paidAmount: 100e6,
                bridgeTokenOut: TokenAmount({token: IERC20(address(0)), amount: 0}),
                bridgeAmountIn: 0,
                relaySalt: bytes32(0),
                paymentTokenPrice: _emptyPriceData(),
                secondTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                overheadFee: 0,
                bridgeExtraData: "",
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );

        // refundAddress = address(0)
        params = _makeVaultParams(usdc);
        params.refundAddress = address(0);
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.InvalidRecipient.selector);
        gateway.processVaultTransfer(
            params,
            ProcessVaultTransferParams({
                paymentToken: usdc,
                paidAmount: 100e6,
                bridgeTokenOut: TokenAmount({token: IERC20(address(0)), amount: 0}),
                bridgeAmountIn: 0,
                relaySalt: bytes32(0),
                paymentTokenPrice: _emptyPriceData(),
                secondTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                overheadFee: 0,
                bridgeExtraData: "",
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );
    }

    function test_processVaultTransfer_notPaidAmount_reverts() public {
        // Vault has 100e6 but relayer says 200e6
        ReusableVaultParams memory params = _makeVaultParams(usdc);
        _depositToVault(params, usdc, 100e6);

        vm.prank(RELAYER);
        vm.expectRevert(); // Reverts with NotPaidAmount or underflow
        gateway.processVaultTransfer(
            params,
            ProcessVaultTransferParams({
                paymentToken: usdc,
                paidAmount: 200e6,
                bridgeTokenOut: // more than deposited
                TokenAmount({token: IERC20(address(0)), amount: 0}),
                bridgeAmountIn: 0,
                relaySalt: bytes32(0),
                paymentTokenPrice: _emptyPriceData(),
                secondTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                overheadFee: 0,
                bridgeExtraData: "",
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );
    }

    function test_processVaultTransfer_tokenMismatch_noSwapNoSameToken_reverts() public {
        ReusableVaultParams memory params = _makeVaultParams(usdc); // wants USDC
        _depositToVault(params, weth, 1e18);

        // No swap, paying with WETH but vault wants USDC
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.TokenMismatch.selector);
        gateway.processVaultTransfer(
            params,
            ProcessVaultTransferParams({
                paymentToken: weth,
                paidAmount: 1e18,
                bridgeTokenOut: TokenAmount({token: IERC20(address(0)), amount: 0}),
                bridgeAmountIn: 0,
                relaySalt: bytes32(0),
                paymentTokenPrice: _emptyPriceData(),
                secondTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                overheadFee: 0,
                bridgeExtraData: "",
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );
    }

    function test_processVaultTransfer_sameChain_sameSalt_landingAlreadyClaimed_reverts() public {
        uint256 paidAmount = 100e6;
        ReusableVaultParams memory params = _makeVaultParams(usdc);
        bytes memory attestation = _vaultAttestation(params, block.timestamp + 365 days);

        // First call with salt 0 — succeeds, marks landingClaimed[addr] = true.
        _depositToVault(params, usdc, paidAmount);
        vm.prank(RELAYER);
        gateway.processVaultTransfer(
            params,
            _defaultProcessVaultTransferParams(
                usdc, paidAmount, TokenAmount({token: IERC20(address(0)), amount: 0}), bytes32(0), attestation
            )
        );

        // Second deposit with the SAME salt — deterministic landing address collides.
        _depositToVault(params, usdc, paidAmount);
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.LandingAlreadyClaimed.selector);
        gateway.processVaultTransfer(
            params,
            _defaultProcessVaultTransferParams(
                usdc,
                paidAmount,
                TokenAmount({token: IERC20(address(0)), amount: 0}),
                bytes32(0), // same salt → same landing address
                attestation
            )
        );
    }

    /* ================ refundVault ================ */

    function test_refundVault_success_singleToken() public {
        ReusableVaultParams memory params = _makeExpiredVaultParams(usdc);
        _depositToVault(params, usdc, 500e6);

        IERC20[] memory tokens = new IERC20[](1);
        tokens[0] = usdc;

        uint256 refundBefore = usdc.balanceOf(REFUND_ADDR);
        gateway.refundVault(params, tokens, new BridgeLandingParams[](0));

        assertEq(usdc.balanceOf(REFUND_ADDR), refundBefore + 500e6);
    }

    function test_refundVault_success_multipleTokens() public {
        ReusableVaultParams memory params = _makeExpiredVaultParams(usdc);
        address vaultAddr = vaultFactory.getReusableVaultAddress(params);

        _deal(usdc, vaultAddr, 100e6);
        _deal(weth, vaultAddr, 1e18);

        IERC20[] memory tokens = new IERC20[](2);
        tokens[0] = usdc;
        tokens[1] = weth;
        uint256 refundUsdcBefore = usdc.balanceOf(REFUND_ADDR);
        uint256 refundWethBefore = weth.balanceOf(REFUND_ADDR);

        gateway.refundVault(params, tokens, new BridgeLandingParams[](0));

        assertEq(usdc.balanceOf(REFUND_ADDR) - refundUsdcBefore, 100e6);
        assertEq(weth.balanceOf(REFUND_ADDR) - refundWethBefore, 1e18);
    }

    function test_refundVault_success_eth() public {
        ReusableVaultParams memory params = _makeExpiredVaultParams(IERC20(address(0)));
        address vaultAddr = vaultFactory.getReusableVaultAddress(params);
        vm.deal(vaultAddr, 1 ether);

        IERC20[] memory tokens = new IERC20[](1);
        tokens[0] = IERC20(address(0));

        uint256 refundBefore = REFUND_ADDR.balance;
        gateway.refundVault(params, tokens, new BridgeLandingParams[](0));

        assertEq(REFUND_ADDR.balance, refundBefore + 1 ether);
    }

    function test_refundVault_notExpired_reverts() public {
        ReusableVaultParams memory params = _makeVaultParams(usdc);

        IERC20[] memory tokens = new IERC20[](1);
        tokens[0] = usdc;

        vm.expectRevert(IKiraPayGateway.VaultNotExpired.selector);
        gateway.refundVault(params, tokens, new BridgeLandingParams[](0));
    }

    function test_refundVault_emitsEvent() public {
        ReusableVaultParams memory params = _makeExpiredVaultParams(usdc);
        address vaultAddr = vaultFactory.getReusableVaultAddress(params);
        _depositToVault(params, usdc, 100e6);

        IERC20[] memory tokens = new IERC20[](1);
        tokens[0] = usdc;

        bytes32 vaultId = bytes32(uint256(uint160(vaultAddr)));
        vm.expectEmit(true, true, true, false);
        emit IKiraPayGateway.VaultLifecycleUpdated(
            vaultId, PaymentLifecycleStage.REFUNDED, bytes32(0), ACCOUNT_ID, false
        );
        gateway.refundVault(params, tokens, new BridgeLandingParams[](0));
    }

    function test_refundVault_calledByAnyone() public {
        ReusableVaultParams memory params = _makeExpiredVaultParams(usdc);
        _depositToVault(params, usdc, 100e6);

        IERC20[] memory tokens = new IERC20[](1);
        tokens[0] = usdc;
        uint256 refundBefore = usdc.balanceOf(REFUND_ADDR);

        // No access control on refundVault
        vm.prank(makeAddr("anyone"));
        gateway.refundVault(params, tokens, new BridgeLandingParams[](0));

        assertEq(usdc.balanceOf(REFUND_ADDR) - refundBefore, 100e6);
    }

    function test_refundVault_emptyVault_noRevert() public {
        ReusableVaultParams memory params = _makeExpiredVaultParams(usdc);

        IERC20[] memory tokens = new IERC20[](1);
        tokens[0] = usdc;

        // Empty vault: no tokens to sweep, should not revert
        gateway.refundVault(params, tokens, new BridgeLandingParams[](0));
    }

    /* ================ Fee tests ================ */

    function test_processVaultTransfer_sameChain_noSwap_baseFee() public {
        uint16 baseFeeBps = 50; // 0.5%
        vm.prank(OWNER);
        feeManager.setAccountFeeConfig(ACCOUNT_ID, baseFeeBps, 100);

        uint256 paidAmount = 1000e6;
        uint256 expectedFee = (paidAmount * baseFeeBps) / 10_000;
        uint256 expectedNet = paidAmount - expectedFee;

        ReusableVaultParams memory params = _makeVaultParams(usdc);
        _depositToVault(params, usdc, paidAmount);

        uint256 recipientBefore = usdc.balanceOf(RECIPIENT);
        uint256 collectorBefore = usdc.balanceOf(address(feeManager));

        vm.expectEmit(true, false, false, true);
        emit IKiraPayGateway.FeeCollected(address(usdc), expectedFee, 0);
        vm.prank(RELAYER);
        gateway.processVaultTransfer(
            params,
            ProcessVaultTransferParams({
                paymentToken: usdc,
                paidAmount: paidAmount,
                bridgeTokenOut: TokenAmount({token: IERC20(address(0)), amount: 0}),
                bridgeAmountIn: 0,
                relaySalt: bytes32(0),
                paymentTokenPrice: _emptyPriceData(),
                secondTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                overheadFee: 0,
                bridgeExtraData: "",
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );

        assertEq(usdc.balanceOf(RECIPIENT), recipientBefore + expectedNet);
        assertEq(usdc.balanceOf(address(feeManager)), collectorBefore + expectedFee);
    }

    function test_processVaultTransfer_sameChain_withSwap_routedFee() public {
        uint16 routedFeeBps = 100; // 1%
        vm.prank(OWNER);
        feeManager.setAccountFeeConfig(ACCOUNT_ID, 20, routedFeeBps);

        uint256 paidAmount = 3000e6;
        uint256 swapOut = 1e18;
        uint256 expectedFee = (swapOut * routedFeeBps) / 10_000;

        ReusableVaultParams memory params = _makeVaultParams(weth);
        _depositToVault(params, usdc, paidAmount);

        // amountIn for swap must equal availableAfterFee
        SwapRoute memory route = SwapRoute({
            router: address(mockRouter),
            data: abi.encodeCall(MockSwapRouter.swap, (address(usdc), paidAmount, address(weth), swapOut)),
            tokenIn: usdc,
            amountIn: paidAmount,
            tokenOut: weth,
            surplusRecipient: address(0)
        });

        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);
        PriceData memory wethPrice = _makePriceData(address(weth), ETH_PRICE);

        uint256 collectorBefore = weth.balanceOf(address(feeManager));

        vm.expectEmit(true, false, false, true);
        emit IKiraPayGateway.FeeCollected(address(weth), expectedFee, 0);
        vm.prank(RELAYER);
        gateway.processVaultTransfer(
            params,
            ProcessVaultTransferParams({
                paymentToken: usdc,
                paidAmount: paidAmount,
                bridgeTokenOut: TokenAmount({token: IERC20(address(0)), amount: 0}),
                bridgeAmountIn: 0,
                relaySalt: bytes32(0),
                paymentTokenPrice: usdcPrice,
                secondTokenPrice: wethPrice,
                swapRoute: route,
                overheadFee: 0,
                bridgeExtraData: "",
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );

        assertEq(weth.balanceOf(address(feeManager)), collectorBefore + expectedFee);
    }

    function test_processVaultTransfer_sameChain_noSwap_overheadFee_usesBaseBpsAndAddsToFee() public {
        // Same-chain no-swap is a direct delivery: isRouted is always false → baseBps applies.
        // totalFee = (baseBps * (paidAmount - overheadFee) / 10_000) + overheadFee, both to feeManager.
        uint16 baseBps = 30;
        uint16 routedBps = 50;
        vm.prank(OWNER);
        feeManager.setAccountFeeConfig(ACCOUNT_ID, baseBps, routedBps);

        uint256 paidAmount = 1000e6;
        uint256 overheadFee = 5e6;
        // baseBps always applies on same-chain no-swap regardless of overheadFee.
        uint256 bpsFee = ((paidAmount - overheadFee) * uint256(baseBps)) / 10_000; // 2.985e6
        uint256 totalFee = bpsFee + overheadFee; // 7.985e6

        ReusableVaultParams memory params = _makeVaultParams(usdc);
        _depositToVault(params, usdc, paidAmount);

        uint256 recipientBefore = usdc.balanceOf(RECIPIENT);
        uint256 collectorBefore = usdc.balanceOf(address(feeManager));

        vm.prank(RELAYER);
        gateway.processVaultTransfer(
            params,
            ProcessVaultTransferParams({
                paymentToken: usdc,
                paidAmount: paidAmount,
                bridgeTokenOut: TokenAmount({token: IERC20(address(0)), amount: 0}),
                bridgeAmountIn: 0,
                relaySalt: bytes32(0),
                paymentTokenPrice: _emptyPriceData(),
                secondTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                overheadFee: overheadFee,
                bridgeExtraData: "",
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );

        assertEq(usdc.balanceOf(RECIPIENT) - recipientBefore, paidAmount - totalFee, "recipient net");
        assertEq(usdc.balanceOf(address(feeManager)) - collectorBefore, totalFee, "feeManager total");
    }

    function test_processVaultTransfer_sameChain_withSwap_overheadFee_deductedFromSwapOutput() public {
        // Vault swap path: executor applies routedBps + overheadFee on the full swap output
        // (balanceAfter — vault model sweeps everything, no invoice cap).
        uint16 routedBps = 50; // 0.5%
        vm.prank(OWNER);
        feeManager.setAccountFeeConfig(ACCOUNT_ID, 20, routedBps);

        uint256 paidAmount = 3000e6; // USDC in
        uint256 swapOut = 1e18; // WETH out
        uint256 overheadFee = 5e15; // 0.005 WETH
        uint256 bpsFee = ((swapOut - overheadFee) * uint256(routedBps)) / 10_000; // 4.975e15
        uint256 totalFee = bpsFee + overheadFee; // 9.975e15

        ReusableVaultParams memory params = _makeVaultParams(weth);
        _depositToVault(params, usdc, paidAmount);

        SwapRoute memory route = SwapRoute({
            router: address(mockRouter),
            data: abi.encodeCall(MockSwapRouter.swap, (address(usdc), paidAmount, address(weth), swapOut)),
            tokenIn: usdc,
            amountIn: paidAmount,
            tokenOut: weth,
            surplusRecipient: address(0)
        });
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);
        PriceData memory wethPrice = _makePriceData(address(weth), ETH_PRICE);

        uint256 collectorBefore = weth.balanceOf(address(feeManager));
        uint256 recipientBefore = weth.balanceOf(RECIPIENT);

        vm.prank(RELAYER);
        gateway.processVaultTransfer(
            params,
            ProcessVaultTransferParams({
                paymentToken: usdc,
                paidAmount: paidAmount,
                bridgeTokenOut: TokenAmount({token: IERC20(address(0)), amount: 0}),
                bridgeAmountIn: 0,
                relaySalt: bytes32(0),
                paymentTokenPrice: usdcPrice,
                secondTokenPrice: wethPrice,
                swapRoute: route,
                overheadFee: overheadFee,
                bridgeExtraData: "",
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );

        assertEq(weth.balanceOf(address(feeManager)) - collectorBefore, totalFee, "feeManager total");
        assertEq(weth.balanceOf(RECIPIENT) - recipientBefore, swapOut - totalFee, "recipient net");
    }

    /* ================ Helpers ================ */

    /// @dev Isolated to avoid stack-too-deep: same-chain vault FF repay with swap.
    ///      Vault expects WETH; USDC sweept from vault, swapped USDC→WETH, repays FF.
    ///      surplusRecipient must be RECIPIENT (params.toAddress) because FF is present.
    function _processVaultSameChainFFWithSwap(
        ReusableVaultParams memory vaultParams,
        uint256 paidAmount,
        uint256 routerOut
    ) internal {
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);
        PriceData memory wethPrice = _makePriceData(address(weth), ETH_PRICE);
        SwapRoute memory route = SwapRoute({
            router: address(mockRouter),
            data: abi.encodeCall(MockSwapRouter.swap, (address(usdc), paidAmount, address(weth), routerOut)),
            tokenIn: usdc,
            amountIn: paidAmount,
            tokenOut: weth,
            surplusRecipient: RECIPIENT
        });
        vm.prank(RELAYER);
        gateway.processVaultTransfer(
            vaultParams,
            ProcessVaultTransferParams({
                paymentToken: usdc,
                paidAmount: paidAmount,
                bridgeTokenOut: TokenAmount({token: IERC20(address(0)), amount: 0}),
                bridgeAmountIn: 0,
                relaySalt: bytes32(0),
                paymentTokenPrice: usdcPrice,
                secondTokenPrice: wethPrice,
                swapRoute: route,
                overheadFee: 0,
                bridgeExtraData: "",
                attestation: _vaultAttestation(vaultParams, block.timestamp + 365 days)
            })
        );
    }

    function _assertVaultSwapTokenInMismatch(ReusableVaultParams memory params, uint256 paidAmount) internal {
        // tokenIn = weth (wrong, paymentToken = usdc)
        SwapRoute memory route = _makeSwapRoute(weth, paidAmount, weth, 1e18);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);
        PriceData memory wethPrice = _makePriceData(address(weth), ETH_PRICE);
        bytes memory attestation = _vaultAttestation(params, block.timestamp + 365 days);
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.TokenMismatch.selector);
        gateway.processVaultTransfer(
            params,
            ProcessVaultTransferParams({
                paymentToken: usdc,
                paidAmount: paidAmount,
                bridgeTokenOut: TokenAmount({token: IERC20(address(0)), amount: 0}),
                bridgeAmountIn: 0,
                relaySalt: bytes32(0),
                paymentTokenPrice: usdcPrice,
                secondTokenPrice: wethPrice,
                swapRoute: route,
                overheadFee: 0,
                bridgeExtraData: "",
                attestation: attestation
            })
        );
    }

    function _assertVaultSwapTokenOutMismatch(ReusableVaultParams memory params, uint256 paidAmount) internal {
        // tokenIn = usdc (correct), tokenOut = bridgeToken (wrong, params.toToken = weth)
        SwapRoute memory route = _makeSwapRoute(usdc, paidAmount, bridgeToken, 1e18);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);
        PriceData memory wethPrice = _makePriceData(address(weth), ETH_PRICE);
        bytes memory attestation = _vaultAttestation(params, block.timestamp + 365 days);
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.TokenMismatch.selector);
        gateway.processVaultTransfer(
            params,
            ProcessVaultTransferParams({
                paymentToken: usdc,
                paidAmount: paidAmount,
                bridgeTokenOut: TokenAmount({token: IERC20(address(0)), amount: 0}),
                bridgeAmountIn: 0,
                relaySalt: bytes32(0),
                paymentTokenPrice: usdcPrice,
                secondTokenPrice: wethPrice,
                swapRoute: route,
                overheadFee: 0,
                bridgeExtraData: "",
                attestation: attestation
            })
        );
    }

    /* ================ Fuzz ================ */

    function testFuzz_processVaultTransfer_sameChain_exactSweep(uint96 amount) public {
        vm.assume(amount > 0 && amount <= 100_000e6); // PAYER's funded USDC balance

        ReusableVaultParams memory params = _makeVaultParams(usdc);
        _depositToVault(params, usdc, amount);

        uint256 recipientBefore = usdc.balanceOf(RECIPIENT);

        vm.prank(RELAYER);
        gateway.processVaultTransfer(
            params,
            ProcessVaultTransferParams({
                paymentToken: usdc,
                paidAmount: amount,
                bridgeTokenOut: TokenAmount({token: IERC20(address(0)), amount: 0}),
                bridgeAmountIn: 0,
                relaySalt: bytes32(0),
                paymentTokenPrice: _emptyPriceData(),
                secondTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                overheadFee: 0,
                bridgeExtraData: "",
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );

        assertEq(usdc.balanceOf(RECIPIENT), recipientBefore + amount);
    }

    function test_processVaultTransfer_sameChain_withSwap_relayerGapFill() public {
        // Vault holds paidAmount; swapRoute.amountIn exceeds it.
        // The gateway pulls the gap from the relayer so the swap is fully funded.
        uint256 paidAmount = 1000e6; // USDC deposited by payer
        uint256 amountIn = 1200e6; // swap needs 200 USDC more than vault holds
        uint256 gap = amountIn - paidAmount;
        uint256 wethOut = 0.5e18;

        ReusableVaultParams memory params = _makeVaultParams(weth);
        _depositToVault(params, usdc, paidAmount);

        SwapRoute memory route = SwapRoute({
            router: address(mockRouter),
            data: abi.encodeCall(MockSwapRouter.swap, (address(usdc), amountIn, address(weth), wethOut)),
            tokenIn: usdc,
            amountIn: amountIn,
            tokenOut: weth,
            surplusRecipient: address(0)
        });

        uint256 relayerBefore = usdc.balanceOf(RELAYER);
        uint256 recipientBefore = weth.balanceOf(RECIPIENT);

        vm.prank(RELAYER);
        gateway.processVaultTransfer(
            params,
            ProcessVaultTransferParams({
                paymentToken: usdc,
                paidAmount: paidAmount,
                bridgeTokenOut: TokenAmount({token: IERC20(address(0)), amount: 0}),
                bridgeAmountIn: 0,
                relaySalt: bytes32(uint256(99)),
                paymentTokenPrice: _makePriceData(address(usdc), USDC_PRICE),
                secondTokenPrice: _makePriceData(address(weth), ETH_PRICE),
                swapRoute: route,
                overheadFee: 0,
                bridgeExtraData: "",
                attestation: _vaultAttestation(params, block.timestamp + 365 days)
            })
        );

        assertEq(relayerBefore - usdc.balanceOf(RELAYER), gap, "relayer fronted gap");
        assertEq(weth.balanceOf(RECIPIENT) - recipientBefore, wethOut, "recipient received weth");
    }
}
