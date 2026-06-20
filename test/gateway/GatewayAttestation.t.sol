// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

import {IKiraPayGateway} from "../../src/interfaces/IKiraPayGateway.sol";
import {IKiraSwapExecutor} from "../../src/interfaces/IKiraSwapExecutor.sol";
import {IKiraInvoiceFactory} from "../../src/interfaces/IKiraInvoiceFactory.sol";
import {IKiraReusableVaultFactory} from "../../src/interfaces/IKiraReusableVaultFactory.sol";
import {IKiraBridger} from "../../src/interfaces/IKiraBridger.sol";
import {IKiraAccountRegistry} from "../../src/interfaces/IKiraAccountRegistry.sol";
import {IKiraPayPricer} from "../../src/interfaces/IKiraPayPricer.sol";
import {
    Invoice,
    ReusableVaultParams,
    ProcessVaultTransferParams,
    ProcessInvoiceParams,
    ClaimInvoiceParams,
    ClaimVaultTransferParams,
    FastFinishVaultTransferParams,
    BridgeLandingParams
} from "../../src/libraries/KiraPayTypes.sol";
import {TokenAmount} from "../../src/libraries/TokenUtils.sol";
import {PriceData} from "../../src/interfaces/IKiraPayPricer.sol";
import {KiraPayGateway} from "../../src/core/KiraPayGateway.sol";

import {BaseTest} from "../base/BaseTest.t.sol";

