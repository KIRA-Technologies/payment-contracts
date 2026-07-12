// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {KiraDeploymentParser} from "../../utils/KiraDeploymentParser.sol";

/**
 *  @notice Deterministic KiraPay core deployment for Ethereum Sepolia.
 *
 * Mirrors the mainnet deploy exactly: the whole suite is created through the canonical
 * CREATE2 factory (0x4e59b44847b379578588920cA78FbF26c0B4956C) via KiraCoreDeployer,
 * using the SHARED TESTNET config. Because Ethereum Sepolia and Base Sepolia both read
 * the same testnet config + build, they yield the SAME addresses — a faithful rehearsal
 * of the mainnet CREATE2 determinism. (Addresses will NOT match mainnet, since the
 * testnet config differs; they match each OTHER, which is the property being tested.)
 *
 * Deployer vs owner: the broadcaster need NOT be the config owner — it only pays gas.
 * The owner-gated wiring is deferred to the setup step, run by the owner.
 *
 * Usage:
 *   forge script script/deploy/ethereum_sepolia/Deploy_Core_Ethereum_Sepolia.s.sol \
 *     --rpc-url $SEPOLIA_RPC_URL \
 *     --private-key $DEPLOYER_PRIVATE_KEY \
 *     --broadcast \
 *     --verify \
 *     --etherscan-api-key $ETHERSCAN_API_KEY \
 *     -vv
 *
 * Tip: drop --broadcast for a dry run that just prints the (deterministic) addresses.
 */
contract Deploy_Core_Ethereum_Sepolia is KiraDeploymentParser {
    uint256 constant CHAIN_ID = 11155111;
    string constant OUTPUT_PATH = "script/output/ethereum_sepolia/deploy_core.ethereum_sepolia.output.json";

    function run() external {
        _readSharedConfig(CHAIN_ID, TESTNET_SHARED_CONFIG_PATH);

        vm.startBroadcast(msg.sender);
        _deployCore();
        vm.stopBroadcast();

        _logAddresses();
        _writeOutput(OUTPUT_PATH);
    }
}
