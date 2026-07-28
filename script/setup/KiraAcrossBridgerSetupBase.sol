// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {Script, console2} from "forge-std/Script.sol";

import {IKiraBridger} from "../../src/interfaces/IKiraBridger.sol";
import {KiraBridger} from "../../src/core/KiraBridger.sol";

/**
 * @title KiraAcrossBridgerSetupBase
 * @notice Registers the deployed KiraAcrossBridger as the KiraBridger adapter for each
 *         destination chain — the owner-gated step deferred out of Deploy_AcrossBridger_*.
 *         Broadcaster must be the KiraBridger owner (setChainAdapter is onlyOwner);
 *         idempotent. A per-chain wrapper calls `_runSetup("<chain>", <chainId>)`.
 */
abstract contract KiraAcrossBridgerSetupBase is Script {
    function _runSetup(string memory chainName, uint256 expectedChainId) internal {
        // --- Read the AcrossBridger deploy output ---
        KiraBridger kiraBridger;
        address acrossBridger;
        uint256[] memory toChainIds;
        {
            string memory json = vm.readFile(
                string.concat("script/output/", chainName, "/deploy_acrossbridger.", chainName, ".output.json")
            );
            uint256 chainId = vm.parseJsonUint(json, ".chainInfo.chainId");
            require(chainId == expectedChainId, "Output chainId != wrapper chainId");
            require(block.chainid == chainId, "Chain ID mismatch");

            kiraBridger = KiraBridger(payable(vm.parseJsonAddress(json, ".addresses.kiraBridger")));
            acrossBridger = vm.parseJsonAddress(json, ".addresses.kiraAcrossBridger");
            toChainIds = vm.parseJsonUintArray(json, ".routes.toChainIds");
        }

        // --- Register the adapter for each destination chain (onlyOwner) ---
        vm.startBroadcast(msg.sender);
        for (uint256 i = 0; i < toChainIds.length; i++) {
            if (address(kiraBridger.chainAdapters(toChainIds[i])) != acrossBridger) {
                kiraBridger.setChainAdapter(toChainIds[i], IKiraBridger(acrossBridger));
                console2.log("  [Bridger] Adapter set for chain:", toChainIds[i]);
            } else {
                console2.log("  [Bridger] Adapter already set for chain:", toChainIds[i]);
            }
        }
        vm.stopBroadcast();

        // --- Summary ---
        console2.log("\n=== AcrossBridger Setup Complete ===");
        console2.log("Chain:             ", chainName);
        console2.log("Chain ID:          ", expectedChainId);
        console2.log("KiraBridger:       ", address(kiraBridger));
        console2.log("KiraAcrossBridger: ", acrossBridger);
        console2.log("Adapters set:      ", toChainIds.length);
        console2.log("====================================\n");
    }
}
