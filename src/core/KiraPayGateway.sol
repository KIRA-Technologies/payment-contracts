// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import "openzeppelin-contracts/contracts/access/Ownable.sol";
import "openzeppelin-contracts/contracts/proxy/Clones.sol";
import "openzeppelin-contracts/contracts/utils/ReentrancyGuardTransient.sol";

import "./KiraBridgeLanding.sol";
import "./KiraInvoice.sol";
import "./KiraInvoiceFactory.sol";
import "./KiraReusableVault.sol";
import "./KiraReusableVaultFactory.sol";
import "./KiraSwapExecutor.sol";
import "../interfaces/IKiraBridger.sol";
import "../interfaces/IKiraPayPricer.sol";
import "../libraries/KiraPayTypes.sol";
import "../libraries/SwapMath.sol";
import "../libraries/TokenUtils.sol";

/// @notice Status of an invoice (per chain).
/// @dev An invoice can have different statuses before and after bridging.
enum InvoiceState {
    UNSEEN,
    PROCESSING,
    COMPLETE
}

/**
 * @notice Central orchestrator for Kira invoice and reusable vault payment flows.
 *
 * Handles both same-chain and cross-chain payments.
 * Cross-chain transfers use a bridge-and-claim pattern with optional fast-finish:
 *   source chain  →  processInvoice / startVaultTransfer  →  bridge
 *   dest chain    →  fastFinish* (optional)  →  claim*  →  delivery
 *
 * @dev finalCallData encoding: abi.encode(address handlerTo, bytes handlerExtradata).
 *      handlerTo must be registered in KiraSwapExecutor.
 *      The executor injects token and amount at delivery time via IKiraFinalHandler.
 *      On handler failure, tokens fall back to the recipient.
 */
