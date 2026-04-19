// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {Ownable} from "openzeppelin-contracts/contracts/access/Ownable.sol";
import {Clones} from "openzeppelin-contracts/contracts/proxy/Clones.sol";
import {ReentrancyGuardTransient} from "openzeppelin-contracts/contracts/utils/ReentrancyGuardTransient.sol";
import {ECDSA} from "openzeppelin-contracts/contracts/utils/cryptography/ECDSA.sol";
import {EIP712} from "openzeppelin-contracts/contracts/utils/cryptography/EIP712.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

import {IKiraBridger} from "../interfaces/IKiraBridger.sol";
import {IKiraPayGateway, InvoiceState} from "../interfaces/IKiraPayGateway.sol";
import {IKiraUserRegistry} from "../interfaces/IKiraUserRegistry.sol";
import {IKiraPayPricer, PriceData} from "../interfaces/IKiraPayPricer.sol";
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
import "../libraries/KiraPayTypes.sol";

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

    /// @dev keccak256("InvoiceAttestation(bytes32 invoiceHash,uint256 validBefore)")
    bytes32 private constant INVOICE_ATTESTATION_TYPEHASH =
        keccak256("InvoiceAttestation(bytes32 invoiceHash,uint256 validBefore)");

    /// @dev keccak256("VaultAttestation(bytes32 paramHash,uint256 validBefore)")
    bytes32 private constant VAULT_ATTESTATION_TYPEHASH =
        keccak256("VaultAttestation(bytes32 paramHash,uint256 validBefore)");

    /* ================ State ================ */

    // --- Immutables ---

    /// @notice KiraBridgeLanding implementation deployed at construction.
    ///         All landing clones share this bytecode; each clone is bound to this gateway via
    ///         `KiraBridgeLanding.GATEWAY` set in that implementation’s constructor (see
    ///         `docs/bridge-landing-gateway-binding.md`).
    address public immutable BRIDGE_LANDING_IMPL;

    // --- Contracts ---

    /// @notice KiraSwapExecutor — handles swaps and final-call delivery.
    IKiraSwapExecutor public immutable executor;
    /// @notice IKiraPayPricer — validates signed price data.
    IKiraPayPricer public pricer;
    /// @notice IKiraInvoiceFactory — deploys invoice vault clones.
    IKiraInvoiceFactory public immutable invoiceFactory;
    /// @notice IKiraReusableVaultFactory — deploys reusable vault clones.
    IKiraReusableVaultFactory public immutable vaultFactory;
    /// @notice IKiraBridger — routes outbound bridge transfers.
    IKiraBridger public immutable kiraBridger;
    IProtocolFeeManager public immutable protocolFeeManager;
    /// @notice Registry for onboarded merchants — used to require `UserStatus.Active` on invoice settlement.
    IKiraUserRegistry public immutable userRegistry;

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
     * @param _owner             Owner that controls infra settings.
     * @param _executor          KiraSwapExecutor — handles swaps and final-call delivery.
     * @param _pricer            IKiraPayPricer — validates signed price data.
     * @param _invoiceFactory    IKiraInvoiceFactory — deploys invoice vault clones.
     * @param _vaultFactory      IKiraReusableVaultFactory — deploys reusable vault clones.
     * @param _kiraBridger       IKiraBridger — routes outbound bridge transfers.
     * @param _userRegistry              Registry used to verify `userId` is active.
     * @param _attestationSigner  Signs EIP-712 attestations.
     * @param _defaultSlippageBps        Default maximum slippage in basis points.
     */
    constructor(
        address _owner,
        IKiraSwapExecutor _executor,
        IKiraPayPricer _pricer,
        IKiraInvoiceFactory _invoiceFactory,
        IKiraReusableVaultFactory _vaultFactory,
        IKiraBridger _kiraBridger,
        IProtocolFeeManager _protocolFeeManager,
        IKiraUserRegistry _userRegistry,
        address _attestationSigner,
        uint256 _defaultSlippageBps
    ) EIP712("KiraPayGateway", "1") Ownable(_owner) {
        require(address(_executor) != address(0), InvalidRecipient());
        require(address(_pricer) != address(0), InvalidRecipient());
        require(address(_invoiceFactory) != address(0), InvalidRecipient());
        require(address(_vaultFactory) != address(0), InvalidRecipient());
        require(address(_kiraBridger) != address(0), InvalidRecipient());
        require(address(_userRegistry) != address(0), ZeroUserRegistry());
        require(_attestationSigner != address(0), ZeroAttestationSigner());
        require(_defaultSlippageBps <= 10_000, SlippageTooHigh());

        // Deploy the KiraBridgeLanding implementation.
        BRIDGE_LANDING_IMPL = address(new KiraBridgeLanding());

        executor = _executor;
        pricer = _pricer;
        invoiceFactory = _invoiceFactory;
        vaultFactory = _vaultFactory;
        kiraBridger = _kiraBridger;
        protocolFeeManager = _protocolFeeManager;
        userRegistry = _userRegistry;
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
        pricer = _pricer;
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
        defaultSlippageBps = _slippageBps;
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

    /* ================ Invoice flow ================ */

    /// @inheritdoc IKiraPayGateway
    function processInvoice(
        Invoice calldata invoice,
        IERC20 paymentToken,
        TokenAmount calldata bridgeTokenOut,
        PriceData calldata paymentTokenPrice,
        PriceData calldata secondTokenPrice,
        SwapRoute calldata swapRoute,
        bytes calldata bridgeExtraData,
        bytes calldata attestation
    ) external onlyRelayer whenNotPaused nonReentrant {
        bytes32 invoiceHash = _validateInvoiceAttestation(invoice, attestation);
        require(invoiceStates[invoiceHash] == InvoiceState.UNSEEN, InvoiceAlreadyProcessed());
        require(!isInvoiceExpired(invoice), InvoiceExpired());

        // Deploy vault if not yet deployed; sweep payment token to gateway.
        IKiraInvoice invoiceVault = invoiceFactory.createInvoice(invoice);
        uint256 availableAmount = invoiceVault.sweep(invoice, paymentToken, payable(address(this)));
        require(availableAmount > 0, ZeroAmount());

        //------ SAME CHAIN PAYMENT --//

        uint256 paymentTokenConsumed;
        bool finalCallSuccess;

        if (invoice.toChainId == block.chainid) {
            (paymentTokenConsumed, finalCallSuccess) = _processInvoiceSameChain(
                invoice, invoiceHash, paymentToken, paymentTokenPrice, secondTokenPrice, swapRoute, availableAmount
            );
        } else {
            (paymentTokenConsumed, finalCallSuccess) = _processInvoiceCrossChain(
                invoice,
                invoiceHash,
                address(invoiceVault),
                paymentToken,
                bridgeTokenOut,
                paymentTokenPrice,
                secondTokenPrice,
                swapRoute,
                bridgeExtraData,
                availableAmount
            );
        }

        uint256 surplus = availableAmount - paymentTokenConsumed;
        if (surplus > 0) {
            TokenUtils.transfer(paymentToken, payable(invoice.refundAddress), surplus);
        }

        InvoiceState processedState =
            invoice.toChainId == block.chainid ? InvoiceState.COMPLETE : InvoiceState.PROCESSING;
        emit InvoiceProcessed(invoiceHash, address(invoiceVault), processedState, finalCallSuccess);
    }

    /// @inheritdoc IKiraPayGateway
    function fastFinishInvoice(Invoice calldata invoice, bytes calldata attestation)
        external
        onlyRelayer
        whenNotPaused
        nonReentrant
    {
        bytes32 invoiceHash = _validateInvoiceAttestation(invoice, attestation);
        require(invoice.toChainId == block.chainid, WrongChain());
        require(!isInvoiceExpired(invoice), InvoiceExpired());
        require(invoiceStates[invoiceHash] != InvoiceState.COMPLETE, InvoiceAlreadyClaimed());
        require(invoiceFastFinisher[invoiceHash] == address(0), InvoiceAlreadyFastFinished());

        // Set the relayer who fast-finished the invoice.
        invoiceFastFinisher[invoiceHash] = msg.sender;

        // Pull exactly toAmount from relayer and deliver to recipient.
        TokenUtils.transferFrom(invoice.toToken, msg.sender, address(this), invoice.toAmount);
        uint256 netAmount = _collectFeeFromGateway(invoice.toToken, invoice.toAmount, true, invoice.userId);
        KiraGatewayLib.GatewayConfig memory cfg = _gatewayCfg();
        bool finalCallSuccess = cfg.deliver(invoice.toToken, invoice.recipientAddress, invoice.finalCallData, netAmount);

        emit InvoiceFastFinished(invoiceHash, msg.sender, finalCallSuccess);
    }

    /// @inheritdoc IKiraPayGateway
    function claimInvoice(
        Invoice calldata invoice,
        TokenAmount calldata bridgeTokenOut,
        PriceData calldata bridgeTokenOutPrice,
        PriceData calldata toTokenPrice,
        SwapRoute calldata swapRoute,
        bytes calldata attestation
    ) external onlyRelayer whenNotPaused nonReentrant {
        bytes32 invoiceHash = _validateInvoiceAttestation(invoice, attestation);
        require(invoice.toChainId == block.chainid, WrongChain());
        require(invoiceStates[invoiceHash] != InvoiceState.COMPLETE, InvoiceAlreadyClaimed());

        // Set the invoice as complete.
        invoiceStates[invoiceHash] = InvoiceState.COMPLETE;

        // Deploy vault if not yet deployed; sweep bridged token to gateway.
        IKiraInvoice invoiceVault = invoiceFactory.createInvoice(invoice);
        uint256 availableAmount = invoiceVault.sweep(invoice, bridgeTokenOut.token, payable(address(this)));
        require(availableAmount > 0, NothingToClaim());

        KiraGatewayLib.GatewayConfig memory cfg = _gatewayCfg();

        address fastFinisher = invoiceFastFinisher[invoiceHash];
        uint256 paymentTokenConsumed;
        bool finalCallSuccess;

        if (fastFinisher != address(0)) {
            // Repay the relayer who fast-finished (full bridged balance swept from the vault).
            TokenUtils.transfer(bridgeTokenOut.token, payable(fastFinisher), invoice.toAmount);
            paymentTokenConsumed = invoice.toAmount;
        } else if (swapRoute.router != address(0)) {
            //------ WITH SWAP ------//

            require(address(swapRoute.tokenIn) == address(bridgeTokenOut.token), TokenMismatch());
            require(address(swapRoute.tokenOut) == address(invoice.toToken), TokenMismatch());

            (, finalCallSuccess) = cfg.handleSwapAndFinalCall(
                bridgeTokenOutPrice,
                toTokenPrice,
                swapRoute,
                availableAmount,
                invoice.recipientAddress,
                invoice.toAmount,
                invoice.finalCallData,
                true,
                true, // collect fee
                invoice.userId
            );
            paymentTokenConsumed = swapRoute.amountIn;
        } else {
            //------ NO SWAP ------//

            require(address(bridgeTokenOut.token) == address(invoice.toToken), TokenMismatch());
            uint256 netAmount = _collectFeeFromGateway(invoice.toToken, invoice.toAmount, true, invoice.userId);
            finalCallSuccess = cfg.deliver(invoice.toToken, invoice.recipientAddress, invoice.finalCallData, netAmount);
            paymentTokenConsumed = invoice.toAmount;
        }

        // Transfer any surplus bridged tokens to the refund address.
        uint256 surplus = availableAmount - paymentTokenConsumed;
        if (surplus > 0) {
            TokenUtils.transfer(bridgeTokenOut.token, payable(invoice.refundAddress), surplus);
        }

        emit InvoiceClaimed(invoiceHash, msg.sender, finalCallSuccess);
    }

    /// @inheritdoc IKiraPayGateway
    function refundInvoice(Invoice calldata invoice, IERC20 token) external nonReentrant {
        _validateInvoice(invoice);
        require(isInvoiceExpired(invoice), InvoiceNotExpired());
        bytes32 invoiceHash = keccak256(abi.encode(invoice));

        if (invoice.toChainId != block.chainid) {
            // Source chain: allow refund if invoice was never processed (UNSEEN) or if the
            // bridge was initiated but the bridge protocol refunded the tokens back to the invoice vault
            // (PROCESSING). COMPLETE is the only terminal state that blocks a refund.
            require(invoiceStates[invoiceHash] != InvoiceState.COMPLETE, InvoiceAlreadyProcessed());
        } else {
            // Destination chain (or same-chain): only allow refund if the invoice was never
            // processed (UNSEEN).
            require(invoiceStates[invoiceHash] == InvoiceState.UNSEEN, InvoiceAlreadyProcessed());
        }

        IKiraInvoice invoiceVault = invoiceFactory.createInvoice(invoice);
        invoiceVault.sweep(invoice, token, payable(invoice.refundAddress));

        emit InvoiceRefunded(invoiceHash, invoice.refundAddress);
    }

    /* ================ Vault flow ================ */

    /// @inheritdoc IKiraPayGateway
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
    ) external onlyRelayer whenNotPaused nonReentrant {
        _validateVaultAttestation(params, attestation);
        require(paidAmount > 0, ZeroAmount());
        require(!isVaultExpired(params), VaultExpired());

        // Deploy vault if not yet deployed
        IKiraReusableVault reusableVault = vaultFactory.createReusableVault(params);
        address vaultAddr = address(reusableVault);

        // Compute landing address and guard against landing replay.
        address landingAddr = _landingAddressFromSalt(
            _landingSalt(vaultAddr, relaySalt, bridgeTokenOut.token, bridgeTokenOut.amount, block.chainid)
        );

        // Sweep the paidAmount from the vault.
        uint256 availableAmount = reusableVault.sweep(params, paymentToken, payable(address(this)), paidAmount);
        require(availableAmount == paidAmount, NotPaidAmount());
        //------ SAME CHAIN PAYMENT --//

        bool finalCallSuccess;

        if (params.toChainId == block.chainid) {
            finalCallSuccess = _processVaultTransferSameChain(
                params, paymentToken, landingAddr, paymentTokenPrice, secondTokenPrice, swapRoute, availableAmount
            );
        } else {
            //------ CROSS-CHAIN PAYMENT --//

            uint256 paymentTokenConsumed;
            (paymentTokenConsumed, finalCallSuccess) = _processVaultTransferCrossChain(
                params,
                paymentToken,
                bridgeTokenOut,
                landingAddr,
                paymentTokenPrice,
                secondTokenPrice,
                swapRoute,
                bridgeExtraData,
                availableAmount
            );
            // Return any surplus payment tokens to the refund address.
            uint256 surplus = availableAmount - paymentTokenConsumed;
            if (surplus > 0) {
                TokenUtils.transfer(paymentToken, payable(params.refundAddress), surplus);
            }
        }

        emit VaultTransferProcessed(vaultAddr, landingAddr, relaySalt);
    }

    /// @inheritdoc IKiraPayGateway
    function fastFinishVaultTransfer(
        BridgeLandingParams calldata landing,
        ReusableVaultParams calldata params,
        uint256 amountToDeliver,
        PriceData calldata bridgeTokenOutPrice,
        PriceData calldata toTokenPrice,
        bytes calldata attestation
    ) external onlyRelayer whenNotPaused nonReentrant {
        _validateVaultAttestation(params, attestation);
        require(params.toChainId == block.chainid, WrongChain());
        (address landingAddr,) = _landingAddress(landing);
        require(!landingClaimed[landingAddr], LandingAlreadyClaimed());
        require(landingFastFinisher[landingAddr] == address(0), LandingAlreadyFastFinished());

        // Validate that amountToDeliver is at least the price-derived minimum.
        require(address(bridgeTokenOutPrice.token) == address(landing.bridgeTokenOut.token), TokenMismatch());
        require(address(toTokenPrice.token) == address(params.toToken), TokenMismatch());
        KiraGatewayLib.GatewayConfig memory cfg = _gatewayCfg();
        cfg.validateMinDelivery(bridgeTokenOutPrice, toTokenPrice, landing.bridgeTokenOut.amount, amountToDeliver);

        // Set the relayer who fast-finished the landing.
        landingFastFinisher[landingAddr] = msg.sender;

        // Pull toToken from relayer and deliver to recipient.
        TokenUtils.transferFrom(params.toToken, msg.sender, address(this), amountToDeliver);
        uint256 netAmount = _collectFeeFromGateway(params.toToken, amountToDeliver, true, params.userId);
        bool finalCallSuccess = cfg.deliver(params.toToken, params.toAddress, params.finalCallData, netAmount);

        emit VaultTransferFastFinished(landingAddr, msg.sender, finalCallSuccess);
    }

    /// @inheritdoc IKiraPayGateway
    function claimVaultTransfer(
        BridgeLandingParams calldata landing,
        ReusableVaultParams calldata params,
        PriceData calldata bridgeTokenOutPrice,
        PriceData calldata toTokenPrice,
        SwapRoute calldata swapRoute,
        bytes calldata attestation
    ) external onlyRelayer whenNotPaused nonReentrant {
        _validateVaultAttestation(params, attestation);
        require(params.toChainId == block.chainid, WrongChain());
        (address landingAddr, bytes32 salt) = _landingAddress(landing);
        require(!landingClaimed[landingAddr], LandingAlreadyClaimed());
        landingClaimed[landingAddr] = true;

        // Deploy landing clone if not yet deployed.
        if (landingAddr.code.length == 0) {
            Clones.cloneDeterministic(BRIDGE_LANDING_IMPL, salt);
        }

        IERC20 deliverToken = landing.bridgeTokenOut.token;

        // Pull the full balance of bridged tokens from landing to gateway.
        uint256 bridgedAmount = IKiraBridgeLanding(payable(landingAddr)).pull(deliverToken);
        require(bridgedAmount > 0, NothingToClaim());

        KiraGatewayLib.GatewayConfig memory cfg = _gatewayCfg();

        bool finalCallSuccess;

        address fastFinisher = landingFastFinisher[landingAddr];
        if (fastFinisher != address(0)) {
            // Repay the relayer who fast-finished.
            TokenUtils.transfer(deliverToken, payable(fastFinisher), bridgedAmount);
        } else if (swapRoute.router != address(0)) {
            //------ WITH SWAP ------//

            require(address(swapRoute.tokenIn) == address(deliverToken), TokenMismatch());
            require(address(swapRoute.tokenOut) == address(params.toToken), TokenMismatch());
            require(swapRoute.amountIn == bridgedAmount, NotPaidAmount());

            (, finalCallSuccess) = cfg.handleSwapAndFinalCall(
                bridgeTokenOutPrice,
                toTokenPrice,
                swapRoute,
                bridgedAmount,
                params.toAddress,
                0, // 0 = defer to gateway's computed slippage floor (defaultSlippageBps)
                params.finalCallData,
                false,
                true, // collect fee
                params.userId
            );
        } else {
            //------ NO SWAP ------//

            require(address(deliverToken) == address(params.toToken), TokenMismatch());
            uint256 netAmount = _collectFeeFromGateway(params.toToken, bridgedAmount, true, params.userId);
            finalCallSuccess = cfg.deliver(deliverToken, params.toAddress, params.finalCallData, netAmount);
        }

        emit VaultTransferClaimed(landingAddr, msg.sender, finalCallSuccess);
    }

    /// @inheritdoc IKiraPayGateway
    function refundVault(ReusableVaultParams calldata params, IERC20[] calldata tokens) external nonReentrant {
        _validateVaultParams(params);
        require(isVaultExpired(params), VaultNotExpired());

        IKiraReusableVault reusableVault = vaultFactory.createReusableVault(params);
        address vaultAddr = address(reusableVault);
        uint256 n = tokens.length;
        for (uint256 i = 0; i < n; ++i) {
            reusableVault.sweep(params, tokens[i], payable(params.refundAddress), 0);
        }

        emit VaultRefunded(vaultAddr, params.refundAddress);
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
    function getInvoiceAttestationDigest(Invoice calldata invoice, uint256 validBefore)
        external
        view
        returns (bytes32)
    {
        bytes32 invoiceHash = keccak256(abi.encode(invoice));
        bytes32 structHash = keccak256(abi.encode(INVOICE_ATTESTATION_TYPEHASH, invoiceHash, validBefore));
        return _hashTypedDataV4(structHash);
    }

    /// @inheritdoc IKiraPayGateway
    function getVaultAttestationDigest(ReusableVaultParams calldata params, uint256 validBefore)
        external
        view
        returns (bytes32)
    {
        bytes32 paramHash = keccak256(abi.encode(params));
        bytes32 structHash = keccak256(abi.encode(VAULT_ATTESTATION_TYPEHASH, paramHash, validBefore));
        return _hashTypedDataV4(structHash);
    }

    /* ================ Internal functions ================ */

    /**
     * @notice Relayer invoice paths: EIP-712 attestation, active `userId`, then basic invoice field checks.
     * @dev Runs before other business logic so relayers cannot settle unsigned invoices.
     */
    function _validateInvoiceAttestation(Invoice calldata invoice, bytes calldata attestation)
        internal
        view
        returns (bytes32 invoiceHash)
    {
        _validateInvoice(invoice);

        (uint256 validBefore, bytes memory sig) = abi.decode(attestation, (uint256, bytes));
        require(sig.length == 65, InvalidAttestation());
        require(block.timestamp <= validBefore, AttestationExpired());

        invoiceHash = keccak256(abi.encode(invoice));
        bytes32 structHash = keccak256(abi.encode(INVOICE_ATTESTATION_TYPEHASH, invoiceHash, validBefore));
        bytes32 digest = _hashTypedDataV4(structHash);
        address recovered = ECDSA.recover(digest, sig);
        require(recovered == attestationSigner, InvalidAttestation());

        require(userRegistry.isActive(invoice.userId), UserNotActive());
    }

    /**
     * @notice Relayer vault paths: EIP-712 attestation, active `userId`, then basic vault field checks.
     * @dev Runs before other business logic so relayers cannot settle unsigned vault params.
     */
    function _validateVaultAttestation(ReusableVaultParams calldata params, bytes calldata attestation) internal view {
        _validateVaultParams(params);

        (uint256 validBefore, bytes memory sig) = abi.decode(attestation, (uint256, bytes));
        require(sig.length == 65, InvalidAttestation());
        require(block.timestamp <= validBefore, AttestationExpired());

        bytes32 paramHash = keccak256(abi.encode(params));
        bytes32 structHash = keccak256(abi.encode(VAULT_ATTESTATION_TYPEHASH, paramHash, validBefore));
        bytes32 digest = _hashTypedDataV4(structHash);
        address recovered = ECDSA.recover(digest, sig);
        require(recovered == attestationSigner, InvalidAttestation());

        require(userRegistry.isActive(params.userId), UserNotActive());
    }

    /// @notice Snapshot of executor, pricer, bridger, and slippage for `KiraGatewayLib` helpers.
    function _gatewayCfg() private view returns (KiraGatewayLib.GatewayConfig memory cfg) {
        cfg.executor = executor;
        cfg.pricer = pricer;
        cfg.kiraBridger = kiraBridger;
        cfg.defaultSlippageBps = defaultSlippageBps;
    }

    /// @notice Validates the invoice parameters.
    function _validateInvoice(Invoice calldata invoice) internal pure {
        require(invoice.recipientAddress != address(0), InvalidRecipient());
        require(invoice.refundAddress != address(0), InvalidRecipient());
        require(invoice.toAmount > 0, ZeroAmount());
        require(invoice.expiresAt != 0, InvalidExpiry());
    }

    /// @notice Validates the reusable vault parameters.
    function _validateVaultParams(ReusableVaultParams calldata params) internal pure {
        require(params.toAddress != address(0), InvalidRecipient());
        require(params.refundAddress != address(0), InvalidRecipient());
        require(params.expiresAt != 0, InvalidExpiry());
    }

    /// @notice Processes the invoice same chain.
    function _processInvoiceSameChain(
        Invoice calldata invoice,
        bytes32 invoiceHash,
        IERC20 paymentToken,
        PriceData calldata paymentTokenPrice,
        PriceData calldata secondTokenPrice,
        SwapRoute calldata swapRoute,
        uint256 availableAmount
    ) private returns (uint256 paymentTokenConsumed, bool finalCallSuccess) {
        require(address(paymentToken) == address(invoice.toToken) || swapRoute.router != address(0), TokenMismatch());
        KiraGatewayLib.GatewayConfig memory cfg = _gatewayCfg();

        // Set the invoice as complete.
        invoiceStates[invoiceHash] = InvoiceState.COMPLETE;

        // Pay back the fast-finisher if applicable.
        address fastFinisher = invoiceFastFinisher[invoiceHash];
        address deliveryTarget = fastFinisher != address(0) ? fastFinisher : invoice.recipientAddress;
        bytes memory finalCallData = fastFinisher != address(0) ? bytes("") : invoice.finalCallData;

        if (swapRoute.router != address(0)) {
            require(address(swapRoute.tokenIn) == address(paymentToken), TokenMismatch());
            require(address(swapRoute.tokenOut) == address(invoice.toToken), TokenMismatch());

            (, finalCallSuccess) = cfg.handleSwapAndFinalCall(
                paymentTokenPrice,
                secondTokenPrice,
                swapRoute,
                availableAmount,
                deliveryTarget,
                invoice.toAmount,
                finalCallData,
                true,
                fastFinisher == address(0),
                invoice.userId
            );
            paymentTokenConsumed = swapRoute.amountIn;
        } else {
            uint256 netAmount = invoice.toAmount;
            if (fastFinisher == address(0)) {
                netAmount = _collectFeeFromGateway(invoice.toToken, invoice.toAmount, false, invoice.userId);
            }
            // Deliver to the fast-finisher (repayment) or the invoice owner.
            finalCallSuccess = cfg.deliver(invoice.toToken, deliveryTarget, finalCallData, netAmount);
            paymentTokenConsumed = invoice.toAmount;
        }
    }

    /// @notice Processes the invoice cross chain.
    function _processInvoiceCrossChain(
        Invoice calldata invoice,
        bytes32 invoiceHash,
        address invoiceVaultAddr,
        IERC20 paymentToken,
        TokenAmount calldata bridgeTokenOut,
        PriceData calldata paymentTokenPrice,
        PriceData calldata secondTokenPrice,
        SwapRoute calldata swapRoute,
        bytes calldata bridgeExtraData,
        uint256 availableAmount
    ) private returns (uint256 paymentTokenConsumed, bool finalCallSuccess) {
        KiraGatewayLib.GatewayConfig memory cfg = _gatewayCfg();
        (address bridgeTokenIn, uint256 inAmount) = kiraBridger.getBridgeTokenIn(invoice.toChainId, bridgeTokenOut);
        IERC20 bridgeToken = paymentToken;
        uint256 amountProcessed = inAmount;

        // Set the invoice as processing.
        invoiceStates[invoiceHash] = InvoiceState.PROCESSING;

        if (swapRoute.router != address(0)) {
            require(address(swapRoute.tokenIn) == address(paymentToken), TokenMismatch());
            require(address(swapRoute.tokenOut) == bridgeTokenIn, TokenMismatch());

            // Swap and deliver the tokens back to this contract.
            (amountProcessed, finalCallSuccess) = cfg.handleSwapAndFinalCall(
                paymentTokenPrice,
                secondTokenPrice,
                swapRoute,
                availableAmount,
                address(this),
                inAmount,
                bytes(""),
                true,
                false, // not collecting fee
                bytes32(0)
            );
            bridgeToken = IERC20(bridgeTokenIn);
            paymentTokenConsumed = swapRoute.amountIn;
        } else {
            // No swap: paymentToken must be the bridge input token.
            require(address(paymentToken) == bridgeTokenIn, TokenMismatch());
            require(availableAmount >= inAmount, InsufficientAmount());
            paymentTokenConsumed = inAmount;
        }

        cfg.bridgeOut(
            invoice.toChainId,
            invoiceVaultAddr,
            bridgeTokenOut,
            invoiceVaultAddr,
            bridgeExtraData,
            bridgeToken,
            amountProcessed
        );
    }

    /// @notice Processes the vault transfer same chain.
    function _processVaultTransferSameChain(
        ReusableVaultParams calldata params,
        IERC20 paymentToken,
        address landingAddr,
        PriceData calldata paymentTokenPrice,
        PriceData calldata secondTokenPrice,
        SwapRoute calldata swapRoute,
        uint256 availableAmount
    ) private returns (bool finalCallSuccess) {
        require(address(paymentToken) == address(params.toToken) || swapRoute.router != address(0), TokenMismatch());

        // Pay back the fast-finisher if applicable.
        // Compute landing address — links this call to any prior fastFinishVaultTransfer.
        // relaySalt and bridgeTokenOut must match the values the fast-finisher used.
        require(!landingClaimed[landingAddr], LandingAlreadyClaimed());
        landingClaimed[landingAddr] = true;
        address fastFinisher = landingFastFinisher[landingAddr];
        address deliveryTarget = fastFinisher != address(0) ? fastFinisher : params.toAddress;
        bytes memory callData = fastFinisher != address(0) ? bytes("") : params.finalCallData;

        KiraGatewayLib.GatewayConfig memory cfg = _gatewayCfg();

        //------ WITH SWAP ------//

        if (swapRoute.router != address(0)) {
            require(address(swapRoute.tokenIn) == address(paymentToken), TokenMismatch());
            require(swapRoute.amountIn == availableAmount, NotPaidAmount());
            require(address(swapRoute.tokenOut) == address(params.toToken), TokenMismatch());

            (, finalCallSuccess) = cfg.handleSwapAndFinalCall(
                paymentTokenPrice,
                secondTokenPrice,
                swapRoute,
                availableAmount,
                deliveryTarget,
                0, // 0 = defer to gateway's computed slippage floor (defaultSlippageBps)
                callData,
                false,
                fastFinisher == address(0), // collect fee if not fast-finisher, send true
                params.userId
            );
        } else {
            //------ NO SWAP ------//

            uint256 netAmount = availableAmount;
            if (fastFinisher == address(0)) {
                netAmount = _collectFeeFromGateway(params.toToken, availableAmount, false, params.userId);
            }
            finalCallSuccess = cfg.deliver(params.toToken, deliveryTarget, callData, netAmount);
        }
    }

    /// @notice Processes the vault transfer cross chain.
    function _processVaultTransferCrossChain(
        ReusableVaultParams calldata params,
        IERC20 paymentToken,
        TokenAmount calldata bridgeTokenOut,
        address landingAddr,
        PriceData calldata paymentTokenPrice,
        PriceData calldata secondTokenPrice,
        SwapRoute calldata swapRoute,
        bytes calldata bridgeExtraData,
        uint256 availableAmount
    ) private returns (uint256 paymentTokenConsumed, bool finalCallSuccess) {
        require(!bridgeLandingUsed[landingAddr], LandingAlreadyUsed());
        bridgeLandingUsed[landingAddr] = true;

        // Get the inAmount from the bridge adapter (needed for both swap and no-swap paths).
        (address bridgeTokenIn, uint256 inAmount) = kiraBridger.getBridgeTokenIn(params.toChainId, bridgeTokenOut);
        require(availableAmount >= inAmount, InsufficientAmount());

        IERC20 bridgeToken = paymentToken;
        uint256 amountProcessed = inAmount;
        paymentTokenConsumed = inAmount;

        KiraGatewayLib.GatewayConfig memory cfg = _gatewayCfg();

        //------ WITH SWAP ------//

        if (swapRoute.router != address(0)) {
            require(address(swapRoute.tokenIn) == address(paymentToken), TokenMismatch());
            require(swapRoute.amountIn == availableAmount, NotPaidAmount());
            require(swapRoute.surplusRecipient == params.toAddress, SurplusRecipientMismatch());
            require(address(swapRoute.tokenOut) == bridgeTokenIn, TokenMismatch());

            (amountProcessed, finalCallSuccess) = cfg.handleSwapAndFinalCall(
                paymentTokenPrice,
                secondTokenPrice,
                swapRoute,
                availableAmount,
                address(this),
                inAmount,
                bytes(""),
                false,
                false, // not collecting fee
                bytes32(0)
            );
            bridgeToken = IERC20(bridgeTokenIn);
            paymentTokenConsumed = swapRoute.amountIn;
        } else {
            require(address(paymentToken) == bridgeTokenIn, TokenMismatch());
        }

        //------ BRIDGE OUT ------//

        cfg.bridgeOut(
            params.toChainId,
            landingAddr,
            bridgeTokenOut,
            params.refundAddress,
            bridgeExtraData,
            bridgeToken,
            amountProcessed
        );
    }

    /**
     * @notice Computes the deterministic bridge landing address for a landing.
     *         Uses keccak256(abi.encode(landing)) as the CREATE2 salt.
     */
    function _landingAddress(BridgeLandingParams memory landing) internal view returns (address, bytes32) {
        bytes32 salt = _landingSalt(
            landing.vaultAddr,
            landing.relaySalt,
            landing.bridgeTokenOut.token,
            landing.bridgeTokenOut.amount,
            landing.sourceChainId
        );
        return (_landingAddressFromSalt(salt), salt);
    }

    /**
     * @notice Computes the deterministic CREATE2 salt for a bridge landing.
     * @dev Keep field order in sync with BridgeLandingParams encoding semantics.
     */
    function _landingSalt(
        address vaultAddr,
        bytes32 relaySalt,
        IERC20 bridgeToken,
        uint256 bridgeAmount,
        uint256 sourceChainId
    ) internal pure returns (bytes32) {
        return keccak256(abi.encode(vaultAddr, relaySalt, bridgeToken, bridgeAmount, sourceChainId));
    }

    /// @notice Predicts landing clone address from precomputed salt.
    function _landingAddressFromSalt(bytes32 salt) internal view returns (address) {
        return Clones.predictDeterministicAddress(BRIDGE_LANDING_IMPL, salt);
    }

    /// @notice Collects the protocol fee from the gateway.
    function _collectFeeFromGateway(IERC20 token, uint256 amountBeforeFee, bool isRouted, bytes32 userId)
        internal
        returns (uint256 netAmount)
    {
        netAmount = amountBeforeFee;
        if (address(protocolFeeManager) == address(0)) return netAmount;
        uint256 fee = protocolFeeManager.computeFee(amountBeforeFee, isRouted, userId);
        if (fee == 0) return netAmount;
        TokenUtils.transfer(token, payable(address(protocolFeeManager)), fee);
        netAmount = amountBeforeFee - fee;
    }

    /* ================ Receive ================ */

    /// @notice Accept native ETH from bridge or sweeps.
    receive() external payable {}
}
