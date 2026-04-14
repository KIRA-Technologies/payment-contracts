// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {ERC20} from "openzeppelin-contracts/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {IKiraBridger} from "../../src/interfaces/IKiraBridger.sol";
import {IKiraPayPricer, PriceData} from "../../src/interfaces/IKiraPayPricer.sol";
import {TokenAmount} from "../../src/libraries/TokenUtils.sol";

/* ================ Mock ERC20 ================ */

/// @notice Simple ERC20 with configurable decimals and public mint.
contract MockERC20 is ERC20 {
    uint8 private _decimals;

    constructor(string memory name, string memory symbol, uint8 decimals_) ERC20(name, symbol) {
        _decimals = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return _decimals;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function burn(address from, uint256 amount) external {
        _burn(from, amount);
    }
}

/* ================ Mock Swap Router ================ */

/// @notice Simulates a DEX router. Must be pre-funded with tokenOut before each swap test.
/// The executor approves this router for tokenIn, then calls it with encoded data.
contract MockSwapRouter {
    event SwapExecuted(address tokenIn, uint256 amountIn, address tokenOut, uint256 amountOut);

    /// @notice ERC20 → ERC20 swap. Pulls tokenIn from caller (via allowance), pushes tokenOut back.
    function swap(address tokenIn, uint256 amountIn, address tokenOut, uint256 amountOut) external {
        IERC20(tokenIn).transferFrom(msg.sender, address(this), amountIn);
        IERC20(tokenOut).transfer(msg.sender, amountOut);
        emit SwapExecuted(tokenIn, amountIn, tokenOut, amountOut);
    }

    /// @notice ETH → ERC20 swap. Receives ETH via msg.value, pushes tokenOut back.
    function swapEthToToken(address tokenOut, uint256 amountOut) external payable {
        IERC20(tokenOut).transfer(msg.sender, amountOut);
        emit SwapExecuted(address(0), msg.value, tokenOut, amountOut);
    }

    /// @notice ERC20 → ETH swap. Pulls tokenIn from caller, sends ETH back.
    function swapTokenToEth(address tokenIn, uint256 amountIn, uint256 amountOut) external {
        IERC20(tokenIn).transferFrom(msg.sender, address(this), amountIn);
        (bool ok,) = msg.sender.call{value: amountOut}("");
        require(ok, "ETH transfer failed");
        emit SwapExecuted(tokenIn, amountIn, address(0), amountOut);
    }

    /// @notice Builds calldata for an ERC20 → ERC20 swap.
    function buildSwapData(address tokenIn, uint256 amountIn, address tokenOut, uint256 amountOut)
        external
        pure
        returns (bytes memory)
    {
        return abi.encodeCall(MockSwapRouter.swap, (tokenIn, amountIn, tokenOut, amountOut));
    }

    /// @notice Builds calldata for ETH → ERC20 swap.
    function buildSwapEthData(address tokenOut, uint256 amountOut) external pure returns (bytes memory) {
        return abi.encodeCall(MockSwapRouter.swapEthToToken, (tokenOut, amountOut));
    }

    receive() external payable {}
}

/* ================ Mock Bridge Adapter ================ */

/// @notice Implements IKiraBridger to simulate an outbound bridge adapter.
/// Use setBridgeInput() to control what getBridgeTokenIn() returns.
contract MockBridgeAdapter is IKiraBridger {
    address public bridgeTokenIn;
    uint256 public bridgeInAmount;

    event BridgeSent(uint256 indexed toChainId, address toAddress, address token, uint256 amount);

    constructor(address _bridgeTokenIn, uint256 _bridgeInAmount) {
        bridgeTokenIn = _bridgeTokenIn;
        bridgeInAmount = _bridgeInAmount;
    }

    function setBridgeInput(address token, uint256 amount) external {
        bridgeTokenIn = token;
        bridgeInAmount = amount;
    }

    function getBridgeTokenIn(uint256, TokenAmount calldata) external view returns (address, uint256) {
        return (bridgeTokenIn, bridgeInAmount);
    }

    function sendToChain(
        uint256 toChainId,
        address toAddress,
        TokenAmount calldata bridgeTokenOut,
        address inToken,
        uint256 inAmt,
        address,
        bytes calldata
    ) external payable {
        // Drain ERC20 or ETH from caller (already held by KiraBridger before delegation)
        if (inToken != address(0)) {
            IERC20(inToken).transferFrom(msg.sender, address(this), inAmt);
        }
        emit BridgeSent(toChainId, toAddress, address(bridgeTokenOut.token), bridgeTokenOut.amount);
    }

    receive() external payable {}
}

/* ================ Mock Payment Handler ================ */

/// @notice Simulates a merchant payment handler registered in KiraSwapExecutor.
/// When called via executeFinalCall, it pulls ERC20 via the executor's approval.
contract MockPaymentHandler {
    event PaymentReceived(address indexed token, uint256 amount, bytes extraData);

    bool public shouldRevert;

    function setRevert(bool _revert) external {
        shouldRevert = _revert;
    }

    /// @notice Called by executeFinalCall. msg.sender == executor, which approved us for `amount`.
    function handleERC20(IERC20 token, uint256 amount, bytes calldata extraData) external {
        require(!shouldRevert, "MockPaymentHandler: forced revert");
        token.transferFrom(msg.sender, address(this), amount);
        emit PaymentReceived(address(token), amount, extraData);
    }

    /// @notice Called by executeFinalCall for native ETH.
    function handleEth(bytes calldata extraData) external payable {
        require(!shouldRevert, "MockPaymentHandler: forced revert");
        emit PaymentReceived(address(0), msg.value, extraData);
    }

    receive() external payable {}
}

/* ================ Mock Pricer ================ */

/// @notice Mock pricer that returns a configurable value (default: true).
contract MockPricer is IKiraPayPricer {
    bool private _returnValue = true;

    function setReturnValue(bool val) external {
        _returnValue = val;
    }

    function validatePrice(PriceData calldata) external view returns (bool) {
        return _returnValue;
    }
}
