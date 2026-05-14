// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {TokenAmount} from "../libraries/TokenUtils.sol";

/**
 * @author KIRA Technologies Limited
 * @notice Central outbound bridge router for KiraPayGateway.
 *         Gateway calls sendToChain(), KiraBridger looks up the per-chain
 *         adapter and delegates. The gateway never imports adapter-specific types.
 *         Adding a new bridge protocol never requires touching the gateway.
 * @dev Supports both ERC20 tokens and native ETH as the bridge input token.
 *      When the bridge input token is native ETH (address 0), the caller must
 *      transfer ETH to this contract before calling sendToChain().
 */
interface IKiraBridger {
    /* ================ Events ================ */

    event BridgeTransferInitiated(
        bytes32 indexed flowId,
        uint256 indexed fromChainId,
        uint256 indexed toChainId,
        address fromAddress,
        address fromToken,
        uint256 fromAmount,
        address toAddress,
        address toToken,
        uint256 toAmount,
        address refundAddress
    );

    /* ================ Errors ================ */

    error ZeroGateway();
    error AlreadyInitialized();
    error NotGateway();
    error AdapterNotSet();

    /* ================ Events ================ */

    event GatewaySet(address indexed gateway);

    /**
     * @notice Returns the source-side token that must be sent into the bridge for the given
     *         destination chain and output token. The required amount is determined off-chain
     *         via the bridge API and supplied by the caller.
     * @param toChainId       Destination chain ID.
     * @param bridgeTokenOut  Token that must arrive on destination.
     * @return bridgeTokenIn  Token to send into the bridge on the source chain.
     */
    function getBridgeTokenIn(uint256 toChainId, IERC20 bridgeTokenOut) external view returns (address bridgeTokenIn);

    /**
     * @notice Initiates a bridge transfer to the destination chain.
     *         For ERC20 tokens, approves the adapter for the required input amount,
     *         then delegates. Tokens must already be held by this contract before calling.
     *         For native ETH (bridgeTokenIn == address(0)), ETH must already be held by
     *         this contract and is forwarded to the adapter via msg.value.
     * @param toChainId       Destination chain ID.
     * @param toAddress       Recipient on the destination chain.
     * @param bridgeTokenOut  Token and exact amount to deliver on destination.
     * @param bridgeTokenIn   Source-side token the bridge consumes (address(0) for native ETH).
     * @param inAmount        Amount of bridgeTokenIn required. Pre-computed by the caller.
     * @param refundAddress   Where to refund tokens if the bridge fails.
     * @param extraData       Bridge-specific encoded parameters forwarded to adapter.
     */
    function sendToChain(
        uint256 toChainId,
        address toAddress,
        TokenAmount calldata bridgeTokenOut,
        address bridgeTokenIn,
        uint256 inAmount,
        address refundAddress,
        bytes32 flowId,
        bytes calldata extraData
    ) external payable;
}
