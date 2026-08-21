// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {HouseBankroll} from "../../src/HouseBankroll.sol";
import {Roulette} from "../../src/games/Roulette.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {RouletteHandler} from "./RouletteHandler.sol";

/// @title Roulette bankroll-solvency invariants
/// @notice The same load-bearing solvency property as the core bankroll suite,
///         but driven by REAL European-roulette bets running the full
///         commit-reveal lifecycle (open -> reveal -> resolve | void) against a
///         shared vault. No sequence of deposits, withdrawals, roulette bets,
///         settlements or refunds can make the vault owe more than it holds.
contract RouletteSolvencyTest is Test {
    MockERC20 internal chip;
    HouseBankroll internal vault;
    Roulette internal roulette;
    RouletteHandler internal handler;

    address internal owner = address(0xA11CE);

    function setUp() public {
        chip = new MockERC20();
        vm.prank(owner);
        vault = new HouseBankroll(chip, owner, 1_000, 5_000); // 10% / 50%

        roulette = new Roulette(vault);
        handler = new RouletteHandler(vault, chip, roulette);

        vm.prank(owner);
        vault.registerGame(address(roulette));

        // Seed initial liquidity so bets are possible from block zero.
        chip.mint(address(this), 500_000e18);
        chip.approve(address(vault), 500_000e18);
        vault.deposit(500_000e18, address(this));

        targetContract(address(handler));
    }

    /// @notice CORE SOLVENCY with live roulette exposure: the vault's chip
    ///         balance always covers every chip of outstanding reserved payout.
    /// forge-config: default.invariant.fail-on-revert = true
    function invariant_roulette_solvent() public view {
        assertGe(chip.balanceOf(address(vault)), vault.totalReserved());
    }

    /// @notice Exact balance-sheet identity across the roulette lifecycle: every
    ///         chip in the vault is accounted for by
    ///         (seed + deposits + stakes) - (withdrawals + payouts + refunds).
    /// forge-config: default.invariant.fail-on-revert = true
    function invariant_roulette_balanceSheetIdentity() public view {
        uint256 totalIn = _seedLiquidity() + handler.gDeposited() + handler.gStaked();
        uint256 totalOut = handler.gWithdrawn() + handler.gPaidOut() + handler.gRefunded();
        assertEq(chip.balanceOf(address(vault)), totalIn - totalOut);
    }

    /// @notice The vault's reserved counter exactly matches the sum of gross over
    ///         the roulette reservations the handler believes are open.
    /// forge-config: default.invariant.fail-on-revert = true
    function invariant_roulette_reservedMatchesGhost() public view {
        assertEq(vault.totalReserved(), handler.gOpenGross());
    }

    /// @notice freeAssets is exactly the unreserved balance at all times.
    /// forge-config: default.invariant.fail-on-revert = true
    function invariant_roulette_freeAssetsConsistent() public view {
        assertEq(vault.freeAssets(), chip.balanceOf(address(vault)) - vault.totalReserved());
    }

    function _seedLiquidity() internal pure returns (uint256) {
        return 500_000e18;
    }
}
