// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "openzeppelin-contracts/contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {KiraAccountRegistry} from "../../src/core/KiraAccountRegistry.sol";
import {IKiraAccountRegistry, AccountData, AccountStatus} from "../../src/interfaces/IKiraAccountRegistry.sol";
import {ProtocolFeeManager} from "../../src/core/ProtocolFeeManager.sol";
import {IProtocolFeeManager, FeeConfig} from "../../src/interfaces/IProtocolFeeManager.sol";

/// @notice Unit tests for KiraAccountRegistry (UUPS proxy, isolated from full stack).
contract KiraAccountRegistryTest is Test {
    /* ================ Constants ================ */

    bytes32 internal constant ACCOUNT_ID = bytes32(uint256(0xDEAD));
    bytes32 internal constant ACCOUNT_ID_2 = bytes32(uint256(0xBEEF));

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

    KiraAccountRegistry internal impl;
    KiraAccountRegistry internal registry;
    ProtocolFeeManager internal feeManager;

    /* ================ Setup ================ */

    function setUp() public {
        feeManager = new ProtocolFeeManager(OWNER, FEE_COLLECTOR);

        impl = new KiraAccountRegistry();
        bytes memory initData =
            abi.encodeCall(KiraAccountRegistry.initialize, (OWNER, IProtocolFeeManager(address(feeManager))));
        ERC1967Proxy proxy = new ERC1967Proxy(address(impl), initData);
        registry = KiraAccountRegistry(address(proxy));

        vm.prank(OWNER);
        feeManager.setRegistrar(address(registry));
    }

    /* ================ Helpers ================ */

    function _addDefaultAccount() internal {
        vm.prank(OWNER);
        registry.addAccount(ACCOUNT_ID, USER_WALLET, RECIPIENT, CHAIN_TOKEN, CHAIN_ID, BASE_FEE_BPS, ROUTED_FEE_BPS);
    }

    function _getAccount(bytes32 accountId) internal returns (AccountData memory) {
        vm.prank(OWNER);
        return registry.getAccount(accountId);
    }

    /* ================ initialize ================ */

    function test_initialize_setsOwner() public view {
        assertEq(registry.owner(), OWNER);
    }

    function test_initialize_setsFeeManager() public view {
        assertEq(address(registry.feeManager()), address(feeManager));
    }

    function test_initialize_zeroFeeManager_reverts() public {
        KiraAccountRegistry freshImpl = new KiraAccountRegistry();
        bytes memory initData = abi.encodeCall(KiraAccountRegistry.initialize, (OWNER, IProtocolFeeManager(address(0))));
        vm.expectRevert(IKiraAccountRegistry.ZeroAddress.selector);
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

    /* ================ addAccount ================ */

    function test_addAccount_setsAllFields() public {
        _addDefaultAccount();

        AccountData memory d = _getAccount(ACCOUNT_ID);
        assertEq(d.walletAddr, USER_WALLET);
        assertEq(d.recipient, RECIPIENT);
        assertEq(d.chainToken, CHAIN_TOKEN);
        assertEq(d.chainId, CHAIN_ID);
        assertEq(d.baseFeeBps, BASE_FEE_BPS);
        assertEq(d.routedFeeBps, ROUTED_FEE_BPS);
        assertEq(uint8(d.status), uint8(AccountStatus.Active));
        assertEq(d.createdAt, block.timestamp);
    }

    function test_addAccount_createdAtMatchesBlockTimestamp() public {
        vm.warp(12345);
        _addDefaultAccount();
        assertEq(_getAccount(ACCOUNT_ID).createdAt, 12345);
    }

    function test_addAccount_isActiveAfterAdd() public {
        _addDefaultAccount();
        assertTrue(registry.isActive(ACCOUNT_ID));
    }

    function test_addAccount_syncsFeeConfigToFeeManager() public {
        _addDefaultAccount();
        FeeConfig memory fc = feeManager.getAccountFeeConfig(ACCOUNT_ID);
        assertEq(fc.baseFeeBps, BASE_FEE_BPS);
        assertEq(fc.routedFeeBps, ROUTED_FEE_BPS);
    }

    function test_addAccount_emitsAccountAdded() public {
        vm.prank(OWNER);
        vm.expectEmit(true, true, false, true);
        emit IKiraAccountRegistry.AccountAdded(ACCOUNT_ID, USER_WALLET, RECIPIENT, CHAIN_ID, CHAIN_TOKEN);
        registry.addAccount(ACCOUNT_ID, USER_WALLET, RECIPIENT, CHAIN_TOKEN, CHAIN_ID, BASE_FEE_BPS, ROUTED_FEE_BPS);
    }

    function test_addAccount_zeroAccountId_reverts() public {
        vm.prank(OWNER);
        vm.expectRevert(IKiraAccountRegistry.ZeroAccountId.selector);
        registry.addAccount(bytes32(0), USER_WALLET, RECIPIENT, CHAIN_TOKEN, CHAIN_ID, BASE_FEE_BPS, ROUTED_FEE_BPS);
    }

    function test_addAccount_zeroWallet_reverts() public {
        vm.prank(OWNER);
        vm.expectRevert(IKiraAccountRegistry.ZeroAddress.selector);
        registry.addAccount(ACCOUNT_ID, address(0), RECIPIENT, CHAIN_TOKEN, CHAIN_ID, BASE_FEE_BPS, ROUTED_FEE_BPS);
    }

    function test_addAccount_zeroRecipient_reverts() public {
        vm.prank(OWNER);
        vm.expectRevert(IKiraAccountRegistry.ZeroAddress.selector);
        registry.addAccount(ACCOUNT_ID, USER_WALLET, address(0), CHAIN_TOKEN, CHAIN_ID, BASE_FEE_BPS, ROUTED_FEE_BPS);
    }

    function test_addAccount_zeroChainId_reverts() public {
        vm.prank(OWNER);
        vm.expectRevert(IKiraAccountRegistry.ZeroChainId.selector);
        registry.addAccount(ACCOUNT_ID, USER_WALLET, RECIPIENT, CHAIN_TOKEN, 0, BASE_FEE_BPS, ROUTED_FEE_BPS);
    }

    function test_addAccount_baseFeeTooHigh_reverts() public {
        vm.prank(OWNER);
        vm.expectRevert(IKiraAccountRegistry.FeeTooHigh.selector);
        registry.addAccount(ACCOUNT_ID, USER_WALLET, RECIPIENT, CHAIN_TOKEN, CHAIN_ID, MAX_FEE_BPS + 1, ROUTED_FEE_BPS);
    }

    function test_addAccount_routedFeeTooHigh_reverts() public {
        vm.prank(OWNER);
        vm.expectRevert(IKiraAccountRegistry.FeeTooHigh.selector);
        registry.addAccount(ACCOUNT_ID, USER_WALLET, RECIPIENT, CHAIN_TOKEN, CHAIN_ID, BASE_FEE_BPS, MAX_FEE_BPS + 1);
    }

    function test_addAccount_maxFees_accepted() public {
        vm.prank(OWNER);
        registry.addAccount(ACCOUNT_ID, USER_WALLET, RECIPIENT, CHAIN_TOKEN, CHAIN_ID, MAX_FEE_BPS, MAX_FEE_BPS);

        AccountData memory d = _getAccount(ACCOUNT_ID);
        assertEq(d.baseFeeBps, MAX_FEE_BPS);
        assertEq(d.routedFeeBps, MAX_FEE_BPS);
    }

    function test_addAccount_zeroChainToken_accepted() public {
        // address(0) is valid and signals native ETH as chain token
        vm.prank(OWNER);
        registry.addAccount(ACCOUNT_ID, USER_WALLET, RECIPIENT, address(0), CHAIN_ID, BASE_FEE_BPS, ROUTED_FEE_BPS);
        assertEq(_getAccount(ACCOUNT_ID).chainToken, address(0));
    }

    function test_addAccount_duplicate_reverts() public {
        _addDefaultAccount();
        vm.prank(OWNER);
        vm.expectRevert(IKiraAccountRegistry.AccountAlreadyExists.selector);
        registry.addAccount(ACCOUNT_ID, USER_WALLET, RECIPIENT, CHAIN_TOKEN, CHAIN_ID, BASE_FEE_BPS, ROUTED_FEE_BPS);
    }

    function test_addAccount_notOwner_reverts() public {
        vm.prank(makeAddr("stranger"));
        vm.expectRevert();
        registry.addAccount(ACCOUNT_ID, USER_WALLET, RECIPIENT, CHAIN_TOKEN, CHAIN_ID, BASE_FEE_BPS, ROUTED_FEE_BPS);
    }

    function test_addAccount_multipleDistinctAccounts() public {
        _addDefaultAccount();
        vm.prank(OWNER);
        registry.addAccount(ACCOUNT_ID_2, makeAddr("w2"), makeAddr("r2"), address(0), 1, 10, 20);

        assertTrue(registry.isActive(ACCOUNT_ID));
        assertTrue(registry.isActive(ACCOUNT_ID_2));

        assertEq(_getAccount(ACCOUNT_ID).walletAddr, USER_WALLET);
        assertEq(_getAccount(ACCOUNT_ID_2).walletAddr, makeAddr("w2"));
    }

    /* ================ updateAccountStatus ================ */

    function test_updateAccountStatus_toDeactivated() public {
        _addDefaultAccount();
        vm.prank(OWNER);
        registry.updateAccountStatus(ACCOUNT_ID, AccountStatus.Deactivated);

        assertFalse(registry.isActive(ACCOUNT_ID));
        assertEq(uint8(_getAccount(ACCOUNT_ID).status), uint8(AccountStatus.Deactivated));
    }

    function test_updateAccountStatus_toSuspended() public {
        _addDefaultAccount();
        vm.prank(OWNER);
        registry.updateAccountStatus(ACCOUNT_ID, AccountStatus.Suspended);
        assertFalse(registry.isActive(ACCOUNT_ID));
    }

    function test_updateAccountStatus_toPendingKycKyb() public {
        _addDefaultAccount();
        vm.prank(OWNER);
        registry.updateAccountStatus(ACCOUNT_ID, AccountStatus.PendingKycKyb);
        assertFalse(registry.isActive(ACCOUNT_ID));
    }

    function test_updateAccountStatus_reactivation() public {
        _addDefaultAccount();
        vm.prank(OWNER);
        registry.updateAccountStatus(ACCOUNT_ID, AccountStatus.Deactivated);
        assertFalse(registry.isActive(ACCOUNT_ID));

        vm.prank(OWNER);
        registry.updateAccountStatus(ACCOUNT_ID, AccountStatus.Active);
        assertTrue(registry.isActive(ACCOUNT_ID));
    }

    function test_updateAccountStatus_emitsEvent() public {
        _addDefaultAccount();
        vm.prank(OWNER);
        vm.expectEmit(true, false, false, true);
        emit IKiraAccountRegistry.AccountStatusUpdated(ACCOUNT_ID, AccountStatus.Suspended);
        registry.updateAccountStatus(ACCOUNT_ID, AccountStatus.Suspended);
    }

    function test_updateAccountStatus_accountNotFound_reverts() public {
        vm.prank(OWNER);
        vm.expectRevert(IKiraAccountRegistry.AccountNotFound.selector);
        registry.updateAccountStatus(bytes32(uint256(0xDEADDEAD)), AccountStatus.Active);
    }

    function test_updateAccountStatus_notOwner_reverts() public {
        _addDefaultAccount();
        vm.prank(makeAddr("stranger"));
        vm.expectRevert();
        registry.updateAccountStatus(ACCOUNT_ID, AccountStatus.Deactivated);
    }

    /* ================ updateAccountFees ================ */

    function test_updateAccountFees_updatesStoredFees() public {
        _addDefaultAccount();
        vm.prank(OWNER);
        registry.updateAccountFees(ACCOUNT_ID, 100, 200);

        AccountData memory d = _getAccount(ACCOUNT_ID);
        assertEq(d.baseFeeBps, 100);
        assertEq(d.routedFeeBps, 200);
    }

    function test_updateAccountFees_syncsFeeManager() public {
        _addDefaultAccount();
        vm.prank(OWNER);
        registry.updateAccountFees(ACCOUNT_ID, 75, 150);

        FeeConfig memory fc = feeManager.getAccountFeeConfig(ACCOUNT_ID);
        assertEq(fc.baseFeeBps, 75);
        assertEq(fc.routedFeeBps, 150);
    }

    function test_updateAccountFees_emitsEvent() public {
        _addDefaultAccount();
        vm.prank(OWNER);
        vm.expectEmit(true, false, false, true);
        emit IKiraAccountRegistry.AccountFeesUpdated(ACCOUNT_ID, 100, 200);
        registry.updateAccountFees(ACCOUNT_ID, 100, 200);
    }

    function test_updateAccountFees_zeroFees_accepted() public {
        _addDefaultAccount();
        vm.prank(OWNER);
        registry.updateAccountFees(ACCOUNT_ID, 0, 0);

        AccountData memory d = _getAccount(ACCOUNT_ID);
        assertEq(d.baseFeeBps, 0);
        assertEq(d.routedFeeBps, 0);
    }

    function test_updateAccountFees_maxFees_accepted() public {
        _addDefaultAccount();
        vm.prank(OWNER);
        registry.updateAccountFees(ACCOUNT_ID, MAX_FEE_BPS, MAX_FEE_BPS);

        AccountData memory d = _getAccount(ACCOUNT_ID);
        assertEq(d.baseFeeBps, MAX_FEE_BPS);
        assertEq(d.routedFeeBps, MAX_FEE_BPS);
    }

    function test_updateAccountFees_baseFeeTooHigh_reverts() public {
        _addDefaultAccount();
        vm.prank(OWNER);
        vm.expectRevert(IKiraAccountRegistry.FeeTooHigh.selector);
        registry.updateAccountFees(ACCOUNT_ID, MAX_FEE_BPS + 1, 0);
    }

    function test_updateAccountFees_routedFeeTooHigh_reverts() public {
        _addDefaultAccount();
        vm.prank(OWNER);
        vm.expectRevert(IKiraAccountRegistry.FeeTooHigh.selector);
        registry.updateAccountFees(ACCOUNT_ID, 0, MAX_FEE_BPS + 1);
    }

    function test_updateAccountFees_accountNotFound_reverts() public {
        vm.prank(OWNER);
        vm.expectRevert(IKiraAccountRegistry.AccountNotFound.selector);
        registry.updateAccountFees(bytes32(uint256(0xDEADDEAD)), 0, 0);
    }

    function test_updateAccountFees_notOwner_reverts() public {
        _addDefaultAccount();
        vm.prank(makeAddr("stranger"));
        vm.expectRevert();
        registry.updateAccountFees(ACCOUNT_ID, 100, 200);
    }

    function test_updateAccountFees_doesNotAffectStatus() public {
        _addDefaultAccount();
        vm.prank(OWNER);
        registry.updateAccountFees(ACCOUNT_ID, 100, 200);
        assertEq(uint8(_getAccount(ACCOUNT_ID).status), uint8(AccountStatus.Active));
    }

    /* ================ updateAccountConfig ================ */

    function test_updateAccountConfig_updatesAllFields() public {
        _addDefaultAccount();
        address newWallet = makeAddr("newWallet");
        address newRecipient = makeAddr("newRecipient");
        address newToken = makeAddr("newToken");
        uint256 newChainId = 1;

        vm.prank(USER_WALLET);
        registry.updateAccountConfig(ACCOUNT_ID, newWallet, newRecipient, newToken, newChainId);

        AccountData memory d = _getAccount(ACCOUNT_ID);
        assertEq(d.walletAddr, newWallet);
        assertEq(d.recipient, newRecipient);
        assertEq(d.chainToken, newToken);
        assertEq(d.chainId, newChainId);
    }

    function test_updateAccountConfig_preservesFeeAndStatus() public {
        _addDefaultAccount();
        vm.prank(USER_WALLET);
        registry.updateAccountConfig(ACCOUNT_ID, makeAddr("w2"), makeAddr("r2"), address(0), 1);

        AccountData memory d = _getAccount(ACCOUNT_ID);
        assertEq(d.baseFeeBps, BASE_FEE_BPS);
        assertEq(d.routedFeeBps, ROUTED_FEE_BPS);
        assertEq(uint8(d.status), uint8(AccountStatus.Active));
        assertEq(d.createdAt, block.timestamp);
    }

    function test_updateAccountConfig_emitsEvent() public {
        _addDefaultAccount();
        address newWallet = makeAddr("newWallet");
        address newRecipient = makeAddr("newRecipient");
        address newToken = makeAddr("newToken");
        uint256 newChainId = 1;

        vm.prank(USER_WALLET);
        vm.expectEmit(true, false, false, true);
        emit IKiraAccountRegistry.AccountConfigUpdated(ACCOUNT_ID, newWallet, newRecipient, newToken, newChainId);
        registry.updateAccountConfig(ACCOUNT_ID, newWallet, newRecipient, newToken, newChainId);
    }

    function test_updateAccountConfig_newWalletCanCallAgain() public {
        _addDefaultAccount();
        address newWallet = makeAddr("newWallet");

        vm.prank(USER_WALLET);
        registry.updateAccountConfig(ACCOUNT_ID, newWallet, RECIPIENT, CHAIN_TOKEN, CHAIN_ID);

        address newerWallet = makeAddr("newerWallet");
        vm.prank(newWallet);
        registry.updateAccountConfig(ACCOUNT_ID, newerWallet, RECIPIENT, CHAIN_TOKEN, CHAIN_ID);

        assertEq(_getAccount(ACCOUNT_ID).walletAddr, newerWallet);
    }

    function test_updateAccountConfig_oldWalletCannotCallAfterChange() public {
        _addDefaultAccount();
        address newWallet = makeAddr("newWallet");

        vm.prank(USER_WALLET);
        registry.updateAccountConfig(ACCOUNT_ID, newWallet, RECIPIENT, CHAIN_TOKEN, CHAIN_ID);

        vm.prank(USER_WALLET);
        vm.expectRevert(IKiraAccountRegistry.NotAuthorized.selector);
        registry.updateAccountConfig(ACCOUNT_ID, makeAddr("other"), RECIPIENT, CHAIN_TOKEN, CHAIN_ID);
    }

    function test_updateAccountConfig_notAuthorized_reverts() public {
        _addDefaultAccount();
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(IKiraAccountRegistry.NotAuthorized.selector);
        registry.updateAccountConfig(ACCOUNT_ID, makeAddr("w"), makeAddr("r"), address(0), 1);
    }

    function test_updateAccountConfig_ownerCannotBypassWalletCheck() public {
        // onlyOwner does NOT exempt from the wallet check; ownership is separate from identity
        _addDefaultAccount();
        vm.prank(OWNER);
        vm.expectRevert(IKiraAccountRegistry.NotAuthorized.selector);
        registry.updateAccountConfig(ACCOUNT_ID, makeAddr("w"), makeAddr("r"), address(0), 1);
    }

    function test_updateAccountConfig_zeroNewWallet_reverts() public {
        _addDefaultAccount();
        vm.prank(USER_WALLET);
        vm.expectRevert(IKiraAccountRegistry.ZeroAddress.selector);
        registry.updateAccountConfig(ACCOUNT_ID, address(0), RECIPIENT, CHAIN_TOKEN, CHAIN_ID);
    }

    function test_updateAccountConfig_zeroNewRecipient_reverts() public {
        _addDefaultAccount();
        vm.prank(USER_WALLET);
        vm.expectRevert(IKiraAccountRegistry.ZeroAddress.selector);
        registry.updateAccountConfig(ACCOUNT_ID, USER_WALLET, address(0), CHAIN_TOKEN, CHAIN_ID);
    }

    function test_updateAccountConfig_zeroChainId_reverts() public {
        _addDefaultAccount();
        vm.prank(USER_WALLET);
        vm.expectRevert(IKiraAccountRegistry.ZeroChainId.selector);
        registry.updateAccountConfig(ACCOUNT_ID, USER_WALLET, RECIPIENT, CHAIN_TOKEN, 0);
    }

    function test_updateAccountConfig_accountNotFound_reverts() public {
        vm.prank(USER_WALLET);
        vm.expectRevert(IKiraAccountRegistry.AccountNotFound.selector);
        registry.updateAccountConfig(bytes32(uint256(0xDEADDEAD)), USER_WALLET, RECIPIENT, CHAIN_TOKEN, CHAIN_ID);
    }

    function test_updateAccountConfig_zeroChainToken_accepted() public {
        _addDefaultAccount();
        vm.prank(USER_WALLET);
        registry.updateAccountConfig(ACCOUNT_ID, USER_WALLET, RECIPIENT, address(0), CHAIN_ID);
        assertEq(_getAccount(ACCOUNT_ID).chainToken, address(0));
    }

    /* ================ getAccount ================ */

    function test_getAccount_returnsFullData() public {
        _addDefaultAccount();
        AccountData memory d = _getAccount(ACCOUNT_ID);

        assertEq(d.walletAddr, USER_WALLET);
        assertEq(d.recipient, RECIPIENT);
        assertEq(d.chainToken, CHAIN_TOKEN);
        assertEq(d.chainId, CHAIN_ID);
        assertEq(d.baseFeeBps, BASE_FEE_BPS);
        assertEq(d.routedFeeBps, ROUTED_FEE_BPS);
        assertEq(uint8(d.status), uint8(AccountStatus.Active));
    }

    function test_getAccount_unknownAccount_returnsZeroStruct() public {
        AccountData memory d = _getAccount(bytes32(uint256(0xDEADDEAD)));
        assertEq(d.walletAddr, address(0));
        assertEq(d.chainId, 0);
        assertEq(d.baseFeeBps, 0);
        assertEq(d.routedFeeBps, 0);
    }

    function test_getAccount_notOwner_reverts() public {
        _addDefaultAccount();
        vm.prank(makeAddr("stranger"));
        vm.expectRevert();
        registry.getAccount(ACCOUNT_ID);
    }

    /* ================ isActive ================ */

    function test_isActive_activeAccount_returnsTrue() public {
        _addDefaultAccount();
        assertTrue(registry.isActive(ACCOUNT_ID));
    }

    function test_isActive_unknownAccount_returnsFalse() public view {
        assertFalse(registry.isActive(bytes32(uint256(0xDEADDEAD))));
    }

    function test_isActive_deactivated_returnsFalse() public {
        _addDefaultAccount();
        vm.prank(OWNER);
        registry.updateAccountStatus(ACCOUNT_ID, AccountStatus.Deactivated);
        assertFalse(registry.isActive(ACCOUNT_ID));
    }

    function test_isActive_suspended_returnsFalse() public {
        _addDefaultAccount();
        vm.prank(OWNER);
        registry.updateAccountStatus(ACCOUNT_ID, AccountStatus.Suspended);
        assertFalse(registry.isActive(ACCOUNT_ID));
    }

    function test_isActive_pendingKycKyb_returnsFalse() public {
        _addDefaultAccount();
        vm.prank(OWNER);
        registry.updateAccountStatus(ACCOUNT_ID, AccountStatus.PendingKycKyb);
        assertFalse(registry.isActive(ACCOUNT_ID));
    }

    function test_isActive_callableByAnyone() public {
        // isActive has no access restriction — any address can query it
        _addDefaultAccount();
        vm.prank(makeAddr("anyone"));
        assertTrue(registry.isActive(ACCOUNT_ID));
    }

    /* ================ UUPS upgrade ================ */

    function test_upgrade_ownerCanUpgrade() public {
        KiraAccountRegistry newImpl = new KiraAccountRegistry();
        vm.prank(OWNER);
        registry.upgradeToAndCall(address(newImpl), "");
    }

    function test_upgrade_notOwner_reverts() public {
        KiraAccountRegistry newImpl = new KiraAccountRegistry();
        vm.prank(makeAddr("stranger"));
        vm.expectRevert();
        registry.upgradeToAndCall(address(newImpl), "");
    }

    function test_upgrade_preservesState() public {
        _addDefaultAccount();

        KiraAccountRegistry newImpl = new KiraAccountRegistry();
        vm.prank(OWNER);
        registry.upgradeToAndCall(address(newImpl), "");

        assertTrue(registry.isActive(ACCOUNT_ID));
        assertEq(registry.owner(), OWNER);
        assertEq(address(registry.feeManager()), address(feeManager));

        AccountData memory d = _getAccount(ACCOUNT_ID);
        assertEq(d.walletAddr, USER_WALLET);
        assertEq(d.recipient, RECIPIENT);
        assertEq(d.baseFeeBps, BASE_FEE_BPS);
    }

    function test_upgrade_writesWorkAfterUpgrade() public {
        _addDefaultAccount();

        KiraAccountRegistry newImpl = new KiraAccountRegistry();
        vm.prank(OWNER);
        registry.upgradeToAndCall(address(newImpl), "");

        vm.prank(OWNER);
        registry.updateAccountStatus(ACCOUNT_ID, AccountStatus.Suspended);
        assertFalse(registry.isActive(ACCOUNT_ID));
    }

    /* ================ Fuzz ================ */

    function testFuzz_addAccount_validFees(uint16 baseFeeBps, uint16 routedFeeBps) public {
        baseFeeBps = uint16(bound(baseFeeBps, 0, MAX_FEE_BPS));
        routedFeeBps = uint16(bound(routedFeeBps, 0, MAX_FEE_BPS));

        vm.prank(OWNER);
        registry.addAccount(ACCOUNT_ID, USER_WALLET, RECIPIENT, CHAIN_TOKEN, CHAIN_ID, baseFeeBps, routedFeeBps);

        AccountData memory d = _getAccount(ACCOUNT_ID);
        assertEq(d.baseFeeBps, baseFeeBps);
        assertEq(d.routedFeeBps, routedFeeBps);

        FeeConfig memory fc = feeManager.getAccountFeeConfig(ACCOUNT_ID);
        assertEq(fc.baseFeeBps, baseFeeBps);
        assertEq(fc.routedFeeBps, routedFeeBps);
    }

    function testFuzz_addAccount_feesTooHigh_reverts(uint16 baseFeeBps, uint16 routedFeeBps) public {
        vm.assume(baseFeeBps > MAX_FEE_BPS || routedFeeBps > MAX_FEE_BPS);

        vm.prank(OWNER);
        vm.expectRevert(IKiraAccountRegistry.FeeTooHigh.selector);
        registry.addAccount(ACCOUNT_ID, USER_WALLET, RECIPIENT, CHAIN_TOKEN, CHAIN_ID, baseFeeBps, routedFeeBps);
    }

    function testFuzz_updateAccountFees_validFees(uint16 baseFeeBps, uint16 routedFeeBps) public {
        baseFeeBps = uint16(bound(baseFeeBps, 0, MAX_FEE_BPS));
        routedFeeBps = uint16(bound(routedFeeBps, 0, MAX_FEE_BPS));

        _addDefaultAccount();
        vm.prank(OWNER);
        registry.updateAccountFees(ACCOUNT_ID, baseFeeBps, routedFeeBps);

        AccountData memory d = _getAccount(ACCOUNT_ID);
        assertEq(d.baseFeeBps, baseFeeBps);
        assertEq(d.routedFeeBps, routedFeeBps);

        FeeConfig memory fc = feeManager.getAccountFeeConfig(ACCOUNT_ID);
        assertEq(fc.baseFeeBps, baseFeeBps);
        assertEq(fc.routedFeeBps, routedFeeBps);
    }

    function testFuzz_updateAccountConfig_onlyWalletCanCall(address caller) public {
        vm.assume(caller != USER_WALLET);
        _addDefaultAccount();

        vm.prank(caller);
        vm.expectRevert(IKiraAccountRegistry.NotAuthorized.selector);
        registry.updateAccountConfig(ACCOUNT_ID, makeAddr("w"), makeAddr("r"), address(0), 1);
    }
}
