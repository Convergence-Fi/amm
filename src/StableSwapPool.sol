// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/utils/ReentrancyGuard.sol";
import {LPToken} from "./LPToken.sol";
import {StableSwapMath} from "./StableSwapMath.sol";

/// @title StableSwapPool
/// @notice A Curve-style StableSwap AMM for 2 pegged assets.
/// @dev Uses the StableSwap invariant for low-slippage swaps between stablecoins.
contract StableSwapPool is ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant N_COINS = 2;
    uint256 public constant FEE_DENOMINATOR = 1e10;
    uint256 public constant A_PRECISION = 100;

    IERC20[N_COINS] public coins;
    uint256[N_COINS] public balances;
    uint256[N_COINS] public multipliers; // 10^(18 - decimals) for normalization

    uint256 public A; // Amplification coefficient (* A_PRECISION)
    uint256 public fee; // Swap fee in FEE_DENOMINATOR units (e.g., 4000000 = 0.04%)
    uint256 public adminFee; // Fraction of swap fee for admin (e.g., 5e9 = 50%)
    address public admin;

    LPToken public lpToken;

    event TokenExchange(
        address indexed buyer, uint256 soldId, uint256 tokensSold, uint256 boughtId, uint256 tokensBought
    );
    event AddLiquidity(address indexed provider, uint256[N_COINS] tokenAmounts, uint256 mintAmount);
    event RemoveLiquidity(address indexed provider, uint256[N_COINS] tokenAmounts);
    event RemoveLiquiditySingleCoin(address indexed provider, uint256 tokenIndex, uint256 tokenAmount);

    constructor(
        address[N_COINS] memory _coins,
        uint256[N_COINS] memory _decimals,
        uint256 _A,
        uint256 _fee,
        uint256 _adminFee
    ) {
        for (uint256 i = 0; i < N_COINS; i++) {
            require(_coins[i] != address(0), "zero address");
            require(_decimals[i] <= 18, "decimals too high");
            coins[i] = IERC20(_coins[i]);
            multipliers[i] = 10 ** (18 - _decimals[i]);
        }
        A = _A;
        fee = _fee;
        adminFee = _adminFee;
        admin = msg.sender;
        lpToken = new LPToken("StableSwap LP", "ssLP");
    }

    // ─── Views ───────────────────────────────────────────────────────────

    /// @notice Returns precision-adjusted balances (normalized to 18 decimals).
    function _xp() internal view returns (uint256[N_COINS] memory xp) {
        for (uint256 i = 0; i < N_COINS; i++) {
            xp[i] = balances[i] * multipliers[i];
        }
    }

    /// @notice Get the virtual price of the LP token (value of 1 LP in units of D).
    function getVirtualPrice() external view returns (uint256) {
        uint256 D = StableSwapMath.getD(_xp(), A);
        uint256 totalSupply = lpToken.totalSupply();
        if (totalSupply == 0) return 0;
        return D * 1e18 / totalSupply;
    }

    /// @notice Calculate the expected output for a swap (before fees).
    function getDy(uint256 i, uint256 j, uint256 dx) external view returns (uint256) {
        uint256[N_COINS] memory xp = _xp();
        uint256 D = StableSwapMath.getD(xp, A);
        uint256 x = xp[i] + dx * multipliers[i];
        uint256 y = StableSwapMath.getY(i, j, x, xp, A, D);
        uint256 dy = xp[j] - y - 1;
        uint256 dyFee = dy * fee / FEE_DENOMINATOR;
        return (dy - dyFee) / multipliers[j];
    }

    // ─── Swap ────────────────────────────────────────────────────────────

    /// @notice Swap token i for token j.
    /// @param i Index of input token.
    /// @param j Index of output token.
    /// @param dx Amount of input token (in token's native decimals).
    /// @param minDy Minimum output amount (slippage protection).
    /// @return dy Amount of output token received.
    function exchange(uint256 i, uint256 j, uint256 dx, uint256 minDy)
        external
        nonReentrant
        returns (uint256 dy)
    {
        require(i < N_COINS && j < N_COINS && i != j, "invalid indices");
        require(dx > 0, "dx must be > 0");

        uint256[N_COINS] memory xp = _xp();
        uint256 D = StableSwapMath.getD(xp, A);

        // New balance of input token after swap
        uint256 x = xp[i] + dx * multipliers[i];
        // Compute new balance of output token
        uint256 y = StableSwapMath.getY(i, j, x, xp, A, D);

        // Raw output (precision-adjusted)
        uint256 dyRaw = xp[j] - y - 1; // -1 for rounding safety
        uint256 dyFee = dyRaw * fee / FEE_DENOMINATOR;

        // Convert back to token's native decimals
        dy = (dyRaw - dyFee) / multipliers[j];
        require(dy >= minDy, "slippage");

        uint256 dyAdminFee = dyFee * adminFee / FEE_DENOMINATOR / multipliers[j];

        // Update internal balances
        balances[i] += dx;
        balances[j] -= (dy + dyAdminFee);

        // Transfer tokens
        coins[i].safeTransferFrom(msg.sender, address(this), dx);
        coins[j].safeTransfer(msg.sender, dy);

        emit TokenExchange(msg.sender, i, dx, j, dy);
    }

    // ─── Add Liquidity ───────────────────────────────────────────────────

    /// @notice Add liquidity to the pool.
    /// @param amounts Token amounts to deposit (in native decimals).
    /// @param minMintAmount Minimum LP tokens to mint (slippage protection).
    /// @return mintAmount LP tokens minted.
    function addLiquidity(uint256[N_COINS] calldata amounts, uint256 minMintAmount)
        external
        nonReentrant
        returns (uint256 mintAmount)
    {
        uint256 totalSupply = lpToken.totalSupply();
        uint256[N_COINS] memory oldBalances = balances;
        uint256[N_COINS] memory xp = _xp();

        uint256 D0 = totalSupply > 0 ? StableSwapMath.getD(xp, A) : 0;

        // Compute new balances
        uint256[N_COINS] memory newBalances;
        for (uint256 i = 0; i < N_COINS; i++) {
            if (totalSupply == 0) {
                require(amounts[i] > 0, "initial deposit requires all coins");
            }
            newBalances[i] = oldBalances[i] + amounts[i];
        }

        // Compute D after deposit
        uint256[N_COINS] memory newXp;
        for (uint256 i = 0; i < N_COINS; i++) {
            newXp[i] = newBalances[i] * multipliers[i];
        }
        uint256 D1 = StableSwapMath.getD(newXp, A);
        require(D1 > D0, "D must increase");

        if (totalSupply == 0) {
            mintAmount = D1;
        } else {
            // Apply imbalance fee: charge fees on the portion that deviates from balanced deposit
            uint256 _fee = fee * N_COINS / (4 * (N_COINS - 1));
            uint256[N_COINS] memory adjustedBalances;

            for (uint256 i = 0; i < N_COINS; i++) {
                uint256 idealBalance = oldBalances[i] * D1 / D0;
                uint256 diff;
                if (newBalances[i] > idealBalance) {
                    diff = newBalances[i] - idealBalance;
                } else {
                    diff = idealBalance - newBalances[i];
                }
                adjustedBalances[i] = newBalances[i] - (diff * _fee / FEE_DENOMINATOR);
            }

            // Recompute D with fee-adjusted balances
            for (uint256 i = 0; i < N_COINS; i++) {
                newXp[i] = adjustedBalances[i] * multipliers[i];
            }
            uint256 D2 = StableSwapMath.getD(newXp, A);
            mintAmount = totalSupply * (D2 - D0) / D0;
        }

        require(mintAmount >= minMintAmount, "slippage");

        // Transfer tokens in and update balances
        for (uint256 i = 0; i < N_COINS; i++) {
            if (amounts[i] > 0) {
                coins[i].safeTransferFrom(msg.sender, address(this), amounts[i]);
                balances[i] = oldBalances[i] + amounts[i];
            }
        }

        lpToken.mint(msg.sender, mintAmount);
        emit AddLiquidity(msg.sender, amounts, mintAmount);
    }

    // ─── Remove Liquidity (Proportional) ─────────────────────────────────

    /// @notice Remove liquidity proportionally (no fees).
    /// @param lpAmount LP tokens to burn.
    /// @param minAmounts Minimum token amounts to receive.
    /// @return amounts Token amounts returned.
    function removeLiquidity(uint256 lpAmount, uint256[N_COINS] calldata minAmounts)
        external
        nonReentrant
        returns (uint256[N_COINS] memory amounts)
    {
        uint256 totalSupply = lpToken.totalSupply();
        require(lpAmount > 0, "lpAmount must be > 0");

        for (uint256 i = 0; i < N_COINS; i++) {
            amounts[i] = balances[i] * lpAmount / totalSupply;
            require(amounts[i] >= minAmounts[i], "slippage");
            balances[i] -= amounts[i];
            coins[i].safeTransfer(msg.sender, amounts[i]);
        }

        lpToken.burn(msg.sender, lpAmount);
        emit RemoveLiquidity(msg.sender, amounts);
    }

    // ─── Remove Liquidity (Single Coin) ──────────────────────────────────

    /// @notice Calculate expected output for single-sided liquidity removal.
    function calcWithdrawOneCoin(uint256 lpAmount, uint256 tokenIndex)
        external
        view
        returns (uint256 dy, uint256 dyFee)
    {
        (dy, dyFee) = _calcWithdrawOneCoin(lpAmount, tokenIndex);
    }

    function _calcWithdrawOneCoin(uint256 lpAmount, uint256 tokenIndex)
        internal
        view
        returns (uint256 dy, uint256 dyFee)
    {
        require(tokenIndex < N_COINS, "invalid index");
        uint256 totalSupply = lpToken.totalSupply();

        uint256[N_COINS] memory xp = _xp();
        uint256 D0 = StableSwapMath.getD(xp, A);
        uint256 D1 = D0 - (lpAmount * D0 / totalSupply);

        // What the balance of tokenIndex would be at D1 if others stayed same
        uint256 newY = StableSwapMath.getYD(A, tokenIndex, xp, D1);

        // Apply fee on the imbalanced portion
        // For each token, compute the difference between the actual new balance
        // and the ideal proportional reduction
        uint256 _fee = fee * N_COINS / (4 * (N_COINS - 1));
        uint256[N_COINS] memory xpReduced;
        for (uint256 i = 0; i < N_COINS; i++) {
            uint256 idealBalance = xp[i] * D1 / D0;
            uint256 newBalance = (i == tokenIndex) ? newY : xp[i];
            uint256 diff;
            if (newBalance > idealBalance) {
                diff = newBalance - idealBalance;
            } else {
                diff = idealBalance - newBalance;
            }
            xpReduced[i] = xp[i] - (_fee * diff / FEE_DENOMINATOR);
        }

        uint256 newYReduced = StableSwapMath.getYD(A, tokenIndex, xpReduced, D1);

        dy = (xpReduced[tokenIndex] - newYReduced - 1) / multipliers[tokenIndex];
        dyFee = (xp[tokenIndex] - newY - dy * multipliers[tokenIndex]) / multipliers[tokenIndex];
    }

    /// @notice Remove liquidity as a single token.
    /// @param lpAmount LP tokens to burn.
    /// @param tokenIndex Index of the token to receive.
    /// @param minAmount Minimum token amount to receive.
    /// @return dy Token amount returned.
    function removeLiquiditySingleCoin(uint256 lpAmount, uint256 tokenIndex, uint256 minAmount)
        external
        nonReentrant
        returns (uint256 dy)
    {
        require(lpAmount > 0, "lpAmount must be > 0");
        (dy,) = _calcWithdrawOneCoin(lpAmount, tokenIndex);
        require(dy >= minAmount, "slippage");

        balances[tokenIndex] -= dy;
        lpToken.burn(msg.sender, lpAmount);
        coins[tokenIndex].safeTransfer(msg.sender, dy);

        emit RemoveLiquiditySingleCoin(msg.sender, tokenIndex, dy);
    }

    // ─── Admin ───────────────────────────────────────────────────────────

    /// @notice Withdraw accumulated admin fees.
    function withdrawAdminFees() external {
        require(msg.sender == admin, "only admin");
        for (uint256 i = 0; i < N_COINS; i++) {
            uint256 balance = coins[i].balanceOf(address(this));
            uint256 surplus = balance - balances[i];
            if (surplus > 0) {
                coins[i].safeTransfer(admin, surplus);
            }
        }
    }

    /// @notice Update fee parameters.
    function setFee(uint256 _fee, uint256 _adminFee) external {
        require(msg.sender == admin, "only admin");
        require(_fee <= 5e8, "fee too high"); // max 5%
        require(_adminFee <= FEE_DENOMINATOR, "admin fee too high");
        fee = _fee;
        adminFee = _adminFee;
    }

    /// @notice Update amplification coefficient.
    /// @dev In production, this should be ramped over time. Simplified for now.
    function setA(uint256 _A) external {
        require(msg.sender == admin, "only admin");
        require(_A > 0 && _A <= 1000000 * A_PRECISION, "A out of range");
        A = _A;
    }
}
