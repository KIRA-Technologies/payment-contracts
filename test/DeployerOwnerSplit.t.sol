// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {KiraCoreDeployer} from "../script/deploy/KiraCoreDeployer.sol";
import {ProtocolFeeManager} from "../src/core/ProtocolFeeManager.sol";
import {KiraPayPricer} from "../src/core/KiraPayPricer.sol";
import {KiraSwapExecutor} from "../src/core/KiraSwapExecutor.sol";
import {KiraBridger} from "../src/core/KiraBridger.sol";
import {KiraInvoiceFactory} from "../src/core/KiraInvoiceFactory.sol";
import {KiraReusableVaultFactory} from "../src/core/KiraReusableVaultFactory.sol";
import {KiraAccountRegistry} from "../src/core/KiraAccountRegistry.sol";
import {KiraPayGateway} from "../src/core/KiraPayGateway.sol";
import {IKiraSwapExecutor} from "../src/interfaces/IKiraSwapExecutor.sol";
import {IKiraPayPricer} from "../src/interfaces/IKiraPayPricer.sol";
import {IKiraInvoiceFactory} from "../src/interfaces/IKiraInvoiceFactory.sol";
import {IKiraReusableVaultFactory} from "../src/interfaces/IKiraReusableVaultFactory.sol";
import {IKiraBridger} from "../src/interfaces/IKiraBridger.sol";
import {IProtocolFeeManager} from "../src/interfaces/IProtocolFeeManager.sol";
import {IKiraAccountRegistry} from "../src/interfaces/IKiraAccountRegistry.sol";

/// Verifies the deploy/setup split AND the EIP-3860 gateway extraction:
///  - a NON-owner key deploys the orchestrator (which no longer bundles the gateway),
///  - the gateway is deployed separately,
///  - ownership lands on the configured owner,
///  - all owner-gated wiring (factory / registrar / executor / bridger) is deferred,
///  - only the owner can apply it, and the factory wiring flows through coreDeployer.
contract DeployerOwnerSplit is Test {
    address deployerA = address(0xA11CE); // pays gas, is NOT the owner
    address ownerB = address(0xB0B); // the real owner

    function _params() internal view returns (KiraCoreDeployer.Params memory) {
        return
            KiraCoreDeployer.Params({owner: ownerB, collector: ownerB, priceTrustedSigner: ownerB, maxPriceAgeSec: 300});
    }

    function test_NonOwnerDeploys_OwnerWires() external {
        // --- Deploy step (broadcast by A, a non-owner) ---
        // (1) Orchestrator deploys every non-gateway child.
        vm.prank(deployerA);
        KiraCoreDeployer d = new KiraCoreDeployer{salt: bytes32(uint256(1))}(_params());

        ProtocolFeeManager pfm = d.protocolFeeManager();
        KiraPayPricer pricer = d.pricer();
        KiraSwapExecutor exec = d.executor();
        KiraBridger bridger = d.kiraBridger();
        KiraInvoiceFactory invoiceFactory = d.invoiceFactory();
        KiraReusableVaultFactory vaultFactory = d.vaultFactory();
        KiraAccountRegistry registry = d.accountRegistry();

        // (2) Gateway deployed separately (mirrors _deployCore).
        vm.prank(deployerA);
        KiraPayGateway gateway = new KiraPayGateway(
            ownerB,
            IKiraSwapExecutor(address(exec)),
            IKiraPayPricer(address(pricer)),
            IKiraInvoiceFactory(address(invoiceFactory)),
            IKiraReusableVaultFactory(address(vaultFactory)),
            IKiraBridger(address(bridger)),
            IProtocolFeeManager(address(pfm)),
            IKiraAccountRegistry(address(registry)),
            ownerB, // attestationSigner
            200 // defaultSlippageBps
        );

        // Ownership landed on B, never on A.
        assertEq(pfm.owner(), ownerB, "feeManager owner");
        assertEq(exec.owner(), ownerB, "executor owner");
        assertEq(bridger.owner(), ownerB, "bridger owner");
        assertEq(gateway.owner(), ownerB, "gateway owner");

        // Nothing is wired yet — all owner-gated wiring is deferred to setup.
        assertFalse(d.factoriesWired(), "factories must be unwired after deploy");
        assertEq(invoiceFactory.GATEWAY(), address(0), "invoice factory gateway unset");
        assertEq(vaultFactory.GATEWAY(), address(0), "vault factory gateway unset");
        assertEq(pfm.registrar(), address(0), "registrar unset");
        assertEq(exec.GATEWAY(), address(0), "executor gateway unset");
        assertEq(bridger.GATEWAY(), address(0), "bridger gateway unset");

        // --- A (non-owner) cannot wire factories nor the owner-gated setters ---
        vm.prank(deployerA);
        vm.expectRevert(KiraCoreDeployer.NotOwner.selector);
        d.wireFactories(address(gateway));

        vm.prank(deployerA);
        vm.expectRevert(); // Ownable: not owner
        exec.setGateway(address(gateway));

        // --- Setup step (broadcast by B, the owner) applies the deferred wiring ---
        vm.startPrank(ownerB);
        d.wireFactories(address(gateway));
        pfm.setRegistrar(address(registry));
        exec.setGateway(address(gateway));
        bridger.setGateway(address(gateway));
        vm.stopPrank();

        // Factory wiring flowed through coreDeployer (their DEPLOYER).
        assertTrue(d.factoriesWired(), "factories wired flag");
        assertEq(invoiceFactory.GATEWAY(), address(gateway), "invoice factory wired");
        assertEq(vaultFactory.GATEWAY(), address(gateway), "vault factory wired");
        assertEq(pfm.registrar(), address(registry), "registrar wired");
        assertEq(exec.GATEWAY(), address(gateway), "executor gateway wired");
        assertEq(bridger.GATEWAY(), address(gateway), "bridger gateway wired");

        // --- wireFactories is one-shot (basis for the setup idempotency guard) ---
        vm.prank(ownerB);
        vm.expectRevert(KiraCoreDeployer.AlreadyWired.selector);
        d.wireFactories(address(gateway));
    }
}
