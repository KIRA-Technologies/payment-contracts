// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {MessageHashUtils} from "openzeppelin-contracts/contracts/utils/cryptography/MessageHashUtils.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {Clones} from "openzeppelin-contracts/contracts/proxy/Clones.sol";

import {KiraPayGateway} from "../../src/core/KiraPayGateway.sol";
import {KiraSwapExecutor} from "../../src/core/KiraSwapExecutor.sol";
import {KiraPayPricer} from "../../src/core/KiraPayPricer.sol";
import {KiraInvoiceFactory} from "../../src/core/KiraInvoiceFactory.sol";
import {KiraReusableVaultFactory} from "../../src/core/KiraReusableVaultFactory.sol";
import {KiraBridger} from "../../src/core/KiraBridger.sol";
import {ProtocolFeeManager} from "../../src/core/ProtocolFeeManager.sol";
import {KiraUserRegistry} from "../../src/core/KiraUserRegistry.sol";

import {IProtocolFeeManager} from "../../src/interfaces/IProtocolFeeManager.sol";
import {PriceData} from "../../src/interfaces/IKiraPayPricer.sol";

import {
    Invoice,
    ProcessInvoiceParams,
    ProcessVaultTransferParams,
    ReusableVaultParams,
    SwapRoute,
    BridgeLandingParams
} from "../../src/libraries/KiraPayTypes.sol";
import {TokenAmount} from "../../src/libraries/TokenUtils.sol";

import {ERC1967Proxy} from "openzeppelin-contracts/contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {MockERC20, MockSwapRouter, MockBridgeAdapter, MockPaymentHandler} from "./MockContracts.sol";

