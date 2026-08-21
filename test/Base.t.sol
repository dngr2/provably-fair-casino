// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {HouseBankroll} from "../src/HouseBankroll.sol";
import {Dice} from "../src/games/Dice.sol";
import {CoinFlip} from "../src/games/CoinFlip.sol";
import {Roulette} from "../src/games/Roulette.sol";
import {Slots} from "../src/games/Slots.sol";
import {CommitRevealGame} from "../src/games/CommitRevealGame.sol";
import {MockERC20} from "./mocks/MockERC20.sol";

/// @dev Shared fixture: a funded bankroll with Dice + CoinFlip + Roulette + Slots registered.
abstract contract BaseTest is Test {
    MockERC20 internal chip;
    HouseBankroll internal vault;
    Dice internal dice;
    CoinFlip internal coin;
    Roulette internal roulette;
    Slots internal slots;

    address internal owner = address(0xA11CE);
    address internal lp = address(0x1D);
    address internal player = address(0xB0B);

    uint256 internal constant EDGE_BPS = 100; // 1%
    uint256 internal constant MAX_BET_BPS = 1_000; // 10% of assets per bet
    uint256 internal constant MAX_EXPOSURE_BPS = 5_000; // 50% aggregate
    uint256 internal constant BANKROLL = 1_000_000e18;

    function setUp() public virtual {
        chip = new MockERC20();

        // owner is set via the constructor arg, so no prank is needed here. A dangling
        // vm.prank before a `new` (CREATE) is not consumed as a plain call under newer
        // foundry and trips the next vm.startPrank ("cannot overwrite a prank ...").
        vault = new HouseBankroll(chip, owner, MAX_BET_BPS, MAX_EXPOSURE_BPS);

        dice = new Dice(vault, EDGE_BPS);
        coin = new CoinFlip(vault, EDGE_BPS);
        roulette = new Roulette(vault);
        slots = new Slots(vault);

        vm.startPrank(owner);
        vault.registerGame(address(dice));
        vault.registerGame(address(coin));
        vault.registerGame(address(roulette));
        vault.registerGame(address(slots));
        vm.stopPrank();

        // Seed the bankroll with LP liquidity.
        chip.mint(lp, BANKROLL);
        vm.startPrank(lp);
        chip.approve(address(vault), BANKROLL);
        vault.deposit(BANKROLL, lp);
        vm.stopPrank();
    }

    // --- helpers ---------------------------------------------------------

    function _commit(address who, bytes32 seed) internal pure returns (bytes32) {
        return keccak256(abi.encode(who, seed));
    }

    function _fund(address who, uint256 amount) internal {
        chip.mint(who, amount);
    }

    /// @dev Full dice bet lifecycle with a chosen client seed and entropy.
    ///      Returns the roll and whether the player won.
    function _playDice(address who, uint256 target, uint256 stake, bytes32 seed, bytes32 entropy)
        internal
        returns (uint256 betId, uint256 roll, bool win)
    {
        _fund(who, stake);
        vm.startPrank(who);
        chip.approve(address(dice), stake);
        betId = dice.placeBet(_commit(who, seed), target, stake);
        vm.stopPrank();

        (,, uint64 revealDeadline, uint64 targetBlock,,,,) = dice.getBet(betId);
        vm.roll(revealDeadline); // still within reveal window
        vm.prank(who);
        dice.reveal(betId, seed);

        vm.roll(uint256(targetBlock) + 1);
        vm.setBlockhash(targetBlock, entropy);

        dice.resolve(betId);
        (win, roll) = _diceOutcome(betId, seed, entropy, target);
    }

    function _diceOutcome(uint256 betId, bytes32 seed, bytes32 entropy, uint256 target)
        internal
        pure
        returns (bool win, uint256 roll)
    {
        uint256 rnd = uint256(keccak256(abi.encode(seed, entropy, betId)));
        roll = rnd % 100;
        win = roll < target;
    }

    /// @dev Deterministically find an entropy value producing a desired dice
    ///      outcome, so lifecycle tests are reproducible (no fuzz flakiness).
    function _findDiceEntropy(uint256 betId, bytes32 seed, uint256 target, bool wantWin)
        internal
        pure
        returns (bytes32)
    {
        for (uint256 i = 0; i < 5_000; i++) {
            bytes32 e = keccak256(abi.encode("dice-entropy", i));
            (bool win,) = _diceOutcome(betId, seed, e, target);
            if (win == wantWin) return e;
        }
        revert("no entropy found");
    }

    /// @dev Same for coin flips.
    function _findCoinEntropy(uint256 betId, bytes32 seed, uint256 side, bool wantWin) internal pure returns (bytes32) {
        for (uint256 i = 0; i < 5_000; i++) {
            bytes32 e = keccak256(abi.encode("coin-entropy", i));
            uint256 rnd = uint256(keccak256(abi.encode(seed, e, betId)));
            bool win = (rnd % 2) == side;
            if (win == wantWin) return e;
        }
        revert("no entropy found");
    }

    // --- roulette helpers ------------------------------------------------

    /// @dev The pocket a spin lands on for given (seed, entropy, betId).
    function _roulettePocket(uint256 betId, bytes32 seed, bytes32 entropy) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(seed, entropy, betId))) % 37;
    }

    /// @dev Deterministically find an entropy value producing an exact pocket,
    ///      so lifecycle tests are reproducible (no fuzz flakiness).
    function _findRouletteEntropy(uint256 betId, bytes32 seed, uint256 wantPocket) internal pure returns (bytes32) {
        for (uint256 i = 0; i < 20_000; i++) {
            bytes32 e = keccak256(abi.encode("roulette-entropy", i));
            if (_roulettePocket(betId, seed, e) == wantPocket) return e;
        }
        revert("no entropy found");
    }

    /// @dev Full roulette bet lifecycle landing on an exact chosen pocket.
    function _playRoulette(
        address who,
        Roulette.BetType betType,
        uint256 selection,
        uint256 stake,
        bytes32 seed,
        uint256 wantPocket
    ) internal returns (uint256 betId, uint256 pocket, bool win) {
        _fund(who, stake);
        vm.startPrank(who);
        chip.approve(address(roulette), stake);
        betId = roulette.placeBet(_commit(who, seed), betType, selection, stake);
        vm.stopPrank();

        bytes32 entropy = _findRouletteEntropy(betId, seed, wantPocket);

        (,, uint64 revealDeadline, uint64 targetBlock,,,,) = roulette.getBet(betId);
        vm.roll(revealDeadline);
        vm.prank(who);
        roulette.reveal(betId, seed);

        vm.roll(uint256(targetBlock) + 1);
        vm.setBlockhash(targetBlock, entropy);
        roulette.resolve(betId);

        pocket = _roulettePocket(betId, seed, entropy);
        win = roulette.isWinningPocket(betType, selection, pocket);
    }

    // --- slots helpers ---------------------------------------------------

    /// @dev In-test mirror of the contract's weighted reel strip (stop -> symbol).
    ///      Pinned to the real contract in a dedicated test.
    function _slotsSymbol(uint256 stop) internal pure returns (uint8) {
        stop %= 100;
        if (stop < 30) return 0; // Cherry
        if (stop < 55) return 1; // Lemon
        if (stop < 75) return 2; // Bell
        if (stop < 90) return 3; // Bar
        if (stop < 98) return 4; // Seven
        return 5; // Diamond
    }

    /// @dev The three reel symbols a spin lands on for (seed, entropy, betId),
    ///      mirroring the exact on-chain derivation (three 64-bit slices).
    function _slotsBoard(uint256 betId, bytes32 seed, bytes32 entropy)
        internal
        pure
        returns (uint8 s0, uint8 s1, uint8 s2)
    {
        uint256 rnd = uint256(keccak256(abi.encode(seed, entropy, betId)));
        s0 = _slotsSymbol(uint256(uint64(rnd)) % 100);
        s1 = _slotsSymbol(uint256(uint64(rnd >> 64)) % 100);
        s2 = _slotsSymbol(uint256(uint64(rnd >> 128)) % 100);
    }

    /// @dev In-test mirror of the paytable multiplier (best line only).
    function _slotsMult(uint8 s0, uint8 s1, uint8 s2) internal pure returns (uint256) {
        if (s0 == s1 && s1 == s2) {
            if (s0 == 5) return 1000; // Diamond jackpot
            if (s0 == 4) return 200; // Seven
            if (s0 == 3) return 50; // Bar
            if (s0 == 2) return 20; // Bell
            if (s0 == 1) return 10; // Lemon
            return 5; // Cherry
        }
        uint256 c;
        if (s0 == 0) c++;
        if (s1 == 0) c++;
        if (s2 == 0) c++;
        if (c == 2) return 1; // two-cherry money-back push
        return 0;
    }

    /// @dev Deterministically find an entropy landing an exact ordered board, so
    ///      lifecycle tests are reproducible (no fuzz flakiness). Uses a single
    ///      reused scratch buffer so memory does not grow across the search even
    ///      for a rare board (the ~1/125000 all-Diamond jackpot).
    function _findSlotsEntropy(uint256 betId, bytes32 seed, uint8 a, uint8 b, uint8 c) internal pure returns (bytes32) {
        // Reserve 96 bytes of scratch once and reuse it every iteration.
        uint256 ptr;
        assembly {
            ptr := mload(0x40)
            mstore(0x40, add(ptr, 0x60))
        }
        for (uint256 i = 0; i < 8_000_000; i++) {
            bytes32 e;
            uint256 rnd;
            assembly {
                mstore(0x00, i)
                e := keccak256(0x00, 0x20) // deterministic candidate entropy
                mstore(ptr, seed)
                mstore(add(ptr, 0x20), e)
                mstore(add(ptr, 0x40), betId)
                rnd := keccak256(ptr, 0x60) // == keccak256(abi.encode(seed, e, betId))
            }
            uint8 s0 = _slotsSymbol(uint256(uint64(rnd)) % 100);
            uint8 s1 = _slotsSymbol(uint256(uint64(rnd >> 64)) % 100);
            uint8 s2 = _slotsSymbol(uint256(uint64(rnd >> 128)) % 100);
            if (s0 == a && s1 == b && s2 == c) return e;
        }
        revert("no slots entropy found");
    }

    /// @dev Full slots spin lifecycle landing an exact chosen board. Returns the
    ///      bet id and the payout the paytable awards that board.
    function _playSlots(address who, uint256 stake, bytes32 seed, uint8 a, uint8 b, uint8 c)
        internal
        returns (uint256 betId, uint256 payout)
    {
        _fund(who, stake);
        vm.startPrank(who);
        chip.approve(address(slots), stake);
        betId = slots.placeBet(_commit(who, seed), stake);
        vm.stopPrank();

        bytes32 entropy = _findSlotsEntropy(betId, seed, a, b, c);

        (,, uint64 revealDeadline, uint64 targetBlock,,,,) = slots.getBet(betId);
        vm.roll(revealDeadline);
        vm.prank(who);
        slots.reveal(betId, seed);

        vm.roll(uint256(targetBlock) + 1);
        vm.setBlockhash(targetBlock, entropy);
        slots.resolve(betId);

        payout = stake * _slotsMult(a, b, c);
    }
}
