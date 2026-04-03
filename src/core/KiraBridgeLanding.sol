// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import "../libraries/TokenUtils.sol";

/**
 * @notice Ephemeral landing contract for a single cross-chain transfer within a reusable vault.
 *         Deployed by KiraPayGateway as an EIP-1167 minimal clone when initiating a
 *         vault transfer. Receives the bridged funds on the destination chain;
 *         gateway pulls them to finalize.
 *
 * @dev Cloned with salt = keccak256(abi.encode(BridgeLandingParams)), making the address
 *      deterministic from (vaultAddr, relaySalt, bridgeTokenOut, sourceChainId).
 *      The relayer computes the address off-chain and passes it as the bridge recipient.
 */
contract KiraBridgeLanding {
    /* ================ Errors ================ */

    error NotGateway();

    /* ================ State ================ */

    /// KiraPayGateway address — baked into implementation bytecode at deploy time.
    /// All clones read this value via delegatecall. Never changes.
    address public immutable GATEWAY;

    /* ================ Constructor ================ */

    /**
     * @notice Sets GATEWAY to msg.sender (the deploying KiraPayGateway).
     */
    constructor() {
        GATEWAY = msg.sender;
    }

    /* ================ Modifiers ================ */

    modifier onlyGateway() {
        require(msg.sender == GATEWAY, NotGateway());
        _;
    }

    /* ================ Gateway — pull ================ */

    /**
     * @notice Transfers the full token balance to the gateway.
     *         Called by the gateway after the bridge delivers funds to this address.
     * @param token   Token to pull. Pass address(0) for native ETH.
     * @return amount Amount transferred.
     */
    function pull(IERC20 token) external onlyGateway returns (uint256 amount) {
        return TokenUtils.transferBalance(token, payable(GATEWAY));
    }

    /* ================ Receive ================ */

    /// @notice Accept native token (ETH) from the bridge.
    receive() external payable {
        emit NativeTransfer(msg.sender, address(this), msg.value);
    }
}
