// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {Invoice} from "../libraries/KiraPayTypes.sol";
import {IKiraInvoice} from "./IKiraInvoice.sol";

/**
 * @notice Deploys EIP-1167 minimal clones of the invoice vault implementation.
 */
interface IKiraInvoiceFactory {
    error ZeroGateway();
    error AlreadyInitialized();
    error NotDeployer();
    error GatewayNotSet();

    event GatewaySet(address indexed gateway);

    /**
     * @notice Emitted when a new invoice clone is deployed.
     */
    event InvoiceCreated(address indexed invoiceAddr, bytes32 indexed invoiceHash);

    function GATEWAY() external view returns (address);

    function IMPLEMENTATION() external view returns (address);

    /**
     * @notice Deploys a vault for the given invoice, or returns the existing clone.
     * @dev Intentionally permissionless. This is safe because the gateway requires a valid off-chain attestation to
     *      process any invoice; a pre-deployed clone with no attestation is inert.
     * @return vault  The invoice vault (existing or newly deployed).
     */
    function createInvoice(Invoice calldata invoice) external returns (IKiraInvoice vault);

    function getInvoiceAddress(Invoice calldata invoice) external view returns (address);
}
