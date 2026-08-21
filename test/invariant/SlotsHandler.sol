// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {HouseBankroll} from "../../src/HouseBankroll.sol";
import {Slots} from "../../src/games/Slots.sol";
import {CommitRevealGame} from "../../src/games/CommitRevealGame.sol";
import {MockERC20} from "../mocks/MockERC20.sol";

/// @dev Stateful invariant handler that drives REAL 3-reel slot spins through the
///      full commit -> reveal -> resolve (| void) lifecycle against the shared
///      HouseBankroll. It plays two roles against one vault:
///
///        * the PLAYER of every spin (this contract is `b.player`), and
///        * a set of LIQUIDITY PROVIDERS that deposit / withdraw.
///
///      Every spin RESERVES the top jackpot gross (`JACKPOT_MULT * stake`) but
///      settles the actual combo payout, which is the interesting difference from
///      the fixed-multiplier roulette handler: the handler mirrors the on-chain
///      board derivation and paytable to know exactly what each resolved spin
///      paid. Spins are opened at the current block and left PENDING so the
///      solvency assertions are checked with live jackpot-sized exposure on the
///      books. A terminal action then either resolves every open spin or voids
///      every open spin, advancing the block cursor exactly as the game requires.
///      Every action is bounded so it can never revert, verified under
///      `fail_on_revert = true` (0 reverts).
contract SlotsHandler is Test {
    HouseBankroll public immutable vault;
    MockERC20 public immutable chip;
    Slots public immutable slots;

    uint256 internal constant BPS = 10_000;
    uint256 internal constant JACKPOT_MULT = 1000;

    address[3] public lps = [address(0x1111), address(0x2222), address(0x3333)];

    struct Bet {
        uint256 id;
        bytes32 seed;
        uint256 stake;
        uint256 gross; // reserved = stake * JACKPOT_MULT
    }

    Bet[] public openBets;
    uint256 internal nonce;

    // --- ghost balance-sheet totals -------------------------------------
    uint256 public gDeposited;
    uint256 public gWithdrawn;
    uint256 public gStaked;
    uint256 public gPaidOut;
    uint256 public gRefunded;
    uint256 public gOpenGross; // sum of reserved gross over open slots reservations

    // --- call counters (non-hollow visibility) --------------------------
    uint256 public callsDeposit;
    uint256 public callsWithdraw;
    uint256 public callsOpen;
    uint256 public callsResolve;
    uint256 public callsVoid;

    constructor(HouseBankroll vault_, MockERC20 chip_, Slots slots_) {
        vault = vault_;
        chip = chip_;
        slots = slots_;
    }

    function _lp(uint256 seed) internal view returns (address) {
        return lps[seed % lps.length];
    }

    function openCount() external view returns (uint256) {
        return openBets.length;
    }

    // --- LP actions ------------------------------------------------------

    function deposit(uint256 actorSeed, uint256 amount) external {
        callsDeposit++;
        address lp = _lp(actorSeed);
        amount = bound(amount, 1, 1_000_000e18);
        chip.mint(lp, amount);
        vm.startPrank(lp);
        chip.approve(address(vault), amount);
        vault.deposit(amount, lp);
        vm.stopPrank();
        gDeposited += amount;
    }

    function withdraw(uint256 actorSeed, uint256 shareSeed) external {
        callsWithdraw++;
        address lp = _lp(actorSeed);
        uint256 maxShares = vault.maxRedeem(lp);
        if (maxShares == 0) return;
        uint256 shares = bound(shareSeed, 1, maxShares);
        vm.prank(lp);
        uint256 assets = vault.redeem(shares, lp, lp);
        gWithdrawn += assets;
    }

    // --- game actions ----------------------------------------------------

    /// @dev Open a real spin and leave it PENDING (jackpot-sized reservation stays
    ///      open across the invariant check). Bounded to the live caps so it can
    ///      never revert; a no-op when there is no room.
    function openBet(uint256 stakeSeed) external {
        callsOpen++;
        uint256 assets = vault.totalAssets();
        if (assets == 0) return;

        uint256 maxBet = (assets * vault.maxBetBps()) / BPS;
        uint256 exposureCap = (assets * vault.maxExposureBps()) / BPS;
        uint256 reserved = vault.totalReserved();
        uint256 room = exposureCap > reserved ? exposureCap - reserved : 0;
        uint256 maxGross = maxBet < room ? maxBet : room;
        if (maxGross < JACKPOT_MULT) return; // can't afford even a 1-unit stake's jackpot gross

        uint256 stake = bound(stakeSeed, 1, maxGross / JACKPOT_MULT);
        uint256 gross = stake * JACKPOT_MULT; // > stake since JACKPOT_MULT > 1

        chip.mint(address(this), stake);
        chip.approve(address(slots), stake);
        bytes32 seed = keccak256(abi.encode("sh-seed", nonce++));
        uint256 id = slots.placeBet(_commit(seed), stake);
        gStaked += stake;
        gOpenGross += gross;

        openBets.push(Bet({id: id, seed: seed, stake: stake, gross: gross}));
    }

    /// @dev Terminal action: reveal + resolve every open spin, paying each the
    ///      exact combo payout (0 on a loss, up to the reserved jackpot gross).
    ///      All open spins were opened at the same block cursor -> one target
    ///      block.
    function resolveAll(uint256 entropySeed) external {
        callsResolve++;
        uint256 len = openBets.length;
        if (len == 0) return;

        (,, uint64 revealDeadline, uint64 targetBlock,,,,) = slots.getBet(openBets[0].id);

        if (block.number > revealDeadline) {
            // Window already closed (a prior warp); fall back to voiding.
            _voidAll(revealDeadline, targetBlock);
            return;
        }
        for (uint256 i = 0; i < len; i++) {
            slots.reveal(openBets[i].id, openBets[i].seed);
        }

        bytes32 entropy = keccak256(abi.encode("sh-entropy", entropySeed));
        if (entropy == bytes32(0)) entropy = bytes32(uint256(1));
        vm.roll(uint256(targetBlock) + 1);
        vm.setBlockhash(targetBlock, entropy);

        for (uint256 i = 0; i < len; i++) {
            Bet memory b = openBets[i];
            uint256 payout = b.stake * _multFor(b.seed, entropy, b.id);
            slots.resolve(b.id);
            gPaidOut += payout;
            gOpenGross -= b.gross;
        }
        delete openBets;
    }

    /// @dev Terminal action: void every open spin, refunding the stake. Rolls
    ///      just past the reveal window so the pending spins are voidable.
    function voidAll(uint256) external {
        callsVoid++;
        uint256 len = openBets.length;
        if (len == 0) return;
        (,, uint64 revealDeadline, uint64 targetBlock,,,,) = slots.getBet(openBets[0].id);
        _voidAll(revealDeadline, targetBlock);
    }

    function _voidAll(uint64 revealDeadline, uint64 targetBlock) internal {
        if (block.number <= revealDeadline) {
            vm.roll(uint256(revealDeadline) + 1);
        }
        uint256 len = openBets.length;
        for (uint256 i = 0; i < len; i++) {
            Bet memory b = openBets[i];
            (, CommitRevealGame.Status status,,,,,,) = slots.getBet(b.id);
            if (status == CommitRevealGame.Status.Revealed) {
                if (block.number <= uint256(targetBlock) + 256) {
                    vm.roll(uint256(targetBlock) + 257);
                }
            }
            slots.voidBet(b.id);
            gRefunded += b.stake;
            gOpenGross -= b.gross;
        }
        delete openBets;
    }

    // --- on-chain board + paytable mirror (memory-stable) ----------------

    function _multFor(bytes32 seed, bytes32 entropy, uint256 id) internal pure returns (uint256) {
        uint256 rnd = uint256(keccak256(abi.encode(seed, entropy, id)));
        uint8 s0 = _sym(uint256(uint64(rnd)) % 100);
        uint8 s1 = _sym(uint256(uint64(rnd >> 64)) % 100);
        uint8 s2 = _sym(uint256(uint64(rnd >> 128)) % 100);
        if (s0 == s1 && s1 == s2) {
            if (s0 == 5) return 1000;
            if (s0 == 4) return 200;
            if (s0 == 3) return 50;
            if (s0 == 2) return 20;
            if (s0 == 1) return 10;
            return 5;
        }
        uint256 c;
        if (s0 == 0) c++;
        if (s1 == 0) c++;
        if (s2 == 0) c++;
        if (c == 2) return 1;
        return 0;
    }

    function _sym(uint256 stop) internal pure returns (uint8) {
        if (stop < 30) return 0;
        if (stop < 55) return 1;
        if (stop < 75) return 2;
        if (stop < 90) return 3;
        if (stop < 98) return 4;
        return 5;
    }

    function _commit(bytes32 seed) internal view returns (bytes32) {
        return keccak256(abi.encode(address(this), seed));
    }
}
