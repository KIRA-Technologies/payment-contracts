// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {Script, console2} from "forge-std/Script.sol";

import {KiraCoreDeployer} from "../deploy/KiraCoreDeployer.sol";

import {IProtocolFeeManager} from "../../src/interfaces/IProtocolFeeManager.sol";
import {IKiraSwapExecutor} from "../../src/interfaces/IKiraSwapExecutor.sol";
import {IKiraPayPricer} from "../../src/interfaces/IKiraPayPricer.sol";
import {IKiraInvoiceFactory} from "../../src/interfaces/IKiraInvoiceFactory.sol";
import {IKiraReusableVaultFactory} from "../../src/interfaces/IKiraReusableVaultFactory.sol";
import {IKiraBridger} from "../../src/interfaces/IKiraBridger.sol";
import {IKiraAccountRegistry} from "../../src/interfaces/IKiraAccountRegistry.sol";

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

    KiraCoreDeployer public coreDeployer;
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
    // Deterministic (CREATE2) deployment
    // =========================================================================

    /// @notice Roles + parameters shared by EVERY chain in a given environment. These
    ///         values are baked into contract init code, so they must be identical
    ///         across the chains that should share addresses. Do not point a chain at
    ///         a forked/edited copy.
    ///
    ///         Two environments, two files (addresses match WITHIN an environment):
    ///           - mainnets: SHARED_CONFIG_PATH
    ///           - testnets: TESTNET_SHARED_CONFIG_PATH
    string internal constant SHARED_CONFIG_PATH = "script/configs/shared/deploy_core.config.json";
    string internal constant TESTNET_SHARED_CONFIG_PATH = "script/configs/shared/deploy_core.testnet.config.json";

    /// @notice Salt namespace. Bump the version suffix to intentionally deploy a
    ///         NEW set of addresses (e.g. a v2 rollout) without colliding with v1.
    bytes32 internal constant SALT_NAMESPACE = keccak256("KiraPay.core.v1");

    /// @notice Cross-chain address guard. After the FIRST chain is deployed, copy
    ///         the resulting KiraPayGateway address here. Every subsequent chain
    ///         then aborts unless it reproduces the exact same gateway address —
    ///         which (because every other contract feeds into the gateway's init
    ///         code) transitively guarantees the whole suite matched. Leave as
    ///         address(0) for the very first deployment.
    address internal constant EXPECTED_GATEWAY = address(0);

    /// @dev Per-contract salt derived from the namespace. Distinct init code per
    ///      contract already yields distinct addresses; naming the salt keeps
    ///      intent explicit and avoids accidental reuse across tooling.
    function _salt(string memory name) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked(SALT_NAMESPACE, name));
    }

    // =========================================================================
    // Config parsing
    // =========================================================================

    /// @notice Reads the mainnet SHARED core config (roles + parameters only). Chain
    ///         id is supplied by the caller so a single config file serves every chain
    ///         in the environment.
    function _readSharedConfig(uint256 expectedChainId) internal {
        _readSharedConfig(expectedChainId, SHARED_CONFIG_PATH);
    }

    /// @notice Reads a SHARED core config from an explicit path (e.g. the testnet
    ///         config). Every chain that reads the same file produces identical init
    ///         code and therefore identical CREATE2 addresses.
    function _readSharedConfig(uint256 expectedChainId, string memory configPath) internal {
        require(block.chainid == expectedChainId, "Chain ID mismatch");
        deploymentChainId = expectedChainId;

        string memory json = vm.readFile(configPath);
        cfg.owner = vm.parseJsonAddress(json, ".roles.owner");
        cfg.collector = vm.parseJsonAddress(json, ".roles.collector");
        cfg.attestationSigner = vm.parseJsonAddress(json, ".roles.attestationSigner");
        cfg.priceTrustedSigner = vm.parseJsonAddress(json, ".roles.priceTrustedSigner");
        cfg.maxPriceAgeSec = vm.parseJsonUint(json, ".parameters.maxPriceAgeSec");
        cfg.defaultSlippageBps = vm.parseJsonUint(json, ".parameters.defaultSlippageBps");
    }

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
    // Deployment (shared by every mainnet chain — identical logic guarantees
    // identical init code, and therefore identical CREATE2 addresses)
    // =========================================================================

    /// @notice Deploys the full core suite deterministically. Must be called between
    ///         vm.startBroadcast / vm.stopBroadcast. The broadcaster may be ANY key —
    ///         it need NOT be cfg.owner. No privileged wiring is performed here: the
    ///         deployer-gated factory wiring is deferred to `coreDeployer.wireFactories`
    ///         and the owner-gated wiring (registrar, executor/bridger gateway) is
    ///         deferred to the setup step — both run by cfg.owner. This lets a throwaway
    ///         deployer key create the suite while ownership stays with cfg.owner.
    ///
    ///         Two CREATE2 deployments, both through the canonical factory (so both are
    ///         chain-independent addresses): (1) the orchestrator, which deploys every
    ///         non-gateway child in its constructor, and (2) the gateway, kept separate
    ///         because bundling it would push the orchestrator's init code past the
    ///         EIP-3860 limit (see KiraCoreDeployer).
    function _deployCore() internal {
        // (1) Orchestrator: CREATE2'd (identical init code + salt on every chain ->
        //     identical address). It deploys every non-gateway child in its constructor,
        //     each at a deterministic CREATE address (function of the orchestrator
        //     address + nonce order).
        coreDeployer = new KiraCoreDeployer{salt: _salt("KiraCoreDeployer")}(
            KiraCoreDeployer.Params({
                owner: cfg.owner,
                collector: cfg.collector,
                priceTrustedSigner: cfg.priceTrustedSigner,
                maxPriceAgeSec: cfg.maxPriceAgeSec
            })
        );

        protocolFeeManager = coreDeployer.protocolFeeManager();
        pricer = coreDeployer.pricer();
        accountRegistryImpl = coreDeployer.accountRegistryImpl();
        accountRegistry = coreDeployer.accountRegistry();
        executor = coreDeployer.executor();
        kiraBridger = coreDeployer.kiraBridger();
        invoiceFactory = coreDeployer.invoiceFactory();
        vaultFactory = coreDeployer.vaultFactory();

        // (2) Gateway: CREATE2'd separately with the SAME salt namespace. Its init code
        //     is (gateway creation code + the child addresses above + shared-config
        //     values) — all identical across chains, so the gateway address is identical
        //     across chains too.
        gateway = new KiraPayGateway{salt: _salt("KiraPayGateway")}(
            cfg.owner,
            IKiraSwapExecutor(address(executor)),
            IKiraPayPricer(address(pricer)),
            IKiraInvoiceFactory(address(invoiceFactory)),
            IKiraReusableVaultFactory(address(vaultFactory)),
            IKiraBridger(address(kiraBridger)),
            IProtocolFeeManager(address(protocolFeeManager)),
            IKiraAccountRegistry(address(accountRegistry)),
            cfg.attestationSigner,
            cfg.defaultSlippageBps
        );

        // NOTE: no wiring is performed here. cfg.owner applies it in the setup step:
        //   - coreDeployer.wireFactories(gateway)  (deployer-gated -> only coreDeployer)
        //   - protocolFeeManager.setRegistrar / executor.setGateway / kiraBridger.setGateway

        // Cross-chain address guard: once EXPECTED_GATEWAY is pinned (after chain 1),
        // any build/config drift on a later chain aborts here instead of silently
        // deploying to a fresh address.
        require(
            EXPECTED_GATEWAY == address(0) || address(gateway) == EXPECTED_GATEWAY,
            "Gateway address diverged: build/config drift breaks cross-chain parity"
        );

        deploymentBlock = block.number;
    }

    // =========================================================================
    // Logging & output
    // =========================================================================

    function _logAddresses() internal view {
        console2.log("\n=== KiraPay Deployment ===");
        console2.log("Chain ID:                 ", deploymentChainId);
        console2.log("Block:                    ", deploymentBlock);
        console2.log("--------------------------");
        console2.log("KiraCoreDeployer:         ", address(coreDeployer));
        console2.log("ProtocolFeeManager:       ", address(protocolFeeManager));
        console2.log("KiraPayPricer:            ", address(pricer));
        console2.log("KiraAccountRegistry (impl):  ", address(accountRegistryImpl));
        console2.log("KiraAccountRegistry (proxy): ", address(accountRegistry));
        console2.log("KiraSwapExecutor:         ", address(executor));
        console2.log("KiraBridger:              ", address(kiraBridger));
        console2.log("KiraInvoiceFactory:       ", address(invoiceFactory));
        console2.log("KiraReusableVaultFactory: ", address(vaultFactory));
        console2.log("KiraPayGateway:           ", address(gateway));
        console2.log("KiraBridgeLanding (impl): ", gateway.BRIDGE_LANDING_IMPL());
        console2.log("==========================\n");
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
        vm.serializeAddress(addrs, "kiraCoreDeployer", address(coreDeployer));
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
