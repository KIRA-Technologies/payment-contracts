// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {Clones} from "openzeppelin-contracts/contracts/proxy/Clones.sol";
import {IKiraInvoice} from "../interfaces/IKiraInvoice.sol";
import {IKiraInvoiceFactory} from "../interfaces/IKiraInvoiceFactory.sol";
import {Invoice} from "../libraries/KiraPayTypes.sol";
import {KiraInvoice} from "./KiraInvoice.sol";

/**
 * @notice Deploys KiraInvoice clones at deterministic addresses via EIP-1167.
 *
 * Each invoice address is fully determined by the invoice struct:
 *   invoiceHash = keccak256(abi.encode(invoice))
 *   invoiceAddr = CREATE2(IMPLEMENTATION, invoiceHash)
 *
 * Payers and the relayer can compute the deposit address off-chain via
 * getInvoiceAddress() before any on-chain deployment.
 */
contract KiraInvoiceFactory is IKiraInvoiceFactory {
    /* ================ Errors ================ */

    error ZeroGateway();

    /* ================ Events ================ */

    /**
     * @notice Emitted when a new invoice clone is deployed.
     */
    event InvoiceCreated(address indexed invoiceAddr, bytes32 indexed invoiceHash);

    /* ================ State ================ */

    /// KiraPayGateway address forwarded to every invoice clone at initialization.
    address public immutable GATEWAY;

    /// KiraInvoice logic contract — shared by all clones.
    address public immutable IMPLEMENTATION;

    /* ================ Constructor ================ */

    /**
     * @param _gateway  KiraPayGateway address injected into each cloned invoice.
     */
    constructor(address _gateway) {
        require(_gateway != address(0), ZeroGateway());
        GATEWAY = _gateway;
        IMPLEMENTATION = address(new KiraInvoice());
    }

    /* ================ Factory ================ */

    /// @inheritdoc IKiraInvoiceFactory
    function createInvoice(Invoice calldata invoice) external returns (IKiraInvoice invoiceVault) {
        bytes32 invoiceHash = keccak256(abi.encode(invoice));
        address predicted = Clones.predictDeterministicAddress(IMPLEMENTATION, invoiceHash);

        if (predicted.code.length > 0) {
            invoiceVault = IKiraInvoice(payable(predicted));
        } else {
            address cloneAddr = Clones.cloneDeterministic(IMPLEMENTATION, invoiceHash);
            invoiceVault = IKiraInvoice(payable(cloneAddr));
            KiraInvoice(payable(cloneAddr)).initialize(invoiceHash, GATEWAY);
            emit InvoiceCreated(cloneAddr, invoiceHash);
        }
    }

    /**
     * @notice Returns the deterministic invoice address for an invoice.
     *         The invoice may not be created yet — check code.length if needed.
     * @param invoice  The invoice to compute the invoice address for.
     * @return Predicted clone address.
     */
    function getInvoiceAddress(Invoice calldata invoice) external view returns (address) {
        return Clones.predictDeterministicAddress(IMPLEMENTATION, keccak256(abi.encode(invoice)));
    }
}
