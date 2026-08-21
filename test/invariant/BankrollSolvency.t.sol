// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {HouseBankroll} from "../../src/HouseBankroll.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {BankrollHandler} from "./BankrollHandler.sol";

/// @title BankrollSolvency invariants
/// @notice The load-bearing property of the whole system: the bankroll is
///         always solvent. No sequence of deposits, withdrawals, bet
///         reservations, settlements or refunds can make the vault owe more
///         than it holds, let a player extract more than a bet's reserved
///         payout, or let an LP withdraw reserved funds.
contract BankrollSolvencyTest is Test {
    MockERC20 internal chip;
    HouseBankroll internal vault;
    BankrollHandler internal handler;

    address internal owner = address(0xA11CE);

    function setUp() public {
        chip = new MockERC20();
        vm.prank(owner);
        vault = new HouseBankroll(chip, owner, 1_000, 5_000); // 10% / 50%

        handler = new BankrollHandler(vault, chip);
        vm.prank(owner);
        vault.registerGame(address(handler));

        // Seed some initial liquidity so bets are possible from block zero.
        chip.mint(address(this), 500_000e18);
        chip.approve(address(vault), 500_000e18);
        vault.deposit(500_000e18, address(this));

        targetContract(address(handler));
    }

    /// @notice CORE SOLVENCY: the vault's chip balance always covers every
    ///         chip of outstanding reserved payout.
    /// forge-config: default.invariant.fail-on-revert = true
    function invariant_solvent() public view {
        assertGe(chip.balanceOf(address(vault)), vault.totalReserved());
    }

    /// @notice Exact balance-sheet identity: every chip in the vault is
    ///         accounted for by (seed + deposits + stakes) - (withdrawals +
    ///         payouts + refunds). Proves no chips are created or lost anywhere.
    /// forge-config: default.invariant.fail-on-revert = true
    function invariant_balanceSheetIdentity() public view {
        uint256 totalIn = _seedLiquidity() + handler.gDeposited() + handler.gStaked();
        uint256 totalOut = handler.gWithdrawn() + handler.gPaidOut() + handler.gRefunded();
        assertEq(chip.balanceOf(address(vault)), totalIn - totalOut);
    }

    /// @notice The vault's aggregate-exposure counter exactly matches the sum
    ///         of gross over the reservations we believe are open. (The
    ///         exposure-cap is reserve-time admission control, not a permanent
    ///         ratio: LPs withdrawing free liquidity may raise the reserved
    ///         fraction, but solvency — asserted separately — still holds.)
    /// forge-config: default.invariant.fail-on-revert = true
    function invariant_reservedMatchesGhost() public view {
        assertEq(vault.totalReserved(), handler.gOpenGross());
    }

    /// @notice freeAssets is exactly the unreserved balance and is always
    ///         withdrawable-in-principle (balance - reserved).
    /// forge-config: default.invariant.fail-on-revert = true
    function invariant_freeAssetsConsistent() public view {
        assertEq(vault.freeAssets(), chip.balanceOf(address(vault)) - vault.totalReserved());
    }

    function _seedLiquidity() internal pure returns (uint256) {
        return 500_000e18;
    }
}
