// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {Clones} from "openzeppelin-contracts/contracts/proxy/Clones.sol";

import {KiraInvoice} from "../../src/core/KiraInvoice.sol";
import {IKiraInvoice} from "../../src/interfaces/IKiraInvoice.sol";
import {Invoice} from "../../src/libraries/KiraPayTypes.sol";

import {MockERC20} from "../base/MockContracts.sol";

/// @notice Unit tests for KiraInvoice (isolated, not relying on full stack).
contract KiraInvoiceTest is Test {
    /* ================ State ================ */

    KiraInvoice internal invoiceImpl;
    KiraInvoice internal vault; // a deployed, initialized clone

    MockERC20 internal token;

    address internal gateway = makeAddr("gateway");
    address internal recipient = makeAddr("recipient");
    address internal payer = makeAddr("payer");

    Invoice internal testInvoice;
    bytes32 internal testHash;

    /* ================ Setup ================ */

    function setUp() public {
        token = new MockERC20("Test Token", "TEST", 18);

        // Deploy and initialize an invoice directly (no factory needed for unit tests)
        invoiceImpl = new KiraInvoice();

        testInvoice = Invoice({
            toChainId: block.chainid,
            accountId: bytes32(uint256(1)),
            recipientAddress: recipient,
            toToken: IERC20(address(token)),
            toAmount: 100e18,
            refundAddress: payer,
            nonce: 1,
            expiresAt: block.timestamp + 1 hours,
            finalCallData: ""
        });
        testHash = keccak256(abi.encode(testInvoice));

        // Clone the locked implementation so the clone starts with zeroed storage.
        vault = KiraInvoice(payable(Clones.clone(address(invoiceImpl))));
        vault.initialize(testHash, gateway);
    }

    /* ================ initialize ================ */

    function test_initialize_setsState() public view {
        assertEq(vault.invoiceHash(), testHash);
        assertEq(vault.gateway(), gateway);
    }

    function test_initialize_alreadyInitialized_reverts() public {
        vm.expectRevert(IKiraInvoice.AlreadyInitialized.selector);
        vault.initialize(testHash, gateway);
    }

    function test_initialize_implementation_locked() public {
        vm.expectRevert(IKiraInvoice.AlreadyInitialized.selector);
        invoiceImpl.initialize(testHash, gateway);
    }

    function test_initialize_zeroGateway_reverts() public {
        KiraInvoice fresh = KiraInvoice(payable(Clones.clone(address(invoiceImpl))));
        vm.expectRevert(IKiraInvoice.ZeroGateway.selector);
        fresh.initialize(testHash, address(0));
    }

    function test_initialize_zeroInvoiceHash_reverts() public {
        KiraInvoice fresh = KiraInvoice(payable(Clones.clone(address(invoiceImpl))));
        vm.expectRevert(IKiraInvoice.ZeroInvoiceHash.selector);
        fresh.initialize(bytes32(0), gateway);
    }

    /* ================ sweep — ERC20 ================ */

    function test_sweep_erc20_transfersBalance() public {
        uint256 depositAmount = 500e18;
        token.mint(address(vault), depositAmount);

        vm.prank(gateway);
        uint256 swept = vault.sweep(testInvoice, IERC20(address(token)), payable(recipient));

        assertEq(swept, depositAmount);
        assertEq(token.balanceOf(recipient), depositAmount);
        assertEq(token.balanceOf(address(vault)), 0);
    }

    function test_sweep_erc20_zeroBalance_returnsZero() public {
        vm.prank(gateway);
        uint256 swept = vault.sweep(testInvoice, IERC20(address(token)), payable(recipient));
        assertEq(swept, 0);
        assertEq(token.balanceOf(recipient), 0);
    }

    function test_sweep_erc20_multipleTimesEmptySubsequent() public {
        token.mint(address(vault), 100e18);

        vm.prank(gateway);
        vault.sweep(testInvoice, IERC20(address(token)), payable(recipient));

        // Second sweep should return 0 (nothing left)
        vm.prank(gateway);
        uint256 swept2 = vault.sweep(testInvoice, IERC20(address(token)), payable(recipient));
        assertEq(swept2, 0);
    }

    /* ================ sweep — native ETH ================ */

    function test_sweep_eth_transfersBalance() public {
        vm.deal(address(vault), 1 ether);

        vm.prank(gateway);
        uint256 swept = vault.sweep(testInvoice, IERC20(address(0)), payable(recipient));

        assertEq(swept, 1 ether);
        assertEq(recipient.balance, 1 ether);
        assertEq(address(vault).balance, 0);
    }

    function test_sweep_eth_zeroBalance_returnsZero() public {
        vm.prank(gateway);
        uint256 swept = vault.sweep(testInvoice, IERC20(address(0)), payable(recipient));
        assertEq(swept, 0);
    }

    /* ================ sweep — access control ================ */

    function test_sweep_notGateway_reverts() public {
        token.mint(address(vault), 100e18);
        vm.expectRevert(IKiraInvoice.NotGateway.selector);
        vault.sweep(testInvoice, IERC20(address(token)), payable(recipient));
    }

    function test_sweep_notGateway_randomAddress_reverts() public {
        token.mint(address(vault), 100e18);
        vm.prank(makeAddr("random"));
        vm.expectRevert(IKiraInvoice.NotGateway.selector);
        vault.sweep(testInvoice, IERC20(address(token)), payable(recipient));
    }

    /* ================ sweep — hash mismatch ================ */

    function test_sweep_hashMismatch_reverts() public {
        token.mint(address(vault), 100e18);

        // Build a different invoice with a different hash
        Invoice memory differentInvoice = testInvoice;
        differentInvoice.nonce = 999;

        vm.prank(gateway);
        vm.expectRevert(IKiraInvoice.InvoiceHashMismatch.selector);
        vault.sweep(differentInvoice, IERC20(address(token)), payable(recipient));
    }

    /* ================ receive — ETH deposits ================ */

    function test_receive_eth_accepted() public {
        vm.deal(payer, 1 ether);
        vm.prank(payer);
        (bool ok,) = address(vault).call{value: 1 ether}("");
        assertTrue(ok);
        assertEq(address(vault).balance, 1 ether);
    }

    /* ================ Fuzz ================ */

    function testFuzz_sweep_erc20_anyAmount(uint256 amount) public {
        vm.assume(amount > 0 && amount <= type(uint128).max);
        token.mint(address(vault), amount);

        vm.prank(gateway);
        uint256 swept = vault.sweep(testInvoice, IERC20(address(token)), payable(recipient));

        assertEq(swept, amount);
        assertEq(token.balanceOf(recipient), amount);
    }

    function testFuzz_sweep_eth_anyAmount(uint256 amount) public {
        vm.assume(amount > 0 && amount <= 1000 ether);
        vm.deal(address(vault), amount);

        vm.prank(gateway);
        uint256 swept = vault.sweep(testInvoice, IERC20(address(0)), payable(recipient));

        assertEq(swept, amount);
        assertEq(recipient.balance, amount);
    }
}
