// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import "../libraries/TokenUtils.sol";
import "../libraries/KiraPayTypes.sol";

/**
 * @notice Minimal fund-holding contract for a reusable vault.
 *         Deployed as an EIP-1167 minimal clone by KiraReusableVaultFactory.
 *         Holds payer deposits until the gateway sweeps them per transfer.
 *
 * @dev One vault per ReusableVaultParams set. The vault address is deterministic
 *      from the params struct — payers can derive the deposit address off-chain.
 *      Unlike KiraInvoice, this vault is reusable: multiple transfers can be swept over its lifetime.
 */
contract KiraReusableVault {
    /* ================ Errors ================ */

    error AlreadyInitialized();
    error ZeroGateway();
    error ZeroParamHash();
    error NotGateway();
    error ParamHashMismatch();

    /* ================ State ================ */

    /// keccak256(abi.encode(params)) — set once at clone initialization, never changes.
    bytes32 public paramHash;

    /// KiraPayGateway address — the only caller allowed to sweep funds.
    address public gateway;

    /* ================ Initializer ================ */

    /**
     * @notice One-time initializer called by the factory immediately after cloning.
     * @param _paramHash  keccak256(abi.encode(params)).
     * @param _gateway    KiraPayGateway address.
     */
    function initialize(bytes32 _paramHash, address _gateway) external {
        require(gateway == address(0), AlreadyInitialized());
        require(_gateway != address(0), ZeroGateway());
        require(_paramHash != bytes32(0), ZeroParamHash());
        paramHash = _paramHash;
        gateway = _gateway;
    }

    /* ================ Modifiers ================ */

    modifier onlyGateway() {
        require(msg.sender == gateway, NotGateway());
        _;
    }

    /* ================ Gateway — sweep ================ */

    /**
     * @notice Validates the vault params and transfers the token balance to
     *         the recipient. Called by the gateway on each vault transfer.
     * @param params     The vault params this contract was deployed for.
     *                   Must hash to the stored paramHash.
     * @param token      Token to sweep. Pass address(0) for native ETH.
     * @param recipient  Destination for the swept balance.
     */
    function sweep(ReusableVaultParams calldata params, IERC20 token, address payable recipient) external onlyGateway {
        require(keccak256(abi.encode(params)) == paramHash, ParamHashMismatch());
        TokenUtils.transferBalance(token, recipient);
    }

    /* ================ Receive ================ */

    /// @notice Accept native token (ETH) deposits from payers.
    receive() external payable {
        emit NativeTransfer(msg.sender, address(this), msg.value);
    }
}
