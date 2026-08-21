// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BaseTest} from "./Base.t.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Slots} from "../src/games/Slots.sol";
import {CommitRevealGame} from "../src/games/CommitRevealGame.sol";
import {HouseBankroll} from "../src/HouseBankroll.sol";
import {ReentrantChip} from "./mocks/ReentrantChip.sol";

contract SlotsTest is BaseTest {
    bytes32 internal constant SEED = keccak256("slots-seed");

    // symbol ids
    uint8 internal constant CHERRY = 0;
    uint8 internal constant LEMON = 1;
    uint8 internal constant BELL = 2;
    uint8 internal constant BAR = 3;
    uint8 internal constant SEVEN = 4;
    uint8 internal constant DIAMOND = 5;

    // --- quoting / reservation -------------------------------------------

    function test_quotePayout_isStakeTimesJackpot() public view {
        assertEq(slots.quotePayout(100e18), 100e18 * 1000);
        assertEq(slots.JACKPOT_MULT(), 1000);
    }

    function test_placeBet_reservesJackpotGrossAndPullsStake() public {
        uint256 stake = 10e18;
        uint256 gross = stake * 1000; // top jackpot worst case
        uint256 assetsBefore = vault.totalAssets();

        _fund(player, stake);
        vm.startPrank(player);
        chip.approve(address(slots), stake);
        uint256 betId = slots.placeBet(_commit(player, SEED), stake);
        vm.stopPrank();

        // Reservation is EXACTLY jackpot*stake -> LP exposure bounded to the worst case.
        assertEq(vault.totalReserved(), gross);
        assertEq(vault.totalAssets(), assetsBefore + stake);
        assertEq(chip.balanceOf(player), 0);
        // ...and the vault is solvent with the reservation live.
        assertGe(chip.balanceOf(address(vault)), vault.totalReserved());
        (address p, CommitRevealGame.Status s,,,,,,) = slots.getBet(betId);
        assertEq(p, player);
        assertEq(uint256(s), uint256(CommitRevealGame.Status.Pending));
    }

    function test_placeBet_zeroStakeReverts() public {
        vm.prank(player);
        vm.expectRevert(CommitRevealGame.ZeroStake.selector);
        slots.placeBet(_commit(player, SEED), 0);
    }

    function test_placeBet_blowsMaxBetCap() public {
        // 1000x multiplier: a 200-chip spin reserves 200,000 > 10% of ~1e6 = 100,000.
        uint256 stake = 200e18;
        _fund(player, stake);
        vm.startPrank(player);
        chip.approve(address(slots), stake);
        vm.expectRevert(HouseBankroll.BetTooLarge.selector);
        slots.placeBet(_commit(player, SEED), stake);
        vm.stopPrank();
    }

    // --- reel strip / weights --------------------------------------------

    function test_symbolStrip_weightsMatchTable() public view {
        uint256[6] memory counts;
        for (uint256 stop = 0; stop < 100; stop++) {
            counts[slots.symbolAt(stop)]++;
        }
        assertEq(counts[CHERRY], 30);
        assertEq(counts[LEMON], 25);
        assertEq(counts[BELL], 20);
        assertEq(counts[BAR], 15);
        assertEq(counts[SEVEN], 8);
        assertEq(counts[DIAMOND], 2);
        // weights sum to the full strip.
        assertEq(counts[0] + counts[1] + counts[2] + counts[3] + counts[4] + counts[5], slots.STRIP());
    }

    function test_symbolMirror_matchesContractForAllStops() public view {
        for (uint256 stop = 0; stop < 100; stop++) {
            assertEq(slots.symbolAt(stop), _slotsSymbol(stop), "mirror must match contract strip");
        }
    }

    // --- paytable: each winning combo pays its exact multiplier -----------

    function test_payoutMultiplier_threeOfAKind_eachSymbol() public view {
        assertEq(slots.payoutMultiplier(DIAMOND, DIAMOND, DIAMOND), 1000); // jackpot
        assertEq(slots.payoutMultiplier(SEVEN, SEVEN, SEVEN), 200);
        assertEq(slots.payoutMultiplier(BAR, BAR, BAR), 50);
        assertEq(slots.payoutMultiplier(BELL, BELL, BELL), 20);
        assertEq(slots.payoutMultiplier(LEMON, LEMON, LEMON), 10);
        assertEq(slots.payoutMultiplier(CHERRY, CHERRY, CHERRY), 5);
    }

    function test_payoutMultiplier_twoCherries_returnsStake() public view {
        // Exactly two cherries in any arrangement pays the 1x money-back push.
        assertEq(slots.payoutMultiplier(CHERRY, CHERRY, LEMON), 1);
        assertEq(slots.payoutMultiplier(CHERRY, BELL, CHERRY), 1);
        assertEq(slots.payoutMultiplier(BAR, CHERRY, CHERRY), 1);
        // Triple cherry is scored as three-of-a-kind (5x), never the pair line.
        assertGt(slots.payoutMultiplier(CHERRY, CHERRY, CHERRY), slots.TWO_CHERRY_MULT());
    }

    function test_payoutMultiplier_losingBoards_payZero() public view {
        assertEq(slots.payoutMultiplier(CHERRY, LEMON, BELL), 0); // one cherry, no line
        assertEq(slots.payoutMultiplier(LEMON, BELL, BAR), 0); // all different
        assertEq(slots.payoutMultiplier(SEVEN, SEVEN, BAR), 0); // pair of non-cherry: nothing
        assertEq(slots.payoutMultiplier(BELL, BELL, DIAMOND), 0);
    }

    function test_multiplierMirror_matchesContract_representativeBoards() public view {
        uint8[6] memory syms = [CHERRY, LEMON, BELL, BAR, SEVEN, DIAMOND];
        for (uint256 a = 0; a < 6; a++) {
            for (uint256 b = 0; b < 6; b++) {
                for (uint256 c = 0; c < 6; c++) {
                    assertEq(
                        slots.payoutMultiplier(syms[a], syms[b], syms[c]),
                        _slotsMult(syms[a], syms[b], syms[c]),
                        "payout mirror must match contract"
                    );
                }
            }
        }
    }

    function test_reelSymbols_viewMatchesMirror() public view {
        bytes32 entropy = keccak256("some-entropy");
        (uint8 c0, uint8 c1, uint8 c2) = slots.reelSymbols(SEED, entropy, 7);
        (uint8 m0, uint8 m1, uint8 m2) = _slotsBoard(7, SEED, entropy);
        assertEq(c0, m0);
        assertEq(c1, m1);
        assertEq(c2, m2);
    }

    // --- full lifecycle: winning combos pay the exact multiplier ----------

    function test_spin_threeCherry_pays5x() public {
        uint256 stake = 10e18;
        (, uint256 payout) = _playSlots(player, stake, SEED, CHERRY, CHERRY, CHERRY);
        assertEq(payout, stake * 5);
        assertEq(chip.balanceOf(player), stake * 5);
        assertEq(vault.totalReserved(), 0);
    }

    function test_spin_threeLemon_pays10x() public {
        uint256 stake = 10e18;
        (, uint256 payout) = _playSlots(player, stake, SEED, LEMON, LEMON, LEMON);
        assertEq(payout, stake * 10);
        assertEq(chip.balanceOf(player), stake * 10);
        assertEq(vault.totalReserved(), 0);
    }

    function test_spin_threeBell_pays20x() public {
        uint256 stake = 5e18;
        (, uint256 payout) = _playSlots(player, stake, SEED, BELL, BELL, BELL);
        assertEq(payout, stake * 20);
        assertEq(chip.balanceOf(player), stake * 20);
    }

    function test_spin_twoCherry_returnsStake() public {
        uint256 stake = 10e18;
        uint256 vaultBefore = vault.totalAssets();
        // board (Cherry, Cherry, Lemon): exactly two cherries -> money-back push.
        (, uint256 payout) = _playSlots(player, stake, SEED, CHERRY, CHERRY, LEMON);
        assertEq(payout, stake); // exactly the stake returned
        assertEq(chip.balanceOf(player), stake);
        assertEq(vault.totalReserved(), 0);
        // house keeps nothing on a push: vault back to its pre-spin assets.
        assertEq(vault.totalAssets(), vaultBefore);
    }

    function test_spin_losing_paysZero() public {
        uint256 stake = 10e18;
        uint256 vaultBefore = vault.totalAssets();
        // board (Cherry, Lemon, Bell): one cherry, no line -> loss.
        (, uint256 payout) = _playSlots(player, stake, SEED, CHERRY, LEMON, BELL);
        assertEq(payout, 0);
        assertEq(chip.balanceOf(player), 0);
        assertEq(vault.totalReserved(), 0);
        // losing stake stays in the vault as LP profit.
        assertEq(vault.totalAssets(), vaultBefore + stake);
    }

    function test_spin_jackpot_paysReservedGross() public {
        uint256 stake = 10e18;
        uint256 gross = stake * 1000;
        (, uint256 payout) = _playSlots(player, stake, SEED, DIAMOND, DIAMOND, DIAMOND);
        // The jackpot pays exactly the reserved gross -> reservation model is tight.
        assertEq(payout, gross);
        assertEq(chip.balanceOf(player), gross);
        assertEq(vault.totalReserved(), 0);
    }

    // --- resolve / void guards -------------------------------------------

    function _open(uint256 stake) internal returns (uint256 betId) {
        _fund(player, stake);
        vm.startPrank(player);
        chip.approve(address(slots), stake);
        betId = slots.placeBet(_commit(player, SEED), stake);
        vm.stopPrank();
    }

    function test_resolve_twiceReverts() public {
        (uint256 betId,) = _playSlots(player, 10e18, SEED, CHERRY, LEMON, BELL);
        vm.expectRevert(CommitRevealGame.WrongStatus.selector);
        slots.resolve(betId);
    }

    function test_resolve_beforeTargetReverts() public {
        uint256 id = _open(10e18);
        vm.prank(player);
        slots.reveal(id, SEED);
        vm.expectRevert(CommitRevealGame.NotYetResolvable.selector);
        slots.resolve(id);
    }

    function test_resolve_entropyUnavailableReverts() public {
        uint256 id = _open(10e18);
        vm.prank(player);
        slots.reveal(id, SEED);
        (,,, uint64 targetBlock,,,,) = slots.getBet(id);
        vm.roll(uint256(targetBlock) + 257); // past blockhash horizon
        vm.expectRevert(CommitRevealGame.EntropyUnavailable.selector);
        slots.resolve(id);
    }

    function test_void_pendingAfterWindow_refundsStakeOnce() public {
        uint256 stake = 25e18;
        uint256 id = _open(stake);
        (,, uint64 revealDeadline,,,,,) = slots.getBet(id);
        vm.roll(uint256(revealDeadline) + 1);

        slots.voidBet(id);
        assertEq(chip.balanceOf(player), stake); // exactly the stake
        assertEq(vault.totalReserved(), 0);

        // second void must revert -> refund happens exactly once
        vm.expectRevert(CommitRevealGame.WrongStatus.selector);
        slots.voidBet(id);
    }

    function test_void_revealedAfterExpiry_refundsStake() public {
        uint256 stake = 25e18;
        uint256 id = _open(stake);
        (,, uint64 revealDeadline, uint64 targetBlock,,,,) = slots.getBet(id);
        vm.roll(revealDeadline);
        vm.prank(player);
        slots.reveal(id, SEED);
        vm.roll(uint256(targetBlock) + 257); // entropy aged out

        slots.voidBet(id);
        assertEq(chip.balanceOf(player), stake);
        assertEq(vault.totalReserved(), 0);
    }

    function test_void_afterResolveReverts() public {
        (uint256 betId,) = _playSlots(player, 10e18, SEED, CHERRY, LEMON, BELL);
        vm.expectRevert(CommitRevealGame.WrongStatus.selector);
        slots.voidBet(betId);
    }

    // --- reentrancy on the winning payout --------------------------------

    function test_reentrancy_onResolvePayoutIsBlocked() public {
        ReentrantChip evil = new ReentrantChip();
        vm.prank(owner);
        HouseBankroll evilVault = new HouseBankroll(IERC20(address(evil)), owner, MAX_BET_BPS, MAX_EXPOSURE_BPS);
        evil.setTarget(address(evilVault));

        Slots evilSlots = new Slots(evilVault);
        vm.prank(owner);
        evilVault.registerGame(address(evilSlots));

        // LP liquidity.
        evil.mint(lp, BANKROLL);
        vm.startPrank(lp);
        evil.approve(address(evilVault), BANKROLL);
        evilVault.deposit(BANKROLL, lp);
        vm.stopPrank();

        // Place a spin, then steer it to a WINNING board so resolve pays out.
        uint256 stake = 10e18;
        evil.mint(player, stake);
        vm.startPrank(player);
        evil.approve(address(evilSlots), stake);
        uint256 betId = evilSlots.placeBet(_commit(player, SEED), stake);
        vm.stopPrank();

        bytes32 entropy = _findSlotsEntropy(betId, SEED, CHERRY, CHERRY, CHERRY); // 5x win
        (,, uint64 revealDeadline, uint64 targetBlock,,,,) = evilSlots.getBet(betId);
        vm.roll(revealDeadline);
        vm.prank(player);
        evilSlots.reveal(betId, SEED);
        vm.roll(uint256(targetBlock) + 1);
        vm.setBlockhash(targetBlock, entropy);

        evil.arm(true);
        evilSlots.resolve(betId); // payout transfer re-enters redeem(); guard must block it

        assertTrue(evil.reentered(), "reentry attempt should have fired");
        assertFalse(evil.reentrySucceeded(), "ReentrancyGuard must block reentry");
        assertEq(evil.balanceOf(player), stake * 5); // still paid correctly
    }

    // --- statistical: house edge is favorable, near the documented RTP ----

    /// @dev Over many spins with varied seeds, the total returned to a flat
    ///      bettor is strictly less than the total staked, and the realised RTP
    ///      sits near the documented 4597/5000 = 91.94%. Boards are derived with
    ///      the exact on-chain slice-and-map logic (mirrored, and pinned to the
    ///      contract by the strip/paytable equivalence tests above).
    function test_houseEdge_favorable_statistical() public pure {
        uint256 n = 120_000;
        uint256 base = uint256(keccak256("slots-house-edge"));
        uint256 returned; // sum of stake-multiples paid back on flat 1-chip stakes
        for (uint256 i = 0; i < n; i++) {
            uint256 h;
            assembly {
                mstore(0x00, base)
                mstore(0x20, i)
                h := keccak256(0x00, 0x40)
            }
            uint8 s0 = _slotsSymbol(uint256(uint64(h)) % 100);
            uint8 s1 = _slotsSymbol(uint256(uint64(h >> 64)) % 100);
            uint8 s2 = _slotsSymbol(uint256(uint64(h >> 128)) % 100);
            returned += _slotsMult(s0, s1, s2);
        }
        // House-favorable: total returned < total staked.
        assertLt(returned, n, "slots must be house-favorable");
        // ...and near the documented RTP of 91.94%.
        assertApproxEqRel(returned, (n * 4597) / 5000, 0.05e18);
    }

    /// @dev The per-reel symbol distribution matches the documented weight table
    ///      (statistical), over many independent reel draws.
    function test_symbolDistribution_matchesWeights_statistical() public pure {
        uint256 n = 120_000; // spins => 3n reel draws
        uint256 base = uint256(keccak256("slots-distribution"));
        uint256[6] memory counts;
        for (uint256 i = 0; i < n; i++) {
            uint256 h;
            assembly {
                mstore(0x00, base)
                mstore(0x20, i)
                h := keccak256(0x00, 0x40)
            }
            counts[_slotsSymbol(uint256(uint64(h)) % 100)]++;
            counts[_slotsSymbol(uint256(uint64(h >> 64)) % 100)]++;
            counts[_slotsSymbol(uint256(uint64(h >> 128)) % 100)]++;
        }
        uint256 draws = 3 * n;
        // Expected share == weight/100 for each symbol; tolerate sampling noise.
        assertApproxEqRel(counts[0], (draws * 30) / 100, 0.03e18); // Cherry
        assertApproxEqRel(counts[1], (draws * 25) / 100, 0.03e18); // Lemon
        assertApproxEqRel(counts[2], (draws * 20) / 100, 0.04e18); // Bell
        assertApproxEqRel(counts[3], (draws * 15) / 100, 0.05e18); // Bar
        assertApproxEqRel(counts[4], (draws * 8) / 100, 0.06e18); // Seven
        assertApproxEqRel(counts[5], (draws * 2) / 100, 0.1e18); // Diamond
    }
}
