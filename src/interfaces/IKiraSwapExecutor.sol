// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {SwapRoute} from "../libraries/KiraPayTypes.sol";
import {TokenAmount} from "../libraries/TokenUtils.sol";

/**
 * @author KIRA Technologies Limited
 * @notice Swap executor for KiraPayGateway.
 *
 * The gateway sends tokens here, calls swap() or executeFinalCall(),
 * then sweeps the output back. All execution functions are restricted
 * to the gateway. Router management is restricted to the owner
 * (expected to be a multisig or timelock).
 *
 * Only whitelisted routers can be called through swap(), and only whitelisted
 * payment handlers can be called through executeFinalCall().
 */
interface IKiraSwapExecutor {
    /* ================ Errors ================ */

    error ZeroGateway();
    error NotGateway();
    error ZeroRouter();
    error RouterNotApproved();
    error ZeroHandler();
    error HandlerNotApproved();
    error ZeroAmountIn();
    error SwapFailed();
    error InsufficientOutput();
    error InsufficientBalance();

    /* ================ Events ================ */

    event RouterAdded(address indexed router);
    event RouterRemoved(address indexed router);
    event HandlerAdded(address indexed handler);
    event HandlerRemoved(address indexed handler);

    /* ================ State getters ================ */

    /// Gateway address — the only caller allowed to execute swaps and sweeps.
    function GATEWAY() external view returns (address);

    /// Routers that swap() is permitted to call.
    function approvedRouters(address router) external view returns (bool);

    /// Payment handlers that executeFinalCall() is permitted to call.
    function approvedHandlers(address handler) external view returns (bool);

    /* ================ Admin — whitelist ================ */

    /**
     * @notice Adds a router to the approved whitelist.
     * @param router  Router contract address to approve.
     */
    function addRouter(address router) external;

    /**
     * @notice Removes a router from the approved whitelist.
     * @param router  Router contract address to remove.
     */
    function removeRouter(address router) external;

    /**
     * @notice Adds a payment handler to the approved whitelist.
     * @param handler  Payment handler contract address to approve.
     */
    function addHandler(address handler) external;

    /**
     * @notice Removes a payment handler from the approved whitelist.
     * @param handler  Payment handler contract address to remove.
     */
    function removeHandler(address handler) external;

    /* ================ Gateway — execution ================ */

    /**
     * @notice Executes a swap through an approved router.
     *         Tokens must be in this contract before calling.
     * @param route  Swap parameters including router, calldata, and slippage guard.
     * @return amountOut  Actual output amount received.
     */
    function swap(SwapRoute calldata route) external returns (uint256 amountOut);

    /**
     * @notice Transfers the full balance of a token to a recipient.
     *         Called by the gateway after a swap to pull output tokens out.
     * @param token      Token to sweep (zero address = native ETH).
     * @param recipient  Destination address.
     * @return amount    Amount swept.
     */
    function sweepTo(IERC20 token, address payable recipient) external returns (uint256 amount);

    /**
     * @notice Calls an approved payment handler with raw calldata (`extraData`).
     *         Tokens must be in this contract before calling.
     * @dev For ERC20: the handler is approved for exactly `tokenAmount.amount` before
     *      the call; the handler must pull funds via transferFrom within the call.
     *      The approval is reset to zero immediately after.
     *      For native ETH: `tokenAmount.amount` is forwarded as msg.value.
     *      Any funds remaining after the call are swept to `refundAddr`.
     * @param to            Approved payment handler contract address.
     * @param extraData     Full calldata for the handler, encoded at payment creation time.
     * @param tokenAmount   Token and settled amount to deliver to the handler.
     * @param refundAddr    Recipient of any funds remaining after the handler call.
     */
    function executeFinalCall(
        address to,
        bytes calldata extraData,
        TokenAmount calldata tokenAmount,
        address payable refundAddr
    ) external;
}
