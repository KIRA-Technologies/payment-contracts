// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {ERC1967Proxy} from "openzeppelin-contracts/contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {IProtocolFeeManager} from "../../src/interfaces/IProtocolFeeManager.sol";

import {ProtocolFeeManager} from "../../src/core/ProtocolFeeManager.sol";
import {KiraPayPricer} from "../../src/core/KiraPayPricer.sol";
import {KiraAccountRegistry} from "../../src/core/KiraAccountRegistry.sol";
import {KiraSwapExecutor} from "../../src/core/KiraSwapExecutor.sol";
import {KiraBridger} from "../../src/core/KiraBridger.sol";
import {KiraInvoiceFactory} from "../../src/core/KiraInvoiceFactory.sol";
import {KiraReusableVaultFactory} from "../../src/core/KiraReusableVaultFactory.sol";

/**
 * @title KiraCoreDeployer
 * @notice Deterministic orchestrator for the KiraPay core suite. Deploy THIS contract
 *         via CREATE2 (same salt + same init code on every chain) and its constructor
 *         deploys every child EXCEPT the gateway inside itself.
 *
 *         Determinism: this contract is CREATE2'd, so its address is identical on
 *         every chain. Every child is created with plain `new` (CREATE), whose address
 *         is a pure function of this contract's address + nonce order — also identical
 *         on every chain, provided the constructor `Params` (ABI-encoded into this
 *         contract's init code) are identical.
 *
 *         Ownership: children are owned by `params.owner` (the real owner/multisig),
 *         NOT this contract. Owner-gated wiring (registrar, executor/bridger gateway)
 *         is left to the owner to perform in the setup step. The one piece of wiring
 *         only this contract can do — the deployer-gated factory setGateway — is
 *         exposed as {wireFactories}, restricted to `OWNER` and callable once.
 */
contract KiraCoreDeployer {
    error NotOwner();
    error AlreadyWired();
    error ZeroGateway();

    struct Params {
        address owner;
        address collector;
        address priceTrustedSigner;
        uint256 maxPriceAgeSec;
    }

    /// @notice The account authorised to trigger {wireFactories} (== params.owner).
    address public immutable OWNER;

    // Public storage (not immutable) so the constructor can assign incrementally
    // and reference prior deployments without piling up locals (avoids stack-too-deep).
    ProtocolFeeManager public protocolFeeManager;
    KiraPayPricer public pricer;
    KiraAccountRegistry public accountRegistryImpl;
    KiraAccountRegistry public accountRegistry;
    KiraSwapExecutor public executor;
    KiraBridger public kiraBridger;
    KiraInvoiceFactory public invoiceFactory;
    KiraReusableVaultFactory public vaultFactory;

    /// @notice True once {wireFactories} has set the gateway on both factories.
    bool public factoriesWired;

    constructor(Params memory p) {
        OWNER = p.owner;

        protocolFeeManager = new ProtocolFeeManager(p.owner, p.collector);
        pricer = new KiraPayPricer(p.priceTrustedSigner, p.maxPriceAgeSec);

        accountRegistryImpl = new KiraAccountRegistry();
        accountRegistry = KiraAccountRegistry(
            address(
                new ERC1967Proxy(
                    address(accountRegistryImpl),
                    abi.encodeCall(
                        KiraAccountRegistry.initialize, (p.owner, IProtocolFeeManager(address(protocolFeeManager)))
                    )
                )
            )
        );

        executor = new KiraSwapExecutor(IProtocolFeeManager(address(protocolFeeManager)), p.owner);
        kiraBridger = new KiraBridger(p.owner);
        invoiceFactory = new KiraInvoiceFactory();
        vaultFactory = new KiraReusableVaultFactory();
    }

    /**
     * @notice Wires the (separately deployed) gateway into both factories. The factories
     *         gate setGateway() on THIS contract — their deployer — so this is the only
     *         path to wire them. Restricted to OWNER (prevents anyone front-running the
     *         one-time factory setGateway) and callable once.
     * @param gateway  The deployed KiraPayGateway address.
     */
    function wireFactories(address gateway) external {
        require(msg.sender == OWNER, NotOwner());
        require(!factoriesWired, AlreadyWired());
        require(gateway != address(0), ZeroGateway());

        factoriesWired = true;
        invoiceFactory.setGateway(gateway);
        vaultFactory.setGateway(gateway);
    }
}
