// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {Script, console2} from "forge-std/Script.sol";

import {ProtocolFeeManager} from "../../src/core/ProtocolFeeManager.sol";
import {KiraPayPricer} from "../../src/core/KiraPayPricer.sol";
import {KiraAccountRegistry} from "../../src/core/KiraAccountRegistry.sol";
import {KiraSwapExecutor} from "../../src/core/KiraSwapExecutor.sol";
import {KiraBridger} from "../../src/core/KiraBridger.sol";
import {KiraInvoiceFactory} from "../../src/core/KiraInvoiceFactory.sol";
import {KiraReusableVaultFactory} from "../../src/core/KiraReusableVaultFactory.sol";
import {KiraPayGateway} from "../../src/core/KiraPayGateway.sol";

/// @title KiraDeploymentParser
/// @notice Base contract for KiraPay deployment scripts.
///         Handles config parsing, address storage, and JSON output.
abstract contract KiraDeploymentParser is Script {
    // =========================================================================
    // Deployed contracts
    // =========================================================================

    ProtocolFeeManager public protocolFeeManager;
    KiraPayPricer public pricer;
    KiraAccountRegistry public accountRegistryImpl;
    KiraAccountRegistry public accountRegistry;
    KiraSwapExecutor public executor;
    KiraBridger public kiraBridger;
    KiraInvoiceFactory public invoiceFactory;
    KiraReusableVaultFactory public vaultFactory;
    KiraPayGateway public gateway;

    // =========================================================================
    // Config
    // =========================================================================

    struct DeployConfig {
        address owner;
        address collector;
        address attestationSigner;
        address priceTrustedSigner;
        uint256 maxPriceAgeSec;
        uint256 defaultSlippageBps;
    }

    DeployConfig internal cfg;
    uint256 internal deploymentChainId;
    uint256 internal deploymentBlock;

    // =========================================================================
    // Config parsing
    // =========================================================================

    function _readConfig(string memory configPath) internal {
        string memory json = vm.readFile(configPath);

        deploymentChainId = vm.parseJsonUint(json, ".chainInfo.chainId");
        require(block.chainid == deploymentChainId, "Chain ID mismatch");

        cfg.owner = vm.parseJsonAddress(json, ".roles.owner");
        cfg.collector = vm.parseJsonAddress(json, ".roles.collector");
        cfg.attestationSigner = vm.parseJsonAddress(json, ".roles.attestationSigner");
        cfg.priceTrustedSigner = vm.parseJsonAddress(json, ".roles.priceTrustedSigner");
        cfg.maxPriceAgeSec = vm.parseJsonUint(json, ".parameters.maxPriceAgeSec");
        cfg.defaultSlippageBps = vm.parseJsonUint(json, ".parameters.defaultSlippageBps");
    }

    // =========================================================================
    // Logging & output
    // =========================================================================

    function _logAddresses() internal view {
        console2.log("\n=== KiraPay Deployment ===");
        console2.log("Chain ID:                    ", deploymentChainId);
        console2.log("Block:                       ", deploymentBlock);
        console2.log("---------------------------");
        console2.log("ProtocolFeeManager:          ", address(protocolFeeManager));
        console2.log("KiraPayPricer:               ", address(pricer));
        console2.log("KiraAccountRegistry (impl):  ", address(accountRegistryImpl));
        console2.log("KiraAccountRegistry (proxy): ", address(accountRegistry));
        console2.log("KiraSwapExecutor:            ", address(executor));
        console2.log("KiraBridger:                 ", address(kiraBridger));
        console2.log("KiraInvoiceFactory:          ", address(invoiceFactory));
        console2.log("KiraReusableVaultFactory:    ", address(vaultFactory));
        console2.log("KiraPayGateway:              ", address(gateway));
        console2.log("KiraBridgeLanding (impl):    ", gateway.BRIDGE_LANDING_IMPL());
        console2.log("===========================\n");
    }

    function _writeOutput(string memory outputPath) internal {
        string memory root = "root";

        // chainInfo
        string memory chainInfo = "chainInfo";
        vm.serializeUint(chainInfo, "chainId", deploymentChainId);
        string memory chainInfoJson = vm.serializeUint(chainInfo, "deploymentBlock", deploymentBlock);
        vm.serializeString(root, "chainInfo", chainInfoJson);

        // addresses
        string memory addrs = "addresses";
        vm.serializeAddress(addrs, "protocolFeeManager", address(protocolFeeManager));
        vm.serializeAddress(addrs, "kiraPayPricer", address(pricer));
        vm.serializeAddress(addrs, "kiraAccountRegistryImpl", address(accountRegistryImpl));
        vm.serializeAddress(addrs, "kiraAccountRegistry", address(accountRegistry));
        vm.serializeAddress(addrs, "kiraSwapExecutor", address(executor));
        vm.serializeAddress(addrs, "kiraBridger", address(kiraBridger));
        vm.serializeAddress(addrs, "kiraInvoiceFactory", address(invoiceFactory));
        vm.serializeAddress(addrs, "kiraReusableVaultFactory", address(vaultFactory));
        vm.serializeAddress(addrs, "kiraPayGateway", address(gateway));
        string memory addrsJson = vm.serializeAddress(addrs, "kiraBridgeLandingImpl", gateway.BRIDGE_LANDING_IMPL());
        vm.serializeString(root, "addresses", addrsJson);

        // roles
        string memory roles = "roles";
        vm.serializeAddress(roles, "owner", cfg.owner);
        vm.serializeAddress(roles, "collector", cfg.collector);
        vm.serializeAddress(roles, "attestationSigner", cfg.attestationSigner);
        string memory rolesJson = vm.serializeAddress(roles, "priceTrustedSigner", cfg.priceTrustedSigner);
        vm.serializeString(root, "roles", rolesJson);

        // parameters
        string memory params = "parameters";
        vm.serializeUint(params, "maxPriceAgeSec", cfg.maxPriceAgeSec);
        string memory paramsJson = vm.serializeUint(params, "defaultSlippageBps", cfg.defaultSlippageBps);
        string memory output = vm.serializeString(root, "parameters", paramsJson);

        vm.writeJson(output, outputPath);
        console2.log("Output written to:", outputPath);
    }
}
