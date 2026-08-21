// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IHouseBankroll} from "../interfaces/IHouseBankroll.sol";
import {CommitRevealGame} from "./CommitRevealGame.sol";

/// @title CoinFlip
/// @notice Heads-or-tails at (near) even money. The player picks a side and
///         wins if a uniform coin lands on it; win probability is 1/2.
///
/// @dev PAYOUT & EDGE
/// ------------------------------------------------------------------------
/// A fair payout multiplier would be 2x. The house edge shaves it:
///
///   grossPayout = stake * 2 * (10000 - edgeBps) / 10000
///               = stake * (10000 - edgeBps) / 5000            [floor]
///
/// Expected result per bet:
///
///   E[return] = 1/2 * grossPayout - stake
///             = 1/2 * stake * (10000-edgeBps)/5000 - stake
///             = stake * (10000-edgeBps)/10000 - stake
///             = -stake * edgeBps / 10000
///
/// so the house keeps `edgeBps` of each wagered chip in expectation, matching
/// Dice. See CommitRevealGame for the randomness model and its limitations.
contract CoinFlip is CommitRevealGame {
    uint256 public constant HEADS = 0;
    uint256 public constant TAILS = 1;

    error InvalidSide();

    constructor(IHouseBankroll bankroll_, uint256 edgeBps_) CommitRevealGame(bankroll_, edgeBps_) {}

    /// @notice Place a coin-flip bet.
    /// @param clientSeedHash keccak256(abi.encode(msg.sender, clientSeed))
    /// @param side 0 = heads, 1 = tails
    /// @param stake wagered chips (must be pre-approved to this contract)
    /// @return betId identifier of the new bet
    function placeBet(bytes32 clientSeedHash, uint256 side, uint256 stake) external returns (uint256 betId) {
        if (side != HEADS && side != TAILS) revert InvalidSide();
        uint256 grossPayout = quotePayout(stake);
        betId = _placeBet(clientSeedHash, stake, side, grossPayout);
    }

    /// @notice Gross payout for a winning coin flip of `stake`, edge applied,
    ///         rounded in the house's favour.
    function quotePayout(uint256 stake) public view returns (uint256) {
        // stake * (10000 - edgeBps) / 5000, floored.
        return Math.mulDiv(stake, (10_000 - edgeBps), 5_000);
    }

    /// @inheritdoc CommitRevealGame
    function _evaluate(Bet memory b, uint256 rnd) internal pure override returns (bool win, uint256 roll) {
        roll = rnd % 2; // 0 = heads, 1 = tails
        win = roll == b.gameParam; // gameParam == chosen side
    }
}
