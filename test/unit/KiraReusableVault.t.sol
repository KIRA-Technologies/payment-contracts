// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {IERC20Errors} from "openzeppelin-contracts/contracts/interfaces/draft-IERC6093.sol";
import {Clones} from "openzeppelin-contracts/contracts/proxy/Clones.sol";

import {KiraReusableVault} from "../../src/core/KiraReusableVault.sol";
import {IKiraReusableVault} from "../../src/interfaces/IKiraReusableVault.sol";
import {ReusableVaultParams} from "../../src/libraries/KiraPayTypes.sol";

import {MockERC20} from "../base/MockContracts.sol";

/// @notice Unit tests for KiraReusableVault (isolated).
contract KiraReusableVaultTest is Test {
    /* ================ State ================ */

    KiraReusableVault internal vaultImpl;
    KiraReusableVault internal vault;

    MockERC20 internal token;

    address internal gateway = makeAddr("gateway");
    address internal recipient = makeAddr("recipient");
    address internal payer = makeAddr("payer");

    ReusableVaultParams internal testParams;
    bytes32 internal testHash;

    /* ================ Setup ================ */

    function setUp() public {
        token = new MockERC20("Test Token", "TEST", 6);

        testParams = ReusableVaultParams({
            toChainId: block.chainid,
            accountId: bytes32(uint256(1)),
            toToken: IERC20(address(token)),
            toAddress: recipient,
            refundAddress: payer,
            finalCallData: "",
            expiresAt: block.timestamp + 1 hours
        });
        testHash = keccak256(abi.encode(testParams));

        // Clone the locked implementation so the clone starts with zeroed storage.
        vaultImpl = new KiraReusableVault();
        vault = KiraReusableVault(payable(Clones.clone(address(vaultImpl))));
        vault.initialize(testHash, gateway);
    }

    /* ================ initialize ================ */

    function test_initialize_setsState() public view {
        assertEq(vault.paramHash(), testHash);
        assertEq(vault.gateway(), gateway);
    }

    function test_initialize_alreadyInitialized_reverts() public {
        vm.expectRevert(IKiraReusableVault.AlreadyInitialized.selector);
        vault.initialize(testHash, gateway);
    }

    function test_initialize_implementation_locked() public {
        vm.expectRevert(IKiraReusableVault.AlreadyInitialized.selector);
        vaultImpl.initialize(testHash, gateway);
    }

    function test_initialize_zeroGateway_reverts() public {
        KiraReusableVault fresh = KiraReusableVault(payable(Clones.clone(address(vaultImpl))));
        vm.expectRevert(IKiraReusableVault.ZeroGateway.selector);
        fresh.initialize(testHash, address(0));
    }

    function test_initialize_zeroParamHash_reverts() public {
        KiraReusableVault fresh = KiraReusableVault(payable(Clones.clone(address(vaultImpl))));
        vm.expectRevert(IKiraReusableVault.ZeroParamHash.selector);
        fresh.initialize(bytes32(0), gateway);
    }

    /* ================ sweep — amount = 0 (full balance) ================ */

    function test_sweep_zeroAmount_sweepsFullBalance() public {
        uint256 depositAmount = 1000e6;
        token.mint(address(vault), depositAmount);

        vm.prank(gateway);
        uint256 swept = vault.sweep(testParams, IERC20(address(token)), payable(recipient), 0);

        assertEq(swept, depositAmount);
        assertEq(token.balanceOf(recipient), depositAmount);
        assertEq(token.balanceOf(address(vault)), 0);
    }

    function test_sweep_zeroAmount_eth_sweepsFullBalance() public {
        vm.deal(address(vault), 1 ether);

        vm.prank(gateway);
        uint256 swept = vault.sweep(testParams, IERC20(address(0)), payable(recipient), 0);

        assertEq(swept, 1 ether);
        assertEq(recipient.balance, 1 ether);
    }

    /* ================ sweep — exact amount ================ */

    function test_sweep_exactAmount_sweepsPartial() public {
        uint256 depositAmount = 1000e6;
        uint256 sweepAmount = 400e6;
        token.mint(address(vault), depositAmount);

        vm.prank(gateway);
        uint256 swept = vault.sweep(testParams, IERC20(address(token)), payable(recipient), sweepAmount);

        assertEq(swept, sweepAmount);
        assertEq(token.balanceOf(recipient), sweepAmount);
        assertEq(token.balanceOf(address(vault)), depositAmount - sweepAmount);
    }

    function test_sweep_exactAmount_equalsBalance() public {
        uint256 amount = 500e6;
        token.mint(address(vault), amount);

        vm.prank(gateway);
        uint256 swept = vault.sweep(testParams, IERC20(address(token)), payable(recipient), amount);

        assertEq(swept, amount);
        assertEq(token.balanceOf(address(vault)), 0);
    }

    function test_sweep_exactAmount_exceedsBalance_reverts() public {
        uint256 depositAmount = 100e6;
        token.mint(address(vault), depositAmount);

        vm.prank(gateway);
        vm.expectRevert(
            abi.encodeWithSelector(
                IERC20Errors.ERC20InsufficientBalance.selector, address(vault), depositAmount, depositAmount + 1
            )
        );
        vault.sweep(testParams, IERC20(address(token)), payable(recipient), depositAmount + 1);
    }

    /* ================ sweep — reusable: multiple sweeps ================ */

    function test_sweep_reusable_multipleTimes() public {
        token.mint(address(vault), 1000e6);

        vm.prank(gateway);
        vault.sweep(testParams, IERC20(address(token)), payable(recipient), 400e6);

        // Vault still has 600e6, can be swept again
        vm.prank(gateway);
        vault.sweep(testParams, IERC20(address(token)), payable(recipient), 600e6);

        assertEq(token.balanceOf(recipient), 1000e6);
        assertEq(token.balanceOf(address(vault)), 0);
    }

    /* ================ sweep — access control ================ */

    function test_sweep_notGateway_reverts() public {
        token.mint(address(vault), 100e6);
        vm.expectRevert(IKiraReusableVault.NotGateway.selector);
        vault.sweep(testParams, IERC20(address(token)), payable(recipient), 0);
    }

    function test_sweep_randomCaller_reverts() public {
        token.mint(address(vault), 100e6);
        vm.prank(makeAddr("hacker"));
        vm.expectRevert(IKiraReusableVault.NotGateway.selector);
        vault.sweep(testParams, IERC20(address(token)), payable(recipient), 0);
    }

    /* ================ sweep — hash mismatch ================ */

    function test_sweep_hashMismatch_reverts() public {
        token.mint(address(vault), 100e6);

        ReusableVaultParams memory different = testParams;
        different.toAddress = makeAddr("other");

        vm.prank(gateway);
        vm.expectRevert(IKiraReusableVault.ParamHashMismatch.selector);
        vault.sweep(different, IERC20(address(token)), payable(recipient), 0);
    }

    /* ================ receive ================ */

    function test_receive_eth_accepted() public {
        vm.deal(payer, 1 ether);
        vm.prank(payer);
        (bool ok,) = address(vault).call{value: 1 ether}("");
        assertTrue(ok);
        assertEq(address(vault).balance, 1 ether);
    }

    /* ================ Fuzz ================ */

    function testFuzz_sweep_exactAmount(uint96 deposit, uint96 sweepAmt) public {
        // sweepAmt=0 means "sweep full balance" — that behaviour is tested separately.
        vm.assume(sweepAmt > 0 && sweepAmt <= deposit);

        token.mint(address(vault), deposit);

        vm.prank(gateway);
        uint256 swept = vault.sweep(testParams, IERC20(address(token)), payable(recipient), sweepAmt);

        assertEq(swept, sweepAmt);
        assertEq(token.balanceOf(address(vault)), deposit - sweepAmt);
    }

    function testFuzz_sweep_fullBalance(uint96 deposit) public {
        vm.assume(deposit > 0);
        token.mint(address(vault), deposit);

        vm.prank(gateway);
        uint256 swept = vault.sweep(testParams, IERC20(address(token)), payable(recipient), 0);

        assertEq(swept, deposit);
        assertEq(token.balanceOf(address(vault)), 0);
    }
}
