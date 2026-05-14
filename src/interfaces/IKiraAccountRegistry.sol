// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

/// @notice Lifecycle status of a registered account.
enum AccountStatus {
    PendingKycKyb,
    Active,
    Deactivated,
    Suspended
}

/**
 * @notice On-chain record for a registered Kira account.
 * @dev accountId is a cryptographically random bytes32 generated off-chain by the backend
 *      and passed in at registration.
 */
struct AccountData {
    address walletAddr;
    address chainToken;
    address recipient;
    uint256 chainId;
    uint256 createdAt;
    uint16 baseFeeBps;
    uint16 routedFeeBps;
    AccountStatus status;
}

/**
 * @author KIRA Technologies Limited
 * @notice Registry for onboarded accounts. Tracks identity metadata and syncs
 *         per-account fee overrides into ProtocolFeeManager on every write.
 *
 * Every fee-affecting write propagates immediately to ProtocolFeeManager so the
 * gateway always uses up-to-date per-account rates without an extra lookup.
 */
interface IKiraAccountRegistry {
    /* ================ Errors ================ */

    error ZeroAddress();
    error ZeroChainId();
    error ZeroAccountId();
    error AccountAlreadyExists();
    error AccountNotFound();
    error FeeTooHigh();
    error NotAuthorized();

    /* ================ Events ================ */

    event AccountAdded(
        bytes32 indexed accountId, address indexed walletAddr, address recipient, uint256 chainId, address chainToken
    );
    event AccountStatusUpdated(bytes32 indexed accountId, AccountStatus status);
    event AccountFeesUpdated(bytes32 indexed accountId, uint16 baseFeeBps, uint16 routedFeeBps);
    event AccountConfigUpdated(
        bytes32 indexed accountId, address walletAddr, address recipient, address chainToken, uint256 chainId
    );

    /* ================ Admin external functions ================ */

    /**
     * @notice Registers a new account and sets its fee config in ProtocolFeeManager.
     * @dev `accountId` is a cryptographically random bytes32 generated off-chain by the backend.
     *      Reverts if `accountId` already exists.
     * @param accountId      Off-chain generated random account identifier (must be unique).
     * @param walletAddr Account's settlement wallet (controls self-service updates).
     * @param recipient      Address that receives settled funds (may differ from walletAddr).
     * @param chainToken     Primary asset for this account on that chain (address(0) = native).
     * @param chainId        Primary chain the account operates on.
     * @param baseFeeBps     Direct-delivery fee rate for this account (max 10%).
     * @param routedFeeBps   Swap/bridge fee rate for this account (max 10%).
     */
    function addAccount(
        bytes32 accountId,
        address walletAddr,
        address recipient,
        address chainToken,
        uint256 chainId,
        uint16 baseFeeBps,
        uint16 routedFeeBps
    ) external;

    /**
     * @notice Updates the lifecycle status of a registered account.
     * @param accountId  Account identifier.
     * @param status     New status.
     */
    function updateAccountStatus(bytes32 accountId, AccountStatus status) external;

    /**
     * @notice Updates fee rates for a registered account and syncs to ProtocolFeeManager.
     * @param accountId      Account identifier.
     * @param baseFeeBps     New direct-delivery fee rate (max 10%).
     * @param routedFeeBps   New swap/bridge fee rate (max 10%).
     */
    function updateAccountFees(bytes32 accountId, uint16 baseFeeBps, uint16 routedFeeBps) external;

    /* ================ Self-service external functions ================ */

    /**
     * @notice Allows an account to update its own wallet, chain token, and chain id.
     * @dev Callable only by the current walletAddr (msg.sender check).
     *      accountId is stable — it does not change when wallet or chain details change.
     * @param accountId          Account identifier.
     * @param newWalletAddr  New settlement wallet address.
     * @param newRecipient       New fund recipient address.
     * @param newChainToken      New primary asset (address(0) = native).
     * @param newChainId         New primary chain.
     */
    function updateAccountConfig(
        bytes32 accountId,
        address newWalletAddr,
        address newRecipient,
        address newChainToken,
        uint256 newChainId
    ) external;

    /* ================ Admin view functions ================ */

    /**
     * @notice Returns the full AccountData for a given accountId.
     * @dev Restricted to the owner.
     * @param accountId  Account identifier.
     */
    function getAccount(bytes32 accountId) external view returns (AccountData memory);

    /**
     * @notice Returns true if the account exists and has `AccountStatus.Active`.
     * @param accountId  Account identifier.
     */
    function isActive(bytes32 accountId) external view returns (bool);
}
