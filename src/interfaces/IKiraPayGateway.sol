// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.28;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {IKiraBridger} from "./IKiraBridger.sol";
import {IKiraInvoiceFactory} from "./IKiraInvoiceFactory.sol";
import {IKiraPayPricer} from "./IKiraPayPricer.sol";
import {IProtocolFeeManager} from "./IProtocolFeeManager.sol";
import {IKiraReusableVaultFactory} from "./IKiraReusableVaultFactory.sol";
import {IKiraSwapExecutor} from "./IKiraSwapExecutor.sol";
import {IKiraAccountRegistry} from "./IKiraAccountRegistry.sol";
import {
    Invoice,
    ProcessInvoiceParams,
    ClaimInvoiceParams,
    ProcessVaultTransferParams,
    ClaimVaultTransferParams,
    FastFinishVaultTransferParams,
    ReusableVaultParams,
    BridgeLandingParams
} from "../libraries/KiraPayTypes.sol";

/// @notice Status of an invoice (per chain).
/// @dev An invoice can have different statuses before and after bridging.
enum InvoiceState {
    UNSEEN,
    PROCESSING,
    COMPLETE
}

/// @notice Canonical payment lifecycle stage emitted by InvoiceLifecycleUpdated and VaultLifecycleUpdated.
/// @dev PROCESSED_SAME_CHAIN and PROCESSED_CROSS_CHAIN distinguish whether the source-chain settlement
///      completed immediately or initiated a bridge transfer that must be claimed on the destination chain.
enum PaymentLifecycleStage {
    PROCESSED_SAME_CHAIN,
    PROCESSED_CROSS_CHAIN,
    FAST_FINISHED,
    CLAIMED,
    REFUNDED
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
    error InsufficientBridgeOutput();
    error NotPaidAmount();
    error InvalidAttestation();
    error AttestationExpired();
    error AccountNotActive();
    error ZeroAttestationSigner();
    error ZeroAccountRegistry();
    error LandingVaultMismatch();
    error SurplusRecipientMismatch();
    error FeeTooHigh();
    error FeeManagerNotSet();

    /* ================ Events ================ */

    /// @dev finalCallSuccess semantics (applies to both lifecycle events):
    ///      - false: a final call was attempted and failed; funds fell back to recipientAddress.
    ///      - true: settlement completed without a revert. This can mean either:
    ///          (a) no final call was requested (finalCallData was empty), or
    ///          (b) a final call was executed successfully.
    ///      So `true` does not, by itself, prove that a final call occurred.
    ///      For REFUNDED stages, finalCallSuccess is always false.

    /// @notice Lifecycle event for invoice flows.
    /// @param invoiceHash EIP-712 hash identifying the invoice; consistent across all stages.
    /// @param stage       Lifecycle stage. PROCESSED_SAME_CHAIN means same-chain delivery is complete.
    ///                    PROCESSED_CROSS_CHAIN means a bridge transfer was initiated and must be claimed.
    /// @param accountId   Account identifier associated with this invoice flow.
    /// @param finalCallSuccess See semantics note above.
    /// @dev Can always derive the invoice address from the invoice hash.
    event InvoiceLifecycleUpdated(
        bytes32 indexed invoiceHash,
        PaymentLifecycleStage indexed stage,
        bytes32 indexed accountId,
        bool finalCallSuccess
    );

