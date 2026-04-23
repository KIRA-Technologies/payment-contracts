# Kira Payment Contracts

> On-chain payment solution — same-chain and cross-chain — built with Foundry.

[![License: GPL-3.0-or-later](https://img.shields.io/badge/License-GPL--3.0--or--later-blue.svg)](LICENSE)
[![Solidity](https://img.shields.io/badge/Solidity-0.8.34-363636.svg)](https://soliditylang.org)
[![Foundry](https://img.shields.io/badge/Built%20with-Foundry-FFDB1C.svg)](https://getfoundry.sh)

---

## Overview

Kira Payment Contracts is the on-chain layer of the KiraPay payment solution. It enables users to receive crypto payments deterministically — payers deposit to a pre-computed vault address, and a permissioned relayer settles the payment to the user's chain and token of choice.

**Key capabilities:**

- **Invoice payments** — one-time vaults with a fixed expected amount, expiry, and optional payment handler callback
- **Reusable vault payments** — persistent vaults that accept multiple transfers from any payer
- **Same-chain and cross-chain settlement** — bridge or any compatible adapter (starting with Across)
- **Optional swap** — any whitelisted DEX router converts the deposited token into the user's preferred token
- **Fast-finish** — relayers can front user payments immediately; on-chain funds reimburse them at claim time
- **Protocol fee** — per-user, tiered basis-point fee deducted at settlement
- **EIP-712 attestation** — every settlement is gated by an off-chain signer authorising the operation

---

## Architecture

```
                         ┌─────────────────────────────────────────────────┐
                         │              KiraPayGateway                     │
                         │  (orchestrator, EIP-712, reentrancy guard)      │
                         └────┬─────────┬──────────┬──────────┬────────────┘
                              │         │          │          │
               ┌──────────────▼──┐  ┌───▼───┐  ┌──▼───┐  ┌──▼─────────────────┐
               │  Invoice / Vault│  │Swap   │  │Bridge│  │ProtocolFee /        │
               │  Factories +    │  │Exec.  │  │ er   │  │UserRegistry         │
               │  Clones         │  └───────┘  └──────┘  └─────────────────────┘
               └─────────────────┘
```

**Actors**

| Actor | Role |
|---|---|
| Payer | Deposits funds into a vault address (computed off-chain, no on-chain call needed) |
| Relayer | Calls gateway settlement functions; must hold a valid EIP-712 attestation |
| User | Receives funds; registered in KiraUserRegistry with fee tier and chain/token preference |
| Owner | Deploys, configures, and upgrades protocol infrastructure |
| Guardian | Can pause the gateway in an emergency |

---

## Contracts

| Contract | Description |
|---|---|
| `KiraPayGateway` | Central orchestrator. Routes invoice and vault payments through swap, bridge, and delivery. Holds all payment-state mappings. |
| `KiraInvoice` | Minimal EIP-1167 clone. Holds a single payer deposit and enforces the invoice hash before sweeping. |
| `KiraInvoiceFactory` | Deploys `KiraInvoice` clones at deterministic addresses via `CREATE2(impl, invoiceHash)`. |
| `KiraReusableVault` | EIP-1167 clone for repeat payments. Supports partial sweeps so concurrent deposits are safe. |
| `KiraReusableVaultFactory` | Deploys `KiraReusableVault` clones deterministically from vault parameters. |
| `KiraBridgeLanding` | Ephemeral EIP-1167 clone deployed on the destination chain to receive bridged vault-transfer funds. |
| `KiraSwapExecutor` | Executes whitelisted DEX swaps, validates minimum output against price data, distributes the result. |
| `KiraPayPricer` | Validates ECDSA-signed price data (token, USD price, timestamp) from a trusted off-chain signer. |
| `KiraBridger` | Routes bridge calls to per-chain adapter contracts (e.g. Across). |
| `KiraAcrossBridger` | Across Protocol bridge adapter. |
| `KiraUserRegistry` | User registry. Stores identity, chain/token preferences, and status. UUPS upgradeable. |
| `ProtocolFeeManager` | Per-user fee tiers (direct and routed). Computes and collects basis-point fees. |

---

## Payment Types

### Invoice

An invoice is a one-time payment vault scoped to a single transaction. The user backend creates an `Invoice` struct — specifying the expected token, amount, destination chain, recipient, and an optional payment handler callback — and hashes it to derive a deterministic vault address via `CREATE2`. The payer deposits into that address with no on-chain setup. Once funded, a relayer calls `processInvoice()` with a valid EIP-712 attestation: the gateway sweeps the vault, optionally swaps to the target token, and either delivers directly on the same chain or bridges to the destination. On a cross-chain path the invoice state advances to `PROCESSING`; once bridge funds arrive, `claimInvoice()` completes delivery and marks the invoice `COMPLETE`. If the invoice expires unfunded, any caller may trigger `refundInvoice()` to return funds to the designated refund address.

### Reusable Vault

A reusable vault is a persistent deposit address shared across multiple independent payments for the same recipient. The vault parameters (user ID, destination chain, token, recipient) are hashed once to produce a stable `CREATE2` address that never changes. Each payment is identified by a unique `relaySalt` so concurrent deposits can be swept independently and in any order. On settlement a relayer calls `processVaultTransfer()`: the gateway sweeps the exact requested amount, optionally swaps, and delivers on the same chain or bridges to a freshly deployed `KiraBridgeLanding` clone on the destination. The landing address is deterministic from the salt, so the destination side can verify provenance before releasing funds via `claimVaultTransfer()`. 

Both paths support the fast-finish pattern: a relayer may front the user payment immediately, and the claim step reimburses the relayer from the bridged funds.

---

## Development

### Prerequisites

- [Foundry](https://getfoundry.sh) (`forge`, `cast`, `anvil`)

### Install

```bash
git clone <repo>
cd payment-contracts
forge install
```

### Build

```bash
forge build
```

### Test

```bash
# All tests
forge test --ir-minimum
```

### Format & Lint

```bash
forge fmt          # auto-format
forge fmt --check  # CI check
```

### Gas Snapshot

```bash
forge snapshot
```

---

## Project Structure

```
src/
├── core/           # Protocol contracts
├── interfaces/     # Solidity interfaces
├── libraries/      # Shared logic and types
└── bridgers/       # External bridge interfaces (e.g. IV3SpokePool)

test/
├── unit/           # Per-contract unit tests
├── gateway/        # End-to-end settlement flow tests
└── base/           # Shared test helpers and mocks

lib/                # Foundry dependencies
```

---

## Security

- **Reentrancy** — `ReentrancyGuardTransient` on all gateway entry points.
- **Attestation** — every settlement path requires a valid EIP-712 signature from the trusted attestation signer and a registered, active user.
- **Swap whitelist** — only owner-approved routers and payment handlers may be called by `KiraSwapExecutor`.
- **Slippage** — `SwapMath` enforces a minimum output computed from signed price data; a global default cap applies when no price is provided.
- **Fee cap** — protocol fees are capped at 10 % (1 000 bps) per tier.
- **No direct transfers** — tokens should never be sent directly to `KiraPayGateway`. They must go through a vault clone.
- **Expiry & refunds** — every invoice and vault has a deadline; anyone may call the refund function after expiry.

---

## Compiler Settings

```toml
solc         = "0.8.34"
via_ir       = true
optimizer    = true
optimizer_runs = 999_999
```

---

## License

[GPL-3.0-or-later](LICENSE) — © KIRA Technologies Limited
