// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IHouseBankroll} from "../interfaces/IHouseBankroll.sol";
import {CommitRevealGame} from "./CommitRevealGame.sol";

/// @title Dice
/// @notice "Roll under" dice. The player picks a target in [1, 99] and wins if
///         a uniform roll in [0, 99] is strictly below the target. The win
///         probability is therefore `target / 100`.
///
/// @dev PAYOUT & EDGE
/// ------------------------------------------------------------------------
/// A fair payout multiplier would be `100 / target` (inverse of the win
/// probability). The house edge shaves that down:
///
///   grossPayout = stake * (10000 - edgeBps) / (100 * target)     [floor]
///
/// Flooring rounds in the house's favour. The expected result of a bet is:
///
///   E[return] = P(win) * grossPayout - stake
///             ~= (target/100) * stake * (10000-edgeBps)/(100*target) - stake
///             =  stake * (10000 - edgeBps)/10000 - stake
///             = -stake * edgeBps / 10000
///
/// i.e. the house keeps `edgeBps` of every wagered chip in expectation. See
/// CommitRevealGame for the provably-fair randomness model and its limits.
contract Dice is CommitRevealGame {
    uint256 public constant MIN_TARGET = 1;
    uint256 public constant MAX_TARGET = 99;
    uint256 public constant OUTCOMES = 100; // roll space [0, 99]

    error InvalidTarget();

    constructor(IHouseBankroll bankroll_, uint256 edgeBps_) CommitRevealGame(bankroll_, edgeBps_) {}

    /// @notice Place a "roll under" bet.
    /// @param clientSeedHash keccak256(abi.encode(msg.sender, clientSeed))
    /// @param target win threshold in [1, 99]; win iff roll < target
    /// @param stake wagered chips (must be pre-approved to this contract)
    /// @return betId identifier of the new bet
    function placeBet(bytes32 clientSeedHash, uint256 target, uint256 stake) external returns (uint256 betId) {
        if (target < MIN_TARGET || target > MAX_TARGET) revert InvalidTarget();
        uint256 grossPayout = quotePayout(target, stake);
        betId = _placeBet(clientSeedHash, stake, target, grossPayout);
    }

    /// @notice Gross payout for a winning bet of `stake` at `target`, with the
    ///         house edge applied and rounded in the house's favour.
    function quotePayout(uint256 target, uint256 stake) public view returns (uint256) {
        // stake * (10000 - edgeBps) / (100 * target), floored.
        return Math.mulDiv(stake, (10_000 - edgeBps), OUTCOMES * target);
    }

    /// @inheritdoc CommitRevealGame
    function _evaluate(Bet memory b, uint256 rnd) internal pure override returns (bool win, uint256 roll) {
        roll = rnd % OUTCOMES; // uniform in [0, 99]
        win = roll < b.gameParam; // gameParam == target
    }
}
