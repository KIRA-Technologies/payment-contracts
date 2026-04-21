// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {IKiraBridger} from "./IKiraBridger.sol";
import {IKiraInvoiceFactory} from "./IKiraInvoiceFactory.sol";
import {IKiraPayPricer, PriceData} from "./IKiraPayPricer.sol";
import {IProtocolFeeManager} from "./IProtocolFeeManager.sol";
import {IKiraReusableVaultFactory} from "./IKiraReusableVaultFactory.sol";
import {IKiraSwapExecutor} from "./IKiraSwapExecutor.sol";
import {IKiraUserRegistry} from "./IKiraUserRegistry.sol";
import {Invoice, ReusableVaultParams, SwapRoute, BridgeLandingParams} from "../libraries/KiraPayTypes.sol";
import {TokenAmount} from "../libraries/TokenUtils.sol";

/// @notice Status of an invoice (per chain).
/// @dev An invoice can have different statuses before and after bridging.
enum InvoiceState {
    UNSEEN,
    PROCESSING,
    COMPLETE
}

/**
 * @author KIRA Technologies Limited
 * @notice Central orchestrator for Kira invoice and reusable vault payment flows.
 *
 * WARNING: Never approve tokens directly to this contract. Never transfer
 * tokens to this contract as a standalone transaction. Such tokens can be
 * stolen by anyone. Users should only interact by sending funds to a vault address.
 *
 * Handles both same-chain and cross-chain payments.
 * Cross-chain transfers use a bridge-and-claim pattern with optional fast-finish:
 *   source chain  →  processInvoice / processVaultTransfer  →  bridge
 *   dest chain    →  fastFinish* (optional)  →  claim*  →  delivery
 *
 * @dev finalCallData encoding: abi.encode(address handlerTo, bytes handlerExtradata).
 *      handlerTo must be registered in KiraSwapExecutor.
 *      On handler failure, tokens fall back to the recipient.
 */
interface IKiraPayGateway {
    /* ================ Errors ================ */

    error InvalidRecipient();
    error ZeroAmount();
    error InvalidExpiry();
    error NotRelayer();
    error ContractPaused();
    error InvoiceExpired();
    error InvoiceNotExpired();
    error InvoiceAlreadyProcessed();
    error InvoiceAlreadyClaimed();
    error InvoiceAlreadyFastFinished();
    error VaultNotExpired();
    error VaultExpired();
    error LandingAlreadyUsed();
    error LandingAlreadyClaimed();
    error LandingAlreadyFastFinished();
    error NothingToClaim();
    error InvalidPrice();
    error SlippageTooHigh();
    error WrongChain();
    error TokenMismatch();
    error NotOwnerOrGuardian();
    error InsufficientAmount();
    error NotPaidAmount();
    error SurplusRecipientMismatch();
    error InvalidAttestation();
    error AttestationExpired();
    error UserNotActive();
    error ZeroAttestationSigner();
    error ZeroUserRegistry();

    /* ================ Events ================ */

    /// @dev Event flag semantics:
    ///      - `finalCallSuccess = false`: a final call was attempted and failed, so funds were refunded to `recipientAddress`.
    ///      - `finalCallSuccess = true`: settlement completed without a revert. This can mean either:
    ///          (a) no final call was requested (`finalCallData` was empty), or
    ///          (b) a final call was executed successfully.
    ///      So `true` does not, by itself, prove that a final call occurred.

    event InvoiceProcessed(
        bytes32 indexed invoiceHash, address indexed invoiceVault, InvoiceState newState, bool finalCallSuccess
    );
    event InvoiceFastFinished(bytes32 indexed invoiceHash, address indexed relayer, bool finalCallSuccess);
    event InvoiceClaimed(bytes32 indexed invoiceHash, address indexed relayer, bool finalCallSuccess);
    event InvoiceRefunded(bytes32 indexed invoiceHash, address indexed refundAddress);

