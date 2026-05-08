// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {IKiraInvoice} from "../interfaces/IKiraInvoice.sol";
import {Invoice} from "../libraries/KiraPayTypes.sol";
import {TokenUtils, NativeTransfer} from "../libraries/TokenUtils.sol";

/**
 * @author KIRA Technologies Limited
 * @notice Minimal fund-holding contract for a single invoice.
 */
contract KiraInvoice is IKiraInvoice {
    /* ================ State ================ */

    /// keccak256(abi.encode(invoice)) — set once at clone initialization, never changes.
    bytes32 public invoiceHash;

    /// KiraPayGateway address — the only caller allowed to sweep funds.
    address public gateway;

    /* ================ Constructor ================ */

    /**
     * @notice Locks the implementation contract so it can never be initialized directly.
     * @dev EIP-1167 clones copy runtime bytecode only — their storage starts zeroed,
     *      so clones remain initializable via `initialize()`. Setting `gateway = address(this)`
     *      makes the `gateway == address(0)` guard in `initialize()` always fail here.
     */
    constructor() {
        gateway = address(this);
    }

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
        _onlyGateway();
        _;
    }

    function _onlyGateway() internal view {
        require(msg.sender == gateway, NotGateway());
    }

    /* ================ Gateway — sweep ================ */

    /// @inheritdoc IKiraInvoice
    function sweep(Invoice calldata invoice, IERC20 token, address payable recipient)
        external
        onlyGateway
        returns (uint256 sentAmount)
    {
        require(keccak256(abi.encode(invoice)) == invoiceHash, InvoiceHashMismatch());
        sentAmount = TokenUtils.transferBalance(token, recipient);
    }

    /* ================ Receive ================ */

    /// @notice Accept native token (ETH) deposits from payers.
    receive() external payable {
        emit NativeTransfer(msg.sender, address(this), msg.value);
    }
}
