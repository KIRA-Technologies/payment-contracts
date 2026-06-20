// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

import {IKiraPayGateway} from "../../src/interfaces/IKiraPayGateway.sol";
import {IKiraPayPricer} from "../../src/interfaces/IKiraPayPricer.sol";
import {FeeConfig, IProtocolFeeManager} from "../../src/interfaces/IProtocolFeeManager.sol";
import {
    Invoice,
    ReusableVaultParams,
    BridgeLandingParams,
    ProcessVaultTransferParams,
    ClaimInvoiceParams
} from "../../src/libraries/KiraPayTypes.sol";
import {TokenAmount} from "../../src/libraries/TokenUtils.sol";

import {BaseTest} from "../base/BaseTest.t.sol";
import {MockPricer} from "../base/MockContracts.sol";

/// @notice Tests for KiraPayGateway administrative functions.
contract GatewayAdminTest is BaseTest {
    /* ================ Relayer management ================ */

    function test_setRelayer_setTrue() public {
        address newRelayer = makeAddr("newRelayer");
        assertFalse(gateway.isRelayer(newRelayer));

        vm.prank(OWNER);
        vm.expectEmit(true, false, false, true);
        emit IKiraPayGateway.RelayerSet(newRelayer, true);
        gateway.setRelayer(newRelayer, true);

        assertTrue(gateway.isRelayer(newRelayer));
    }

    function test_setRelayer_setFalse() public {
        vm.prank(OWNER);
        gateway.setRelayer(RELAYER, false);
        assertFalse(gateway.isRelayer(RELAYER));
    }

    function test_setRelayer_InvalidRecipient_reverts() public {
        vm.prank(OWNER);
        vm.expectRevert(IKiraPayGateway.InvalidRecipient.selector);
        gateway.setRelayer(address(0), true);
    }

    function test_setRelayer_onlyOwner_reverts() public {
        vm.expectRevert();
        gateway.setRelayer(makeAddr("r"), true);
    }

    /* ================ Pricer management ================ */

    function test_setPricer_success() public {
        MockPricer newPricer = new MockPricer();
        vm.prank(OWNER);
        gateway.setPricer(IKiraPayPricer(address(newPricer)));
        assertEq(address(gateway.pricer()), address(newPricer));
    }

    function test_setPricer_InvalidRecipient_reverts() public {
        vm.prank(OWNER);
        vm.expectRevert(IKiraPayGateway.InvalidRecipient.selector);
        gateway.setPricer(IKiraPayPricer(address(0)));
    }

    function test_setPricer_onlyOwner_reverts() public {
        MockPricer newPricer = new MockPricer(); // deploy before expectRevert so create isn't intercepted
        vm.expectRevert();
        gateway.setPricer(IKiraPayPricer(address(newPricer)));
    }

    /* ================ Slippage management ================ */

    function test_setDefaultSlippageBps_success() public {
        vm.prank(OWNER);
        gateway.setDefaultSlippageBps(50);
        assertEq(gateway.defaultSlippageBps(), 50);
    }

    function test_setDefaultSlippageBps_zero() public {
        vm.prank(OWNER);
        gateway.setDefaultSlippageBps(0);
        assertEq(gateway.defaultSlippageBps(), 0);
    }

    function test_setDefaultSlippageBps_maxAllowed() public {
        vm.prank(OWNER);
        gateway.setDefaultSlippageBps(10_000);
        assertEq(gateway.defaultSlippageBps(), 10_000);
    }

    function test_setDefaultSlippageBps_tooHigh_reverts() public {
        vm.prank(OWNER);
        vm.expectRevert(IKiraPayGateway.SlippageTooHigh.selector);
        gateway.setDefaultSlippageBps(10_001);
    }

    function test_setDefaultSlippageBps_onlyOwner_reverts() public {
        vm.expectRevert();
        gateway.setDefaultSlippageBps(50);
    }

    /* ================ Guardian management ================ */

    function test_setGuardian_success() public {
        vm.prank(OWNER);
        vm.expectEmit(true, true, false, false);
        emit IKiraPayGateway.GuardianSet(address(0), GUARDIAN);
        gateway.setGuardian(GUARDIAN);
        assertEq(gateway.guardian(), GUARDIAN);
    }

    function test_setGuardian_canSetToZero() public {
        vm.startPrank(OWNER);
        gateway.setGuardian(GUARDIAN);
        gateway.setGuardian(address(0));
        vm.stopPrank();
        assertEq(gateway.guardian(), address(0));
    }

    function test_setGuardian_onlyOwner_reverts() public {
        vm.expectRevert();
        gateway.setGuardian(GUARDIAN);
    }

    /* ================ Pause / Unpause ================ */

    function test_pause_byOwner() public {
        assertFalse(gateway.paused());
        vm.prank(OWNER);
        vm.expectEmit(true, false, false, false);
        emit IKiraPayGateway.GatewayPaused(OWNER);
        gateway.pause();
        assertTrue(gateway.paused());
    }

    function test_pause_byGuardian() public {
        vm.prank(OWNER);
        gateway.setGuardian(GUARDIAN);

        vm.prank(GUARDIAN);
        vm.expectEmit(true, false, false, false);
        emit IKiraPayGateway.GatewayPaused(GUARDIAN);
        gateway.pause();
        assertTrue(gateway.paused());
    }

    function test_pause_byRelayer_reverts() public {
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.NotOwnerOrGuardian.selector);
        gateway.pause();
    }

    function test_pause_byRandom_reverts() public {
        vm.prank(makeAddr("random"));
        vm.expectRevert(IKiraPayGateway.NotOwnerOrGuardian.selector);
        gateway.pause();
    }

    function test_unpause_byOwner() public {
        vm.startPrank(OWNER);
        gateway.pause();
        assertTrue(gateway.paused());

        vm.expectEmit(true, false, false, false);
        emit IKiraPayGateway.GatewayUnpaused(OWNER);
        gateway.unpause();
        vm.stopPrank();

        assertFalse(gateway.paused());
    }

    function test_unpause_byGuardian_reverts() public {
        vm.prank(OWNER);
        gateway.setGuardian(GUARDIAN);

        vm.prank(GUARDIAN);
        gateway.pause();

        // Guardian cannot unpause
        vm.prank(GUARDIAN);
        vm.expectRevert();
        gateway.unpause();
    }

    function test_unpause_whenNotPaused_succeeds() public {
        assertFalse(gateway.paused());

        vm.prank(OWNER);
        vm.expectEmit(true, false, false, false);
        emit IKiraPayGateway.GatewayUnpaused(OWNER);
        gateway.unpause();

        assertFalse(gateway.paused());
    }

    /* ================ whenNotPaused gate ================ */

    function test_paused_processInvoice_reverts() public {
        vm.prank(OWNER);
        gateway.pause();

        Invoice memory invoice = _makeInvoice(usdc, 100e6);
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.ContractPaused.selector);
        gateway.processInvoice(
            invoice, _defaultProcessInvoiceParams(usdc, _invoiceAttestation(invoice, block.timestamp + 365 days))
        );
    }

    function test_paused_fastFinishInvoice_reverts() public {
        vm.prank(OWNER);
        gateway.pause();

        Invoice memory invoice = _makeInvoice(usdc, 100e6);
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.ContractPaused.selector);
        gateway.fastFinishInvoice(invoice, _invoiceAttestation(invoice, block.timestamp + 365 days), 0);
    }

    function test_paused_claimInvoice_reverts() public {
        vm.prank(OWNER);
        gateway.pause();

        Invoice memory invoice = _makeInvoice(usdc, 100e6);
        TokenAmount memory emptyTa = TokenAmount({token: IERC20(address(0)), amount: 0});
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.ContractPaused.selector);
        gateway.claimInvoice(
            invoice,
            ClaimInvoiceParams({
                bridgeTokenOut: emptyTa,
                bridgeTokenOutPrice: _emptyPriceData(),
                toTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                overheadFee: 0,
                attestation: _invoiceAttestation(invoice, block.timestamp + 365 days)
            })
        );
    }

    function test_paused_refundInvoice_stillWorks() public {
        // Create an expired invoice with deposit
        uint256 refundAmount = 100e6;
        Invoice memory invoice = _makeExpiredInvoice(usdc, 100e6);
        address vaultAddr = _depositToInvoice(invoice, usdc, refundAmount);

        vm.prank(OWNER);
        gateway.pause();

        // refundInvoice should work even when paused
        uint256 refundBefore = usdc.balanceOf(REFUND_ADDR);
        gateway.refundInvoice(invoice, usdc);
        uint256 refundAfter = usdc.balanceOf(REFUND_ADDR);
        assertEq(refundAfter - refundBefore, refundAmount);
        assertEq(usdc.balanceOf(vaultAddr), 0);
    }

    function test_paused_processVaultTransfer_reverts() public {
        vm.prank(OWNER);
        gateway.pause();

        ReusableVaultParams memory params = _makeVaultParams(usdc);
        TokenAmount memory emptyTa = TokenAmount({token: IERC20(address(0)), amount: 0});
        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.ContractPaused.selector);
        gateway.processVaultTransfer(
            params,
            ProcessVaultTransferParams({
                paymentToken: usdc,
                paidAmount: 100e6,
                bridgeTokenOut: emptyTa,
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

    function test_paused_refundVault_stillWorks() public {
        ReusableVaultParams memory params = _makeExpiredVaultParams(usdc);
        _depositToVault(params, usdc, 100e6);

        vm.prank(OWNER);
        gateway.pause();

        IERC20[] memory tokens = new IERC20[](1);
        tokens[0] = usdc;

        uint256 refundBefore = usdc.balanceOf(REFUND_ADDR);
        gateway.refundVault(params, tokens, new BridgeLandingParams[](0));
        assertGt(usdc.balanceOf(REFUND_ADDR), refundBefore);
    }

    /* ================ Fee configuration ================ */

    function test_setCollector_success() public {
        address newCollector = makeAddr("newCollector");
        vm.prank(OWNER);
        vm.expectEmit(true, false, false, false);
        emit IProtocolFeeManager.CollectorUpdated(newCollector);
        feeManager.setCollector(newCollector);
        assertEq(feeManager.collector(), newCollector);
    }

    function test_setCollector_toZero_disablesFees() public {
        vm.prank(OWNER);
        feeManager.setCollector(address(0));
        assertEq(feeManager.collector(), address(0));
    }

    function test_setCollector_onlyOwner_reverts() public {
        vm.expectRevert();
        feeManager.setCollector(makeAddr("x"));
    }

    function test_setAccountFeeConfig_success() public {
        bytes32 merchantAccountId = bytes32(uint256(uint160(makeAddr("merchant"))));
        vm.prank(OWNER);
        vm.expectEmit(true, false, false, true);
        emit IProtocolFeeManager.AccountFeeConfigSet(merchantAccountId, 30, 50);
        feeManager.setAccountFeeConfig(merchantAccountId, 30, 50);

        FeeConfig memory stored = feeManager.getAccountFeeConfig(merchantAccountId);
        assertEq(stored.baseFeeBps, 30);
        assertEq(stored.routedFeeBps, 50);
    }

    function test_setAccountFeeConfig_maxBps() public {
        bytes32 merchantAccountId = bytes32(uint256(uint160(makeAddr("merchant"))));
        vm.prank(OWNER);
        feeManager.setAccountFeeConfig(merchantAccountId, 1000, 1000);
        assertEq(feeManager.getAccountFeeConfig(merchantAccountId).baseFeeBps, 1000);
    }

    function test_setAccountFeeConfig_baseFeeTooHigh_reverts() public {
        vm.prank(OWNER);
        vm.expectRevert(IProtocolFeeManager.FeeTooHigh.selector);
        feeManager.setAccountFeeConfig(bytes32(uint256(uint160(makeAddr("merchant")))), 1001, 50);
    }

    function test_setAccountFeeConfig_routedFeeTooHigh_reverts() public {
        vm.prank(OWNER);
        vm.expectRevert(IProtocolFeeManager.FeeTooHigh.selector);
        feeManager.setAccountFeeConfig(bytes32(uint256(uint160(makeAddr("merchant")))), 30, 1001);
    }

    function test_setAccountFeeConfig_onlyOwner_reverts() public {
        vm.expectRevert();
        feeManager.setAccountFeeConfig(bytes32(uint256(uint160(makeAddr("merchant")))), 10, 20);
    }

    function test_collectFees_sweepsAccruedBalance() public {
        _deal(usdc, address(feeManager), 100e6);
        _deal(weth, address(feeManager), 2e18);

        IERC20[] memory tokens = new IERC20[](2);
        tokens[0] = usdc;
        tokens[1] = weth;

        uint256 usdcBefore = usdc.balanceOf(FEE_COLLECTOR);
        uint256 wethBefore = weth.balanceOf(FEE_COLLECTOR);

        vm.prank(FEE_COLLECTOR);
        feeManager.collectFees(tokens);

        assertEq(usdc.balanceOf(FEE_COLLECTOR), usdcBefore + 100e6);
        assertEq(weth.balanceOf(FEE_COLLECTOR), wethBefore + 2e18);
        assertEq(usdc.balanceOf(address(feeManager)), 0);
        assertEq(weth.balanceOf(address(feeManager)), 0);
    }

    function test_collectFees_onlyCollector_reverts() public {
        IERC20[] memory tokens = new IERC20[](1);
        tokens[0] = usdc;

        vm.prank(RELAYER);
        vm.expectRevert(IProtocolFeeManager.NotCollector.selector);
        feeManager.collectFees(tokens);
    }

    /* ================ onlyRelayer gate ================ */

    function test_processInvoice_notRelayer_reverts() public {
        Invoice memory invoice = _makeInvoice(usdc, 100e6);
        vm.prank(makeAddr("notRelayer"));
        vm.expectRevert(IKiraPayGateway.NotRelayer.selector);
        gateway.processInvoice(
            invoice, _defaultProcessInvoiceParams(usdc, _invoiceAttestation(invoice, block.timestamp + 365 days))
        );
    }

    function test_fastFinishInvoice_notRelayer_reverts() public {
        Invoice memory invoice = _makeInvoice(usdc, 100e6);
        vm.prank(makeAddr("notRelayer"));
        vm.expectRevert(IKiraPayGateway.NotRelayer.selector);
        gateway.fastFinishInvoice(invoice, _invoiceAttestation(invoice, block.timestamp + 365 days), 0);
    }

    function test_processVaultTransfer_notRelayer_reverts() public {
        ReusableVaultParams memory params = _makeVaultParams(usdc);
        TokenAmount memory emptyTa = TokenAmount({token: IERC20(address(0)), amount: 0});
        vm.prank(makeAddr("notRelayer"));
        vm.expectRevert(IKiraPayGateway.NotRelayer.selector);
        gateway.processVaultTransfer(
            params,
            ProcessVaultTransferParams({
                paymentToken: usdc,
                paidAmount: 100e6,
                bridgeTokenOut: emptyTa,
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

    /* ================ isInvoiceExpired / isVaultExpired view ================ */

    function test_isInvoiceExpired_active() public view {
        Invoice memory invoice = _makeInvoice(usdc, 100e6);
        assertFalse(gateway.isInvoiceExpired(invoice));
    }

    function test_isInvoiceExpired_zeroExpiresAt() public view {
        Invoice memory invoice = _makeExpiredInvoice(usdc, 100e6);
        assertTrue(gateway.isInvoiceExpired(invoice));
    }

    function test_isInvoiceExpired_afterTimestamp() public {
        Invoice memory invoice = _makeInvoice(usdc, 100e6);
        vm.warp(invoice.expiresAt);
        assertTrue(gateway.isInvoiceExpired(invoice));
    }

    function test_isVaultExpired_active() public view {
        ReusableVaultParams memory params = _makeVaultParams(usdc);
        assertFalse(gateway.isVaultExpired(params));
    }

    function test_isVaultExpired_zeroExpiresAt() public view {
        ReusableVaultParams memory params = _makeExpiredVaultParams(usdc);
        assertTrue(gateway.isVaultExpired(params));
    }
}
