// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {KiraSetupBase} from "../KiraSetupBase.sol";

/**
 * @notice Post-deployment setup for KiraPay core on Base Mainnet.
 *         All logic lives in KiraSetupBase; this only pins the chain.
 *         Run AFTER Deploy_Core_Base_Mainnet. Broadcaster must be the owner.
 *
 * Usage:
 *   forge script script/setup/base_mainnet/Setup_Core_Base_Mainnet.s.sol \
 *     --rpc-url $BASE_RPC_URL \
 *     --private-key $DEPLOYER_PRIVATE_KEY \
 *     --broadcast \
 *     -vv
 */
contract Setup_Core_Base_Mainnet is KiraSetupBase {
    function run() external {
        _runSetup("base_mainnet", 8453);
    }
}
