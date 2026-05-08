// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {ReusableVaultParams} from "../libraries/KiraPayTypes.sol";

/**
 * @author KIRA Technologies Limited
 * @notice Minimal fund-holding contract for a reusable vault.
 *         Deployed as an EIP-1167 minimal clone by KiraReusableVaultFactory.
 *         Holds payer deposits until the gateway sweeps them per transfer.
 *
 * @dev One vault per ReusableVaultParams set. The vault address is deterministic
 *      from the params struct — payers can derive the deposit address off-chain.
 *      This vault is reusable: multiple transfers can be swept over its lifetime.
 *      The vault has no terminal state — it never self-destructs or marks itself exhausted.
 *      Payers may top it up between sweeps and the gateway may sweep partial amounts via the
 *      `amount` parameter. The vault expires only via `ReusableVaultParams.expiresAt`, after which
 *      the gateway refuses new transfers and anyone may call `refundVault` to return funds.
 */
interface IKiraReusableVault {
    /* ================ Errors ================ */

    error AlreadyInitialized();
    error ZeroGateway();
    error ZeroParamHash();
    error NotGateway();
    error ParamHashMismatch();

    /* ================ State getters ================ */

    /// keccak256(abi.encode(params)) — set once at clone initialization, never changes.
    function paramHash() external view returns (bytes32);

    /// KiraPayGateway address — the only caller allowed to sweep funds.
    function gateway() external view returns (address);

    /* ================ Gateway — sweep ================ */

    /**
     * @notice Validates the vault params and transfers tokens to the recipient.
     *         Called by the gateway on each vault transfer.
     * @param params     The vault params this contract was deployed for.
     *                   Must hash to the stored paramHash.
     * @param token      Token to sweep. Pass address(0) for native ETH.
     * @param recipient  Destination for the swept funds.
     * @param amount     Exact amount to sweep. Pass 0 to sweep the full balance.
     *                   Keeping amount < balance lets concurrent deposits remain
     *                   in the vault for the next transfer event.
     * @return sentAmount  Amount of token transferred to recipient.
     */
    function sweep(ReusableVaultParams calldata params, IERC20 token, address payable recipient, uint256 amount)
        external
        returns (uint256 sentAmount);
}
