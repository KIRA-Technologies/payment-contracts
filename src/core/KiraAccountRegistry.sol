// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {Initializable} from "openzeppelin-contracts-upgradeable/contracts/proxy/utils/Initializable.sol";
import {OwnableUpgradeable} from "openzeppelin-contracts-upgradeable/contracts/access/OwnableUpgradeable.sol";
import {UUPSUpgradeable} from "openzeppelin-contracts-upgradeable/contracts/proxy/utils/UUPSUpgradeable.sol";

import {IKiraAccountRegistry, AccountData, AccountStatus} from "../interfaces/IKiraAccountRegistry.sol";
import {IProtocolFeeManager} from "../interfaces/IProtocolFeeManager.sol";

/**
 * @author KIRA Technologies Limited
 * @notice Registry for onboarded Kira accounts.
 *
 * accountId is a cryptographically random bytes32 generated off-chain by the backend
 * and passed in at registration. It is stable across wallet changes.
 */
contract KiraAccountRegistry is IKiraAccountRegistry, Initializable, OwnableUpgradeable, UUPSUpgradeable {
    /* ================ Constants ================ */

    uint256 private constant _MAX_FEE_BPS = 1000;

    /* ================ State ================ */

    /// @notice ProtocolFeeManager that receives per-account fee overrides.
    IProtocolFeeManager public feeManager;

    /// @dev accountId → AccountData. Private; accessed via restricted getters.
    mapping(bytes32 => AccountData) private _accounts;

    /// @dev Reserved storage gap for future upgrades.
    uint256[50] private __gap;

    /* ================ Constructor ================ */

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /* ================ Initializer ================ */

    /**
     * @param _owner      Owner that controls all writes and authorization grants.
     * @param _feeManager ProtocolFeeManager to sync per-account fee overrides into.
     */
    function initialize(address _owner, IProtocolFeeManager _feeManager) external initializer {
        require(address(_feeManager) != address(0), ZeroAddress());
        __Ownable_init(_owner);
        feeManager = _feeManager;
    }

    /* ================ UUPS ================ */

    function _authorizeUpgrade(address) internal override onlyOwner {}

    /* ================ Admin write functions ================ */

    /// @inheritdoc IKiraAccountRegistry
    function addAccount(
        bytes32 accountId,
        address walletAddr,
        address recipient,
        address chainToken,
        uint256 chainId,
        uint16 baseFeeBps,
        uint16 routedFeeBps
    ) external onlyOwner {
        require(accountId != bytes32(0), ZeroAccountId());
        require(walletAddr != address(0), ZeroAddress());
        require(recipient != address(0), ZeroAddress());
        require(chainId != 0, ZeroChainId());
        require(baseFeeBps <= _MAX_FEE_BPS, FeeTooHigh());
        require(routedFeeBps <= _MAX_FEE_BPS, FeeTooHigh());
        require(_accounts[accountId].walletAddr == address(0), AccountAlreadyExists());

        _accounts[accountId] = AccountData({
            walletAddr: walletAddr,
            recipient: recipient,
            chainToken: chainToken,
            chainId: chainId,
            createdAt: block.timestamp,
            baseFeeBps: baseFeeBps,
            routedFeeBps: routedFeeBps,
            status: AccountStatus.Active
        });

        feeManager.setAccountFeeConfig(accountId, baseFeeBps, routedFeeBps);

        emit AccountAdded(accountId, walletAddr, recipient, chainId, chainToken);
    }

    /// @inheritdoc IKiraAccountRegistry
    function updateAccountStatus(bytes32 accountId, AccountStatus status) external onlyOwner {
        require(_accounts[accountId].walletAddr != address(0), AccountNotFound());
        _accounts[accountId].status = status;
        emit AccountStatusUpdated(accountId, status);
    }

    /// @inheritdoc IKiraAccountRegistry
    function updateAccountFees(bytes32 accountId, uint16 baseFeeBps, uint16 routedFeeBps) external onlyOwner {
        require(_accounts[accountId].walletAddr != address(0), AccountNotFound());
        require(baseFeeBps <= _MAX_FEE_BPS, FeeTooHigh());
        require(routedFeeBps <= _MAX_FEE_BPS, FeeTooHigh());

        _accounts[accountId].baseFeeBps = baseFeeBps;
        _accounts[accountId].routedFeeBps = routedFeeBps;

        feeManager.setAccountFeeConfig(accountId, baseFeeBps, routedFeeBps);

        emit AccountFeesUpdated(accountId, baseFeeBps, routedFeeBps);
    }

    /* ================ Self-service write functions ================ */

    /// @inheritdoc IKiraAccountRegistry
    function updateAccountConfig(
        bytes32 accountId,
        address newWalletAddr,
        address newRecipient,
        address newChainToken,
        uint256 newChainId
    ) external {
        require(newWalletAddr != address(0), ZeroAddress());
        require(newRecipient != address(0), ZeroAddress());
        require(newChainId != 0, ZeroChainId());

        AccountData storage data = _accounts[accountId];
        require(data.walletAddr != address(0), AccountNotFound());
        require(msg.sender == data.walletAddr, NotAuthorized());

        data.walletAddr = newWalletAddr;
        data.recipient = newRecipient;
        data.chainToken = newChainToken;
        data.chainId = newChainId;

        emit AccountConfigUpdated(accountId, newWalletAddr, newRecipient, newChainToken, newChainId);
    }

    /* ================ Admin view functions ================ */

    /// @inheritdoc IKiraAccountRegistry
    function getAccount(bytes32 accountId) external view onlyOwner returns (AccountData memory) {
        return _accounts[accountId];
    }

    /// @inheritdoc IKiraAccountRegistry
    function isActive(bytes32 accountId) external view returns (bool) {
        AccountData storage u = _accounts[accountId];
        return u.walletAddr != address(0) && u.status == AccountStatus.Active;
    }
}