    /// @notice Lifecycle event for reusable-vault flows.
    /// @param vaultId   bytes32(uint256(uint160(vaultAddr))) — vault-level entity ID; consistent across all stages.
    /// @param stage     Lifecycle stage. PROCESSED_SAME_CHAIN / PROCESSED_CROSS_CHAIN follow the same semantics
    ///                  as InvoiceLifecycleUpdated.
    /// @param subflowId Transfer-level ID: bytes32(uint256(uint160(landingAddr))) for
    ///                  PROCESSED_SAME_CHAIN / PROCESSED_CROSS_CHAIN / FAST_FINISHED / CLAIMED.
    ///                  bytes32(0) for REFUNDED (vault-wide operation with no specific transfer).
    /// @param accountId Account identifier associated with this vault flow.
    /// @param finalCallSuccess See semantics note above.
    event VaultLifecycleUpdated(
        bytes32 indexed vaultId,
        PaymentLifecycleStage indexed stage,
        bytes32 indexed subflowId,
        bytes32 accountId,
        bool finalCallSuccess
    );
    /// @notice Emitted whenever a fee is collected during a settlement or fast-finish.
    event FeeCollected(address indexed token, uint256 protocolFee, uint256 overheadFee);
    event RelayerSet(address indexed relayer, bool allowed);
    event GuardianSet(address indexed oldGuardian, address indexed newGuardian);
    event GatewayPaused(address indexed by);
    event GatewayUnpaused(address indexed by);
    event AttestationSignerUpdated(address indexed oldSigner, address indexed newSigner);
    event PricerSet(address indexed oldPricer, address indexed newPricer);
    event DefaultSlippageBpsSet(uint256 indexed oldSlippageBps, uint256 indexed newSlippageBps);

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
     * @notice KiraAccountRegistry.
     */
    function accountRegistry() external view returns (IKiraAccountRegistry);

    /**
     * @notice Address whose EIP-712 signature authorises `Invoice` and reusable-vault settlement.
     */
    function attestationSigner() external view returns (address);

    /**
     * @notice EIP-712 digest the `attestationSigner` must sign for a given invoice and expiry.
     * @dev Used by off-chain integrators and tests; equals the hash passed to ECDSA @ OpenZeppelin-style signing.
     * @param maxOverheadFee Ceiling committed by the signer; on-chain `overheadFee` must not exceed this.
     */
    function getInvoiceAttestationDigest(Invoice calldata invoice, uint256 validBefore, uint256 maxOverheadFee)
        external
        view
        returns (bytes32);