/// @notice Tests for KiraPayGateway attestation validation, view getters, and setAttestationSigner.
///         Each test targets a concrete bug class: a silent change to validation logic would break
///         the relevant test.
contract GatewayAttestationTest is BaseTest {
    /* ================ setAttestationSigner ================ */

    function test_setAttestationSigner_success() public {
        address newSigner = makeAddr("newSigner");
        address oldSigner = gateway.attestationSigner();

        vm.prank(OWNER);
        vm.expectEmit(true, true, false, false);
        emit IKiraPayGateway.AttestationSignerUpdated(oldSigner, newSigner);
        gateway.setAttestationSigner(newSigner);

        assertEq(gateway.attestationSigner(), newSigner);
    }

    function test_setAttestationSigner_zeroAddress_reverts() public {
        vm.prank(OWNER);
        vm.expectRevert(IKiraPayGateway.ZeroAttestationSigner.selector);
        gateway.setAttestationSigner(address(0));
    }

    function test_setAttestationSigner_onlyOwner_reverts() public {
        vm.prank(RELAYER);
        vm.expectRevert();
        gateway.setAttestationSigner(makeAddr("signer"));
    }

    // Changing the signer must immediately invalidate all previously issued signatures.
    // A bug where the old signer address is cached or not checked after rotation would pass
    // an old attestation. This test would catch it.
    function test_setAttestationSigner_invalidatesOldAttestation() public {
        Invoice memory invoice = _makeInvoice(usdc, 100e6);
        _depositToInvoice(invoice, usdc, 100e6);

        bytes memory oldAttestation = _invoiceAttestation(invoice, block.timestamp + 365 days);

        vm.prank(OWNER);
        gateway.setAttestationSigner(makeAddr("newSigner"));

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.InvalidAttestation.selector);
        gateway.processInvoice(invoice, _defaultProcessInvoiceParams(usdc, oldAttestation));
    }

    /* ================ Attestation expiry ================ */

    // Confirms the gateway rejects any attestation whose validBefore is in the past,
    // preventing replay of expired authorizations.
    function test_processInvoice_attestationExpired_reverts() public {
        Invoice memory invoice = _makeInvoice(usdc, 100e6);
        _depositToInvoice(invoice, usdc, 100e6);

        uint256 validBefore = block.timestamp - 1;
        bytes32 digest = _invoiceAttestationDigest(invoice, validBefore);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(ATTESTATION_SIGNER_PK, digest);
        bytes memory expiredAttestation = abi.encode(validBefore, type(uint256).max, abi.encodePacked(r, s, v));

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.AttestationExpired.selector);
        gateway.processInvoice(invoice, _defaultProcessInvoiceParams(usdc, expiredAttestation));
    }

    // Same expiry check through the vault path, which uses a separate code path in _validateVaultAttestation.
    function test_processVaultTransfer_attestationExpired_reverts() public {
        ReusableVaultParams memory params = _makeVaultParams(usdc);
        _depositToVault(params, usdc, 100e6);

        uint256 validBefore = block.timestamp - 1;
        bytes32 digest = _vaultAttestationDigest(params, validBefore);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(ATTESTATION_SIGNER_PK, digest);
        bytes memory expiredAttestation = abi.encode(validBefore, type(uint256).max, abi.encodePacked(r, s, v));

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.AttestationExpired.selector);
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
                attestation: expiredAttestation
            })
        );
    }

    // Confirms expiry at exactly validBefore == block.timestamp is accepted (boundary: <=).
    function test_processInvoice_attestationAtBoundary_accepted() public {
        Invoice memory invoice = _makeInvoice(usdc, 100e6);
        _depositToInvoice(invoice, usdc, 100e6);

        uint256 validBefore = block.timestamp; // exactly at boundary
        bytes32 digest = _invoiceAttestationDigest(invoice, validBefore);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(ATTESTATION_SIGNER_PK, digest);
        bytes memory boundaryAttestation = abi.encode(validBefore, type(uint256).max, abi.encodePacked(r, s, v));

        vm.prank(RELAYER);
        gateway.processInvoice(invoice, _defaultProcessInvoiceParams(usdc, boundaryAttestation));

        assertEq(usdc.balanceOf(RECIPIENT), 100e6);
    }

    /* ================ Wrong signer ================ */

    // A relayer cannot fabricate an attestation using an arbitrary key.
    // Detects bugs where the recovered address is not compared, or compared to the wrong value.
    function test_processInvoice_wrongSigner_reverts() public {
        Invoice memory invoice = _makeInvoice(usdc, 100e6);
        _depositToInvoice(invoice, usdc, 100e6);

        uint256 wrongPk = 0xBADBADBADBAD;
        uint256 validBefore = block.timestamp + 365 days;
        bytes32 digest = _invoiceAttestationDigest(invoice, validBefore);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(wrongPk, digest);
        bytes memory wrongAttestation = abi.encode(validBefore, type(uint256).max, abi.encodePacked(r, s, v));

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.InvalidAttestation.selector);
        gateway.processInvoice(invoice, _defaultProcessInvoiceParams(usdc, wrongAttestation));
    }

    function test_processVaultTransfer_wrongSigner_reverts() public {
        ReusableVaultParams memory params = _makeVaultParams(usdc);
        _depositToVault(params, usdc, 100e6);

        uint256 wrongPk = 0xBADBADBADBAD;
        uint256 validBefore = block.timestamp + 365 days;
        bytes32 digest = _vaultAttestationDigest(params, validBefore);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(wrongPk, digest);
        bytes memory wrongAttestation = abi.encode(validBefore, type(uint256).max, abi.encodePacked(r, s, v));

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.InvalidAttestation.selector);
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
                attestation: wrongAttestation
            })
        );
    }

    function test_fastFinishInvoice_wrongSigner_reverts() public {
        Invoice memory invoice = _makeInvoice(usdc, 100e6);

        uint256 wrongPk = 0xBADBADBADBAD;
        uint256 validBefore = block.timestamp + 365 days;
        bytes32 digest = _invoiceAttestationDigest(invoice, validBefore);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(wrongPk, digest);
        bytes memory wrongAttestation = abi.encode(validBefore, type(uint256).max, abi.encodePacked(r, s, v));

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.InvalidAttestation.selector);
        gateway.fastFinishInvoice(invoice, wrongAttestation, 0);
    }

    function test_claimInvoice_wrongSigner_reverts() public {
        Invoice memory invoice = _makeInvoice(usdc, 100e6);
        address vaultAddr = invoiceFactory.getInvoiceAddress(invoice);
        _deal(usdc, vaultAddr, 100e6);

        uint256 wrongPk = 0xBADBADBADBAD;
        uint256 validBefore = block.timestamp + 365 days;
        bytes32 digest = _invoiceAttestationDigest(invoice, validBefore);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(wrongPk, digest);
        bytes memory wrongAttestation = abi.encode(validBefore, type(uint256).max, abi.encodePacked(r, s, v));

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.InvalidAttestation.selector);
        gateway.claimInvoice(
            invoice,
            ClaimInvoiceParams({
                bridgeTokenOut: TokenAmount({token: usdc, amount: 100e6}),
                bridgeTokenOutPrice: _emptyPriceData(),
                toTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                overheadFee: 0,
                attestation: wrongAttestation
            })
        );
    }

    /* ================ Sig length enforcement ================ */

    // OZ ECDSA.recover reverts on wrong-length sigs. Ensure the gateway's explicit
    // sig.length == 65 check fires first and produces a predictable error.
    function test_processInvoice_shortSig_reverts() public {
        Invoice memory invoice = _makeInvoice(usdc, 100e6);
        _depositToInvoice(invoice, usdc, 100e6);

        bytes memory shortSig = new bytes(64); // one byte short
        bytes memory badAttestation = abi.encode(block.timestamp + 365 days, type(uint256).max, shortSig);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.InvalidAttestation.selector);
        gateway.processInvoice(invoice, _defaultProcessInvoiceParams(usdc, badAttestation));
    }

    function test_processInvoice_longSig_reverts() public {
        Invoice memory invoice = _makeInvoice(usdc, 100e6);
        _depositToInvoice(invoice, usdc, 100e6);

        bytes memory longSig = new bytes(66); // one byte too long
        bytes memory badAttestation = abi.encode(block.timestamp + 365 days, type(uint256).max, longSig);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.InvalidAttestation.selector);
        gateway.processInvoice(invoice, _defaultProcessInvoiceParams(usdc, badAttestation));
    }

    function test_processVaultTransfer_shortSig_reverts() public {
        ReusableVaultParams memory params = _makeVaultParams(usdc);
        _depositToVault(params, usdc, 100e6);

        bytes memory shortSig = new bytes(64);
        bytes memory badAttestation = abi.encode(block.timestamp + 365 days, type(uint256).max, shortSig);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.InvalidAttestation.selector);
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
                attestation: badAttestation
            })
        );
    }

    /* ================ Tampered entity hash ================ */

    // Attestation signed for invoice A must not be accepted for invoice B.
    // Detects missing invoice hash binding in the digest computation.
    function test_processInvoice_attestationForDifferentInvoice_reverts() public {
        Invoice memory invoice = _makeInvoice(usdc, 100e6);
        _depositToInvoice(invoice, usdc, 100e6);

        Invoice memory otherInvoice = _makeInvoice(usdc, 200e6); // different amount
        bytes memory wrongAttestation = _invoiceAttestation(otherInvoice, block.timestamp + 365 days);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.InvalidAttestation.selector);
        gateway.processInvoice(invoice, _defaultProcessInvoiceParams(usdc, wrongAttestation));
    }

    // Attestation signed for vault params A must not be accepted for vault params B.
    function test_processVaultTransfer_attestationForDifferentVault_reverts() public {
        ReusableVaultParams memory params = _makeVaultParams(usdc);
        _depositToVault(params, usdc, 100e6);

        ReusableVaultParams memory otherParams = _makeVaultParams(weth);
        bytes memory wrongAttestation = _vaultAttestation(otherParams, block.timestamp + 365 days);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.InvalidAttestation.selector);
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
                attestation: wrongAttestation
            })
        );
    }

    // An invoice-path attestation must not be accepted on a vault path and vice-versa.
    // Both use the same signature scheme but different typeHashes — a missing typeHash
    // binding would let one substitute for the other.
    function test_processVaultTransfer_invoiceAttestationCrossType_reverts() public {
        ReusableVaultParams memory params = _makeVaultParams(usdc);
        _depositToVault(params, usdc, 100e6);

        // Build an invoice whose abi.encode(invoice) hash would match abi.encode(params)
        // — not possible in practice, but we can at least verify using a plausible invoice attestation.
        Invoice memory invoice = _makeInvoice(usdc, 100e6);
        bytes memory invoiceAttestation = _invoiceAttestation(invoice, block.timestamp + 365 days);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.InvalidAttestation.selector);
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
                attestation: invoiceAttestation
            })
        );
    }

    /* ================ Inactive accountId ================ */

    // AccountNotActive must be thrown when the invoice's accountId is not registered.
    // This ensures unregistered merchants cannot be paid through the gateway.
    function test_processInvoice_unregisteredAccountId_reverts() public {
        bytes32 unknownAccountId = bytes32(uint256(99999));

        Invoice memory invoice = Invoice({
            toChainId: block.chainid,
            accountId: unknownAccountId,
            recipientAddress: RECIPIENT,
            toToken: usdc,
            toAmount: 100e6,
            refundAddress: REFUND_ADDR,
            nonce: 1,
            expiresAt: block.timestamp + 1 hours,
            finalCallData: ""
        });
        _depositToInvoice(invoice, usdc, 100e6);

        // Build a valid attestation for this invoice (correct signer, not expired)
        uint256 validBefore = block.timestamp + 365 days;
        bytes32 digest = _invoiceAttestationDigest(invoice, validBefore);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(ATTESTATION_SIGNER_PK, digest);
        bytes memory attestation = abi.encode(validBefore, type(uint256).max, abi.encodePacked(r, s, v));

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.AccountNotActive.selector);
        gateway.processInvoice(invoice, _defaultProcessInvoiceParams(usdc, attestation));
    }

    function test_processVaultTransfer_unregisteredAccountId_reverts() public {
        bytes32 unknownAccountId = bytes32(uint256(99999));

        ReusableVaultParams memory params = ReusableVaultParams({
            toChainId: block.chainid,
            accountId: unknownAccountId,
            toToken: usdc,
            toAddress: RECIPIENT,
            refundAddress: REFUND_ADDR,
            finalCallData: "",
            expiresAt: block.timestamp + 1 hours
        });
        _depositToVault(params, usdc, 100e6);

        uint256 validBefore = block.timestamp + 365 days;
        bytes32 digest = _vaultAttestationDigest(params, validBefore);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(ATTESTATION_SIGNER_PK, digest);
        bytes memory attestation = abi.encode(validBefore, type(uint256).max, abi.encodePacked(r, s, v));

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.AccountNotActive.selector);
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
                attestation: attestation
            })
        );
    }

    /* ================ View getters — immutables ================ */

    // These are never called in the current suite. They exist to prevent the contract
    // from silently wiring up the wrong infrastructure contract on deployment.

    function test_executor_returnsCorrectAddress() public view {
        assertEq(address(gateway.executor()), address(executor));
    }

    function test_invoiceFactory_returnsCorrectAddress() public view {
        assertEq(address(gateway.invoiceFactory()), address(invoiceFactory));
    }

    function test_vaultFactory_returnsCorrectAddress() public view {
        assertEq(address(gateway.vaultFactory()), address(vaultFactory));
    }

    function test_kiraBridger_returnsCorrectAddress() public view {
        assertEq(address(gateway.kiraBridger()), address(kiraBridger));
    }

    function test_protocolFeeManager_returnsCorrectAddress() public view {
        assertEq(address(gateway.protocolFeeManager()), address(feeManager));
    }

    function test_accountRegistry_returnsCorrectAddress() public view {
        assertEq(address(gateway.accountRegistry()), address(accountRegistry));
    }

    /* ================ Attestation digest getters ================ */

    // The on-chain digest getter must produce the exact same value as the off-chain
    // helper. If these diverge, off-chain signers produce signatures the gateway rejects.
    function test_getInvoiceAttestationDigest_matchesLocalComputation() public view {
        Invoice memory invoice = _makeInvoice(usdc, 100e6);
        uint256 validBefore = block.timestamp + 365 days;

        bytes32 onChain = gateway.getInvoiceAttestationDigest(invoice, validBefore, type(uint256).max);
        bytes32 local = _invoiceAttestationDigest(invoice, validBefore);

        assertEq(onChain, local, "On-chain and local digest diverged");
    }

    function test_getVaultAttestationDigest_matchesLocalComputation() public view {
        ReusableVaultParams memory params = _makeVaultParams(usdc);
        uint256 validBefore = block.timestamp + 365 days;

        bytes32 onChain = gateway.getVaultAttestationDigest(params, validBefore, type(uint256).max);
        bytes32 local = _vaultAttestationDigest(params, validBefore);

        assertEq(onChain, local, "On-chain and local digest diverged");
    }

    // A signature produced from getInvoiceAttestationDigest must be accepted by processInvoice.
    // This is the round-trip test: proves the getter is actually usable for off-chain signing.
    function test_getInvoiceAttestationDigest_producesUsableAttestation() public {
        Invoice memory invoice = _makeInvoice(usdc, 100e6);
        _depositToInvoice(invoice, usdc, 100e6);

        uint256 validBefore = block.timestamp + 365 days;
        bytes32 digest = gateway.getInvoiceAttestationDigest(invoice, validBefore, type(uint256).max);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(ATTESTATION_SIGNER_PK, digest);
        bytes memory attestation = abi.encode(validBefore, type(uint256).max, abi.encodePacked(r, s, v));

        vm.prank(RELAYER);
        gateway.processInvoice(invoice, _defaultProcessInvoiceParams(usdc, attestation));

        assertEq(usdc.balanceOf(RECIPIENT), 100e6);
    }

    // A signature produced from getVaultAttestationDigest must be accepted by processVaultTransfer.
    function test_getVaultAttestationDigest_producesUsableAttestation() public {
        ReusableVaultParams memory params = _makeVaultParams(usdc);
        _depositToVault(params, usdc, 100e6);

        uint256 validBefore = block.timestamp + 365 days;
        bytes32 digest = gateway.getVaultAttestationDigest(params, validBefore, type(uint256).max);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(ATTESTATION_SIGNER_PK, digest);
        bytes memory attestation = abi.encode(validBefore, type(uint256).max, abi.encodePacked(r, s, v));

        uint256 recipientBefore = usdc.balanceOf(RECIPIENT);

        vm.prank(RELAYER);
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
                attestation: attestation
            })
        );

        assertEq(usdc.balanceOf(RECIPIENT), recipientBefore + 100e6);
    }

    // Distinct invoices must produce distinct digests — prevents a valid sig for one invoice
    // from accidentally matching another.
    function test_getInvoiceAttestationDigest_distinctInvoices_distinctDigests() public view {
        uint256 validBefore = block.timestamp + 365 days;

        bytes32 d1 = gateway.getInvoiceAttestationDigest(_makeInvoice(usdc, 100e6), validBefore, type(uint256).max);
        bytes32 d2 = gateway.getInvoiceAttestationDigest(_makeInvoice(usdc, 200e6), validBefore, type(uint256).max);
        bytes32 d3 = gateway.getInvoiceAttestationDigest(_makeInvoice(weth, 100e6), validBefore, type(uint256).max);

        assertNotEq(d1, d2);
        assertNotEq(d1, d3);
        assertNotEq(d2, d3);
    }

    // Same validBefore sensitivity: changing validBefore changes the digest.
    // Prevents an attacker from reusing a sig with an extended validBefore.
    function test_getInvoiceAttestationDigest_differentValidBefore_differentDigest() public view {
        Invoice memory invoice = _makeInvoice(usdc, 100e6);

        bytes32 d1 = gateway.getInvoiceAttestationDigest(invoice, block.timestamp + 1 hours, type(uint256).max);
        bytes32 d2 = gateway.getInvoiceAttestationDigest(invoice, block.timestamp + 2 hours, type(uint256).max);

        assertNotEq(d1, d2);
    }

    /* ================ maxOverheadFee attestation bound ================ */

    // The signer commits to a maxOverheadFee in the attestation. A relayer that supplies
    // overheadFee > maxOverheadFee must be rejected at every settlement entry point,
    // regardless of how small the gap is (off-by-one check).

    function test_processInvoice_overheadExceedsAttestedMax_reverts() public {
        Invoice memory invoice = _makeInvoice(usdc, 100e6);
        _depositToInvoice(invoice, usdc, 100e6);

        uint256 maxOverheadFee = 5e6;
        bytes memory attestation = _invoiceAttestation(invoice, block.timestamp + 365 days, maxOverheadFee);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.FeeTooHigh.selector);
        gateway.processInvoice(
            invoice,
            ProcessInvoiceParams({
                paymentToken: usdc,
                bridgeTokenOut: TokenAmount({token: IERC20(address(0)), amount: 0}),
                bridgeAmountIn: 0,
                paymentTokenPrice: _emptyPriceData(),
                secondTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                overheadFee: maxOverheadFee + 1,
                bridgeExtraData: "",
                attestation: attestation
            })
        );
    }

    // overheadFee == maxOverheadFee must be accepted (bound is inclusive).
    function test_processInvoice_overheadAtAttestedMax_accepted() public {
        uint256 toAmount = 100e6;
        Invoice memory invoice = _makeInvoice(usdc, toAmount);
        _depositToInvoice(invoice, usdc, toAmount);

        uint256 maxOverheadFee = 5e6;
        bytes memory attestation = _invoiceAttestation(invoice, block.timestamp + 365 days, maxOverheadFee);

        vm.prank(RELAYER);
        gateway.processInvoice(
            invoice,
            ProcessInvoiceParams({
                paymentToken: usdc,
                bridgeTokenOut: TokenAmount({token: IERC20(address(0)), amount: 0}),
                bridgeAmountIn: 0,
                paymentTokenPrice: _emptyPriceData(),
                secondTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                overheadFee: maxOverheadFee,
                bridgeExtraData: "",
                attestation: attestation
            })
        );

        assertEq(usdc.balanceOf(RECIPIENT), toAmount - maxOverheadFee);
    }

    function test_fastFinishInvoice_overheadExceedsAttestedMax_reverts() public {
        Invoice memory invoice = _makeInvoice(usdc, 100e6);

        uint256 maxOverheadFee = 3e6;
        bytes memory attestation = _invoiceAttestation(invoice, block.timestamp + 365 days, maxOverheadFee);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.FeeTooHigh.selector);
        gateway.fastFinishInvoice(invoice, attestation, maxOverheadFee + 1);
    }

    function test_claimInvoice_overheadExceedsAttestedMax_reverts() public {
        uint256 toAmount = 100e6;
        Invoice memory invoice = _makeInvoice(usdc, toAmount);

        // Simulate bridge delivery
        address vaultAddr = invoiceFactory.getInvoiceAddress(invoice);
        _deal(usdc, vaultAddr, toAmount);

        uint256 maxOverheadFee = 4e6;
        bytes memory attestation = _invoiceAttestation(invoice, block.timestamp + 365 days, maxOverheadFee);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.FeeTooHigh.selector);
        gateway.claimInvoice(
            invoice,
            ClaimInvoiceParams({
                bridgeTokenOut: TokenAmount({token: usdc, amount: toAmount}),
                bridgeTokenOutPrice: _emptyPriceData(),
                toTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                overheadFee: maxOverheadFee + 1,
                attestation: attestation
            })
        );
    }

    function test_processVaultTransfer_overheadExceedsAttestedMax_reverts() public {
        ReusableVaultParams memory params = _makeVaultParams(usdc);
        _depositToVault(params, usdc, 100e6);

        uint256 maxOverheadFee = 2e6;
        bytes memory attestation = _vaultAttestation(params, block.timestamp + 365 days, maxOverheadFee);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.FeeTooHigh.selector);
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
                overheadFee: maxOverheadFee + 1,
                bridgeExtraData: "",
                attestation: attestation
            })
        );
    }

    function test_fastFinishVaultTransfer_overheadExceedsAttestedMax_reverts() public {
        uint256 bridgeAmount = 100e6;
        ReusableVaultParams memory params = _makeVaultParams(usdc);
        address vaultAddr = address(vaultFactory.createReusableVault(params));

        BridgeLandingParams memory landing = _makeLandingParams(vaultAddr, bytes32(uint256(1)), usdc, bridgeAmount);
        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);

        uint256 maxOverheadFee = 6e6;
        bytes memory attestation = _vaultAttestation(params, block.timestamp + 365 days, maxOverheadFee);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.FeeTooHigh.selector);
        gateway.fastFinishVaultTransfer(
            landing,
            params,
            FastFinishVaultTransferParams({
                amountToDeliver: bridgeAmount,
                overheadFee: maxOverheadFee + 1,
                bridgeTokenOutPrice: usdcPrice,
                toTokenPrice: usdcPrice,
                attestation: attestation
            })
        );
    }

    function test_claimVaultTransfer_overheadExceedsAttestedMax_reverts() public {
        uint256 bridgeAmount = 100e6;
        ReusableVaultParams memory params = _makeVaultParams(usdc);
        address vaultAddr = address(vaultFactory.createReusableVault(params));

        BridgeLandingParams memory landing = _makeLandingParams(vaultAddr, bytes32(uint256(1)), usdc, bridgeAmount);
        address landingAddr = _computeLandingAddr(landing);
        _deal(usdc, landingAddr, bridgeAmount);

        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);

        uint256 maxOverheadFee = 7e6;
        bytes memory attestation = _vaultAttestation(params, block.timestamp + 365 days, maxOverheadFee);

        vm.prank(RELAYER);
        vm.expectRevert(IKiraPayGateway.FeeTooHigh.selector);
        gateway.claimVaultTransfer(
            landing,
            params,
            ClaimVaultTransferParams({
                bridgeTokenOutPrice: usdcPrice,
                toTokenPrice: usdcPrice,
                swapRoute: _noSwapRoute(),
                overheadFee: maxOverheadFee + 1,
                attestation: attestation
            })
        );
    }

    /* ================ Constructor zero-address validation ================ */

    // Deploying with any zero address must revert. These guards prevent silent
    // misconfiguration that would produce a gateway unable to process payments.
    function test_constructor_zeroExecutor_reverts() public {
        vm.expectRevert(IKiraPayGateway.InvalidRecipient.selector);
        new KiraPayGateway(
            OWNER,
            IKiraSwapExecutor(address(0)),
            pricer,
            invoiceFactory,
            vaultFactory,
            kiraBridger,
            feeManager,
            accountRegistry,
            attestationSignerAddr,
            DEFAULT_SLIPPAGE_BPS
        );
    }

    function test_constructor_zeroPricer_reverts() public {
        vm.expectRevert(IKiraPayGateway.InvalidRecipient.selector);
        new KiraPayGateway(
            OWNER,
            executor,
            IKiraPayPricer(address(0)),
            invoiceFactory,
            vaultFactory,
            kiraBridger,
            feeManager,
            accountRegistry,
            attestationSignerAddr,
            DEFAULT_SLIPPAGE_BPS
        );
    }

    function test_constructor_zeroInvoiceFactory_reverts() public {
        vm.expectRevert(IKiraPayGateway.InvalidRecipient.selector);
        new KiraPayGateway(
            OWNER,
            executor,
            pricer,
            IKiraInvoiceFactory(address(0)),
            vaultFactory,
            kiraBridger,
            feeManager,
            accountRegistry,
            attestationSignerAddr,
            DEFAULT_SLIPPAGE_BPS
        );
    }

    function test_constructor_zeroVaultFactory_reverts() public {
        vm.expectRevert(IKiraPayGateway.InvalidRecipient.selector);
        new KiraPayGateway(
            OWNER,
            executor,
            pricer,
            invoiceFactory,
            IKiraReusableVaultFactory(address(0)),
            kiraBridger,
            feeManager,
            accountRegistry,
            attestationSignerAddr,
            DEFAULT_SLIPPAGE_BPS
        );
    }

    function test_constructor_zeroKiraBridger_reverts() public {
        vm.expectRevert(IKiraPayGateway.InvalidRecipient.selector);
        new KiraPayGateway(
            OWNER,
            executor,
            pricer,
            invoiceFactory,
            vaultFactory,
            IKiraBridger(address(0)),
            feeManager,
            accountRegistry,
            attestationSignerAddr,
            DEFAULT_SLIPPAGE_BPS
        );
    }

    function test_constructor_zeroAccountRegistry_reverts() public {
        vm.expectRevert(IKiraPayGateway.ZeroAccountRegistry.selector);
        new KiraPayGateway(
            OWNER,
            executor,
            pricer,
            invoiceFactory,
            vaultFactory,
            kiraBridger,
            feeManager,
            IKiraAccountRegistry(address(0)),
            attestationSignerAddr,
            DEFAULT_SLIPPAGE_BPS
        );
    }

    function test_constructor_zeroAttestationSigner_reverts() public {
        vm.expectRevert(IKiraPayGateway.ZeroAttestationSigner.selector);
        new KiraPayGateway(
            OWNER,
            executor,
            pricer,
            invoiceFactory,
            vaultFactory,
            kiraBridger,
            feeManager,
            accountRegistry,
            address(0),
            DEFAULT_SLIPPAGE_BPS
        );
    }

    function test_constructor_slippageTooHigh_reverts() public {
        vm.expectRevert(IKiraPayGateway.SlippageTooHigh.selector);
        new KiraPayGateway(
            OWNER,
            executor,
            pricer,
            invoiceFactory,
            vaultFactory,
            kiraBridger,
            feeManager,
            accountRegistry,
            attestationSignerAddr,
            10_001
        );
    }
}
