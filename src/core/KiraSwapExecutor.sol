// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {Ownable} from "openzeppelin-contracts/contracts/access/Ownable.sol";
import {SafeERC20} from "openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {IKiraSwapExecutor} from "../interfaces/IKiraSwapExecutor.sol";
import {SwapRoute} from "../libraries/KiraPayTypes.sol";
import {TokenUtils, TokenAmount} from "../libraries/TokenUtils.sol";

/**
 * @author KIRA Technologies Limited
 * @notice Swap executor for KiraPayGateway.
 */
contract KiraSwapExecutor is IKiraSwapExecutor, Ownable {
    using SafeERC20 for IERC20;

    /* ================ State ================ */

    /// Gateway address — the only caller allowed to execute swaps and sweeps.
    address public immutable GATEWAY;

    /// Routers that swap() is permitted to call.
    mapping(address => bool) public approvedRouters;

    /// Payment handlers that executeFinalCall() is permitted to call.
    mapping(address => bool) public approvedHandlers;

    /* ================ Constructor ================ */

    /**
     * @param _gateway  KiraPayGateway address. Immutable after deployment.
     * @param _owner    Owner address for router whitelist management.
     */
    constructor(address _gateway, address _owner) Ownable(_owner) {
        require(_gateway != address(0), ZeroGateway());
        GATEWAY = _gateway;
    }

    /* ================ Modifiers ================ */

    modifier onlyGateway() {
        require(msg.sender == GATEWAY, NotGateway());
        _;
    }

    /* ================ Admin — whitelist ================ */

    /// @inheritdoc IKiraSwapExecutor
    function addRouter(address router) external onlyOwner {
        require(router != address(0), ZeroRouter());
        approvedRouters[router] = true;
        emit RouterAdded(router);
    }

    /// @inheritdoc IKiraSwapExecutor
    function removeRouter(address router) external onlyOwner {
        approvedRouters[router] = false;
        emit RouterRemoved(router);
    }

    /// @inheritdoc IKiraSwapExecutor
    function addHandler(address handler) external onlyOwner {
        require(handler != address(0), ZeroHandler());
        approvedHandlers[handler] = true;
        emit HandlerAdded(handler);
    }

    /// @inheritdoc IKiraSwapExecutor
    function removeHandler(address handler) external onlyOwner {
        approvedHandlers[handler] = false;
        emit HandlerRemoved(handler);
    }

    /* ================ Gateway — execution ================ */

    /// @inheritdoc IKiraSwapExecutor
    function swap(SwapRoute calldata route) external onlyGateway returns (uint256 amountOut) {
        require(approvedRouters[route.router], RouterNotApproved());
        require(route.amountIn > 0, ZeroAmountIn());

        uint256 balanceBefore = TokenUtils.getBalanceOf(route.tokenOut, address(this));

        if (address(route.tokenIn) == address(0)) {
            (bool success,) = route.router.call{value: route.amountIn}(route.data);
            require(success, SwapFailed());
        } else {
            TokenUtils.approve(route.tokenIn, route.router, route.amountIn);
            (bool success,) = route.router.call(route.data);
            TokenUtils.approve(route.tokenIn, route.router, 0);
            require(success, SwapFailed());
        }

        uint256 balanceAfter = TokenUtils.getBalanceOf(route.tokenOut, address(this));
        amountOut = balanceAfter - balanceBefore;
        require(amountOut >= route.minAmountOut, InsufficientOutput());
    }

    /// @inheritdoc IKiraSwapExecutor
    function sweepTo(IERC20 token, address payable recipient) external onlyGateway returns (uint256 amount) {
        return TokenUtils.transferBalance(token, recipient);
    }

    /// @inheritdoc IKiraSwapExecutor
    function executeFinalCall(
        address to,
        bytes calldata extraData,
        TokenAmount calldata tokenAmount,
        address payable refundAddr
    ) external onlyGateway {
        require(approvedHandlers[to], HandlerNotApproved());

        bool success;
        if (address(tokenAmount.token) == address(0)) {
            // Native ETH: send msg.value
            (success,) = to.call{value: tokenAmount.amount}(extraData);
        } else {
            // ERC20: approve handler, call, reset approval
            TokenUtils.approve(tokenAmount.token, to, tokenAmount.amount);
            (success,) = to.call(extraData);
            TokenUtils.approve(tokenAmount.token, to, 0);
        }

        // Send any funds left in the executor to the refund address.
        TokenUtils.transferBalance({token: tokenAmount.token, recipient: refundAddr});
    }

    /// @notice Accept native token (ETH) deposits.
    receive() external payable {}
}
