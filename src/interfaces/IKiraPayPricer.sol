// SPDX-License-Identifier: GPL-3.0-or-later
// Adapted from Daimo's DaimoPayPricer.sol
// https://github.com/daimo-eth/sdk/tree/master/packages/contract
// Original authors: Daimo, Inc.

pragma solidity ^0.8.28;

struct PriceData {
    address token;
    uint256 priceUsd; // price of token in USD with 18 decimals
    uint256 timestamp;
    bytes signature;
}

/**
 * @author KIRA Technologies Limited
 * @notice Validates price data signature is from a trusted source.
 */
interface IKiraPayPricer {
    /* ================ Errors ================ */

    error ZeroSigner();
    error InvalidMaxPriceAge();

    /// Validate the signature of the price data comes from a trusted source.
    function validatePrice(PriceData calldata priceData) external view returns (bool);
}
