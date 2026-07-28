// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {KiraSetupBase} from "../KiraSetupBase.sol";

/**
 * @notice Post-deployment setup for KiraPay core on Base Sepolia.
 *         All logic lives in KiraSetupBase; this only pins the chain.
 *         Run AFTER Deploy_Core_Base_Sepolia. Broadcaster must be the owner.
 *
 * Usage:
 *   forge script script/setup/base_sepolia/Setup_Core_Base_Sepolia.s.sol \
 *     --rpc-url $BASE_SEPOLIA_RPC_URL \
 *     --private-key $OWNER_PRIVATE_KEY \
 *     --broadcast \
 *     -vv
 */
contract Setup_Core_Base_Sepolia is KiraSetupBase {
    function run() external {
        _runSetup("base_sepolia", 84532);
    }
}
