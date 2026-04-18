// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

/**
 * @notice Protocol fee configuration.
 * @dev Exactly one fee tier applies per payment — tiers are mutually exclusive, not additive.
 *      baseFeeBps   : same-chain, no swap (direct token delivery).
 *      routedFeeBps : any payment requiring a swap, a bridge, or both.
 *      collector    : address that receives all protocol fees.
 * Fee math:
 *   Invoice and Vault both use the same deduction model:
 *   fee = grossAmountBeforeTransfer * bps / 10_000.
 *   netAmountTransferred = grossAmountBeforeTransfer - fee.
 */
struct FeeConfig {
    uint16 baseFeeBps;
    uint16 routedFeeBps;
    address collector;
}

/**
 * @author KIRA Technologies Limited
 * @notice Manages protocol fee rates, computation, and collection.
 *
 * The gateway and executor call this contract to:
 *   1. Query the current fee schedule (`feeConfig`, `getEffectiveBps`).
 *   2. Compute fees (`computeFee`).
 *   3. Collector sweeps accrued fees in batch (`collectFees`).
 *
 * Only the owner can update fee parameters.
 * The configured collector triggers fee sweeps.
 */
interface IProtocolFeeManager {
    /* ================ Errors ================ */

    error FeeTooHigh();
    error InvalidCollector();
    error NotCollector();

    /* ================ Events ================ */

    event FeeConfigUpdated(FeeConfig config);
    event ProtocolFeeCollected(address indexed token, uint256 amount, address indexed collector);

    /* ================ View functions ================ */

    /**
     * @notice Current protocol fee configuration.
     * @return The FeeConfig struct with baseFeeBps, routedFeeBps, and collector.
     */
    function feeConfig() external view returns (FeeConfig memory);

    /**
     * @notice Returns the effective fee rate for a given payment path.
     * @param isRouted True if the payment involves a swap, bridge, or both.
     * @return bps The fee rate in basis points.
     */
    function getEffectiveBps(bool isRouted) external view returns (uint256 bps);

    /**
     * @notice Computes protocol fee as a deduction from gross amount before delivery.
     * @dev fee = grossAmountBeforeTransfer * effectiveBps / 10_000.
     *      Returns 0 if collector is address(0) or effectiveBps is 0.
     * @param grossAmount Gross amount before fee deduction.
     * @param isRouted True if the payment involves a swap, bridge, or both.
     * @return fee The protocol fee amount.
     */
    function computeFee(uint256 grossAmount, bool isRouted) external view returns (uint256 fee);

    /* ================ Fee collection ================ */

    /**
     * @notice Sweeps accrued fees for multiple tokens to the configured collector.
     * @dev Callable by the configured collector. Each token sweeps full contract balance.
     *      Reverts if collector is address(0).
     * @param tokens List of tokens to sweep. Include address(0) for native token.
     */
    function collectFees(IERC20[] calldata tokens) external;

    /* ================ Admin ================ */

    /**
     * @notice Sets the protocol fee configuration.
     * @dev Max 10% (1000 bps) per tier. Set collector to address(0) to disable fees entirely.
     * @param config The new fee configuration.
     */
    function setFeeConfig(FeeConfig calldata config) external;
}
