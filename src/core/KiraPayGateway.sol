// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.28;

import {Ownable} from "openzeppelin-contracts/contracts/access/Ownable.sol";
import {Clones} from "openzeppelin-contracts/contracts/proxy/Clones.sol";
import {ReentrancyGuardTransient} from "openzeppelin-contracts/contracts/utils/ReentrancyGuardTransient.sol";
import {EIP712} from "openzeppelin-contracts/contracts/utils/cryptography/EIP712.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

import {IKiraBridger} from "../interfaces/IKiraBridger.sol";
import {IKiraPayGateway, InvoiceState, PaymentLifecycleStage} from "../interfaces/IKiraPayGateway.sol";
import {IKiraAccountRegistry} from "../interfaces/IKiraAccountRegistry.sol";
import {IKiraPayPricer} from "../interfaces/IKiraPayPricer.sol";
import {IProtocolFeeManager} from "../interfaces/IProtocolFeeManager.sol";
import {IKiraSwapExecutor} from "../interfaces/IKiraSwapExecutor.sol";
import {IKiraBridgeLanding} from "../interfaces/IKiraBridgeLanding.sol";
import {IKiraInvoice} from "../interfaces/IKiraInvoice.sol";
import {IKiraReusableVault} from "../interfaces/IKiraReusableVault.sol";
import {IKiraInvoiceFactory} from "../interfaces/IKiraInvoiceFactory.sol";
import {IKiraReusableVaultFactory} from "../interfaces/IKiraReusableVaultFactory.sol";
import {KiraBridgeLanding} from "./KiraBridgeLanding.sol";
import {KiraGatewayLib} from "../libraries/KiraGatewayLib.sol";
import {TokenUtils, TokenAmount} from "../libraries/TokenUtils.sol";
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

/**
 * @author KIRA Technologies Limited
 * @notice Central orchestrator for Kira invoice and reusable vault payment flows.
 *
 * WARNING: Never approve tokens directly to this contract. Never transfer
 * tokens to this contract as a standalone transaction. Such tokens can be
 * stolen by anyone. Users should only interact by sending funds to a vault address.
 */
