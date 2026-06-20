// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {Test, Vm} from "forge-std/Test.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

import {KiraInvoiceFactory} from "../../src/core/KiraInvoiceFactory.sol";
import {KiraInvoice} from "../../src/core/KiraInvoice.sol";
import {IKiraInvoice} from "../../src/interfaces/IKiraInvoice.sol";
import {IKiraInvoiceFactory} from "../../src/interfaces/IKiraInvoiceFactory.sol";
import {Invoice} from "../../src/libraries/KiraPayTypes.sol";

/// @notice Unit tests for KiraInvoiceFactory (isolated).
contract KiraInvoiceFactoryTest is Test {
    /* ================ State ================ */

    KiraInvoiceFactory internal factory;
    address internal gateway = makeAddr("gateway");
    bytes32 internal constant _TEST_ACCOUNT_ID = bytes32(uint256(1));

    /* ================ Setup ================ */

    function setUp() public {
        factory = new KiraInvoiceFactory();
        factory.setGateway(gateway);
    }

    /* ================ setGateway ================ */

    function test_setGateway_setsGateway() public view {
        assertEq(factory.GATEWAY(), gateway);
    }

    function test_constructor_deploysImplementation() public view {
        address impl = factory.IMPLEMENTATION();
        assertTrue(impl != address(0));
        assertTrue(impl.code.length > 0);
    }

    function test_setGateway_zeroGateway_reverts() public {
        KiraInvoiceFactory freshFactory = new KiraInvoiceFactory();
        vm.expectRevert(IKiraInvoiceFactory.ZeroGateway.selector);
        freshFactory.setGateway(address(0));
    }

    function test_setGateway_alreadyInitialized_reverts() public {
        vm.expectRevert(IKiraInvoiceFactory.AlreadyInitialized.selector);
        factory.setGateway(makeAddr("other"));
    }

    function test_setGateway_notDeployer_reverts() public {
        KiraInvoiceFactory freshFactory = new KiraInvoiceFactory();
        vm.expectRevert(IKiraInvoiceFactory.NotDeployer.selector);
        vm.prank(makeAddr("stranger"));
        freshFactory.setGateway(gateway);
    }

    /* ================ createInvoice ================ */

    function test_createInvoice_deploysClone() public {
        Invoice memory invoice = _makeInvoice(1);
        address predicted = factory.getInvoiceAddress(invoice);

        vm.expectEmit(true, true, false, false);
        emit IKiraInvoiceFactory.InvoiceCreated(predicted, keccak256(abi.encode(invoice)));

        IKiraInvoice vault = factory.createInvoice(invoice);

        assertEq(address(vault), predicted);
        assertTrue(address(vault).code.length > 0);
    }

    function test_createInvoice_initializesClone() public {
        Invoice memory invoice = _makeInvoice(1);
        IKiraInvoice vault = factory.createInvoice(invoice);

        bytes32 expectedHash = keccak256(abi.encode(invoice));
        assertEq(KiraInvoice(payable(address(vault))).invoiceHash(), expectedHash);
        assertEq(KiraInvoice(payable(address(vault))).gateway(), gateway);
    }

    function test_createInvoice_idempotent_returnsSameAddress() public {
        Invoice memory invoice = _makeInvoice(1);
        IKiraInvoice vault1 = factory.createInvoice(invoice);
        IKiraInvoice vault2 = factory.createInvoice(invoice);

        assertEq(address(vault1), address(vault2));
    }

    function test_createInvoice_idempotent_noEmit() public {
        Invoice memory invoice = _makeInvoice(1);
        factory.createInvoice(invoice); // first call emits

        // Second call should NOT emit InvoiceCreated
        vm.recordLogs();
        factory.createInvoice(invoice);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 0, "Should not emit on second create");
    }

    function test_createInvoice_differentNonce_differentAddress() public {
        Invoice memory invoice1 = _makeInvoice(1);
        Invoice memory invoice2 = _makeInvoice(2);

        IKiraInvoice vault1 = factory.createInvoice(invoice1);
        IKiraInvoice vault2 = factory.createInvoice(invoice2);

        assertTrue(address(vault1) != address(vault2));
    }

    function test_createInvoice_differentParams_differentAddresses() public {
        Invoice memory invoice1 = _makeInvoice(1);
        Invoice memory invoice2 = _makeInvoice(1);
        invoice2.toAmount = 999e18; // change amount → different hash

        IKiraInvoice vault1 = factory.createInvoice(invoice1);
        IKiraInvoice vault2 = factory.createInvoice(invoice2);

        assertTrue(address(vault1) != address(vault2));
    }

    function test_createInvoice_clone_reverts() public {
        Invoice memory invoice = _makeInvoice(1);
        IKiraInvoice vault = factory.createInvoice(invoice);

        vm.expectRevert(IKiraInvoice.AlreadyInitialized.selector);
        KiraInvoice(payable(address(vault))).initialize(keccak256(abi.encode(invoice)), gateway);
    }

    function test_invoice_implementation_reverts() public {
        address impl = factory.IMPLEMENTATION();

        vm.expectRevert(IKiraInvoice.AlreadyInitialized.selector);
        KiraInvoice(payable(impl)).initialize(bytes32(uint256(1)), gateway);
    }

    /* ================ getInvoiceAddress ================ */

    function test_getInvoiceAddress_matchesCreateResult() public {
        Invoice memory invoice = _makeInvoice(42);
        address predicted = factory.getInvoiceAddress(invoice);
        IKiraInvoice vault = factory.createInvoice(invoice);
        assertEq(predicted, address(vault));
    }

    function test_getInvoiceAddress_beforeDeployment_codeEmpty() public {
        Invoice memory invoice = _makeInvoice(99);
        address predicted = factory.getInvoiceAddress(invoice);
        assertEq(predicted.code.length, 0);
    }

    function test_getInvoiceAddress_afterDeployment_codeNonEmpty() public {
        Invoice memory invoice = _makeInvoice(99);
        factory.createInvoice(invoice);
        address predicted = factory.getInvoiceAddress(invoice);
        assertTrue(predicted.code.length > 0);
    }

    /* ================ Determinism property ================ */

    function testFuzz_createInvoice_deterministicAddress(uint256 nonce, uint256 amount) public {
        vm.assume(nonce > 0 && nonce < type(uint128).max);
        vm.assume(amount > 0 && amount < type(uint128).max);

        Invoice memory invoice = Invoice({
            toChainId: block.chainid,
            accountId: _TEST_ACCOUNT_ID,
            recipientAddress: makeAddr("recipient"),
            toToken: IERC20(makeAddr("token")),
            toAmount: amount,
            refundAddress: makeAddr("refund"),
            nonce: nonce,
            expiresAt: block.timestamp + 1 hours,
            finalCallData: ""
        });

        address predicted = factory.getInvoiceAddress(invoice);
        IKiraInvoice vault = factory.createInvoice(invoice);

        assertEq(predicted, address(vault));
    }

    /* ================ Helpers ================ */

    function _makeInvoice(uint256 nonce) internal returns (Invoice memory) {
        return Invoice({
            toChainId: block.chainid,
            accountId: _TEST_ACCOUNT_ID,
            recipientAddress: makeAddr("recipient"),
            toToken: IERC20(makeAddr("token")),
            toAmount: 100e18,
            refundAddress: makeAddr("refund"),
            nonce: nonce,
            expiresAt: block.timestamp + 1 hours,
            finalCallData: ""
        });
    }
}
