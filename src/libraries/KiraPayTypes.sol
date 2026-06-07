// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.28;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {PriceData} from "../interfaces/IKiraPayPricer.sol";
import {TokenAmount} from "./TokenUtils.sol";

/**
 * @notice A one-time payment request. Uniquely identifies an invoice vault
 *         via keccak256(abi.encode(invoice)).
 */
struct Invoice {
    /// Registered account id — Account that the invoice is associated with.
    bytes32 accountId;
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
    /// Registered account id — Account that the vault is associated with.
    bytes32 accountId;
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
 * @notice Calldata bundle for `KiraPayGateway.processInvoice` (payment token, pricing, swap, bridge, attestation).
 * @dev Groups nested types (`TokenAmount`, `PriceData`, `SwapRoute`).
 */
struct ProcessInvoiceParams {
    /// Token the payer deposited in the invoice vault.
    IERC20 paymentToken;
    /// Cross-chain: token and amount expected on the dest chain. Ignored for same-chain; pass zeroed `TokenAmount` there.
    TokenAmount bridgeTokenOut;
    /// Cross-chain no-swap: exact amount of `paymentToken` to send into the bridge, computed off-chain via the
    /// Bridge protocol's API.
    /// Cross-chain with-swap: exact amount of the swap output token to send into the bridge.
    /// Ignored for same-chain; pass 0 there.
    uint256 bridgeAmountIn;
    /// Signed price for `paymentToken` (slippage guard).
    PriceData paymentTokenPrice;
    /// Signed price for the swap `tokenOut` (same-chain: `toToken`; cross-chain: bridge-in token).
    PriceData secondTokenPrice;
    /// Optional swap: payment token → delivery token. `router == address(0)` skips the swap.
    SwapRoute swapRoute;
    /// Swap and bridge fee estimate (in `invoice.toToken`).
    /// Same-chain: covers overhead fronted by the relayer via the gap mechanism.
    /// Cross-chain source: pass 0 here; bridge overhead is recovered via `ClaimInvoiceParams.overheadFee` at claim time.
    /// When non-zero, `isRouted = true` is applied to the on-chain protocol fee computation.
    uint256 overheadFee;
    /// Opaque data forwarded to `IKiraBridger` (cross-chain only).
    bytes bridgeExtraData;
    /// ABI-encoded `(uint256 validBefore, bytes signature)` for the EIP-712 invoice attestation.
    bytes attestation;
}

/**
 * @notice Calldata bundle for `KiraPayGateway.claimInvoice`.
 * @dev Groups destination-claim pricing, swap route, bridge token out, and attestation.
 */
struct ClaimInvoiceParams {
    /// Token and amount the bridge delivered to the invoice vault.
    TokenAmount bridgeTokenOut;
    /// Signed price for `bridgeTokenOut.token`.
    PriceData bridgeTokenOutPrice;
    /// Signed price for `invoice.toToken`.
    PriceData toTokenPrice;
    /// Optional swap route from `bridgeTokenOut.token` to `invoice.toToken`.
    SwapRoute swapRoute;
    /// Swap and bridge fee estimate (in `invoice.toToken`).
    /// Covers bridge relay cost and any dest-chain swap overhead fronted by the relayer.
    /// When non-zero, `isRouted = true` is applied to the on-chain protocol fee computation.
    uint256 overheadFee;
    /// ABI-encoded `(uint256 validBefore, bytes signature)` invoice attestation.
    bytes attestation;
}

/**
 * @notice Calldata bundle for `KiraPayGateway.processVaultTransfer`.
 * @dev Groups swap, bridge, and attestation inputs to reduce stack depth in relayer execution.
 */
struct ProcessVaultTransferParams {
    /// Token to sweep from the reusable vault.
    IERC20 paymentToken;
    /// Exact amount to sweep from the vault (pins settlement to one deposit event).
    uint256 paidAmount;
    /// Cross-chain destination token/amount; ignored for same-chain no-bridge settlement.
    TokenAmount bridgeTokenOut;
    /// Cross-chain no-swap: used only for gap-fill; exact amount of `paymentToken` to send into the bridge
    /// (= paidAmount + bridge fee). Relayer fronts the bridge fee; recovered via overheadFee at claim.
    /// Cross-chain with-swap: unused. Pass 0.
    /// Same-chain: unused; pass 0.
    uint256 bridgeAmountIn;
    /// Unique salt per transfer to derive a deterministic landing address.
    bytes32 relaySalt;
    /// Signed price for `paymentToken`.
    PriceData paymentTokenPrice;
    /// Signed price for `swapRoute.tokenOut`.
    PriceData secondTokenPrice;
    /// Optional swap route; set `router = address(0)` to skip swap.
    SwapRoute swapRoute;
    /// Swap and bridge fee estimate (in `vaultParams.toToken`).
    /// Same-chain: covers overhead fronted by the relayer via the gap mechanism.
    /// Cross-chain source: pass 0 here; bridge overhead is recovered via `ClaimVaultTransferParams.overheadFee` at claim time.
    /// When non-zero, `isRouted = true` is applied to the on-chain protocol fee computation.
    uint256 overheadFee;
    /// Bridge adapter-specific encoded data.
    bytes bridgeExtraData;
    /// ABI-encoded `(uint256 validBefore, bytes signature)` vault attestation.
    bytes attestation;
}

/**
 * @notice Calldata bundle for `KiraPayGateway.claimVaultTransfer`.
 * @dev Groups destination-claim swap and attestation inputs to reduce stack depth.
 */
struct ClaimVaultTransferParams {
    /// Signed price for `landing.bridgeTokenOut.token`.
    PriceData bridgeTokenOutPrice;
    /// Signed price for `params.toToken`.
    PriceData toTokenPrice;
    /// Optional swap route from bridge token to `params.toToken`.
    SwapRoute swapRoute;
    /// Swap and bridge fee estimate (in `vaultParams.toToken`) borne by the user.
    /// Recovers relayer costs fronted on source/destination; added to the routed protocol fee at claim time.
    /// Ignored when a fast-finisher is present (fees already taken at fast-finish).
    /// Must keep totalFee strictly below the settlement amount (bridgedAmount or swap output).
    uint256 overheadFee;
    /// ABI-encoded `(uint256 validBefore, bytes signature)` vault attestation.
    bytes attestation;
}

/**
 * @notice Calldata bundle for `KiraPayGateway.fastFinishVaultTransfer`.
 * @dev Groups fast-finish delivery amount, prices, and attestation to reduce stack depth.
 */
struct FastFinishVaultTransferParams {
    /// Amount of `params.toToken` the relayer delivers immediately.
    uint256 amountToDeliver;
    /// Swap and bridge fee estimate (in `params.toToken`) borne by the merchant.
    /// Pass 0 for direct same-chain no-swap deliveries.
    /// When non-zero, `isRouted = true` is applied to the on-chain protocol fee computation.
    uint256 overheadFee;
    /// Signed price for `landing.bridgeTokenOut.token`.
    PriceData bridgeTokenOutPrice;
    /// Signed price for `params.toToken`.
    PriceData toTokenPrice;
    /// ABI-encoded `(uint256 validBefore, bytes signature)` vault attestation.
    bytes attestation;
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
    /// Receives any swap output above `minSwapAmountOut`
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
