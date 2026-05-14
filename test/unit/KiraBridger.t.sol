// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

import {KiraBridger} from "../../src/core/KiraBridger.sol";
import {IKiraBridger} from "../../src/interfaces/IKiraBridger.sol";
import {TokenAmount} from "../../src/libraries/TokenUtils.sol";

import {MockERC20, MockBridgeAdapter} from "../base/MockContracts.sol";

/// @notice Unit tests for KiraBridger (isolated).
contract KiraBridgerTest is Test {
    /* ================ State ================ */

    KiraBridger internal bridger;
    MockERC20 internal bridgeToken;
    MockBridgeAdapter internal adapter;

    address internal gateway; // == address(this)
    address internal owner = makeAddr("owner");

    uint256 internal constant DEST_CHAIN = 8453;
    uint256 internal constant BRIDGE_AMOUNT = 100e6;

    /* ================ Setup ================ */

    function setUp() public {
        gateway = address(this); // test acts as gateway
        bridgeToken = new MockERC20("Bridge Token", "BT", 6);
        adapter = new MockBridgeAdapter(address(bridgeToken));
        bridger = new KiraBridger(owner);
        vm.prank(owner);
        bridger.setGateway(gateway);
    }

    /* ================ setGateway ================ */

    function test_setGateway_setsGateway() public view {
        assertEq(bridger.GATEWAY(), gateway);
    }

    function test_setGateway_zeroGateway_reverts() public {
        KiraBridger freshBridger = new KiraBridger(owner);
        vm.expectRevert(IKiraBridger.ZeroGateway.selector);
        vm.prank(owner);
        freshBridger.setGateway(address(0));
    }

    function test_setGateway_alreadyInitialized_reverts() public {
        vm.expectRevert(IKiraBridger.AlreadyInitialized.selector);
        vm.prank(owner);
        bridger.setGateway(makeAddr("other"));
    }

    function test_setGateway_notOwner_reverts() public {
        KiraBridger freshBridger = new KiraBridger(owner);
        vm.expectRevert();
        freshBridger.setGateway(gateway);
    }

    /* ================ setChainAdapter ================ */

    function test_setChainAdapter_success() public {
        vm.prank(owner);
        vm.expectEmit(true, true, true, false);
        emit KiraBridger.ChainAdapterSet(DEST_CHAIN, address(0), address(adapter));
        bridger.setChainAdapter(DEST_CHAIN, adapter);

        assertEq(address(bridger.chainAdapters(DEST_CHAIN)), address(adapter));
    }

    function test_setChainAdapter_onlyOwner_reverts() public {
        vm.expectRevert();
        bridger.setChainAdapter(DEST_CHAIN, adapter);
    }

    function test_setChainAdapter_replaceAdapter() public {
        vm.startPrank(owner);
        bridger.setChainAdapter(DEST_CHAIN, adapter);
        MockBridgeAdapter newAdapter = new MockBridgeAdapter(address(bridgeToken));

        vm.expectEmit(true, true, true, false);
        emit KiraBridger.ChainAdapterSet(DEST_CHAIN, address(adapter), address(newAdapter));
        bridger.setChainAdapter(DEST_CHAIN, newAdapter);
        vm.stopPrank();

        assertEq(address(bridger.chainAdapters(DEST_CHAIN)), address(newAdapter));
    }

    function test_setChainAdapter_remove_setZero() public {
        vm.startPrank(owner);
        bridger.setChainAdapter(DEST_CHAIN, adapter);
        bridger.setChainAdapter(DEST_CHAIN, IKiraBridger(address(0)));
        vm.stopPrank();

        assertEq(address(bridger.chainAdapters(DEST_CHAIN)), address(0));
    }

    /* ================ getBridgeTokenIn ================ */

    function test_getBridgeTokenIn_success() public {
        vm.prank(owner);
        bridger.setChainAdapter(DEST_CHAIN, adapter);

        address tokenIn = bridger.getBridgeTokenIn(DEST_CHAIN, IERC20(address(bridgeToken)));

        assertEq(tokenIn, address(bridgeToken));
    }

    function test_getBridgeTokenIn_adapterNotSet_reverts() public {
        vm.expectRevert(IKiraBridger.AdapterNotSet.selector);
        bridger.getBridgeTokenIn(DEST_CHAIN, IERC20(address(bridgeToken)));
    }

    function test_getBridgeTokenIn_adapterRemoved_reverts() public {
        vm.startPrank(owner);
        bridger.setChainAdapter(DEST_CHAIN, adapter);
        bridger.setChainAdapter(DEST_CHAIN, IKiraBridger(address(0)));
        vm.stopPrank();

        vm.expectRevert(IKiraBridger.AdapterNotSet.selector);
        bridger.getBridgeTokenIn(DEST_CHAIN, IERC20(address(bridgeToken)));
    }

    /* ================ sendToChain ================ */

    function test_sendToChain_notGateway_reverts() public {
        vm.prank(owner);
        bridger.setChainAdapter(DEST_CHAIN, adapter);

        TokenAmount memory out = TokenAmount({token: IERC20(address(bridgeToken)), amount: BRIDGE_AMOUNT});
        vm.prank(makeAddr("hacker"));
        vm.expectRevert(IKiraBridger.NotGateway.selector);
        bridger.sendToChain(
            DEST_CHAIN, makeAddr("to"), out, address(bridgeToken), BRIDGE_AMOUNT, makeAddr("refund"), bytes32(0), ""
        );
    }

    function test_sendToChain_adapterNotSet_reverts() public {
        TokenAmount memory out = TokenAmount({token: IERC20(address(bridgeToken)), amount: BRIDGE_AMOUNT});
        vm.expectRevert(IKiraBridger.AdapterNotSet.selector);
        bridger.sendToChain(
            DEST_CHAIN, makeAddr("to"), out, address(bridgeToken), BRIDGE_AMOUNT, makeAddr("refund"), bytes32(0), ""
        );
    }

    function test_sendToChain_erc20_delegatesToAdapter() public {
        vm.prank(owner);
        bridger.setChainAdapter(DEST_CHAIN, adapter);

        // Fund bridger with the input token
        bridgeToken.mint(address(bridger), BRIDGE_AMOUNT);

        TokenAmount memory out = TokenAmount({token: IERC20(address(bridgeToken)), amount: BRIDGE_AMOUNT});
        address to = makeAddr("to");
        address refund = makeAddr("refund");

        // Expect BridgeSent event from adapter
        vm.expectEmit(true, false, false, true);
        emit MockBridgeAdapter.BridgeSent(DEST_CHAIN, to, address(bridgeToken), BRIDGE_AMOUNT);

        bridger.sendToChain(DEST_CHAIN, to, out, address(bridgeToken), BRIDGE_AMOUNT, refund, bytes32(0), "");
    }

    function test_sendToChain_eth_delegatesToAdapter() public {
        // Configure adapter for native ETH input
        MockBridgeAdapter ethAdapter = new MockBridgeAdapter(address(0));
        vm.prank(owner);
        bridger.setChainAdapter(DEST_CHAIN, ethAdapter);

        vm.deal(address(bridger), 1 ether);

        TokenAmount memory out = TokenAmount({token: IERC20(address(0)), amount: 1 ether});
        // Should not revert — ETH forwarded to adapter
        bridger.sendToChain{value: 0}(
            DEST_CHAIN, makeAddr("to"), out, address(0), 1 ether, makeAddr("refund"), bytes32(0), ""
        );
    }

    /* ================ Multiple chains ================ */

    function test_setChainAdapter_multipleChains() public {
        MockBridgeAdapter adapter2 = new MockBridgeAdapter(address(bridgeToken));
        uint256 otherChain = 10; // Optimism

        vm.startPrank(owner);
        bridger.setChainAdapter(DEST_CHAIN, adapter);
        bridger.setChainAdapter(otherChain, adapter2);
        vm.stopPrank();

        assertEq(address(bridger.chainAdapters(DEST_CHAIN)), address(adapter));
        assertEq(address(bridger.chainAdapters(otherChain)), address(adapter2));
    }

    receive() external payable {}
}