/// @notice Base test contract. Deploys the full Kira stack with mock dependencies.
/// All test files should inherit from this contract.
///
/// Fork mode: set BASE_RPC_URL env var to run against a live Base network fork.
///   forge test --fork-url $BASE_RPC_URL
///   FORK_URL=<rpc> forge test
abstract contract BaseTest is Test {
    using MessageHashUtils for bytes32;

    /* ================ Constants ================ */

    uint256 internal constant SIGNER_PK = 0xDEADBEEF01234567890ABCDEF;
    address internal signerAddr;

    uint256 internal constant ATTESTATION_SIGNER_PK = 0xA1100000000000000000000000000001;
    address internal attestationSignerAddr;

    uint256 internal constant MAX_PRICE_AGE = 5 minutes;
    uint256 internal constant DEFAULT_SLIPPAGE_BPS = 100; // 1%

    /// @dev Must match `KiraPayGateway` `INVOICE_ATTESTATION_TYPEHASH`.
    bytes32 internal constant INVOICE_ATTESTATION_TYPEHASH =
        keccak256("InvoiceAttestation(bytes32 invoiceHash,uint256 validBefore)");

    /// @dev Must match `KiraPayGateway` `VAULT_ATTESTATION_TYPEHASH`.
    bytes32 internal constant VAULT_ATTESTATION_TYPEHASH =
        keccak256("VaultAttestation(bytes32 paramHash,uint256 validBefore)");

    // Prices in USD with 18 decimals
    uint256 internal constant USDC_PRICE = 1e18; // $1.00
    uint256 internal constant ETH_PRICE = 3000e18; // $3000.00
    uint256 internal constant WBTC_PRICE = 60000e18; // $60,000.00

    address internal constant OWNER = address(0x0001);
    address internal constant RELAYER = address(0x0002);
    address internal constant PAYER = address(0x0003);
    address internal constant RECIPIENT = address(0x0004);
    address internal constant REFUND_ADDR = address(0x0005);
    address internal constant FEE_COLLECTOR = address(0x0006);
    address internal constant GUARDIAN = address(0x0007);

    /// @notice Merchant user id used in tests for `Invoice.userId` / `ReusableVaultParams.userId` and fee config.
    bytes32 internal constant USER_ID = bytes32(uint256(1));

    // Destination chain for cross-chain tests (different from block.chainid which defaults to 31337)
    uint256 internal constant DEST_CHAIN_ID = 8453; // Base mainnet

    /* ================ Deployed Contracts ================ */

    KiraPayGateway internal gateway;
    KiraSwapExecutor internal executor;
    KiraPayPricer internal pricer;
    KiraInvoiceFactory internal invoiceFactory;
    KiraReusableVaultFactory internal vaultFactory;
    KiraBridger internal kiraBridger;
    ProtocolFeeManager internal feeManager;
    KiraUserRegistry internal userRegistry;

    /* ================ Mocks ================ */

    MockERC20 internal usdc; // 6-decimal stablecoin
    MockERC20 internal weth; // 18-decimal ETH wrapper
    MockERC20 internal bridgeToken; // 6-decimal token used as bridge input/output
    MockSwapRouter internal mockRouter;
    MockBridgeAdapter internal mockAdapter;
    MockPaymentHandler internal mockHandler;

    /* ================ Setup ================ */

    function setUp() public virtual {
        signerAddr = vm.addr(SIGNER_PK);
        attestationSignerAddr = vm.addr(ATTESTATION_SIGNER_PK);

        // -------------------------------------------------------
        // Deploy mock tokens
        // -------------------------------------------------------
        usdc = new MockERC20("USD Coin", "USDC", 6);
        weth = new MockERC20("Wrapped Ether", "WETH", 18);
        bridgeToken = new MockERC20("Bridge USDC", "bUSDC", 6);

        // -------------------------------------------------------
        // Deploy core contracts — gateway address is predicted
        // before deployment to satisfy circular dependency.
        //
        // Deploy order:
        //   nonce+0: feeManager
        //   nonce+1: registryImpl
        //   nonce+2: registryProxy (ERC1967)
        //   nonce+3: pricer
        //   nonce+4: executor
        //   nonce+5: kiraBridger
        //   nonce+6: invoiceFactory
        //   nonce+7: vaultFactory
        //   nonce+8: gateway
        // -------------------------------------------------------
        uint256 deployerNonce = vm.getNonce(address(this));
        feeManager = new ProtocolFeeManager(OWNER, FEE_COLLECTOR);
        {
            KiraUserRegistry registryImpl = new KiraUserRegistry();
            bytes memory initData =
                abi.encodeCall(KiraUserRegistry.initialize, (OWNER, IProtocolFeeManager(address(feeManager))));
            ERC1967Proxy registryProxy = new ERC1967Proxy(address(registryImpl), initData);
            userRegistry = KiraUserRegistry(address(registryProxy));
        }
        address predictedGateway = vm.computeCreateAddress(address(this), deployerNonce + 8);

        pricer = new KiraPayPricer(signerAddr, MAX_PRICE_AGE);
        executor = new KiraSwapExecutor(predictedGateway, IProtocolFeeManager(address(feeManager)), OWNER);
        kiraBridger = new KiraBridger(predictedGateway, OWNER);
        invoiceFactory = new KiraInvoiceFactory(predictedGateway);
        vaultFactory = new KiraReusableVaultFactory(predictedGateway);
        gateway = new KiraPayGateway(
            OWNER,
            executor,
            pricer,
            invoiceFactory,
            vaultFactory,
            kiraBridger,
            feeManager,
            userRegistry,
            attestationSignerAddr,
            DEFAULT_SLIPPAGE_BPS
        );
        assertEq(address(gateway), predictedGateway, "Gateway address prediction mismatch");

        vm.startPrank(OWNER);
        feeManager.setRegistrar(address(userRegistry));
        userRegistry.addUser(USER_ID, PAYER, RECIPIENT, address(usdc), block.chainid, 0, 0);
        vm.stopPrank();

        // -------------------------------------------------------
        // Deploy mock periphery
        // -------------------------------------------------------
        mockRouter = new MockSwapRouter();
        mockAdapter = new MockBridgeAdapter(address(bridgeToken), 100e6);
        mockHandler = new MockPaymentHandler();

        // Fund mock router with tokens so it can fulfil swaps
        usdc.mint(address(mockRouter), 1_000_000e6);
        weth.mint(address(mockRouter), 1_000e18);
        bridgeToken.mint(address(mockRouter), 1_000_000e6);
        vm.deal(address(mockRouter), 1_000 ether);

        // -------------------------------------------------------
        // Configure roles
        // -------------------------------------------------------
        vm.startPrank(OWNER);
        gateway.setRelayer(RELAYER, true);
        executor.addRouter(address(mockRouter));
        executor.addHandler(address(mockHandler));
        kiraBridger.setChainAdapter(DEST_CHAIN_ID, mockAdapter);
        vm.stopPrank();

        // Give payer tokens
        usdc.mint(PAYER, 100_000e6);
        weth.mint(PAYER, 100e18);
        bridgeToken.mint(PAYER, 100_000e6);
        vm.deal(PAYER, 100 ether);

        // Give relayer tokens for fast-finish scenarios
        usdc.mint(RELAYER, 100_000e6);
        weth.mint(RELAYER, 100e18);
        vm.deal(RELAYER, 100 ether);
        vm.prank(RELAYER);
        usdc.approve(address(gateway), type(uint256).max);
        vm.prank(RELAYER);
        weth.approve(address(gateway), type(uint256).max);
    }

    /* ================ Price Signing Helpers ================ */

    /// @notice Signs price data using the test signer key.
    ///         Matches KiraPayPricer's exact hash construction.
    function _signPrice(address pricerAddr, address token, uint256 priceUsd, uint256 timestamp)
        internal
        view
        returns (bytes memory)
    {
        bytes32 messageHash = keccak256(abi.encodePacked(pricerAddr, token, priceUsd, timestamp, block.chainid));
        bytes32 ethHash = messageHash.toEthSignedMessageHash();
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(SIGNER_PK, ethHash);
        return abi.encodePacked(r, s, v);
    }

    /// @notice Creates a valid PriceData at the current block timestamp.
    function _makePriceData(address token, uint256 priceUsd) internal view returns (PriceData memory) {
        uint256 ts = block.timestamp;
        return PriceData({
            token: token, priceUsd: priceUsd, timestamp: ts, signature: _signPrice(address(pricer), token, priceUsd, ts)
        });
    }

    /// @notice Creates a valid PriceData with a custom pricer (for unit tests of KiraPayPricer).
    function _makePriceDataFor(address pricerAddr, address token, uint256 priceUsd)
        internal
        view
        returns (PriceData memory)
    {
        uint256 ts = block.timestamp;
        return PriceData({
            token: token, priceUsd: priceUsd, timestamp: ts, signature: _signPrice(pricerAddr, token, priceUsd, ts)
        });
    }

    /// @notice Creates a stale PriceData (timestamp too old).
    function _makeStalePrice(address token, uint256 priceUsd) internal view returns (PriceData memory) {
        uint256 ts = block.timestamp - MAX_PRICE_AGE - 1;
        return PriceData({
            token: token, priceUsd: priceUsd, timestamp: ts, signature: _signPrice(address(pricer), token, priceUsd, ts)
        });
    }

    /// @notice Creates a PriceData signed by a wrong key.
    function _makeWrongSignerPrice(address token, uint256 priceUsd) internal view returns (PriceData memory) {
        uint256 wrongPk = 0xBADBADBADBADBAD;
        uint256 ts = block.timestamp;
        bytes32 hash = keccak256(abi.encodePacked(address(pricer), token, priceUsd, ts, block.chainid));
        bytes32 ethHash = hash.toEthSignedMessageHash();
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(wrongPk, ethHash);
        return PriceData({token: token, priceUsd: priceUsd, timestamp: ts, signature: abi.encodePacked(r, s, v)});
    }

    /* ================ Invoice Helpers ================ */

    /// @notice Builds a valid same-chain invoice.
    function _makeInvoice(IERC20 toToken, uint256 toAmount) internal view returns (Invoice memory) {
        return Invoice({
            toChainId: block.chainid,
            userId: USER_ID,
            recipientAddress: RECIPIENT,
            toToken: toToken,
            toAmount: toAmount,
            refundAddress: REFUND_ADDR,
            nonce: 1,
            expiresAt: block.timestamp + 1 hours,
            finalCallData: ""
        });
    }

    /// @notice Builds a cross-chain invoice.
    function _makeCrossChainInvoice(IERC20 toToken, uint256 toAmount) internal view returns (Invoice memory) {
        return Invoice({
            toChainId: DEST_CHAIN_ID,
            userId: USER_ID,
            recipientAddress: RECIPIENT,
            toToken: toToken,
            toAmount: toAmount,
            refundAddress: REFUND_ADDR,
            nonce: 1,
            expiresAt: block.timestamp + 1 hours,
            finalCallData: ""
        });
    }

    /// @notice Builds an expired invoice.
    function _makeExpiredInvoice(IERC20 toToken, uint256 toAmount) internal pure returns (Invoice memory) {
        return Invoice({
            toChainId: 1,
            userId: USER_ID,
            recipientAddress: RECIPIENT,
            toToken: toToken,
            toAmount: toAmount,
            refundAddress: REFUND_ADDR,
            nonce: 1,
            expiresAt: 1, // Far in the past
            finalCallData: ""
        });
    }

    /// @notice Deposits `amount` of `token` into the invoice vault.
    ///         Returns the predicted vault address.
    function _depositToInvoice(Invoice memory invoice, IERC20 token, uint256 amount)
        internal
        returns (address vaultAddr)
    {
        vaultAddr = invoiceFactory.getInvoiceAddress(invoice);
        vm.prank(PAYER);
        token.transfer(vaultAddr, amount);
    }

    /// @notice Deposits native ETH into the invoice vault.
    function _depositEthToInvoice(Invoice memory invoice, uint256 amount) internal returns (address vaultAddr) {
        vaultAddr = invoiceFactory.getInvoiceAddress(invoice);
        vm.prank(PAYER);
        (bool ok,) = vaultAddr.call{value: amount}("");
        require(ok, "ETH deposit failed");
    }

    /* ================ Vault Helpers ================ */

    /// @notice Builds a same-chain reusable vault.
    function _makeVaultParams(IERC20 toToken) internal view returns (ReusableVaultParams memory) {
        return ReusableVaultParams({
            toChainId: block.chainid,
            userId: USER_ID,
            toToken: toToken,
            toAddress: RECIPIENT,
            refundAddress: REFUND_ADDR,
            finalCallData: "",
            expiresAt: block.timestamp + 1 hours
        });
    }

    /// @notice Builds a cross-chain reusable vault.
    function _makeCrossChainVaultParams(IERC20 toToken) internal view returns (ReusableVaultParams memory) {
        return ReusableVaultParams({
            toChainId: DEST_CHAIN_ID,
            userId: USER_ID,
            toToken: toToken,
            toAddress: RECIPIENT,
            refundAddress: REFUND_ADDR,
            finalCallData: "",
            expiresAt: block.timestamp + 1 hours
        });
    }

    /// @notice Builds an expired vault.
    function _makeExpiredVaultParams(IERC20 toToken) internal pure returns (ReusableVaultParams memory) {
        return ReusableVaultParams({
            toChainId: 1,
            userId: USER_ID,
            toToken: toToken,
            toAddress: RECIPIENT,
            refundAddress: REFUND_ADDR,
            finalCallData: "",
            expiresAt: 1 // non-zero and expired
        });
    }

    /// @notice Deposits `amount` of `token` into the vault.
    function _depositToVault(ReusableVaultParams memory params, IERC20 token, uint256 amount)
        internal
        returns (address vaultAddr)
    {
        vaultAddr = vaultFactory.getReusableVaultAddress(params);
        vm.prank(PAYER);
        token.transfer(vaultAddr, amount);
    }

    /* ================ Swap Route Helpers ================ */

    /// @notice Builds an ERC20 → ERC20 swap route for the mock router.
    function _makeSwapRoute(IERC20 tokenIn, uint256 amountIn, IERC20 tokenOut, uint256 amountOut)
        internal
        view
        returns (SwapRoute memory)
    {
        bytes memory data =
            abi.encodeCall(MockSwapRouter.swap, (address(tokenIn), amountIn, address(tokenOut), amountOut));
        return SwapRoute({
            router: address(mockRouter),
            data: data,
            tokenIn: tokenIn,
            amountIn: amountIn,
            tokenOut: tokenOut,
            surplusRecipient: REFUND_ADDR
        });
    }

    /// @notice Empty swap route (no swap).
    function _noSwapRoute() internal pure returns (SwapRoute memory) {
        return SwapRoute({
            router: address(0),
            data: "",
            tokenIn: IERC20(address(0)),
            amountIn: 0,
            tokenOut: IERC20(address(0)),
            surplusRecipient: address(0)
        });
    }

    /* ================ Final Call Helpers ================ */

    /// @notice Builds finalCallData for the mock ERC20 payment handler.
    function _makeFinalCallData(IERC20 token, uint256 amount) internal view returns (bytes memory) {
        bytes memory handlerCalldata = abi.encodeCall(MockPaymentHandler.handleERC20, (token, amount, ""));
        return abi.encode(address(mockHandler), handlerCalldata);
    }

    /* ================ BridgeLandingParams Helpers ================ */

    /// @notice Builds landing params for a vault cross-chain transfer.
    function _makeLandingParams(address vaultAddr, bytes32 relaySalt, IERC20 bridgeTk, uint256 bridgeAmount)
        internal
        view
        returns (BridgeLandingParams memory)
    {
        return BridgeLandingParams({
            vaultAddr: vaultAddr,
            relaySalt: relaySalt,
            bridgeTokenOut: TokenAmount({token: bridgeTk, amount: bridgeAmount}),
            sourceChainId: block.chainid
        });
    }

    /// @notice Computes the deterministic landing address for a BridgeLandingParams.
    ///         The deployer must be the gateway because cloneDeterministic is called from there.
    function _computeLandingAddr(BridgeLandingParams memory landing) internal view returns (address) {
        bytes32 salt = keccak256(abi.encode(landing));
        return Clones.predictDeterministicAddress(gateway.BRIDGE_LANDING_IMPL(), salt, address(gateway));
    }

    /* ================ Empty price data ================ */

    /// @notice Zero-value price data (for no-swap paths where pricer is not called).
    function _emptyPriceData() internal pure returns (PriceData memory) {
        return PriceData({token: address(0), priceUsd: 0, timestamp: 0, signature: ""});
    }

    /* ================ Kira gateway helpers ================ */

    /// @notice Bundles the non-invoice args for `KiraPayGateway.processInvoice` (tests and scripts).
    function _processInvoiceParams(
        IERC20 paymentToken,
        TokenAmount memory bridgeTokenOut,
        PriceData memory paymentTokenPrice,
        PriceData memory secondTokenPrice,
        SwapRoute memory swapRoute,
        bytes memory bridgeExtraData,
        bytes memory attestation
    ) internal pure returns (ProcessInvoiceParams memory) {
        return ProcessInvoiceParams({
            paymentToken: paymentToken,
            bridgeTokenOut: bridgeTokenOut,
            paymentTokenPrice: paymentTokenPrice,
            secondTokenPrice: secondTokenPrice,
            swapRoute: swapRoute,
            bridgeExtraData: bridgeExtraData,
            attestation: attestation
        });
    }

    /// @notice No swap, empty prices, zero `bridgeTokenOut` — typical same-chain or simple cross-chain test setup.
    function _defaultProcessInvoiceParams(IERC20 paymentToken, bytes memory attestation)
        internal
        pure
        returns (ProcessInvoiceParams memory)
    {
        return _processInvoiceParams(
            paymentToken,
            TokenAmount({token: IERC20(address(0)), amount: 0}),
            _emptyPriceData(),
            _emptyPriceData(),
            _noSwapRoute(),
            "",
            attestation
        );
    }

    /// @notice Bundles non-vault args for `KiraPayGateway.processVaultTransfer`.
    function _processVaultTransferParams(
        IERC20 paymentToken,
        uint256 paidAmount,
        TokenAmount memory bridgeTokenOut,
        bytes32 relaySalt,
        PriceData memory paymentTokenPrice,
        PriceData memory secondTokenPrice,
        SwapRoute memory swapRoute,
        bytes memory bridgeExtraData,
        bytes memory attestation
    ) internal pure returns (ProcessVaultTransferParams memory) {
        return ProcessVaultTransferParams({
            paymentToken: paymentToken,
            paidAmount: paidAmount,
            bridgeTokenOut: bridgeTokenOut,
            relaySalt: relaySalt,
            paymentTokenPrice: paymentTokenPrice,
            secondTokenPrice: secondTokenPrice,
            swapRoute: swapRoute,
            bridgeExtraData: bridgeExtraData,
            attestation: attestation
        });
    }

    /// @notice Default vault transfer params: no swap, empty prices, no bridge extra data.
    function _defaultProcessVaultTransferParams(
        IERC20 paymentToken,
        uint256 paidAmount,
        TokenAmount memory bridgeTokenOut,
        bytes32 relaySalt,
        bytes memory attestation
    ) internal pure returns (ProcessVaultTransferParams memory) {
        return _processVaultTransferParams(
            paymentToken,
            paidAmount,
            bridgeTokenOut,
            relaySalt,
            _emptyPriceData(),
            _emptyPriceData(),
            _noSwapRoute(),
            "",
            attestation
        );
    }

    /* ================ Attestation Helpers ================ */

    /// @notice EIP-712 invoice attestation for `processInvoice` / `fastFinishInvoice` / `claimInvoice`.
    /// @dev Digest computed locally to avoid an external call to `gateway.getInvoiceAttestationDigest`.
    ///      An external call here would consume `vm.prank` before the gateway function call.
    ///      Domain params ("KiraPayGateway", "1") must stay in sync with the gateway constructor.
    function _invoiceAttestation(Invoice memory invoice, uint256 validBefore) internal view returns (bytes memory) {
        bytes32 digest = _invoiceAttestationDigest(invoice, validBefore);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(ATTESTATION_SIGNER_PK, digest);
        return abi.encode(validBefore, abi.encodePacked(r, s, v));
    }

    function _invoiceAttestationDigest(Invoice memory invoice, uint256 validBefore) internal view returns (bytes32) {
        bytes32 invoiceHash = keccak256(abi.encode(invoice));
        bytes32 structHash = keccak256(abi.encode(INVOICE_ATTESTATION_TYPEHASH, invoiceHash, validBefore));
        bytes32 domainSeparator = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256(bytes("KiraPayGateway")),
                keccak256(bytes("1")),
                block.chainid,
                address(gateway)
            )
        );
        return MessageHashUtils.toTypedDataHash(domainSeparator, structHash);
    }

    /// @notice EIP-712 vault attestation for `processVaultTransfer` / `fastFinishVaultTransfer` / `claimVaultTransfer`.
    /// @dev Same prank-consumption constraint as `_invoiceAttestation` — digest computed locally.
    function _vaultAttestation(ReusableVaultParams memory params, uint256 validBefore)
        internal
        view
        returns (bytes memory)
    {
        bytes32 digest = _vaultAttestationDigest(params, validBefore);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(ATTESTATION_SIGNER_PK, digest);
        return abi.encode(validBefore, abi.encodePacked(r, s, v));
    }

    function _vaultAttestationDigest(ReusableVaultParams memory params, uint256 validBefore)
        internal
        view
        returns (bytes32)
    {
        bytes32 paramHash = keccak256(abi.encode(params));
        bytes32 structHash = keccak256(abi.encode(VAULT_ATTESTATION_TYPEHASH, paramHash, validBefore));
        bytes32 domainSeparator = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256(bytes("KiraPayGateway")),
                keccak256(bytes("1")),
                block.chainid,
                address(gateway)
            )
        );
        return MessageHashUtils.toTypedDataHash(domainSeparator, structHash);
    }
}
