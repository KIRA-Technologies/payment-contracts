// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {Test, Vm} from "forge-std/Test.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

import {KiraReusableVaultFactory} from "../../src/core/KiraReusableVaultFactory.sol";
import {KiraReusableVault} from "../../src/core/KiraReusableVault.sol";
import {IKiraReusableVault} from "../../src/interfaces/IKiraReusableVault.sol";
import {IKiraReusableVaultFactory} from "../../src/interfaces/IKiraReusableVaultFactory.sol";
import {ReusableVaultParams} from "../../src/libraries/KiraPayTypes.sol";
import {MockERC20} from "../base/MockContracts.sol";

/// @notice Unit tests for KiraReusableVaultFactory (isolated).
contract KiraReusableVaultFactoryTest is Test {
    /* ================ State ================ */

    KiraReusableVaultFactory internal factory;
    address internal gateway = makeAddr("gateway");
    bytes32 internal constant _TEST_ACCOUNT_ID = bytes32(uint256(1));

    /* ================ Setup ================ */

    function setUp() public {
        factory = new KiraReusableVaultFactory();
        factory.setGateway(gateway);
    }

    /* ================ setGateway ================ */

    function test_setGateway_setsGateway() public view {
        assertEq(factory.GATEWAY(), gateway);
    }

    function test_constructor_deploysImplementation() public view {
        address impl = factory.IMPLEMENTATION();
        assertTrue(impl != address(0));
        assertTrue(impl.code.length > 0);
    }

    function test_setGateway_zeroGateway_reverts() public {
        KiraReusableVaultFactory freshFactory = new KiraReusableVaultFactory();
        vm.expectRevert(IKiraReusableVaultFactory.ZeroGateway.selector);
        freshFactory.setGateway(address(0));
    }

    function test_setGateway_alreadyInitialized_reverts() public {
        vm.expectRevert(IKiraReusableVaultFactory.AlreadyInitialized.selector);
        factory.setGateway(makeAddr("other"));
    }

    function test_setGateway_notDeployer_reverts() public {
        KiraReusableVaultFactory freshFactory = new KiraReusableVaultFactory();
        vm.expectRevert(IKiraReusableVaultFactory.NotDeployer.selector);
        vm.prank(makeAddr("stranger"));
        freshFactory.setGateway(gateway);
    }

    /* ================ createReusableVault ================ */

    function test_createReusableVault_deploysClone() public {
        ReusableVaultParams memory params = _makeParams(makeAddr("recipient1"));
        address predicted = factory.getReusableVaultAddress(params);

        vm.expectEmit(true, true, false, false);
        emit IKiraReusableVaultFactory.ReusableVaultCreated(predicted, keccak256(abi.encode(params)));

        IKiraReusableVault vault = factory.createReusableVault(params);

        assertEq(address(vault), predicted);
        assertTrue(address(vault).code.length > 0);
    }

    function test_createReusableVault_initializesClone() public {
        ReusableVaultParams memory params = _makeParams(makeAddr("recipient2"));
        IKiraReusableVault vault = factory.createReusableVault(params);

        bytes32 expectedHash = keccak256(abi.encode(params));
        assertEq(KiraReusableVault(payable(address(vault))).paramHash(), expectedHash);
        assertEq(KiraReusableVault(payable(address(vault))).gateway(), gateway);
    }

    function test_createReusableVault_idempotent_returnsSameAddress() public {
        ReusableVaultParams memory params = _makeParams(makeAddr("recipient3"));
        IKiraReusableVault vault1 = factory.createReusableVault(params);
        IKiraReusableVault vault2 = factory.createReusableVault(params);
        assertEq(address(vault1), address(vault2));
    }

    function test_createReusableVault_idempotent_noEmit() public {
        ReusableVaultParams memory params = _makeParams(makeAddr("recipient4"));
        factory.createReusableVault(params);

        vm.recordLogs();
        factory.createReusableVault(params);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 0, "Should not emit on second create");
    }

    function test_createReusableVault_differentParams_differentAddresses() public {
        ReusableVaultParams memory params1 = _makeParams(makeAddr("recipient5"));
        ReusableVaultParams memory params2 = _makeParams(makeAddr("recipient6"));

        IKiraReusableVault vault1 = factory.createReusableVault(params1);
        IKiraReusableVault vault2 = factory.createReusableVault(params2);

        assertTrue(address(vault1) != address(vault2));
    }

    function test_createReusableVault_clone_reverts() public {
        ReusableVaultParams memory params = _makeParams(makeAddr("recipient"));
        IKiraReusableVault vault = factory.createReusableVault(params);

        vm.expectRevert(IKiraReusableVault.AlreadyInitialized.selector);
        KiraReusableVault(payable(address(vault))).initialize(keccak256(abi.encode(params)), gateway);
    }

    function test_vault_implementation_reverts() public {
        address impl = factory.IMPLEMENTATION();

        vm.expectRevert(IKiraReusableVault.AlreadyInitialized.selector);
        KiraReusableVault(payable(impl)).initialize(bytes32(uint256(1)), gateway);
    }

    /* ================ getReusableVaultAddress ================ */

    function test_getReusableVaultAddress_matchesCreateResult() public {
        ReusableVaultParams memory params = _makeParams(makeAddr("recipient7"));
        address predicted = factory.getReusableVaultAddress(params);
        IKiraReusableVault vault = factory.createReusableVault(params);
        assertEq(predicted, address(vault));
    }

    function test_getReusableVaultAddress_beforeDeployment_codeEmpty() public {
        ReusableVaultParams memory params = _makeParams(makeAddr("unseen"));
        address predicted = factory.getReusableVaultAddress(params);
        assertEq(predicted.code.length, 0);
    }

    /* ================ Reusability property ================ */

    function test_vault_reusable_multipleSweeps() public {
        address merchant = makeAddr("merchant");
        MockERC20 token = new MockERC20("Test USDC", "tUSDC", 6);
        ReusableVaultParams memory params = ReusableVaultParams({
            toChainId: block.chainid,
            accountId: _TEST_ACCOUNT_ID,
            toToken: IERC20(address(token)),
            toAddress: merchant,
            refundAddress: FIXED_REFUND,
            finalCallData: "",
            expiresAt: block.timestamp + 1 hours
        });

        IKiraReusableVault vault = factory.createReusableVault(params);
        token.mint(address(vault), 1000e6);

        vm.prank(gateway);
        uint256 firstSweep =
            KiraReusableVault(payable(address(vault))).sweep(params, IERC20(address(token)), payable(merchant), 400e6);
        assertEq(firstSweep, 400e6);
        assertEq(token.balanceOf(merchant), 400e6);
        assertEq(token.balanceOf(address(vault)), 600e6);

        vm.prank(gateway);
        uint256 secondSweep =
            KiraReusableVault(payable(address(vault))).sweep(params, IERC20(address(token)), payable(merchant), 600e6);
        assertEq(secondSweep, 600e6);
        assertEq(token.balanceOf(merchant), 1000e6);
        assertEq(token.balanceOf(address(vault)), 0);
    }

    /* ================ Fuzz ================ */

    function testFuzz_createReusableVault_deterministicAddress(address toAddress, uint256 expiresAt) public {
        vm.assume(toAddress != address(0));
        vm.assume(expiresAt > block.timestamp);
        address fixedToken = address(0x1234);
        address fixedRefund = address(0x5678);

        ReusableVaultParams memory params = ReusableVaultParams({
            toChainId: block.chainid,
            accountId: _TEST_ACCOUNT_ID,
            toToken: IERC20(fixedToken),
            toAddress: toAddress,
            refundAddress: fixedRefund,
            finalCallData: "",
            expiresAt: expiresAt
        });

        address predicted = factory.getReusableVaultAddress(params);
        IKiraReusableVault vault = factory.createReusableVault(params);

        assertEq(predicted, address(vault));
    }

    /* ================ Helpers ================ */

    address internal constant FIXED_TOKEN = address(0xAAAA);
    address internal constant FIXED_REFUND = address(0xBBBB);

    function _makeParams(address recipient) internal view returns (ReusableVaultParams memory) {
        return ReusableVaultParams({
            toChainId: block.chainid,
            accountId: _TEST_ACCOUNT_ID,
            toToken: IERC20(FIXED_TOKEN),
            toAddress: recipient,
            refundAddress: FIXED_REFUND,
            finalCallData: "",
            expiresAt: block.timestamp + 1 hours
        });
    }
}
