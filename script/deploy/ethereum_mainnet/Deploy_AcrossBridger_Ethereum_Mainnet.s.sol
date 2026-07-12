// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {Script, console2} from "forge-std/Script.sol";

import {IKiraBridger} from "../../../src/interfaces/IKiraBridger.sol";
import {KiraBridger} from "../../../src/core/KiraBridger.sol";
import {KiraAcrossBridger} from "../../../src/core/KiraAcrossBridger.sol";
import {V3SpokePoolInterface} from "../../../src/bridgers/V3SpokePoolInterface.sol";

/**
 * @notice Deploys KiraAcrossBridger and registers it as the Across adapter
 *         for each configured destination chain in KiraBridger.
 *
 * Prerequisites:
 *   - Deploy_Core_Ethereum_Mainnet must have been run; kiraBridger address is
 *     read from the config.
 *   - The broadcast key must be the KiraBridger owner (set during core deploy).
 *
 * Usage:
 *   forge script script/deploy/ethereum_mainnet/Deploy_AcrossBridger_Ethereum_Mainnet.s.sol \
 *     --rpc-url $MAINNET_RPC_URL \
 *     --private-key $MAINNET_PRIVATE_KEY \
 *     --broadcast \
 *     --verify \
 *     --etherscan-api-key $ETHERSCAN_API_KEY \
 *     -vv
 */
contract Deploy_AcrossBridger_Ethereum_Mainnet is Script {
    string constant CONFIG_PATH = "script/configs/ethereum_mainnet/deploy_acrossbridger.ethereum_mainnet.config.json";
    string constant OUTPUT_PATH = "script/output/ethereum_mainnet/deploy_acrossbridger.ethereum_mainnet.output.json";

    // =========================================================================
    // Config
    // =========================================================================

    struct DeployConfig {
        uint256 chainId;
        address spokePool;
        address kiraBridger;
        address wrappedNativeToken;
        uint256[] toChainIds;
        address[] bridgeTokenIns;
        address[] bridgeTokenOuts;
    }

    DeployConfig internal cfg;

    // =========================================================================
    // Deployed contracts
    // =========================================================================

    KiraAcrossBridger internal acrossBridger;
    uint256 internal deploymentBlock;

    // =========================================================================
    // Run
    // =========================================================================

    function run() external {
        _readConfig();

        address deployer = msg.sender;

        vm.startBroadcast(deployer);

        // 1. Build routes array from parallel config arrays.
        uint256 n = cfg.toChainIds.length;
        KiraAcrossBridger.AcrossBridgeRoute[] memory routes = new KiraAcrossBridger.AcrossBridgeRoute[](n);
        for (uint256 i = 0; i < n; ++i) {
            routes[i] = KiraAcrossBridger.AcrossBridgeRoute({
                bridgeTokenIn: cfg.bridgeTokenIns[i], bridgeTokenOut: cfg.bridgeTokenOuts[i]
            });
        }

        // 2. Deploy KiraAcrossBridger.
        acrossBridger = new KiraAcrossBridger(
            V3SpokePoolInterface(cfg.spokePool), cfg.kiraBridger, cfg.wrappedNativeToken, cfg.toChainIds, routes
        );

        // 3. Register the adapter for each destination chain.
        KiraBridger kiraBridger = KiraBridger(payable(cfg.kiraBridger));
        for (uint256 i = 0; i < n; ++i) {
            kiraBridger.setChainAdapter(cfg.toChainIds[i], IKiraBridger(address(acrossBridger)));
        }

        vm.stopBroadcast();

        deploymentBlock = block.number;
        _logAddresses();
        _writeOutput();
    }

    // =========================================================================
    // Config parsing
    // =========================================================================

    function _readConfig() internal {
        string memory json = vm.readFile(CONFIG_PATH);

        uint256 chainId = vm.parseJsonUint(json, ".chainInfo.chainId");
        require(block.chainid == chainId, "Chain ID mismatch");

        cfg.chainId = chainId;
        cfg.spokePool = vm.parseJsonAddress(json, ".addresses.spokePool");
        cfg.kiraBridger = vm.parseJsonAddress(json, ".addresses.kiraBridger");
        cfg.wrappedNativeToken = vm.parseJsonAddress(json, ".addresses.wrappedNativeToken");
        cfg.toChainIds = vm.parseJsonUintArray(json, ".routes.toChainIds");
        cfg.bridgeTokenIns = vm.parseJsonAddressArray(json, ".routes.bridgeTokenIns");
        cfg.bridgeTokenOuts = vm.parseJsonAddressArray(json, ".routes.bridgeTokenOuts");
    }

    // =========================================================================
    // Logging & output
    // =========================================================================

    function _logAddresses() internal view {
        console2.log("\n=== KiraAcrossBridger Deployment ===");
        console2.log("Chain ID:              ", cfg.chainId);
        console2.log("Block:                 ", deploymentBlock);
        console2.log("-----------------------------------");
        console2.log("KiraAcrossBridger:     ", address(acrossBridger));
        console2.log("SpokePool:             ", cfg.spokePool);
        console2.log("KiraBridger:           ", cfg.kiraBridger);
        console2.log("WrappedNativeToken:    ", cfg.wrappedNativeToken);
        console2.log("Routes registered:     ", cfg.toChainIds.length);
        for (uint256 i = 0; i < cfg.toChainIds.length; ++i) {
            console2.log("  toChainId:           ", cfg.toChainIds[i]);
            console2.log("    bridgeTokenIn:      ", cfg.bridgeTokenIns[i]);
            console2.log("    bridgeTokenOut:     ", cfg.bridgeTokenOuts[i]);
        }
        console2.log("===================================\n");
    }

    function _writeOutput() internal {
        string memory root = "root";

        // chainInfo
        string memory chainInfo = "chainInfo";
        vm.serializeUint(chainInfo, "chainId", cfg.chainId);
        string memory chainInfoJson = vm.serializeUint(chainInfo, "deploymentBlock", deploymentBlock);
        vm.serializeString(root, "chainInfo", chainInfoJson);

        // addresses
        string memory addrs = "addresses";
        vm.serializeAddress(addrs, "kiraAcrossBridger", address(acrossBridger));
        vm.serializeAddress(addrs, "kiraBridger", cfg.kiraBridger);
        vm.serializeAddress(addrs, "spokePool", cfg.spokePool);
        string memory addrsJson = vm.serializeAddress(addrs, "wrappedNativeToken", cfg.wrappedNativeToken);
        vm.serializeString(root, "addresses", addrsJson);

        // routes
        string memory routes = "routes";
        vm.serializeUint(routes, "toChainIds", cfg.toChainIds);
        vm.serializeAddress(routes, "bridgeTokenIns", cfg.bridgeTokenIns);
        string memory routesJson = vm.serializeAddress(routes, "bridgeTokenOuts", cfg.bridgeTokenOuts);
        string memory output = vm.serializeString(root, "routes", routesJson);

        vm.writeJson(output, OUTPUT_PATH);
        console2.log("Output written to:", OUTPUT_PATH);
    }
}
