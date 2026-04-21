// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {IKiraBridgeLanding} from "../interfaces/IKiraBridgeLanding.sol";
import {TokenUtils, NativeTransfer} from "../libraries/TokenUtils.sol";

/**
 * @author KIRA Technologies Limited
 * @notice Ephemeral landing contract for a single cross-chain transfer within a reusable vault.
 *
 * @dev Gateway binding: `GATEWAY` is set once in the constructor to `msg.sender` (the `KiraPayGateway`
 *      that deploys this implementation). It is immutable. All EIP-1167 clones of this implementation
 *      delegate to the same bytecode, so `pull` remains authorized only for that gateway address.
 *      Redeploying `KiraPayGateway` elsewhere does not update existing landings.
 */
contract KiraBridgeLanding is IKiraBridgeLanding {
    /* ================ State ================ */

    /// @notice KiraPayGateway allowed to call `pull` — set at implementation deploy time (`msg.sender`).
    /// @dev Immutable. Not updatable if the team later deploys a new gateway; landings are bound to this deployment.
    address public immutable GATEWAY;

    /* ================ Constructor ================ */

    /**
     * @notice Records the deploying gateway as the sole caller of `pull`.
     * @dev Called when `KiraPayGateway` does `new KiraBridgeLanding()` (implementation), not per clone.
     */
    constructor() {
        GATEWAY = msg.sender;
    }

    /* ================ Modifiers ================ */

    modifier onlyGateway() {
        _onlyGateway();
        _;
    }

    function _onlyGateway() internal view {
        require(msg.sender == GATEWAY, NotGateway());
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
