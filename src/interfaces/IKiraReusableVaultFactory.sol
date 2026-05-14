// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {ReusableVaultParams} from "../libraries/KiraPayTypes.sol";
import {IKiraReusableVault} from "./IKiraReusableVault.sol";

/**
 * @notice Deploys EIP-1167 minimal clones of the reusable vault implementation.
 */
interface IKiraReusableVaultFactory {
    error ZeroGateway();
    error AlreadyInitialized();
    error NotDeployer();
    error GatewayNotSet();

    event GatewaySet(address indexed gateway);

    /**
     * @notice Emitted when a new vault clone is deployed.
     * @param vaultAddr  Deployed clone address.
     * @param paramHash  keccak256(abi.encode(params)) — the vault's unique key.
     */
    event ReusableVaultCreated(address indexed vaultAddr, bytes32 indexed paramHash);

    function GATEWAY() external view returns (address);

    function IMPLEMENTATION() external view returns (address);

    /**
     * @notice Deploys a reusable vault for the given params, or returns the existing clone.
     * @dev Intentionally permissionless. This is safe because the gateway requires a valid off-chain attestation to
     *      process any vault transfer; a pre-deployed clone with no attestation is inert.
     * @return vault  The reusable vault (existing or newly deployed).
     */
    function createReusableVault(ReusableVaultParams calldata params) external returns (IKiraReusableVault vault);

    function getReusableVaultAddress(ReusableVaultParams calldata params) external view returns (address);
}
