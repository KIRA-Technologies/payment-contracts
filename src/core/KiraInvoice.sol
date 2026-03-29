// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import "../libraries/TokenUtils.sol";
import "../libraries/KiraPayTypes.sol";

/**
 * @notice Minimal fund-holding contract for a single invoice.
 *         Deployed as an EIP-1167 minimal clone by KiraInvoiceFactory.
 *         Holds payer deposits until the gateway sweeps them for processing.
 *
 * @dev One vault per invoice. The vault address is deterministic from the invoice
 *      struct — payers can derive the deposit address off-chain without any on-chain call.
 */
contract KiraInvoice {
    /* ================ Errors ================ */

    error AlreadyInitialized();
    error ZeroGateway();
    error ZeroInvoiceHash();
    error NotGateway();
    error InvoiceHashMismatch();

    /* ================ State ================ */

    /// keccak256(abi.encode(invoice)) — set once at clone initialization, never changes.
    bytes32 public invoiceHash;

    /// KiraPayGateway address — the only caller allowed to sweep funds.
    address public gateway;

    /* ================ Initializer ================ */

    /**
     * @notice One-time initializer called by the factory immediately after cloning.
     * @param _invoiceHash  keccak256(abi.encode(invoice)).
     * @param _gateway      KiraPayGateway address.
     */
    function initialize(bytes32 _invoiceHash, address _gateway) external {
        require(gateway == address(0), AlreadyInitialized());
        require(_gateway != address(0), ZeroGateway());
        require(_invoiceHash != bytes32(0), ZeroInvoiceHash());
        invoiceHash = _invoiceHash;
        gateway = _gateway;
    }

    /* ================ Modifiers ================ */

    modifier onlyGateway() {
        require(msg.sender == gateway, NotGateway());
        _;
    }

    /* ================ Gateway — sweep ================ */

    /**
     * @notice Validates the invoice and transfers the token balance to the recipient.
     *         Called by the gateway when processing a payment.
     * @param invoice    The invoice this vault was deployed for. Must hash to the stored invoiceHash.
     * @param token      Token to sweep. Pass address(0) to include native ETH.
     * @param recipient  Destination for all swept balances.
     */
    function sweep(Invoice calldata invoice, IERC20 token, address payable recipient) external onlyGateway {
        require(keccak256(abi.encode(invoice)) == invoiceHash, InvoiceHashMismatch());
        TokenUtils.transferBalance(token, recipient);
    }

    /* ================ Receive ================ */

    /// @notice Accept native token (ETH) deposits from payers.
    receive() external payable {
        emit NativeTransfer(msg.sender, address(this), msg.value);
    }
}
