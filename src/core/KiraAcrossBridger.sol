// SPDX-License-Identifier: GPL-3.0-or-later
// Adapted from Daimo's DaimoPayBridger.sol
// https://github.com/daimo-eth/sdk/tree/master/packages/contract
// Original authors: Daimo, Inc.

pragma solidity ^0.8.28;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {IKiraBridger} from "../interfaces/IKiraBridger.sol";
import {V3SpokePoolInterface} from "../bridgers/V3SpokePoolInterface.sol";
import {TokenAmount} from "../libraries/TokenUtils.sol";

/**
 * @notice Across Protocol outbound adapter for KiraBridger.
 *         Implements IKiraBridger so KiraBridger can delegate
 *         sendToChain() and getBridgeTokenIn() to this contract.
 */
contract KiraAcrossBridger is IKiraBridger {
    using SafeERC20 for IERC20;

    /* ================ Structs ================ */

    struct AcrossBridgeRoute {
        address bridgeTokenIn;
        address bridgeTokenOut;
        /// Minimum percentage fee to pay the Across relayer on the source
        /// chain. The input amount should be at least this much larger than the
        /// output amount.
        /// 1% is represented as 1e16, 100% is 1e18, 50% is 5e17. This is how
        /// Across represents percentage fees.
        uint256 pctFee;
        /// Minimum flat fee to pay the Across relayer on the source chain.
        /// This fee is paid in bridgeTokenIn. The input amount should be at
        /// least this much larger than the output amount.
        uint256 flatFee;
    }

    struct ExtraData {
        /// Returned from the Across API.
        address exclusiveRelayer;
        /// Returned from the Across API.
        uint32 quoteTimestamp;
        /// Deadline to fill the Across quote before the quote expires.
        uint32 fillDeadline;
        /// Returned from the Across API.
        uint32 exclusivityDeadline;
        /// BridgeDelivery encoded by the gateway on the source chain.
        /// Carried opaquely by Across and decoded here on arrival.
        bytes message;
    }

    /* ================ Errors ================ */

    error WrongBridgeRoutesLength();
    error BridgeRouteNotFound();
    error BadBridgeToken();
    error SameChain();
    error ZeroAmount();
    error NotKiraBridger();
    error ETHAmountMismatch();

    /* ================ State ================ */

    uint256 private constant ONE_HUNDRED_PERCENT = 1e18;

    /// Across SpokePool contract address for this chain.
    V3SpokePoolInterface public immutable SPOKE_POOL;

    /// KiraBridger contract address
    address public immutable KIRA_BRIDGER;

    /// Wrapped native token address for this chain (e.g. WETH).
    /// Used as inputToken when depositing native ETH — the SpokePool requires
    /// inputToken == wrappedNativeToken when msg.value > 0, then wraps it internally.
    address public immutable WRAPPED_NATIVE_TOKEN;

    /// Mapping destination chainId to the bridge route for that chain.
    mapping(uint256 toChainId => AcrossBridgeRoute bridgeRoute) public bridgeRouteMapping;

    /* ================ Constructor ================ */

    constructor(
        V3SpokePoolInterface _spokePool,
        address _kiraBridger,
        address _wrappedNativeToken,
        uint256[] memory _toChainIds,
        AcrossBridgeRoute[] memory _bridgeRoutes
    ) {
        SPOKE_POOL = _spokePool;
        KIRA_BRIDGER = _kiraBridger;
        WRAPPED_NATIVE_TOKEN = _wrappedNativeToken;
        uint256 n = _toChainIds.length;
        require(n == _bridgeRoutes.length, WrongBridgeRoutesLength());
        for (uint256 i = 0; i < n; ++i) {
            bridgeRouteMapping[_toChainIds[i]] = _bridgeRoutes[i];
        }
    }

    /* ================ Modifiers ================ */

    modifier onlyKiraBridger() {
        _onlyKiraBridger();
        _;
    }

    function _onlyKiraBridger() internal view {
        require(msg.sender == KIRA_BRIDGER, NotKiraBridger());
    }

    /* ================ IKiraBridger — outbound ================ */

    /// @inheritdoc IKiraBridger
    function getBridgeTokenIn(uint256 toChainId, TokenAmount calldata bridgeTokenOut)
        external
        view
        returns (address bridgeTokenIn, uint256 inAmount)
    {
        (bridgeTokenIn, inAmount) = _getBridgeData(toChainId, bridgeTokenOut);
    }

    /// @inheritdoc IKiraBridger
    function sendToChain(
        uint256 toChainId,
        address toAddress,
        TokenAmount calldata bridgeTokenOut,
        address bridgeTokenIn,
        uint256 inAmount,
        address refundAddress,
        bytes calldata extraData
    ) external payable onlyKiraBridger {
        require(toChainId != block.chainid, SameChain());
        require(bridgeTokenOut.amount > 0, ZeroAmount());

        _validateRoute(toChainId, bridgeTokenOut, bridgeTokenIn);
        ExtraData memory extra = abi.decode(extraData, (ExtraData));

        if (bridgeTokenIn == address(0)) {
            _depositNative(toChainId, toAddress, bridgeTokenOut, inAmount, refundAddress, extra);
        } else {
            _depositErc20(toChainId, toAddress, bridgeTokenOut, bridgeTokenIn, inAmount, refundAddress, extra);
        }

        emit BridgeInitiated({
            fromAddress: msg.sender,
            fromToken: bridgeTokenIn,
            fromAmount: inAmount,
            toChainId: toChainId,
            toAddress: toAddress,
            toToken: address(bridgeTokenOut.token),
            toAmount: bridgeTokenOut.amount,
            refundAddress: refundAddress
        });
    }

    /// @notice Accept native ETH forwarded by KiraBridger before sendToChain().
    receive() external payable {}

    /* ================ Internal Functions ================ */

    function _validateRoute(uint256 toChainId, TokenAmount calldata bridgeTokenOut, address bridgeTokenIn)
        internal
        view
    {
        AcrossBridgeRoute memory route = bridgeRouteMapping[toChainId];
        require(route.bridgeTokenOut != address(0), BridgeRouteNotFound());
        require(address(bridgeTokenOut.token) == route.bridgeTokenOut, BadBridgeToken());
        require(bridgeTokenIn == route.bridgeTokenIn, BadBridgeToken());
    }

    function _depositNative(
        uint256 toChainId,
        address toAddress,
        TokenAmount calldata bridgeTokenOut,
        uint256 inAmount,
        address refundAddress,
        ExtraData memory extra
    ) internal {
        require(msg.value == inAmount, ETHAmountMismatch());

        // Native ETH: received via msg.value from KiraBridger.
        // The SpokePool requires inputToken == wrappedNativeToken when msg.value > 0;
        // it wraps the ETH to WETH internally.
        SPOKE_POOL.depositV3{value: inAmount}({
            depositor: refundAddress,
            recipient: toAddress,
            inputToken: WRAPPED_NATIVE_TOKEN,
            outputToken: address(bridgeTokenOut.token),
            inputAmount: inAmount,
            outputAmount: bridgeTokenOut.amount,
            destinationChainId: toChainId,
            exclusiveRelayer: extra.exclusiveRelayer,
            quoteTimestamp: extra.quoteTimestamp,
            fillDeadline: extra.fillDeadline,
            exclusivityDeadline: extra.exclusivityDeadline,
            message: extra.message
        });
    }

    function _depositErc20(
        uint256 toChainId,
        address toAddress,
        TokenAmount calldata bridgeTokenOut,
        address bridgeTokenIn,
        uint256 inAmount,
        address refundAddress,
        ExtraData memory extra
    ) internal {
        // ERC20: pull from KiraBridger, approve SpokePool, deposit, revoke.
        IERC20(bridgeTokenIn).safeTransferFrom({from: msg.sender, to: address(this), value: inAmount});
        IERC20(bridgeTokenIn).forceApprove({spender: address(SPOKE_POOL), value: inAmount});
        SPOKE_POOL.depositV3({
            depositor: refundAddress,
            recipient: toAddress,
            inputToken: bridgeTokenIn,
            outputToken: address(bridgeTokenOut.token),
            inputAmount: inAmount,
            outputAmount: bridgeTokenOut.amount,
            destinationChainId: toChainId,
            exclusiveRelayer: extra.exclusiveRelayer,
            quoteTimestamp: extra.quoteTimestamp,
            fillDeadline: extra.fillDeadline,
            exclusivityDeadline: extra.exclusivityDeadline,
            message: extra.message
        });
        IERC20(bridgeTokenIn).forceApprove({spender: address(SPOKE_POOL), value: 0});
    }

    function _getBridgeData(uint256 toChainId, TokenAmount calldata bridgeTokenOut)
        internal
        view
        returns (address inToken, uint256 inAmount)
    {
        AcrossBridgeRoute memory route = bridgeRouteMapping[toChainId];
        require(route.bridgeTokenOut != address(0), BridgeRouteNotFound());
        require(address(bridgeTokenOut.token) == route.bridgeTokenOut, BadBridgeToken());

        uint256 amtWithPctFee = (bridgeTokenOut.amount * (ONE_HUNDRED_PERCENT + route.pctFee)) / ONE_HUNDRED_PERCENT;
        uint256 amtWithFlatFee = bridgeTokenOut.amount + route.flatFee;

        inToken = route.bridgeTokenIn;
        inAmount = amtWithPctFee > amtWithFlatFee ? amtWithPctFee : amtWithFlatFee;
    }
}
