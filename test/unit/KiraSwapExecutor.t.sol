// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

import {KiraSwapExecutor} from "../../src/core/KiraSwapExecutor.sol";
import {IProtocolFeeManager} from "../../src/interfaces/IProtocolFeeManager.sol";
import {IKiraSwapExecutor} from "../../src/interfaces/IKiraSwapExecutor.sol";
import {SwapRoute} from "../../src/libraries/KiraPayTypes.sol";

import {MockERC20, MockSwapRouter, MockPaymentHandler} from "../base/MockContracts.sol";

/// @notice Unit tests for KiraSwapExecutor (isolated).
contract KiraSwapExecutorTest is Test {
    /* ================ State ================ */

    KiraSwapExecutor internal executor;

    address internal gateway;
    address internal owner = makeAddr("owner");
    address internal recipient = makeAddr("recipient");
    address internal refundAddr = makeAddr("refund");

    MockERC20 internal tokenIn;
    MockERC20 internal tokenOut;
    MockSwapRouter internal router;
    MockPaymentHandler internal handler;

    /* ================ Setup ================ */

    function setUp() public {
        gateway = address(this); // Test contract acts as gateway

        executor = new KiraSwapExecutor(gateway, IProtocolFeeManager(address(0)), owner);
        tokenIn = new MockERC20("Token In", "IN", 18);
        tokenOut = new MockERC20("Token Out", "OUT", 6);
        router = new MockSwapRouter();
        handler = new MockPaymentHandler();

        // Fund router with output tokens
        tokenOut.mint(address(router), 10_000e6);
        vm.deal(address(router), 100 ether);
    }

    /* ================ Constructor ================ */

    function test_constructor_setsGateway() public view {
        assertEq(executor.GATEWAY(), gateway);
    }

    function test_constructor_zeroGateway_reverts() public {
        vm.expectRevert(IKiraSwapExecutor.ZeroGateway.selector);
        new KiraSwapExecutor(address(0), IProtocolFeeManager(address(0)), owner);
    }

    /* ================ Router whitelist ================ */

    function test_addRouter_success() public {
        vm.prank(owner);
        vm.expectEmit(true, false, false, false);
        emit IKiraSwapExecutor.RouterAdded(address(router));
        executor.addRouter(address(router));
        assertTrue(executor.approvedRouters(address(router)));
    }

    function test_addRouter_onlyOwner_reverts() public {
        vm.expectRevert();
        executor.addRouter(address(router));
    }

    function test_addRouter_InvalidRecipient_reverts() public {
        vm.prank(owner);
        vm.expectRevert(IKiraSwapExecutor.ZeroRouter.selector);
        executor.addRouter(address(0));
    }

    function test_removeRouter_success() public {
        vm.startPrank(owner);
        executor.addRouter(address(router));
        vm.expectEmit(true, false, false, false);
        emit IKiraSwapExecutor.RouterRemoved(address(router));
        executor.removeRouter(address(router));
        vm.stopPrank();
        assertFalse(executor.approvedRouters(address(router)));
    }

    function test_removeRouter_onlyOwner_reverts() public {
        vm.prank(owner);
        executor.addRouter(address(router));
        vm.expectRevert();
        executor.removeRouter(address(router));
    }

    /* ================ Handler whitelist ================ */

    function test_addHandler_success() public {
        vm.prank(owner);
        vm.expectEmit(true, false, false, false);
        emit IKiraSwapExecutor.HandlerAdded(address(handler));
        executor.addHandler(address(handler));
        assertTrue(executor.approvedHandlers(address(handler)));
    }

    function test_addHandler_onlyOwner_reverts() public {
        vm.expectRevert();
        executor.addHandler(address(handler));
    }

    function test_addHandler_InvalidRecipient_reverts() public {
        vm.prank(owner);
        vm.expectRevert(IKiraSwapExecutor.ZeroHandler.selector);
        executor.addHandler(address(0));
    }

    function test_removeHandler_success() public {
        vm.startPrank(owner);
        executor.addHandler(address(handler));
        vm.expectEmit(true, false, false, false);
        emit IKiraSwapExecutor.HandlerRemoved(address(handler));
        executor.removeHandler(address(handler));
        vm.stopPrank();
        assertFalse(executor.approvedHandlers(address(handler)));
    }

    /* ================ swapAndTransfer — access control ================ */

    function test_swapAndTransfer_notGateway_reverts() public {
        vm.prank(owner);
        executor.addRouter(address(router));

        SwapRoute memory route = _makeRoute(100e18, 3000e6);
        tokenIn.mint(address(executor), 100e18);

        vm.prank(makeAddr("hacker"));
        vm.expectRevert(IKiraSwapExecutor.NotGateway.selector);
        executor.swapAndTransfer(_swapParams(route, 3000e6, recipient, "", true, false, bytes32(0)));
    }

    function test_swapAndTransfer_routerNotApproved_reverts() public {
        SwapRoute memory route = _makeRoute(100e18, 3000e6);
        tokenIn.mint(address(executor), 100e18);

        vm.expectRevert(IKiraSwapExecutor.RouterNotApproved.selector);
        executor.swapAndTransfer(_swapParams(route, 3000e6, recipient, "", true, false, bytes32(0)));
    }

    /* ================ swapAndTransfer — invoice (isInvoice=true) ================ */

    function test_swapAndTransfer_invoice_noFinalCall_transfersMin() public {
        _addRouter();
        uint256 amountIn = 100e18;
        uint256 amountOut = 3000e6;
        tokenIn.mint(address(executor), amountIn);

        SwapRoute memory route = _makeRoute(amountIn, amountOut);

        (uint256 processed,) =
            executor.swapAndTransfer(_swapParams(route, amountOut, recipient, "", true, false, bytes32(0)));

        // For invoice: transfers exactly minSwapAmountOut to recipient
        assertEq(processed, amountOut);
        assertEq(tokenOut.balanceOf(recipient), amountOut);
        // Surplus (amountOut - minAmountOut) goes to surplusRecipient; here amountOut == min, so no surplus
    }

    function test_swapAndTransfer_invoice_withSurplus_surplusToRecipient() public {
        _addRouter();
        uint256 amountIn = 100e18;
        uint256 routerOut = 3100e6; // router gives more than min
        uint256 minOut = 3000e6;

        // Fund router with extra
        tokenOut.mint(address(router), routerOut);

        // Build a route that gives 3100 but min is 3000
        bytes memory data =
            abi.encodeCall(MockSwapRouter.swap, (address(tokenIn), amountIn, address(tokenOut), routerOut));
        SwapRoute memory route = SwapRoute({
            router: address(router),
            data: data,
            tokenIn: tokenIn,
            amountIn: amountIn,
            tokenOut: tokenOut,
            surplusRecipient: refundAddr
        });

        tokenIn.mint(address(executor), amountIn);
        executor.swapAndTransfer(_swapParams(route, minOut, recipient, "", true, false, bytes32(0)));

        // Recipient gets minOut, surplus goes to surplusRecipient
        assertEq(tokenOut.balanceOf(recipient), minOut);
        assertEq(tokenOut.balanceOf(refundAddr), routerOut - minOut);
    }

    function test_swapAndTransfer_invoice_withFinalCall_callsHandler() public {
        _addRouter();
        _addHandler();

        uint256 amountIn = 100e18;
        uint256 amountOut = 3000e6;
        tokenIn.mint(address(executor), amountIn);

        // finalCallData: (handlerAddress, handlerCalldata)
        bytes memory handlerCalldata = abi.encodeCall(MockPaymentHandler.handleERC20, (tokenOut, amountOut, ""));
        bytes memory finalCallData = abi.encode(address(handler), handlerCalldata);

        SwapRoute memory route = _makeRoute(amountIn, amountOut);
        executor.swapAndTransfer(_swapParams(route, amountOut, recipient, finalCallData, true, false, bytes32(0)));

        // Handler should have received the tokens
        assertEq(tokenOut.balanceOf(address(handler)), amountOut);
    }

    function test_swapAndTransfer_invoice_insufficientOutput_reverts() public {
        _addRouter();
        uint256 amountIn = 100e18;
        uint256 amountOut = 3000e6;
        tokenIn.mint(address(executor), amountIn);

        SwapRoute memory route = _makeRoute(amountIn, amountOut);

        // Require more than router will give
        vm.expectRevert(IKiraSwapExecutor.InsufficientOutput.selector);
        executor.swapAndTransfer(_swapParams(route, amountOut + 1, recipient, "", true, false, bytes32(0)));
    }

    /* ================ swapAndTransfer — vault (isInvoice=false) ================ */

    function test_swapAndTransfer_vault_noFinalCall_notGateway_fullBalanceToRecipient() public {
        _addRouter();
        uint256 amountIn = 100e18;
        uint256 amountOut = 3000e6;
        tokenIn.mint(address(executor), amountIn);
        address vaultRecipient = makeAddr("vaultRecipient");

        SwapRoute memory route = SwapRoute({
            router: address(router),
            data: abi.encodeCall(MockSwapRouter.swap, (address(tokenIn), amountIn, address(tokenOut), amountOut)),
            tokenIn: tokenIn,
            amountIn: amountIn,
            tokenOut: tokenOut,
            surplusRecipient: vaultRecipient // used on cross-chain / invoice branches;
        });

        // Same-chain vault with no final call: executor sends full tokenOut balance to `recipient`
        (uint256 processed,) =
            executor.swapAndTransfer(_swapParams(route, amountOut, vaultRecipient, "", false, false, bytes32(0)));

        assertEq(processed, amountOut);
        assertEq(tokenOut.balanceOf(vaultRecipient), amountOut);
    }

    function test_swapAndTransfer_vault_recipientIsGateway_crossChain() public {
        _addRouter();
        uint256 amountIn = 100e18;
        uint256 routerOut = 3100e6;
        uint256 minOut = 3000e6;
        address toAddress = makeAddr("toAddress");

        tokenOut.mint(address(router), routerOut);

        bytes memory data =
            abi.encodeCall(MockSwapRouter.swap, (address(tokenIn), amountIn, address(tokenOut), routerOut));
        SwapRoute memory route = SwapRoute({
            router: address(router),
            data: data,
            tokenIn: tokenIn,
            amountIn: amountIn,
            tokenOut: tokenOut,
            surplusRecipient: toAddress
        });

        tokenIn.mint(address(executor), amountIn);
        // Vault cross-chain path: gateway receives minSwapAmountOut for bridging, toAddress receives the surplus.
        (uint256 processed,) =
            executor.swapAndTransfer(_swapParams(route, minOut, gateway, "", false, false, bytes32(0)));

        assertEq(processed, minOut);
        assertEq(tokenOut.balanceOf(gateway), minOut); // gateway gets exactly what it needs to bridge
        assertEq(tokenOut.balanceOf(toAddress), routerOut - minOut); // toAddress gets the surplus
    }

    /* ================ executeFinalCall ================ */

    function test_executeFinalCall_erc20_success() public {
        _addHandler();
        uint256 amount = 100e6;
        tokenOut.mint(address(executor), amount);

        bytes memory handlerCalldata = abi.encodeCall(MockPaymentHandler.handleERC20, (tokenOut, amount, ""));
        bytes memory finalCallData = abi.encode(address(handler), handlerCalldata);

        bool success = executor.executeFinalCall(finalCallData, tokenOut, amount, payable(refundAddr));

        assertTrue(success);
        assertEq(tokenOut.balanceOf(address(handler)), amount);
    }

    function test_executeFinalCall_handlerNotApproved_reverts() public {
        uint256 amount = 100e6;
        tokenOut.mint(address(executor), amount);

        bytes memory handlerCalldata = abi.encodeCall(MockPaymentHandler.handleERC20, (tokenOut, amount, ""));
        bytes memory finalCallData = abi.encode(address(handler), handlerCalldata);

        vm.expectRevert(IKiraSwapExecutor.HandlerNotApproved.selector);
        executor.executeFinalCall(finalCallData, tokenOut, amount, payable(refundAddr));
    }

    function test_executeFinalCall_notGateway_reverts() public {
        _addHandler();
        bytes memory finalCallData = abi.encode(address(handler), bytes(""));

        vm.prank(makeAddr("hacker"));
        vm.expectRevert(IKiraSwapExecutor.NotGateway.selector);
        executor.executeFinalCall(finalCallData, tokenOut, 100e6, payable(refundAddr));
    }

    function test_executeFinalCall_handlerReverts_transfersToRefund() public {
        _addHandler();
        handler.setRevert(true);

        uint256 amount = 100e6;
        tokenOut.mint(address(executor), amount);

        bytes memory handlerCalldata = abi.encodeCall(MockPaymentHandler.handleERC20, (tokenOut, amount, ""));
        bytes memory finalCallData = abi.encode(address(handler), handlerCalldata);

        // success == false, but funds go to refundAddr
        bool success = executor.executeFinalCall(finalCallData, tokenOut, amount, payable(refundAddr));

        assertFalse(success);
        // Remaining balance (full amount since handler failed to pull) goes to refundAddr
        assertEq(tokenOut.balanceOf(refundAddr), amount);
    }

    function test_executeFinalCall_eth_success() public {
        _addHandler();
        uint256 amount = 1 ether;
        vm.deal(address(executor), amount);

        bytes memory handlerCalldata = abi.encodeCall(MockPaymentHandler.handleEth, (""));
        bytes memory finalCallData = abi.encode(address(handler), handlerCalldata);

        bool success = executor.executeFinalCall(finalCallData, IERC20(address(0)), amount, payable(refundAddr));

        assertTrue(success);
        assertEq(address(handler).balance, amount);
    }

    /* ================ Helpers ================ */

    function _addRouter() internal {
        vm.prank(owner);
        executor.addRouter(address(router));
    }

    function _addHandler() internal {
        vm.prank(owner);
        executor.addHandler(address(handler));
    }

    function _makeRoute(uint256 amountIn, uint256 amountOut) internal view returns (SwapRoute memory) {
        bytes memory data =
            abi.encodeCall(MockSwapRouter.swap, (address(tokenIn), amountIn, address(tokenOut), amountOut));
        return SwapRoute({
            router: address(router),
            data: data,
            tokenIn: tokenIn,
            amountIn: amountIn,
            tokenOut: tokenOut,
            surplusRecipient: refundAddr
        });
    }

    function _swapParams(
        SwapRoute memory route,
        uint256 minSwapAmountOut,
        address recipient_,
        bytes memory finalCallData,
        bool isInvoice,
        bool collectFee,
        bytes32 userId
    ) internal pure returns (IKiraSwapExecutor.SwapAndTransferParams memory) {
        return IKiraSwapExecutor.SwapAndTransferParams({
            route: route,
            minSwapAmountOut: minSwapAmountOut,
            recipient: recipient_,
            finalCallData: finalCallData,
            isInvoice: isInvoice,
            collectFee: collectFee,
            userId: userId
        });
    }

    receive() external payable {}
}
