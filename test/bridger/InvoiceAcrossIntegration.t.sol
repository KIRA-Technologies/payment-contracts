// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

import {InvoiceState} from "../../src/interfaces/IKiraPayGateway.sol";
import {Invoice, ClaimInvoiceParams} from "../../src/libraries/KiraPayTypes.sol";
import {TokenAmount} from "../../src/libraries/TokenUtils.sol";
import {KiraAcrossBridger} from "../../src/core/KiraAcrossBridger.sol";
import {V3SpokePoolInterface} from "../../src/bridgers/V3SpokePoolInterface.sol";

import {IntegrationBaseTest} from "../base/IntegrationBaseTest.t.sol";

/// @notice Across integration tests for invoice flows on a Base fork.
/// @dev Runs real source-chain depositV3 calls and simulates destination delivery with `deal`.
///      Run with:
///      BASE_RPC_URL=<rpc> FLOW_TEST_ENV=BASE_MAINNET forge test \
///        --match-contract InvoiceAcrossIntegrationTest -vvv
contract InvoiceAcrossIntegrationTest is IntegrationBaseTest {
    /* ================ Quote constants ================ */

    // Bridge-only quote loaded from:
    // test/fixture/acrossExactOutputQuoteErc20.json
    // Type: bridgeableToBridgeable / exactOutput (USDC Base -> USDC Ethereum).
    struct Erc20BridgeQuote {
        uint256 bridgeInAmount; // depositV3 inputAmount on Base
        uint256 bridgeOutAmount; // depositV3 outputAmount on destination
        uint32 quoteTimestamp; // swapTx.data slot 8
        uint32 fillDeadline; // swapTx.data slot 9
        address exclusiveRelayer; // swapTx.data slot 7
        uint32 exclusivityDl; // swapTx.data slot 10
    }

    // Native quote loaded from:
    // test/fixture/acrossExactOutputQuoteNative.json
    // Type: bridgeableToBridgeable / exactOutput (WETH Base -> WETH Ethereum).
    // _depositNative forwards msg.value; SpokePool wraps to WETH internally.
    struct NativeEthBridgeQuote {
        uint256 ethInAmount; // depositV3 inputAmount (native ETH)
        uint256 wethOutAmount; // depositV3 outputAmount (WETH)
        uint32 quoteTimestamp; // swapTx.data slot 8
        uint32 fillDeadline; // swapTx.data slot 9
        address exclusiveRelayer; // swapTx.data slot 7
        uint32 exclusivityDl; // swapTx.data slot 10
    }

    /* ================ Setup ================ */

    function setUp() public override {
        super.setUp();

        // Override default single-fork route with the real Base -> Ethereum output token.
        if (currentEnv == TestingEnv.BASE_MAINNET) {
            _deployAcrossBridger(SPOKE_POOL_ON_BASE, activeDstChainId, USDC_ON_BASE, USDC_ON_ETH);
        }
    }

    /* ================ Test Bridging flows ================ */

    /// @notice End-to-end ERC20 invoice flow using a real Across quote.
    /// @dev Source bridge call is real; destination fill is simulated with `deal`.
    function test_flow_invoice_acrossBridge_erc20_processAndClaim() public {
        if (currentEnv != TestingEnv.BASE_MAINNET) {
            vm.skip(true);
            return;
        }

        Erc20BridgeQuote memory q = _loadBridgeQuote();

        // Keep quoteTimestamp within SpokePool depositQuoteTimeBuffer.
        vm.warp(q.quoteTimestamp);

        // Use USDC_BASE as the simulated destination token on the Base fork.
        // The actual bridge output token sent to SpokePool remains USDC_ON_ETH.
        Invoice memory invoice = Invoice({
            toChainId: activeDstChainId,
            accountId: ACCOUNT_ID,
            recipientAddress: RECIPIENT,
            toToken: usdc,
            toAmount: q.bridgeOutAmount,
            refundAddress: REFUND_ADDR,
            nonce: 42,
            expiresAt: q.fillDeadline,
            finalCallData: ""
        });
        bytes32 invoiceHash = keccak256(abi.encode(invoice));
        address vaultAddr = invoiceFactory.getInvoiceAddress(invoice);

        // Fund vault with bridge input amount.
        deal(USDC_ON_BASE, vaultAddr, q.bridgeInAmount);

        bytes memory attestation = _invoiceAttestation(invoice, block.timestamp + 365 days);

        vm.prank(RELAYER);
        gateway.processInvoice(
            invoice,
            _processInvoiceParams(
                usdc,
                TokenAmount({token: IERC20(USDC_ON_ETH), amount: q.bridgeOutAmount}),
                q.bridgeInAmount,
                _emptyPriceData(),
                _emptyPriceData(),
                _noSwapRoute(),
                _bridgeQuoteExtraData(q),
                attestation
            )
        );

        // Source-side bridge call completed.
        assertEq(uint256(gateway.invoiceStates(invoiceHash)), uint256(InvoiceState.PROCESSING));

        // Simulate destination chain context.
        vm.chainId(activeDstChainId);

        // Simulate destination relayer fill by crediting invoice vault.
        deal(address(usdc), vaultAddr, q.bridgeOutAmount);
        uint256 recipientBefore = usdc.balanceOf(RECIPIENT);

        bytes memory destAttestation = _invoiceAttestation(invoice, block.timestamp + 365 days);
        vm.prank(RELAYER);
        gateway.claimInvoice(
            invoice,
            ClaimInvoiceParams({
                bridgeTokenOut: TokenAmount({token: usdc, amount: q.bridgeOutAmount}),
                bridgeTokenOutPrice: _emptyPriceData(),
                toTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                overheadFee: 0,
                attestation: destAttestation
            })
        );

        assertEq(usdc.balanceOf(RECIPIENT), recipientBefore + q.bridgeOutAmount);
        assertEq(uint256(gateway.invoiceStates(invoiceHash)), uint256(InvoiceState.COMPLETE));
    }

    /// @notice End-to-end native ETH invoice flow using a real Across quote.
    /// @dev Exercises `_depositNative` via bridgeTokenIn = address(0).
    function test_flow_invoice_acrossBridge_nativeEth_processAndClaim() public {
        if (currentEnv != TestingEnv.BASE_MAINNET) {
            vm.skip(true);
            return;
        }

        NativeEthBridgeQuote memory q = _loadNativeEthBridgeQuote();

        // Override route to native ETH input and WETH destination output.
        _deployAcrossBridger(SPOKE_POOL_ON_BASE, activeDstChainId, address(0), WETH_ON_ETH);

        // Sanity-check route mapping.
        {
            (address storedIn, address storedOut) = acrossBridger.bridgeRouteMapping(activeDstChainId);
            assertEq(storedIn, address(0));
            assertEq(storedOut, WETH_ON_ETH);
            assertEq(acrossBridger.getBridgeTokenIn(activeDstChainId, IERC20(WETH_ON_ETH)), address(0));
        }

        // Keep quoteTimestamp within SpokePool depositQuoteTimeBuffer.
        vm.warp(q.quoteTimestamp);

        // Use WETH_ON_BASE as destination stand-in on a Base fork.
        Invoice memory invoice = Invoice({
            toChainId: activeDstChainId,
            accountId: ACCOUNT_ID,
            recipientAddress: RECIPIENT,
            toToken: weth,
            toAmount: q.wethOutAmount,
            refundAddress: REFUND_ADDR,
            nonce: 44,
            expiresAt: q.fillDeadline,
            finalCallData: ""
        });
        bytes32 invoiceHash = keccak256(abi.encode(invoice));
        address vaultAddr = invoiceFactory.getInvoiceAddress(invoice);

        // Fund vault with native ETH bridge input.
        vm.deal(vaultAddr, q.ethInAmount);

        bytes memory attestation = _invoiceAttestation(invoice, block.timestamp + 365 days);

        vm.prank(RELAYER);
        gateway.processInvoice(
            invoice,
            _processInvoiceParams(
                IERC20(address(0)),
                TokenAmount({token: IERC20(WETH_ON_ETH), amount: q.wethOutAmount}),
                q.ethInAmount,
                _emptyPriceData(),
                _emptyPriceData(),
                _noSwapRoute(),
                _nativeEthBridgeExtraData(q),
                attestation
            )
        );

        // Source-side bridge call completed.
        assertEq(uint256(gateway.invoiceStates(invoiceHash)), uint256(InvoiceState.PROCESSING));

        // Simulate destination chain context.
        vm.chainId(activeDstChainId);

        // Simulate destination relayer fill by crediting invoice vault.
        deal(address(weth), vaultAddr, q.wethOutAmount);
        uint256 recipientBefore = weth.balanceOf(RECIPIENT);

        bytes memory destAttestation = _invoiceAttestation(invoice, block.timestamp + 365 days);
        vm.prank(RELAYER);
        gateway.claimInvoice(
            invoice,
            ClaimInvoiceParams({
                bridgeTokenOut: TokenAmount({token: weth, amount: q.wethOutAmount}),
                bridgeTokenOutPrice: _emptyPriceData(),
                toTokenPrice: _emptyPriceData(),
                swapRoute: _noSwapRoute(),
                overheadFee: 0,
                attestation: destAttestation
            })
        );

        assertEq(weth.balanceOf(RECIPIENT), recipientBefore + q.wethOutAmount);
        assertEq(uint256(gateway.invoiceStates(invoiceHash)), uint256(InvoiceState.COMPLETE));
    }

    /* ================ Test branch coverage ================ */

    /// @notice Constructor reverts on route length mismatch.
    function test_constructor_revertsOnMismatchedRouteLengths() public {
        uint256[] memory chainIds = new uint256[](2);
        chainIds[0] = 1;
        chainIds[1] = 8453;

        KiraAcrossBridger.AcrossBridgeRoute[] memory routes = new KiraAcrossBridger.AcrossBridgeRoute[](1);
        routes[0] = KiraAcrossBridger.AcrossBridgeRoute({bridgeTokenIn: address(0), bridgeTokenOut: address(0)});

        vm.expectRevert(KiraAcrossBridger.WrongBridgeRoutesLength.selector);
        new KiraAcrossBridger(V3SpokePoolInterface(address(0)), address(0), address(0), chainIds, routes);
    }

    /// @notice getBridgeTokenIn reverts when no route is registered for the requested chainId.
    function test_getBridgeTokenIn_revertsOnRouteNotFound() public {
        KiraAcrossBridger bridger = _makeSimpleBridger(1, address(usdc), address(usdc));
        vm.expectRevert(KiraAcrossBridger.BridgeRouteNotFound.selector);
        bridger.getBridgeTokenIn(999, IERC20(address(usdc)));
    }

    /// @notice getBridgeTokenIn reverts when the requested bridgeTokenOut doesn't match the route.
    function test_getBridgeTokenIn_revertsOnBadBridgeToken() public {
        KiraAcrossBridger bridger = _makeSimpleBridger(1, address(usdc), address(usdc));
        vm.expectRevert(KiraAcrossBridger.BadBridgeToken.selector);
        bridger.getBridgeTokenIn(1, IERC20(address(weth)));
    }

    /// @notice sendToChain reverts when toChainId equals the current chain.
    function test_sendToChain_revertsOnSameChain() public {
        KiraAcrossBridger bridger = _makeSimpleBridger(1, address(usdc), address(usdc));
        vm.expectRevert(KiraAcrossBridger.SameChain.selector);
        bridger.sendToChain(
            block.chainid,
            address(0),
            TokenAmount({token: IERC20(address(usdc)), amount: 1}),
            address(usdc),
            1,
            address(0),
            bytes32(0),
            ""
        );
    }

    /// @notice sendToChain reverts when bridgeTokenOut.amount is zero.
    function test_sendToChain_revertsOnZeroAmount() public {
        KiraAcrossBridger bridger = _makeSimpleBridger(activeDstChainId, address(usdc), address(usdc));
        vm.expectRevert(KiraAcrossBridger.ZeroAmount.selector);
        bridger.sendToChain(
            activeDstChainId,
            address(0),
            TokenAmount({token: IERC20(address(usdc)), amount: 0}),
            address(usdc),
            0,
            address(0),
            bytes32(0),
            ""
        );
    }

    /// @notice sendToChain reverts when no route exists for toChainId.
    function test_sendToChain_revertsOnRouteNotFound() public {
        // Register a different chain route, then call on an unconfigured chain.
        KiraAcrossBridger bridger = _makeSimpleBridger(activeDstChainId + 99, address(usdc), address(usdc));
        vm.expectRevert(KiraAcrossBridger.BridgeRouteNotFound.selector);
        bridger.sendToChain(
            activeDstChainId,
            address(0),
            TokenAmount({token: IERC20(address(usdc)), amount: 1}),
            address(usdc),
            1,
            address(0),
            bytes32(0),
            ""
        );
    }

    /// @notice sendToChain reverts when bridgeTokenOut mismatches the route.
    function test_sendToChain_revertsOnBadBridgeTokenOut() public {
        KiraAcrossBridger bridger = _makeSimpleBridger(activeDstChainId, address(usdc), address(usdc));
        vm.expectRevert(KiraAcrossBridger.BadBridgeToken.selector);
        bridger.sendToChain(
            activeDstChainId,
            address(0),
            TokenAmount({token: IERC20(address(weth)), amount: 1}),
            address(usdc),
            1,
            address(0),
            bytes32(0),
            ""
        );
    }

    /// @notice sendToChain reverts when bridgeTokenIn mismatches the route.
    function test_sendToChain_revertsOnBadBridgeTokenIn() public {
        KiraAcrossBridger bridger = _makeSimpleBridger(activeDstChainId, address(usdc), address(usdc));
        vm.expectRevert(KiraAcrossBridger.BadBridgeToken.selector);
        bridger.sendToChain(
            activeDstChainId,
            address(0),
            TokenAmount({token: IERC20(address(usdc)), amount: 1}),
            address(weth),
            1,
            address(0),
            bytes32(0),
            ""
        );
    }

    /// @notice _depositNative reverts when msg.value != inAmount.
    function test_sendToChain_revertsOnETHAmountMismatch() public {
        // Native input route triggers _depositNative.
        KiraAcrossBridger bridger = _makeSimpleBridger(activeDstChainId, address(0), address(usdc));
        bytes memory extraData = abi.encode(
            KiraAcrossBridger.ExtraData({
                exclusiveRelayer: address(0), quoteTimestamp: 0, fillDeadline: 0, exclusivityDeadline: 0, message: ""
            })
        );
        vm.expectRevert(KiraAcrossBridger.ETHAmountMismatch.selector);
        bridger.sendToChain{value: 0}(
            activeDstChainId,
            address(0),
            TokenAmount({token: IERC20(address(usdc)), amount: 1}),
            address(0),
            1,
            address(0),
            bytes32(0),
            extraData
        );
    }

    /* ================ Helpers ================ */

    /// @notice Loads native bridge quote values from fixture JSON.
    /// @dev Decodes quoteTimestamp/fillDeadline/exclusiveRelayer/exclusivityDl from swapTx.data.
    function _loadNativeEthBridgeQuote() internal view returns (NativeEthBridgeQuote memory q) {
        string memory json = vm.readFile("test/fixture/acrossExactOutputQuoteNative.json");

        q.ethInAmount = vm.parseJsonUint(json, ".inputAmount");
        q.wethOutAmount = vm.parseJsonUint(json, ".minOutputAmount");

        bytes memory data = vm.parseJsonBytes(json, ".swapTx.data");
        q.exclusiveRelayer = address(uint160(uint256(_callDataSlot(data, 7))));
        q.quoteTimestamp = uint32(uint256(_callDataSlot(data, 8)));
        q.fillDeadline = uint32(uint256(_callDataSlot(data, 9)));
        q.exclusivityDl = uint32(uint256(_callDataSlot(data, 10)));
    }

    /// @notice Encodes KiraAcrossBridger.ExtraData from a native quote.
    function _nativeEthBridgeExtraData(NativeEthBridgeQuote memory q) internal pure returns (bytes memory) {
        return abi.encode(
            KiraAcrossBridger.ExtraData({
                exclusiveRelayer: q.exclusiveRelayer,
                quoteTimestamp: q.quoteTimestamp,
                fillDeadline: q.fillDeadline,
                exclusivityDeadline: q.exclusivityDl,
                message: ""
            })
        );
    }

    /// @notice Loads ERC20 bridge quote values from fixture JSON.
    /// @dev Decodes quoteTimestamp/fillDeadline/exclusiveRelayer/exclusivityDl from swapTx.data.
    function _loadBridgeQuote() internal view returns (Erc20BridgeQuote memory q) {
        string memory json = vm.readFile("test/fixture/acrossExactOutputQuoteErc20.json");

        q.bridgeInAmount = vm.parseJsonUint(json, ".inputAmount");
        q.bridgeOutAmount = vm.parseJsonUint(json, ".minOutputAmount");

        // swapTx.data is raw depositV3 calldata.
        bytes memory data = vm.parseJsonBytes(json, ".swapTx.data");
        q.exclusiveRelayer = address(uint160(uint256(_callDataSlot(data, 7))));
        q.quoteTimestamp = uint32(uint256(_callDataSlot(data, 8)));
        q.fillDeadline = uint32(uint256(_callDataSlot(data, 9)));
        q.exclusivityDl = uint32(uint256(_callDataSlot(data, 10)));
    }

    /// @dev Reads one 32-byte slot from ABI calldata in memory.
    function _callDataSlot(bytes memory data, uint256 slotIndex) internal pure returns (bytes32 result) {
        uint256 offset = 4 + slotIndex * 32;
        assembly {
            result := mload(add(add(data, 32), offset))
        }
    }

    /// @dev Encodes KiraAcrossBridger.ExtraData from an ERC20 quote.
    function _bridgeQuoteExtraData(Erc20BridgeQuote memory q) internal pure returns (bytes memory) {
        return abi.encode(
            KiraAcrossBridger.ExtraData({
                exclusiveRelayer: q.exclusiveRelayer,
                quoteTimestamp: q.quoteTimestamp,
                fillDeadline: q.fillDeadline,
                exclusivityDeadline: q.exclusivityDl,
                message: ""
            })
        );
    }

    /// @notice Deploys a KiraAcrossBridger with one route for `chainId`.
    /// @dev Uses address(this) as gateway so tests can call sendToChain directly.
    function _makeSimpleBridger(uint256 chainId, address tokenIn, address tokenOut)
        private
        returns (KiraAcrossBridger)
    {
        uint256[] memory chainIds = new uint256[](1);
        chainIds[0] = chainId;
        KiraAcrossBridger.AcrossBridgeRoute[] memory routes = new KiraAcrossBridger.AcrossBridgeRoute[](1);
        routes[0] = KiraAcrossBridger.AcrossBridgeRoute({bridgeTokenIn: tokenIn, bridgeTokenOut: tokenOut});
        return new KiraAcrossBridger(V3SpokePoolInterface(address(0)), address(this), address(0), chainIds, routes);
    }
}
