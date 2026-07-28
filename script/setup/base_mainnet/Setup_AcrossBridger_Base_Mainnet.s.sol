// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {KiraAcrossBridgerSetupBase} from "../KiraAcrossBridgerSetupBase.sol";

/**
 * @notice Registers KiraAcrossBridger as the KiraBridger adapter on Base Mainnet.
 *         All logic lives in KiraAcrossBridgerSetupBase; this only pins the chain.
 *         Run AFTER Deploy_AcrossBridger_Base_Mainnet. Broadcaster must be the owner.
 *
 * Usage:
 *   forge script script/setup/base_mainnet/Setup_AcrossBridger_Base_Mainnet.s.sol \
 *     --rpc-url $BASE_RPC_URL \
 *     --private-key $OWNER_PRIVATE_KEY \
 *     --broadcast \
 *     -vv
 */
contract Setup_AcrossBridger_Base_Mainnet is KiraAcrossBridgerSetupBase {
    function run() external {
        _runSetup("base_mainnet", 8453);
    }
}
