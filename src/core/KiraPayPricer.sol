// SPDX-License-Identifier: GPL-3.0-or-later
// Adapted from Daimo's DaimoPayPricer.sol
// https://github.com/daimo-eth/sdk/tree/master/packages/contract
// Original authors: Daimo, Inc.

pragma solidity ^0.8.28;

import {ECDSA} from "openzeppelin-contracts/contracts/utils/cryptography/ECDSA.sol";
import {MessageHashUtils} from "openzeppelin-contracts/contracts/utils/cryptography/MessageHashUtils.sol";
import {IKiraPayPricer, PriceData} from "../interfaces/IKiraPayPricer.sol";

/**
 * @author KIRA Technologies Limited
 * @notice Validates price data signatures from a trusted signer.
 */
contract KiraPayPricer is IKiraPayPricer {
    using ECDSA for bytes32;
    using MessageHashUtils for bytes32;

    /* ================ State ================ */

    /// @notice The trusted signer address that signs price data
    address public immutable trustedSigner;

    /// @notice Maximum age of price data in seconds before it's considered stale
    uint256 public immutable maxPriceAge;

    constructor(address _trustedSigner, uint256 _maxPriceAge) {
        require(_trustedSigner != address(0), ZeroSigner());
        require(_maxPriceAge > 0, InvalidMaxPriceAge());
        trustedSigner = _trustedSigner;
        maxPriceAge = _maxPriceAge;
    }

    /// @inheritdoc IKiraPayPricer
    function validatePrice(PriceData calldata priceData) external view returns (bool) {
        // Check that the price is not stale
        if (block.timestamp > priceData.timestamp + maxPriceAge) {
            return false;
        }

        // Create the message hash from the price data.
        bytes32 messageHash = keccak256(
            abi.encodePacked(address(this), priceData.token, priceData.priceUsd, priceData.timestamp, block.chainid)
        );

        // Convert to Ethereum signed message hash (EIP-191)
        bytes32 ethSignedMessageHash = messageHash.toEthSignedMessageHash();

        // Recover the signer from the signature
        address recoveredSigner = ethSignedMessageHash.recover(priceData.signature);

        // Verify the recovered signer matches the trusted signer
        return recoveredSigner == trustedSigner;
    }
}
