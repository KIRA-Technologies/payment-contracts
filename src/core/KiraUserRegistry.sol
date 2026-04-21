// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {Initializable} from "openzeppelin-contracts-upgradeable/contracts/proxy/utils/Initializable.sol";
import {OwnableUpgradeable} from "openzeppelin-contracts-upgradeable/contracts/access/OwnableUpgradeable.sol";
import {UUPSUpgradeable} from "openzeppelin-contracts-upgradeable/contracts/proxy/utils/UUPSUpgradeable.sol";

import {IKiraUserRegistry, UserData, UserStatus} from "../interfaces/IKiraUserRegistry.sol";
import {IProtocolFeeManager} from "../interfaces/IProtocolFeeManager.sol";

/**
 * @author KIRA Technologies Limited
 * @notice Registry for onboarded Kira users/merchants.
 *
 * userId is a keccak256 hash of the user's normalised email (lowercased, '+' stripped),
 * computed off-chain by the backend and passed in. It is stable across wallet changes.
 */
contract KiraUserRegistry is IKiraUserRegistry, Initializable, OwnableUpgradeable, UUPSUpgradeable {
    /* ================ Constants ================ */

    uint256 private constant _MAX_FEE_BPS = 1000;

    /* ================ State ================ */

    /// @notice ProtocolFeeManager that receives per-merchant fee overrides.
    IProtocolFeeManager public feeManager;

    /// @dev userId → UserData. Private; accessed via restricted getters.
    mapping(bytes32 => UserData) private _users;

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
     * @param _feeManager ProtocolFeeManager to sync per-merchant fee overrides into.
     */
    function initialize(address _owner, IProtocolFeeManager _feeManager) external initializer {
        require(address(_feeManager) != address(0), ZeroAddress());
        __Ownable_init(_owner);
        feeManager = _feeManager;
    }

    /* ================ UUPS ================ */

    function _authorizeUpgrade(address) internal override onlyOwner {}

    /* ================ Admin write functions ================ */

    /// @inheritdoc IKiraUserRegistry
    function addUser(
        bytes32 userId,
        address userWalletAddr,
        address recipient,
        address chainToken,
        uint256 chainId,
        uint16 baseFeeBps,
        uint16 routedFeeBps
    ) external onlyOwner {
        require(userId != bytes32(0), ZeroUserId());
        require(userWalletAddr != address(0), ZeroAddress());
        require(recipient != address(0), ZeroAddress());
        require(chainId != 0, ZeroChainId());
        require(baseFeeBps <= _MAX_FEE_BPS, FeeTooHigh());
        require(routedFeeBps <= _MAX_FEE_BPS, FeeTooHigh());
        require(_users[userId].userWalletAddr == address(0), UserAlreadyExists());

        _users[userId] = UserData({
            userWalletAddr: userWalletAddr,
            recipient: recipient,
            chainToken: chainToken,
            chainId: chainId,
            createdAt: block.timestamp,
            baseFeeBps: baseFeeBps,
            routedFeeBps: routedFeeBps,
            status: UserStatus.Active
        });

        feeManager.setUserFeeConfig(userId, baseFeeBps, routedFeeBps);

        emit UserAdded(userId, userWalletAddr, recipient, chainId, chainToken);
    }

    /// @inheritdoc IKiraUserRegistry
    function updateUserStatus(bytes32 userId, UserStatus status) external onlyOwner {
        require(_users[userId].userWalletAddr != address(0), UserNotFound());
        _users[userId].status = status;
        emit UserStatusUpdated(userId, status);
    }

    /// @inheritdoc IKiraUserRegistry
    function updateUserFees(bytes32 userId, uint16 baseFeeBps, uint16 routedFeeBps) external onlyOwner {
        require(_users[userId].userWalletAddr != address(0), UserNotFound());
        require(baseFeeBps <= _MAX_FEE_BPS, FeeTooHigh());
        require(routedFeeBps <= _MAX_FEE_BPS, FeeTooHigh());

        _users[userId].baseFeeBps = baseFeeBps;
        _users[userId].routedFeeBps = routedFeeBps;

        feeManager.setUserFeeConfig(userId, baseFeeBps, routedFeeBps);

        emit UserFeesUpdated(userId, baseFeeBps, routedFeeBps);
    }

    /* ================ Self-service write functions ================ */

    /// @inheritdoc IKiraUserRegistry
    function updateUserConfig(
        bytes32 userId,
        address newUserWalletAddr,
        address newRecipient,
        address newChainToken,
        uint256 newChainId
    ) external {
        require(newUserWalletAddr != address(0), ZeroAddress());
        require(newRecipient != address(0), ZeroAddress());
        require(newChainId != 0, ZeroChainId());

        UserData storage data = _users[userId];
        require(data.userWalletAddr != address(0), UserNotFound());
        require(msg.sender == data.userWalletAddr, NotAuthorized());

        data.userWalletAddr = newUserWalletAddr;
        data.recipient = newRecipient;
        data.chainToken = newChainToken;
        data.chainId = newChainId;

        emit UserConfigUpdated(userId, newUserWalletAddr, newRecipient, newChainToken, newChainId);
    }

    /* ================ Admin view functions ================ */

    /// @inheritdoc IKiraUserRegistry
    function getUser(bytes32 userId) external view onlyOwner returns (UserData memory) {
        return _users[userId];
    }

    /// @inheritdoc IKiraUserRegistry
    function isActive(bytes32 userId) external view returns (bool) {
        UserData storage u = _users[userId];
        return u.userWalletAddr != address(0) && u.status == UserStatus.Active;
    }
}
