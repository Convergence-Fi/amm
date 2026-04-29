// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title StableSwapMath
/// @notice Pure math library implementing the Curve StableSwap invariant.
/// @dev The StableSwap invariant for n coins:
///   A * n^n * sum(x_i) + D = A * n^n * D + D^(n+1) / (n^n * prod(x_i))
///   This implementation is hardcoded for N_COINS = 2.
library StableSwapMath {
    uint256 internal constant N_COINS = 2;
    uint256 internal constant A_PRECISION = 100;
    uint256 internal constant MAX_ITERATIONS = 255;

    /// @notice Compute the StableSwap invariant D given precision-adjusted balances.
    /// @param xp Precision-adjusted token balances (18 decimals each).
    /// @param A Amplification coefficient (scaled by A_PRECISION).
    /// @return D The invariant.
    function getD(uint256[N_COINS] memory xp, uint256 A) internal pure returns (uint256) {
        uint256 S = xp[0] + xp[1];
        if (S == 0) return 0;

        uint256 Ann = A * N_COINS * N_COINS; // A * n^n (before A_PRECISION division)
        uint256 D = S; // initial guess: constant-sum solution

        for (uint256 i = 0; i < MAX_ITERATIONS; i++) {
            // D_P = D^(n+1) / (n^n * prod(xp)), computed iteratively to avoid overflow
            uint256 D_P = D;
            for (uint256 j = 0; j < N_COINS; j++) {
                D_P = D_P * D / (xp[j] * N_COINS + 1); // +1 to prevent div-by-zero
            }

            uint256 D_prev = D;
            // Newton's method step:
            // D = (Ann * S / A_PRECISION + N_COINS * D_P) * D
            //     / ((Ann - A_PRECISION) * D / A_PRECISION + (N_COINS + 1) * D_P)
            uint256 numerator = (Ann * S / A_PRECISION + N_COINS * D_P) * D;
            uint256 denominator = (Ann - A_PRECISION) * D / A_PRECISION + (N_COINS + 1) * D_P;
            D = numerator / denominator;

            // Check convergence (1 wei tolerance)
            if (D > D_prev) {
                if (D - D_prev <= 1) return D;
            } else {
                if (D_prev - D <= 1) return D;
            }
        }

        revert("StableSwapMath: D did not converge");
    }

    /// @notice Compute the new balance of token j after a swap changes token i's balance.
    /// @param i Index of the input token.
    /// @param j Index of the output token.
    /// @param x New precision-adjusted balance of token i (after adding dx).
    /// @param xp Current precision-adjusted balances.
    /// @param A Amplification coefficient (scaled by A_PRECISION).
    /// @param D The current invariant.
    /// @return y The new balance of token j that preserves D.
    function getY(
        uint256 i,
        uint256 j,
        uint256 x,
        uint256[N_COINS] memory xp,
        uint256 A,
        uint256 D
    ) internal pure returns (uint256) {
        require(i != j, "StableSwapMath: same token");
        require(i < N_COINS && j < N_COINS, "StableSwapMath: invalid index");

        uint256 Ann = A * N_COINS * N_COINS;

        // For a 2-token pool, S_ is just x (the known balance of the non-j token)
        // c = D^(n+1) / (n^n * Ann/A_PRECISION * prod(known_xp))
        uint256 c = D;
        uint256 S_ = 0;

        for (uint256 k = 0; k < N_COINS; k++) {
            uint256 _x;
            if (k == i) {
                _x = x;
            } else if (k == j) {
                continue;
            } else {
                _x = xp[k];
            }
            S_ += _x;
            c = c * D / (_x * N_COINS);
        }
        c = c * D * A_PRECISION / (Ann * N_COINS);

        uint256 b = S_ + D * A_PRECISION / Ann;

        // Newton's method to solve for y
        uint256 y = D; // initial guess
        for (uint256 k = 0; k < MAX_ITERATIONS; k++) {
            uint256 y_prev = y;
            y = (y * y + c) / (2 * y + b - D);

            if (y > y_prev) {
                if (y - y_prev <= 1) return y;
            } else {
                if (y_prev - y <= 1) return y;
            }
        }

        revert("StableSwapMath: y did not converge");
    }

    /// @notice Compute the balance of tokenIndex for a given D.
    /// @dev Used in single-sided liquidity removal. Same as getY but with
    ///      other balances held constant and a target D value.
    /// @param A Amplification coefficient.
    /// @param tokenIndex Index of the token whose balance we want.
    /// @param xp Current precision-adjusted balances.
    /// @param D Target invariant value.
    /// @return y The balance of tokenIndex at the target D.
    function getYD(
        uint256 A,
        uint256 tokenIndex,
        uint256[N_COINS] memory xp,
        uint256 D
    ) internal pure returns (uint256) {
        require(tokenIndex < N_COINS, "StableSwapMath: invalid index");

        uint256 Ann = A * N_COINS * N_COINS;

        uint256 c = D;
        uint256 S_ = 0;

        for (uint256 k = 0; k < N_COINS; k++) {
            if (k == tokenIndex) continue;
            S_ += xp[k];
            c = c * D / (xp[k] * N_COINS);
        }
        c = c * D * A_PRECISION / (Ann * N_COINS);

        uint256 b = S_ + D * A_PRECISION / Ann;

        uint256 y = D;
        for (uint256 k = 0; k < MAX_ITERATIONS; k++) {
            uint256 y_prev = y;
            y = (y * y + c) / (2 * y + b - D);

            if (y > y_prev) {
                if (y - y_prev <= 1) return y;
            } else {
                if (y_prev - y <= 1) return y;
            }
        }

        revert("StableSwapMath: yD did not converge");
    }
}
