// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {Ownable} from "openzeppelin-contracts/contracts/access/Ownable.sol";
import {Clones} from "openzeppelin-contracts/contracts/proxy/Clones.sol";
import {ReentrancyGuardTransient} from "openzeppelin-contracts/contracts/utils/ReentrancyGuardTransient.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

import {IKiraBridger} from "../interfaces/IKiraBridger.sol";
import {IKiraPayGateway, InvoiceState} from "../interfaces/IKiraPayGateway.sol";
import {IKiraPayPricer, PriceData} from "../interfaces/IKiraPayPricer.sol";
import {IKiraSwapExecutor} from "../interfaces/IKiraSwapExecutor.sol";
import {IKiraBridgeLanding} from "../interfaces/IKiraBridgeLanding.sol";
import {IKiraInvoice} from "../interfaces/IKiraInvoice.sol";
import {IKiraReusableVault} from "../interfaces/IKiraReusableVault.sol";
import {KiraInvoiceFactory} from "./KiraInvoiceFactory.sol";
import {KiraReusableVaultFactory} from "./KiraReusableVaultFactory.sol";
import {KiraBridgeLanding} from "./KiraBridgeLanding.sol";
import {SwapMath} from "../libraries/SwapMath.sol";
import {TokenUtils, TokenAmount} from "../libraries/TokenUtils.sol";
import "../libraries/KiraPayTypes.sol";

/**
 * @author KIRA Technologies Limited
 * @notice Central orchestrator for Kira invoice and reusable vault payment flows.
 */
