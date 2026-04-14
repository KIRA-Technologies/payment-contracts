// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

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

    event BridgeInitiated(
        address fromAddress,
        address fromToken,
        uint256 fromAmount,
        uint256 toChainId,
        address toAddress,
        address toToken,
        uint256 toAmount,
        address refundAddress
    );

    /* ================ Errors ================ */

    error ZeroGateway();
    error NotGateway();
    error AdapterNotSet();
    error ZeroAdapter();

    /**
     * @notice Returns the input token and amount required to bridge so that
     *         exactly bridgeTokenOut arrives on the destination chain.
     *         Delegates to the registered adapter for toChainId.
     * @param toChainId       Destination chain ID.
     * @param bridgeTokenOut  Token and amount that must arrive on destination.
     * @return bridgeTokenIn  Token to send into the bridge on the source chain.
     * @return inAmount       Amount of bridgeTokenIn required.
     */
    function getBridgeTokenIn(uint256 toChainId, TokenAmount calldata bridgeTokenOut)
        external
        view
        returns (address bridgeTokenIn, uint256 inAmount);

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
        bytes calldata extraData
    ) external payable;
}
