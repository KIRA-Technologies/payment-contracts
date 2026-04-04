// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import "openzeppelin-contracts/contracts/access/Ownable.sol";
import "openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";

import "../libraries/TokenUtils.sol";
import "../libraries/KiraPayTypes.sol";

/**
 * @notice Swap executor for KiraPayGateway.
 *
 * The gateway sends tokens here, calls swap() or executeFinalCall(),
 * then sweeps the output back. All execution functions are restricted
 * to the gateway. Router management is restricted to the owner
 * (expected to be a multisig or timelock).
 *
 * Only whitelisted routers can be called, and only through swap().
 */
contract KiraSwapExecutor is Ownable {
    using SafeERC20 for IERC20;

    /* ================ Errors ================ */

    error ZeroGateway();
    error NotGateway();
    error ZeroRouter();
    error RouterNotApproved();
    error ZeroAmountIn();
    error SwapFailed();
    error InsufficientOutput();
    error InsufficientBalance();

    /* ================ Events ================ */

    event RouterAdded(address indexed router);
    event RouterRemoved(address indexed router);

    /* ================ State ================ */

    /// Gateway address — the only caller allowed to execute swaps and sweeps.
    address public immutable GATEWAY;

    /// Routers that swap() is permitted to call.
    mapping(address => bool) public approvedRouters;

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

    /* ================ Admin — router whitelist ================ */

    /**
     * @notice Adds a router to the approved whitelist.
     * @param router  Router contract address to approve.
     */
    function addRouter(address router) external onlyOwner {
        require(router != address(0), ZeroRouter());
        approvedRouters[router] = true;
        emit RouterAdded(router);
    }

    /**
     * @notice Removes a router from the approved whitelist.
     * @param router  Router contract address to remove.
     */
    function removeRouter(address router) external onlyOwner {
        approvedRouters[router] = false;
        emit RouterRemoved(router);
    }

    /* ================ Gateway — execution ================ */

    /**
     * @notice Executes a swap through an approved router.
     *         Tokens must be in this contract before calling.
     * @param route  Swap parameters including router, calldata, and slippage guard.
     * @return amountOut  Actual output amount received.
     */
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

    /**
     * @notice Transfers the full balance of a token to a recipient.
     *         Called by the gateway after a swap to pull output tokens out.
     * @param token      Token to sweep (zero address = native ETH).
     * @param recipient  Destination address.
     * @return amount    Amount swept.
     */
    function sweepTo(IERC20 token, address payable recipient) external onlyGateway returns (uint256 amount) {
        return TokenUtils.transferBalance(token, recipient);
    }

    /**
     * @notice Approves and calls a payment handler with the given token and data.
     *         If the call fails, tokens are sent to refundAddr instead.
     * @param to            Payment handler contract address.
     * @param data          Calldata to forward to the payment handler.
     * @param tokenAmount   Token and amount to approve to the payment handler.
     * @param refundAddr    Fallback recipient if the payment handler call fails.
     */
    function executeFinalCall(
        address to,
        bytes calldata data,
        TokenAmount calldata tokenAmount,
        address payable refundAddr
    ) external onlyGateway {
        TokenUtils.approve(tokenAmount.token, to, tokenAmount.amount);
        (bool success,) = to.call(data);
        TokenUtils.approve(tokenAmount.token, to, 0);

        if (!success) {
            TokenUtils.transfer(tokenAmount.token, refundAddr, tokenAmount.amount);
        }
    }

    /// @notice Accept native token (ETH) deposits.
    receive() external payable {}
}