contract KiraPayGateway is IKiraPayGateway, Ownable, ReentrancyGuardTransient {
    /* ================ State ================ */

    // --- Immutables ---

    /// @notice KiraBridgeLanding implementation deployed at construction.
    ///         All landing clones share this bytecode.
    address public immutable BRIDGE_LANDING_IMPL;

    // --- Contracts ---

    /// @notice KiraSwapExecutor — handles swaps and final-call delivery.
    IKiraSwapExecutor public executor;
    /// @notice IKiraPayPricer — validates signed price data.
    IKiraPayPricer public pricer;
    /// @notice KiraInvoiceFactory — deploys invoice vault clones.
    KiraInvoiceFactory public invoiceFactory;
    /// @notice KiraReusableVaultFactory — deploys reusable vault clones.
    KiraReusableVaultFactory public vaultFactory;
    /// @notice IKiraBridger — routes outbound bridge transfers.
    IKiraBridger public kiraBridger;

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
     * @param _invoiceFactory    KiraInvoiceFactory — deploys invoice vault clones.
     * @param _vaultFactory      KiraReusableVaultFactory — deploys reusable vault clones.
     * @param _kiraBridger       IKiraBridger — routes outbound bridge transfers.
     * @param _defaultSlippageBps  Default maximum slippage in basis points.
     */
    constructor(
        address _owner,
        IKiraSwapExecutor _executor,
        IKiraPayPricer _pricer,
        KiraInvoiceFactory _invoiceFactory,
        KiraReusableVaultFactory _vaultFactory,
        IKiraBridger _kiraBridger,
        uint256 _defaultSlippageBps
    ) Ownable(_owner) {
        require(address(_executor) != address(0), ZeroAddress());
        require(address(_pricer) != address(0), ZeroAddress());
        require(address(_invoiceFactory) != address(0), ZeroAddress());
        require(address(_vaultFactory) != address(0), ZeroAddress());
        require(address(_kiraBridger) != address(0), ZeroAddress());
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
        require(address(_pricer) != address(0), ZeroAddress());
        pricer = _pricer;
    }

    /// @inheritdoc IKiraPayGateway
    function setRelayer(address relayer, bool allowed) external onlyOwner {
        require(relayer != address(0), ZeroAddress());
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
        bytes32 invoiceHash = keccak256(abi.encode(invoice));
        require(invoiceStates[invoiceHash] == InvoiceState.UNSEEN, InvoiceAlreadyProcessed());
        require(invoice.expiresAt == 0 || block.timestamp < invoice.expiresAt, InvoiceExpired());

        // Deploy vault if not yet deployed; sweep payment token to gateway.
        address vaultAddr = invoiceFactory.createInvoice(invoice);
        IKiraInvoice(payable(vaultAddr)).sweep(invoice, paymentToken, payable(address(this)));
        uint256 sweepedAmount = TokenUtils.getBalanceOf(paymentToken, address(this));
        require(sweepedAmount > 0, ZeroAmount());

        // Optionally swap paymentToken → bridgeTokenIn or toToken.
        if (swapRoute.router != address(0)) {
            _validateAndSwap(paymentTokenPrice, secondTokenPrice, swapRoute, sweepedAmount, paymentToken);
        }

        if (invoice.toChainId == block.chainid) {
            require(
                address(paymentToken) == address(invoice.toToken) || swapRoute.router != address(0),
                TokenMismatchRequiresSwap()
            );
            // Same-chain: deliver directly.
            invoiceStates[invoiceHash] = InvoiceState.COMPLETE;
            _deliver(invoice.toToken, invoice.recipientAddress, invoice.finalCallData);
        } else {
            invoiceStates[invoiceHash] = InvoiceState.PROCESSING;
            // Cross-chain: forward to bridge
            IERC20 bridgeToken = swapRoute.router != address(0) ? swapRoute.tokenOut : paymentToken;
            _bridgeOut(
                invoice.toChainId,
                invoiceFactory.getInvoiceAddress(invoice),
                bridgeTokenOut,
                invoice.refundAddress,
                bridgeExtraData,
                bridgeToken
            );
        }

        emit InvoiceProcessed(invoiceHash, vaultAddr, invoiceStates[invoiceHash]);
    }

    /// @inheritdoc IKiraPayGateway
    function fastFinishInvoice(Invoice calldata invoice) external onlyRelayer whenNotPaused nonReentrant {
        require(invoice.toChainId == block.chainid, SameChainFinish());
        bytes32 invoiceHash = keccak256(abi.encode(invoice));
        require(invoiceStates[invoiceHash] != InvoiceState.COMPLETE, InvoiceAlreadyClaimed());
        require(invoiceFastFinisher[invoiceHash] == address(0), InvoiceAlreadyFastFinished());

        // Set the relayer who fast-finished the invoice.
        invoiceFastFinisher[invoiceHash] = msg.sender;

        // Pull exactly toAmount from relayer and deliver to recipient.
        TokenUtils.transferFrom(invoice.toToken, msg.sender, address(this), invoice.toAmount);
        _deliver(invoice.toToken, invoice.recipientAddress, invoice.finalCallData);

        emit InvoiceFastFinished(invoiceHash, msg.sender);
    }

    /// @inheritdoc IKiraPayGateway
    function claimInvoice(
        Invoice calldata invoice,
        TokenAmount calldata bridgeTokenOut,
        PriceData calldata bridgeTokenOutPrice,
        PriceData calldata toTokenPrice,
        SwapRoute calldata swapRoute
    ) external onlyRelayer whenNotPaused nonReentrant {
        bytes32 invoiceHash = keccak256(abi.encode(invoice));
        require(invoiceStates[invoiceHash] != InvoiceState.COMPLETE, InvoiceAlreadyClaimed());

        // Set the invoice as complete.
        invoiceStates[invoiceHash] = InvoiceState.COMPLETE;

        // Deploy vault if not yet deployed; sweep bridged token to gateway.
        address vaultAddr = invoiceFactory.createInvoice(invoice);
        IKiraInvoice(payable(vaultAddr)).sweep(invoice, bridgeTokenOut.token, payable(address(this)));
        uint256 bridgedAmount = TokenUtils.getBalanceOf(bridgeTokenOut.token, address(this));
        require(bridgedAmount > 0, NothingToClaim());

        address fastFinisher = invoiceFastFinisher[invoiceHash];
        if (fastFinisher != address(0)) {
            // Repay the relayer who fast-finished.
            TokenUtils.transfer(bridgeTokenOut.token, payable(fastFinisher), bridgedAmount);
        } else {
            // No fast-finish: swap if needed, then deliver to recipient.
            if (swapRoute.router != address(0)) {
                _validateAndSwap(bridgeTokenOutPrice, toTokenPrice, swapRoute, bridgedAmount, bridgeTokenOut.token);
                _deliver(invoice.toToken, invoice.recipientAddress, invoice.finalCallData);
            } else {
                _deliver(bridgeTokenOut.token, invoice.recipientAddress, invoice.finalCallData);
            }
        }

        emit InvoiceClaimed(invoiceHash, msg.sender);
    }

    /// @inheritdoc IKiraPayGateway
    function refundInvoice(Invoice calldata invoice, IERC20 token) external {
        require(invoice.expiresAt != 0 && block.timestamp >= invoice.expiresAt, InvoiceNotExpired());
        bytes32 invoiceHash = keccak256(abi.encode(invoice));
        require(invoiceStates[invoiceHash] == InvoiceState.UNSEEN, InvoiceAlreadyProcessed());

        address vaultAddr = invoiceFactory.createInvoice(invoice);
        IKiraInvoice(payable(vaultAddr)).sweep(invoice, token, payable(invoice.refundAddress));

        emit InvoiceRefunded(invoiceHash, invoice.refundAddress);
    }

    /* ================ Vault flow ================ */

    /// @inheritdoc IKiraPayGateway
    function startVaultTransfer(
        ReusableVaultParams calldata params,
        IERC20 paymentToken,
        TokenAmount calldata bridgeTokenOut,
        bytes32 relaySalt,
        PriceData calldata paymentTokenPrice,
        PriceData calldata secondTokenPrice,
        SwapRoute calldata swapRoute,
        bytes calldata bridgeExtraData
    ) external onlyRelayer whenNotPaused nonReentrant {
        // Deploy vault if not yet deployed; sweep payment token to gateway.
        address vaultAddr = vaultFactory.createReusableVault(params);
        IKiraReusableVault(payable(vaultAddr)).sweep(params, paymentToken, payable(address(this)));
        uint256 sweepedAmount = TokenUtils.getBalanceOf(paymentToken, address(this));
        require(sweepedAmount > 0, ZeroAmount());

        bool sameChain = params.toChainId == block.chainid;
        require(
            address(paymentToken) == address(params.toToken) || swapRoute.router != address(0),
            TokenMismatchRequiresSwap()
        );
        address landingAddr;

        if (!sameChain) {
            // Compute landing address and guard against landing replay.
            BridgeLandingParams memory landing = BridgeLandingParams({
                vaultAddr: vaultAddr, relaySalt: relaySalt, bridgeTokenOut: bridgeTokenOut, sourceChainId: block.chainid
            });
            landingAddr = _landingAddress(landing);
            require(!bridgeLandingUsed[landingAddr], landingAlreadyUsed());
            bridgeLandingUsed[landingAddr] = true;
        }

        // Optionally swap paymentToken → bridgeTokenIn or toToken.
        if (swapRoute.router != address(0)) {
            _validateAndSwap(paymentTokenPrice, secondTokenPrice, swapRoute, sweepedAmount, paymentToken);
        }

        if (sameChain) {
            _deliver(params.toToken, params.toAddress, params.finalCallData);
        } else {
            IERC20 bridgeToken = swapRoute.router != address(0) ? swapRoute.tokenOut : paymentToken;
            _bridgeOut(
                params.toChainId, landingAddr, bridgeTokenOut, params.refundAddress, bridgeExtraData, bridgeToken
            );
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
        require(params.toChainId == block.chainid, SameChainFinish());
        address landingAddr = _landingAddress(landing);
        require(!landingClaimed[landingAddr], landingAlreadyClaimed());
        require(landingFastFinisher[landingAddr] == address(0), landingAlreadyFastFinished());

        // Validate that amountToDeliver is at least the price-derived minimum.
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
        _deliver(params.toToken, params.toAddress, params.finalCallData);

        emit VaultTransferFastFinished(landingAddr, msg.sender);
    }

    /// @inheritdoc IKiraPayGateway
    function claimVaultTransfer(
        BridgeLandingParams calldata landing,
        ReusableVaultParams calldata params,
        PriceData calldata bridgeTokenOutPrice,
        PriceData calldata toTokenPrice,
        SwapRoute calldata swapRoute
    ) external onlyRelayer whenNotPaused nonReentrant {
        address landingAddr = _landingAddress(landing);
        require(!landingClaimed[landingAddr], landingAlreadyClaimed());

        // Set the landing as claimed.
        landingClaimed[landingAddr] = true;

        // Deploy landing clone if not yet deployed.
        if (landingAddr.code.length == 0) {
            bytes32 salt = keccak256(abi.encode(landing));
            Clones.cloneDeterministic(BRIDGE_LANDING_IMPL, salt);
        }

        // Pull bridged tokens from landing to gateway.
        uint256 bridgedAmount = IKiraBridgeLanding(payable(landingAddr)).pull(landing.bridgeTokenOut.token);
        require(bridgedAmount > 0, NothingToClaim());

        address fastFinisher = landingFastFinisher[landingAddr];
        if (fastFinisher != address(0)) {
            // Repay the relayer who fast-finished.
            TokenUtils.transfer(landing.bridgeTokenOut.token, payable(fastFinisher), bridgedAmount);
        } else {
            // No fast-finish: swap if needed, then deliver to recipient.
            if (swapRoute.router != address(0)) {
                _validateAndSwap(
                    bridgeTokenOutPrice, toTokenPrice, swapRoute, bridgedAmount, landing.bridgeTokenOut.token
                );
                _deliver(params.toToken, params.toAddress, params.finalCallData);
            } else {
                _deliver(landing.bridgeTokenOut.token, params.toAddress, params.finalCallData);
            }
        }

        emit VaultTransferClaimed(landingAddr, msg.sender);
    }

    /// @inheritdoc IKiraPayGateway
    function refundVault(ReusableVaultParams calldata params, IERC20[] calldata tokens) external {
        require(params.expiresAt != 0, VaultExpiresAtZero());
        require(block.timestamp >= params.expiresAt, VaultNotExpired());

        address vaultAddr = vaultFactory.createReusableVault(params);
        uint256 n = tokens.length;
        for (uint256 i = 0; i < n; ++i) {
            IKiraReusableVault(payable(vaultAddr)).sweep(params, tokens[i], payable(params.refundAddress));
        }

        emit VaultRefunded(vaultAddr, params.refundAddress);
    }

    /* ================ Internal helpers ================ */

    /**
     * @notice Validates price data, checks the swap route's minimum output against the
     *         price-derived floor, transfers tokens to the executor, executes the swap,
     *         and sweeps the output back to the gateway.
     * @param sellPrice   Signed price for the sell token (swapRoute.tokenIn).
     * @param buyPrice    Signed price for the buy token (swapRoute.tokenOut).
     * @param route       Swap route; router must be non-zero.
     * @param sellAmount  Amount of sell token currently held in the gateway.
     * @param sellToken   Sell token address (for transfer to executor).
     */
    function _validateAndSwap(
        PriceData calldata sellPrice,
        PriceData calldata buyPrice,
        SwapRoute calldata route,
        uint256 sellAmount,
        IERC20 sellToken
    ) internal {
        require(pricer.validatePrice(sellPrice), InvalidPrice());
        require(pricer.validatePrice(buyPrice), InvalidPrice());

        TokenAmount memory minOut = SwapMath.computeMinSwapOutput(sellPrice, buyPrice, sellAmount, defaultSlippageBps);
        require(route.minAmountOut >= minOut.amount, SlippageTooHigh());

        TokenUtils.transfer(sellToken, payable(address(executor)), sellAmount);
        executor.swap(route);
        executor.sweepTo(route.tokenOut, payable(address(this)));
    }

    /**
     * @notice Delivers the full gateway balance of `token` to `recipient`,
     *         optionally via a payment handler decoded from `finalCallData`.
     * @dev finalCallData format: abi.encode(address handlerTo, bytes handlerCalldata).
     *      If finalCallData is empty, tokens are transferred directly to recipient.
     * @param token          Token to deliver (address(0) = native ETH).
     * @param recipient      Fallback recipient and direct-transfer destination.
     * @param finalCallData  Optional calldata for the payment handler.
     */
    function _deliver(IERC20 token, address recipient, bytes memory finalCallData) internal {
        uint256 amount = TokenUtils.getBalanceOf(token, address(this));
        if (amount == 0) return;

        if (finalCallData.length > 0) {
            (address handlerTo, bytes memory extraData) = abi.decode(finalCallData, (address, bytes));
            // Block self-calls to prevent reentrancy and state corruption.
            require(handlerTo != address(this) && handlerTo != address(executor), SelfCallForbidden());
            TokenUtils.transfer(token, payable(address(executor)), amount);
            executor.executeFinalCall(
                handlerTo, extraData, TokenAmount({token: token, amount: amount}), payable(recipient)
            );
        } else {
            TokenUtils.transfer(token, payable(recipient), amount);
        }
    }

    /**
     * @notice Transfers bridge input tokens from the gateway to KiraBridger and initiates the bridge transfer.
     * @param toChainId      Destination chain ID.
     * @param toAddress      Recipient on the destination chain.
     * @param bridgeTokenOut Token and amount to deliver on destination.
     * @param refundAddress  Where to refund tokens if the bridge fails.
     * @param extraData      Bridge-specific parameters.
     * @param bridgeToken    Token currently held in gateway to send to bridger.
     */
    function _bridgeOut(
        uint256 toChainId,
        address toAddress,
        TokenAmount calldata bridgeTokenOut,
        address refundAddress,
        bytes calldata extraData,
        IERC20 bridgeToken
    ) internal {
        uint256 balance = TokenUtils.getBalanceOf(bridgeToken, address(this));
        TokenUtils.transfer(bridgeToken, payable(address(kiraBridger)), balance);
        kiraBridger.sendToChain(toChainId, toAddress, bridgeTokenOut, refundAddress, extraData);
    }

    /**
     * @notice Computes the deterministic bridge landing address for a landing.
     *         Uses keccak256(abi.encode(landing)) as the CREATE2 salt.
     */
    function _landingAddress(BridgeLandingParams memory landing) internal view returns (address) {
        bytes32 salt = keccak256(abi.encode(landing));
        return Clones.predictDeterministicAddress(BRIDGE_LANDING_IMPL, salt);
    }

    /* ================ Receive ================ */

    /// @notice Accept native ETH from bridge or sweeps.
    receive() external payable {}
}