contract KiraPayGateway is IKiraPayGateway, EIP712, Ownable, ReentrancyGuardTransient {
    using KiraGatewayLib for KiraGatewayLib.GatewayConfig;

    /* ================ EIP-712 (attestation) ================ */

    /// @dev keccak256("InvoiceAttestation(bytes32 invoiceHash,uint256 validBefore,uint256 maxOverheadFee)")
    bytes32 private constant INVOICE_ATTESTATION_TYPEHASH =
        keccak256("InvoiceAttestation(bytes32 invoiceHash,uint256 validBefore,uint256 maxOverheadFee)");

    /// @dev keccak256("VaultAttestation(bytes32 paramHash,uint256 validBefore,uint256 maxOverheadFee)")
    bytes32 private constant VAULT_ATTESTATION_TYPEHASH =
        keccak256("VaultAttestation(bytes32 paramHash,uint256 validBefore,uint256 maxOverheadFee)");

    /* ================ State ================ */

    // --- Immutables ---

    /// @notice KiraBridgeLanding implementation deployed at construction.
    ///         All landing clones share this bytecode; each clone is bound to this gateway via
    ///         `KiraBridgeLanding.GATEWAY` set in that implementation's constructor.
    address public immutable BRIDGE_LANDING_IMPL;

    // --- Contracts ---

    IKiraSwapExecutor private immutable EXECUTOR;
    IKiraInvoiceFactory private immutable INVOICE_FACTORY;
    IKiraReusableVaultFactory private immutable VAULT_FACTORY;
    IKiraBridger private immutable KIRA_BRIDGER;
    IProtocolFeeManager private immutable PROTOCOL_FEE_MANAGER;
    IKiraAccountRegistry private immutable ACCOUNT_REGISTRY;

    /// @notice IKiraPayPricer — validates signed price data.
    IKiraPayPricer public pricer;

    /// @notice Address authorised to sign EIP-712 attestations.
    address public attestationSigner;

    /// @notice Default maximum slippage in basis points applied to all swap validations.
    uint256 public defaultSlippageBps;

    // --- Access control ---

    /// @notice Paused state of the gateway.
    bool public paused;
    /// @notice Guardian address. Can call pause() for fast incident response.
    /// @dev Cannot unpause or touch any funds. Safe to be a hot wallet or monitoring bot.
    address public guardian;
    mapping(address => bool) public isRelayer;

    // --- Invoice state (per chain) ---

    /// Mapping invoice hash to its state.
    /// Source chain: UNSEEN → PROCESSING after processInvoice.
    /// Dest chain (or same-chain): UNSEEN → COMPLETE after claimInvoice / processInvoice.
    mapping(bytes32 => InvoiceState) public invoiceStates;

    /// Mapping invoice hash to the relayer who fast-finished it on the destination chain.
    /// address(0) = not fast-finished.
    mapping(bytes32 => address) public invoiceFastFinisher;

    // --- Reusable vault state (per chain) ---

    /// Mapping bridge landing address to a boolean indicating if it has been used.
    /// Source chain: prevents the same relay salt of a vault from initiating two bridge transfers.
    mapping(address => bool) public bridgeLandingUsed;

    /// Mapping bridge landing address to the relayer who fast-finished it on the destination chain.
    mapping(address => address) public landingFastFinisher;

    /// Mapping bridge landing address to a boolean indicating if the funds in the landing contract have been claimed.
    mapping(address => bool) public landingClaimed;

    /* ================ Constructor ================ */

    /**
     * @param _owner              Owner that controls infra settings.
     * @param _executor           KiraSwapExecutor — handles swaps and final-call delivery.
     * @param _pricer             IKiraPayPricer — validates signed price data.
     * @param _invoiceFactory     IKiraInvoiceFactory — deploys invoice vault clones.
     * @param _vaultFactory       IKiraReusableVaultFactory — deploys reusable vault clones.
     * @param _kiraBridger        IKiraBridger — routes outbound bridge transfers.
     * @param _accountRegistry    Registry used to verify `accountId` is active.
     * @param _attestationSigner  Signs EIP-712 attestations.
     * @param _defaultSlippageBps Default maximum slippage in basis points.
     */
    constructor(
        address _owner,
        IKiraSwapExecutor _executor,
        IKiraPayPricer _pricer,
        IKiraInvoiceFactory _invoiceFactory,
        IKiraReusableVaultFactory _vaultFactory,
        IKiraBridger _kiraBridger,
        IProtocolFeeManager _protocolFeeManager,
        IKiraAccountRegistry _accountRegistry,
        address _attestationSigner,
        uint256 _defaultSlippageBps
    ) EIP712("KiraPayGateway", "1") Ownable(_owner) {
        require(address(_executor) != address(0), InvalidRecipient());
        require(address(_pricer) != address(0), InvalidRecipient());
        require(address(_invoiceFactory) != address(0), InvalidRecipient());
        require(address(_vaultFactory) != address(0), InvalidRecipient());
        require(address(_kiraBridger) != address(0), InvalidRecipient());
        require(address(_accountRegistry) != address(0), ZeroAccountRegistry());
        require(_attestationSigner != address(0), ZeroAttestationSigner());
        require(_defaultSlippageBps <= 10_000, SlippageTooHigh());

        // Deploy the KiraBridgeLanding implementation.
        BRIDGE_LANDING_IMPL = address(new KiraBridgeLanding());

        EXECUTOR = _executor;
        INVOICE_FACTORY = _invoiceFactory;
        VAULT_FACTORY = _vaultFactory;
        KIRA_BRIDGER = _kiraBridger;
        PROTOCOL_FEE_MANAGER = _protocolFeeManager;
        ACCOUNT_REGISTRY = _accountRegistry;
        pricer = _pricer;
        attestationSigner = _attestationSigner;
        defaultSlippageBps = _defaultSlippageBps;
    }

    /* ================ Modifiers ================ */

    modifier onlyRelayer() {
        _onlyRelayer();
        _;
    }
    modifier onlyOwnerOrGuardian() {
        _onlyOwnerOrGuardian();
        _;
    }
    modifier whenNotPaused() {
        _whenNotPaused();
        _;
    }

    function _onlyRelayer() internal view {
        require(isRelayer[msg.sender], NotRelayer());
    }

    function _onlyOwnerOrGuardian() internal view {
        require(msg.sender == owner() || msg.sender == guardian, NotOwnerOrGuardian());
    }

    function _whenNotPaused() internal view {
        require(!paused, ContractPaused());
    }

    /* ================ Admin ================ */

    /// @inheritdoc IKiraPayGateway
    function setPricer(IKiraPayPricer _pricer) external onlyOwner {
        require(address(_pricer) != address(0), InvalidRecipient());
        address oldPricer = address(pricer);
        pricer = _pricer;
        emit PricerSet(oldPricer, address(_pricer));
    }

    /// @inheritdoc IKiraPayGateway
    function setRelayer(address relayer, bool allowed) external onlyOwner {
        require(relayer != address(0), InvalidRecipient());
        isRelayer[relayer] = allowed;
        emit RelayerSet(relayer, allowed);
    }

    /// @inheritdoc IKiraPayGateway
    function setDefaultSlippageBps(uint256 _slippageBps) external onlyOwner {
        require(_slippageBps <= 10_000, SlippageTooHigh());
        uint256 oldSlippageBps = defaultSlippageBps;
        defaultSlippageBps = _slippageBps;
        emit DefaultSlippageBpsSet(oldSlippageBps, _slippageBps);
    }

    /// @inheritdoc IKiraPayGateway
    function setGuardian(address _guardian) external onlyOwner {
        emit GuardianSet(guardian, _guardian);
        guardian = _guardian;
    }

    /// @inheritdoc IKiraPayGateway
    function setAttestationSigner(address signer) external onlyOwner {
        require(signer != address(0), ZeroAttestationSigner());
        emit AttestationSignerUpdated(attestationSigner, signer);
        attestationSigner = signer;
    }

    /// @inheritdoc IKiraPayGateway
    function pause() external onlyOwnerOrGuardian {
        paused = true;
        emit GatewayPaused(msg.sender);
    }

    /// @inheritdoc IKiraPayGateway
    function unpause() external onlyOwner {
        paused = false;
        emit GatewayUnpaused(msg.sender);
    }

    /* ================ View — immutables ================ */

    function executor() external view returns (IKiraSwapExecutor) {
        return EXECUTOR;
    }

    function invoiceFactory() external view returns (IKiraInvoiceFactory) {
        return INVOICE_FACTORY;
    }

    function vaultFactory() external view returns (IKiraReusableVaultFactory) {
        return VAULT_FACTORY;
    }

    function kiraBridger() external view returns (IKiraBridger) {
        return KIRA_BRIDGER;
    }

    function protocolFeeManager() external view returns (IProtocolFeeManager) {
        return PROTOCOL_FEE_MANAGER;
    }

    function accountRegistry() external view returns (IKiraAccountRegistry) {
        return ACCOUNT_REGISTRY;
    }

    /* ================ Invoice flow ================ */

    /// @inheritdoc IKiraPayGateway
    function processInvoice(Invoice calldata invoice, ProcessInvoiceParams calldata params)
        external
        onlyRelayer
        whenNotPaused
        nonReentrant
    {
        // Validate the invoice and attestation.
        (bytes32 invoiceHash, uint256 maxOverheadFee) = _validateInvoiceAttestation(invoice, params.attestation);
        require(params.overheadFee <= maxOverheadFee, FeeTooHigh());
        require(invoiceStates[invoiceHash] == InvoiceState.UNSEEN, InvoiceAlreadyProcessed());
        require(!isInvoiceExpired(invoice), InvoiceExpired());

        // Deploy invoice if not yet deployed; sweep payment token to gateway.
        (IKiraInvoice invoiceVault, uint256 availableAmount) =
            _createAndSweepInvoice(invoice, params.paymentToken, payable(address(this)));
        require(availableAmount > 0, ZeroAmount());

        KiraGatewayLib.GatewayConfig memory cfg = _gatewayCfg();
        uint256 paymentTokenConsumed;
        bool finalCallSuccess;
        bool isSameChain = invoice.toChainId == block.chainid;

        // If the route requires more input than the vault balance, pull the difference from the
        // relayer atomically so downstream logic sees a fully-funded availableAmount.
        // totalNeeded: with swap → swapRoute.amountIn; same-chain no-swap → invoice.toAmount;
        //              cross-chain no-swap → bridgeAmountIn.
        uint256 totalNeeded = params.swapRoute.router != address(0)
            ? params.swapRoute.amountIn
            : (isSameChain ? invoice.toAmount : params.bridgeAmountIn);
        if (totalNeeded > availableAmount) {
            uint256 gap = totalNeeded - availableAmount;
            TokenUtils.transferFrom(params.paymentToken, msg.sender, address(this), gap);
            availableAmount += gap;
        }

        if (isSameChain) {
            //------ SAME CHAIN PAYMENT ------//

            // Set the invoice as complete.
            invoiceStates[invoiceHash] = InvoiceState.COMPLETE;

            // Prepare the parameters for `processInvoiceSameChain`.
            KiraGatewayLib.ProcessInvoiceSameChainParams memory sameChainParams =
                KiraGatewayLib.ProcessInvoiceSameChainParams({
                    paymentToken: params.paymentToken,
                    fastFinisher: invoiceFastFinisher[invoiceHash],
                    paymentTokenPrice: params.paymentTokenPrice,
                    secondTokenPrice: params.secondTokenPrice,
                    swapRoute: params.swapRoute,
                    availableAmount: availableAmount,
                    overheadFee: params.overheadFee
                });

            // Process the invoice on the same chain.
            (paymentTokenConsumed, finalCallSuccess) = cfg.processInvoiceSameChain(invoice, sameChainParams);
        } else {
            //------ CROSS-CHAIN PAYMENT ------//

            // Set the invoice as processing.
            invoiceStates[invoiceHash] = InvoiceState.PROCESSING;

            // Prepare the parameters for `processInvoiceCrossChain`.
            KiraGatewayLib.ProcessInvoiceCrossChainParams memory crossChainParams =
                KiraGatewayLib.ProcessInvoiceCrossChainParams({
                    flowId: invoiceHash,
                    invoiceVaultAddr: address(invoiceVault),
                    paymentToken: params.paymentToken,
                    bridgeTokenOut: TokenAmount({
                        token: params.bridgeTokenOut.token, amount: params.bridgeTokenOut.amount
                    }),
                    bridgeAmountIn: params.bridgeAmountIn,
                    paymentTokenPrice: params.paymentTokenPrice,
                    secondTokenPrice: params.secondTokenPrice,
                    swapRoute: params.swapRoute,
                    bridgeExtraData: params.bridgeExtraData,
                    availableAmount: availableAmount
                });

            // Process the invoice to bridge the tokens to the destination chain.
            (paymentTokenConsumed, finalCallSuccess) = cfg.processInvoiceCrossChain(invoice, crossChainParams);
        }

        // Return any surplus payment tokens to the refund address.
        uint256 surplus = availableAmount - paymentTokenConsumed;
        if (surplus > 0) {
            TokenUtils.transfer(params.paymentToken, payable(invoice.refundAddress), surplus);
        }

        emit InvoiceLifecycleUpdated(
            invoiceHash,
            isSameChain ? PaymentLifecycleStage.PROCESSED_SAME_CHAIN : PaymentLifecycleStage.PROCESSED_CROSS_CHAIN,
            invoice.accountId,
            finalCallSuccess
        );
    }

    /// @inheritdoc IKiraPayGateway
    function fastFinishInvoice(Invoice calldata invoice, bytes calldata attestation, uint256 overheadFee)
        external
        onlyRelayer
        whenNotPaused
        nonReentrant
    {
        // Validate the invoice and attestation.
        (bytes32 invoiceHash, uint256 maxOverheadFee) = _validateInvoiceAttestation(invoice, attestation);
        require(overheadFee <= maxOverheadFee, FeeTooHigh());
        require(invoice.toChainId == block.chainid, WrongChain());
        require(!isInvoiceExpired(invoice), InvoiceExpired());
        require(invoiceStates[invoiceHash] != InvoiceState.COMPLETE, InvoiceAlreadyClaimed());
        require(invoiceFastFinisher[invoiceHash] == address(0), InvoiceAlreadyFastFinished());

        // Set the relayer who fast-finished the invoice.
        invoiceFastFinisher[invoiceHash] = msg.sender;

        // Pull exactly toAmount from relayer and deliver to recipient.
        TokenUtils.transferFrom(invoice.toToken, msg.sender, address(this), invoice.toAmount);
        KiraGatewayLib.GatewayConfig memory cfg = _gatewayCfg();

        // fastFinish is always a cross-chain settlement — isRouted is always true.
        uint256 netAmount =
            cfg.collectFeeFromGateway(invoice.toToken, invoice.toAmount, true, invoice.accountId, overheadFee);

        // Deliver the funds to the recipient or to the payment handler.
        bool finalCallSuccess = cfg.deliver(invoice.toToken, invoice.recipientAddress, invoice.finalCallData, netAmount);

        emit InvoiceLifecycleUpdated(
            invoiceHash, PaymentLifecycleStage.FAST_FINISHED, invoice.accountId, finalCallSuccess
        );
    }

    /// @inheritdoc IKiraPayGateway
    function claimInvoice(Invoice calldata invoice, ClaimInvoiceParams calldata claimParams)
        external
        onlyRelayer
        whenNotPaused
        nonReentrant
    {
        // Validate the invoice and attestation.
        (bytes32 invoiceHash, uint256 maxOverheadFee) = _validateInvoiceAttestation(invoice, claimParams.attestation);
        require(claimParams.overheadFee <= maxOverheadFee, FeeTooHigh());
        require(invoice.toChainId == block.chainid, WrongChain());
        require(invoiceStates[invoiceHash] != InvoiceState.COMPLETE, InvoiceAlreadyClaimed());

        // Set the invoice as complete.
        invoiceStates[invoiceHash] = InvoiceState.COMPLETE;

        // Deploy vault if not yet deployed; sweep bridged token to gateway.
        (, uint256 availableAmount) =
            _createAndSweepInvoice(invoice, claimParams.bridgeTokenOut.token, payable(address(this)));
        require(availableAmount > 0, NothingToClaim());

        // Prepare the parameters for `claimInvoiceBridged`.
        KiraGatewayLib.ClaimInvoiceBridgedParams memory bridgedClaimParams = KiraGatewayLib.ClaimInvoiceBridgedParams({
            bridgeTokenOut: TokenAmount({
                token: claimParams.bridgeTokenOut.token, amount: claimParams.bridgeTokenOut.amount
            }),
            fastFinisher: invoiceFastFinisher[invoiceHash],
            availableAmount: availableAmount,
            overheadFee: claimParams.overheadFee
        });

        // Claim the invoice
        (uint256 paymentTokenConsumed, bool finalCallSuccess) = _gatewayCfg()
            .claimInvoiceBridged(
                invoice,
                bridgedClaimParams,
                claimParams.bridgeTokenOutPrice,
                claimParams.toTokenPrice,
                claimParams.swapRoute
            );

        // Transfer any surplus bridged tokens to the refund address.
        uint256 surplus = availableAmount - paymentTokenConsumed;
        if (surplus > 0) {
            TokenUtils.transfer(claimParams.bridgeTokenOut.token, payable(invoice.refundAddress), surplus);
        }

        emit InvoiceLifecycleUpdated(invoiceHash, PaymentLifecycleStage.CLAIMED, invoice.accountId, finalCallSuccess);
    }

    /// @inheritdoc IKiraPayGateway
    function refundInvoice(Invoice calldata invoice, IERC20 token) external nonReentrant {
        // Validate the invoice.
        KiraGatewayLib.validateInvoice(invoice);
        require(isInvoiceExpired(invoice), InvoiceNotExpired());
        bytes32 invoiceHash = _hashInvoice(invoice);

        if (invoice.toChainId != block.chainid) {
            // Call from the source chain for cross-chain payments: allow refund if invoice was never processed (UNSEEN) or if the
            // bridge was initiated but the bridge protocol refunded the tokens back to the invoice vault
            // (PROCESSING). COMPLETE is the only terminal state that blocks a refund.
            require(invoiceStates[invoiceHash] != InvoiceState.COMPLETE, InvoiceAlreadyProcessed());
        } else {
            // Call from the destination chain or same chain payments: only allow refund if the invoice was never
            // processed (UNSEEN).
            require(invoiceStates[invoiceHash] == InvoiceState.UNSEEN, InvoiceAlreadyProcessed());
        }

        // If a fast-finisher is owed repayment, route the vault balance to them
        // as partial recovery instead of the original payer.
        address refundTo =
            invoiceFastFinisher[invoiceHash] != address(0) ? invoiceFastFinisher[invoiceHash] : invoice.refundAddress;

        // Sweep the tokens from the invoice vault.
        _createAndSweepInvoice(invoice, token, payable(refundTo));

        emit InvoiceLifecycleUpdated(invoiceHash, PaymentLifecycleStage.REFUNDED, invoice.accountId, false);
    }

    /* ================ Vault flow ================ */

    /// @inheritdoc IKiraPayGateway
    function processVaultTransfer(
        ReusableVaultParams calldata vaultParams,
        ProcessVaultTransferParams calldata processParams
    ) external onlyRelayer whenNotPaused nonReentrant {
        // Validate the vault and attestation.
        uint256 maxOverheadFee = _validateVaultAttestation(vaultParams, processParams.attestation);
        require(processParams.overheadFee <= maxOverheadFee, FeeTooHigh());
        require(processParams.paidAmount > 0, ZeroAmount());
        require(!isVaultExpired(vaultParams), VaultExpired());

        // Deploy vault if not yet deployed
        IKiraReusableVault reusableVault = VAULT_FACTORY.createReusableVault(vaultParams);

        // Compute landing address and guard against landing replay.
        bytes32 _salt = KiraGatewayLib.landingSalt(
            address(reusableVault),
            processParams.relaySalt,
            processParams.bridgeTokenOut.token,
            processParams.bridgeTokenOut.amount,
            block.chainid
        );
        address landingAddr = KiraGatewayLib.landingAddressFromSalt(BRIDGE_LANDING_IMPL, _salt);

        // Sweep the paidAmount from the vault.
        uint256 availableAmount = reusableVault.sweep(
            vaultParams, processParams.paymentToken, payable(address(this)), processParams.paidAmount
        );
        require(availableAmount == processParams.paidAmount, NotPaidAmount());

        bool isSameChain = vaultParams.toChainId == block.chainid;

        // If the route requires more input than the swept amount, pull the difference from the
        // relayer atomically so downstream logic sees a fully-funded availableAmount.
        // totalNeeded: with swap → swapRoute.amountIn; same-chain no-swap → paidAmount (no-op);
        //              cross-chain no-swap → bridgeAmountIn (exact source-side bridge input).
        uint256 totalNeeded = processParams.swapRoute.router != address(0)
            ? processParams.swapRoute.amountIn
            : (isSameChain ? processParams.paidAmount : processParams.bridgeAmountIn);
        if (totalNeeded > availableAmount) {
            uint256 gap = totalNeeded - availableAmount;
            TokenUtils.transferFrom(processParams.paymentToken, msg.sender, address(this), gap);
            availableAmount += gap;
        }

        KiraGatewayLib.GatewayConfig memory cfg = _gatewayCfg();
        bool finalCallSuccess;

        if (isSameChain) {
            //------ SAME CHAIN PAYMENT ------//

            // Landing must not be claimed yet.
            require(!landingClaimed[landingAddr], LandingAlreadyClaimed());

            // Set the landing as claimed.
            landingClaimed[landingAddr] = true;

            // Prepare the parameters for `processVaultTransferSameChain`.
            KiraGatewayLib.ProcessVaultTransferSameChainParams memory sameChainParams =
                KiraGatewayLib.ProcessVaultTransferSameChainParams({
                    paymentToken: processParams.paymentToken,
                    fastFinisher: landingFastFinisher[landingAddr],
                    paymentTokenPrice: processParams.paymentTokenPrice,
                    secondTokenPrice: processParams.secondTokenPrice,
                    swapRoute: processParams.swapRoute,
                    availableAmount: availableAmount,
                    overheadFee: processParams.overheadFee
                });

            // Process the vault transfer on the same chain.
            finalCallSuccess = cfg.processVaultTransferSameChain(vaultParams, sameChainParams);
        } else {
            //------ CROSS-CHAIN PAYMENT --//

            // overheadFee is recovered at claim time via claim
            require(processParams.overheadFee == 0, FeeTooHigh());

            // Landing must not be used yet.
            require(!bridgeLandingUsed[landingAddr], LandingAlreadyUsed());

            // Set the landing as used.
            bridgeLandingUsed[landingAddr] = true;

            uint256 paymentTokenConsumed;

            // Prepare the parameters for `processVaultTransferCrossChain`.
            KiraGatewayLib.ProcessVaultTransferCrossChainParams memory crossChainParams =
                KiraGatewayLib.ProcessVaultTransferCrossChainParams({
                    flowId: bytes32(uint256(uint160(landingAddr))),
                    paymentToken: processParams.paymentToken,
                    bridgeTokenOut: TokenAmount({
                        token: processParams.bridgeTokenOut.token, amount: processParams.bridgeTokenOut.amount
                    }),
                    landingAddr: landingAddr,
                    paymentTokenPrice: processParams.paymentTokenPrice,
                    secondTokenPrice: processParams.secondTokenPrice,
                    swapRoute: processParams.swapRoute,
                    bridgeExtraData: processParams.bridgeExtraData,
                    availableAmount: availableAmount
                });

            // Process the vault transfer on the cross-chain.
            (paymentTokenConsumed, finalCallSuccess) = cfg.processVaultTransferCrossChain(vaultParams, crossChainParams);
        }

        emit VaultLifecycleUpdated(
            bytes32(uint256(uint160(address(reusableVault)))),
            isSameChain ? PaymentLifecycleStage.PROCESSED_SAME_CHAIN : PaymentLifecycleStage.PROCESSED_CROSS_CHAIN,
            bytes32(uint256(uint160(landingAddr))),
            vaultParams.accountId,
            finalCallSuccess
        );
    }

    /// @inheritdoc IKiraPayGateway
    function fastFinishVaultTransfer(
        BridgeLandingParams calldata landing,
        ReusableVaultParams calldata vaultParams,
        FastFinishVaultTransferParams calldata fastFinishParams
    ) external onlyRelayer whenNotPaused nonReentrant {
        // Validate the vault and attestation.
        uint256 maxOverheadFee = _validateVaultAttestation(vaultParams, fastFinishParams.attestation);
        require(fastFinishParams.overheadFee <= maxOverheadFee, FeeTooHigh());
        require(!isVaultExpired(vaultParams), VaultExpired());
        require(vaultParams.toChainId == block.chainid, WrongChain());
        require(landing.vaultAddr == VAULT_FACTORY.getReusableVaultAddress(vaultParams), LandingVaultMismatch());

        // Validate the landing.
        (address landingAddr,) = KiraGatewayLib.landingAddress(BRIDGE_LANDING_IMPL, landing);
        require(!landingClaimed[landingAddr], LandingAlreadyClaimed());
        require(landingFastFinisher[landingAddr] == address(0), LandingAlreadyFastFinished());

        // Validate that amountToDeliver is at least the price-derived minimum.
        require(
            address(fastFinishParams.bridgeTokenOutPrice.token) == address(landing.bridgeTokenOut.token),
            TokenMismatch()
        );
        require(address(fastFinishParams.toTokenPrice.token) == address(vaultParams.toToken), TokenMismatch());

        KiraGatewayLib.GatewayConfig memory cfg = _gatewayCfg();

        // Validate the minimum delivery amount.
        cfg.validateMinDelivery(
            fastFinishParams.bridgeTokenOutPrice,
            fastFinishParams.toTokenPrice,
            landing.bridgeTokenOut.amount,
            fastFinishParams.amountToDeliver
        );

        // Set the relayer who fast-finished the landing.
        landingFastFinisher[landingAddr] = msg.sender;

        // Pull toToken from relayer and deliver to recipient.
        TokenUtils.transferFrom(vaultParams.toToken, msg.sender, address(this), fastFinishParams.amountToDeliver);

        uint256 netAmount = cfg.collectFeeFromGateway(
            vaultParams.toToken,
            fastFinishParams.amountToDeliver,
            true,
            vaultParams.accountId,
            fastFinishParams.overheadFee
        );

        // Deliver the funds to the recipient or to the payment handler.
        bool finalCallSuccess =
            cfg.deliver(vaultParams.toToken, vaultParams.toAddress, vaultParams.finalCallData, netAmount);

        emit VaultLifecycleUpdated(
            bytes32(uint256(uint160(landing.vaultAddr))),
            PaymentLifecycleStage.FAST_FINISHED,
            bytes32(uint256(uint160(landingAddr))),
            vaultParams.accountId,
            finalCallSuccess
        );
    }

    /// @inheritdoc IKiraPayGateway
    function claimVaultTransfer(
        BridgeLandingParams calldata landing,
        ReusableVaultParams calldata vaultParams,
        ClaimVaultTransferParams calldata claimParams
    ) external onlyRelayer whenNotPaused nonReentrant {
        // Validate the landing and attestation.
        {
            uint256 maxOverheadFee = _validateVaultAttestation(vaultParams, claimParams.attestation);
            require(claimParams.overheadFee <= maxOverheadFee, FeeTooHigh());
        }
        require(vaultParams.toChainId == block.chainid, WrongChain());
        require(landing.vaultAddr == VAULT_FACTORY.getReusableVaultAddress(vaultParams), LandingVaultMismatch());

        // Validate the landing
        address landingAddr;
        {
            bytes32 salt;
            (landingAddr, salt) = KiraGatewayLib.landingAddress(BRIDGE_LANDING_IMPL, landing);
            require(!landingClaimed[landingAddr], LandingAlreadyClaimed());
            landingClaimed[landingAddr] = true;

            // Deploy landing clone if not yet deployed.
            if (landingAddr.code.length == 0) {
                Clones.cloneDeterministic(BRIDGE_LANDING_IMPL, salt);
            }
        }
        // Get the deliver token.
        IERC20 deliverToken = landing.bridgeTokenOut.token;

        // Pull the full balance of bridged tokens from landing to gateway.
        uint256 bridgedAmount = IKiraBridgeLanding(payable(landingAddr)).pull(deliverToken);
        require(bridgedAmount > 0, NothingToClaim());

        // Claim the transfer.
        bool finalCallSuccess = _gatewayCfg()
            .claimVaultTransferBridged(
                vaultParams,
                deliverToken,
                landingFastFinisher[landingAddr],
                bridgedAmount,
                landing.bridgeTokenOut.amount,
                claimParams.bridgeTokenOutPrice,
                claimParams.toTokenPrice,
                claimParams.swapRoute,
                claimParams.overheadFee
            );

        emit VaultLifecycleUpdated(
            bytes32(uint256(uint160(landing.vaultAddr))),
            PaymentLifecycleStage.CLAIMED,
            bytes32(uint256(uint160(landingAddr))),
            vaultParams.accountId,
            finalCallSuccess
        );
    }

    /// @inheritdoc IKiraPayGateway
    function refundVault(
        ReusableVaultParams calldata params,
        IERC20[] calldata tokens,
        BridgeLandingParams[] calldata landings
    ) external nonReentrant {
        KiraGatewayLib.validateVaultParams(params);
        require(isVaultExpired(params), VaultNotExpired());

        IKiraReusableVault reusableVault = VAULT_FACTORY.createReusableVault(params);
        address vaultAddr = address(reusableVault);
        address refundAddress = params.refundAddress;

        // Same-chain fast-finish recovery
        bool toTokenSwept;
        uint256 remaining;
        for (uint256 i; i < landings.length;) {
            BridgeLandingParams calldata landing = landings[i];
            if (landing.sourceChainId == block.chainid) {
                require(landing.vaultAddr == vaultAddr, LandingVaultMismatch());
                if (!toTokenSwept) {
                    remaining = reusableVault.sweep(params, params.toToken, payable(address(this)), 0);
                    toTokenSwept = true;
                    if (remaining == 0) break;
                }

                (address landingAddr,) = KiraGatewayLib.landingAddress(BRIDGE_LANDING_IMPL, landing);
                address ff = landingFastFinisher[landingAddr];
                if (ff != address(0) && !landingClaimed[landingAddr]) {
                    landingClaimed[landingAddr] = true;
                    uint256 repay =
                        remaining < landing.bridgeTokenOut.amount ? remaining : landing.bridgeTokenOut.amount;
                    TokenUtils.transfer(params.toToken, payable(ff), repay);
                    remaining -= repay;
                    if (remaining == 0) break;
                }
            }
            unchecked {
                ++i;
            }
        }
        // Sweep the remaining toToken to the refund address
        if (toTokenSwept && remaining > 0) {
            TokenUtils.transfer(params.toToken, payable(refundAddress), remaining);
        }

        // Sweep each vault token balance to the refund address, skipping params.toToken if
        // already handled in the fast-finisher pass above
        for (uint256 i; i < tokens.length;) {
            IERC20 token = tokens[i];
            if (!(toTokenSwept && address(token) == address(params.toToken))) {
                reusableVault.sweep(params, token, payable(refundAddress), 0);
            }
            unchecked {
                ++i;
            }
        }

        emit VaultLifecycleUpdated(
            bytes32(uint256(uint160(vaultAddr))), PaymentLifecycleStage.REFUNDED, bytes32(0), params.accountId, false
        );
    }

    /* ================ View functions ================ */

    /// @inheritdoc IKiraPayGateway
    function isInvoiceExpired(Invoice calldata invoice) public view returns (bool) {
        return block.timestamp >= invoice.expiresAt;
    }

    /// @inheritdoc IKiraPayGateway
    function isVaultExpired(ReusableVaultParams calldata params) public view returns (bool) {
        return block.timestamp >= params.expiresAt;
    }

    /// @inheritdoc IKiraPayGateway
    function getInvoiceAttestationDigest(Invoice calldata invoice, uint256 validBefore, uint256 maxOverheadFee)
        external
        view
        returns (bytes32)
    {
        bytes32 invoiceHash = _hashInvoice(invoice);
        bytes32 th = INVOICE_ATTESTATION_TYPEHASH;
        bytes32 structHash;
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            mstore(ptr, th)
            mstore(add(ptr, 0x20), invoiceHash)
            mstore(add(ptr, 0x40), validBefore)
            mstore(add(ptr, 0x60), maxOverheadFee)
            structHash := keccak256(ptr, 0x80)
        }
        return _hashTypedDataV4(structHash);
    }

    /// @inheritdoc IKiraPayGateway
    function getVaultAttestationDigest(ReusableVaultParams calldata params, uint256 validBefore, uint256 maxOverheadFee)
        external
        view
        returns (bytes32)
    {
        bytes32 paramHash = _hashVaultParams(params);
        bytes32 th = VAULT_ATTESTATION_TYPEHASH;
        bytes32 structHash;
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            mstore(ptr, th)
            mstore(add(ptr, 0x20), paramHash)
            mstore(add(ptr, 0x40), validBefore)
            mstore(add(ptr, 0x60), maxOverheadFee)
            structHash := keccak256(ptr, 0x80)
        }
        return _hashTypedDataV4(structHash);
    }

    /* ================ Internal functions ================ */

    /**
     * @notice Relayer invoice paths: EIP-712 attestation, active `accountId`, then basic invoice field checks.
     * @dev Runs before other business logic so relayers cannot settle unsigned invoices.
     */
    function _validateInvoiceAttestation(Invoice calldata invoice, bytes calldata attestation)
        internal
        view
        returns (bytes32 invoiceHash, uint256 maxOverheadFee)
    {
        KiraGatewayLib.validateInvoice(invoice);
        invoiceHash = _hashInvoice(invoice);
        uint256 validBefore;
        bytes memory sig;
        (validBefore, maxOverheadFee, sig) = abi.decode(attestation, (uint256, uint256, bytes));
        _verifyAttestation(
            INVOICE_ATTESTATION_TYPEHASH, invoiceHash, invoice.accountId, validBefore, maxOverheadFee, sig
        );
    }

    /**
     * @notice Relayer vault paths: EIP-712 attestation, active `accountId`, then basic vault field checks.
     * @dev Runs before other business logic so relayers cannot settle unsigned vault params.
     */
    function _validateVaultAttestation(ReusableVaultParams calldata params, bytes calldata attestation)
        internal
        view
        returns (uint256 maxOverheadFee)
    {
        KiraGatewayLib.validateVaultParams(params);
        uint256 validBefore;
        bytes memory sig;
        (validBefore, maxOverheadFee, sig) = abi.decode(attestation, (uint256, uint256, bytes));
        _verifyAttestation(
            VAULT_ATTESTATION_TYPEHASH, _hashVaultParams(params), params.accountId, validBefore, maxOverheadFee, sig
        );
    }

    /// @notice Hash the invoice.
    function _hashInvoice(Invoice calldata invoice) internal pure returns (bytes32) {
        return keccak256(abi.encode(invoice));
    }

    /// @notice Hash the vault params.
    function _hashVaultParams(ReusableVaultParams calldata params) internal pure returns (bytes32) {
        return keccak256(abi.encode(params));
    }

    /// @notice Create and sweep the invoice.
    function _createAndSweepInvoice(Invoice calldata invoice, IERC20 token, address payable to)
        internal
        returns (IKiraInvoice invoiceVault, uint256 sweptAmount)
    {
        invoiceVault = INVOICE_FACTORY.createInvoice(invoice);
        sweptAmount = invoiceVault.sweep(invoice, token, to);
    }

    /// @dev Shared EIP-712 sig check + digest verification used by both invoice and vault paths.
    function _verifyAttestation(
        bytes32 typeHash,
        bytes32 entityHash,
        bytes32 accountId,
        uint256 validBefore,
        uint256 maxOverheadFee,
        bytes memory sig
    ) private view {
        require(sig.length == 65, InvalidAttestation());
        require(block.timestamp <= validBefore, AttestationExpired());
        bytes32 structHash;
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            mstore(ptr, typeHash)
            mstore(add(ptr, 0x20), entityHash)
            mstore(add(ptr, 0x40), validBefore)
            mstore(add(ptr, 0x60), maxOverheadFee)
            structHash := keccak256(ptr, 0x80)
        }
        bytes32 digest = _hashTypedDataV4(structHash);
        KiraGatewayLib.verifyAttestation(digest, sig, attestationSigner);
        require(ACCOUNT_REGISTRY.isActive(accountId), AccountNotActive());
    }

    /// @notice Snapshot of executor, pricer, bridger, and slippage for `KiraGatewayLib` helpers.
    function _gatewayCfg() private view returns (KiraGatewayLib.GatewayConfig memory cfg) {
        cfg.executor = EXECUTOR;
        cfg.pricer = pricer;
        cfg.kiraBridger = KIRA_BRIDGER;
        cfg.feeManager = PROTOCOL_FEE_MANAGER;
        cfg.defaultSlippageBps = defaultSlippageBps;
    }

    /* ================ Receive ================ */

    /// @notice Accept native ETH from bridge or sweeps.
    receive() external payable {}
}
