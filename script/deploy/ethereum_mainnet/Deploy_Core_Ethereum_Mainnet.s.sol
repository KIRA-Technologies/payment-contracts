// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {KiraDeploymentParser} from "../../utils/KiraDeploymentParser.sol";

/**
 *  @notice Full KiraPay core protocol deployment for Ethereum Mainnet.
 *
 * Deterministic across chains: all contracts are deployed via CREATE2 through the
 * canonical deployer (0x4e59b44847b379578588920cA78FbF26c0B4956C), using the shared
 * config and the salts in KiraDeploymentParser. Deploying this on any chain with the
 * same build + shared config yields the SAME addresses.
 *
 * Deployer vs owner: $DEPLOYER_PRIVATE_KEY need NOT be the config owner — it only
 * pays gas. Contracts are owned by cfg.owner from birth, and the owner-gated wiring
 * is deferred to the setup step (Setup_Core_Ethereum_Mainnet), which the owner runs.
 *
 * Usage:
 *   forge script script/deploy/ethereum_mainnet/Deploy_Core_Ethereum_Mainnet.s.sol \
 *     --rpc-url $ETH_RPC_URL \
 *     --private-key $DEPLOYER_PRIVATE_KEY \
 *     --broadcast \
 *     --verify \
 *     --etherscan-api-key $ETHERSCAN_API_KEY \
 *     -vv
 *
 * Tip: drop --broadcast for a dry run that just prints the (deterministic) addresses.
 */
contract Deploy_Core_Ethereum_Mainnet is KiraDeploymentParser {
    uint256 constant CHAIN_ID = 1;
    string constant OUTPUT_PATH = "script/output/ethereum_mainnet/deploy_core.ethereum_mainnet.output.json";

    function run() external {
        _readSharedConfig(CHAIN_ID);

        vm.startBroadcast(msg.sender);
        _deployCore();
        vm.stopBroadcast();

        _logAddresses();
        _writeOutput(OUTPUT_PATH);
    }
}
