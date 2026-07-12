// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {Script, console2} from "forge-std/Script.sol";

import {KiraPayGateway} from "../../src/core/KiraPayGateway.sol";
import {KiraSwapExecutor} from "../../src/core/KiraSwapExecutor.sol";
import {ProtocolFeeManager} from "../../src/core/ProtocolFeeManager.sol";
import {KiraBridger} from "../../src/core/KiraBridger.sol";
import {KiraCoreDeployer} from "../deploy/KiraCoreDeployer.sol";

/**
 * @title KiraSetupBase
 * @notice Shared, chain-agnostic post-deployment setup for the KiraPay core suite.
 *
 *         Applies every owner-only setter that the deploy step defers so that a
 *         non-owner key can perform the (unprivileged) deterministic deployment:
 *           - factory wiring: invoice/vault factory gateway (via coreDeployer)
 *           - core wiring: fee-manager registrar, executor gateway, bridger gateway
 *           - chain config:  relayers, routers, handlers, guardian
 *
 *         The core wiring restores a fixed relationship between the deployed
 *         contracts; the chain config is CHAIN-SPECIFIC (a router/handler address
 *         differs per chain). Neither affects any contract address — they are pure
 *         runtime setters. Each chain keeps its own setup config.
 *
 *         All setters are onlyOwner, so the broadcaster MUST be the config owner.
 *         Every step is idempotent — re-running only applies what is missing.
 *
 *         Reuse from a new chain: create a thin wrapper that calls
 *         `_runSetup("<chain_name>", <chainId>)`. Paths are derived by convention:
 *           deploy output: script/output/<chain>/deploy_core.<chain>.output.json
 *           setup config:  script/configs/<chain>/setup_core.<chain>.config.json
 */
