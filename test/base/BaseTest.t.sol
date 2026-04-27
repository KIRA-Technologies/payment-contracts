// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {console} from "forge-std/console.sol";
import {MessageHashUtils} from "openzeppelin-contracts/contracts/utils/cryptography/MessageHashUtils.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {Clones} from "openzeppelin-contracts/contracts/proxy/Clones.sol";
import {ERC1967Proxy} from "openzeppelin-contracts/contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {KiraPayGateway} from "../../src/core/KiraPayGateway.sol";
import {KiraSwapExecutor} from "../../src/core/KiraSwapExecutor.sol";
import {KiraPayPricer} from "../../src/core/KiraPayPricer.sol";
import {KiraInvoiceFactory} from "../../src/core/KiraInvoiceFactory.sol";
import {KiraReusableVaultFactory} from "../../src/core/KiraReusableVaultFactory.sol";
import {KiraBridger} from "../../src/core/KiraBridger.sol";
import {KiraAcrossBridger} from "../../src/core/KiraAcrossBridger.sol";
import {ProtocolFeeManager} from "../../src/core/ProtocolFeeManager.sol";
import {KiraUserRegistry} from "../../src/core/KiraUserRegistry.sol";

import {IProtocolFeeManager} from "../../src/interfaces/IProtocolFeeManager.sol";
import {IKiraBridger} from "../../src/interfaces/IKiraBridger.sol";
import {PriceData} from "../../src/interfaces/IKiraPayPricer.sol";
import {IV3SpokePool} from "../../src/bridgers/IV3SpokePool.sol";

import {
    Invoice,
    ProcessInvoiceParams,
    ProcessVaultTransferParams,
    ReusableVaultParams,
    SwapRoute,
    BridgeLandingParams
} from "../../src/libraries/KiraPayTypes.sol";
import {TokenAmount} from "../../src/libraries/TokenUtils.sol";

import {MockERC20, MockSwapRouter, MockBridgeAdapter, MockPaymentHandler} from "./MockContracts.sol";

