// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {IKiraReusableVault} from "../interfaces/IKiraReusableVault.sol";
import {ReusableVaultParams} from "../libraries/KiraPayTypes.sol";
import {TokenUtils, NativeTransfer} from "../libraries/TokenUtils.sol";

/**
 * @author KIRA Technologies Limited
 * @notice Minimal fund-holding contract for a reusable vault.
 */
contract KiraReusableVault is IKiraReusableVault {
    /* ================ State ================ */

    /// keccak256(abi.encode(params)) — set once at clone initialization, never changes.
    bytes32 public paramHash;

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
        _onlyGateway();
        _;
    }

    function _onlyGateway() internal view {
        require(msg.sender == gateway, NotGateway());
    }

    /* ================ Gateway — sweep ================ */

    /// @inheritdoc IKiraReusableVault
    function sweep(ReusableVaultParams calldata params, IERC20 token, address payable recipient, uint256 amount)
        external
        onlyGateway
        returns (uint256 sentAmount)
    {
        require(keccak256(abi.encode(params)) == paramHash, ParamHashMismatch());
        if (amount == 0) {
            sentAmount = TokenUtils.transferBalance(token, recipient);
        } else {
            TokenUtils.transfer(token, recipient, amount);
            sentAmount = amount;
        }
    }

    /* ================ Receive ================ */

    /// @notice Accept native token (ETH) deposits from payers.
    receive() external payable {
        emit NativeTransfer(msg.sender, address(this), msg.value);
    }
}
