// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {IKiraBridgeLanding} from "../interfaces/IKiraBridgeLanding.sol";
import {TokenUtils, NativeTransfer} from "../libraries/TokenUtils.sol";

/**
 * @author KIRA Technologies Limited
 * @notice Ephemeral landing contract for a single cross-chain transfer within a reusable vault.
 */
contract KiraBridgeLanding is IKiraBridgeLanding {
    /* ================ State ================ */

    /// KiraPayGateway address — baked into implementation bytecode at deploy time.
    /// All clones read this value via delegatecall. Never changes.
    address public immutable GATEWAY;

    /* ================ Constructor ================ */

    /**
     * @notice Sets GATEWAY to msg.sender (the deploying KiraPayGateway).
     */
    constructor() {
        GATEWAY = msg.sender;
    }

    /* ================ Modifiers ================ */

    modifier onlyGateway() {
        require(msg.sender == GATEWAY, NotGateway());
        _;
    }

    /* ================ Gateway — pull ================ */

    /// @inheritdoc IKiraBridgeLanding
    function pull(IERC20 token) external onlyGateway returns (uint256 amount) {
        return TokenUtils.transferBalance(token, payable(GATEWAY));
    }

    /* ================ Receive ================ */

    /// @notice Accept native token (ETH) from the bridge.
    receive() external payable {
        emit NativeTransfer(msg.sender, address(this), msg.value);
    }
}
