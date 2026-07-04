// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {ERC1967Proxy} from "openzeppelin-contracts/contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {IProtocolFeeManager} from "../../../src/interfaces/IProtocolFeeManager.sol";
import {IKiraSwapExecutor} from "../../../src/interfaces/IKiraSwapExecutor.sol";
import {IKiraPayPricer} from "../../../src/interfaces/IKiraPayPricer.sol";
import {IKiraInvoiceFactory} from "../../../src/interfaces/IKiraInvoiceFactory.sol";
import {IKiraReusableVaultFactory} from "../../../src/interfaces/IKiraReusableVaultFactory.sol";
import {IKiraBridger} from "../../../src/interfaces/IKiraBridger.sol";
import {IKiraAccountRegistry} from "../../../src/interfaces/IKiraAccountRegistry.sol";

import {ProtocolFeeManager} from "../../../src/core/ProtocolFeeManager.sol";
import {KiraPayPricer} from "../../../src/core/KiraPayPricer.sol";
import {KiraAccountRegistry} from "../../../src/core/KiraAccountRegistry.sol";
import {KiraSwapExecutor} from "../../../src/core/KiraSwapExecutor.sol";
import {KiraBridger} from "../../../src/core/KiraBridger.sol";
import {KiraInvoiceFactory} from "../../../src/core/KiraInvoiceFactory.sol";
import {KiraReusableVaultFactory} from "../../../src/core/KiraReusableVaultFactory.sol";
import {KiraPayGateway} from "../../../src/core/KiraPayGateway.sol";

import {KiraDeploymentParser} from "../../utils/KiraDeploymentParser.sol";

/**
 *  @notice Full KiraPay core protocol deployment for Ethereum Mainnet.
 *
 * Usage:
 *   forge script script/deploy/ethereum_mainnet/Deploy_Core_Ethereum_Mainnet.s.sol \
 *     --rpc-url $MAINNET_RPC_URL \
 *     --private-key $MAINNET_PRIVATE_KEY \
 *     --broadcast \
 *     --verify \
 *     --etherscan-api-key $ETHERSCAN_API_KEY \
 *     -vv
 */
contract Deploy_Core_Ethereum_Mainnet is KiraDeploymentParser {
    string constant CONFIG_PATH = "script/configs/ethereum_mainnet/deploy_core.ethereum_mainnet.config.json";
    string constant OUTPUT_PATH = "script/output/ethereum_mainnet/deploy_core.ethereum_mainnet.output.json";

    function run() external {
        _readConfig(CONFIG_PATH);

        address deployer = msg.sender;

        vm.startBroadcast(deployer);

        // ================ Phase 1: Deploy ================ //

        // 1. Fee configuration and collection hub.
        protocolFeeManager = new ProtocolFeeManager(cfg.owner, cfg.collector);

        // 2. EIP-191 signed price validation.
        pricer = new KiraPayPricer(cfg.priceTrustedSigner, cfg.maxPriceAgeSec);

        // 3. UUPS upgradeable account registry.
        accountRegistryImpl = new KiraAccountRegistry();
        accountRegistry = KiraAccountRegistry(
            address(
                new ERC1967Proxy(
                    address(accountRegistryImpl),
                    abi.encodeCall(
                        KiraAccountRegistry.initialize, (cfg.owner, IProtocolFeeManager(address(protocolFeeManager)))
                    )
                )
            )
        );

        // 4-7. Contracts that will receive the gateway address in Phase 2.
        executor = new KiraSwapExecutor(IProtocolFeeManager(address(protocolFeeManager)), cfg.owner);
        kiraBridger = new KiraBridger(cfg.owner);
        invoiceFactory = new KiraInvoiceFactory();
        vaultFactory = new KiraReusableVaultFactory();

        // 8. Central orchestrator
        //    Also deploys KiraBridgeLanding implementation in its constructor.
        gateway = new KiraPayGateway(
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

        // ================ Phase 2: Wire ================ //

        // Authorise the account registry to set per-account fee configs.
        protocolFeeManager.setRegistrar(address(accountRegistry));

        // Wire the gateway address into each dependency — one-time, irreversible.
        executor.setGateway(address(gateway));
        kiraBridger.setGateway(address(gateway));
        invoiceFactory.setGateway(address(gateway));
        vaultFactory.setGateway(address(gateway));

        vm.stopBroadcast();

        deploymentBlock = block.number;
        _logAddresses();
        _writeOutput(OUTPUT_PATH);
    }
}
