// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {KiraAcrossBridgerSetupBase} from "../KiraAcrossBridgerSetupBase.sol";

/**
 * @notice Registers KiraAcrossBridger as the KiraBridger adapter on Ethereum Sepolia.
 *         All logic lives in KiraAcrossBridgerSetupBase; this only pins the chain.
 *         Run AFTER Deploy_AcrossBridger_Ethereum_Sepolia. Broadcaster must be the owner.
 *
 * Usage:
 *   forge script script/setup/ethereum_sepolia/Setup_AcrossBridger_Ethereum_Sepolia.s.sol \
 *     --rpc-url $SEPOLIA_RPC_URL \
 *     --private-key $OWNER_PRIVATE_KEY \
 *     --broadcast \
 *     -vv
 */
contract Setup_AcrossBridger_Ethereum_Sepolia is KiraAcrossBridgerSetupBase {
    function run() external {
        _runSetup("ethereum_sepolia", 11155111);
    }
}