    event VaultTransferProcessed(address indexed vaultAddr, address indexed landingAddr, bytes32 indexed relaySalt);
    event VaultTransferFastFinished(address indexed landingAddr, address indexed relayer, bool finalCallSuccess);
    event VaultTransferClaimed(address indexed landingAddr, address indexed relayer, bool finalCallSuccess);
    event VaultRefunded(address indexed vaultAddr, address indexed refundAddress);

    event RelayerSet(address indexed relayer, bool allowed);
    event GuardianSet(address indexed oldGuardian, address indexed newGuardian);
    event GatewayPaused(address indexed by);
    event GatewayUnpaused(address indexed by);
    event AttestationSignerUpdated(address indexed oldSigner, address indexed newSigner);

    /* ================ View functions ================ */

    /**
     * @notice KiraBridgeLanding implementation deployed at construction.
     * @dev All landing clones share this bytecode.
     */
    function BRIDGE_LANDING_IMPL() external view returns (address);

    /**
     * @notice KiraSwapExecutor — handles swaps and final-call delivery.
     */
    function executor() external view returns (IKiraSwapExecutor);

    /**
     * @notice IKiraPayPricer — validates signed price data.
     */
    function pricer() external view returns (IKiraPayPricer);

    /**
     * @notice IKiraInvoiceFactory — deploys invoice vault clones.
     */
    function invoiceFactory() external view returns (IKiraInvoiceFactory);

    /**
     * @notice IKiraReusableVaultFactory — deploys reusable vault clones.
     */
    function vaultFactory() external view returns (IKiraReusableVaultFactory);

    /**
     * @notice IKiraBridger — routes outbound bridge transfers.
     */
    function kiraBridger() external view returns (IKiraBridger);

    /**
     * @notice Default maximum slippage in basis points applied to all swap validations.
     * @return The default maximum slippage in basis points.
     */
    function defaultSlippageBps() external view returns (uint256);

    function protocolFeeManager() external view returns (IProtocolFeeManager);

    /**
     * @notice KiraUserRegistry.
     */
    function userRegistry() external view returns (IKiraUserRegistry);

    /**
     * @notice Address whose EIP-712 signature authorises `Invoice` and reusable-vault settlement.
     */
    function attestationSigner() external view returns (address);

    /**
     * @notice EIP-712 digest the `attestationSigner` must sign for a given invoice and expiry.
     * @dev Used by off-chain integrators and tests; equals the hash passed to ECDSA @ OpenZeppelin-style signing.
     */
    function getInvoiceAttestationDigest(Invoice calldata invoice, uint256 validBefore) external view returns (bytes32);

    /**
     * @notice EIP-712 digest the `attestationSigner` must sign for given `ReusableVaultParams` and expiry.
     */
    function getVaultAttestationDigest(ReusableVaultParams calldata params, uint256 validBefore)
        external
        view
        returns (bytes32);

    /**
     * @notice Whether the gateway is paused.
     * @return Whether the gateway is paused.
     */
    function paused() external view returns (bool);

    /**
     * @notice Guardian address. Can call pause() for fast incident response.
     * @dev Cannot unpause or touch any funds. Safe to be a hot wallet or monitoring bot.
     * @return The guardian address.
     */
    function guardian() external view returns (address);

    /**
     * @notice Whether a relayer is allowed to use the gateway.
     * @param relayer The relayer address.
     * @return Whether the relayer is allowed to use the gateway.
     */
    function isRelayer(address relayer) external view returns (bool);

    /**
     * @notice Mapping invoice hash to its state.
     * @param invoiceHash The invoice hash.
     * @return The state of the invoice.
     */
    function invoiceStates(bytes32 invoiceHash) external view returns (InvoiceState);

    /**
     * @notice Mapping invoice hash to the relayer who fast-finished it on the destination chain.
     * @param invoiceHash The invoice hash.
     * @return The relayer who fast-finished it on the destination chain.
     */
    function invoiceFastFinisher(bytes32 invoiceHash) external view returns (address);

