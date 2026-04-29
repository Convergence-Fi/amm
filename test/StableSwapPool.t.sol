// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console} from "forge-std/Test.sol";
import {StableSwapPool} from "../src/StableSwapPool.sol";
import {LPToken} from "../src/LPToken.sol";
import {MockERC20} from "./mocks/MockERC20.sol";

contract StableSwapPoolTest is Test {
    StableSwapPool public pool;
    MockERC20 public dai; // 18 decimals
    MockERC20 public usdc; // 6 decimals
    LPToken public lpToken;

    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");
    address public admin = makeAddr("admin");

    uint256 constant A = 100 * 100; // A=100, scaled by A_PRECISION=100
    uint256 constant FEE = 4_000_000; // 0.04%
    uint256 constant ADMIN_FEE = 5_000_000_000; // 50%

    function setUp() public {
        dai = new MockERC20("DAI", "DAI", 18);
        usdc = new MockERC20("USDC", "USDC", 6);

        vm.prank(admin);
        pool = new StableSwapPool(
            [address(dai), address(usdc)],
            [uint256(18), uint256(6)],
            A,
            FEE,
            ADMIN_FEE
        );
        lpToken = pool.lpToken();

        // Mint tokens to users
        dai.mint(alice, 1_000_000e18);
        usdc.mint(alice, 1_000_000e6);
        dai.mint(bob, 1_000_000e18);
        usdc.mint(bob, 1_000_000e6);

        // Approve pool
        vm.startPrank(alice);
        dai.approve(address(pool), type(uint256).max);
        usdc.approve(address(pool), type(uint256).max);
        vm.stopPrank();

        vm.startPrank(bob);
        dai.approve(address(pool), type(uint256).max);
        usdc.approve(address(pool), type(uint256).max);
        vm.stopPrank();
    }

    // ─── Helper ──────────────────────────────────────────────────────────

    function _initialDeposit() internal {
        vm.prank(alice);
        pool.addLiquidity([uint256(10_000e18), uint256(10_000e6)], 0);
    }

    // ─── Initial Deposit ─────────────────────────────────────────────────

    function test_initialDeposit() public {
        vm.prank(alice);
        uint256 minted = pool.addLiquidity([uint256(10_000e18), uint256(10_000e6)], 0);

        // LP tokens should equal D for first deposit (balanced pool => D = sum of normalized balances)
        assertApproxEqRel(minted, 20_000e18, 1e12); // ~20000e18
        assertEq(lpToken.totalSupply(), minted);
        assertEq(pool.balances(0), 10_000e18);
        assertEq(pool.balances(1), 10_000e6);
    }

    function test_initialDeposit_revertsIfMissingCoin() public {
        vm.prank(alice);
        vm.expectRevert("initial deposit requires all coins");
        pool.addLiquidity([uint256(10_000e18), uint256(0)], 0);
    }

    // ─── Balanced Deposit ────────────────────────────────────────────────

    function test_balancedDeposit() public {
        _initialDeposit();
        uint256 lpBefore = lpToken.totalSupply();

        vm.prank(bob);
        uint256 minted = pool.addLiquidity([uint256(5_000e18), uint256(5_000e6)], 0);

        // Should mint roughly proportional LP tokens (50% increase)
        assertApproxEqRel(minted, lpBefore / 2, 1e14); // within 0.01%
    }

    // ─── Imbalanced Deposit ──────────────────────────────────────────────

    function test_imbalancedDeposit_chargesFee() public {
        _initialDeposit();

        // Deposit only DAI (imbalanced)
        vm.prank(bob);
        uint256 mintedImbalanced = pool.addLiquidity([uint256(10_000e18), uint256(0)], 0);

        // Compare: if deposited balanced 5000/5000, should get more LP tokens for same value
        // The imbalanced deposit should yield fewer LP tokens due to fee
        // 10000 DAI unbalanced < 10000 value balanced
        assertLt(mintedImbalanced, lpToken.totalSupply() / 2);
    }

    // ─── Swap ────────────────────────────────────────────────────────────

    function test_swap_basic() public {
        _initialDeposit();

        uint256 daiBalBefore = dai.balanceOf(bob);
        uint256 usdcBalBefore = usdc.balanceOf(bob);

        // Swap 100 DAI for USDC
        vm.prank(bob);
        uint256 dy = pool.exchange(0, 1, 100e18, 0);

        // Output should be close to 100 USDC (low slippage for pegged assets)
        assertApproxEqRel(dy, 100e6, 1e16); // within 1%
        assertGt(dy, 99e6); // at least 99 USDC

        assertEq(dai.balanceOf(bob), daiBalBefore - 100e18);
        assertEq(usdc.balanceOf(bob), usdcBalBefore + dy);
    }

    function test_swap_usdcToDai() public {
        _initialDeposit();

        // Swap 100 USDC for DAI
        vm.prank(bob);
        uint256 dy = pool.exchange(1, 0, 100e6, 0);

        // Output should be close to 100 DAI
        assertApproxEqRel(dy, 100e18, 1e16);
    }

    function test_swap_largeSlippage() public {
        _initialDeposit();

        // Large swap: 5000 DAI (50% of pool)
        vm.prank(bob);
        uint256 dy = pool.exchange(0, 1, 5_000e18, 0);

        // Should get significantly less than 5000 USDC due to slippage
        assertLt(dy, 5_000e6);
        assertGt(dy, 4_000e6); // but still reasonable with StableSwap
    }

    function test_swap_minDy_reverts() public {
        _initialDeposit();

        vm.prank(bob);
        vm.expectRevert("slippage");
        pool.exchange(0, 1, 100e18, 200e6); // asking for 200 USDC for 100 DAI
    }

    function test_swap_feeAccounting() public {
        _initialDeposit();

        uint256 poolDaiBefore = pool.balances(0);
        uint256 poolUsdcBefore = pool.balances(1);

        vm.prank(bob);
        uint256 dy = pool.exchange(0, 1, 1000e18, 0);

        // Pool's DAI balance increased
        assertEq(pool.balances(0), poolDaiBefore + 1000e18);
        // Pool's USDC balance decreased by dy + admin fee portion
        assertLt(pool.balances(1), poolUsdcBefore);

        // Admin fees: the actual USDC in the contract should be slightly more than balances[1]
        uint256 actualUsdc = usdc.balanceOf(address(pool));
        assertGe(actualUsdc, pool.balances(1));
    }

    function test_swap_invalidIndices() public {
        _initialDeposit();
        vm.prank(bob);
        vm.expectRevert("invalid indices");
        pool.exchange(0, 0, 100e18, 0);
    }

    // ─── Remove Liquidity (Proportional) ─────────────────────────────────

    function test_removeLiquidity_proportional() public {
        _initialDeposit();
        uint256 lpBalance = lpToken.balanceOf(alice);

        // Remove half
        uint256 removeAmount = lpBalance / 2;

        vm.prank(alice);
        uint256[2] memory amounts = pool.removeLiquidity(removeAmount, [uint256(0), uint256(0)]);

        assertApproxEqRel(amounts[0], 5_000e18, 1e14);
        assertApproxEqRel(amounts[1], 5_000e6, 1e14);
        assertEq(lpToken.balanceOf(alice), lpBalance - removeAmount);
    }

    function test_removeLiquidity_all() public {
        _initialDeposit();
        uint256 lpBalance = lpToken.balanceOf(alice);

        vm.prank(alice);
        uint256[2] memory amounts = pool.removeLiquidity(lpBalance, [uint256(0), uint256(0)]);

        assertEq(amounts[0], 10_000e18);
        assertEq(amounts[1], 10_000e6);
        assertEq(lpToken.totalSupply(), 0);
        assertEq(pool.balances(0), 0);
        assertEq(pool.balances(1), 0);
    }

    function test_removeLiquidity_slippage_reverts() public {
        _initialDeposit();
        uint256 lpBalance = lpToken.balanceOf(alice);

        vm.prank(alice);
        vm.expectRevert("slippage");
        pool.removeLiquidity(lpBalance / 2, [uint256(6_000e18), uint256(0)]);
    }

    // ─── Remove Liquidity Single Coin ────────────────────────────────────

    function test_removeLiquidity_singleSided() public {
        _initialDeposit();
        uint256 lpBalance = lpToken.balanceOf(alice);

        // Remove 10% as only DAI
        uint256 removeAmount = lpBalance / 10;

        vm.prank(alice);
        uint256 dy = pool.removeLiquiditySingleCoin(removeAmount, 0, 0);

        // Should get less than proportional due to fee
        // Proportional would be ~2000 DAI (10% of 20000 total value)
        // Single-sided gets less
        assertGt(dy, 1_500e18);
        assertLt(dy, 2_100e18);
    }

    function test_removeLiquidity_singleSided_usdc() public {
        _initialDeposit();
        uint256 lpBalance = lpToken.balanceOf(alice);
        uint256 removeAmount = lpBalance / 10;

        vm.prank(alice);
        uint256 dy = pool.removeLiquiditySingleCoin(removeAmount, 1, 0);

        assertGt(dy, 1_500e6);
        assertLt(dy, 2_100e6);
    }

    // ─── Virtual Price ───────────────────────────────────────────────────

    function test_virtualPrice_initial() public {
        _initialDeposit();
        uint256 vp = pool.getVirtualPrice();
        // Initial virtual price should be ~1e18
        assertApproxEqRel(vp, 1e18, 1e14);
    }

    function test_virtualPrice_increases_after_swap() public {
        _initialDeposit();
        uint256 vpBefore = pool.getVirtualPrice();

        // Swaps generate fees which increase virtual price
        vm.prank(bob);
        pool.exchange(0, 1, 1000e18, 0);

        uint256 vpAfter = pool.getVirtualPrice();
        assertGe(vpAfter, vpBefore);
    }

    // ─── getDy ───────────────────────────────────────────────────────────

    function test_getDy_matches_exchange() public {
        _initialDeposit();

        uint256 expectedDy = pool.getDy(0, 1, 100e18);

        vm.prank(bob);
        uint256 actualDy = pool.exchange(0, 1, 100e18, 0);

        assertEq(actualDy, expectedDy);
    }

    // ─── A Effect ────────────────────────────────────────────────────────

    function test_A_effect_on_slippage() public {
        // Deploy two pools with different A
        MockERC20 token0 = new MockERC20("T0", "T0", 18);
        MockERC20 token1 = new MockERC20("T1", "T1", 18);

        StableSwapPool poolLowA = new StableSwapPool(
            [address(token0), address(token1)],
            [uint256(18), uint256(18)],
            10 * 100, // A=10
            FEE,
            ADMIN_FEE
        );
        StableSwapPool poolHighA = new StableSwapPool(
            [address(token0), address(token1)],
            [uint256(18), uint256(18)],
            1000 * 100, // A=1000
            FEE,
            ADMIN_FEE
        );

        // Fund and deposit to both
        token0.mint(address(this), 20_000e18);
        token1.mint(address(this), 20_000e18);
        token0.approve(address(poolLowA), type(uint256).max);
        token1.approve(address(poolLowA), type(uint256).max);
        token0.approve(address(poolHighA), type(uint256).max);
        token1.approve(address(poolHighA), type(uint256).max);

        poolLowA.addLiquidity([uint256(10_000e18), uint256(10_000e18)], 0);
        poolHighA.addLiquidity([uint256(10_000e18), uint256(10_000e18)], 0);

        // Swap same amount in both
        uint256 dyLowA = poolLowA.getDy(0, 1, 1000e18);
        uint256 dyHighA = poolHighA.getDy(0, 1, 1000e18);

        // Higher A => lower slippage => more output
        assertGt(dyHighA, dyLowA);
    }

    // ─── Admin ───────────────────────────────────────────────────────────

    function test_withdrawAdminFees() public {
        _initialDeposit();

        // Generate fees via swaps
        vm.prank(bob);
        pool.exchange(0, 1, 1000e18, 0);
        vm.prank(bob);
        pool.exchange(1, 0, 500e6, 0);

        uint256 adminDaiBefore = dai.balanceOf(admin);
        uint256 adminUsdcBefore = usdc.balanceOf(admin);

        vm.prank(admin);
        pool.withdrawAdminFees();

        // Admin should have received some fees
        uint256 adminDaiAfter = dai.balanceOf(admin);
        uint256 adminUsdcAfter = usdc.balanceOf(admin);

        // At least one token should have accrued admin fees
        assertTrue(adminDaiAfter > adminDaiBefore || adminUsdcAfter > adminUsdcBefore);
    }

    function test_setFee_onlyAdmin() public {
        vm.prank(bob);
        vm.expectRevert("only admin");
        pool.setFee(1_000_000, 5_000_000_000);
    }

    function test_setA_onlyAdmin() public {
        vm.prank(bob);
        vm.expectRevert("only admin");
        pool.setA(200 * 100);
    }

    function test_setA() public {
        vm.prank(admin);
        pool.setA(200 * 100);
        assertEq(pool.A(), 200 * 100);
    }

    // ─── Add/Remove Roundtrip ────────────────────────────────────────────

    function test_addRemove_roundtrip() public {
        _initialDeposit();

        uint256 daiBefore = dai.balanceOf(bob);
        uint256 usdcBefore = usdc.balanceOf(bob);

        // Bob adds liquidity
        vm.startPrank(bob);
        uint256 minted = pool.addLiquidity([uint256(1000e18), uint256(1000e6)], 0);

        // Bob immediately removes
        uint256[2] memory amounts = pool.removeLiquidity(minted, [uint256(0), uint256(0)]);
        vm.stopPrank();

        uint256 daiAfter = dai.balanceOf(bob);
        uint256 usdcAfter = usdc.balanceOf(bob);

        // Should get back approximately what was deposited (minus rounding)
        assertApproxEqRel(daiAfter, daiBefore, 1e15); // within 0.1%
        assertApproxEqRel(usdcAfter, usdcBefore, 1e15);
    }

    // ─── Fuzz tests ──────────────────────────────────────────────────────

    function testFuzz_swap_noFreeTokens(uint256 dx) public {
        _initialDeposit();
        dx = bound(dx, 1e15, 5_000e18); // reasonable swap range

        vm.prank(bob);
        uint256 dy = pool.exchange(0, 1, dx, 0);

        // Output value should never exceed input value (no free tokens)
        // dy is in 6 decimals, dx is in 18 decimals
        // Compare normalized: dy * 1e12 <= dx
        assertLe(dy * 1e12, dx);
    }

    function testFuzz_addLiquidity_mints(uint256 amount0, uint256 amount1) public {
        _initialDeposit();
        amount0 = bound(amount0, 0, 100_000e18);
        amount1 = bound(amount1, 0, 100_000e6);
        vm.assume(amount0 + amount1 * 1e12 > 1e18); // at least some value

        dai.mint(bob, amount0);
        usdc.mint(bob, amount1);

        uint256 supplyBefore = lpToken.totalSupply();

        vm.prank(bob);
        uint256 minted = pool.addLiquidity([amount0, amount1], 0);

        assertGt(minted, 0);
        assertEq(lpToken.totalSupply(), supplyBefore + minted);
    }
}
