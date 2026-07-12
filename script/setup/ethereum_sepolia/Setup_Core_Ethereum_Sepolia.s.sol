// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {KiraSetupBase} from "../KiraSetupBase.sol";

/**
 * @notice Post-deployment setup for KiraPay core on Ethereum Sepolia.
 *         All logic lives in KiraSetupBase; this only pins the chain.
 *         Run AFTER Deploy_Core_Ethereum_Sepolia. Broadcaster must be the owner.
 *
 * Usage:
 *   forge script script/setup/ethereum_sepolia/Setup_Core_Ethereum_Sepolia.s.sol \
 *     --rpc-url $SEPOLIA_RPC_URL \
 *     --private-key $DEPLOYER_PRIVATE_KEY \
 *     --broadcast \
 *     -vv
 */
contract Setup_Core_Ethereum_Sepolia is KiraSetupBase {
    function run() external {
        _runSetup("ethereum_sepolia", 11155111);
    }
}
