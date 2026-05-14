// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {Ownable} from "openzeppelin-contracts/contracts/access/Ownable.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

import {IProtocolFeeManager, FeeConfig} from "../interfaces/IProtocolFeeManager.sol";
import {TokenUtils} from "../libraries/TokenUtils.sol";

/**
 * @author KIRA Technologies Limited
 * @notice Manages protocol fee rates, computation, and collection.
 *
 * Fee rates are set per accountId by the owner or the authorised registrar
 * (KiraAccountRegistry). A single global collector receives all accrued fees.
 *
 * Fee tokens must be transferred to this contract before calling `collectFees`;
 * the function then forwards them to the collector.
 */
contract ProtocolFeeManager is IProtocolFeeManager, Ownable {
    /* ================ Constants ================ */

    /// @dev 10% ceiling for any fee tier.
    uint256 private constant _MAX_FEE_BPS = 1000;

    /* ================ State ================ */

    /// @notice Global fee collector. address(0) means fees are disabled.
    address private _collector;

    /// @notice Address authorised to call setAccountFeeConfig (expected: KiraAccountRegistry).
    address public registrar;

    /// @notice Per-account fee configurations keyed by account id.
    mapping(bytes32 => FeeConfig) private _accountFeeConfigs;

    /* ================ Constructor ================ */

    /**
     * @param _owner      Owner that controls fee parameters and collector.
     * @param collector_  Initial fee collector address. address(0) disables fees.
     */
    constructor(address _owner, address collector_) Ownable(_owner) {
        _collector = collector_;
        emit CollectorUpdated(collector_);
    }

    /* ================ View functions ================ */

    /// @inheritdoc IProtocolFeeManager
    function collector() external view returns (address) {
        return _collector;
    }

    /// @inheritdoc IProtocolFeeManager
    function getAccountFeeConfig(bytes32 accountId) external view returns (FeeConfig memory) {
        return _accountFeeConfigs[accountId];
    }

    /// @inheritdoc IProtocolFeeManager
    function computeFee(uint256 grossAmount, bool isRouted, bytes32 accountId) public view returns (uint256 fee) {
        if (_collector == address(0)) return 0;
        FeeConfig memory fc = _accountFeeConfigs[accountId];
        uint256 effectiveBps = isRouted ? fc.routedFeeBps : fc.baseFeeBps;
        if (effectiveBps == 0) return 0;
        fee = (grossAmount * effectiveBps) / 10_000;
    }

    /* ================ Fee collection ================ */

    /// @inheritdoc IProtocolFeeManager
    function collectFees(IERC20[] calldata tokens) external {
        address col = _collector;
        require(col != address(0), InvalidCollector());
        require(msg.sender == col, NotCollector());
        uint256 n = tokens.length;
        for (uint256 i = 0; i < n; ++i) {
            IERC20 token = tokens[i];
            uint256 amount = TokenUtils.getBalanceOf(token, address(this));
            if (amount == 0) continue;
            TokenUtils.transfer(token, payable(col), amount);
            emit ProtocolFeeCollected(address(token), amount, col);
        }
    }

    /* ================ Admin ================ */

    /// @inheritdoc IProtocolFeeManager
    function setCollector(address collector_) external onlyOwner {
        _collector = collector_;
        emit CollectorUpdated(collector_);
    }

    /// @inheritdoc IProtocolFeeManager
    function setRegistrar(address _registrar) external onlyOwner {
        registrar = _registrar;
        emit RegistrarUpdated(_registrar);
    }

    /// @inheritdoc IProtocolFeeManager
    function setAccountFeeConfig(bytes32 accountId, uint16 baseFeeBps, uint16 routedFeeBps) external {
        require(msg.sender == owner() || msg.sender == registrar, NotAuthorized());
        require(baseFeeBps <= _MAX_FEE_BPS, FeeTooHigh());
        require(routedFeeBps <= _MAX_FEE_BPS, FeeTooHigh());
        _accountFeeConfigs[accountId] = FeeConfig({baseFeeBps: baseFeeBps, routedFeeBps: routedFeeBps});
        emit AccountFeeConfigSet(accountId, baseFeeBps, routedFeeBps);
    }

    /* ================ Receive ================ */

    /// @notice Accept native ETH for fee collection.
    receive() external payable {}
}
