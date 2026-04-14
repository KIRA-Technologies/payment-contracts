// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {Ownable} from "openzeppelin-contracts/contracts/access/Ownable.sol";
import {Clones} from "openzeppelin-contracts/contracts/proxy/Clones.sol";
import {ReentrancyGuardTransient} from "openzeppelin-contracts/contracts/utils/ReentrancyGuardTransient.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

import {IKiraBridger} from "../interfaces/IKiraBridger.sol";
import {IKiraPayGateway, InvoiceState, FeeConfig} from "../interfaces/IKiraPayGateway.sol";
import {IKiraPayPricer, PriceData} from "../interfaces/IKiraPayPricer.sol";
import {IKiraSwapExecutor} from "../interfaces/IKiraSwapExecutor.sol";
import {IKiraBridgeLanding} from "../interfaces/IKiraBridgeLanding.sol";
import {IKiraInvoice} from "../interfaces/IKiraInvoice.sol";
import {IKiraReusableVault} from "../interfaces/IKiraReusableVault.sol";
import {IKiraInvoiceFactory} from "../interfaces/IKiraInvoiceFactory.sol";
import {IKiraReusableVaultFactory} from "../interfaces/IKiraReusableVaultFactory.sol";
import {KiraBridgeLanding} from "./KiraBridgeLanding.sol";
import {SwapMath} from "../libraries/SwapMath.sol";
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
contract KiraPayGateway is IKiraPayGateway, Ownable, ReentrancyGuardTransient {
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

    // --- Fee config ---

    /// @notice Protocol fee configuration. collector == address(0) means fees are disabled.
    FeeConfig private _feeConfig;

    /* ================ Constructor ================ */

    /**
     * @param _owner             Owner that controls infra settings.
     * @param _executor          KiraSwapExecutor — handles swaps and final-call delivery.
     * @param _pricer            IKiraPayPricer — validates signed price data.
     * @param _invoiceFactory    IKiraInvoiceFactory — deploys invoice vault clones.
     * @param _vaultFactory      IKiraReusableVaultFactory — deploys reusable vault clones.
     * @param _kiraBridger       IKiraBridger — routes outbound bridge transfers.
     * @param _defaultSlippageBps  Default maximum slippage in basis points.
     */
    constructor(
        address _owner,
        IKiraSwapExecutor _executor,
        IKiraPayPricer _pricer,
        IKiraInvoiceFactory _invoiceFactory,
        IKiraReusableVaultFactory _vaultFactory,
        IKiraBridger _kiraBridger,
        uint256 _defaultSlippageBps
    ) Ownable(_owner) {
        require(address(_executor) != address(0), InvalidRecipient());
        require(address(_pricer) != address(0), InvalidRecipient());
        require(address(_invoiceFactory) != address(0), InvalidRecipient());
        require(address(_vaultFactory) != address(0), InvalidRecipient());
        require(address(_kiraBridger) != address(0), InvalidRecipient());
        require(_defaultSlippageBps <= 10_000, SlippageTooHigh());

        // Deploy the KiraBridgeLanding implementation.
        BRIDGE_LANDING_IMPL = address(new KiraBridgeLanding());

        executor = _executor;
        pricer = _pricer;
        invoiceFactory = _invoiceFactory;
        vaultFactory = _vaultFactory;
        kiraBridger = _kiraBridger;
        defaultSlippageBps = _defaultSlippageBps;
    }

    /* ================ Modifiers ================ */

    modifier onlyRelayer() {
        require(isRelayer[msg.sender], NotRelayer());
        _;
    }

    modifier onlyOwnerOrGuardian() {
        require(msg.sender == owner() || msg.sender == guardian, NotOwnerOrGuardian());
        _;
    }

    modifier whenNotPaused() {
        require(!paused, ContractPaused());
        _;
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
    function pause() external onlyOwnerOrGuardian {
        paused = true;
        emit GatewayPaused(msg.sender);
    }

    /// @inheritdoc IKiraPayGateway
    function unpause() external onlyOwner {
        paused = false;
        emit GatewayUnpaused(msg.sender);
    }

    /// @inheritdoc IKiraPayGateway
    function feeConfig() external view returns (FeeConfig memory) {
        return _feeConfig;
    }

    /// @inheritdoc IKiraPayGateway
    function setFeeConfig(FeeConfig calldata config) external onlyOwner {
        if (config.baseFeeBps > 1000 || config.routedFeeBps > 1000) {
            revert FeeTooHigh();
        }
        _feeConfig = config;
        emit FeeConfigUpdated(config);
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
        bytes calldata bridgeExtraData
    ) external onlyRelayer whenNotPaused nonReentrant {
        _validateInvoice(invoice);
        bytes32 invoiceHash = keccak256(abi.encode(invoice));
        InvoiceState invoiceState = invoiceStates[invoiceHash];
        require(invoiceState == InvoiceState.UNSEEN, InvoiceAlreadyProcessed());
        require(!isInvoiceExpired(invoice), InvoiceExpired());

        // Deploy vault if not yet deployed; sweep payment token to gateway.
        IKiraInvoice invoiceVault = invoiceFactory.createInvoice(invoice);
        uint256 availableAmount = invoiceVault.sweep(invoice, paymentToken, payable(address(this)));
        require(availableAmount > 0, ZeroAmount());

        //------ SAME CHAIN PAYMENT --//

        uint256 paymentTokenConsumed;
        bool finalCallSuccess;

        if (invoice.toChainId == block.chainid) {
            require(
                address(paymentToken) == address(invoice.toToken) || swapRoute.router != address(0), TokenMismatch()
            );
            // Set the invoice as complete.
            invoiceState = InvoiceState.COMPLETE;
            invoiceStates[invoiceHash] = invoiceState;

            // Pay back the fast-finisher if applicable.
            address fastFinisher = invoiceFastFinisher[invoiceHash];
            address deliveryTarget = fastFinisher != address(0) ? fastFinisher : invoice.recipientAddress;
            bytes memory finalCallData = fastFinisher != address(0) ? bytes("") : invoice.finalCallData;

            //------ WITH SWAP ------//

            if (swapRoute.router != address(0)) {
                require(address(swapRoute.tokenIn) == address(paymentToken), TokenMismatch());
                require(address(swapRoute.tokenOut) == address(invoice.toToken), TokenMismatch());

                (, finalCallSuccess) = _handleSwapAndFinalCall(
                    paymentTokenPrice,
                    secondTokenPrice,
                    swapRoute,
                    availableAmount,
                    deliveryTarget,
                    invoice.toAmount,
                    finalCallData,
                    true
                );
                paymentTokenConsumed = swapRoute.amountIn;
            } else {
                //------ NO SWAP ------//

                // // Deliver to the fast-finisher (repayment) or the invoice owner.
                finalCallSuccess = _deliver(invoice.toToken, deliveryTarget, finalCallData, invoice.toAmount);
                paymentTokenConsumed = invoice.toAmount;
            }
        } else {
            //------ CROSS-CHAIN PAYMENT --//

            // Get the inAmount from the bridge adapter (needed for both swap and no-swap paths).
            (address bridgeTokenIn, uint256 inAmount) = kiraBridger.getBridgeTokenIn(invoice.toChainId, bridgeTokenOut);

            IERC20 bridgeToken = paymentToken;
            uint256 amountProcessed = inAmount;

            // Set the invoice as processing.
            invoiceState = InvoiceState.PROCESSING;
            invoiceStates[invoiceHash] = invoiceState;

            //------ WITH SWAP ------//

            if (swapRoute.router != address(0)) {
                require(address(swapRoute.tokenIn) == address(paymentToken), TokenMismatch());
                require(address(swapRoute.tokenOut) == bridgeTokenIn, TokenMismatch());

                // Swap and deliver the tokens back to this contract.
                (amountProcessed, finalCallSuccess) = _handleSwapAndFinalCall(
                    paymentTokenPrice,
                    secondTokenPrice,
                    swapRoute,
                    availableAmount,
                    address(this),
                    inAmount,
                    bytes(""),
                    true
                );
                bridgeToken = IERC20(bridgeTokenIn);
                paymentTokenConsumed = swapRoute.amountIn;
            } else {
                // No swap: paymentToken must be the bridge input token.
                require(address(paymentToken) == bridgeTokenIn, TokenMismatch());
                require(availableAmount >= inAmount, InsufficientAmount());
                paymentTokenConsumed = inAmount;
            }

            //------ BRIDGE OUT ------//

            _bridgeOut(
                invoice.toChainId,
                address(invoiceVault),
                bridgeTokenOut,
                address(invoiceVault),
                bridgeExtraData,
                bridgeToken,
                amountProcessed
            );
        }

        /// Collect protocol fee
        /// @dev The entire fee model for invoices rests on one assumption: the protocol fee is computed
        /// offchain and paid by the payer. This means that the payer deposits more than the net payment amount.
        /// The fee lives in the surplus.
        uint256 surplus = availableAmount - paymentTokenConsumed;
        {
            FeeConfig memory fc = _feeConfig;
            if (fc.collector != address(0)) {
                bool isRouted = swapRoute.router != address(0) || invoice.toChainId != block.chainid;
                uint256 effectiveBps = isRouted ? fc.routedFeeBps : fc.baseFeeBps;
                if (effectiveBps > 0) {
                    uint256 fee = (paymentTokenConsumed * effectiveBps) / 10_000;
                    uint256 protocolFee = surplus >= fee ? fee : 0;
                    if (protocolFee > 0) {
                        _collectFee(fc, paymentToken, protocolFee);
                        surplus -= protocolFee;
                    }
                }
            }
        }
        if (surplus > 0) {
            TokenUtils.transfer(paymentToken, payable(invoice.refundAddress), surplus);
        }

        emit InvoiceProcessed(invoiceHash, address(invoiceVault), invoiceState, finalCallSuccess);
    }

    /// @inheritdoc IKiraPayGateway
    function fastFinishInvoice(Invoice calldata invoice) external onlyRelayer whenNotPaused nonReentrant {
        _validateInvoice(invoice);
        require(invoice.toChainId == block.chainid, WrongChain());
        require(!isInvoiceExpired(invoice), InvoiceExpired());
        bytes32 invoiceHash = keccak256(abi.encode(invoice));
        require(invoiceStates[invoiceHash] != InvoiceState.COMPLETE, InvoiceAlreadyClaimed());
        require(invoiceFastFinisher[invoiceHash] == address(0), InvoiceAlreadyFastFinished());

        // Set the relayer who fast-finished the invoice.
        invoiceFastFinisher[invoiceHash] = msg.sender;

        // Pull exactly toAmount from relayer and deliver to recipient.
        TokenUtils.transferFrom(invoice.toToken, msg.sender, address(this), invoice.toAmount);
        bool finalCallSuccess =
            _deliver(invoice.toToken, invoice.recipientAddress, invoice.finalCallData, invoice.toAmount);

        emit InvoiceFastFinished(invoiceHash, msg.sender, finalCallSuccess);
    }

    /// @inheritdoc IKiraPayGateway
    function claimInvoice(
        Invoice calldata invoice,
        TokenAmount calldata bridgeTokenOut,
        PriceData calldata bridgeTokenOutPrice,
        PriceData calldata toTokenPrice,
        SwapRoute calldata swapRoute
    ) external onlyRelayer whenNotPaused nonReentrant {
        _validateInvoice(invoice);
        require(invoice.toChainId == block.chainid, WrongChain());
        bytes32 invoiceHash = keccak256(abi.encode(invoice));
        require(invoiceStates[invoiceHash] != InvoiceState.COMPLETE, InvoiceAlreadyClaimed());

        // Set the invoice as complete.
        invoiceStates[invoiceHash] = InvoiceState.COMPLETE;

        // Deploy vault if not yet deployed; sweep bridged token to gateway.
        IKiraInvoice invoiceVault = invoiceFactory.createInvoice(invoice);
        uint256 availableAmount = invoiceVault.sweep(invoice, bridgeTokenOut.token, payable(address(this)));
        require(availableAmount > 0, NothingToClaim());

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

            (, finalCallSuccess) = _handleSwapAndFinalCall(
                bridgeTokenOutPrice,
                toTokenPrice,
                swapRoute,
                availableAmount,
                invoice.recipientAddress,
                invoice.toAmount,
                invoice.finalCallData,
                true
            );
            paymentTokenConsumed = swapRoute.amountIn;
        } else {
            //------ NO SWAP ------//

            require(address(bridgeTokenOut.token) == address(invoice.toToken), TokenMismatch());
            finalCallSuccess =
                _deliver(invoice.toToken, invoice.recipientAddress, invoice.finalCallData, invoice.toAmount);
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
    function startVaultTransfer(
        ReusableVaultParams calldata params,
        IERC20 paymentToken,
        uint256 paidAmount,
        TokenAmount calldata bridgeTokenOut,
        bytes32 relaySalt,
        PriceData calldata paymentTokenPrice,
        PriceData calldata secondTokenPrice,
        SwapRoute calldata swapRoute,
        bytes calldata bridgeExtraData
    ) external onlyRelayer whenNotPaused nonReentrant {
        _validateVaultParams(params);
        require(paidAmount > 0, ZeroAmount());
        require(!isVaultExpired(params), VaultExpired());

        // Deploy vault if not yet deployed
        IKiraReusableVault reusableVault = vaultFactory.createReusableVault(params);
        address vaultAddr = address(reusableVault);

        bool sameChain = params.toChainId == block.chainid;
        address landingAddr;

        // Compute landing address and guard against landing replay.
        bytes32 landingSalt =
            _landingSalt(vaultAddr, relaySalt, bridgeTokenOut.token, bridgeTokenOut.amount, block.chainid);
        landingAddr = _landingAddressFromSalt(landingSalt);

        // Sweep the paidAmount from the vault.
        uint256 availableAmount = reusableVault.sweep(params, paymentToken, payable(address(this)), paidAmount);
        require(availableAmount == paidAmount, NotPaidAmount());

        /// Deduct protocol fee from swept amount (fee-inclusive, paid by merchant).
        /// @dev for swap paths, swapRoute.amountIn must be pre-computed by the relayer as:
        ///      swapRoute.amountIn = paidAmount - fee
        ///      fee = paidAmount * effectiveBps / (10_000 + effectiveBps)
        ///      Call feeConfig() before encoding swap calldata to read the current effectiveBps.
        {
            FeeConfig memory fc = _feeConfig;
            if (fc.collector != address(0)) {
                bool isRouted = swapRoute.router != address(0) || !sameChain;
                uint256 effectiveBps = isRouted ? fc.routedFeeBps : fc.baseFeeBps;
                if (effectiveBps > 0) {
                    uint256 fee = (availableAmount * effectiveBps) / (10_000 + effectiveBps);
                    if (fee > 0) {
                        _collectFee(fc, paymentToken, fee);
                        availableAmount -= fee;
                    }
                }
            }
        }

        //------ SAME CHAIN PAYMENT --//

        bool finalCallSuccess;

        if (sameChain) {
            require(address(paymentToken) == address(params.toToken) || swapRoute.router != address(0), TokenMismatch());

            // Pay back the fast-finisher if applicable.
            // Compute landing address — links this call to any prior fastFinishVaultTransfer.
            // relaySalt and bridgeTokenOut must match the values the fast-finisher used.
            require(!landingClaimed[landingAddr], LandingAlreadyClaimed());
            landingClaimed[landingAddr] = true;
            address fastFinisher = landingFastFinisher[landingAddr];
            address deliveryTarget = fastFinisher != address(0) ? fastFinisher : params.toAddress;
            bytes memory callData = fastFinisher != address(0) ? bytes("") : params.finalCallData;

            //------ WITH SWAP ------//

            if (swapRoute.router != address(0)) {
                require(address(swapRoute.tokenIn) == address(paymentToken), TokenMismatch());
                require(swapRoute.amountIn == availableAmount, NotPaidAmount());
                require(address(swapRoute.tokenOut) == address(params.toToken), TokenMismatch());

                (, finalCallSuccess) = _handleSwapAndFinalCall(
                    paymentTokenPrice,
                    secondTokenPrice,
                    swapRoute,
                    availableAmount,
                    deliveryTarget,
                    0, // 0 = defer to gateway's computed slippage floor (defaultSlippageBps)
                    callData,
                    false
                );
            } else {
                //------ NO SWAP ------//

                finalCallSuccess = _deliver(params.toToken, deliveryTarget, callData, availableAmount);
            }
        } else {
            //------ CROSS-CHAIN PAYMENT --//
            require(!bridgeLandingUsed[landingAddr], LandingAlreadyUsed());
            bridgeLandingUsed[landingAddr] = true;

            // Get the inAmount from the bridge adapter (needed for both swap and no-swap paths).
            (address bridgeTokenIn, uint256 inAmount) = kiraBridger.getBridgeTokenIn(params.toChainId, bridgeTokenOut);
            require(availableAmount >= inAmount, InsufficientAmount());

            IERC20 bridgeToken = paymentToken;
            uint256 amountProcessed = inAmount;
            uint256 paymentTokenConsumed = inAmount;

            //------ WITH SWAP ------//

            if (swapRoute.router != address(0)) {
                require(address(swapRoute.tokenIn) == address(paymentToken), TokenMismatch());
                require(swapRoute.amountIn == availableAmount, NotPaidAmount());
                require(swapRoute.surplusRecipient == params.toAddress, SurplusRecipientMismatch());
                require(address(swapRoute.tokenOut) == bridgeTokenIn, TokenMismatch());

                (amountProcessed, finalCallSuccess) = _handleSwapAndFinalCall(
                    paymentTokenPrice,
                    secondTokenPrice,
                    swapRoute,
                    availableAmount,
                    address(this),
                    inAmount,
                    bytes(""),
                    false
                );
                bridgeToken = IERC20(bridgeTokenIn);
                paymentTokenConsumed = swapRoute.amountIn;
            } else {
                require(address(paymentToken) == bridgeTokenIn, TokenMismatch());
            }

            //------ BRIDGE OUT ------//

            _bridgeOut(
                params.toChainId,
                landingAddr,
                bridgeTokenOut,
                params.refundAddress,
                bridgeExtraData,
                bridgeToken,
                amountProcessed
            );

            // Return any surplus payment tokens to the refund address.
            uint256 surplus = availableAmount - paymentTokenConsumed;
            if (surplus > 0) {
                TokenUtils.transfer(paymentToken, payable(params.refundAddress), surplus);
            }
        }

        emit VaultTransferStarted(vaultAddr, landingAddr, relaySalt);
    }

    /// @inheritdoc IKiraPayGateway
    function fastFinishVaultTransfer(
        BridgeLandingParams calldata landing,
        ReusableVaultParams calldata params,
        uint256 amountToDeliver,
        PriceData calldata bridgeTokenOutPrice,
        PriceData calldata toTokenPrice
    ) external onlyRelayer whenNotPaused nonReentrant {
        _validateVaultParams(params);
        require(params.toChainId == block.chainid, WrongChain());
        (address landingAddr,) = _landingAddress(landing);
        require(!landingClaimed[landingAddr], LandingAlreadyClaimed());
        require(landingFastFinisher[landingAddr] == address(0), LandingAlreadyFastFinished());

        // Validate that amountToDeliver is at least the price-derived minimum.
        require(address(bridgeTokenOutPrice.token) == address(landing.bridgeTokenOut.token), TokenMismatch());
        require(address(toTokenPrice.token) == address(params.toToken), TokenMismatch());
        require(pricer.validatePrice(bridgeTokenOutPrice), InvalidPrice());
        require(pricer.validatePrice(toTokenPrice), InvalidPrice());
        TokenAmount memory minOut = SwapMath.computeMinSwapOutput(
            bridgeTokenOutPrice, toTokenPrice, landing.bridgeTokenOut.amount, defaultSlippageBps
        );
        require(amountToDeliver >= minOut.amount, SlippageTooHigh());

        // Set the relayer who fast-finished the landing.
        landingFastFinisher[landingAddr] = msg.sender;

        // Pull toToken from relayer and deliver to recipient.
        TokenUtils.transferFrom(params.toToken, msg.sender, address(this), amountToDeliver);
        bool finalCallSuccess = _deliver(params.toToken, params.toAddress, params.finalCallData, amountToDeliver);

        emit VaultTransferFastFinished(landingAddr, msg.sender, finalCallSuccess);
    }

    /// @inheritdoc IKiraPayGateway
    function claimVaultTransfer(
        BridgeLandingParams calldata landing,
        ReusableVaultParams calldata params,
        PriceData calldata bridgeTokenOutPrice,
        PriceData calldata toTokenPrice,
        SwapRoute calldata swapRoute
    ) external onlyRelayer whenNotPaused nonReentrant {
        _validateVaultParams(params);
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

            (, finalCallSuccess) = _handleSwapAndFinalCall(
                bridgeTokenOutPrice,
                toTokenPrice,
                swapRoute,
                bridgedAmount,
                params.toAddress,
                0, // 0 = defer to gateway's computed slippage floor (defaultSlippageBps)
                params.finalCallData,
                false
            );
        } else {
            //------ NO SWAP ------//

            require(address(deliverToken) == address(params.toToken), TokenMismatch());
            finalCallSuccess = _deliver(deliverToken, params.toAddress, params.finalCallData, bridgedAmount);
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

    /* ================ Internal functions ================ */

    /**
     * @notice Transfers `amount` of `token` to the fee collector and emits ProtocolFeeCollected.
     * @dev Caller must ensure _feeConfig.collector != address(0) before calling.
     */
    function _collectFee(FeeConfig memory fc, IERC20 token, uint256 amount) internal {
        TokenUtils.transfer(token, payable(fc.collector), amount);
        emit ProtocolFeeCollected(address(token), amount);
    }

    function _validateInvoice(Invoice calldata invoice) internal pure {
        require(invoice.recipientAddress != address(0), InvalidRecipient());
        require(invoice.refundAddress != address(0), InvalidRecipient());
        require(invoice.toAmount > 0, ZeroAmount());
        require(invoice.expiresAt != 0, InvalidExpiry());
    }

    function _validateVaultParams(ReusableVaultParams calldata params) internal pure {
        require(params.toAddress != address(0), InvalidRecipient());
        require(params.refundAddress != address(0), InvalidRecipient());
        require(params.expiresAt != 0, InvalidExpiry());
    }

    /**
     * @notice Validates price data, checks the swap route's minimum output against the
     *         price-derived floor, transfers tokens to the executor, and executes the swap.
     * @param sellPrice   Signed price for the sell token (swapRoute.tokenIn).
     * @param buyPrice    Signed price for the buy token (must match swapRoute.tokenOut).
     * @param route       Swap route; router must be non-zero; `route.tokenOut` is the expected output token.
     * @param availableAmount  Amount being swept to the Gateway.
     * @param recipient       The recipient of the swap tokenOut.
     * @param minSwapAmountOut Caller-specified minimum swap output. Pass 0 to use the
     *                         gateway's own price-floor (computed from defaultSlippageBps).
     * @param finalCallData   The final call data if any.
     * @param isInvoice       Whether the transfer is an invoice transfer.
     * @return amountProcessed  — returns the amount received from the swap.
     */
    function _handleSwapAndFinalCall(
        PriceData calldata sellPrice,
        PriceData calldata buyPrice,
        SwapRoute calldata route,
        uint256 availableAmount,
        address recipient,
        uint256 minSwapAmountOut,
        bytes memory finalCallData,
        bool isInvoice
    ) internal returns (uint256 amountProcessed, bool finalCallSuccess) {
        require(pricer.validatePrice(sellPrice), InvalidPrice());
        require(pricer.validatePrice(buyPrice), InvalidPrice());
        require(availableAmount >= route.amountIn, InsufficientAmount());
        require(address(route.tokenOut) == address(buyPrice.token), TokenMismatch());

        TokenAmount memory minOut =
            SwapMath.computeMinSwapOutput(sellPrice, buyPrice, route.amountIn, defaultSlippageBps);

        if (minSwapAmountOut == 0) {
            minSwapAmountOut = minOut.amount;
        } else {
            require(minSwapAmountOut >= minOut.amount, SlippageTooHigh());
        }

        // Transfer the amountIn of the swap route to the executor.
        TokenUtils.transfer(route.tokenIn, payable(address(executor)), route.amountIn);
        (amountProcessed, finalCallSuccess) =
            executor.swapAndTransfer(route, minSwapAmountOut, recipient, finalCallData, isInvoice);
    }

    /**
     * @notice Delivers an explicit `amount` of `token` to `recipient`,
     *         optionally via a payment handler decoded from `finalCallData`.
     * @dev finalCallData format: abi.encode(address handlerTo, bytes handlerCalldata).
     *      If finalCallData is empty, tokens are transferred directly to recipient.
     * @param token          Token to deliver (address(0) = native ETH).
     * @param recipient      Recipient of the payment.
     * @param finalCallData  Optional calldata for the payment handler.
     * @param toAmount       Amount required by the invoice or vault.
     */
    function _deliver(IERC20 token, address recipient, bytes memory finalCallData, uint256 toAmount)
        internal
        returns (bool finalCallSuccess)
    {
        if (finalCallData.length > 0) {
            TokenUtils.transfer(token, payable(address(executor)), toAmount);
            finalCallSuccess = executor.executeFinalCall(finalCallData, token, toAmount, payable(recipient));
        } else {
            TokenUtils.transfer(token, payable(recipient), toAmount);
            // No final-call executed; set true to indicate no failure occurred.
            finalCallSuccess = true;
        }
    }

    /**
     * @notice Transfers an explicit amount of bridge input tokens from the gateway to KiraBridger
     *         and initiates the bridge transfer.
     * @param toChainId      Destination chain ID.
     * @param toAddress      Recipient on the destination chain.
     * @param bridgeTokenOut Token and amount to deliver on destination.
     * @param refundAddress  Where to refund tokens if the bridge fails.
     * @param extraData      Bridge-specific parameters.
     * @param bridgeToken    Token to send to bridger.
     * @param bridgedAmount  Amount of bridgeToken to forward. Must already be held by the gateway.
     */
    function _bridgeOut(
        uint256 toChainId,
        address toAddress,
        TokenAmount calldata bridgeTokenOut,
        address refundAddress,
        bytes calldata extraData,
        IERC20 bridgeToken,
        uint256 bridgedAmount
    ) internal {
        TokenUtils.transfer(bridgeToken, payable(address(kiraBridger)), bridgedAmount);
        kiraBridger.sendToChain(
            toChainId, toAddress, bridgeTokenOut, address(bridgeToken), bridgedAmount, refundAddress, extraData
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

    /* ================ Receive ================ */

    /// @notice Accept native ETH from bridge or sweeps.
    receive() external payable {}
}
