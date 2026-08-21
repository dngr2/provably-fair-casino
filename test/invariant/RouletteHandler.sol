// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {HouseBankroll} from "../../src/HouseBankroll.sol";
import {Roulette} from "../../src/games/Roulette.sol";
import {CommitRevealGame} from "../../src/games/CommitRevealGame.sol";
import {MockERC20} from "../mocks/MockERC20.sol";

/// @dev Stateful invariant handler that drives REAL European-roulette bets
///      through the full commit -> reveal -> resolve (| void) lifecycle against
///      the shared HouseBankroll. It plays two roles against one vault:
///
///        * the PLAYER of every roulette bet (this contract is `b.player`), and
///        * a set of LIQUIDITY PROVIDERS that deposit / withdraw.
///
///      Bets are opened at the current block and left PENDING (their reservation
///      stays open), so the solvency assertions are checked with live roulette
///      exposure on the books. A terminal action then either resolves every open
///      bet (settle: win pays the reserved gross, loss keeps the stake) or voids
///      every open bet (refund the stake) — advancing the block cursor exactly
///      as the game requires. Every action is bounded so it can never revert,
///      which is verified by running under `fail_on_revert = true` (0 reverts).
///      Chip movements are mirrored into ghost totals for an exact balance-sheet
///      identity in addition to the solvency inequality.
contract RouletteHandler is Test {
    HouseBankroll public immutable vault;
    MockERC20 public immutable chip;
    Roulette public immutable roulette;

    uint256 internal constant BPS = 10_000;

    address[3] public lps = [address(0x1111), address(0x2222), address(0x3333)];

    struct Bet {
        uint256 id;
        bytes32 seed;
        Roulette.BetType betType;
        uint256 sel;
        uint256 stake;
        uint256 gross;
    }

    Bet[] public openBets;
    uint256 internal nonce;

    // --- ghost balance-sheet totals -------------------------------------
    uint256 public gDeposited;
    uint256 public gWithdrawn;
    uint256 public gStaked;
    uint256 public gPaidOut;
    uint256 public gRefunded;
    uint256 public gOpenGross; // sum of gross over open roulette reservations

    // --- call counters (non-hollow visibility) --------------------------
    uint256 public callsDeposit;
    uint256 public callsWithdraw;
    uint256 public callsOpen;
    uint256 public callsResolve;
    uint256 public callsVoid;

    constructor(HouseBankroll vault_, MockERC20 chip_, Roulette roulette_) {
        vault = vault_;
        chip = chip_;
        roulette = roulette_;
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

    /// @dev Open a real roulette bet and leave it PENDING (reservation stays
    ///      open across the invariant check). Bounded to the live caps so it can
    ///      never revert; a no-op when there is no room.
    function openBet(uint256 typeSeed, uint256 selSeed, uint256 stakeSeed) external {
        callsOpen++;
        uint256 assets = vault.totalAssets();
        if (assets == 0) return;

        Roulette.BetType t = Roulette.BetType(typeSeed % 9);
        uint256 mult = roulette.payoutMultiplier(t);
        uint256 sel = _selFor(t, selSeed);

        uint256 maxBet = (assets * vault.maxBetBps()) / BPS;
        uint256 exposureCap = (assets * vault.maxExposureBps()) / BPS;
        uint256 reserved = vault.totalReserved();
        uint256 room = exposureCap > reserved ? exposureCap - reserved : 0;
        uint256 maxGross = maxBet < room ? maxBet : room;
        if (maxGross < mult) return; // can't afford even a 1-unit stake's gross

        uint256 stake = bound(stakeSeed, 1, maxGross / mult);
        uint256 gross = stake * mult; // > stake since mult >= 2

        chip.mint(address(this), stake);
        chip.approve(address(roulette), stake);
        bytes32 seed = keccak256(abi.encode("rh-seed", nonce++));
        uint256 id = roulette.placeBet(_commit(seed), t, sel, stake);
        gStaked += stake;
        gOpenGross += gross;

        openBets.push(Bet({id: id, seed: seed, betType: t, sel: sel, stake: stake, gross: gross}));
    }

    /// @dev Terminal action: reveal + resolve every open bet, paying winners the
    ///      reserved gross and keeping losers' stakes. All open bets were opened
    ///      at the same block cursor, so they share one target block.
    function resolveAll(uint256 entropySeed) external {
        callsResolve++;
        uint256 len = openBets.length;
        if (len == 0) return;

        (,, uint64 revealDeadline, uint64 targetBlock,,,,) = roulette.getBet(openBets[0].id);

        // Reveal (we have not rolled since opening -> still inside the window).
        if (block.number > revealDeadline) {
            // Window already closed (a prior warp); fall back to voiding.
            _voidAll(revealDeadline, targetBlock);
            return;
        }
        for (uint256 i = 0; i < len; i++) {
            roulette.reveal(openBets[i].id, openBets[i].seed);
        }

        // Provide entropy and resolve past the target block.
        bytes32 entropy = keccak256(abi.encode("rh-entropy", entropySeed));
        if (entropy == bytes32(0)) entropy = bytes32(uint256(1));
        vm.roll(uint256(targetBlock) + 1);
        vm.setBlockhash(targetBlock, entropy);

        for (uint256 i = 0; i < len; i++) {
            Bet memory b = openBets[i];
            uint256 pocket = uint256(keccak256(abi.encode(b.seed, entropy, b.id))) % 37;
            bool win = roulette.isWinningPocket(b.betType, b.sel, pocket);
            roulette.resolve(b.id);
            if (win) gPaidOut += b.gross;
            gOpenGross -= b.gross;
        }
        delete openBets;
    }

    /// @dev Terminal action: void every open bet, refunding the stake. Rolls
    ///      just past the reveal window so the pending bets are voidable.
    function voidAll(uint256) external {
        callsVoid++;
        uint256 len = openBets.length;
        if (len == 0) return;
        (,, uint64 revealDeadline, uint64 targetBlock,,,,) = roulette.getBet(openBets[0].id);
        _voidAll(revealDeadline, targetBlock);
    }

    function _voidAll(uint64 revealDeadline, uint64 targetBlock) internal {
        // Pending bets are voidable once the reveal window has closed.
        if (block.number <= revealDeadline) {
            vm.roll(uint256(revealDeadline) + 1);
        }
        uint256 len = openBets.length;
        for (uint256 i = 0; i < len; i++) {
            Bet memory b = openBets[i];
            (, CommitRevealGame.Status status,,,,,,) = roulette.getBet(b.id);
            if (status == CommitRevealGame.Status.Revealed) {
                // Revealed: only voidable after the entropy horizon.
                if (block.number <= uint256(targetBlock) + 256) {
                    vm.roll(uint256(targetBlock) + 257);
                }
            }
            roulette.voidBet(b.id);
            gRefunded += b.stake;
            gOpenGross -= b.gross;
        }
        delete openBets;
    }

    // --- helpers ---------------------------------------------------------

    function _selFor(Roulette.BetType t, uint256 seed) internal pure returns (uint256) {
        if (t == Roulette.BetType.Straight) return seed % 37;
        if (t == Roulette.BetType.Dozen || t == Roulette.BetType.Column) return seed % 3;
        return 0;
    }

    function _commit(bytes32 seed) internal view returns (bytes32) {
        return keccak256(abi.encode(address(this), seed));
    }
}
