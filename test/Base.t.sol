// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {HouseBankroll} from "../src/HouseBankroll.sol";
import {Dice} from "../src/games/Dice.sol";
import {CoinFlip} from "../src/games/CoinFlip.sol";
import {CommitRevealGame} from "../src/games/CommitRevealGame.sol";
import {MockERC20} from "./mocks/MockERC20.sol";

/// @dev Shared fixture: a funded bankroll with Dice + CoinFlip registered.
abstract contract BaseTest is Test {
    MockERC20 internal chip;
    HouseBankroll internal vault;
    Dice internal dice;
    CoinFlip internal coin;

    address internal owner = address(0xA11CE);
    address internal lp = address(0x1D);
    address internal player = address(0xB0B);

    uint256 internal constant EDGE_BPS = 100; // 1%
    uint256 internal constant MAX_BET_BPS = 1_000; // 10% of assets per bet
    uint256 internal constant MAX_EXPOSURE_BPS = 5_000; // 50% aggregate
    uint256 internal constant BANKROLL = 1_000_000e18;

    function setUp() public virtual {
        chip = new MockERC20();

        vm.prank(owner);
        vault = new HouseBankroll(chip, owner, MAX_BET_BPS, MAX_EXPOSURE_BPS);

        dice = new Dice(vault, EDGE_BPS);
        coin = new CoinFlip(vault, EDGE_BPS);

        vm.startPrank(owner);
        vault.registerGame(address(dice));
        vault.registerGame(address(coin));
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
}
