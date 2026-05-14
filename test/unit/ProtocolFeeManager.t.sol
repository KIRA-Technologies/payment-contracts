// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

import {ProtocolFeeManager} from "../../src/core/ProtocolFeeManager.sol";
import {IProtocolFeeManager} from "../../src/interfaces/IProtocolFeeManager.sol";
import {MockERC20} from "../base/MockContracts.sol";

contract ProtocolFeeManagerTest is Test {
    ProtocolFeeManager internal feeManager;

    address internal owner = makeAddr("owner");
    address internal collector = makeAddr("collector");
    address internal other = makeAddr("other");

    bytes32 internal constant ACCOUNT_ID = keccak256("merchant-1");

    MockERC20 internal tokenA;
    MockERC20 internal tokenB;

    function setUp() public {
        feeManager = new ProtocolFeeManager(owner, collector);
        tokenA = new MockERC20("Token A", "TKA", 6);
        tokenB = new MockERC20("Token B", "TKB", 18);
    }

    function test_computeFee_collectorZero_returnsZero() public {
        vm.prank(owner);
        feeManager.setAccountFeeConfig(ACCOUNT_ID, 100, 200);
        vm.prank(owner);
        feeManager.setCollector(address(0));

        uint256 fee = feeManager.computeFee(1_000_000, true, ACCOUNT_ID);
        assertEq(fee, 0);
    }

    function test_computeFee_nonZeroCollector_readsFeeConfig() public {
        vm.prank(owner);
        feeManager.setAccountFeeConfig(ACCOUNT_ID, 100, 200); // 2% routed

        uint256 fee = feeManager.computeFee(1_000_000, true, ACCOUNT_ID);
        assertEq(fee, 20_000);
    }

    function test_collectFees_collectorZero_reverts() public {
        ProtocolFeeManager zeroCollectorManager = new ProtocolFeeManager(owner, address(0));

        IERC20[] memory tokens = new IERC20[](1);
        tokens[0] = tokenA;

        vm.expectRevert(IProtocolFeeManager.InvalidCollector.selector);
        zeroCollectorManager.collectFees(tokens);
    }

    function test_collectFees_notCollector_reverts() public {
        IERC20[] memory tokens = new IERC20[](1);
        tokens[0] = tokenA;

        vm.prank(other);
        vm.expectRevert(IProtocolFeeManager.NotCollector.selector);
        feeManager.collectFees(tokens);
    }

    function test_collectFees_skipsZeroBalanceAndTransfersNonZero() public {
        uint256 amountB = 5e18;
        tokenB.mint(address(feeManager), amountB);

        IERC20[] memory tokens = new IERC20[](2);
        tokens[0] = tokenA; // zero balance path -> continue
        tokens[1] = tokenB; // non-zero balance path -> transfer

        vm.prank(collector);
        feeManager.collectFees(tokens);

        assertEq(tokenA.balanceOf(collector), 0);
        assertEq(tokenB.balanceOf(collector), amountB);
        assertEq(tokenB.balanceOf(address(feeManager)), 0);
    }
}
