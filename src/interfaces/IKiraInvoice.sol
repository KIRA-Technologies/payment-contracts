// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {Invoice} from "../libraries/KiraPayTypes.sol";

/**
 * @author KIRA Technologies Limited
 * @notice Minimal fund-holding contract for a single invoice.
 *         Deployed as an EIP-1167 minimal clone by KiraInvoiceFactory.
 *         Holds payer deposits until the gateway sweeps them for processing.
 *
 * @dev One vault per invoice. The vault address is deterministic from the invoice
 *      struct — payers can derive the deposit address off-chain without any on-chain call.
 *      Each vault is single-use: once the gateway marks the invoice COMPLETE or REFUNDED,
 *      the vault is permanently exhausted. No further sweeps are possible because the gateway
 *      enforces terminal-state checks before touching the vault, and `sweep` transfers the full
 *      balance leaving nothing to reclaim.
 */
interface IKiraInvoice {
    /* ================ Errors ================ */

    error AlreadyInitialized();
    error ZeroGateway();
    error ZeroInvoiceHash();
    error NotGateway();
    error InvoiceHashMismatch();

    /* ================ State getters ================ */

    /// keccak256(abi.encode(invoice)) — set once at clone initialization, never changes.
    function invoiceHash() external view returns (bytes32);

    /// KiraPayGateway address — the only caller allowed to sweep funds.
    function gateway() external view returns (address);

    /* ================ Gateway — sweep ================ */

    /**
     * @notice Validates the invoice and transfers the token balance to the recipient.
     *         Called by the gateway when processing a payment.
     * @param invoice    The invoice this vault was deployed for. Must hash to the stored invoiceHash.
     * @param token      Token to sweep. Pass address(0) to include native ETH.
     * @param recipient  Destination for all swept balances.
     * @return sentAmount  Amount of token transferred to recipient.
     */
    function sweep(Invoice calldata invoice, IERC20 token, address payable recipient)
        external
        returns (uint256 sentAmount);
}
