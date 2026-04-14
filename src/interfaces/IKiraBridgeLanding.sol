// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

/**
 * @author KIRA Technologies Limited
 * @notice Ephemeral landing contract for a single cross-chain transfer within a reusable vault.
 *         Deployed by KiraPayGateway as an EIP-1167 minimal clone when initiating a
 *         vault transfer. Receives the bridged funds on the destination chain;
 *         gateway pulls them to finalize.
 *
 * @dev Cloned with salt = keccak256(abi.encode(BridgeLandingParams)), making the address
 *      deterministic from (vaultAddr, relaySalt, bridgeTokenOut, sourceChainId).
 *      The relayer computes the address off-chain and passes it as the bridge recipient.
 *
 *      Gateway upgrades: `GATEWAY` is fixed when the landing *implementation* is deployed by
 *      `KiraPayGateway`. Existing clones stay tied to that gateway.
 */
interface IKiraBridgeLanding {
    /* ================ Errors ================ */

    error NotGateway();

    /* ================ State getters ================ */

    /// KiraPayGateway address — baked into implementation bytecode at deploy time.
    /// All clones read this value via delegatecall. Never changes.
    function GATEWAY() external view returns (address);

    /* ================ Gateway — pull ================ */

    /**
     * @notice Transfers the full token balance to the gateway.
     *         Called by the gateway after the bridge delivers funds to this address.
     * @param token   Token to pull. Pass address(0) for native ETH.
     * @return amount Amount transferred.
     */
    function pull(IERC20 token) external returns (uint256 amount);
}
