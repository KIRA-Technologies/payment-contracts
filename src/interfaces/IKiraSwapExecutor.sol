// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.28;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {IProtocolFeeManager} from "./IProtocolFeeManager.sol";
import {SwapRoute} from "../libraries/KiraPayTypes.sol";

/**
 * @author KIRA Technologies Limited
 * @notice Swap executor for KiraPayGateway.
 *
 * WARNING: Never approve tokens directly to this contract. Never transfer
 * tokens to this contract as a standalone transaction. Such tokens can be
 * stolen by anyone. Users should only interact by sending funds to a vault address.
 *
 * The gateway sends tokens here, calls swapAndTransfer() or executeFinalCall(),
 * then sweeps the output back. All execution functions are restricted
 * to the gateway. Router management is restricted to the owner
 * (expected to be a multisig or timelock).
 *
 * Only whitelisted routers can be called through swapAndTransfer(), and only whitelisted
 * payment handlers can be called through executeFinalCall().
 */
interface IKiraSwapExecutor {
    struct SwapAndTransferParams {
        SwapRoute route;
        uint256 minSwapAmountOut;
        address recipient;
        bytes finalCallData;
        bool isInvoice;
        bool collectFee;
        bytes32 accountId;
        /// Swap and bridge fee estimate added on top of the protocol fee.
        /// Only applied when collectFee = true. Pass 0 to charge bps-only protocol fee.
        uint256 overheadFee;
    }

    /* ================ Errors ================ */

    error ZeroGateway();
    error AlreadyInitialized();
    error NotGateway();
    error ZeroRouter();
    error RouterNotApproved();
    error ZeroHandler();
    error HandlerNotApproved();
    error SwapFailed();
    error InsufficientOutput();
    error FeeTooHigh();

    /* ================ Events ================ */

    event GatewaySet(address indexed gateway);
    event RouterAdded(address indexed router);
    event RouterRemoved(address indexed router);
    event HandlerAdded(address indexed handler);
    event HandlerRemoved(address indexed handler);

    /* ================ State getters ================ */

    /// Gateway address — the only caller allowed to execute swaps and sweeps.
    function GATEWAY() external view returns (address);

    /// Routers that swapAndTransfer() is permitted to call.
    function approvedRouters(address router) external view returns (bool);

    /// Payment handlers that executeFinalCall() is permitted to call.
    function approvedHandlers(address handler) external view returns (bool);

    function protocolFeeManager() external view returns (IProtocolFeeManager);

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
     * @dev Swap+settlement paths:
     *      - Invoice path (`isInvoice = true`):
     *        1) WithFinalCall: post-fee full `tokenOut` balance is sent via `executeFinalCall`.
     *        2) NoFinalCall: transfers `minSwapAmountOut` to `recipient`, then sweeps any surplus to invoice `recipient`.
     *      - Reusable-vault path (`isInvoice = false`):
     *        1) WithFinalCall: post-fee full `tokenOut` balance to the router output is sent via `executeFinalCall`.
     *        2) NoFinalCall + `recipient == GATEWAY`: full `tokenOut` balance is swept to `GATEWAY` for cross-chain bridging.
     *        3) NoFinalCall + `recipient != GATEWAY`: full `tokenOut` balance is swept to `recipient` (same-chain).
     * @dev Protocol fee behavior:
     *      - Fee is applied only when `collectFee = true`.
     *      - Invoice path computes fee from `minSwapAmountOut` (target settlement amount).
     *      - Reusable-vault path computes fee from the full post-swap `tokenOut` balance.
     *      - If fee manager is unset (or fee computes to zero), no deduction occurs.
     * @param params            Packed swap and settlement parameters.
     * @return amountToProcess  — returns the amount to process.
     */
    function swapAndTransfer(SwapAndTransferParams calldata params)
        external
        returns (uint256 amountToProcess, bool finalCallSuccess);

    /**
     * @notice Calls an approved payment handler with raw calldata (`extraData`).
     *         Tokens must be in this contract before calling.
     * @dev For ERC20: the handler is approved for exactly `tokenAmount.amount` before
     *      the call; the handler must pull funds via transferFrom within the call.
     *      The approval is reset to zero immediately after.
     *      For native ETH: `tokenAmount.amount` is forwarded as msg.value.
     *      Any funds remaining after the call are swept to `refundAddr`.
     * @param finalCallData  The final call data.
     * @param token          Token to deliver to the handler.
     * @param amount         Amount to deliver to the handler.
     * @param refundAddr     The invoice recipient or vault owner. Receives any tokens remaining
     *                       in this contract after the handler call completes, whether or not the handler succeeded.
     * @return success       Whether the handler call succeeded.
     */
    function executeFinalCall(bytes calldata finalCallData, IERC20 token, uint256 amount, address payable refundAddr)
        external
        returns (bool success);
}