/// @notice Base test contract. Deploys the full Kira stack with mock dependencies.
/// All test files should inherit from this contract.
///
/// -----------------------------------------------------------------
/// Environments
/// -----------------------------------------------------------------
///   LOCAL (default) — mock ERC20 tokens, no network fork.
///   BASE_MAINNET    — forks Base mainnet, uses real USDC/WETH. Requires BASE_RPC_URL.
///   ETH_MAINNET     — forks Ethereum mainnet, uses real USDC/WETH. Requires ETH_RPC_URL.
///
/// Select via the TEST_ENV environment variable:
///   TEST_ENV=BASE_MAINNET BASE_RPC_URL=<rpc> forge test
///   TEST_ENV=ETH_MAINNET  ETH_RPC_URL=<rpc>  forge test
///
/// A child contract may also pre-set `currentEnv` before calling super.setUp()
/// to force a specific environment programmatically.
///
/// -----------------------------------------------------------------
/// Fork mode notes
/// -----------------------------------------------------------------
///   • deal() is used instead of MockERC20.mint() in fork mode.
///   • Kira contracts are always deployed fresh (they are not on mainnet yet).
///   • Mock periphery (router, bridge adapter, payment handler) is also deployed
///     fresh — wiring in real DEX/bridge adapters is left to specific tests.
///   • activeDstChainId replaces the hardcoded DEST_CHAIN_ID constant for
///     cross-chain helpers. On a Base fork block.chainid == 8453 == DEST_CHAIN_ID,
///     which would make every cross-chain invoice appear same-chain; activeDstChainId
///     is set to 1 on Base and 8453 on Ethereum to avoid the collision.
///   • Use _makeFlowCrossChainInvoice() / _makeFlowCrossChainVaultParams() in tests
///     that must work across all three environments.
abstract contract BaseTest is Test {
    using MessageHashUtils for bytes32;

    /* ================ Environment switch ================ */

    enum TestingEnv {
        LOCAL,
        BASE_MAINNET,
        ETH_MAINNET
    }

    /// Resolved in setUp(). May be pre-set by a child contract before calling super.setUp().
    TestingEnv internal currentEnv;

    uint256 internal baseForkId;
    uint256 internal ethForkId;

    /// Fork-aware destination chain ID for cross-chain test helpers.
    /// LOCAL: 8453 | BASE_MAINNET: 1 | ETH_MAINNET: 8453
    uint256 internal activeDstChainId;

    /* ================ Well-known mainnet token addresses ================ */

    address internal constant USDC_ON_BASE = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address internal constant WETH_ON_BASE = 0x4200000000000000000000000000000000000006;

    address internal constant USDC_ON_ETH = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant WETH_ON_ETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;

    // Across Protocol V3 SpokePool addresses.
    // Both chains deploy the same contract address via CREATE2.
    address internal constant SPOKE_POOL_ON_BASE = 0x09aea4b2242abC8bb4BB78D537A67a245A7bEC64;
    address internal constant SPOKE_POOL_ON_ETH = 0x5c7BCd6E7De5423a257D81B442095A1a6ced35C5;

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

    // Destination chain for cross-chain tests (different from block.chainid which defaults to 8453).
    // NOTE: in fork mode use activeDstChainId instead — on a Base fork this constant equals block.chainid.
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

    // Real Across adapter — deployed only in fork environments (null in LOCAL).
    KiraAcrossBridger internal acrossBridger;

    /* ================ Setup ================ */

    function setUp() public virtual {
        // Honour a pre-set env; otherwise resolve from TEST_ENV, defaulting to LOCAL.
        if (currentEnv == TestingEnv.LOCAL) {
            string memory name = vm.envOr("TEST_ENV", string("LOCAL"));
            if (_strEq(name, "BASE_MAINNET")) currentEnv = TestingEnv.BASE_MAINNET;
            else if (_strEq(name, "ETH_MAINNET")) currentEnv = TestingEnv.ETH_MAINNET;
        }
        _setupEnvironment(currentEnv);
    }

    function _setupEnvironment(TestingEnv env) internal virtual {
        if (env == TestingEnv.LOCAL) {
            activeDstChainId = DEST_CHAIN_ID;
            _deployLocalStack();
            console.log("Start testing on local");
        } else if (env == TestingEnv.BASE_MAINNET) {
            baseForkId = vm.createFork(vm.envString("BASE_RPC_URL"));
            vm.selectFork(baseForkId);
            activeDstChainId = 1; // Ethereum is the cross-chain target from Base
            _deployForkStack(USDC_ON_BASE, WETH_ON_BASE, USDC_ON_BASE, activeDstChainId);
            // Deploy KiraAcrossBridger pointing at the real Base SpokePool.
            // Route: USDC_ON_BASE in/out — single-fork simulation uses the same token address
            // on both sides; the SpokePool validates only the input-token route.
            _deployAcrossBridger(SPOKE_POOL_ON_BASE, activeDstChainId, USDC_ON_BASE, USDC_ON_BASE);
            assertEq(vm.activeFork(), baseForkId);
            console.log("Start testing on Base mainnet");
        } else if (env == TestingEnv.ETH_MAINNET) {
            ethForkId = vm.createFork(vm.envString("ETH_RPC_URL"));
            vm.selectFork(ethForkId);
            activeDstChainId = 8453; // Base is the cross-chain target from Ethereum
            _deployForkStack(USDC_ON_ETH, WETH_ON_ETH, USDC_ON_ETH, activeDstChainId);
            // Deploy KiraAcrossBridger pointing at the real Ethereum SpokePool.
            _deployAcrossBridger(SPOKE_POOL_ON_ETH, activeDstChainId, USDC_ON_ETH, USDC_ON_ETH);
            assertEq(vm.activeFork(), ethForkId);
            console.log("Start testing on Ethereum mainnet");
        } else {
            revert("BaseTest: unknown TestingEnv");
        }
    }

    // -----------------------------------------------------------------
    // LOCAL stack — mock tokens + MockERC20.mint() for funding
    // -----------------------------------------------------------------

    function _deployLocalStack() internal {
        signerAddr = vm.addr(SIGNER_PK);
        attestationSignerAddr = vm.addr(ATTESTATION_SIGNER_PK);

        usdc = new MockERC20("USD Coin", "USDC", 6);
        weth = new MockERC20("Wrapped Ether", "WETH", 18);
        bridgeToken = new MockERC20("Bridge USDC", "bUSDC", 6);

        _deployKiraStack();
        _deployMockPeriphery();

        usdc.mint(address(mockRouter), 1_000_000e6);
        weth.mint(address(mockRouter), 1_000e18);
        bridgeToken.mint(address(mockRouter), 1_000_000e6);
        vm.deal(address(mockRouter), 1_000 ether);

        _configureRoles(DEST_CHAIN_ID);

        usdc.mint(PAYER, 100_000e6);
        weth.mint(PAYER, 100e18);
        bridgeToken.mint(PAYER, 100_000e6);
        vm.deal(PAYER, 100 ether);

        usdc.mint(RELAYER, 100_000e6);
        weth.mint(RELAYER, 100e18);
        vm.deal(RELAYER, 100 ether);
        vm.prank(RELAYER);
        usdc.approve(address(gateway), type(uint256).max);
        vm.prank(RELAYER);
        weth.approve(address(gateway), type(uint256).max);
    }

    // -----------------------------------------------------------------
    // FORK stack — real token addresses + deal() for funding
    // -----------------------------------------------------------------

    /// @notice Deploys a complete Kira stack on the active fork.
    ///         usdc/weth/bridgeToken are cast to the supplied mainnet addresses;
    ///         deal() patches their balanceOf storage directly.
    function _deployForkStack(address usdcAddr, address wethAddr, address bridgeTokenAddr, uint256 dstChainId)
        internal
    {
        signerAddr = vm.addr(SIGNER_PK);
        attestationSignerAddr = vm.addr(ATTESTATION_SIGNER_PK);

        // Cast real addresses — mint() is never called on these in fork mode.
        usdc = MockERC20(usdcAddr);
        weth = MockERC20(wethAddr);
        bridgeToken = MockERC20(bridgeTokenAddr);

        _deployKiraStack();
        _deployMockPeriphery();

        deal(usdcAddr, address(mockRouter), 1_000_000e6);
        deal(wethAddr, address(mockRouter), 1_000e18);
        if (bridgeTokenAddr != usdcAddr) deal(bridgeTokenAddr, address(mockRouter), 1_000_000e6);
        vm.deal(address(mockRouter), 1_000 ether);

        _configureRoles(dstChainId);

        deal(usdcAddr, PAYER, 100_000e6);
        deal(wethAddr, PAYER, 100e18);
        if (bridgeTokenAddr != usdcAddr) deal(bridgeTokenAddr, PAYER, 100_000e6);
        vm.deal(PAYER, 100 ether);

        deal(usdcAddr, RELAYER, 100_000e6);
        deal(wethAddr, RELAYER, 100e18);
        vm.deal(RELAYER, 100 ether);
        vm.prank(RELAYER);
        usdc.approve(address(gateway), type(uint256).max);
        vm.prank(RELAYER);
        weth.approve(address(gateway), type(uint256).max);
    }

    // -----------------------------------------------------------------
    // Shared deployment helpers
    // -----------------------------------------------------------------

    /// @notice Deploys the full Kira contract stack.
    ///         Must be called after usdc/weth/bridgeToken are set (local or fork addresses).
    ///
    ///         Nonce-based gateway address prediction works regardless of how many
    ///         contracts were deployed before this call, because deployerNonce is
    ///         captured immediately before the first deployment here:
    ///
    ///           nonce+0 feeManager    | nonce+1 registryImpl  | nonce+2 registryProxy
    ///           nonce+3 pricer        | nonce+4 executor       | nonce+5 kiraBridger
    ///           nonce+6 invoiceFactory | nonce+7 vaultFactory  | nonce+8 gateway
    function _deployKiraStack() internal {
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
    }

    /// @notice Deploys MockSwapRouter, MockBridgeAdapter, MockPaymentHandler.
    ///         Must be called after bridgeToken is set.
    function _deployMockPeriphery() internal {
        mockRouter = new MockSwapRouter();
        mockAdapter = new MockBridgeAdapter(address(bridgeToken), 100e6);
        mockHandler = new MockPaymentHandler();
    }

    /// @notice Grants relayer role, whitelists router/handler, registers bridge adapter.
    function _configureRoles(uint256 dstChainId) internal {
        vm.startPrank(OWNER);
        gateway.setRelayer(RELAYER, true);
        executor.addRouter(address(mockRouter));
        executor.addHandler(address(mockHandler));
        kiraBridger.setChainAdapter(dstChainId, mockAdapter);
        vm.stopPrank();
    }

    /// @notice Deploys KiraAcrossBridger with a zero-fee route for `dstChainId` and registers it
    ///         as the chain adapter, replacing the mockAdapter wired by _configureRoles.
    ///         Called only in fork environments after _configureRoles.
    ///
    ///         Both bridgeTokenIn and bridgeTokenOut are set to the same stablecoin address.
    ///         A single-fork simulation keeps a single token namespace; the SpokePool validates
    ///         the inputToken+destinationChainId route, not the outputToken.
    function _deployAcrossBridger(
        address spokePoolAddr,
        uint256 dstChainId,
        address bridgeTokenInAddr,
        address bridgeTokenOutAddr
    ) internal {
        uint256[] memory chainIds = new uint256[](1);
        chainIds[0] = dstChainId;
        KiraAcrossBridger.AcrossBridgeRoute[] memory routes = new KiraAcrossBridger.AcrossBridgeRoute[](1);
        routes[0] = KiraAcrossBridger.AcrossBridgeRoute({
            bridgeTokenIn: bridgeTokenInAddr, bridgeTokenOut: bridgeTokenOutAddr, pctFee: 0, flatFee: 0
        });
        acrossBridger =
            new KiraAcrossBridger(IV3SpokePool(spokePoolAddr), address(kiraBridger), address(weth), chainIds, routes);
        vm.prank(OWNER);
        kiraBridger.setChainAdapter(dstChainId, IKiraBridger(address(acrossBridger)));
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

    /// @notice Builds a cross-chain invoice (toChainId = DEST_CHAIN_ID = 8453).
    ///         In fork mode use _makeFlowCrossChainInvoice() to avoid chainid collision.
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

    /// @notice Builds a cross-chain invoice using activeDstChainId.
    ///         Safe to use in all three environments (LOCAL, BASE_MAINNET, ETH_MAINNET).
    function _makeFlowCrossChainInvoice(IERC20 toToken, uint256 toAmount) internal view returns (Invoice memory) {
        return Invoice({
            toChainId: activeDstChainId,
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

    /// @notice Builds a cross-chain reusable vault (toChainId = DEST_CHAIN_ID = 8453).
    ///         In fork mode use _makeFlowCrossChainVaultParams() to avoid chainid collision.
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

    /// @notice Builds a cross-chain vault using activeDstChainId.
    ///         Safe to use in all three environments (LOCAL, BASE_MAINNET, ETH_MAINNET).
    function _makeFlowCrossChainVaultParams(IERC20 toToken) internal view returns (ReusableVaultParams memory) {
        return ReusableVaultParams({
            toChainId: activeDstChainId,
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

    /* ================ Across bridge helpers ================ */

    /// @notice Returns the `bridgeExtraData` bytes for `processInvoice` / `processVaultTransfer`.
    ///         LOCAL: empty (MockBridgeAdapter ignores extra data).
    ///         Fork:  ABI-encoded KiraAcrossBridger.ExtraData with a fresh quote timestamp
    ///                and a 6-hour fill deadline — satisfies the real SpokePool's validity checks.
    function _bridgeExtraData() internal view returns (bytes memory) {
        if (currentEnv == TestingEnv.LOCAL) return "";
        return abi.encode(
            KiraAcrossBridger.ExtraData({
                exclusiveRelayer: address(0),
                quoteTimestamp: uint32(block.timestamp),
                fillDeadline: uint32(block.timestamp + 6 hours),
                exclusivityDeadline: 0,
                message: ""
            })
        );
    }

    /// @notice No-swap vault transfer params that carry the correct bridge extra data.
    ///         Drop-in replacement for _defaultProcessVaultTransferParams in cross-chain vault tests.
    function _crossChainVaultTransferParams(
        IERC20 paymentToken,
        uint256 paidAmount,
        TokenAmount memory bridgeTokenOut,
        bytes32 relaySalt,
        bytes memory attestation
    ) internal view returns (ProcessVaultTransferParams memory) {
        return _processVaultTransferParams(
            paymentToken,
            paidAmount,
            bridgeTokenOut,
            relaySalt,
            _emptyPriceData(),
            _emptyPriceData(),
            _noSwapRoute(),
            _bridgeExtraData(),
            attestation
        );
    }

    /* ================ Utilities ================ */

    function _strEq(string memory a, string memory b) internal pure returns (bool) {
        return keccak256(bytes(a)) == keccak256(bytes(b));
    }
}
