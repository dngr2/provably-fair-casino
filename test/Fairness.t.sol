// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BaseTest} from "./Base.t.sol";
import {CommitRevealGame} from "../src/games/CommitRevealGame.sol";

/// @dev Tests of the provably-fair guarantees and the house edge. The core
///      claim is that a resolved outcome equals a fixed, public function of
///      (revealedSeed, blockhash(targetBlock), betId) and nothing else, so:
///        - the house has no input and cannot bias or grind an outcome;
///        - the player commits+reveals the seed BEFORE the entropy block, so
///          they cannot selectively abort a losing bet;
///        - changing either the seed or the blockhash changes the result, so
///          neither party alone controls it.
contract FairnessTest is BaseTest {
    event BetResolved(uint256 indexed betId, address indexed player, uint256 roll, bool win, uint256 payout);

    bytes32 internal constant SEED = keccak256("fair-seed");

    // --- the on-chain outcome equals the public RNG function --------------

    function test_resolvedOutcome_matchesPublicFormula_anyCaller() public {
        uint256 target = 40;
        uint256 stake = 100e18;
        bytes32 entropy = keccak256("entropy-A");

        _fund(player, stake);
        vm.startPrank(player);
        chip.approve(address(dice), stake);
        uint256 betId = dice.placeBet(_commit(player, SEED), target, stake);
        vm.stopPrank();

        (,, uint64 revealDeadline, uint64 targetBlock,,,,) = dice.getBet(betId);
        vm.roll(revealDeadline);
        vm.prank(player);
        dice.reveal(betId, SEED);
        vm.roll(uint256(targetBlock) + 1);
        vm.setBlockhash(targetBlock, entropy);

        (bool win, uint256 roll) = _diceOutcome(betId, SEED, entropy, target);
        uint256 payout = win ? dice.quotePayout(target, stake) : 0;

        // A completely unrelated address resolves; the emitted result must be
        // exactly the public prediction -> the house cannot have influenced it.
        vm.expectEmit(true, true, false, true, address(dice));
        emit BetResolved(betId, player, roll, win, payout);
        vm.prank(address(0xCAFE));
        dice.resolve(betId);
    }

    // --- neither party alone controls the outcome ------------------------

    function test_outcomeChangesWithBlockhash_playerCannotFix() public pure {
        // Fixed seed + betId, vary the (future) blockhash -> the roll changes.
        uint256 betId = 7;
        (, uint256 rollA) = _diceOutcome(betId, SEED, keccak256("bh-1"), 100);
        (, uint256 rollB) = _diceOutcome(betId, SEED, keccak256("bh-2"), 100);
        assertTrue(rollA != rollB, "blockhash must affect the outcome");
    }

    function test_outcomeChangesWithSeed_houseCannotFix() public pure {
        // Fixed blockhash + betId, vary the player's committed seed -> changes.
        uint256 betId = 7;
        bytes32 entropy = keccak256("bh-fixed");
        (, uint256 rollA) = _diceOutcome(betId, keccak256("seed-1"), entropy, 100);
        (, uint256 rollB) = _diceOutcome(betId, keccak256("seed-2"), entropy, 100);
        assertTrue(rollA != rollB, "client seed must affect the outcome");
    }

    // --- commitment binding: the seed cannot be swapped -------------------

    function test_commitBinding_wrongSeedRejected() public {
        uint256 stake = 100e18;
        _fund(player, stake);
        vm.startPrank(player);
        chip.approve(address(dice), stake);
        uint256 betId = dice.placeBet(_commit(player, SEED), 50, stake);
        // Any seed other than the committed one is rejected.
        vm.expectRevert(CommitRevealGame.BadReveal.selector);
        dice.reveal(betId, keccak256("different-seed"));
        vm.stopPrank();
    }

    // --- abort-resistance: reveal happens BEFORE the entropy block --------

    function test_revealPrecedesEntropyBlock() public {
        uint256 stake = 100e18;
        _fund(player, stake);
        vm.startPrank(player);
        chip.approve(address(dice), stake);
        uint256 betId = dice.placeBet(_commit(player, SEED), 50, stake);
        vm.stopPrank();

        (,, uint64 revealDeadline, uint64 targetBlock,,,,) = dice.getBet(betId);
        // The entropy block is strictly after the reveal deadline: at reveal
        // time the outcome is not yet knowable, so a player cannot selectively
        // abort a losing bet.
        assertGt(targetBlock, revealDeadline);

        vm.roll(revealDeadline);
        vm.prank(player);
        dice.reveal(betId, SEED);
        // Even after revealing, the outcome cannot be produced until the entropy
        // block is mined -> resolution cannot be pre-computed then aborted.
        vm.expectRevert(CommitRevealGame.NotYetResolvable.selector);
        dice.resolve(betId);
    }

    // --- exact expected value: EV favours the house by exactly edgeBps ----
    // These are deterministic (not statistical): they compute E[return] from
    // the payout formula and the design win probability and show the house
    // keeps `edgeBps` of every wagered chip.

    function test_diceEdge_exactExpectedValue() public view {
        uint256 stake = 1e18;
        // For each target: E[payout] = P(win) * gross = (target/100) * gross.
        // House keep = stake - E[payout] must equal ~edgeBps of the stake.
        uint256[5] memory targets = [uint256(10), 25, 50, 75, 90];
        for (uint256 i = 0; i < targets.length; i++) {
            uint256 target = targets[i];
            uint256 gross = dice.quotePayout(target, stake);
            uint256 expectedPayout = (target * gross) / 100; // E[payout]
            assertLt(expectedPayout, stake, "house must keep an edge");
            uint256 houseKeepBps = ((stake - expectedPayout) * 10_000) / stake;
            // Flooring rounds in the house's favour, so realised edge >= design.
            assertGe(houseKeepBps, EDGE_BPS);
            assertLe(houseKeepBps, EDGE_BPS + 100); // within rounding dust
        }
    }

    function test_coinEdge_exactExpectedValue() public view {
        uint256 stake = 1e18;
        uint256 gross = coin.quotePayout(stake);
        uint256 expectedPayout = gross / 2; // P(win) = 1/2
        assertLt(expectedPayout, stake);
        uint256 houseKeepBps = ((stake - expectedPayout) * 10_000) / stake;
        assertGe(houseKeepBps, EDGE_BPS);
        assertLe(houseKeepBps, EDGE_BPS + 100);
    }

    // --- statistical: the RNG is uniform over many resolved bets ----------
    // Uniform win frequency (matching the design probability) is what makes the
    // exact-EV edge above actually materialise in play.

    function test_diceWinFrequency_statistical() public {
        uint256 n = 800;
        uint256 target = 50; // design win probability 50%
        uint256 stake = 10e18;
        uint256 wins;
        for (uint256 i = 0; i < n; i++) {
            (bool win,) = _runDice(target, stake, keccak256(abi.encode("s", i)), keccak256(abi.encode("e", i)));
            if (win) wins++;
        }
        // ~4.6 std-devs of slack; robust, not flaky.
        assertApproxEqAbs(wins, n / 2, n / 12);
    }

    function test_diceWinFrequency_lowTarget_statistical() public {
        uint256 n = 800;
        uint256 target = 20; // design win probability 20%
        uint256 stake = 10e18;
        uint256 wins;
        for (uint256 i = 0; i < n; i++) {
            (bool win,) = _runDice(target, stake, keccak256(abi.encode("lt", i)), keccak256(abi.encode("le", i)));
            if (win) wins++;
        }
        // Expected 160; generous band around it.
        assertApproxEqAbs(wins, (n * target) / 100, n / 12);
    }

    function test_coinWinFrequency_statistical() public {
        uint256 n = 600;
        uint256 side = 0;
        uint256 stake = 10e18;
        uint256 wins;
        for (uint256 i = 0; i < n; i++) {
            bool win = _runCoin(side, stake, keccak256(abi.encode("cs", i)), keccak256(abi.encode("ce", i)));
            if (win) wins++;
        }
        assertApproxEqAbs(wins, n / 2, n / 10);
    }

    // --- helpers ---------------------------------------------------------

    function _runDice(uint256 target, uint256 stake, bytes32 seed, bytes32 entropy)
        internal
        returns (bool win, uint256 roll)
    {
        _fund(player, stake);
        vm.startPrank(player);
        chip.approve(address(dice), stake);
        uint256 betId = dice.placeBet(_commit(player, seed), target, stake);
        vm.stopPrank();
        (,, uint64 revealDeadline, uint64 targetBlock,,,,) = dice.getBet(betId);
        vm.roll(revealDeadline);
        vm.prank(player);
        dice.reveal(betId, seed);
        vm.roll(uint256(targetBlock) + 1);
        vm.setBlockhash(targetBlock, entropy);
        dice.resolve(betId);
        (win, roll) = _diceOutcome(betId, seed, entropy, target);
    }

    function _runCoin(uint256 side, uint256 stake, bytes32 seed, bytes32 entropy) internal returns (bool win) {
        _fund(player, stake);
        vm.startPrank(player);
        chip.approve(address(coin), stake);
        uint256 betId = coin.placeBet(_commit(player, seed), side, stake);
        vm.stopPrank();
        (,, uint64 revealDeadline, uint64 targetBlock,,,,) = coin.getBet(betId);
        vm.roll(revealDeadline);
        vm.prank(player);
        coin.reveal(betId, seed);
        vm.roll(uint256(targetBlock) + 1);
        vm.setBlockhash(targetBlock, entropy);
        coin.resolve(betId);
        uint256 rnd = uint256(keccak256(abi.encode(seed, entropy, betId)));
        win = (rnd % 2) == side;
    }
}
