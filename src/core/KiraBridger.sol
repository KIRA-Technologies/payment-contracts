// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import "openzeppelin-contracts/contracts/access/Ownable.sol";

import "../interfaces/IKiraBridger.sol";
import "../libraries/TokenUtils.sol";

/**
 * @notice Central outbound bridge router for KiraPayGateway.
 *         Gateway calls sendToChain(), KiraBridger looks up the per-chain
 *         adapter and delegates. The gateway never imports adapter-specific types.
 *         Adding a new bridge protocol never requires touching the gateway.
 * @dev This contract only bridges ERC20 tokens. A pre-swap from native token to ERC20
 *      is always required for cross-chain native token transfers.
 */
contract KiraBridger is IKiraBridger, Ownable {
    /* ================ Events ================ */

    event ChainAdapterSet(uint256 indexed chainId, address indexed oldAdapter, address indexed newAdapter);

    /* ================ State ================ */

    /// Gateway address — the only caller allowed to initiate outbound bridges.
    address public immutable GATEWAY;

    /// Per-chain outbound adapter. Gateway calls sendToChain() which delegates here.
    mapping(uint256 chainId => IKiraBridger adapter) public chainAdapters;

    /* ================ Constructor ================ */

    /**
     * @param _gateway  KiraPayGateway address. Immutable after deployment.
     * @param _owner    Owner address for adapter registry management.
     */
    constructor(address _gateway, address _owner) Ownable(_owner) {
        require(_gateway != address(0), ZeroGateway());
        GATEWAY = _gateway;
    }

    /* ================ Modifiers ================ */

    modifier onlyGateway() {
        require(msg.sender == GATEWAY, NotGateway());
        _;
    }

    /* ================ Outbound ================ */

    /**
     * @notice Returns the input token and amount required to bridge so that
     *         exactly bridgeTokenOut arrives on the destination chain.
     *         Delegates to the registered adapter for toChainId.
     * @param toChainId       Destination chain ID.
     * @param bridgeTokenOut  Token and amount that must arrive on destination.
     * @return bridgeTokenIn  Token to send into the bridge on the source chain.
     * @return inAmount       Amount of bridgeTokenIn required.
     */
    function getBridgeTokenIn(uint256 toChainId, TokenAmount calldata bridgeTokenOut)
        external
        view
        returns (address bridgeTokenIn, uint256 inAmount)
    {
        IKiraBridger adapter = chainAdapters[toChainId];
        require(address(adapter) != address(0), AdapterNotSet());
        return adapter.getBridgeTokenIn(toChainId, bridgeTokenOut);
    }

    /**
     * @notice Initiates a bridge transfer to the destination chain.
     *         Approves the adapter for the required input amount, then delegates.
     *         Tokens must already be held by this contract before calling.
     * @param toChainId       Destination chain ID.
     * @param toAddress       Recipient on the destination chain.
     * @param bridgeTokenOut  Token and exact amount to deliver on destination.
     * @param refundAddress   Where to refund tokens if the bridge fails.
     * @param extraData       Bridge-specific encoded parameters forwarded to adapter.
     */
    function sendToChain(
        uint256 toChainId,
        address toAddress,
        TokenAmount calldata bridgeTokenOut,
        address refundAddress,
        bytes calldata extraData
    ) external onlyGateway {
        IKiraBridger adapter = chainAdapters[toChainId];
        require(address(adapter) != address(0), AdapterNotSet());

        (address bridgeTokenIn, uint256 inAmount) = adapter.getBridgeTokenIn(toChainId, bridgeTokenOut);
        TokenUtils.approve(IERC20(bridgeTokenIn), address(adapter), inAmount);
        adapter.sendToChain(toChainId, toAddress, bridgeTokenOut, refundAddress, extraData);
        TokenUtils.approve(IERC20(bridgeTokenIn), address(adapter), 0);
    }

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
