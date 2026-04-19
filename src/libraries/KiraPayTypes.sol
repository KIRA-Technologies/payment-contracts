// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {TokenAmount} from "./TokenUtils.sol";

/**
 * @notice A one-time payment request. Uniquely identifies an invoice vault
 *         via keccak256(abi.encode(invoice)).
 */
struct Invoice {
    /// Registered merchant user id — keys protocol fee lookup in `ProtocolFeeManager`.
    bytes32 userId;
    /// Destination chain ID.
    uint256 toChainId;
    /// Recipient's delivery address on the destination chain.
    /// @notice If it is a contract address, it must be able to receive ETH.
    address recipientAddress;
    /// Token the recipient wants to receive.
    IERC20 toToken;
    /// Amount the recipient expects to receive.
    uint256 toAmount;
    /// Address to refund if the invoice expires unclaimed.
    /// @notice If it is a contract address, it must be able to receive ETH.
    address refundAddress;
    /// Nonce — makes each invoice address unique even for identical params.
    uint256 nonce;
    /// Unix timestamp: refundInvoice when block.timestamp >= expiresAt (must be nonzero).
    /// processInvoice and fastFinishInvoice require block.timestamp < expiresAt.
    uint256 expiresAt;
    /// Optional calldata forwarded to a payment handler on delivery.
    /// If empty, tokens are transferred directly to recipientAddress.
    bytes finalCallData;
}

/**
 * @notice Parameters that uniquely identify a Kira vault.
 *         Intentionally excludes infra refs (bridger, pricer, slippage)
 *         so the vault's CREATE2 address stays stable across upgrades.
 */
struct ReusableVaultParams {
    /// Registered merchant user id — keys protocol fee lookup in `ProtocolFeeManager`.
    bytes32 userId;
    /// Destination chain ID.
    uint256 toChainId;
    /// Token the recipient wants to receive.
    IERC20 toToken;
    /// Recipient's delivery address.
    /// @notice If it is a contract address, it must be able to receive ETH.
    address toAddress;
    /// Address to refund if the vault expires.
    /// @notice If it is a contract address, it must be able to receive ETH.
    address refundAddress;
    /// Optional calldata forwarded to a payment handler on delivery.
    bytes finalCallData;
    /// Timestamp after which anyone can call refundVault (must be non-zero).
    uint256 expiresAt;
}

/**
 * @notice Describes a single on-chain swap to be executed by KiraSwapExecutor.
 * @dev amountOut is not included in the struct as it is prepared on-chain before the swap.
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
    /// Output token the router is expected to credit to the executor (must match signed buy price token).
    IERC20 tokenOut;
    /// Surplus recipient of any surplus tokens.
    address surplusRecipient;
}

/**
 * @notice Identifies a single cross-chain landing event within a Kira vault.
 *         Used as the key for fast-finish / claim state on the destination chain.
 * @dev Only used for Kira vault transfers, not invoices.
 */
struct BridgeLandingParams {
    /// The vault address that originated the transfer.
    address vaultAddr;
    /// Unique salt provided by the relayer per transfer.
    bytes32 relaySalt;
    /// Token and amount that the bridge delivers on the destination chain.
    TokenAmount bridgeTokenOut;
    /// Chain ID where the bridge transfer originated.
    uint256 sourceChainId;
}
