// SPDX-License-Identifier: GPL-3.0-or-later
// Adapted from Daimo's DaimoPayBridger.sol
// https://github.com/daimo-eth/sdk/tree/master/packages/contract
// Original authors: Daimo, Inc.

pragma solidity ^0.8.28;

import "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import "openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";

import "../interfaces/IKiraBridger.sol";
import "../bridgers/IV3SpokePool.sol";
import "./KiraBridger.sol";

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

    /* ================ State ================ */

    uint256 public constant ONE_HUNDRED_PERCENT = 1e18;

    /// Across SpokePool contract address for this chain.
    IV3SpokePool public immutable SPOKE_POOL;

    /// KiraBridger contract
    KiraBridger public kiraBridger;

    /// Mapping destination chainId to the bridge route for that chain.
    mapping(uint256 toChainId => AcrossBridgeRoute bridgeRoute) public bridgeRouteMapping;

    /* ================ Constructor ================ */

    constructor(
        IV3SpokePool _spokePool,
        KiraBridger _kiraBridger,
        uint256[] memory _toChainIds,
        AcrossBridgeRoute[] memory _bridgeRoutes
    ) {
        SPOKE_POOL = _spokePool;
        kiraBridger = _kiraBridger;
        uint256 n = _toChainIds.length;
        require(n == _bridgeRoutes.length, WrongBridgeRoutesLength());
        for (uint256 i = 0; i < n; ++i) {
            bridgeRouteMapping[_toChainIds[i]] = _bridgeRoutes[i];
        }
    }

    /* ================ Modifiers ================ */

    modifier onlyKiraBridger() {
        require(msg.sender == address(kiraBridger), NotKiraBridger());
        _;
    }

    /* ================ IKiraBridger — outbound ================ */

    /**
     * @notice Returns the input token and amount required to bridge so that
     *         exactly bridgeTokenOut arrives on the destination chain.
     * @param toChainId       Destination chain ID.
     * @param bridgeTokenOut  Token and amount that must arrive on destination.
     * @return bridgeTokenIn  Token to send into the bridge on the source chain.
     * @return inAmount       Amount of bridgeTokenIn required.
     */
    function getBridgeTokenIn(uint256 toChainId, TokenAmount calldata bridgeTokenOut)
        public
        view
        returns (address bridgeTokenIn, uint256 inAmount)
    {
        (bridgeTokenIn, inAmount) = _getBridgeData(toChainId, bridgeTokenOut);
    }

    /**
     * @notice Initiates a bridge transfer to the destination chain via Across.
     *         Pulls bridgeTokenIn from msg.sender (KiraBridger), approves
     *         the SpokePool, and calls depositV3.
     * @param toChainId       Destination chain ID.
     * @param toAddress       Recipient on the destination chain.
     * @param bridgeTokenOut  Token and exact amount to deliver on destination.
     * @param refundAddress   Where Across refunds if the deposit expires.
     * @param extraData       ABI-encoded ExtraData (Across quote parameters + message).
     */
    function sendToChain(
        uint256 toChainId,
        address toAddress,
        TokenAmount calldata bridgeTokenOut,
        address refundAddress,
        bytes calldata extraData
    ) public onlyKiraBridger {
        require(toChainId != block.chainid, SameChain());
        require(bridgeTokenOut.amount > 0, ZeroAmount());

        (address inToken, uint256 inAmount) = _getBridgeData({toChainId: toChainId, bridgeTokenOut: bridgeTokenOut});

        ExtraData memory extra = abi.decode(extraData, (ExtraData));

        IERC20(inToken).safeTransferFrom({from: msg.sender, to: address(this), value: inAmount});
        IERC20(inToken).forceApprove({spender: address(SPOKE_POOL), value: inAmount});

        SPOKE_POOL.depositV3({
            depositor: refundAddress,
            recipient: toAddress,
            inputToken: inToken,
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

        emit BridgeInitiated({
            fromAddress: msg.sender,
            fromToken: inToken,
            fromAmount: inAmount,
            toChainId: toChainId,
            toAddress: toAddress,
            toToken: address(bridgeTokenOut.token),
            toAmount: bridgeTokenOut.amount,
            refundAddress: refundAddress
        });
    }

    /* ================ Internal Functions ================ */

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
