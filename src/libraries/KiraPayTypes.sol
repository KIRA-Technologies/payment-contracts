// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import "./TokenUtils.sol";

/**
 * @notice A one-time payment request. Uniquely identifies an invoice vault
 *         via keccak256(abi.encode(invoice)).
 */
struct Invoice {
    /// Destination chain ID.
    uint256 toChainId;
    /// Recipient's delivery address on the destination chain.
    address recipientAddress;
    /// Token the recipient wants to receive.
    IERC20 toToken;
    /// Amount the recipient expects to receive.
    uint256 toAmount;
    /// Address to refund if the invoice expires unclaimed.
    address refundAddress;
    /// Nonce — makes each invoice address unique even for identical params.
    uint256 nonce;
    /// Timestamp after which anyone can call refundInvoice.
    uint256 expiresAt;
    /// Optional calldata forwarded to a final-call adapter on delivery.
    /// If empty, tokens are transferred directly to recipientAddress.
    bytes finalCallData;
}

/**
 * @notice Parameters that uniquely identify a reusable vault.
 *         Intentionally excludes infra refs (bridger, pricer, slippage)
 *         so the vault's CREATE2 address stays stable across upgrades.
 */
struct ReusableVaultParams {
    /// Destination chain ID.
    uint256 toChainId;
    /// Token the recipient wants to receive.
    IERC20 toToken;
    /// Recipient's delivery address.
    address toAddress;
    /// Address to refund if the vault expires.
    address refundAddress;
    /// Optional calldata forwarded to a final-call adapter on delivery.
    bytes finalCallData;
    /// Timestamp after which anyone can call refundVault. 0 = never expires.
    uint256 expiresAt;
}

/**
 * @notice Describes a single on-chain swap to be executed by KiraSwapExecutor.
 */
struct SwapRoute {
    /// Router address — must be in KiraSwapExecutor.approvedRouters.
    address router;
    /// Encoded calldata for the router call.
    bytes data;
    /// Input token.
    IERC20 tokenIn;
    /// Exact input amount.
    uint256 amountIn;
    /// Expected output token.
    IERC20 tokenOut;
    /// Minimum acceptable output amount (slippage guard).
    uint256 minAmountOut;
}

/**
 * @notice Identifies a single cross-chain fulfillment event within a reusable vault.
 *         Used as the key for fast-finish / claim state on the destination chain.
 * @dev Only used for reusable vault transfers, not invoices.
 */
struct FulfillmentParams {
    /// The vault address that originated the transfer.
    address vaultAddr;
    /// Unique salt provided by the relayer per transfer.
    bytes32 relaySalt;
    /// Token and amount that the bridge delivers on the destination chain.
    TokenAmount bridgeTokenOut;
    /// Chain ID where the bridge transfer originated.
    uint256 sourceChainId;
}
