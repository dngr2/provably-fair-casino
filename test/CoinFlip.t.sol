// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BaseTest} from "./Base.t.sol";
import {CoinFlip} from "../src/games/CoinFlip.sol";
import {CommitRevealGame} from "../src/games/CommitRevealGame.sol";

contract CoinFlipTest is BaseTest {
    bytes32 internal constant SEED = keccak256("coin-seed");

    function test_quotePayout_matchesFormula() public view {
        // stake * (10000 - 100) / 5000 = stake * 9900/5000 = stake * 1.98
        assertEq(coin.quotePayout(100e18), 198e18);
    }

    function _open(uint256 side, uint256 stake) internal returns (uint256 betId) {
        _fund(player, stake);
        vm.startPrank(player);
        chip.approve(address(coin), stake);
        betId = coin.placeBet(_commit(player, SEED), side, stake);
        vm.stopPrank();
    }

    function _play(uint256 side, uint256 stake, bytes32 entropy) internal returns (uint256 betId, bool win) {
        betId = _open(side, stake);
        (,, uint64 revealDeadline, uint64 targetBlock,,,,) = coin.getBet(betId);
        vm.roll(revealDeadline);
        vm.prank(player);
        coin.reveal(betId, SEED);
        vm.roll(uint256(targetBlock) + 1);
        vm.setBlockhash(targetBlock, entropy);
        coin.resolve(betId);
        uint256 rnd = uint256(keccak256(abi.encode(SEED, entropy, betId)));
        win = (rnd % 2) == side;
    }

    function test_invalidSideReverts() public {
        _fund(player, 10e18);
        vm.startPrank(player);
        chip.approve(address(coin), 10e18);
        vm.expectRevert(CoinFlip.InvalidSide.selector);
        coin.placeBet(_commit(player, SEED), 2, 10e18);
        vm.stopPrank();
    }

    function test_win_paysGross() public {
        uint256 side = 0;
        uint256 stake = 100e18;
        uint256 gross = coin.quotePayout(stake);
        bytes32 entropy = _findCoinEntropy(0, SEED, side, true);
        (, bool win) = _play(side, stake, entropy);
        assertTrue(win);
        assertEq(chip.balanceOf(player), gross);
        assertEq(vault.totalReserved(), 0);
    }

    function test_loss_keepsStake() public {
        uint256 side = 1;
        uint256 stake = 100e18;
        uint256 vaultBefore = vault.totalAssets();
        bytes32 entropy = _findCoinEntropy(0, SEED, side, false);
        (, bool win) = _play(side, stake, entropy);
        assertFalse(win);
        assertEq(chip.balanceOf(player), 0);
        assertEq(vault.totalAssets(), vaultBefore + stake);
        assertEq(vault.totalReserved(), 0);
    }

    function test_void_refundsStake() public {
        uint256 stake = 100e18;
        uint256 id = _open(0, stake);
        (,, uint64 revealDeadline,,,,,) = coin.getBet(id);
        vm.roll(uint256(revealDeadline) + 1);
        coin.voidBet(id);
        assertEq(chip.balanceOf(player), stake);
        assertEq(vault.totalReserved(), 0);
    }

    function test_bothGamesShareBankroll() public {
        // A dice bet and a coin bet reserve simultaneously against one vault.
        _fund(player, 200e18);
        vm.startPrank(player);
        chip.approve(address(dice), 100e18);
        chip.approve(address(coin), 100e18);
        dice.placeBet(_commit(player, SEED), 50, 100e18);
        coin.placeBet(_commit(player, SEED), 0, 100e18);
        vm.stopPrank();
        // Two open reservations from two different games.
        assertEq(vault.totalReserved(), dice.quotePayout(50, 100e18) + coin.quotePayout(100e18));
        assertGe(chip.balanceOf(address(vault)), vault.totalReserved());
    }
}
