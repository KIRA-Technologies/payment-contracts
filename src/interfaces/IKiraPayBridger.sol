// SPDX-License-Identifier: GPL-3.0-or-later
// Adapted from Daimo's DaimoPayPricer.sol
// https://github.com/daimo-eth/sdk/tree/master/packages/contract
// Original authors: Daimo, Inc.

pragma solidity ^0.8.28;

import "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

import "../libraries/TokenUtils.sol";

/// @notice Bridges assets. Lets the gateway initiate a bridge transaction
///         to another chain.
/// @dev This interface will be superseded by IKiraBridger in Phase 2 once
///      KiraAcrossBridger is updated to the new single-TokenAmount signature.
interface IKiraPayBridger {
    /// Emitted when a bridge transaction is initiated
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

    /// Determine the input token and amount required to achieve one of the
    /// given output options on a given chain.
    function getBridgeTokenIn(uint256 toChainId, TokenAmount[] memory bridgeTokenOutOptions)
        external
        view
        returns (address bridgeTokenIn, uint256 inAmount);

    /// Initiate a bridge. Guarantee that one of the bridge token options
    /// (bridgeTokenOut, outAmount) shows up at toAddress on toChainId.
    /// Otherwise, revert.
    function sendToChain(
        uint256 toChainId,
        address toAddress,
        TokenAmount[] calldata bridgeTokenOutOptions,
        address refundAddress,
        bytes calldata extraData
    ) external;
}
