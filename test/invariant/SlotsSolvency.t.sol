// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {HouseBankroll} from "../../src/HouseBankroll.sol";
import {Slots} from "../../src/games/Slots.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {SlotsHandler} from "./SlotsHandler.sol";

/// @title Slots bankroll-solvency invariants
/// @notice The same load-bearing solvency property as the core bankroll suite,
///         but driven by REAL 3-reel slot spins running the full commit-reveal
///         lifecycle (open -> reveal -> resolve | void) against a shared vault.
///         Each spin reserves the top jackpot gross yet settles a VARIABLE combo
///         payout, so this exercises the variable-payout resolution path. No
///         sequence of deposits, withdrawals, spins, settlements or refunds can
///         make the vault owe more than it holds.
contract SlotsSolvencyTest is Test {
    MockERC20 internal chip;
    HouseBankroll internal vault;
    Slots internal slots;
    SlotsHandler internal handler;

    address internal owner = address(0xA11CE);

    function setUp() public {
        chip = new MockERC20();
        vm.prank(owner);
        vault = new HouseBankroll(chip, owner, 1_000, 5_000); // 10% / 50%

        slots = new Slots(vault);
        handler = new SlotsHandler(vault, chip, slots);

        vm.prank(owner);
        vault.registerGame(address(slots));

        // Seed initial liquidity so spins are possible from block zero.
        chip.mint(address(this), 500_000e18);
        chip.approve(address(vault), 500_000e18);
        vault.deposit(500_000e18, address(this));

        targetContract(address(handler));
    }

    /// @notice CORE SOLVENCY with live jackpot-sized slots exposure: the vault's
    ///         chip balance always covers every chip of outstanding reserved
    ///         payout.
    /// forge-config: default.invariant.fail-on-revert = true
    function invariant_slots_solvent() public view {
        assertGe(chip.balanceOf(address(vault)), vault.totalReserved());
    }

    /// @notice Exact balance-sheet identity across the slots lifecycle: every chip
    ///         in the vault is accounted for by (seed + deposits + stakes) -
    ///         (withdrawals + payouts + refunds), with variable combo payouts.
    /// forge-config: default.invariant.fail-on-revert = true
    function invariant_slots_balanceSheetIdentity() public view {
        uint256 totalIn = _seedLiquidity() + handler.gDeposited() + handler.gStaked();
        uint256 totalOut = handler.gWithdrawn() + handler.gPaidOut() + handler.gRefunded();
        assertEq(chip.balanceOf(address(vault)), totalIn - totalOut);
    }

    /// @notice The vault's reserved counter exactly matches the sum of reserved
    ///         (jackpot) gross over the slots reservations the handler believes
    ///         are open.
    /// forge-config: default.invariant.fail-on-revert = true
    function invariant_slots_reservedMatchesGhost() public view {
        assertEq(vault.totalReserved(), handler.gOpenGross());
    }

    /// @notice freeAssets is exactly the unreserved balance at all times.
    /// forge-config: default.invariant.fail-on-revert = true
    function invariant_slots_freeAssetsConsistent() public view {
        assertEq(vault.freeAssets(), chip.balanceOf(address(vault)) - vault.totalReserved());
    }

    function _seedLiquidity() internal pure returns (uint256) {
        return 500_000e18;
    }
}
