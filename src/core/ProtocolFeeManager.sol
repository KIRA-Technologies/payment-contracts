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
 * Authorized callers (typically KiraPayGateway and KiraSwapExecutor) query fee
 * rates during settlement and transfer fees into this contract. The collector
 * later sweeps accrued balances in batch. The owner controls fee parameters.
 *
 * Fee tokens must be transferred to this contract before calling `collectFee`;
 * the contract then forwards them to the configured collector address.
 */
contract ProtocolFeeManager is IProtocolFeeManager, Ownable {
    /* ================ Constants ================ */

    /// @dev 10% ceiling for any fee tier.
    uint256 private constant _MAX_FEE_BPS = 1000;

    /* ================ State ================ */

    /// @notice Protocol fee configuration. collector == address(0) means fees are disabled.
    FeeConfig private _feeConfig;

    /* ================ Constructor ================ */

    /**
     * @param _owner Owner that controls fee parameters and caller authorization.
     */
    constructor(address _owner) Ownable(_owner) {}

    /* ================ View functions ================ */

    /// @inheritdoc IProtocolFeeManager
    function feeConfig() external view returns (FeeConfig memory) {
        return _feeConfig;
    }

    /// @inheritdoc IProtocolFeeManager
    function getEffectiveBps(bool isRouted) external view returns (uint256 bps) {
        FeeConfig memory fc = _feeConfig;
        bps = isRouted ? fc.routedFeeBps : fc.baseFeeBps;
    }

    /// @inheritdoc IProtocolFeeManager
    function computeFee(uint256 grossAmount, bool isRouted) public view returns (uint256 fee) {
        FeeConfig memory fc = _feeConfig;
        if (fc.collector == address(0)) return 0;
        uint256 effectiveBps = isRouted ? fc.routedFeeBps : fc.baseFeeBps;
        if (effectiveBps == 0) return 0;
        fee = (grossAmount * effectiveBps) / 10_000;
    }

    /* ================ Fee collection ================ */

    /// @inheritdoc IProtocolFeeManager
    function collectFees(IERC20[] calldata tokens) external {
        address collector = _feeConfig.collector;
        require(collector != address(0), InvalidCollector());
        require(msg.sender == collector, NotCollector());
        uint256 n = tokens.length;
        for (uint256 i = 0; i < n; ++i) {
            IERC20 token = tokens[i];
            uint256 amount = TokenUtils.getBalanceOf(token, address(this));
            if (amount == 0) continue;
            TokenUtils.transfer(token, payable(collector), amount);
            emit ProtocolFeeCollected(address(token), amount, collector);
        }
    }

    /* ================ Admin ================ */

    /// @inheritdoc IProtocolFeeManager
    function setFeeConfig(FeeConfig calldata config) external onlyOwner {
        require(config.baseFeeBps <= _MAX_FEE_BPS, FeeTooHigh());
        require(config.routedFeeBps <= _MAX_FEE_BPS, FeeTooHigh());
        _feeConfig = config;
        emit FeeConfigUpdated(config);
    }

    /* ================ Receive ================ */

    /// @notice Accept native ETH for fee collection.
    receive() external payable {}
}
