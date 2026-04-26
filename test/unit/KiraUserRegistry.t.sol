// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "openzeppelin-contracts/contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {KiraUserRegistry} from "../../src/core/KiraUserRegistry.sol";
import {IKiraUserRegistry, UserData, UserStatus} from "../../src/interfaces/IKiraUserRegistry.sol";
import {ProtocolFeeManager} from "../../src/core/ProtocolFeeManager.sol";
import {IProtocolFeeManager, FeeConfig} from "../../src/interfaces/IProtocolFeeManager.sol";

/// @notice Unit tests for KiraUserRegistry (UUPS proxy, isolated from full stack).
contract KiraUserRegistryTest is Test {
    /* ================ Constants ================ */

    bytes32 internal constant USER_ID = bytes32(uint256(0xDEAD));
    bytes32 internal constant USER_ID_2 = bytes32(uint256(0xBEEF));

    address internal constant OWNER = address(0xAA01);
    address internal constant FEE_COLLECTOR = address(0xAA02);
    address internal constant USER_WALLET = address(0xBB01);
    address internal constant RECIPIENT = address(0xBB02);
    address internal constant CHAIN_TOKEN = address(0xCC01);
    uint256 internal constant CHAIN_ID = 8453;
    uint16 internal constant BASE_FEE_BPS = 30;
    uint16 internal constant ROUTED_FEE_BPS = 50;
    uint16 internal constant MAX_FEE_BPS = 1000;

    /* ================ State ================ */

    KiraUserRegistry internal impl;
    KiraUserRegistry internal registry;
    ProtocolFeeManager internal feeManager;

    /* ================ Setup ================ */

    function setUp() public {
        feeManager = new ProtocolFeeManager(OWNER, FEE_COLLECTOR);

        impl = new KiraUserRegistry();
        bytes memory initData =
            abi.encodeCall(KiraUserRegistry.initialize, (OWNER, IProtocolFeeManager(address(feeManager))));
        ERC1967Proxy proxy = new ERC1967Proxy(address(impl), initData);
        registry = KiraUserRegistry(address(proxy));

        vm.prank(OWNER);
        feeManager.setRegistrar(address(registry));
    }

    /* ================ Helpers ================ */

    function _addDefaultUser() internal {
        vm.prank(OWNER);
        registry.addUser(USER_ID, USER_WALLET, RECIPIENT, CHAIN_TOKEN, CHAIN_ID, BASE_FEE_BPS, ROUTED_FEE_BPS);
    }

    function _getUser(bytes32 userId) internal returns (UserData memory) {
        vm.prank(OWNER);
        return registry.getUser(userId);
    }

    /* ================ initialize ================ */

    function test_initialize_setsOwner() public view {
        assertEq(registry.owner(), OWNER);
    }

    function test_initialize_setsFeeManager() public view {
        assertEq(address(registry.feeManager()), address(feeManager));
    }

    function test_initialize_zeroFeeManager_reverts() public {
        KiraUserRegistry freshImpl = new KiraUserRegistry();
        bytes memory initData = abi.encodeCall(KiraUserRegistry.initialize, (OWNER, IProtocolFeeManager(address(0))));
        vm.expectRevert(IKiraUserRegistry.ZeroAddress.selector);
        new ERC1967Proxy(address(freshImpl), initData);
    }

    function test_initialize_impl_disablesInitializers() public {
        vm.expectRevert();
        impl.initialize(OWNER, IProtocolFeeManager(address(feeManager)));
    }

    function test_initialize_proxy_rejectsDoubleInit() public {
        vm.expectRevert();
        registry.initialize(OWNER, IProtocolFeeManager(address(feeManager)));
    }

    /* ================ addUser ================ */

    function test_addUser_setsAllFields() public {
        _addDefaultUser();

        UserData memory d = _getUser(USER_ID);
        assertEq(d.userWalletAddr, USER_WALLET);
        assertEq(d.recipient, RECIPIENT);
        assertEq(d.chainToken, CHAIN_TOKEN);
        assertEq(d.chainId, CHAIN_ID);
        assertEq(d.baseFeeBps, BASE_FEE_BPS);
        assertEq(d.routedFeeBps, ROUTED_FEE_BPS);
        assertEq(uint8(d.status), uint8(UserStatus.Active));
        assertEq(d.createdAt, block.timestamp);
    }

    function test_addUser_createdAtMatchesBlockTimestamp() public {
        vm.warp(12345);
        _addDefaultUser();
        assertEq(_getUser(USER_ID).createdAt, 12345);
    }

    function test_addUser_isActiveAfterAdd() public {
        _addDefaultUser();
        assertTrue(registry.isActive(USER_ID));
    }

    function test_addUser_syncsFeeConfigToFeeManager() public {
        _addDefaultUser();
        FeeConfig memory fc = feeManager.getUserFeeConfig(USER_ID);
        assertEq(fc.baseFeeBps, BASE_FEE_BPS);
        assertEq(fc.routedFeeBps, ROUTED_FEE_BPS);
    }

    function test_addUser_emitsUserAdded() public {
        vm.prank(OWNER);
        vm.expectEmit(true, true, false, true);
        emit IKiraUserRegistry.UserAdded(USER_ID, USER_WALLET, RECIPIENT, CHAIN_ID, CHAIN_TOKEN);
        registry.addUser(USER_ID, USER_WALLET, RECIPIENT, CHAIN_TOKEN, CHAIN_ID, BASE_FEE_BPS, ROUTED_FEE_BPS);
    }

    function test_addUser_zeroUserId_reverts() public {
        vm.prank(OWNER);
        vm.expectRevert(IKiraUserRegistry.ZeroUserId.selector);
        registry.addUser(bytes32(0), USER_WALLET, RECIPIENT, CHAIN_TOKEN, CHAIN_ID, BASE_FEE_BPS, ROUTED_FEE_BPS);
    }

    function test_addUser_zeroWallet_reverts() public {
        vm.prank(OWNER);
        vm.expectRevert(IKiraUserRegistry.ZeroAddress.selector);
        registry.addUser(USER_ID, address(0), RECIPIENT, CHAIN_TOKEN, CHAIN_ID, BASE_FEE_BPS, ROUTED_FEE_BPS);
    }

    function test_addUser_zeroRecipient_reverts() public {
        vm.prank(OWNER);
        vm.expectRevert(IKiraUserRegistry.ZeroAddress.selector);
        registry.addUser(USER_ID, USER_WALLET, address(0), CHAIN_TOKEN, CHAIN_ID, BASE_FEE_BPS, ROUTED_FEE_BPS);
    }

    function test_addUser_zeroChainId_reverts() public {
        vm.prank(OWNER);
        vm.expectRevert(IKiraUserRegistry.ZeroChainId.selector);
        registry.addUser(USER_ID, USER_WALLET, RECIPIENT, CHAIN_TOKEN, 0, BASE_FEE_BPS, ROUTED_FEE_BPS);
    }

    function test_addUser_baseFeeTooHigh_reverts() public {
        vm.prank(OWNER);
        vm.expectRevert(IKiraUserRegistry.FeeTooHigh.selector);
        registry.addUser(USER_ID, USER_WALLET, RECIPIENT, CHAIN_TOKEN, CHAIN_ID, MAX_FEE_BPS + 1, ROUTED_FEE_BPS);
    }

    function test_addUser_routedFeeTooHigh_reverts() public {
        vm.prank(OWNER);
        vm.expectRevert(IKiraUserRegistry.FeeTooHigh.selector);
        registry.addUser(USER_ID, USER_WALLET, RECIPIENT, CHAIN_TOKEN, CHAIN_ID, BASE_FEE_BPS, MAX_FEE_BPS + 1);
    }

    function test_addUser_maxFees_accepted() public {
        vm.prank(OWNER);
        registry.addUser(USER_ID, USER_WALLET, RECIPIENT, CHAIN_TOKEN, CHAIN_ID, MAX_FEE_BPS, MAX_FEE_BPS);

        UserData memory d = _getUser(USER_ID);
        assertEq(d.baseFeeBps, MAX_FEE_BPS);
        assertEq(d.routedFeeBps, MAX_FEE_BPS);
    }

    function test_addUser_zeroChainToken_accepted() public {
        // address(0) is valid and signals native ETH as chain token
        vm.prank(OWNER);
        registry.addUser(USER_ID, USER_WALLET, RECIPIENT, address(0), CHAIN_ID, BASE_FEE_BPS, ROUTED_FEE_BPS);
        assertEq(_getUser(USER_ID).chainToken, address(0));
    }

    function test_addUser_duplicate_reverts() public {
        _addDefaultUser();
        vm.prank(OWNER);
        vm.expectRevert(IKiraUserRegistry.UserAlreadyExists.selector);
        registry.addUser(USER_ID, USER_WALLET, RECIPIENT, CHAIN_TOKEN, CHAIN_ID, BASE_FEE_BPS, ROUTED_FEE_BPS);
    }

    function test_addUser_notOwner_reverts() public {
        vm.prank(makeAddr("stranger"));
        vm.expectRevert();
        registry.addUser(USER_ID, USER_WALLET, RECIPIENT, CHAIN_TOKEN, CHAIN_ID, BASE_FEE_BPS, ROUTED_FEE_BPS);
    }

    function test_addUser_multipleDistinctUsers() public {
        _addDefaultUser();
        vm.prank(OWNER);
        registry.addUser(USER_ID_2, makeAddr("w2"), makeAddr("r2"), address(0), 1, 10, 20);

        assertTrue(registry.isActive(USER_ID));
        assertTrue(registry.isActive(USER_ID_2));

        assertEq(_getUser(USER_ID).userWalletAddr, USER_WALLET);
        assertEq(_getUser(USER_ID_2).userWalletAddr, makeAddr("w2"));
    }

    /* ================ updateUserStatus ================ */

    function test_updateUserStatus_toDeactivated() public {
        _addDefaultUser();
        vm.prank(OWNER);
        registry.updateUserStatus(USER_ID, UserStatus.Deactivated);

        assertFalse(registry.isActive(USER_ID));
        assertEq(uint8(_getUser(USER_ID).status), uint8(UserStatus.Deactivated));
    }

    function test_updateUserStatus_toSuspended() public {
        _addDefaultUser();
        vm.prank(OWNER);
        registry.updateUserStatus(USER_ID, UserStatus.Suspended);
        assertFalse(registry.isActive(USER_ID));
    }

    function test_updateUserStatus_toPendingKycKyb() public {
        _addDefaultUser();
        vm.prank(OWNER);
        registry.updateUserStatus(USER_ID, UserStatus.PendingKycKyb);
        assertFalse(registry.isActive(USER_ID));
    }

    function test_updateUserStatus_reactivation() public {
        _addDefaultUser();
        vm.prank(OWNER);
        registry.updateUserStatus(USER_ID, UserStatus.Deactivated);
        assertFalse(registry.isActive(USER_ID));

        vm.prank(OWNER);
        registry.updateUserStatus(USER_ID, UserStatus.Active);
        assertTrue(registry.isActive(USER_ID));
    }

    function test_updateUserStatus_emitsEvent() public {
        _addDefaultUser();
        vm.prank(OWNER);
        vm.expectEmit(true, false, false, true);
        emit IKiraUserRegistry.UserStatusUpdated(USER_ID, UserStatus.Suspended);
        registry.updateUserStatus(USER_ID, UserStatus.Suspended);
    }

    function test_updateUserStatus_userNotFound_reverts() public {
        vm.prank(OWNER);
        vm.expectRevert(IKiraUserRegistry.UserNotFound.selector);
        registry.updateUserStatus(bytes32(uint256(0xDEADDEAD)), UserStatus.Active);
    }

    function test_updateUserStatus_notOwner_reverts() public {
        _addDefaultUser();
        vm.prank(makeAddr("stranger"));
        vm.expectRevert();
        registry.updateUserStatus(USER_ID, UserStatus.Deactivated);
    }

    /* ================ updateUserFees ================ */

    function test_updateUserFees_updatesStoredFees() public {
        _addDefaultUser();
        vm.prank(OWNER);
        registry.updateUserFees(USER_ID, 100, 200);

        UserData memory d = _getUser(USER_ID);
        assertEq(d.baseFeeBps, 100);
        assertEq(d.routedFeeBps, 200);
    }

    function test_updateUserFees_syncsFeeManager() public {
        _addDefaultUser();
        vm.prank(OWNER);
        registry.updateUserFees(USER_ID, 75, 150);

        FeeConfig memory fc = feeManager.getUserFeeConfig(USER_ID);
        assertEq(fc.baseFeeBps, 75);
        assertEq(fc.routedFeeBps, 150);
    }

    function test_updateUserFees_emitsEvent() public {
        _addDefaultUser();
        vm.prank(OWNER);
        vm.expectEmit(true, false, false, true);
        emit IKiraUserRegistry.UserFeesUpdated(USER_ID, 100, 200);
        registry.updateUserFees(USER_ID, 100, 200);
    }

    function test_updateUserFees_zeroFees_accepted() public {
        _addDefaultUser();
        vm.prank(OWNER);
        registry.updateUserFees(USER_ID, 0, 0);

        UserData memory d = _getUser(USER_ID);
        assertEq(d.baseFeeBps, 0);
        assertEq(d.routedFeeBps, 0);
    }

    function test_updateUserFees_maxFees_accepted() public {
        _addDefaultUser();
        vm.prank(OWNER);
        registry.updateUserFees(USER_ID, MAX_FEE_BPS, MAX_FEE_BPS);

        UserData memory d = _getUser(USER_ID);
        assertEq(d.baseFeeBps, MAX_FEE_BPS);
        assertEq(d.routedFeeBps, MAX_FEE_BPS);
    }

    function test_updateUserFees_baseFeeTooHigh_reverts() public {
        _addDefaultUser();
        vm.prank(OWNER);
        vm.expectRevert(IKiraUserRegistry.FeeTooHigh.selector);
        registry.updateUserFees(USER_ID, MAX_FEE_BPS + 1, 0);
    }

    function test_updateUserFees_routedFeeTooHigh_reverts() public {
        _addDefaultUser();
        vm.prank(OWNER);
        vm.expectRevert(IKiraUserRegistry.FeeTooHigh.selector);
        registry.updateUserFees(USER_ID, 0, MAX_FEE_BPS + 1);
    }

    function test_updateUserFees_userNotFound_reverts() public {
        vm.prank(OWNER);
        vm.expectRevert(IKiraUserRegistry.UserNotFound.selector);
        registry.updateUserFees(bytes32(uint256(0xDEADDEAD)), 0, 0);
    }

    function test_updateUserFees_notOwner_reverts() public {
        _addDefaultUser();
        vm.prank(makeAddr("stranger"));
        vm.expectRevert();
        registry.updateUserFees(USER_ID, 100, 200);
    }

    function test_updateUserFees_doesNotAffectStatus() public {
        _addDefaultUser();
        vm.prank(OWNER);
        registry.updateUserFees(USER_ID, 100, 200);
        assertEq(uint8(_getUser(USER_ID).status), uint8(UserStatus.Active));
    }

    /* ================ updateUserConfig ================ */

    function test_updateUserConfig_updatesAllFields() public {
        _addDefaultUser();
        address newWallet = makeAddr("newWallet");
        address newRecipient = makeAddr("newRecipient");
        address newToken = makeAddr("newToken");
        uint256 newChainId = 1;

        vm.prank(USER_WALLET);
        registry.updateUserConfig(USER_ID, newWallet, newRecipient, newToken, newChainId);

        UserData memory d = _getUser(USER_ID);
        assertEq(d.userWalletAddr, newWallet);
        assertEq(d.recipient, newRecipient);
        assertEq(d.chainToken, newToken);
        assertEq(d.chainId, newChainId);
    }

    function test_updateUserConfig_preservesFeeAndStatus() public {
        _addDefaultUser();
        vm.prank(USER_WALLET);
        registry.updateUserConfig(USER_ID, makeAddr("w2"), makeAddr("r2"), address(0), 1);

        UserData memory d = _getUser(USER_ID);
        assertEq(d.baseFeeBps, BASE_FEE_BPS);
        assertEq(d.routedFeeBps, ROUTED_FEE_BPS);
        assertEq(uint8(d.status), uint8(UserStatus.Active));
        assertEq(d.createdAt, block.timestamp);
    }

    function test_updateUserConfig_emitsEvent() public {
        _addDefaultUser();
        address newWallet = makeAddr("newWallet");
        address newRecipient = makeAddr("newRecipient");
        address newToken = makeAddr("newToken");
        uint256 newChainId = 1;

        vm.prank(USER_WALLET);
        vm.expectEmit(true, false, false, true);
        emit IKiraUserRegistry.UserConfigUpdated(USER_ID, newWallet, newRecipient, newToken, newChainId);
        registry.updateUserConfig(USER_ID, newWallet, newRecipient, newToken, newChainId);
    }

    function test_updateUserConfig_newWalletCanCallAgain() public {
        _addDefaultUser();
        address newWallet = makeAddr("newWallet");

        vm.prank(USER_WALLET);
        registry.updateUserConfig(USER_ID, newWallet, RECIPIENT, CHAIN_TOKEN, CHAIN_ID);

        address newerWallet = makeAddr("newerWallet");
        vm.prank(newWallet);
        registry.updateUserConfig(USER_ID, newerWallet, RECIPIENT, CHAIN_TOKEN, CHAIN_ID);

        assertEq(_getUser(USER_ID).userWalletAddr, newerWallet);
    }

    function test_updateUserConfig_oldWalletCannotCallAfterChange() public {
        _addDefaultUser();
        address newWallet = makeAddr("newWallet");

        vm.prank(USER_WALLET);
        registry.updateUserConfig(USER_ID, newWallet, RECIPIENT, CHAIN_TOKEN, CHAIN_ID);

        vm.prank(USER_WALLET);
        vm.expectRevert(IKiraUserRegistry.NotAuthorized.selector);
        registry.updateUserConfig(USER_ID, makeAddr("other"), RECIPIENT, CHAIN_TOKEN, CHAIN_ID);
    }

    function test_updateUserConfig_notAuthorized_reverts() public {
        _addDefaultUser();
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(IKiraUserRegistry.NotAuthorized.selector);
        registry.updateUserConfig(USER_ID, makeAddr("w"), makeAddr("r"), address(0), 1);
    }

    function test_updateUserConfig_ownerCannotBypassWalletCheck() public {
        // onlyOwner does NOT exempt from the wallet check; ownership is separate from identity
        _addDefaultUser();
        vm.prank(OWNER);
        vm.expectRevert(IKiraUserRegistry.NotAuthorized.selector);
        registry.updateUserConfig(USER_ID, makeAddr("w"), makeAddr("r"), address(0), 1);
    }

    function test_updateUserConfig_zeroNewWallet_reverts() public {
        _addDefaultUser();
        vm.prank(USER_WALLET);
        vm.expectRevert(IKiraUserRegistry.ZeroAddress.selector);
        registry.updateUserConfig(USER_ID, address(0), RECIPIENT, CHAIN_TOKEN, CHAIN_ID);
    }

    function test_updateUserConfig_zeroNewRecipient_reverts() public {
        _addDefaultUser();
        vm.prank(USER_WALLET);
        vm.expectRevert(IKiraUserRegistry.ZeroAddress.selector);
        registry.updateUserConfig(USER_ID, USER_WALLET, address(0), CHAIN_TOKEN, CHAIN_ID);
    }

    function test_updateUserConfig_zeroChainId_reverts() public {
        _addDefaultUser();
        vm.prank(USER_WALLET);
        vm.expectRevert(IKiraUserRegistry.ZeroChainId.selector);
        registry.updateUserConfig(USER_ID, USER_WALLET, RECIPIENT, CHAIN_TOKEN, 0);
    }

    function test_updateUserConfig_userNotFound_reverts() public {
        vm.prank(USER_WALLET);
        vm.expectRevert(IKiraUserRegistry.UserNotFound.selector);
        registry.updateUserConfig(bytes32(uint256(0xDEADDEAD)), USER_WALLET, RECIPIENT, CHAIN_TOKEN, CHAIN_ID);
    }

    function test_updateUserConfig_zeroChainToken_accepted() public {
        _addDefaultUser();
        vm.prank(USER_WALLET);
        registry.updateUserConfig(USER_ID, USER_WALLET, RECIPIENT, address(0), CHAIN_ID);
        assertEq(_getUser(USER_ID).chainToken, address(0));
    }

    /* ================ getUser ================ */

    function test_getUser_returnsFullData() public {
        _addDefaultUser();
        UserData memory d = _getUser(USER_ID);

        assertEq(d.userWalletAddr, USER_WALLET);
        assertEq(d.recipient, RECIPIENT);
        assertEq(d.chainToken, CHAIN_TOKEN);
        assertEq(d.chainId, CHAIN_ID);
        assertEq(d.baseFeeBps, BASE_FEE_BPS);
        assertEq(d.routedFeeBps, ROUTED_FEE_BPS);
        assertEq(uint8(d.status), uint8(UserStatus.Active));
    }

    function test_getUser_unknownUser_returnsZeroStruct() public {
        UserData memory d = _getUser(bytes32(uint256(0xDEADDEAD)));
        assertEq(d.userWalletAddr, address(0));
        assertEq(d.chainId, 0);
        assertEq(d.baseFeeBps, 0);
        assertEq(d.routedFeeBps, 0);
    }

    function test_getUser_notOwner_reverts() public {
        _addDefaultUser();
        vm.prank(makeAddr("stranger"));
        vm.expectRevert();
        registry.getUser(USER_ID);
    }

    /* ================ isActive ================ */

    function test_isActive_activeUser_returnsTrue() public {
        _addDefaultUser();
        assertTrue(registry.isActive(USER_ID));
    }

    function test_isActive_unknownUser_returnsFalse() public view {
        assertFalse(registry.isActive(bytes32(uint256(0xDEADDEAD))));
    }

    function test_isActive_deactivated_returnsFalse() public {
        _addDefaultUser();
        vm.prank(OWNER);
        registry.updateUserStatus(USER_ID, UserStatus.Deactivated);
        assertFalse(registry.isActive(USER_ID));
    }

    function test_isActive_suspended_returnsFalse() public {
        _addDefaultUser();
        vm.prank(OWNER);
        registry.updateUserStatus(USER_ID, UserStatus.Suspended);
        assertFalse(registry.isActive(USER_ID));
    }

    function test_isActive_pendingKycKyb_returnsFalse() public {
        _addDefaultUser();
        vm.prank(OWNER);
        registry.updateUserStatus(USER_ID, UserStatus.PendingKycKyb);
        assertFalse(registry.isActive(USER_ID));
    }

    function test_isActive_callableByAnyone() public {
        // isActive has no access restriction — any address can query it
        _addDefaultUser();
        vm.prank(makeAddr("anyone"));
        assertTrue(registry.isActive(USER_ID));
    }

    /* ================ UUPS upgrade ================ */

    function test_upgrade_ownerCanUpgrade() public {
        KiraUserRegistry newImpl = new KiraUserRegistry();
        vm.prank(OWNER);
        registry.upgradeToAndCall(address(newImpl), "");
    }

    function test_upgrade_notOwner_reverts() public {
        KiraUserRegistry newImpl = new KiraUserRegistry();
        vm.prank(makeAddr("stranger"));
        vm.expectRevert();
        registry.upgradeToAndCall(address(newImpl), "");
    }

    function test_upgrade_preservesState() public {
        _addDefaultUser();

        KiraUserRegistry newImpl = new KiraUserRegistry();
        vm.prank(OWNER);
        registry.upgradeToAndCall(address(newImpl), "");

        assertTrue(registry.isActive(USER_ID));
        assertEq(registry.owner(), OWNER);
        assertEq(address(registry.feeManager()), address(feeManager));

        UserData memory d = _getUser(USER_ID);
        assertEq(d.userWalletAddr, USER_WALLET);
        assertEq(d.recipient, RECIPIENT);
        assertEq(d.baseFeeBps, BASE_FEE_BPS);
    }

    function test_upgrade_writesWorkAfterUpgrade() public {
        _addDefaultUser();

        KiraUserRegistry newImpl = new KiraUserRegistry();
        vm.prank(OWNER);
        registry.upgradeToAndCall(address(newImpl), "");

        vm.prank(OWNER);
        registry.updateUserStatus(USER_ID, UserStatus.Suspended);
        assertFalse(registry.isActive(USER_ID));
    }

    /* ================ Fuzz ================ */

    function testFuzz_addUser_validFees(uint16 baseFeeBps, uint16 routedFeeBps) public {
        baseFeeBps = uint16(bound(baseFeeBps, 0, MAX_FEE_BPS));
        routedFeeBps = uint16(bound(routedFeeBps, 0, MAX_FEE_BPS));

        vm.prank(OWNER);
        registry.addUser(USER_ID, USER_WALLET, RECIPIENT, CHAIN_TOKEN, CHAIN_ID, baseFeeBps, routedFeeBps);

        UserData memory d = _getUser(USER_ID);
        assertEq(d.baseFeeBps, baseFeeBps);
        assertEq(d.routedFeeBps, routedFeeBps);

        FeeConfig memory fc = feeManager.getUserFeeConfig(USER_ID);
        assertEq(fc.baseFeeBps, baseFeeBps);
        assertEq(fc.routedFeeBps, routedFeeBps);
    }

    function testFuzz_addUser_feesTooHigh_reverts(uint16 baseFeeBps, uint16 routedFeeBps) public {
        vm.assume(baseFeeBps > MAX_FEE_BPS || routedFeeBps > MAX_FEE_BPS);

        vm.prank(OWNER);
        vm.expectRevert(IKiraUserRegistry.FeeTooHigh.selector);
        registry.addUser(USER_ID, USER_WALLET, RECIPIENT, CHAIN_TOKEN, CHAIN_ID, baseFeeBps, routedFeeBps);
    }

    function testFuzz_updateUserFees_validFees(uint16 baseFeeBps, uint16 routedFeeBps) public {
        baseFeeBps = uint16(bound(baseFeeBps, 0, MAX_FEE_BPS));
        routedFeeBps = uint16(bound(routedFeeBps, 0, MAX_FEE_BPS));

        _addDefaultUser();
        vm.prank(OWNER);
        registry.updateUserFees(USER_ID, baseFeeBps, routedFeeBps);

        UserData memory d = _getUser(USER_ID);
        assertEq(d.baseFeeBps, baseFeeBps);
        assertEq(d.routedFeeBps, routedFeeBps);

        FeeConfig memory fc = feeManager.getUserFeeConfig(USER_ID);
        assertEq(fc.baseFeeBps, baseFeeBps);
        assertEq(fc.routedFeeBps, routedFeeBps);
    }

    function testFuzz_updateUserConfig_onlyWalletCanCall(address caller) public {
        vm.assume(caller != USER_WALLET);
        _addDefaultUser();

        vm.prank(caller);
        vm.expectRevert(IKiraUserRegistry.NotAuthorized.selector);
        registry.updateUserConfig(USER_ID, makeAddr("w"), makeAddr("r"), address(0), 1);
    }
}
