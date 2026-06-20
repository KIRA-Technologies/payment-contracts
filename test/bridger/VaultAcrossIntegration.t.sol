// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

import {ReusableVaultParams, BridgeLandingParams, ClaimVaultTransferParams} from "../../src/libraries/KiraPayTypes.sol";
import {TokenAmount} from "../../src/libraries/TokenUtils.sol";
import {PriceData} from "../../src/interfaces/IKiraPayPricer.sol";
import {KiraAcrossBridger} from "../../src/core/KiraAcrossBridger.sol";

import {IntegrationBaseTest} from "../base/IntegrationBaseTest.t.sol";

/// @notice Across integration tests for reusable-vault cross-chain flows on a Base fork.
/// @dev Exercises processVaultTransfer/claimVaultTransfer with real source-chain depositV3 calls.
///      Destination delivery is simulated with `deal`.
///      Run with:
///      BASE_RPC_URL=<rpc> FLOW_TEST_ENV=BASE_MAINNET forge test \
///        --match-contract VaultAcrossIntegrationTest -vvv
contract VaultAcrossIntegrationTest is IntegrationBaseTest {
    /* ================ USDC bridge quote ================ */
    // Quote fixture: test/fixture/acrossExactInputQuoteErc20.json
    // Type: bridgeableToBridgeable / exactInput (USDC Base -> USDC Ethereum).

    struct BridgeQuote {
        uint256 bridgeInAmount; // depositV3 inputAmount on Base
        uint256 bridgeOutAmount; // depositV3 outputAmount on destination
        uint32 quoteTimestamp; // swapTx.data slot 8
        uint32 fillDeadline; // swapTx.data slot 9
        address exclusiveRelayer; // swapTx.data slot 7
        uint32 exclusivityDl; // swapTx.data slot 10
    }

    /* ================ Native ETH bridge quote ================ */
    // Quote fixture: test/fixture/acrossExactInputQuoteNative.json
    // Type: bridgeableToBridgeable / exactInput (WETH Base -> WETH Ethereum).
    // Native ETH is forwarded as msg.value and wrapped by SpokePool.

    struct NativeEthBridgeQuote {
        uint256 ethInAmount; // depositV3 inputAmount (native ETH)
        uint256 wethOutAmount; // depositV3 outputAmount (WETH)
        uint32 quoteTimestamp; // swapTx.data slot 8
        uint32 fillDeadline; // swapTx.data slot 9
        address exclusiveRelayer; // swapTx.data slot 7
        uint32 exclusivityDl; // swapTx.data slot 10
    }

    /* ================ Setup ================ */

    // No setUp override: IntegrationBaseTest keeps BASE_MAINNET route as
    // {USDC_ON_BASE -> USDC_ON_BASE}, which matches this vault test.
    //
    // Why this matters:
    // - processVaultTransfer derives landing salt from processParams.bridgeTokenOut.token.
    // - claimVaultTransfer re-derives it from landing.bridgeTokenOut.token.
    // - If those tokens differ, the landing address differs and claim cannot find funds.
    //
    // On a Base-only fork, we therefore use USDC_ON_BASE / WETH_ON_BASE as stand-ins for
    // both process and claim. Invoice tests do not have this constraint because invoice vault
    // identity is keyed by invoice hash, not bridgeTokenOut.

    /* ================ Tests ================ */

    /// @notice End-to-end ERC20 vault flow with a real Across quote.
    /// @dev Uses USDC_ON_BASE as destination stand-in to keep landing address deterministic.
    function test_flow_vault_acrossBridge_erc20_processAndClaim() public {
        if (currentEnv != TestingEnv.BASE_MAINNET) {
            vm.skip(true);
            return;
        }

        BridgeQuote memory q = _loadBridgeQuote();
        vm.warp(q.quoteTimestamp);

        ReusableVaultParams memory params = _makeCrossChainVaultParams(usdc);
        // Scope avoids stack-too-deep in processVaultTransfer call.
        {
            deal(USDC_ON_BASE, vaultFactory.getReusableVaultAddress(params), q.bridgeInAmount);
        }

        bytes32 relaySalt = bytes32(uint256(101));
        bytes memory attestation = _vaultAttestation(params, block.timestamp + 365 days);

        vm.prank(RELAYER);
        gateway.processVaultTransfer(
            params,
            _processVaultTransferParams(
                usdc,
                q.bridgeInAmount,
                // Must match landing token used below, otherwise landing address changes.
                TokenAmount({token: usdc, amount: q.bridgeOutAmount}),
                relaySalt,
                _emptyPriceData(),
                _emptyPriceData(),
                _noSwapRoute(),
                _bridgeQuoteExtraData(q),
                attestation
            )
        );

        // Compute expected landing from the same bridgeTokenOut token/amount.
        BridgeLandingParams memory landing =
            _makeLandingParams(vaultFactory.getReusableVaultAddress(params), relaySalt, usdc, q.bridgeOutAmount);
        address landingAddr = _computeLandingAddr(landing);
        assertTrue(gateway.bridgeLandingUsed(landingAddr));

        // Simulate destination chain context.
        vm.chainId(activeDstChainId);

        deal(address(usdc), landingAddr, q.bridgeOutAmount);
        uint256 recipientBefore = usdc.balanceOf(RECIPIENT);

        PriceData memory usdcPrice = _makePriceData(address(usdc), USDC_PRICE);
        bytes memory destAttestation = _vaultAttestation(params, block.timestamp + 365 days);

        vm.prank(RELAYER);
        gateway.claimVaultTransfer(
            landing,
            params,
            ClaimVaultTransferParams({
                bridgeTokenOutPrice: usdcPrice,
                toTokenPrice: usdcPrice,
                swapRoute: _noSwapRoute(),
                overheadFee: 0,
                attestation: destAttestation
            })
        );

        assertEq(usdc.balanceOf(RECIPIENT), recipientBefore + q.bridgeOutAmount);
        assertTrue(gateway.landingClaimed(landingAddr));
    }

    /// @notice End-to-end native ETH vault flow with a real Across quote.
    /// @dev Uses WETH_ON_BASE as destination stand-in to keep landing address deterministic.
    function test_flow_vault_acrossBridge_nativeEth_processAndClaim() public {
        if (currentEnv != TestingEnv.BASE_MAINNET) {
            vm.skip(true);
            return;
        }

        NativeEthBridgeQuote memory q = _loadNativeEthBridgeQuote();

        // Native route on source; WETH_ON_BASE kept as destination stand-in.
        _deployAcrossBridger(SPOKE_POOL_ON_BASE, activeDstChainId, address(0), WETH_ON_BASE);

        vm.warp(q.quoteTimestamp);

        ReusableVaultParams memory params = _makeCrossChainVaultParams(weth);
        // Scope avoids stack-too-deep in processVaultTransfer call.
        {
            vm.deal(vaultFactory.getReusableVaultAddress(params), q.ethInAmount);
        }

        bytes32 relaySalt = bytes32(uint256(102));
        bytes memory attestation = _vaultAttestation(params, block.timestamp + 365 days);

        vm.prank(RELAYER);
        gateway.processVaultTransfer(
            params,
            _processVaultTransferParams(
                IERC20(address(0)), // paymentToken = native ETH
                q.ethInAmount,
                // Must match landing token used below, otherwise landing address changes.
                TokenAmount({token: weth, amount: q.wethOutAmount}),
                relaySalt,
                _emptyPriceData(),
                _emptyPriceData(),
                _noSwapRoute(),
                _nativeBridgeExtraData(q),
                attestation
            )
        );

        // Compute expected landing from the same bridgeTokenOut token/amount.
        BridgeLandingParams memory landing =
            _makeLandingParams(vaultFactory.getReusableVaultAddress(params), relaySalt, weth, q.wethOutAmount);
        address landingAddr = _computeLandingAddr(landing);
        assertTrue(gateway.bridgeLandingUsed(landingAddr));

        // Simulate destination chain context.
        vm.chainId(activeDstChainId);

        deal(address(weth), landingAddr, q.wethOutAmount);
        uint256 recipientBefore = weth.balanceOf(RECIPIENT);

        PriceData memory wethPrice = _makePriceData(address(weth), ETH_PRICE);
        bytes memory destAttestation = _vaultAttestation(params, block.timestamp + 365 days);

        vm.prank(RELAYER);
        gateway.claimVaultTransfer(
            landing,
            params,
            ClaimVaultTransferParams({
                bridgeTokenOutPrice: wethPrice,
                toTokenPrice: wethPrice,
                swapRoute: _noSwapRoute(),
                overheadFee: 0,
                attestation: destAttestation
            })
        );

        assertEq(weth.balanceOf(RECIPIENT), recipientBefore + q.wethOutAmount);
        assertTrue(gateway.landingClaimed(landingAddr));
    }

    /* ================ Helpers ================ */

    function _loadBridgeQuote() internal view returns (BridgeQuote memory q) {
        string memory json = vm.readFile("test/fixture/acrossExactInputQuoteErc20.json");
        q.bridgeInAmount = vm.parseJsonUint(json, ".inputAmount");
        q.bridgeOutAmount = vm.parseJsonUint(json, ".minOutputAmount");
        bytes memory data = vm.parseJsonBytes(json, ".swapTx.data");
        q.exclusiveRelayer = address(uint160(uint256(_callDataSlot(data, 7))));
        q.quoteTimestamp = uint32(uint256(_callDataSlot(data, 8)));
        q.fillDeadline = uint32(uint256(_callDataSlot(data, 9)));
        q.exclusivityDl = uint32(uint256(_callDataSlot(data, 10)));
    }

    function _loadNativeEthBridgeQuote() internal view returns (NativeEthBridgeQuote memory q) {
        string memory json = vm.readFile("test/fixture/acrossExactInputQuoteNative.json");
        q.ethInAmount = vm.parseJsonUint(json, ".inputAmount");
        q.wethOutAmount = vm.parseJsonUint(json, ".minOutputAmount");
        bytes memory data = vm.parseJsonBytes(json, ".swapTx.data");
        q.exclusiveRelayer = address(uint160(uint256(_callDataSlot(data, 7))));
        q.quoteTimestamp = uint32(uint256(_callDataSlot(data, 8)));
        q.fillDeadline = uint32(uint256(_callDataSlot(data, 9)));
        q.exclusivityDl = uint32(uint256(_callDataSlot(data, 10)));
    }

    function _bridgeQuoteExtraData(BridgeQuote memory q) internal pure returns (bytes memory) {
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

    function _nativeBridgeExtraData(NativeEthBridgeQuote memory q) internal pure returns (bytes memory) {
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

    /// @dev Reads one 32-byte slot from ABI calldata in memory.
    function _callDataSlot(bytes memory data, uint256 slotIndex) internal pure returns (bytes32 result) {
        uint256 offset = 4 + slotIndex * 32;
        assembly {
            result := mload(add(add(data, 32), offset))
        }
    }
}
