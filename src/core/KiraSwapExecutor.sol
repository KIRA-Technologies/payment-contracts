// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.28;

import {Ownable} from "openzeppelin-contracts/contracts/access/Ownable.sol";
import {SafeERC20} from "openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {IProtocolFeeManager} from "../interfaces/IProtocolFeeManager.sol";
import {IKiraSwapExecutor} from "../interfaces/IKiraSwapExecutor.sol";
import {IKiraPayGateway} from "../interfaces/IKiraPayGateway.sol";
import {TokenUtils} from "../libraries/TokenUtils.sol";

/**
 * @author KIRA Technologies Limited
 * @notice Swap executor for KiraPayGateway.
 *
 * WARNING: Never approve tokens directly to this contract. Never transfer
 * tokens to this contract as a standalone transaction. Such tokens can be
 * stolen by anyone. Users should only interact by sending funds to a vault address.
 */
contract KiraSwapExecutor is IKiraSwapExecutor, Ownable {
    using SafeERC20 for IERC20;

    /* ================ State ================ */

    /// Gateway address — the only caller allowed to execute swaps and sweeps.
    /// Set once after deployment via setGateway(); cannot be changed thereafter.
    address public GATEWAY;

    /// Routers that swapAndTransfer() is permitted to call.
    mapping(address => bool) public approvedRouters;

    /// Payment handlers that executeFinalCall() is permitted to call.
    mapping(address => bool) public approvedHandlers;
    IProtocolFeeManager private immutable PROTOCOL_FEE_MANAGER;

    /* ================ Constructor ================ */

    /**
     * @param _protocolFeeManager  Fee manager — immutable after deployment.
     * @param _owner               Owner address for router whitelist management.
     */
    constructor(IProtocolFeeManager _protocolFeeManager, address _owner) Ownable(_owner) {
        PROTOCOL_FEE_MANAGER = _protocolFeeManager;
    }

    /* ================ Init ================ */

    /**
     * @notice Sets the gateway address. One-time call by the owner immediately after deployment.
     * @param _gateway  KiraPayGateway address.
     */
    function setGateway(address _gateway) external onlyOwner {
        require(GATEWAY == address(0), AlreadyInitialized());
        require(_gateway != address(0), ZeroGateway());
        GATEWAY = _gateway;
        emit GatewaySet(_gateway);
    }

    function protocolFeeManager() external view returns (IProtocolFeeManager) {
        return PROTOCOL_FEE_MANAGER;
    }

    /* ================ Modifiers ================ */

    modifier onlyGateway() {
        _onlyGateway();
        _;
    }

    function _onlyGateway() internal view {
        require(msg.sender == GATEWAY, NotGateway());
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
    function swapAndTransfer(SwapAndTransferParams calldata params)
        external
        onlyGateway
        returns (uint256 amountToProcess, bool finalCallSuccess)
    {
        require(approvedRouters[params.route.router], RouterNotApproved());

        // Get the balance of the output token before the swap.
        uint256 balanceBefore = TokenUtils.getBalanceOf(params.route.tokenOut, address(this));

        if (address(params.route.tokenIn) == address(0)) {
            // Native ETH: call the router.
            (bool success,) = params.route.router.call{value: params.route.amountIn}(params.route.data);
            require(success, SwapFailed());
        } else {
            // ERC20: approve the input token, call the router, reset approval.
            TokenUtils.approve(params.route.tokenIn, params.route.router, params.route.amountIn);
            (bool success,) = params.route.router.call(params.route.data);
            TokenUtils.approve(params.route.tokenIn, params.route.router, 0);
            require(success, SwapFailed());
        }

        // Get the balance of the output token after the swap.
        uint256 balanceAfter = TokenUtils.getBalanceOf(params.route.tokenOut, address(this));
        // Get the actual amount of the output token after the swap.
        uint256 amountOut = balanceAfter - balanceBefore;
        // Require the actual amount to be greater than or equal to the minimum swap amount out.
        require(amountOut >= params.minSwapAmountOut, InsufficientOutput());

        if (params.isInvoice) {
            //------ INVOICE PAYMENT ------//

            uint256 feeCollected;
            if (params.collectFee) {
                feeCollected = _collectFeeFromExecutor(
                    params.route.tokenOut, params.minSwapAmountOut, params.accountId, params.overheadFee
                );
                require(feeCollected < params.minSwapAmountOut, FeeTooHigh());
            }

            if (params.finalCallData.length > 0) {
                // Same chain payment, with swap, with final call — full balance after fee goes to handler
                amountToProcess = balanceAfter - feeCollected;
                finalCallSuccess = _executeFinalCall(
                    params.finalCallData, params.route.tokenOut, amountToProcess, payable(params.recipient)
                );
            } else {
                amountToProcess = params.minSwapAmountOut - feeCollected;
                // Two scenarios fall under this:
                // 1. Same chain payment, with swap, no final call (recipient is the invoice recipient)
                // 2. Same payment fast-finished, repay back the fast-finisher
                // 3. Cross chain payment, with swap (recipient is the Gateway)

                // Transfer the minimum output amount to the invoice recipient (1) or to the Gateway for bridging (2).
                TokenUtils.transfer(params.route.tokenOut, payable(params.recipient), amountToProcess);

                // Route swap surplus above the owed amount to the designated surplus recipient
                TokenUtils.transferBalance({
                    token: params.route.tokenOut, recipient: payable(params.route.surplusRecipient)
                });
                // No final-call executed; set true to indicate no failure occurred.
                finalCallSuccess = true;
            }
        } else {
            //------ REUSABLE VAULT PAYMENT ------//

            // Set the amount to process to the balance after the swap.
            amountToProcess = balanceAfter;
            // Get the fee collected from the executor.
            if (params.collectFee) {
                uint256 vaultFee = _collectFeeFromExecutor(
                    params.route.tokenOut, amountToProcess, params.accountId, params.overheadFee
                );
                require(vaultFee < amountToProcess, FeeTooHigh());
                amountToProcess -= vaultFee;
            }

            if (params.finalCallData.length > 0) {
                // Same chain payment, with swap, with final call
                finalCallSuccess = _executeFinalCall(
                    params.finalCallData, params.route.tokenOut, amountToProcess, payable(params.recipient)
                );
            } else if (params.recipient == GATEWAY) {
                // Cross chain payment, with swap: sweep full swap output to GATEWAY.
                TokenUtils.transferBalance({token: params.route.tokenOut, recipient: payable(GATEWAY)});

                // No final-call executed; set true to indicate no failure occurred.
                finalCallSuccess = true;
            } else {
                // Same chain payment, with swap, no final call: full balance to vault recipient.
                TokenUtils.transferBalance({token: params.route.tokenOut, recipient: payable(params.recipient)});

                // No final-call executed; set true to indicate no failure occurred.
                finalCallSuccess = true;
            }
        }
    }

    /// @inheritdoc IKiraSwapExecutor
    function executeFinalCall(bytes calldata finalCallData, IERC20 token, uint256 amount, address payable refundAddr)
        external
        onlyGateway
        returns (bool success)
    {
        success = _executeFinalCall(finalCallData, token, amount, refundAddr);
    }

    function _executeFinalCall(bytes calldata finalCallData, IERC20 token, uint256 amount, address payable refundAddr)
        internal
        returns (bool success)
    {
        (address to, bytes memory extraData) = abi.decode(finalCallData, (address, bytes));
        require(approvedHandlers[to], HandlerNotApproved());

        if (address(token) == address(0)) {
            // Native ETH: send msg.value
            (success,) = to.call{value: amount}(extraData);
        } else {
            // ERC20: approve handler, call, reset approval
            TokenUtils.approve(token, to, amount);
            (success,) = to.call(extraData);
            TokenUtils.approve(token, to, 0);
        }
        // Send any funds left in the executor to the invoice or the reusable vault recipient.
        TokenUtils.transferBalance({token: token, recipient: refundAddr});
    }

    /// @notice Collects the protocol fee plus any relayer overhead from the executor.
    /// @param overheadFee Swap/bridge cost estimate added on top of the bps protocol fee.
    function _collectFeeFromExecutor(IERC20 token, uint256 baseAmount, bytes32 accountId, uint256 overheadFee)
        internal
        returns (uint256 fee)
    {
        if (address(PROTOCOL_FEE_MANAGER) == address(0)) {
            require(overheadFee == 0, IKiraPayGateway.FeeManagerNotSet());
            return 0;
        }
        // overheadFee is excluded from the protocol-fee basis
        require(overheadFee < baseAmount, FeeTooHigh());
        uint256 protocolFee = PROTOCOL_FEE_MANAGER.computeFee(baseAmount - overheadFee, true, accountId);
        fee = protocolFee + overheadFee;
        if (fee == 0) return 0;
        TokenUtils.transfer(token, payable(address(PROTOCOL_FEE_MANAGER)), fee);
        emit IKiraPayGateway.FeeCollected(address(token), protocolFee, overheadFee);
    }

    /// @notice Accept native token (ETH) deposits.
    receive() external payable {}
}
