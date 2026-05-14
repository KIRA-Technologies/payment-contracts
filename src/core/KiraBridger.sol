// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {Ownable} from "openzeppelin-contracts/contracts/access/Ownable.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {IKiraBridger} from "../interfaces/IKiraBridger.sol";
import {TokenUtils, TokenAmount} from "../libraries/TokenUtils.sol";

/**
 * @author KIRA Technologies Limited
 * @notice Central outbound bridge router for KiraPayGateway.
 */
contract KiraBridger is IKiraBridger, Ownable {
    /* ================ Events ================ */

    event ChainAdapterSet(uint256 indexed chainId, address indexed oldAdapter, address indexed newAdapter);

    /* ================ State ================ */

    /// Gateway address — the only caller allowed to initiate outbound bridges.
    /// Set once after deployment via setGateway(); cannot be changed thereafter.
    address public GATEWAY;

    /// Per-chain outbound adapter. Gateway calls sendToChain() which delegates here.
    mapping(uint256 chainId => IKiraBridger adapter) public chainAdapters;

    /* ================ Constructor ================ */

    /**
     * @param _owner  Owner address for adapter registry management.
     */
    constructor(address _owner) Ownable(_owner) {}

    /* ================ Init ================ */

    /**
     * @notice Sets the gateway address. One-time call by the owner immediately after deployment.
     * @param _gateway  KiraPayGateway address.
     */
    function setGateway(address _gateway) external onlyOwner {
        require(GATEWAY == address(0), AlreadyInitialized());
        require(_gateway != address(0), ZeroGateway());
        GATEWAY = _gateway;
        emit GatewaySet(_gateway);
    }

    /* ================ Modifiers ================ */

    modifier onlyGateway() {
        _onlyGateway();
        _;
    }

    function _onlyGateway() internal view {
        require(msg.sender == GATEWAY, NotGateway());
    }

    /* ================ Outbound ================ */

    /// @inheritdoc IKiraBridger
    function getBridgeTokenIn(uint256 toChainId, IERC20 bridgeTokenOut) external view returns (address bridgeTokenIn) {
        IKiraBridger adapter = chainAdapters[toChainId];
        require(address(adapter) != address(0), AdapterNotSet());
        return adapter.getBridgeTokenIn(toChainId, bridgeTokenOut);
    }

    /// @inheritdoc IKiraBridger
    function sendToChain(
        uint256 toChainId,
        address toAddress,
        TokenAmount calldata bridgeTokenOut,
        address bridgeTokenIn,
        uint256 inAmount,
        address refundAddress,
        bytes32 flowId,
        bytes calldata extraData
    ) external payable onlyGateway {
        IKiraBridger adapter = chainAdapters[toChainId];
        require(address(adapter) != address(0), AdapterNotSet());

        if (bridgeTokenIn == address(0)) {
            // Native ETH: already held by this contract from the gateway's prior transfer.
            adapter.sendToChain{value: inAmount}(
                toChainId, toAddress, bridgeTokenOut, bridgeTokenIn, inAmount, refundAddress, flowId, extraData
            );
        } else {
            // ERC20: approve adapter, delegate, revoke.
            TokenUtils.approve(IERC20(bridgeTokenIn), address(adapter), inAmount);
            adapter.sendToChain(
                toChainId, toAddress, bridgeTokenOut, bridgeTokenIn, inAmount, refundAddress, flowId, extraData
            );
            TokenUtils.approve(IERC20(bridgeTokenIn), address(adapter), 0);
        }
    }

    /// @notice Accept native ETH forwarded by the gateway before sendToChain().
    receive() external payable {}

    /* ================ Admin — adapter registry ================ */

    /**
     * @notice Registers, replaces, or removes the bridge adapter for a destination chain.
     *         Pass adapter = address(0) to remove support for a chain entirely.
     * @param chainId  Destination chain ID to configure.
     * @param adapter  New adapter implementing IKiraBridger, or address(0) to remove.
     */
    function setChainAdapter(uint256 chainId, IKiraBridger adapter) external onlyOwner {
        address old = address(chainAdapters[chainId]);
        chainAdapters[chainId] = adapter;

        emit ChainAdapterSet(chainId, old, address(adapter));
    }
}
