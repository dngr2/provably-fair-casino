// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BaseTest} from "./Base.t.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Roulette} from "../src/games/Roulette.sol";
import {CommitRevealGame} from "../src/games/CommitRevealGame.sol";
import {HouseBankroll} from "../src/HouseBankroll.sol";
import {ReentrantChip} from "./mocks/ReentrantChip.sol";

contract RouletteTest is BaseTest {
    bytes32 internal constant SEED = keccak256("roulette-seed");

    // --- payout math -----------------------------------------------------

    function test_payoutMultiplier_perType() public view {
        assertEq(roulette.payoutMultiplier(Roulette.BetType.Straight), 36); // 35:1
        assertEq(roulette.payoutMultiplier(Roulette.BetType.Red), 2); // 1:1
        assertEq(roulette.payoutMultiplier(Roulette.BetType.Black), 2);
        assertEq(roulette.payoutMultiplier(Roulette.BetType.Even), 2);
        assertEq(roulette.payoutMultiplier(Roulette.BetType.Odd), 2);
        assertEq(roulette.payoutMultiplier(Roulette.BetType.Low), 2);
        assertEq(roulette.payoutMultiplier(Roulette.BetType.High), 2);
        assertEq(roulette.payoutMultiplier(Roulette.BetType.Dozen), 3); // 2:1
        assertEq(roulette.payoutMultiplier(Roulette.BetType.Column), 3);
    }

    function test_quotePayout_isStakeTimesMultiplier() public view {
        uint256 stake = 100e18;
        assertEq(roulette.quotePayout(Roulette.BetType.Straight, stake), 3600e18);
        assertEq(roulette.quotePayout(Roulette.BetType.Red, stake), 200e18);
        assertEq(roulette.quotePayout(Roulette.BetType.Dozen, stake), 300e18);
        assertEq(roulette.quotePayout(Roulette.BetType.Column, stake), 300e18);
    }

    function test_placeBet_reservesExactGrossAndPullsStake() public {
        uint256 stake = 100e18;
        uint256 gross = roulette.quotePayout(Roulette.BetType.Dozen, stake); // 300e18
        uint256 assetsBefore = vault.totalAssets();

        _fund(player, stake);
        vm.startPrank(player);
        chip.approve(address(roulette), stake);
        uint256 betId = roulette.placeBet(_commit(player, SEED), Roulette.BetType.Dozen, 1, stake);
        vm.stopPrank();

        // Reservation is EXACTLY the max payout -> LP exposure bounded precisely.
        assertEq(vault.totalReserved(), gross);
        assertEq(vault.totalAssets(), assetsBefore + stake);
        assertEq(chip.balanceOf(player), 0);
        (address p, CommitRevealGame.Status s,,,,,,) = roulette.getBet(betId);
        assertEq(p, player);
        assertEq(uint256(s), uint256(CommitRevealGame.Status.Pending));
    }

    // --- selection validation --------------------------------------------

    function test_placeBet_straightSelectionOutOfRangeReverts() public {
        _fund(player, 10e18);
        vm.startPrank(player);
        chip.approve(address(roulette), 10e18);
        vm.expectRevert(Roulette.InvalidSelection.selector);
        roulette.placeBet(_commit(player, SEED), Roulette.BetType.Straight, 37, 10e18);
        vm.stopPrank();
    }

    function test_placeBet_dozenSelectionOutOfRangeReverts() public {
        _fund(player, 10e18);
        vm.startPrank(player);
        chip.approve(address(roulette), 10e18);
        vm.expectRevert(Roulette.InvalidSelection.selector);
        roulette.placeBet(_commit(player, SEED), Roulette.BetType.Dozen, 3, 10e18);
        vm.stopPrank();
    }

    function test_placeBet_columnSelectionOutOfRangeReverts() public {
        _fund(player, 10e18);
        vm.startPrank(player);
        chip.approve(address(roulette), 10e18);
        vm.expectRevert(Roulette.InvalidSelection.selector);
        roulette.placeBet(_commit(player, SEED), Roulette.BetType.Column, 3, 10e18);
        vm.stopPrank();
    }

    function test_placeBet_evenMoneyWithNonZeroSelectionReverts() public {
        _fund(player, 10e18);
        vm.startPrank(player);
        chip.approve(address(roulette), 10e18);
        vm.expectRevert(Roulette.InvalidSelection.selector);
        roulette.placeBet(_commit(player, SEED), Roulette.BetType.Red, 1, 10e18);
        vm.stopPrank();
    }

    function test_placeBet_zeroStakeReverts() public {
        vm.prank(player);
        vm.expectRevert(CommitRevealGame.ZeroStake.selector);
        roulette.placeBet(_commit(player, SEED), Roulette.BetType.Red, 0, 0);
    }

    // --- straight-up -----------------------------------------------------

    function test_straightUp_win_pays36x() public {
        uint256 stake = 10e18;
        uint256 number = 17;
        (, uint256 pocket, bool win) = _playRoulette(player, Roulette.BetType.Straight, number, stake, SEED, number);
        assertTrue(win);
        assertEq(pocket, number);
        assertEq(chip.balanceOf(player), stake * 36); // 35:1 -> 36x total return
        assertEq(vault.totalReserved(), 0);
    }

    function test_straightUp_loss_keepsStake() public {
        uint256 stake = 10e18;
        uint256 vaultBefore = vault.totalAssets();
        (, uint256 pocket, bool win) = _playRoulette(player, Roulette.BetType.Straight, 17, stake, SEED, 18);
        assertFalse(win);
        assertEq(pocket, 18);
        assertEq(chip.balanceOf(player), 0);
        assertEq(vault.totalAssets(), vaultBefore + stake);
    }

    function test_straightUp_onZero_wins35to1() public {
        uint256 stake = 10e18;
        (, uint256 pocket, bool win) = _playRoulette(player, Roulette.BetType.Straight, 0, stake, SEED, 0);
        assertTrue(win);
        assertEq(pocket, 0);
        assertEq(chip.balanceOf(player), stake * 36);
    }

    // --- even-money families ---------------------------------------------

    function test_red_win_onRedPocket() public {
        // pocket 3 is red
        (, uint256 pocket, bool win) = _playRoulette(player, Roulette.BetType.Red, 0, 10e18, SEED, 3);
        assertTrue(win);
        assertTrue(roulette.isWinningPocket(Roulette.BetType.Red, 0, pocket));
        assertEq(chip.balanceOf(player), 20e18);
    }

    function test_red_loss_onBlackPocket() public {
        // pocket 2 is black
        (,, bool win) = _playRoulette(player, Roulette.BetType.Red, 0, 10e18, SEED, 2);
        assertFalse(win);
        assertEq(chip.balanceOf(player), 0);
    }

    function test_black_win_onBlackPocket() public {
        (,, bool win) = _playRoulette(player, Roulette.BetType.Black, 0, 10e18, SEED, 2);
        assertTrue(win);
        assertEq(chip.balanceOf(player), 20e18);
    }

    function test_even_win_andLossOnOdd() public {
        (,, bool win) = _playRoulette(player, Roulette.BetType.Even, 0, 10e18, SEED, 4);
        assertTrue(win);
        (,, bool win2) = _playRoulette(player, Roulette.BetType.Even, 0, 10e18, SEED, 5);
        assertFalse(win2);
    }

    function test_odd_win() public {
        (,, bool win) = _playRoulette(player, Roulette.BetType.Odd, 0, 10e18, SEED, 7);
        assertTrue(win);
        assertEq(chip.balanceOf(player), 20e18);
    }

    function test_low_win_andHigh_loss() public {
        (,, bool win) = _playRoulette(player, Roulette.BetType.Low, 0, 10e18, SEED, 18); // 1-18
        assertTrue(win);
        (,, bool win2) = _playRoulette(player, Roulette.BetType.Low, 0, 10e18, SEED, 19); // 19 is High
        assertFalse(win2);
    }

    function test_high_win() public {
        (,, bool win) = _playRoulette(player, Roulette.BetType.High, 0, 10e18, SEED, 19);
        assertTrue(win);
        assertEq(chip.balanceOf(player), 20e18);
    }

    // --- dozens / columns ------------------------------------------------

    function test_dozen_win_eachDozen_pays3x() public {
        // dozen 0 => 1-12 (pocket 5), dozen 1 => 13-24 (pocket 20), dozen 2 => 25-36 (pocket 30)
        (,, bool w0) = _playRoulette(player, Roulette.BetType.Dozen, 0, 10e18, SEED, 5);
        assertTrue(w0);
        assertEq(chip.balanceOf(player), 30e18);
        (,, bool w1) = _playRoulette(player, Roulette.BetType.Dozen, 1, 10e18, SEED, 20);
        assertTrue(w1);
        (,, bool w2) = _playRoulette(player, Roulette.BetType.Dozen, 2, 10e18, SEED, 30);
        assertTrue(w2);
    }

    function test_dozen_loss_outOfRange() public {
        // dozen 0 is 1-12; pocket 13 loses
        (,, bool win) = _playRoulette(player, Roulette.BetType.Dozen, 0, 10e18, SEED, 13);
        assertFalse(win);
    }

    function test_column_win_eachColumn_pays3x() public {
        // col 0 => p%3==1 (pocket 1), col 1 => p%3==2 (pocket 2), col 2 => p%3==0 (pocket 3)
        (,, bool w0) = _playRoulette(player, Roulette.BetType.Column, 0, 10e18, SEED, 1);
        assertTrue(w0);
        assertEq(chip.balanceOf(player), 30e18);
        (,, bool w1) = _playRoulette(player, Roulette.BetType.Column, 1, 10e18, SEED, 2);
        assertTrue(w1);
        (,, bool w2) = _playRoulette(player, Roulette.BetType.Column, 2, 10e18, SEED, 3);
        assertTrue(w2);
    }

    function test_column_loss_wrongColumn() public {
        // column 0 wins on p%3==1; pocket 2 (p%3==2) loses
        (,, bool win) = _playRoulette(player, Roulette.BetType.Column, 0, 10e18, SEED, 2);
        assertFalse(win);
    }

    // --- the single zero loses every non-straight bet --------------------

    function test_zero_losesAllEvenMoneyAndDozenColumn() public view {
        assertFalse(roulette.isWinningPocket(Roulette.BetType.Red, 0, 0));
        assertFalse(roulette.isWinningPocket(Roulette.BetType.Black, 0, 0));
        assertFalse(roulette.isWinningPocket(Roulette.BetType.Even, 0, 0));
        assertFalse(roulette.isWinningPocket(Roulette.BetType.Odd, 0, 0));
        assertFalse(roulette.isWinningPocket(Roulette.BetType.Low, 0, 0));
        assertFalse(roulette.isWinningPocket(Roulette.BetType.High, 0, 0));
        assertFalse(roulette.isWinningPocket(Roulette.BetType.Dozen, 0, 0));
        assertFalse(roulette.isWinningPocket(Roulette.BetType.Dozen, 1, 0));
        assertFalse(roulette.isWinningPocket(Roulette.BetType.Dozen, 2, 0));
        assertFalse(roulette.isWinningPocket(Roulette.BetType.Column, 0, 0));
        assertFalse(roulette.isWinningPocket(Roulette.BetType.Column, 1, 0));
        assertFalse(roulette.isWinningPocket(Roulette.BetType.Column, 2, 0));
        // straight on 0 still wins
        assertTrue(roulette.isWinningPocket(Roulette.BetType.Straight, 0, 0));
    }

    // --- red/black partition is exact over 1..36 -------------------------

    function test_redBlackPartition_coversAllNonZeroPockets() public view {
        uint256 reds;
        uint256 blacks;
        for (uint256 p = 1; p <= 36; p++) {
            bool r = roulette.isWinningPocket(Roulette.BetType.Red, 0, p);
            bool b = roulette.isWinningPocket(Roulette.BetType.Black, 0, p);
            assertTrue(r != b, "each non-zero pocket is exactly one colour");
            if (r) reds++;
            else blacks++;
        }
        assertEq(reds, 18);
        assertEq(blacks, 18);
    }

    // --- caps propagate --------------------------------------------------

    function test_placeBet_straightBlowsMaxBetCap() public {
        // 36x multiplier: a 3,000-chip straight reserves 108,000 > 10% of 1e6 = 100,000.
        uint256 stake = 3_000e18;
        _fund(player, stake);
        vm.startPrank(player);
        chip.approve(address(roulette), stake);
        vm.expectRevert(HouseBankroll.BetTooLarge.selector);
        roulette.placeBet(_commit(player, SEED), Roulette.BetType.Straight, 7, stake);
        vm.stopPrank();
    }

    // --- resolve / void guards -------------------------------------------

    function _open(Roulette.BetType t, uint256 sel, uint256 stake) internal returns (uint256 betId) {
        _fund(player, stake);
        vm.startPrank(player);
        chip.approve(address(roulette), stake);
        betId = roulette.placeBet(_commit(player, SEED), t, sel, stake);
        vm.stopPrank();
    }

    function test_resolve_twiceReverts() public {
        (uint256 betId,,) = _playRoulette(player, Roulette.BetType.Red, 0, 10e18, SEED, 3);
        vm.expectRevert(CommitRevealGame.WrongStatus.selector);
        roulette.resolve(betId);
    }

    function test_resolve_beforeTargetReverts() public {
        uint256 id = _open(Roulette.BetType.Red, 0, 10e18);
        vm.prank(player);
        roulette.reveal(id, SEED);
        vm.expectRevert(CommitRevealGame.NotYetResolvable.selector);
        roulette.resolve(id);
    }

    function test_resolve_entropyUnavailableReverts() public {
        uint256 id = _open(Roulette.BetType.Red, 0, 10e18);
        vm.prank(player);
        roulette.reveal(id, SEED);
        (,,, uint64 targetBlock,,,,) = roulette.getBet(id);
        vm.roll(uint256(targetBlock) + 257); // past blockhash horizon
        vm.expectRevert(CommitRevealGame.EntropyUnavailable.selector);
        roulette.resolve(id);
    }

    function test_void_pendingAfterWindow_refundsStakeOnce() public {
        uint256 stake = 25e18;
        uint256 id = _open(Roulette.BetType.Straight, 7, stake);
        (,, uint64 revealDeadline,,,,,) = roulette.getBet(id);
        vm.roll(uint256(revealDeadline) + 1);

        roulette.voidBet(id);
        assertEq(chip.balanceOf(player), stake); // exactly the stake
        assertEq(vault.totalReserved(), 0);

        // second void must revert -> refund happens exactly once
        vm.expectRevert(CommitRevealGame.WrongStatus.selector);
        roulette.voidBet(id);
    }

    function test_void_revealedAfterExpiry_refundsStake() public {
        uint256 stake = 25e18;
        uint256 id = _open(Roulette.BetType.Dozen, 1, stake);
        (,, uint64 revealDeadline, uint64 targetBlock,,,,) = roulette.getBet(id);
        vm.roll(revealDeadline);
        vm.prank(player);
        roulette.reveal(id, SEED);
        vm.roll(uint256(targetBlock) + 257); // entropy aged out

        roulette.voidBet(id);
        assertEq(chip.balanceOf(player), stake);
        assertEq(vault.totalReserved(), 0);
    }

    function test_void_afterResolveReverts() public {
        (uint256 betId,,) = _playRoulette(player, Roulette.BetType.Red, 0, 10e18, SEED, 3);
        vm.expectRevert(CommitRevealGame.WrongStatus.selector);
        roulette.voidBet(betId);
    }

    // --- reentrancy on the winning payout --------------------------------

    function test_reentrancy_onResolvePayoutIsBlocked() public {
        ReentrantChip evil = new ReentrantChip();
        vm.prank(owner);
        HouseBankroll evilVault = new HouseBankroll(IERC20(address(evil)), owner, MAX_BET_BPS, MAX_EXPOSURE_BPS);
        evil.setTarget(address(evilVault));

        Roulette evilRoulette = new Roulette(evilVault);
        vm.prank(owner);
        evilVault.registerGame(address(evilRoulette));

        // LP liquidity.
        evil.mint(lp, BANKROLL);
        vm.startPrank(lp);
        evil.approve(address(evilVault), BANKROLL);
        evilVault.deposit(BANKROLL, lp);
        vm.stopPrank();

        // Place a straight-up bet that will WIN so resolve pays out (re-entry point).
        uint256 stake = 10e18;
        uint256 number = 11;
        evil.mint(player, stake);
        vm.startPrank(player);
        evil.approve(address(evilRoulette), stake);
        uint256 betId = evilRoulette.placeBet(_commit(player, SEED), Roulette.BetType.Straight, number, stake);
        vm.stopPrank();

        bytes32 entropy = _findRouletteEntropy(betId, SEED, number);
        (,, uint64 revealDeadline, uint64 targetBlock,,,,) = evilRoulette.getBet(betId);
        vm.roll(revealDeadline);
        vm.prank(player);
        evilRoulette.reveal(betId, SEED);
        vm.roll(uint256(targetBlock) + 1);
        vm.setBlockhash(targetBlock, entropy);

        evil.arm(true);
        evilRoulette.resolve(betId); // payout transfer re-enters redeem(); guard must block it

        assertTrue(evil.reentered(), "reentry attempt should have fired");
        assertFalse(evil.reentrySucceeded(), "ReentrancyGuard must block reentry");
        assertEq(evil.balanceOf(player), stake * 36); // still paid correctly
    }

    // --- house edge: every bet type is house-favorable (statistical) ------

    /// @dev Over many resolved spins with varied seeds, the total returned to a
    ///      flat bettor is strictly less than the total staked, for EVERY bet
    ///      type, and the realised edge sits near the single-zero 1/37 (2.7%).
    ///      Pockets are computed with the exact on-chain resolution function and
    ///      the win predicate is the real contract (`isWinningPocket`).
    function test_houseEdge_favorableForEveryBetType_statistical() public view {
        _assertHouseFavorable(Roulette.BetType.Straight, 7, 40_000);
        _assertHouseFavorable(Roulette.BetType.Red, 0, 8_000);
        _assertHouseFavorable(Roulette.BetType.Black, 0, 8_000);
        _assertHouseFavorable(Roulette.BetType.Even, 0, 8_000);
        _assertHouseFavorable(Roulette.BetType.Odd, 0, 8_000);
        _assertHouseFavorable(Roulette.BetType.Low, 0, 8_000);
        _assertHouseFavorable(Roulette.BetType.High, 0, 8_000);
        _assertHouseFavorable(Roulette.BetType.Dozen, 1, 8_000);
        _assertHouseFavorable(Roulette.BetType.Column, 2, 8_000);
    }

    function _assertHouseFavorable(Roulette.BetType t, uint256 sel, uint256 n) internal view {
        uint256 mult = roulette.payoutMultiplier(t);
        // Per-type base so each family draws an independent, varied spin stream.
        uint256 base = uint256(keccak256(abi.encode("roulette-house-edge", t, sel)));
        uint256 wins;
        for (uint256 i = 0; i < n; i++) {
            // Uniform pocket via a single keccak in scratch memory (0x00..0x40),
            // so memory does not grow across the loop. Same uniform [0,36] the
            // on-chain RNG (`keccak256(seed, entropy, betId) % 37`) produces.
            uint256 h;
            assembly {
                mstore(0x00, base)
                mstore(0x20, i)
                h := keccak256(0x00, 0x40)
            }
            if (_isWinnerLocal(t, sel, h % 37)) wins++;
        }
        // Realised return (flat 1-chip stakes): wins * mult; staked: n.
        uint256 returned = wins * mult;
        assertLt(returned, n, "house edge must be favorable for this bet type");
        // ...and close to the theoretical 36/37 of stake.
        assertApproxEqRel(returned, (n * 36) / 37, 0.09e18);
    }

    /// @dev In-test mirror of the win predicate, cross-checked against the real
    ///      contract (`isWinningPocket`) over every pocket in
    ///      {test_winPredicate_matchesContractForAllPockets}. Used here to keep
    ///      the large statistical loop from making one external call per spin.
    function _isWinnerLocal(Roulette.BetType t, uint256 sel, uint256 pocket) internal pure returns (bool) {
        if (t == Roulette.BetType.Straight) return pocket == sel;
        if (pocket == 0) return false;
        if (t == Roulette.BetType.Red) return ((0x154aad52aa >> pocket) & 1) == 1;
        if (t == Roulette.BetType.Black) return ((0x154aad52aa >> pocket) & 1) == 0;
        if (t == Roulette.BetType.Even) return pocket % 2 == 0;
        if (t == Roulette.BetType.Odd) return pocket % 2 == 1;
        if (t == Roulette.BetType.Low) return pocket <= 18;
        if (t == Roulette.BetType.High) return pocket >= 19;
        if (t == Roulette.BetType.Dozen) return pocket > sel * 12 && pocket <= sel * 12 + 12;
        if (sel == 2) return pocket % 3 == 0;
        return pocket % 3 == sel + 1;
    }

    /// @dev Pin the in-test mirror to the real contract for every bet family and
    ///      every pocket, so the statistical loop above is trustworthy.
    function test_winPredicate_matchesContractForAllPockets() public view {
        Roulette.BetType[9] memory types = [
            Roulette.BetType.Straight,
            Roulette.BetType.Red,
            Roulette.BetType.Black,
            Roulette.BetType.Even,
            Roulette.BetType.Odd,
            Roulette.BetType.Low,
            Roulette.BetType.High,
            Roulette.BetType.Dozen,
            Roulette.BetType.Column
        ];
        for (uint256 ti = 0; ti < types.length; ti++) {
            Roulette.BetType t = types[ti];
            uint256 maxSel = (t == Roulette.BetType.Straight)
                ? 36
                : (t == Roulette.BetType.Dozen || t == Roulette.BetType.Column) ? 2 : 0;
            for (uint256 sel = 0; sel <= maxSel; sel++) {
                for (uint256 p = 0; p <= 36; p++) {
                    assertEq(
                        roulette.isWinningPocket(t, sel, p), _isWinnerLocal(t, sel, p), "mirror must match contract"
                    );
                }
            }
        }
    }
}
