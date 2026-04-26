// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {ECDSA} from "openzeppelin-contracts/contracts/utils/cryptography/ECDSA.sol";
import {MessageHashUtils} from "openzeppelin-contracts/contracts/utils/cryptography/MessageHashUtils.sol";

import {KiraPayPricer} from "../../src/core/KiraPayPricer.sol";
import {IKiraPayPricer, PriceData} from "../../src/interfaces/IKiraPayPricer.sol";

/// @notice Unit tests for KiraPayPricer.
contract KiraPayPricerTest is Test {
    using MessageHashUtils for bytes32;

    /* ================ State ================ */

    uint256 internal constant SIGNER_PK = 0xDEADBEEF01234567890ABCDEF;
    address internal signerAddr;

    uint256 internal constant MAX_PRICE_AGE = 5 minutes;

    KiraPayPricer internal pricer;
    address internal token;

    /* ================ Setup ================ */

    function setUp() public {
        // Start at a realistic timestamp so subtracting MAX_PRICE_AGE doesn't underflow.
        vm.warp(block.timestamp + 10_000);
        signerAddr = vm.addr(SIGNER_PK);
        pricer = new KiraPayPricer(signerAddr, MAX_PRICE_AGE);
        token = makeAddr("token");
    }

    /* ================ Constructor ================ */

    function test_constructor_setsImmutables() public view {
        assertEq(pricer.TRUSTED_SIGNER(), signerAddr);
        assertEq(pricer.MAX_PRICE_AGE(), MAX_PRICE_AGE);
    }

    function test_constructor_zeroSigner_reverts() public {
        vm.expectRevert(IKiraPayPricer.ZeroSigner.selector);
        new KiraPayPricer(address(0), MAX_PRICE_AGE);
    }

    function test_constructor_zeroMaxPriceAge_reverts() public {
        vm.expectRevert(IKiraPayPricer.InvalidMaxPriceAge.selector);
        new KiraPayPricer(signerAddr, 0);
    }

    /* ================ validatePrice — happy path ================ */

    function test_validatePrice_validSignature_returnsTrue() public view {
        PriceData memory pd = _makePriceData(token, 1e18, block.timestamp);
        assertTrue(pricer.validatePrice(pd));
    }

    function test_validatePrice_atAgeLimit_returnsTrue() public view {
        // timestamp such that block.timestamp == timestamp + maxPriceAge (boundary: still valid)
        uint256 ts = block.timestamp - MAX_PRICE_AGE;
        PriceData memory pd = _makePriceData(token, 1e18, ts);
        assertTrue(pricer.validatePrice(pd));
    }

    function test_validatePrice_differentPrices_eachValid() public view {
        PriceData memory pd1 = _makePriceData(token, 1e18, block.timestamp);
        PriceData memory pd2 = _makePriceData(token, 3000e18, block.timestamp);
        assertTrue(pricer.validatePrice(pd1));
        assertTrue(pricer.validatePrice(pd2));
    }

    /* ================ validatePrice — stale price ================ */

    function test_validatePrice_staleByOne_returnsFalse() public view {
        uint256 ts = block.timestamp - MAX_PRICE_AGE - 1;
        PriceData memory pd = _makePriceData(token, 1e18, ts);
        assertFalse(pricer.validatePrice(pd));
    }

    function test_validatePrice_farFutureTimestamp_afterWarp() public {
        uint256 ts = block.timestamp;
        PriceData memory pd = _makePriceData(token, 1e18, ts);
        // Warp past the max age
        vm.warp(block.timestamp + MAX_PRICE_AGE + 1);
        assertFalse(pricer.validatePrice(pd));
    }

    /* ================ validatePrice — wrong signer ================ */

    function test_validatePrice_wrongSigner_returnsFalse() public view {
        uint256 wrongPk = 0xBADBAD;
        bytes memory sig = _signWith(wrongPk, token, 1e18, block.timestamp);
        PriceData memory pd = PriceData({token: token, priceUsd: 1e18, timestamp: block.timestamp, signature: sig});
        assertFalse(pricer.validatePrice(pd));
    }

    /* ================ validatePrice — tampered fields ================ */

    function test_validatePrice_tamperedToken_returnsFalse() public {
        PriceData memory pd = _makePriceData(token, 1e18, block.timestamp);
        // Replace token with a different address — signature no longer matches
        pd.token = makeAddr("differentToken");
        assertFalse(pricer.validatePrice(pd));
    }

    function test_validatePrice_tamperedPrice_returnsFalse() public view {
        PriceData memory pd = _makePriceData(token, 1e18, block.timestamp);
        pd.priceUsd = 2e18; // tamper price
        assertFalse(pricer.validatePrice(pd));
    }

    function test_validatePrice_tamperedTimestamp_returnsFalse() public view {
        PriceData memory pd = _makePriceData(token, 1e18, block.timestamp);
        pd.timestamp = block.timestamp - 1; // timestamp off by one
        assertFalse(pricer.validatePrice(pd));
    }

    function test_validatePrice_wrongChainId_returnsFalse() public {
        // Sign with a different chain ID embedded in the hash
        uint256 ts = block.timestamp;
        uint256 wrongChainId = block.chainid + 1;
        bytes32 hash = keccak256(abi.encodePacked(address(pricer), token, uint256(1e18), ts, wrongChainId));
        bytes32 ethHash = hash.toEthSignedMessageHash();
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(SIGNER_PK, ethHash);
        PriceData memory pd =
            PriceData({token: token, priceUsd: 1e18, timestamp: ts, signature: abi.encodePacked(r, s, v)});
        // The pricer uses block.chainid, not the wrong one — signature mismatch
        assertFalse(pricer.validatePrice(pd));
    }

    /* ================ validatePrice — wrong pricer address in hash ================ */

    function test_validatePrice_signedWithDifferentPricer_returnsFalse() public {
        address otherPricer = makeAddr("otherPricer");
        uint256 ts = block.timestamp;
        bytes32 hash = keccak256(abi.encodePacked(otherPricer, token, uint256(1e18), ts, block.chainid));
        bytes32 ethHash = hash.toEthSignedMessageHash();
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(SIGNER_PK, ethHash);
        PriceData memory pd =
            PriceData({token: token, priceUsd: 1e18, timestamp: ts, signature: abi.encodePacked(r, s, v)});
        assertFalse(pricer.validatePrice(pd));
    }

    /* ================ Fuzz tests ================ */

    /// @notice Fuzz the staleness boundary: timestamp at or before boundary is valid,
    ///         after is invalid.
    function testFuzz_validatePrice_staleness(uint40 elapsed) public {
        vm.assume(elapsed > 0 && elapsed <= 2 * MAX_PRICE_AGE + 100);
        uint256 ts = block.timestamp - elapsed;
        PriceData memory pd = _makePriceData(token, 1e18, ts);
        bool expected = elapsed <= MAX_PRICE_AGE;
        assertEq(pricer.validatePrice(pd), expected);
    }

    /// @notice Any valid price should be accepted regardless of magnitude.
    function testFuzz_validatePrice_anyValidPrice(uint256 priceUsd) public view {
        vm.assume(priceUsd > 0);
        PriceData memory pd = _makePriceData(token, priceUsd, block.timestamp);
        assertTrue(pricer.validatePrice(pd));
    }

    /// @notice Random (r, s) pairs must never be accepted as valid.
    ///         If OZ ECDSA rejects a malformed signature, it must be one of the expected ECDSA errors.
    function testFuzz_validatePrice_tamperedSignature(bytes32 r, bytes32 s) public {
        // Keep s in the valid lower-half range; v=27 is always valid.
        vm.assume(uint256(s) > 0);
        vm.assume(uint256(s) <= 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0);

        bytes memory sig = abi.encodePacked(r, s, uint8(27));
        PriceData memory pd = PriceData({token: token, priceUsd: 1e18, timestamp: block.timestamp, signature: sig});

        // Returning true is never acceptable for tampered signatures.
        // Reverts are acceptable only if they are known ECDSA validation errors.
        try pricer.validatePrice(pd) returns (bool valid) {
            assertFalse(valid);
        } catch (bytes memory err) {
            assertGe(err.length, 4);
            bytes4 selector;
            assembly ("memory-safe") {
                selector := mload(add(err, 0x20))
            }
            bool isExpectedEcdsaError = selector == ECDSA.ECDSAInvalidSignature.selector;
            assertTrue(isExpectedEcdsaError, "unexpected revert type");
        }
    }

    /* ================ Helpers ================ */

    function _makePriceData(address _token, uint256 priceUsd, uint256 ts) internal view returns (PriceData memory) {
        return PriceData({
            token: _token, priceUsd: priceUsd, timestamp: ts, signature: _signWith(SIGNER_PK, _token, priceUsd, ts)
        });
    }

    function _signWith(uint256 pk, address _token, uint256 priceUsd, uint256 ts) internal view returns (bytes memory) {
        bytes32 hash = keccak256(abi.encodePacked(address(pricer), _token, priceUsd, ts, block.chainid));
        bytes32 ethHash = hash.toEthSignedMessageHash();
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, ethHash);
        return abi.encodePacked(r, s, v);
    }
}
