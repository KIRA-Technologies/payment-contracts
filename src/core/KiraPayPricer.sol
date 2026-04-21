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
    address public immutable TRUSTED_SIGNER;

    /// @notice Maximum age of price data in seconds before it's considered stale
    uint256 public immutable MAX_PRICE_AGE;

    constructor(address _trustedSigner, uint256 _maxPriceAge) {
        require(_trustedSigner != address(0), ZeroSigner());
        require(_maxPriceAge > 0, InvalidMaxPriceAge());
        TRUSTED_SIGNER = _trustedSigner;
        MAX_PRICE_AGE = _maxPriceAge;
    }

    /// @inheritdoc IKiraPayPricer
    function validatePrice(PriceData calldata priceData) external view returns (bool) {
        if (block.timestamp > priceData.timestamp + MAX_PRICE_AGE) {
            return false;
        }

        address _token = priceData.token;
        uint256 _priceUsd = priceData.priceUsd;
        uint256 _timestamp = priceData.timestamp;
        bytes32 messageHash;
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            mstore(ptr, shl(96, address()))
            mstore(add(ptr, 0x14), shl(96, _token))
            mstore(add(ptr, 0x28), _priceUsd)
            mstore(add(ptr, 0x48), _timestamp)
            mstore(add(ptr, 0x68), chainid())
            messageHash := keccak256(ptr, 0x88)
        }

        bytes32 ethSignedMessageHash = messageHash.toEthSignedMessageHash();
        address recoveredSigner = ethSignedMessageHash.recover(priceData.signature);
        return recoveredSigner == TRUSTED_SIGNER;
    }
}