contract KiraPayGateway is Ownable, ReentrancyGuardTransient {
    /* ================ Errors ================ */

    error ZeroAddress();
    error ZeroAmount();
    error NotRelayer();
    error ContractPaused();
    error InvoiceExpired();
    error InvoiceNotExpired();
    error InvoiceAlreadyProcessed();
    error InvoiceAlreadyClaimed();
    error InvoiceAlreadyFastFinished();
    error VaultNotExpired();
    error VaultExpiresAtZero();
    error landingAlreadyUsed();
    error landingAlreadyClaimed();
    error landingAlreadyFastFinished();
    error NothingToClaim();
    error InvalidPrice();
    error SlippageTooHigh();
    error SelfCallForbidden();
    error SameChainFinish();
    error TokenMismatchRequiresSwap();
    error NotOwnerOrGuardian();

    /* ================ Events ================ */

    event InvoiceProcessed(bytes32 indexed invoiceHash, address indexed invoiceVault, InvoiceState newState);
    event InvoiceFastFinished(bytes32 indexed invoiceHash, address indexed relayer);
    event InvoiceClaimed(bytes32 indexed invoiceHash, address indexed relayer);
    event InvoiceRefunded(bytes32 indexed invoiceHash, address indexed refundAddress);

    event VaultTransferStarted(address indexed vaultAddr, address indexed landingAddr, bytes32 indexed relaySalt);
    event VaultTransferFastFinished(address indexed landingAddr, address indexed relayer);
    event VaultTransferClaimed(address indexed landingAddr, address indexed relayer);
    event VaultRefunded(address indexed vaultAddr, address indexed refundAddress);

    event RelayerSet(address indexed relayer, bool allowed);
    event GatewayPaused(address indexed by);
    event GatewayUnpaused(address indexed by);
    event GuardianSet(address indexed oldGuardian, address indexed newGuardian);

    /* ================ State ================ */

    // --- Immutables ---

    /// @notice KiraBridgeLanding implementation deployed at construction.
    ///         All landing clones share this bytecode.
    address public immutable BRIDGE_LANDING_IMPL;

    // --- Contracts ---

    /// @notice KiraSwapExecutor — handles swaps and final-call delivery.
    KiraSwapExecutor public executor;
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
    /// @notice Mapping of relayer addresses to their allowed status.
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
        KiraSwapExecutor _executor,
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

    function setPricer(IKiraPayPricer _pricer) external onlyOwner {
        require(address(_pricer) != address(0), ZeroAddress());
        pricer = _pricer;
    }

    function setRelayer(address relayer, bool allowed) external onlyOwner {
        require(relayer != address(0), ZeroAddress());
        isRelayer[relayer] = allowed;
        emit RelayerSet(relayer, allowed);
    }

    function setDefaultSlippageBps(uint256 _slippageBps) external onlyOwner {
        require(_slippageBps <= 10_000, SlippageTooHigh());
        defaultSlippageBps = _slippageBps;
    }

    function setGuardian(address _guardian) external onlyOwner {
        emit GuardianSet(guardian, _guardian);
        guardian = _guardian;
    }

    /// @notice Pauses all relayer-facing functions. Refund functions remain callable.
    function pause() external onlyOwnerOrGuardian {
        paused = true;
        emit GatewayPaused(msg.sender);
    }

    function unpause() external onlyOwner {
        paused = false;
        emit GatewayUnpaused(msg.sender);
    }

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
     *                           Pass router = address(0) to skip swap.
     * @param bridgeExtraData    Bridge-specific parameters forwarded to KiraBridger.
     */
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
        KiraInvoice(payable(vaultAddr)).sweep(invoice, paymentToken, payable(address(this)));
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

    /**
     * @notice DESTINATION CHAIN. Relayer fronts invoice.toAmount of invoice.toToken immediately,
     *         without waiting for bridge settlement. The relayer is repaid at claimInvoice with the bridged funds.
     * @param invoice  The invoice to fast-finish. Must not be claimed or already fast-finished.
     */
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

    /**
     * @notice DESTINATION CHAIN. Pulls bridged funds from the invoice vault, then
     *         repays the fast-finisher (if any) or swaps and delivers to the recipient.
     * @param invoice            The invoice being claimed.
     * @param bridgeTokenOut     The token and amount the bridge delivered to the vault.
     * @param bridgeTokenOutPrice  Signed price for bridgeTokenOut.token.
     * @param toTokenPrice       Signed price for invoice.toToken.
     * @param swapRoute          Swap from bridgeToken → toToken.
     *                           Pass router = address(0) to skip swap (requires bridgeToken == toToken).
     */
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
        KiraInvoice(payable(vaultAddr)).sweep(invoice, bridgeTokenOut.token, payable(address(this)));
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

    /**
     * @notice ANY CHAIN. Refunds all listed tokens from an expired invoice vault to invoice.refundAddress.
     * @dev NOT gated by whenNotPaused — refunds must remain callable even when the gateway is paused.
     *      If processInvoice has already set the state to PROCESSING, the bridge is in-flight;
     *      use the bridge's native refund mechanism instead.
     * @param invoice  The invoice to refund.
     * @param token    Token to sweep back to refundAddress (include address(0) for ETH).
     */
    function refundInvoice(Invoice calldata invoice, IERC20 token) external {
        require(invoice.expiresAt != 0 && block.timestamp >= invoice.expiresAt, InvoiceNotExpired());
        bytes32 invoiceHash = keccak256(abi.encode(invoice));
        require(invoiceStates[invoiceHash] == InvoiceState.UNSEEN, InvoiceAlreadyProcessed());

        address vaultAddr = invoiceFactory.createInvoice(invoice);
        KiraInvoice(payable(vaultAddr)).sweep(invoice, token, payable(invoice.refundAddress));

        emit InvoiceRefunded(invoiceHash, invoice.refundAddress);
    }

    /* ================ Vault flow ================ */

    /**
     * @notice SOURCE CHAIN. Sweeps the reusable vault, optionally swaps,
     *         then bridges to the destination chain or delivers directly.
     * @dev The bridge recipient (landing address) is deterministic from BridgeLandingParams,
     *      so the relayer can compute it off-chain before calling.
     * @param params             Reusable vault params identifying the vault.
     * @param paymentToken       Token to sweep from the vault.
     * @param bridgeTokenOut     Token and amount to deliver on the destination chain.
     * @param relaySalt          Unique salt per transfer; prevents landing-address reuse.
     * @param paymentTokenPrice  Signed price for paymentToken.
     * @param secondTokenPrice   Signed price for swapRoute.tokenOut.
     * @param swapRoute          Swap from paymentToken → bridgeTokenIn (or toToken for same-chain).
     * @param bridgeExtraData    Bridge-specific parameters forwarded to KiraBridger.
     */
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
        KiraReusableVault(payable(vaultAddr)).sweep(params, paymentToken, payable(address(this)));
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

    /**
     * @notice DESTINATION CHAIN. Relayer fronts amountToDeliver of params.toToken immediately, without waiting for bridge settlement.
     *         The relayer is repaid at claimVaultTransfer with the bridged funds.
     * @param landing           Identifies the specific transfer.
     * @param params            Vault params that define the delivery target.
     * @param amountToDeliver   Amount of params.toToken the relayer delivers now.
     * @param bridgeTokenOutPrice  Signed price for bridgeTokenOut.token.
     * @param toTokenPrice      Signed price for params.toToken.
     */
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

    /**
     * @notice DESTINATION CHAIN. Deploys (or reuses) the bridge landing, pulls the
     *         bridged funds, then repays the fast-finisher or swaps and delivers.
     * @param landing           Identifies the specific transfer.
     * @param params            Vault params that define the delivery target.
     * @param bridgeTokenOutPrice  Signed price for landing.bridgeTokenOut.token.
     * @param toTokenPrice      Signed price for params.toToken.
     * @param swapRoute         Swap from bridgeToken → toToken. Pass router = address(0)
     *                          to skip swap (requires bridgeToken == toToken).
     */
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
        uint256 bridgedAmount = KiraBridgeLanding(payable(landingAddr)).pull(landing.bridgeTokenOut.token);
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

    /**
     * @notice ANY CHAIN. Refunds all listed tokens from an expired vault to params.refundAddress.
     * @dev NOT gated by whenNotPaused — refunds must remain callable even when the gateway is paused.
     * @param params  The vault params. expiresAt must be nonzero and in the past.
     * @param tokens  Tokens to sweep back (include address(0) for native ETH).
     */
    function refundVault(ReusableVaultParams calldata params, IERC20[] calldata tokens) external {
        require(params.expiresAt != 0, VaultExpiresAtZero());
        require(block.timestamp >= params.expiresAt, VaultNotExpired());

        address vaultAddr = vaultFactory.createReusableVault(params);
        uint256 n = tokens.length;
        for (uint256 i = 0; i < n; ++i) {
            KiraReusableVault(payable(vaultAddr)).sweep(params, tokens[i], payable(params.refundAddress));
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
