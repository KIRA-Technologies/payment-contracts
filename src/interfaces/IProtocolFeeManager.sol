// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

/**
 * @notice Per-account fee configuration.
 * @dev Exactly one fee tier applies per payment — tiers are mutually exclusive, not additive.
 *      baseFeeBps   : same-chain, no swap (direct token delivery).
 *      routedFeeBps : any payment requiring a swap, a bridge, or both.
 * Fee math:
 *   fee = grossAmountBeforeTransfer * bps / 10_000.
 *   netAmountTransferred = grossAmountBeforeTransfer - fee.
 * The collector is global to the protocol — it is not stored per account.
 */
struct FeeConfig {
    uint16 baseFeeBps;
    uint16 routedFeeBps;
}

/**
 * @author KIRA Technologies Limited
 * @notice Manages protocol fee rates, computation, and collection.
 *
 * Fee rates are configured per account via KiraAccountRegistry.
 * A single global collector receives all accrued fees.
 * The owner controls the collector address and fee parameters.
 * The registrar (KiraAccountRegistry) is the only external contract authorised
 * to set per-account fee configs.
 */
interface IProtocolFeeManager {
    /* ================ Errors ================ */

    error FeeTooHigh();
    error InvalidCollector();
    error NotCollector();
    error NotAuthorized();

    /* ================ Events ================ */

    event CollectorUpdated(address indexed collector);
    event RegistrarUpdated(address indexed registrar);
    event AccountFeeConfigSet(bytes32 indexed accountId, uint16 baseFeeBps, uint16 routedFeeBps);
    event ProtocolFeeCollected(address indexed token, uint256 amount, address indexed collector);

    /* ================ View functions ================ */

    /**
     * @notice Global fee collector address. address(0) means fees are disabled.
     */
    function collector() external view returns (address);

    /**
     * @notice Registrar address authorised to call setAccountFeeConfig (expected: KiraAccountRegistry).
     */
    function registrar() external view returns (address);

    /**
     * @notice Returns the fee configuration for a given account id.
     * @dev Returns zero bps if no config has been set for that accountId.
     * @param accountId  Account id (from `Invoice` / `ReusableVaultParams`).
     */
    function getAccountFeeConfig(bytes32 accountId) external view returns (FeeConfig memory);

    /**
     * @notice Computes the protocol fee for a specific account id.
     * @dev Returns 0 if the global collector is address(0) or the effective bps is 0.
     *      Pass `accountId == 0` when the call path does not collect a fee (value is ignored).
     * @param grossAmount  Gross amount before fee deduction.
     * @param isRouted     True if the payment involves a swap, bridge, or both.
     * @param accountId    Account id for fee lookup.
     * @return fee         The protocol fee amount.
     */
    function computeFee(uint256 grossAmount, bool isRouted, bytes32 accountId) external view returns (uint256 fee);

    /* ================ Fee collection ================ */

    /**
     * @notice Sweeps accrued fees for multiple tokens to the global collector.
     * @dev Callable only by the configured collector. Each token sweeps the full contract balance.
     *      Reverts if collector is address(0).
     * @param tokens  List of tokens to sweep. Include address(0) for native ETH.
     */
    function collectFees(IERC20[] calldata tokens) external;

    /* ================ Admin ================ */

    /**
     * @notice Sets the global fee collector address.
     * @dev Set to address(0) to disable fee collection entirely.
     * @param _collector  Address that receives all protocol fees.
     */
    function setCollector(address _collector) external;

    /**
     * @notice Sets the registrar address authorised to call setAccountFeeConfig.
     * @dev Set to address(0) to remove the registrar.
     * @param _registrar  KiraAccountRegistry contract address.
     */
    function setRegistrar(address _registrar) external;

    /**
     * @notice Sets or updates the fee configuration for a specific account id.
     * @dev Callable by the owner or the authorised registrar (KiraAccountRegistry).
     *      Max 10% (1000 bps) per tier.
     * @param accountId      Account id.
     * @param baseFeeBps     Direct-delivery fee rate.
     * @param routedFeeBps   Swap/bridge fee rate.
     */
    function setAccountFeeConfig(bytes32 accountId, uint16 baseFeeBps, uint16 routedFeeBps) external;
}