    /**
     * @notice Mapping bridge landing address to a boolean indicating if it has been used.
     * @param landingAddr The bridge landing address.
     * @return Whether the bridge landing address has been used.
     */
    function bridgeLandingUsed(address landingAddr) external view returns (bool);

    /**
     * @notice Mapping bridge landing address to the relayer who fast-finished it on the destination chain.
     * @param landingAddr The bridge landing address.
     * @return The relayer who fast-finished it on the destination chain.
     */
    function landingFastFinisher(address landingAddr) external view returns (address);

    /**
     * @notice Mapping bridge landing address to a boolean indicating if the funds in the landing contract have been claimed.
     * @param landingAddr The bridge landing address.
     * @return Whether the funds in the landing contract have been claimed.
     */
    function landingClaimed(address landingAddr) external view returns (bool);

    /**
     * @notice Returns true if the invoice is expired.
     * @dev Invoice.expiresAt must be non-zero.
     * @param invoice  The invoice to check.
     * @return Whether the invoice has expired.
     */
    function isInvoiceExpired(Invoice calldata invoice) external view returns (bool);

    /**
     * @notice Returns true if the vault is expired.
     * @dev ReusableVaultParams.expiresAt must be non-zero.
     * @param params  The vault params to check.
     * @return Whether the vault has expired.
     */
    function isVaultExpired(ReusableVaultParams calldata params) external view returns (bool);

    /* ================ Admin ================ */

    /**
     * @notice Sets the pricer contract.
     * @param _pricer The pricer contract to set.
     */
    function setPricer(IKiraPayPricer _pricer) external;

    /**
     * @notice Sets the relayer address.
     * @param relayer The relayer address to set.
     * @param allowed Whether the relayer is allowed to use the gateway.
     */
    function setRelayer(address relayer, bool allowed) external;

    /**
     * @notice Sets the default slippage basis points.
     * @param _slippageBps The slippage basis points to set.
     */
    function setDefaultSlippageBps(uint256 _slippageBps) external;

    /**
     * @notice Sets the guardian address.
     * @dev Guardian can only pause — it cannot unpause or modify any other state.
     * @param _guardian The guardian address to set.
     */
    function setGuardian(address _guardian) external;

    /**
     * @notice Updates the EIP-712 invoice attestation signer.
     * @param signer New signer address (must not be zero).
     */
    function setAttestationSigner(address signer) external;

    /**
     * @notice Pauses all relayer-facing functions. Callable by owner or guardian for fast incident response.
     * @dev Refund functions remain callable while paused.
     */
    function pause() external;

    /**
     * @notice Unpauses the gateway. Only the owner (multisig) can unpause.
     */
    function unpause() external;

    /* ================ Invoice flow ================ */

    /**
     * @notice SOURCE CHAIN (or same-chain). Sweeps the invoice vault, optionally swaps,
     *         then bridges to the destination chain or delivers directly.
     * - Cross-chain: sets invoiceStates → PROCESSING; delivers to the KiraInvoice vault on the dest chain.
     * - Same-chain:  sets invoiceStates → COMPLETE; delivers directly to recipient.
     * @param invoice            The invoice being processed.
     * @param paymentToken       Token the payer deposited in the vault.
     * @param bridgeTokenOut     Token and amount to deliver on the destination chain (ignored for same-chain payments).
     * @param paymentTokenPrice  Signed price for paymentToken (used for slippage guard).
     * @param secondTokenPrice   Signed price for swapRoute.tokenOut:
     *                           cross-chain = bridgeTokenIn price, same-chain  = toToken price.
     * @param swapRoute          Swap from paymentToken → bridgeTokenIn (cross) or toToken (same-chain).
     *                           `swapRoute.tokenOut` must match the buy token (bridgeTokenIn or invoice.toToken).
     *                           Pass router = address(0) to skip swap.
     * @param bridgeExtraData    Bridge-specific parameters forwarded to KiraBridger.
     * @param attestation        ABI-encoded `(uint256 validBefore, bytes signature)` where `signature` is a 65-byte
     *                           ECDSA signature over EIP-712 `InvoiceAttestation(invoiceHash, validBefore)` by
     *                           `attestationSigner`. Require `block.timestamp <= validBefore`.
     */
    function processInvoice(
        Invoice calldata invoice,
        IERC20 paymentToken,
        TokenAmount calldata bridgeTokenOut,
        PriceData calldata paymentTokenPrice,
        PriceData calldata secondTokenPrice,
        SwapRoute calldata swapRoute,
        bytes calldata bridgeExtraData,
        bytes calldata attestation
    ) external;

