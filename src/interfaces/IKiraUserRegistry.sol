// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

/// @notice Lifecycle status of a registered user.
enum UserStatus {
    PendingKycKyb,
    Active,
    Deactivated,
    Suspended
}

/**
 * @notice On-chain record for a registered Kira user.
 * @dev userId is a keccak256 hash computed off-chain from the user's normalised email
 *      (lowercased, '+' aliases stripped). Never passed on-chain in plaintext.
 */
struct UserData {
    address userWalletAddr;
    address chainToken;
    address recipient;
    uint256 chainId;
    uint256 createdAt;
    uint16 baseFeeBps;
    uint16 routedFeeBps;
    UserStatus status;
}

/**
 * @author KIRA Technologies Limited
 * @notice Registry for onboarded users. Tracks identity metadata and syncs
 *         per-user fee overrides into ProtocolFeeManager on every write.
 *
 * Every fee-affecting write propagates immediately to ProtocolFeeManager so the
 * gateway always uses up-to-date per-user rates without an extra lookup.
 */
interface IKiraUserRegistry {
    /* ================ Errors ================ */

    error ZeroAddress();
    error ZeroChainId();
    error ZeroUserId();
    error UserAlreadyExists();
    error UserNotFound();
    error FeeTooHigh();
    error NotAuthorized();

    /* ================ Events ================ */

    event UserAdded(
        bytes32 indexed userId, address indexed userWalletAddr, address recipient, uint256 chainId, address chainToken
    );
    event UserStatusUpdated(bytes32 indexed userId, UserStatus status);
    event UserFeesUpdated(bytes32 indexed userId, uint16 baseFeeBps, uint16 routedFeeBps);
    event UserConfigUpdated(
        bytes32 indexed userId, address userWalletAddr, address recipient, address chainToken, uint256 chainId
    );

    /* ================ Admin external functions ================ */

    /**
     * @notice Registers a new user and sets their fee config in ProtocolFeeManager.
     * @dev `userId` is computed off-chain as keccak256 of the user's normalised email
     *      (lowercased, '+' aliases stripped). Reverts if `userId` already exists.
     * @param userId         Pre-computed email hash (must be unique per user).
     * @param userWalletAddr User's settlement wallet (controls self-service updates).
     * @param recipient      Address that receives settled funds (may differ from userWalletAddr).
     * @param chainToken     Primary asset for this user on that chain (address(0) = native).
     * @param chainId        Primary chain the user operates on.
     * @param baseFeeBps     Direct-delivery fee rate for this user (max 10%).
     * @param routedFeeBps   Swap/bridge fee rate for this user (max 10%).
     */
    function addUser(
        bytes32 userId,
        address userWalletAddr,
        address recipient,
        address chainToken,
        uint256 chainId,
        uint16 baseFeeBps,
        uint16 routedFeeBps
    ) external;

    /**
     * @notice Updates the lifecycle status of a registered user.
     * @param userId  User identifier.
     * @param status  New status.
     */
    function updateUserStatus(bytes32 userId, UserStatus status) external;

    /**
     * @notice Updates fee rates for a registered user and syncs to ProtocolFeeManager.
     * @param userId         User identifier.
     * @param baseFeeBps     New direct-delivery fee rate (max 10%).
     * @param routedFeeBps   New swap/bridge fee rate (max 10%).
     */
    function updateUserFees(bytes32 userId, uint16 baseFeeBps, uint16 routedFeeBps) external;

    /* ================ Self-service external functions ================ */

    /**
     * @notice Allows a user to update their own wallet, chain token, and chain id.
     * @dev Callable only by the current userWalletAddr (msg.sender check).
     *      userId is stable — it does not change when wallet or chain details change.
     * @param userId             User identifier.
     * @param newUserWalletAddr  New settlement wallet address.
     * @param newRecipient       New fund recipient address.
     * @param newChainToken      New primary asset (address(0) = native).
     * @param newChainId         New primary chain.
     */
    function updateUserConfig(
        bytes32 userId,
        address newUserWalletAddr,
        address newRecipient,
        address newChainToken,
        uint256 newChainId
    ) external;

    /* ================ Admin view functions ================ */

    /**
     * @notice Returns the full UserData for a given userId.
     * @dev Restricted to the owner.
     * @param userId  User identifier.
     */
    function getUser(bytes32 userId) external view returns (UserData memory);

    /**
     * @notice Returns true if the user exists and has `UserStatus.Active`.
     * @param userId  User identifier.
     */
    function isActive(bytes32 userId) external view returns (bool);
}
