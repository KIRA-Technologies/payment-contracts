// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

import {KiraBridgeLanding} from "../../src/core/KiraBridgeLanding.sol";
import {IKiraBridgeLanding} from "../../src/interfaces/IKiraBridgeLanding.sol";

import {MockERC20} from "../base/MockContracts.sol";

/// @notice Unit tests for KiraBridgeLanding.
/// The GATEWAY is set to msg.sender at construction time (the test contract).
contract KiraBridgeLandingTest is Test {
    /* ================ State ================ */

    KiraBridgeLanding internal landing;
    MockERC20 internal token;

    address internal gateway; // == address(this), baked into GATEWAY

    /* ================ Setup ================ */

    function setUp() public {
        gateway = address(this);
        // Deploying from the test contract sets GATEWAY = address(this)
        landing = new KiraBridgeLanding();
        token = new MockERC20("Test", "TST", 18);
    }

    /* ================ Constructor ================ */

    function test_constructor_setsGateway() public view {
        assertEq(landing.GATEWAY(), gateway);
    }

    /* ================ pull — ERC20 ================ */

    function test_pull_erc20_transfersFullBalance() public {
        uint256 amount = 500e18;
        token.mint(address(landing), amount);

        uint256 pulled = landing.pull(IERC20(address(token)));

        assertEq(pulled, amount);
        assertEq(token.balanceOf(gateway), amount);
        assertEq(token.balanceOf(address(landing)), 0);
    }

    function test_pull_erc20_zeroBalance_returnsZero() public {
        uint256 pulled = landing.pull(IERC20(address(token)));
        assertEq(pulled, 0);
    }

    function test_pull_erc20_calledTwice_secondReturnsZero() public {
        token.mint(address(landing), 100e18);

        landing.pull(IERC20(address(token)));

        uint256 pulled2 = landing.pull(IERC20(address(token)));
        assertEq(pulled2, 0);
    }

    /* ================ pull — native ETH ================ */

    function test_pull_eth_transfersFullBalance() public {
        vm.deal(address(landing), 2 ether);
        uint256 balBefore = gateway.balance;

        uint256 pulled = landing.pull(IERC20(address(0)));

        assertEq(pulled, 2 ether);
        assertEq(gateway.balance, balBefore + 2 ether);
        assertEq(address(landing).balance, 0);
    }

    function test_pull_eth_zeroBalance_returnsZero() public {
        uint256 pulled = landing.pull(IERC20(address(0)));
        assertEq(pulled, 0);
    }

    /* ================ pull — access control ================ */

    function test_pull_notGateway_reverts() public {
        token.mint(address(landing), 100e18);
        vm.prank(makeAddr("notGateway"));
        vm.expectRevert(IKiraBridgeLanding.NotGateway.selector);
        landing.pull(IERC20(address(token)));
    }

    function test_pull_randomAddress_reverts() public {
        vm.prank(makeAddr("attacker"));
        vm.expectRevert(IKiraBridgeLanding.NotGateway.selector);
        landing.pull(IERC20(address(0)));
    }

    /* ================ receive ================ */

    function test_receive_eth_accepted() public {
        vm.deal(makeAddr("bridge"), 1 ether);
        vm.prank(makeAddr("bridge"));
        (bool ok,) = address(landing).call{value: 1 ether}("");
        assertTrue(ok);
        assertEq(address(landing).balance, 1 ether);
    }

    /* ================ Fuzz ================ */

    function testFuzz_pull_erc20_anyAmount(uint96 amount) public {
        vm.assume(amount > 0);
        token.mint(address(landing), amount);

        uint256 pulled = landing.pull(IERC20(address(token)));

        assertEq(pulled, amount);
        assertEq(token.balanceOf(gateway), amount);
    }

    function testFuzz_pull_eth_anyAmount(uint96 amount) public {
        vm.assume(amount > 0 && amount <= 1000 ether);
        vm.deal(address(landing), amount);

        uint256 balBefore = gateway.balance;
        uint256 pulled = landing.pull(IERC20(address(0)));

        assertEq(pulled, amount);
        assertEq(gateway.balance, balBefore + amount);
    }

    // Allow the test contract to receive ETH (as the gateway)
    receive() external payable {}
}