    /**
     * @notice DESTINATION CHAIN. Relayer fronts invoice.toAmount of invoice.toToken immediately,
     *         without waiting for bridge settlement. The relayer is repaid at claimInvoice with the bridged funds.
     * @param invoice      The invoice to fast-finish. Must not be claimed or already fast-finished.
     * @param attestation  Same encoding as `processInvoice` attestation.
     */
    function fastFinishInvoice(Invoice calldata invoice, bytes calldata attestation) external;

    /**
     * @notice DESTINATION CHAIN. Pulls bridged funds from the invoice vault, then
     *         repays the fast-finisher (if any) or swaps and delivers to the recipient.
     * @param invoice              The invoice being claimed.
     * @param bridgeTokenOut       The token and amount the bridge delivered to the vault.
     * @param bridgeTokenOutPrice  Signed price for bridgeTokenOut.token.
     * @param toTokenPrice         Signed price for invoice.toToken.
     * @param swapRoute            Swap from bridgeToken → toToken; `tokenOut` must be invoice.toToken.
     *                             Pass router = address(0) to skip swap (requires bridgeToken == toToken).
     * @param attestation          Same encoding as `processInvoice` attestation.
     */
    function claimInvoice(
        Invoice calldata invoice,
        TokenAmount calldata bridgeTokenOut,
        PriceData calldata bridgeTokenOutPrice,
        PriceData calldata toTokenPrice,
        SwapRoute calldata swapRoute,
        bytes calldata attestation
    ) external;

    /**
     * @notice ANY CHAIN. Refunds all listed tokens from an expired invoice vault to invoice.refundAddress.
     * @dev NOT gated by whenNotPaused — refunds must remain callable even when the gateway is paused.
     *      If processInvoice has already set the state to PROCESSING, the bridge is in-flight;
     *      use the bridge's native refund mechanism instead.
     * @param invoice  The invoice to refund.
     * @param token    Token to sweep back to refundAddress (include address(0) for ETH).
     */
    function refundInvoice(Invoice calldata invoice, IERC20 token) external;

    /* ================ Vault flow ================ */

