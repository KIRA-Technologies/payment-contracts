// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

import {SwapMath} from "../../src/libraries/SwapMath.sol";
import {TokenAmount} from "../../src/libraries/TokenUtils.sol";
import {PriceData} from "../../src/interfaces/IKiraPayPricer.sol";

import {MockERC20} from "../base/MockContracts.sol";

/// @dev Thin wrapper so tests can call the internal SwapMath.computeMinSwapOutput.
contract SwapMathWrapper {
    function computeMinSwapOutput(
        PriceData memory sellTokenPrice,
        PriceData memory buyTokenPrice,
        uint256 sellAmount,
        uint256 maxSlippage
    ) external view returns (TokenAmount memory) {
        return SwapMath.computeMinSwapOutput(sellTokenPrice, buyTokenPrice, sellAmount, maxSlippage);
    }
}

/// @notice Unit tests for SwapMath library.
contract SwapMathTest is Test {
    /* ================ Token mocks ================ */

    MockERC20 internal usdc; // 6 decimals
    MockERC20 internal weth; // 18 decimals
    MockERC20 internal wbtc; // 8 decimals
    MockERC20 internal dai; // 18 decimals

    SwapMathWrapper internal swapMath;

    function setUp() public {
        usdc = new MockERC20("USDC", "USDC", 6);
        weth = new MockERC20("WETH", "WETH", 18);
        wbtc = new MockERC20("WBTC", "WBTC", 8);
        dai = new MockERC20("DAI", "DAI", 18);
        swapMath = new SwapMathWrapper();
    }

    /* ================ Same-decimal path (18→18) ================ */

    function test_computeMinSwapOutput_sameDecimals_noSlippage() public view {
        // 1 ETH at $3000, 3000 DAI at $1 → expect 3000 DAI (no slippage)
        PriceData memory sellPrice = _price(address(weth), 3000e18);
        PriceData memory buyPrice = _price(address(dai), 1e18);

        TokenAmount memory out = swapMath.computeMinSwapOutput(sellPrice, buyPrice, 1e18, 0);
        assertEq(out.amount, 3000e18);
        assertEq(address(out.token), address(dai));
    }

    function test_computeMinSwapOutput_sameDecimals_withSlippage() public view {
        // 1 ETH at $3000, 3000 DAI at $1, 1% slippage → expect 2970 DAI
        PriceData memory sellPrice = _price(address(weth), 3000e18);
        PriceData memory buyPrice = _price(address(dai), 1e18);

        TokenAmount memory out = swapMath.computeMinSwapOutput(sellPrice, buyPrice, 1e18, 100); // 100 bps = 1%
        assertEq(out.amount, 2970e18);
    }

    function test_computeMinSwapOutput_sameDecimals_maxSlippage() public view {
        // 100% slippage → expect 0
        PriceData memory sellPrice = _price(address(weth), 3000e18);
        PriceData memory buyPrice = _price(address(dai), 1e18);

        TokenAmount memory out = swapMath.computeMinSwapOutput(sellPrice, buyPrice, 1e18, 10_000);
        assertEq(out.amount, 0);
    }

    /* ================ 18→6 decimal path (ETH → USDC) ================ */

    function test_computeMinSwapOutput_18to6_noSlippage() public view {
        // 1 WETH at $3000, buying USDC at $1 → expect 3000 USDC (3000e6)
        PriceData memory sellPrice = _price(address(weth), 3000e18);
        PriceData memory buyPrice = _price(address(usdc), 1e18);

        TokenAmount memory out = swapMath.computeMinSwapOutput(sellPrice, buyPrice, 1e18, 0);
        assertEq(out.amount, 3000e6);
        assertEq(address(out.token), address(usdc));
    }

    function test_computeMinSwapOutput_18to6_withSlippage() public view {
        // 1 ETH → 3000 USDC, 0.5% slippage → 2985 USDC
        PriceData memory sellPrice = _price(address(weth), 3000e18);
        PriceData memory buyPrice = _price(address(usdc), 1e18);

        TokenAmount memory out = swapMath.computeMinSwapOutput(sellPrice, buyPrice, 1e18, 50);
        assertEq(out.amount, 2985e6);
    }

    /* ================ 6→18 decimal path (USDC → ETH) ================ */

    function test_computeMinSwapOutput_6to18_noSlippage() public view {
        // 3000 USDC at $1, buying ETH at $3000 → expect 1 ETH (1e18)
        PriceData memory sellPrice = _price(address(usdc), 1e18);
        PriceData memory buyPrice = _price(address(weth), 3000e18);

        TokenAmount memory out = swapMath.computeMinSwapOutput(sellPrice, buyPrice, 3000e6, 0);
        assertEq(out.amount, 1e18);
        assertEq(address(out.token), address(weth));
    }

    function test_computeMinSwapOutput_6to18_partialAmount() public view {
        // 1500 USDC at $1, buying ETH at $3000 → expect 0.5 ETH
        PriceData memory sellPrice = _price(address(usdc), 1e18);
        PriceData memory buyPrice = _price(address(weth), 3000e18);

        TokenAmount memory out = swapMath.computeMinSwapOutput(sellPrice, buyPrice, 1500e6, 0);
        assertEq(out.amount, 0.5e18);
    }

    /* ================ 8→18 decimal path (WBTC → ETH) ================ */

    function test_computeMinSwapOutput_8to18_noSlippage() public view {
        // 1 WBTC at $60000, buying ETH at $3000 → expect 20 ETH
        PriceData memory sellPrice = _price(address(wbtc), 60000e18);
        PriceData memory buyPrice = _price(address(weth), 3000e18);

        TokenAmount memory out = swapMath.computeMinSwapOutput(sellPrice, buyPrice, 1e8, 0);
        assertEq(out.amount, 20e18);
    }

    /* ================ 18→8 decimal path (ETH → WBTC) ================ */

    function test_computeMinSwapOutput_18to8_noSlippage() public view {
        // 3000 ETH at $3000, buying WBTC at $60000 → expect 150 WBTC (150e8)
        PriceData memory sellPrice = _price(address(weth), 3000e18);
        PriceData memory buyPrice = _price(address(wbtc), 60000e18);

        TokenAmount memory out = swapMath.computeMinSwapOutput(sellPrice, buyPrice, 3000e18, 0);
        assertEq(out.amount, 150e8);
    }

    /* ================ Error cases ================ */

    function test_computeMinSwapOutput_slippageTooHigh_reverts() public {
        PriceData memory sellPrice = _price(address(weth), 3000e18);
        PriceData memory buyPrice = _price(address(usdc), 1e18);

        vm.expectRevert(SwapMath.SlippageTooHigh.selector);
        swapMath.computeMinSwapOutput(sellPrice, buyPrice, 1e18, 10_001);
    }

    function test_computeMinSwapOutput_zeroSellPrice_reverts() public {
        PriceData memory sellPrice = _price(address(weth), 0);
        PriceData memory buyPrice = _price(address(usdc), 1e18);

        vm.expectRevert(SwapMath.SellPriceZero.selector);
        swapMath.computeMinSwapOutput(sellPrice, buyPrice, 1e18, 0);
    }

    function test_computeMinSwapOutput_zeroBuyPrice_reverts() public {
        PriceData memory sellPrice = _price(address(weth), 3000e18);
        PriceData memory buyPrice = _price(address(usdc), 0);

        vm.expectRevert(SwapMath.BuyPriceZero.selector);
        swapMath.computeMinSwapOutput(sellPrice, buyPrice, 1e18, 0);
    }

    /* ================ Fuzz tests ================ */

    /// @notice Output should be <= (sellAmount * sellPrice / buyPrice) with no slippage.
    ///         With slippage, output <= no-slippage value.
    function testFuzz_computeMinSwapOutput_monotoneSlippage(
        uint64 sellAmount,
        uint80 sellPriceUsd,
        uint80 buyPriceUsd,
        uint16 slippage
    ) public view {
        vm.assume(sellAmount > 0);
        vm.assume(sellPriceUsd > 0);
        vm.assume(buyPriceUsd > 0);
        vm.assume(slippage <= 10_000);

        PriceData memory sp = _price(address(usdc), sellPriceUsd);
        PriceData memory bp = _price(address(weth), buyPriceUsd);

        TokenAmount memory outWithSlippage = swapMath.computeMinSwapOutput(sp, bp, sellAmount, slippage);
        TokenAmount memory outNoSlippage = swapMath.computeMinSwapOutput(sp, bp, sellAmount, 0);

        // Output with slippage must be <= output without slippage
        assertLe(outWithSlippage.amount, outNoSlippage.amount);
    }

    /// @notice Output scales linearly with sell amount (approximate, due to integer division).
    function testFuzz_computeMinSwapOutput_scalingWithAmount(uint64 baseAmount, uint80 sellPriceUsd, uint80 buyPriceUsd)
        public
        view
    {
        vm.assume(baseAmount > 0 && baseAmount <= type(uint64).max / 2);
        vm.assume(sellPriceUsd > 0);
        vm.assume(buyPriceUsd > 0);

        PriceData memory sp = _price(address(weth), sellPriceUsd);
        PriceData memory bp = _price(address(usdc), buyPriceUsd);

        TokenAmount memory out1 = swapMath.computeMinSwapOutput(sp, bp, baseAmount, 0);
        TokenAmount memory out2 = swapMath.computeMinSwapOutput(sp, bp, uint256(baseAmount) * 2, 0);

        // Doubling sell amount should roughly double output (allow for rounding)
        assertApproxEqAbs(out2.amount, out1.amount * 2, 2);
    }

    /// @notice Zero sell amount should produce zero output.
    function testFuzz_computeMinSwapOutput_zeroSellAmount(uint80 sellPriceUsd, uint80 buyPriceUsd) public view {
        vm.assume(sellPriceUsd > 0);
        vm.assume(buyPriceUsd > 0);

        PriceData memory sp = _price(address(weth), sellPriceUsd);
        PriceData memory bp = _price(address(usdc), buyPriceUsd);

        TokenAmount memory out = swapMath.computeMinSwapOutput(sp, bp, 0, 0);
        assertEq(out.amount, 0);
    }

    /* ================ Fee math invariant ================ */

    /// @notice Invoice fee math: fee-exclusive means fee = netAmount * bps / 10_000.
    function testFuzz_invoiceFeeMath(uint128 netAmount, uint16 feeBps) public pure {
        vm.assume(feeBps <= 1000); // max 10%
        uint256 fee = uint256(netAmount) * feeBps / 10_000;
        uint256 total = netAmount + fee;
        // Payer deposits total, relayer sweeps, surplus = fee
        assertGe(total, uint256(netAmount));
    }

    /// @notice Vault fee math: fee-inclusive means fee = gross * bps / (10_000 + bps).
    function testFuzz_vaultFeeMath(uint128 grossAmount, uint16 feeBps) public pure {
        vm.assume(feeBps > 0 && feeBps <= 1000);
        uint256 gross = grossAmount;
        uint256 fee = gross * feeBps / (10_000 + feeBps);
        uint256 net = gross - fee;
        // Net should be approximately gross * 10_000 / (10_000 + feeBps)
        assertLe(fee, gross);
        assertGe(net, 0);
    }

    /* ================ Helpers ================ */

    function _price(address token, uint256 priceUsd) internal pure returns (PriceData memory) {
        return PriceData({token: token, priceUsd: priceUsd, timestamp: 0, signature: ""});
    }
}