    /**
     * @notice EIP-712 digest the `attestationSigner` must sign for given `ReusableVaultParams` and expiry.
     * @param maxOverheadFee Ceiling committed by the signer; on-chain `overheadFee` must not exceed this.
     */
    function getVaultAttestationDigest(ReusableVaultParams calldata params, uint256 validBefore, uint256 maxOverheadFee)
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
     * @notice Should only be called on the SOURCE CHAIN (or same-chain). Sweeps the invoice vault, optionally swaps,
     *         then bridges to the destination chain or delivers directly.
     * @param invoice The invoice being processed.
     * @param params    Bundled payment path: token swept from the vault, optional swap and bridge, signed prices, attestation.
     *                  See `ProcessInvoiceParams` natspec for field semantics.
     * @dev Settlement intent: invoices are amount-targeted. The system prioritizes delivering the
     *      invoice-stated `toAmount` to the recipient path (or fast-finisher repayment path), and
     *      protocol fee is then applied according to the active branch rules.
     * @dev There are three main paths for processing an invoice:
     *      Main Path 1 — SameChainSettlement (invoice.toChainId == block.chainid):
     *        - Step 1 (entry/state): processInvoice() settles on the same chain and sets
     *          invoice state UNSEEN -> COMPLETE.
     *        - Step 2 (settlement branches):
     *          a) NoFastFinisher:
     *             - NoSwap:
     *               - WithFinalCall: transfer toToken then execute final call.
     *               - NoFinalCall: direct transfer to recipient.
     *             - WithSwap:
     *               - WithFinalCall: swap paymentToken -> toToken, then execute final call.
     *               - NoFinalCall: swap, then transfer to recipient.
     *          b) FastFinisherPresent (ie. `fastFinishInvoice` has been called by the relayer before calling `processInvoice`):
     *             - NoSwap: repay fast-finisher in toToken; final call is skipped.
     *             - WithSwap: swap into toToken, repay fast-finisher; final call is skipped.
     *
     *      Main Path 2 — CrossChainBridgeThenClaim (no fast-finisher):
     *        - Step 1 (source entry/state): processInvoice() initiates bridging and sets
     *          invoice state UNSEEN -> PROCESSING.
     *        - Step 2 (source bridge branches):
     *          a) NoSwap: bridge paymentToken as bridgeTokenIn.
     *          b) WithSwap: swap paymentToken -> bridgeTokenIn, then bridge.
     *        - Step 3 (destination entry): claimInvoice() pulls bridged funds from invoice vault.
     *        - Step 4 (destination settlement branches):
     *          a) NoSwap:
     *             - WithFinalCall: deliver toToken via final call.
     *             - NoFinalCall: direct transfer to recipient.
     *          b) WithSwap:
     *             - WithFinalCall: swap bridged token -> toToken, then execute final call.
     *             - NoFinalCall: swap, then transfer to recipient.
     *
     *      Main Path 3 — CrossChainFastFinishThenRepay:
     *        - Step 1 (source chain): processInvoice() initiates the cross-chain bridge as in Main Path 2.
     *        - Step 2 (destination chain pre-settlement): fastFinishInvoice() fronts recipient delivery immediately.
     *          - WithFinalCall: relayer-funded delivery executes final call.
     *          - NoFinalCall: relayer-funded direct transfer.
     *        - Step 3 (destination final settlement): claimInvoice() repays the fast-finisher from bridged funds;
     *          swap/final-call branches are bypassed in this repayment path.
     */
    function processInvoice(Invoice calldata invoice, ProcessInvoiceParams calldata params) external;

    /**
     * @notice DESTINATION CHAIN. Relayer fronts invoice.toAmount of invoice.toToken immediately,
     *         without waiting for bridge settlement. The relayer is repaid at claimInvoice with the bridged funds.
     * @param invoice      The invoice to fast-finish. Must not be claimed or already fast-finished.
     * @param attestation  Same encoding as `processInvoice` attestation.
     * @param overheadFee  Swap and bridge fee estimate (in invoice.toToken) borne by the user.
     *                     Pass 0 for direct same-chain no-swap deliveries.
     *                     When non-zero, isRouted = true is used for protocol fee computation,
     *                     and overheadFee is added to the protocol fee before deducting from delivery.
     *                     Must keep protocolFee + overheadFee strictly less than invoice.toAmount.
     * @dev Fast-finish is supported for both same-chain and cross-chain invoices, with different expected sequencing:
     *      - Same-chain fast-finish: `fastFinishInvoice()` should be called before `processInvoice()`;
     *        repayment occurs in `processInvoice()` from source-side vault funds.
     *      - Cross-chain fast-finish: `fastFinishInvoice()` -> `processInvoice()` -> `claimInvoice()`;
     *        repayment occurs in `claimInvoice()` from bridged destination-side funds.
     * @dev Same-chain fast-finish is usually only economically meaningful when a swap is required or for
     *      thin/rare tokens where Kira relayer liquidity can provide faster fulfillment.
     */
    function fastFinishInvoice(Invoice calldata invoice, bytes calldata attestation, uint256 overheadFee) external;

    /**
     * @notice DESTINATION CHAIN. Pulls bridged funds from the invoice vault, then
     *         repays the fast-finisher (if any) or swaps and delivers to the recipient.
     * @dev Claim settlement cases:
     *      - FastFinisherPresent: repay fast-finisher in bridged token; swap/final-call are skipped; no protocol fee is collected.
     *      - NoFastFinisher + WithSwap: swap bridged token -> toToken, then settle with final-call/no-final-call per invoice data.
     *      - NoFastFinisher + NoSwap: direct toToken settlement with final-call/no-final-call per invoice data.
     * @param invoice              The invoice being claimed.
     * @param claimParams          Bundled claim inputs:
     *                             bridgeTokenOut, bridgeTokenOutPrice, toTokenPrice, swapRoute, and attestation.
     */
    function claimInvoice(Invoice calldata invoice, ClaimInvoiceParams calldata claimParams) external;

    /**
     * @notice Refunds all listed tokens from an expired invoice vault to invoice.refundAddress.
     * @dev Callable only after invoice expiry (`isInvoiceExpired(invoice) == true`).
     * @dev Chain/state cases:
     *      - Source chain of cross-chain invoices (`invoice.toChainId != block.chainid`):
     *        allowed when state is UNSEEN or PROCESSING; blocked only once COMPLETE.
     *      - Destination chain or same-chain invoices (`invoice.toChainId == block.chainid`):
     *        allowed only when state is UNSEEN. If a fast-finisher is recorded, the vault
     *        balance is routed to the fast-finisher as partial repayment instead of the payer.
     * @dev NOT gated by whenNotPaused — refunds remain callable while paused.
     * @dev Cross-chain bridge failures may return funds to the invoice vault (bridge refund address is the vault),
     *      so PROCESSING-state refunds on source chain can recover those returned funds to `invoice.refundAddress`.
     * @param invoice  The invoice to refund.
     * @param token    Token to sweep back to refundAddress (include address(0) for ETH).
     */
    function refundInvoice(Invoice calldata invoice, IERC20 token) external;

    /* ================ Vault flow ================ */

    /**
     * @notice SOURCE CHAIN. Sweeps the reusable vault, optionally swaps,
     *         then bridges to the destination chain or delivers directly.
     *         Reverts if the vault has expired (isVaultExpired returns true).
     * @dev Landing address = deterministic address of a minimal per-transfer vault (bridge landing clone)
     *      that temporarily holds bridged funds, preserving a non-custodial and safer settlement flow.
     * @dev There are three main paths for processing a vault transfer:
     *      Main Path 1 — VaultSameChainSettlement (vaultParams.toChainId == block.chainid):
     *        - Step 1 (entry/state): processVaultTransfer() settles on the same chain and marks
     *          the deterministic landing as claimed.
     *        - Step 2 (settlement branches):
     *          a) NoFastFinisher:
     *             - NoSwap:
     *               - WithFinalCall: deliver toToken via final call.
     *               - NoFinalCall: direct transfer to recipient.
     *             - WithSwap:
     *               - WithFinalCall: swap paymentToken -> toToken, then execute final call.
     *               - NoFinalCall: swap, then transfer to recipient.
     *          b) FastFinisherPresent (ie. `fastFinishVaultTransfer` has been called for this landing):
     *             - NoSwap: repay fast-finisher in toToken; final call is skipped in this repayment step.
     *             - WithSwap: swap into toToken, repay fast-finisher; final call is skipped in this repayment step.
     *
     *      Main Path 2 — VaultCrossChainBridgeThenClaim (no fast-finisher):
     *        - Step 1 (source entry/state): processVaultTransfer() initiates bridging and marks
     *          the deterministic landing as used.
     *        - Step 2 (source bridge branches):
     *          a) NoSwap: bridge paymentToken as bridgeTokenIn.
     *          b) WithSwap: swap paymentToken -> bridgeTokenIn, then bridge.
     *        - Step 3 (destination entry): claimVaultTransfer() deploys/reuses the landing clone and pulls bridged funds.
     *        - Step 4 (destination settlement branches):
     *          a) NoSwap:
     *             - WithFinalCall: deliver toToken via final call.
     *             - NoFinalCall: direct transfer to recipient.
     *          b) WithSwap:
     *             - WithFinalCall: swap bridged token -> toToken, then execute final call.
     *             - NoFinalCall: swap, then transfer to recipient.
     *
     *      Main Path 3 — VaultCrossChainFastFinishThenRepay:
     *        - Step 1 (source): processVaultTransfer() initiates the cross-chain bridge as in Main Path 2.
     *        - Step 2 (destination pre-settlement): fastFinishVaultTransfer() fronts recipient delivery immediately.
     *          - WithFinalCall: relayer-funded delivery executes final call.
     *          - NoFinalCall: relayer-funded direct transfer.
     *        - Step 3 (destination final settlement): claimVaultTransfer() repays the fast-finisher from bridged funds;
     *          swap/final-call branches are bypassed in this repayment path.
     *
     * @dev Settlement intent: reusable-vault transfers are balance/paid-amount driven. Whatever
     *      amount is actually swept from the vault for this call is consumed by the selected path
     *      (deliver/swap/bridge), and the resulting value is paid to the vault recipient path.
     * @param vaultParams        Reusable vault params identifying the vault.
     * @param processParams      Bundled transfer path inputs: swept token/amount, swap, bridge, and attestation.
     *                           See `ProcessVaultTransferParams` natspec for field semantics.
     */
    function processVaultTransfer(
        ReusableVaultParams calldata vaultParams,
        ProcessVaultTransferParams calldata processParams
    ) external;

    /**
     * @notice DESTINATION CHAIN. Relayer fronts amountToDeliver of params.toToken immediately, without waiting for bridge settlement.
     *         The relayer is repaid at claimVaultTransfer with the bridged funds.
     * @dev Fast-finish is supported for both same-chain and cross-chain vault transfers, with different expected sequencing:
     *      - Same-chain fast-finish: `fastFinishVaultTransfer()` should be called before `processVaultTransfer()`;
     *        repayment occurs in `processVaultTransfer()` from source-side vault funds.
     *      - Cross-chain fast-finish: `fastFinishVaultTransfer()` -> `processVaultTransfer()` -> `claimVaultTransfer()`;
     *        repayment occurs in `claimVaultTransfer()` from bridged destination-side funds.
     * @dev Same-chain fast-finish is usually only economically meaningful when a swap is required or for
     *      thin/rare tokens where Kira relayer liquidity can provide faster fulfillment.
     * @param landing              Identifies the specific transfer.
     * @param vaultParams          Vault params that define the delivery target.
     * @param fastFinishVaultTransferParams Bundled fast-finish inputs:
     *                                      amountToDeliver, bridgeTokenOutPrice, toTokenPrice, and attestation.
     */
    function fastFinishVaultTransfer(
        BridgeLandingParams calldata landing,
        ReusableVaultParams calldata vaultParams,
        FastFinishVaultTransferParams calldata fastFinishVaultTransferParams
    ) external;

    /**
     * @notice DESTINATION CHAIN. Deploys (or reuses) the bridge landing, pulls the
     *         bridged funds, then repays the fast-finisher or swaps and delivers.
     * @dev Claim settlement cases:
     *      - FastFinisherPresent: repay fast-finisher from bridged funds; swap/final-call branches are skipped; no protocol fee is collected.
     *      - NoFastFinisher + WithSwap: swap bridged token -> toToken, then settle with final-call/no-final-call per vault params.
     *      - NoFastFinisher + NoSwap: direct toToken settlement with final-call/no-final-call per vault params.
     * @param landing              Identifies the specific transfer.
     * @param vaultParams          Vault params that define the delivery target.
     * @param claimParams          Bundled claim path inputs: prices, optional swap route, and attestation.
     */
    function claimVaultTransfer(
        BridgeLandingParams calldata landing,
        ReusableVaultParams calldata vaultParams,
        ClaimVaultTransferParams calldata claimParams
    ) external;

    /**
     * @notice ANY CHAIN. Refunds an expired vault: repays fast-finishers for unclaimed landings,
     *         then sweeps remaining vault balances to params.refundAddress.
     * @dev NOT gated by whenNotPaused — refunds must remain callable even when the gateway is paused.
     *      Reverts with VaultNotExpired if the vault has not yet expired.
     * @param params   The vault params identifying the vault to refund.
     * @param tokens   Tokens to sweep from the vault to params.refundAddress (include address(0) for ETH).
     * @param landings BridgeLandingParams for each fast-finished but unclaimed cross-chain transfer.
     *                 Each landing.vaultAddr must match the vault derived from params (enforced on-chain).
     *                 Bridge funds held at each landing are pulled and forwarded to its fast-finisher.
     *                 Pass an empty array when there are no outstanding fast-finisher repayments.
     */
    function refundVault(
        ReusableVaultParams calldata params,
        IERC20[] calldata tokens,
        BridgeLandingParams[] calldata landings
    ) external;
}
