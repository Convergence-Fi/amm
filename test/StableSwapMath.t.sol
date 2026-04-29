// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console} from "forge-std/Test.sol";
import {StableSwapMath} from "../src/StableSwapMath.sol";

contract StableSwapMathTest is Test {
    uint256 constant A_PRECISION = 100;

    // ─── getD tests ──────────────────────────────────────────────────────

    function test_getD_balanced() public pure {
        // For balanced pool, D should equal sum of balances (for any A)
        uint256[2] memory xp = [uint256(1000e18), uint256(1000e18)];
        uint256 D = StableSwapMath.getD(xp, 100 * A_PRECISION);
        assertApproxEqRel(D, 2000e18, 1e12); // within 0.0001%
    }

    function test_getD_balanced_highA() public pure {
        uint256[2] memory xp = [uint256(5000e18), uint256(5000e18)];
        uint256 D = StableSwapMath.getD(xp, 1000 * A_PRECISION);
        assertApproxEqRel(D, 10000e18, 1e12);
    }

    function test_getD_imbalanced() public pure {
        uint256[2] memory xp = [uint256(1000e18), uint256(2000e18)];
        uint256 D = StableSwapMath.getD(xp, 100 * A_PRECISION);
        // D should be between 2*sqrt(1000*2000) ~ 2828 and 3000
        assertGt(D, 2828e18);
        assertLt(D, 3000e18);
    }

    function test_getD_zeroBalances() public pure {
        uint256[2] memory xp = [uint256(0), uint256(0)];
        uint256 D = StableSwapMath.getD(xp, 100 * A_PRECISION);
        assertEq(D, 0);
    }

    function test_getD_A_sensitivity() public pure {
        // Higher A should push D closer to sum for imbalanced pools
        uint256[2] memory xp = [uint256(1000e18), uint256(3000e18)];
        uint256 D_lowA = StableSwapMath.getD(xp, 10 * A_PRECISION);
        uint256 D_highA = StableSwapMath.getD(xp, 1000 * A_PRECISION);
        // Higher A -> D closer to 4000e18 (the constant-sum value)
        assertGt(D_highA, D_lowA);
        assertLt(D_highA, 4000e18);
    }

    function test_getD_convergence_extreme() public pure {
        // Extreme imbalance: should still converge
        uint256[2] memory xp = [uint256(1e18), uint256(1000000e18)];
        uint256 D = StableSwapMath.getD(xp, 100 * A_PRECISION);
        assertGt(D, 0);
    }

    // ─── getY tests ──────────────────────────────────────────────────────

    function test_getY_invariant_preserved() public pure {
        uint256[2] memory xp = [uint256(1000e18), uint256(1000e18)];
        uint256 A = 100 * A_PRECISION;
        uint256 D = StableSwapMath.getD(xp, A);

        // Simulate swap: add 100e18 to token 0
        uint256 x = xp[0] + 100e18;
        uint256 y = StableSwapMath.getY(0, 1, x, xp, A, D);

        // Verify invariant: D computed from new balances should equal original D
        uint256[2] memory newXp = [x, y];
        uint256 newD = StableSwapMath.getD(newXp, A);
        assertApproxEqAbs(newD, D, 2); // within 2 wei
    }

    function test_getY_identity() public pure {
        // If x doesn't change, y shouldn't change
        uint256[2] memory xp = [uint256(1000e18), uint256(1000e18)];
        uint256 A = 100 * A_PRECISION;
        uint256 D = StableSwapMath.getD(xp, A);

        uint256 y = StableSwapMath.getY(0, 1, xp[0], xp, A, D);
        assertApproxEqAbs(y, xp[1], 2);
    }

    function test_getY_symmetry() public pure {
        // For balanced pool, swapping same amount in either direction should give same output
        uint256[2] memory xp = [uint256(1000e18), uint256(1000e18)];
        uint256 A = 100 * A_PRECISION;
        uint256 D = StableSwapMath.getD(xp, A);

        uint256 dx = 50e18;
        uint256 y0 = StableSwapMath.getY(0, 1, xp[0] + dx, xp, A, D);
        uint256 y1 = StableSwapMath.getY(1, 0, xp[1] + dx, xp, A, D);

        uint256 dy0 = xp[1] - y0;
        uint256 dy1 = xp[0] - y1;
        assertApproxEqAbs(dy0, dy1, 2);
    }

    function test_getY_revert_sameToken() public {
        // Library internal calls revert in the same context,
        // so we test by calling via a wrapper that catches the revert
        uint256[2] memory xp = [uint256(1000e18), uint256(1000e18)];
        uint256 A = 100 * A_PRECISION;
        uint256 D = StableSwapMath.getD(xp, A);

        // This should revert with "same token" - test via try/catch on this contract
        (bool success,) = address(this).call(
            abi.encodeWithSelector(this.callGetY.selector, 0, 0, xp[0], xp, A, D)
        );
        assertFalse(success);
    }

    // External wrapper so we can catch library reverts
    function callGetY(uint256 i, uint256 j, uint256 x, uint256[2] memory xp, uint256 A, uint256 D) external pure returns (uint256) {
        return StableSwapMath.getY(i, j, x, xp, A, D);
    }

    function test_getY_lowSlippage_smallSwap() public pure {
        // StableSwap should have very low slippage for small swaps
        uint256[2] memory xp = [uint256(1000000e18), uint256(1000000e18)];
        uint256 A = 200 * A_PRECISION;
        uint256 D = StableSwapMath.getD(xp, A);

        uint256 dx = 100e18; // 0.01% of pool
        uint256 y = StableSwapMath.getY(0, 1, xp[0] + dx, xp, A, D);
        uint256 dy = xp[1] - y;

        // Output should be very close to input for pegged assets
        assertApproxEqRel(dy, dx, 1e14); // within 0.01%
    }

    // ─── getYD tests ─────────────────────────────────────────────────────

    function test_getYD_consistent_with_getD() public pure {
        uint256[2] memory xp = [uint256(1000e18), uint256(1000e18)];
        uint256 A = 100 * A_PRECISION;
        uint256 D = StableSwapMath.getD(xp, A);

        // getYD with current D should return current balance
        uint256 y = StableSwapMath.getYD(A, 0, xp, D);
        assertApproxEqAbs(y, xp[0], 2);
    }

    // ─── Fuzz tests ──────────────────────────────────────────────────────

    function testFuzz_getD_getY_roundtrip(uint256 balance0, uint256 balance1, uint256 dx) public pure {
        // Bound to reasonable ranges to avoid overflow
        balance0 = bound(balance0, 1e18, 1e27);
        balance1 = bound(balance1, 1e18, 1e27);
        // Keep ratio reasonable to ensure convergence
        vm.assume(balance0 * 1000 >= balance1 && balance1 * 1000 >= balance0);
        dx = bound(dx, 1e15, balance0 / 10);

        uint256[2] memory xp = [balance0, balance1];
        uint256 A = 100 * A_PRECISION;
        uint256 D = StableSwapMath.getD(xp, A);

        uint256 y = StableSwapMath.getY(0, 1, xp[0] + dx, xp, A, D);
        uint256[2] memory newXp = [xp[0] + dx, y];
        uint256 newD = StableSwapMath.getD(newXp, A);

        // D should be preserved within rounding tolerance (scales with magnitude)
        uint256 tolerance = D / 1e15 + 10; // relative tolerance + small absolute
        assertApproxEqAbs(newD, D, tolerance);
    }

    function testFuzz_getD_increases_with_deposit(uint256 deposit0, uint256 deposit1) public pure {
        deposit0 = bound(deposit0, 0, 1e24);
        deposit1 = bound(deposit1, 0, 1e24);
        vm.assume(deposit0 + deposit1 > 0);

        uint256[2] memory xp = [uint256(1000e18), uint256(1000e18)];
        uint256 A = 100 * A_PRECISION;
        uint256 D0 = StableSwapMath.getD(xp, A);

        uint256[2] memory newXp = [xp[0] + deposit0, xp[1] + deposit1];
        uint256 D1 = StableSwapMath.getD(newXp, A);

        assertGt(D1, D0);
    }
}
