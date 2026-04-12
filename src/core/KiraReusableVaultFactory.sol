// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {Clones} from "openzeppelin-contracts/contracts/proxy/Clones.sol";
import {IKiraReusableVault} from "../interfaces/IKiraReusableVault.sol";
import {IKiraReusableVaultFactory} from "../interfaces/IKiraReusableVaultFactory.sol";
import {ReusableVaultParams} from "../libraries/KiraPayTypes.sol";
import {KiraReusableVault} from "./KiraReusableVault.sol";

/**
 * @notice Deploys KiraReusableVault clones at deterministic addresses via EIP-1167.
 *
 * Each vault address is fully determined by the ReusableVaultParams struct:
 *   paramHash  = keccak256(abi.encode(params))
 *   vaultAddr  = CREATE2(IMPLEMENTATION, paramHash)
 *
 * Payers and the relayer can compute the deposit address off-chain via
 * getReusableVaultAddress() before any on-chain deployment.
 */
contract KiraReusableVaultFactory is IKiraReusableVaultFactory {
    /* ================ Errors ================ */

    error ZeroGateway();

    /* ================ Events ================ */

    /**
     * @notice Emitted when a new vault clone is deployed.
     * @param vaultAddr  Deployed clone address.
     * @param paramHash  keccak256(abi.encode(params)) — the vault's unique key.
     */
    event ReusableVaultCreated(address indexed vaultAddr, bytes32 indexed paramHash);

    /* ================ State ================ */

    /// KiraPayGateway address forwarded to every vault clone at initialization.
    address public immutable GATEWAY;

    /// KiraReusableVault logic contract — shared by all reusable vault clones.
    address public immutable IMPLEMENTATION;

    /* ================ Constructor ================ */

    /**
     * @param _gateway  KiraPayGateway address injected into each cloned reusable vault.
     */
    constructor(address _gateway) {
        require(_gateway != address(0), ZeroGateway());
        GATEWAY = _gateway;
        IMPLEMENTATION = address(new KiraReusableVault());
    }

    /* ================ Factory ================ */

    /// @inheritdoc IKiraReusableVaultFactory
    function createReusableVault(ReusableVaultParams calldata params) external returns (IKiraReusableVault vault) {
        bytes32 hash = keccak256(abi.encode(params));
        address predicted = Clones.predictDeterministicAddress(IMPLEMENTATION, hash);

        if (predicted.code.length > 0) {
            vault = IKiraReusableVault(payable(predicted));
        } else {
            address cloneAddr = Clones.cloneDeterministic(IMPLEMENTATION, hash);
            vault = IKiraReusableVault(payable(cloneAddr));
            KiraReusableVault(payable(cloneAddr)).initialize(hash, GATEWAY);
            emit ReusableVaultCreated(cloneAddr, hash);
        }
    }

    /**
     * @notice Returns the deterministic vault address for the given params.
     *         The vault may not be deployed yet — check code.length if needed.
     * @param params  The vault params to compute the address for.
     * @return Predicted clone address.
     */
    function getReusableVaultAddress(ReusableVaultParams calldata params) external view returns (address) {
        return Clones.predictDeterministicAddress(IMPLEMENTATION, keccak256(abi.encode(params)));
    }
}
