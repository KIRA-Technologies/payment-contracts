// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

import {SwapRoute, ProcessVaultTransferParams} from "../../src/libraries/KiraPayTypes.sol";
import {TokenAmount} from "../../src/libraries/TokenUtils.sol";
import {KiraAcrossBridger} from "../../src/core/KiraAcrossBridger.sol";
import {BaseTest} from "./BaseTest.t.sol";
import {MockSwapRouter} from "./MockContracts.sol";

/// @notice Base contract for end-to-end integration tests.
///
/// Extends BaseTest with:
///   • KiraAcrossBridger wired when running on a fork (useRealBridger = true).
///   • A dedicated FLOW_TEST_ENV env var so integration and non-integration suites
///     can target different networks in the same CI run.
///   • Chain-resolved config: swapRouterAddr, payToken / receiveToken /
///     bridgeTkIn / bridgeTkOut, defaultPayAmount / defaultBridgeAmount.
///   • _makeIntegrationSwapRoute helpers — mock calldata (no-arg overload, works
///     in all envs) or caller-supplied real DEX calldata (swapData overload).
///
/// Non-integration tests inherit directly from BaseTest and always use mock
/// contracts in all three environments.
///
/// -----------------------------------------------------------------
/// Running environments
/// -----------------------------------------------------------------
///   Default (no env var set):
///     forge test --match-contract <IntegrationTest>
///
///   Base mainnet fork:
///     BASE_RPC_URL=<rpc> FLOW_TEST_ENV=BASE_MAINNET forge test --match-contract <...>
///
///   Ethereum mainnet fork:
///     ETH_RPC_URL=<rpc>  FLOW_TEST_ENV=ETH_MAINNET  forge test --match-contract <...>
///
/// -----------------------------------------------------------------
/// Fork behaviour
/// -----------------------------------------------------------------
///   • KiraAcrossBridger replaces MockBridgeAdapter for cross-chain flows.
///   • Swap tests still use MockSwapRouter (mock calldata) by default.
///     Pass pre-built real DEX calldata via _makeIntegrationSwapRoute(..., swapData)
///     once Uniswap-path tests are added.
///   • swapRouterAddr is whitelisted in KiraSwapExecutor after setup so
///     tests can call it directly when ready.
///   • defaultPayAmount and defaultBridgeAmount remain the same across all
///     envs (MockSwapRouter is deterministic; amounts are set independently
///     of real market prices).
abstract contract IntegrationBaseTest is BaseTest {
    /* ================ Chain constants ================ */

    /// Uniswap V3 SwapRouter02 on Base mainnet.
    address internal constant UNISWAP_V3_ROUTER_BASE = 0x2626664c2603336E57B271c5C0b26F421741e481;

    /// Uniswap V3 SwapRouter02 on Ethereum mainnet.
    address internal constant UNISWAP_V3_ROUTER_ETH = 0x68b3465833fb72A70ecDF485E0e4C7bD8665Fc45;

    /// WETH/USDC 0.05 % pool fee on Base.
    uint24 internal constant WETH_USDC_FEE_BASE = 500;

    /// WETH/USDC 0.05 % pool fee on Ethereum.
    uint24 internal constant WETH_USDC_FEE_ETH = 500;

    /* ================ Configurable per-chain state ================ */

    /// Real DEX router to whitelist in KiraSwapExecutor.
    /// LOCAL: address(mockRouter). Fork: Uniswap V3 SwapRouter02.
    address internal swapRouterAddr;

    /// Uniswap V3 pool fee tier for the active pair. 0 in LOCAL (unused).
    uint24 internal activePoolFee;

    /// Token the payer deposits on the source chain (e.g. WETH).
    IERC20 internal payToken;

    /// Token the recipient receives on the destination chain (e.g. USDC).
    IERC20 internal receiveToken;

    /// Token sent to the bridge on the source chain (e.g. USDC after swap).
    IERC20 internal bridgeTkIn;

    /// Token that arrives at the landing / vault on the destination chain.
    IERC20 internal bridgeTkOut;

    /// Default payer deposit for single-payment flow tests.
    uint256 internal defaultPayAmount;

    /// Default bridged amount for cross-chain flow tests (no-swap path).
    uint256 internal defaultBridgeAmount;

    /* ================ Setup ================ */

    function setUp() public virtual override {
        useRealBridger = true;
        _resolveFlowTestEnv(); // sets currentEnv before super.setUp() forks
        super.setUp();
        _resolveChainConfig();
        if (currentEnv != TestingEnv.LOCAL) {
            _whitelistSwapRouter();
        }
    }

    /// @dev Reads FLOW_TEST_ENV (separate from TEST_ENV used by non-integration tests)
    ///      and pre-sets currentEnv so super.setUp() creates the correct fork.
    function _resolveFlowTestEnv() internal {
        string memory flowEnv = vm.envOr("FLOW_TEST_ENV", string("LOCAL"));
        if (_strEq(flowEnv, "BASE_MAINNET")) {
            currentEnv = TestingEnv.BASE_MAINNET;
        } else if (_strEq(flowEnv, "ETH_MAINNET")) {
            currentEnv = TestingEnv.ETH_MAINNET;
        }
        // LOCAL is the zero-value default; leave currentEnv unchanged.
    }

    /// @dev Resolves per-chain configuration after the full Kira stack is deployed.
    ///      Child contracts may override to adjust specific fields; call super first.
    function _resolveChainConfig() internal virtual {
        if (currentEnv == TestingEnv.LOCAL) {
            swapRouterAddr = address(mockRouter);
            activePoolFee = 0;
            payToken = weth;
            receiveToken = usdc;
            bridgeTkIn = bridgeToken;
            bridgeTkOut = bridgeToken;
            defaultPayAmount = 1e18; // 1 WETH
            defaultBridgeAmount = 100e6; // 100 USDC-equivalent
        } else if (currentEnv == TestingEnv.BASE_MAINNET) {
            // On a Base fork usdc/weth are already the real mainnet contracts (set
            // by BaseTest._deployForkStack). bridgeToken == usdc on Base.
            swapRouterAddr = UNISWAP_V3_ROUTER_BASE;
            activePoolFee = WETH_USDC_FEE_BASE;
            payToken = weth;
            receiveToken = usdc;
            bridgeTkIn = usdc;
            bridgeTkOut = usdc;
            defaultPayAmount = 1e18; // keep same as LOCAL; MockSwapRouter is still deterministic
            defaultBridgeAmount = 100e6;
        } else {
            // ETH_MAINNET
            swapRouterAddr = UNISWAP_V3_ROUTER_ETH;
            activePoolFee = WETH_USDC_FEE_ETH;
            payToken = weth;
            receiveToken = usdc;
            bridgeTkIn = usdc;
            bridgeTkOut = usdc;
            defaultPayAmount = 1e18;
            defaultBridgeAmount = 100e6;
        }
    }

    /// @dev Whitelists the real DEX router in KiraSwapExecutor.
    ///      Only called for fork environments — mockRouter is already whitelisted
    ///      by BaseTest._configureRoles().
    function _whitelistSwapRouter() internal {
        vm.prank(OWNER);
        executor.addRouter(swapRouterAddr);
    }

    /* ================ Swap route helpers ================ */

    /// @notice Builds a SwapRoute using MockSwapRouter calldata.
    ///         Works identically in all three environments — use this until real
    ///         DEX calldata is added via the overload below.
    function _makeIntegrationSwapRoute(
        IERC20 tokenIn,
        uint256 amountIn,
        IERC20 tokenOut,
        uint256 amountOut,
        address surplusRecipient
    ) internal view returns (SwapRoute memory) {
        return SwapRoute({
            router: address(mockRouter),
            data: abi.encodeCall(MockSwapRouter.swap, (address(tokenIn), amountIn, address(tokenOut), amountOut)),
            tokenIn: tokenIn,
            amountIn: amountIn,
            tokenOut: tokenOut,
            surplusRecipient: surplusRecipient
        });
    }

    /// @notice Builds a SwapRoute with caller-supplied real DEX calldata.
    ///         Uses swapRouterAddr (Uniswap V3 on fork, mockRouter on LOCAL).
    ///         The recipient encoded inside swapData must be address(executor)
    ///         so the executor receives tokenOut and can route it onward.
    function _makeIntegrationSwapRoute(
        IERC20 tokenIn,
        uint256 amountIn,
        IERC20 tokenOut,
        uint256 minAmountOut,
        address surplusRecipient,
        bytes memory swapData
    ) internal view returns (SwapRoute memory) {
        return SwapRoute({
            router: swapRouterAddr,
            data: swapData,
            tokenIn: tokenIn,
            amountIn: amountIn,
            tokenOut: tokenOut,
            surplusRecipient: surplusRecipient
        });
    }

    /* ================ Across bridge helpers ================ */

    /// @notice Returns the `bridgeExtraData` bytes for `processInvoice` / `processVaultTransfer`.
    ///         LOCAL: empty bytes (MockBridgeAdapter ignores extra data).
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
    ///         Drop-in replacement for _defaultProcessVaultTransferParams in cross-chain vault
    ///         integration tests — ensures real SpokePool receives well-formed ExtraData on forks.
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
}