    /**
     * @notice SOURCE CHAIN. Sweeps the reusable vault, optionally swaps,
     *         then bridges to the destination chain or delivers directly.
     *         Reverts if the vault has expired (isVaultExpired returns true).
     * @dev The bridge recipient (landing address) is deterministic from BridgeLandingParams,
     *      so the relayer can compute it off-chain before calling.
     * @param params             Reusable vault params identifying the vault.
     * @param paymentToken       Token to sweep from the vault.
     * @param paidAmount         Exact amount to sweep from the vault, taken from the deposit event off-chain.
     *                           Pins the sweep to a single transfer event so concurrent deposits
     *                           from other payers remain in the vault for their own transfer event.
     *                           If swap is required, the paidAmount is the amountIn of the swap.
     * @param bridgeTokenOut     Token and amount to deliver on the destination chain.
     * @param relaySalt          Unique salt per transfer; prevents landing-address reuse.
     * @param paymentTokenPrice  Signed price for paymentToken.
     * @param secondTokenPrice   Signed price for swapRoute.tokenOut (must match that token).
     * @param swapRoute          Swap from paymentToken → bridgeTokenIn (or toToken for same-chain); set `tokenOut` accordingly.
     *                           When fees are active, swapRoute.amountIn remains the full paidAmount.
     *                           Fee is deducted on destination settlement from the gross destination amount:
     *                           fee = grossAmount * effectiveBps / 10_000, where effectiveBps is
     *                           routedFeeBps for any path involving a swap or bridge, baseFeeBps otherwise.
     * @param bridgeExtraData    Bridge-specific parameters forwarded to KiraBridger.
     * @param attestation        ABI-encoded `(uint256 validBefore, bytes signature)` where `signature` is a 65-byte
     *                           ECDSA signature over EIP-712 `VaultAttestation(paramHash, validBefore)` by
     *                           `attestationSigner`, with `paramHash = keccak256(abi.encode(params))`.
     *                           Require `block.timestamp <= validBefore`.
     */
    function processVaultTransfer(
        ReusableVaultParams calldata params,
        IERC20 paymentToken,
        uint256 paidAmount,
        TokenAmount calldata bridgeTokenOut,
        bytes32 relaySalt,
        PriceData calldata paymentTokenPrice,
        PriceData calldata secondTokenPrice,
        SwapRoute calldata swapRoute,
        bytes calldata bridgeExtraData,
        bytes calldata attestation
    ) external;

    /**
     * @notice DESTINATION CHAIN. Relayer fronts amountToDeliver of params.toToken immediately, without waiting for bridge settlement.
     *         The relayer is repaid at claimVaultTransfer with the bridged funds.
     * @param landing              Identifies the specific transfer.
     * @param params               Vault params that define the delivery target.
     * @param amountToDeliver      Amount of params.toToken the relayer delivers now.
     * @param bridgeTokenOutPrice  Signed price for bridgeTokenOut.token.
     * @param toTokenPrice         Signed price for params.toToken.
     * @param attestation          Same encoding as `processVaultTransfer` attestation.
     */
    function fastFinishVaultTransfer(
        BridgeLandingParams calldata landing,
        ReusableVaultParams calldata params,
        uint256 amountToDeliver,
        PriceData calldata bridgeTokenOutPrice,
        PriceData calldata toTokenPrice,
        bytes calldata attestation
    ) external;

    /**
     * @notice DESTINATION CHAIN. Deploys (or reuses) the bridge landing, pulls the
     *         bridged funds, then repays the fast-finisher or swaps and delivers.
     * @param landing              Identifies the specific transfer.
     * @param params               Vault params that define the delivery target.
     * @param bridgeTokenOutPrice  Signed price for landing.bridgeTokenOut.token.
     * @param toTokenPrice         Signed price for params.toToken.
     * @param swapRoute            Swap from bridgeToken → toToken; `tokenOut` must be params.toToken.
     *                             Pass router = address(0) to skip swap (requires bridgeToken == toToken).
     * @param attestation          Same encoding as `processVaultTransfer` attestation.
     */
    function claimVaultTransfer(
        BridgeLandingParams calldata landing,
        ReusableVaultParams calldata params,
        PriceData calldata bridgeTokenOutPrice,
        PriceData calldata toTokenPrice,
        SwapRoute calldata swapRoute,
        bytes calldata attestation
    ) external;

    /**
     * @notice ANY CHAIN. Refunds all listed tokens from an expired vault to params.refundAddress.
     * @dev NOT gated by whenNotPaused — refunds must remain callable even when the gateway is paused.
     *      Reverts with VaultNotExpired if isVaultExpired returns false.
     * @param params  The vault params.
     * @param tokens  Tokens to sweep back (include address(0) for native ETH).
     */
    function refundVault(ReusableVaultParams calldata params, IERC20[] calldata tokens) external;
}
