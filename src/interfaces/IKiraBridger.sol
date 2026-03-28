// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import "../libraries/TokenUtils.sol";

/// @notice Unified bridge interface used by KiraPayGateway.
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
     * exactly bridgeTokenOut arrives on the destination chain.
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
     * @param toChainId       Destination chain ID.
     * @param toAddress       Recipient on the destination chain.
     * @param bridgeTokenOut  Token and exact amount to deliver on destination.
     * @param refundAddress   Where to refund tokens if the bridge fails.
     * @param extraData       Bridge-specific encoded parameters.
     */
    function sendToChain(
        uint256 toChainId,
        address toAddress,
        TokenAmount calldata bridgeTokenOut,
        address refundAddress,
        bytes calldata extraData
    ) external;
}