abstract contract KiraSetupBase is Script {
    function _runSetup(string memory chainName, uint256 expectedChainId) internal {
        // Blocks below scope the JSON/path strings so they free stack slots
        // before the broadcast section (avoids stack-too-deep).

        // --- Read deployed addresses ---
        KiraPayGateway gateway;
        KiraSwapExecutor executor;
        ProtocolFeeManager protocolFeeManager;
        KiraBridger kiraBridger;
        KiraCoreDeployer coreDeployer;
        address accountRegistry;
        {
            string memory deployJson =
                vm.readFile(string.concat("script/output/", chainName, "/deploy_core.", chainName, ".output.json"));
            gateway = KiraPayGateway(payable(vm.parseJsonAddress(deployJson, ".addresses.kiraPayGateway")));
            executor = KiraSwapExecutor(payable(vm.parseJsonAddress(deployJson, ".addresses.kiraSwapExecutor")));
            protocolFeeManager =
                ProtocolFeeManager(payable(vm.parseJsonAddress(deployJson, ".addresses.protocolFeeManager")));
            kiraBridger = KiraBridger(payable(vm.parseJsonAddress(deployJson, ".addresses.kiraBridger")));
            coreDeployer = KiraCoreDeployer(vm.parseJsonAddress(deployJson, ".addresses.kiraCoreDeployer"));
            accountRegistry = vm.parseJsonAddress(deployJson, ".addresses.kiraAccountRegistry");
        }

        // --- Read setup config ---
        address[] memory relayers;
        address[] memory routers;
        address[] memory handlers;
        address guardianAddr;
        {
            string memory setupJson =
                vm.readFile(string.concat("script/configs/", chainName, "/setup_core.", chainName, ".config.json"));
            uint256 chainId = vm.parseJsonUint(setupJson, ".chainInfo.chainId");
            require(chainId == expectedChainId, "Config chainId != wrapper chainId");
            require(block.chainid == chainId, "Chain ID mismatch");

            relayers = vm.parseJsonAddressArray(setupJson, ".relayers");
            routers = vm.parseJsonAddressArray(setupJson, ".routers");
            handlers = vm.parseJsonAddressArray(setupJson, ".handlers");
            guardianAddr = vm.parseJsonAddress(setupJson, ".guardian");
        }

        // --- Execute setup (onlyOwner setters — broadcaster must be the owner) ---
        vm.startBroadcast(msg.sender);

        // 0. Deferred core wiring — moved out of the deploy step so a non-owner key
        //    can deploy. Idempotent: the fee-manager registrar is re-settable (apply
        //    only if it differs), while the factory/executor/bridger gateways are
        //    one-time (they revert on a second set), so apply only when still unset and
        //    assert any existing value matches to catch a stale/wrong deploy output.

        // Factory gateways — the factories gate setGateway on coreDeployer (their
        // deployer), so this must go through coreDeployer.wireFactories (owner-gated).
        if (!coreDeployer.factoriesWired()) {
            coreDeployer.wireFactories(address(gateway));
            console2.log("  [Factories] Gateway wired via coreDeployer:", address(gateway));
        } else {
            require(coreDeployer.invoiceFactory().GATEWAY() == address(gateway), "Invoice factory gateway mismatch");
            require(coreDeployer.vaultFactory().GATEWAY() == address(gateway), "Vault factory gateway mismatch");
            console2.log("  [Factories] Gateway already wired:", address(gateway));
        }

        if (protocolFeeManager.registrar() != accountRegistry) {
            protocolFeeManager.setRegistrar(accountRegistry);
            console2.log("  [FeeManager] Registrar set:", accountRegistry);
        } else {
            console2.log("  [FeeManager] Registrar already set:", accountRegistry);
        }

        if (executor.GATEWAY() == address(0)) {
            executor.setGateway(address(gateway));
            console2.log("  [Executor] Gateway set:", address(gateway));
        } else {
            require(executor.GATEWAY() == address(gateway), "Executor gateway mismatch");
            console2.log("  [Executor] Gateway already set:", address(gateway));
        }

        if (kiraBridger.GATEWAY() == address(0)) {
            kiraBridger.setGateway(address(gateway));
            console2.log("  [Bridger] Gateway set:", address(gateway));
        } else {
            require(kiraBridger.GATEWAY() == address(gateway), "Bridger gateway mismatch");
            console2.log("  [Bridger] Gateway already set:", address(gateway));
        }

        // 1. KiraPayGateway — set relayers
        for (uint256 i = 0; i < relayers.length; i++) {
            if (!gateway.isRelayer(relayers[i])) {
                gateway.setRelayer(relayers[i], true);
                console2.log("  [Gateway] Relayer added:", relayers[i]);
            } else {
                console2.log("  [Gateway] Relayer already set:", relayers[i]);
            }
        }

        // 2. KiraPayGateway — set guardian (skip if zero address)
        if (guardianAddr != address(0) && gateway.guardian() != guardianAddr) {
            gateway.setGuardian(guardianAddr);
            console2.log("  [Gateway] Guardian set:", guardianAddr);
        }

        // 3. KiraSwapExecutor — add routers
        for (uint256 i = 0; i < routers.length; i++) {
            if (!executor.approvedRouters(routers[i])) {
                executor.addRouter(routers[i]);
                console2.log("  [Executor] Router added:", routers[i]);
            } else {
                console2.log("  [Executor] Router already set:", routers[i]);
            }
        }

        // 4. KiraSwapExecutor — add handlers
        for (uint256 i = 0; i < handlers.length; i++) {
            if (!executor.approvedHandlers(handlers[i])) {
                executor.addHandler(handlers[i]);
                console2.log("  [Executor] Handler added:", handlers[i]);
            } else {
                console2.log("  [Executor] Handler already set:", handlers[i]);
            }
        }

        vm.stopBroadcast();

        // --- Summary ---
        console2.log("\n=== Setup Complete ===");
        console2.log("Chain:             ", chainName);
        console2.log("Chain ID:          ", expectedChainId);
        console2.log("Gateway:           ", address(gateway));
        console2.log("Executor:          ", address(executor));
        console2.log("Bridger:           ", address(kiraBridger));
        console2.log("FeeManager:        ", address(protocolFeeManager));
        console2.log("Registrar:         ", accountRegistry);
        console2.log("Relayers set:      ", relayers.length);
        console2.log("Routers set:       ", routers.length);
        console2.log("Handlers set:      ", handlers.length);
        console2.log("Guardian:          ", guardianAddr);
        console2.log("======================\n");
    }
}
