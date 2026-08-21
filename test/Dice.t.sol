// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BaseTest} from "./Base.t.sol";
import {Dice} from "../src/games/Dice.sol";
import {CommitRevealGame} from "../src/games/CommitRevealGame.sol";
import {HouseBankroll} from "../src/HouseBankroll.sol";

contract DiceTest is BaseTest {
    bytes32 internal constant SEED = keccak256("player-seed");

    // --- payout math -----------------------------------------------------

    function test_quotePayout_matchesFormula() public view {
        uint256 stake = 100e18;
        // target 50, edge 1%: 100 * 9900 / (100*50) = 100 * 1.98 = 198
        assertEq(dice.quotePayout(50, stake), 198e18);
        // target 2, edge 1%: 100 * 9900 / (100*2) = 4950
        assertEq(dice.quotePayout(2, stake), 4950e18);
    }

    function test_placeBet_reservesGrossAndPullsStake() public {
        uint256 stake = 100e18;
        uint256 gross = dice.quotePayout(50, stake);
        uint256 assetsBefore = vault.totalAssets();

        _fund(player, stake);
        vm.startPrank(player);
        chip.approve(address(dice), stake);
        uint256 betId = dice.placeBet(_commit(player, SEED), 50, stake);
        vm.stopPrank();

        assertEq(vault.totalReserved(), gross);
        assertEq(vault.totalAssets(), assetsBefore + stake); // stake now in vault
        assertEq(chip.balanceOf(player), 0);
        (address p, CommitRevealGame.Status s,,,,,,) = dice.getBet(betId);
        assertEq(p, player);
        assertEq(uint256(s), uint256(CommitRevealGame.Status.Pending));
    }

    // --- lifecycle: win --------------------------------------------------

    function test_fullLifecycle_win_paysGross() public {
        uint256 stake = 100e18;
        uint256 target = 50;
        uint256 gross = dice.quotePayout(target, stake);
        bytes32 entropy = _findDiceEntropy(0, SEED, target, true);

        (uint256 betId, uint256 roll, bool win) = _playDice(player, target, stake, SEED, entropy);
        assertTrue(win);
        assertLt(roll, target);
        // player funded `stake`, wagered it, and received `gross` back.
        assertEq(chip.balanceOf(player), gross);
        assertEq(vault.totalReserved(), 0);
        (, CommitRevealGame.Status s,,,,,,) = dice.getBet(betId);
        assertEq(uint256(s), uint256(CommitRevealGame.Status.Resolved));
    }

    function test_fullLifecycle_loss_keepsStake() public {
        uint256 stake = 100e18;
        uint256 target = 50;
        uint256 vaultBefore = vault.totalAssets();
        bytes32 entropy = _findDiceEntropy(0, SEED, target, false);

        (, uint256 roll, bool win) = _playDice(player, target, stake, SEED, entropy);
        assertFalse(win);
        assertGe(roll, target);
        assertEq(chip.balanceOf(player), 0); // lost the stake
        assertEq(vault.totalReserved(), 0);
        assertEq(vault.totalAssets(), vaultBefore + stake); // house kept the stake
    }

    // --- caps propagate from the bankroll --------------------------------

    function test_placeBet_revertsWhenGrossExceedsMaxBet() public {
        // target 1 => ~99x multiplier; a modest stake blows past the 10% cap.
        uint256 stake = 2_000e18;
        _fund(player, stake);
        vm.startPrank(player);
        chip.approve(address(dice), stake);
        vm.expectRevert(HouseBankroll.BetTooLarge.selector);
        dice.placeBet(_commit(player, SEED), 1, stake);
        vm.stopPrank();
    }

    function test_placeBet_revertsOnNonPositiveEdgePayout() public {
        // target 99 at 1% edge => gross == stake => degenerate, must revert.
        uint256 stake = 100e18;
        _fund(player, stake);
        vm.startPrank(player);
        chip.approve(address(dice), stake);
        vm.expectRevert(CommitRevealGame.NonPositiveEdgePayout.selector);
        dice.placeBet(_commit(player, SEED), 99, stake);
        vm.stopPrank();
    }

    function test_placeBet_invalidTargetReverts() public {
        _fund(player, 10e18);
        vm.startPrank(player);
        chip.approve(address(dice), 10e18);
        vm.expectRevert(Dice.InvalidTarget.selector);
        dice.placeBet(_commit(player, SEED), 0, 10e18);
        vm.expectRevert(Dice.InvalidTarget.selector);
        dice.placeBet(_commit(player, SEED), 100, 10e18);
        vm.stopPrank();
    }

    function test_placeBet_zeroStakeReverts() public {
        vm.prank(player);
        vm.expectRevert(CommitRevealGame.ZeroStake.selector);
        dice.placeBet(_commit(player, SEED), 50, 0);
    }

    // --- reveal errors ---------------------------------------------------

    function _openBet(uint256 target, uint256 stake) internal returns (uint256 betId) {
        _fund(player, stake);
        vm.startPrank(player);
        chip.approve(address(dice), stake);
        betId = dice.placeBet(_commit(player, SEED), target, stake);
        vm.stopPrank();
    }

    function test_reveal_badSeedReverts() public {
        uint256 id = _openBet(50, 100e18);
        vm.prank(player);
        vm.expectRevert(CommitRevealGame.BadReveal.selector);
        dice.reveal(id, keccak256("wrong"));
    }

    function test_reveal_wrongCallerReverts() public {
        uint256 id = _openBet(50, 100e18);
        vm.prank(address(0xDEAD));
        vm.expectRevert(CommitRevealGame.NotPlayer.selector);
        dice.reveal(id, SEED);
    }

    function test_reveal_afterWindowReverts() public {
        uint256 id = _openBet(50, 100e18);
        (,, uint64 revealDeadline,,,,,) = dice.getBet(id);
        vm.roll(uint256(revealDeadline) + 1);
        vm.prank(player);
        vm.expectRevert(CommitRevealGame.RevealWindowClosed.selector);
        dice.reveal(id, SEED);
    }

    function test_reveal_twiceReverts() public {
        uint256 id = _openBet(50, 100e18);
        vm.startPrank(player);
        dice.reveal(id, SEED);
        vm.expectRevert(CommitRevealGame.WrongStatus.selector);
        dice.reveal(id, SEED);
        vm.stopPrank();
    }

    // --- resolve errors --------------------------------------------------

    function test_resolve_beforeTargetReverts() public {
        uint256 id = _openBet(50, 100e18);
        vm.prank(player);
        dice.reveal(id, SEED);
        vm.expectRevert(CommitRevealGame.NotYetResolvable.selector);
        dice.resolve(id);
    }

    function test_resolve_entropyUnavailableReverts() public {
        uint256 id = _openBet(50, 100e18);
        vm.prank(player);
        dice.reveal(id, SEED);
        (,,, uint64 targetBlock,,,,) = dice.getBet(id);
        // Roll past the 256-block blockhash horizon so blockhash(target) == 0.
        vm.roll(uint256(targetBlock) + 257);
        vm.expectRevert(CommitRevealGame.EntropyUnavailable.selector);
        dice.resolve(id);
    }

    // --- void / refund paths --------------------------------------------

    function test_void_pendingAfterWindow_refundsStake() public {
        uint256 stake = 100e18;
        uint256 id = _openBet(50, stake);
        (,, uint64 revealDeadline,,,,,) = dice.getBet(id);
        vm.roll(uint256(revealDeadline) + 1);

        dice.voidBet(id);
        assertEq(chip.balanceOf(player), stake); // fully refunded
        assertEq(vault.totalReserved(), 0);
        (, CommitRevealGame.Status s,,,,,,) = dice.getBet(id);
        assertEq(uint256(s), uint256(CommitRevealGame.Status.Voided));
    }

    function test_void_pendingBeforeWindowReverts() public {
        uint256 id = _openBet(50, 100e18);
        vm.expectRevert(CommitRevealGame.RevealWindowOpen.selector);
        dice.voidBet(id);
    }

    function test_void_revealedAfterExpiry_refundsStake() public {
        uint256 stake = 100e18;
        uint256 id = _openBet(50, stake);
        (,, uint64 revealDeadline, uint64 targetBlock,,,,) = dice.getBet(id);
        vm.roll(revealDeadline);
        vm.prank(player);
        dice.reveal(id, SEED);
        // entropy block ages out of the blockhash horizon
        vm.roll(uint256(targetBlock) + 257);

        dice.voidBet(id);
        assertEq(chip.balanceOf(player), stake);
        assertEq(vault.totalReserved(), 0);
    }

    function test_void_revealedBeforeExpiryReverts() public {
        uint256 id = _openBet(50, 100e18);
        (,, uint64 revealDeadline, uint64 targetBlock,,,,) = dice.getBet(id);
        vm.roll(revealDeadline);
        vm.prank(player);
        dice.reveal(id, SEED);
        vm.roll(uint256(targetBlock) + 10); // within horizon
        vm.expectRevert(CommitRevealGame.NotYetExpired.selector);
        dice.voidBet(id);
    }

    function test_void_afterResolveReverts() public {
        uint256 target = 50;
        bytes32 entropy = _findDiceEntropy(0, SEED, target, true);
        (uint256 betId,,) = _playDice(player, target, 100e18, SEED, entropy);
        vm.expectRevert(CommitRevealGame.WrongStatus.selector);
        dice.voidBet(betId);
    }

    function test_resolve_twiceReverts() public {
        uint256 target = 50;
        bytes32 entropy = _findDiceEntropy(0, SEED, target, true);
        (uint256 betId,,) = _playDice(player, target, 100e18, SEED, entropy);
        vm.expectRevert(CommitRevealGame.WrongStatus.selector);
        dice.resolve(betId);
    }
}
