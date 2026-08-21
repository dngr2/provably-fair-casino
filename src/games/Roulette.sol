// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IHouseBankroll} from "../interfaces/IHouseBankroll.sol";
import {CommitRevealGame} from "./CommitRevealGame.sol";

/// @title Roulette
/// @notice European single-zero roulette (37 pockets, `0..36`) on the shared
///         HouseBankroll vault and the same commit-reveal + future-blockhash
///         randomness as Dice / CoinFlip. A spin resolves to a uniform pocket in
///         `[0, 36]`; the player's bet type + selection decide win/lose.
///
/// @dev PAYOUTS & THE INHERENT SINGLE-ZERO EDGE
/// ------------------------------------------------------------------------
/// Unlike Dice / CoinFlip, roulette does NOT shave a configurable `edgeBps` off
/// the multiplier. Its house edge is STRUCTURAL: the wheel has 37 pockets but
/// every bet pays as if there were 36 (the classic "true odds minus the zero").
/// The payout multipliers are the standard European ones (total return =
/// `stake * (x + 1)` where `x:1` is the quoted odds):
///
///   | Bet type                              | Odds  | Win pockets | grossPayout |
///   |---------------------------------------|-------|-------------|-------------|
///   | Straight-up (single number 0..36)     | 35:1  | 1 / 37      | stake * 36  |
///   | Red / Black / Even / Odd / Low / High | 1:1   | 18 / 37     | stake * 2   |
///   | Dozen / Column                        | 2:1   | 12 / 37     | stake * 3   |
///
/// For every bet type the expected return is identical:
///
///   E[return] = P(win) * grossPayout
///             = (k/37) * stake * (36/k)      // k = winning pockets
///             = stake * 36/37
///
/// i.e. the house keeps `1/37 = 2.7027...%` of every wagered chip, regardless of
/// bet type. `edgeBps` is fixed at the nominal `270` bps for reference only; it
/// is NOT used in the payout math (the edge lives in the 37th pocket). The `0`
/// pocket loses every even-money, dozen and column bet, and wins only a
/// straight-up bet placed on `0`.
///
/// See CommitRevealGame for the provably-fair randomness model and its honest
/// limitation (blockhash grinding -> low-stakes / reference use only; a
/// production casino must use a VRF).
///
/// COMPLIANCE FRAMING (unchanged for this game)
/// ------------------------------------------------------------------------
/// This is an open-source REFERENCE / research primitive, not an operated
/// gambling service. Wagers use a play-money ERC-20 chip; there is no operator
/// custody, no fiat on-ramp and no KYC. Deploying this to accept real-money
/// wagers from the public may require gambling licensing and KYC/AML in your
/// jurisdiction — that is the deployer's responsibility, not this code's.
contract Roulette is CommitRevealGame {
    // ---------------------------------------------------------------------
    // Wheel / bet definitions
    // ---------------------------------------------------------------------

    /// @notice Number of pockets on a European wheel (`0..36`).
    uint256 public constant POCKETS = 37;

    /// @notice Highest pocket number.
    uint256 public constant MAX_NUMBER = 36;

    /// @notice Nominal single-zero house edge (`1/37`) in bps. Informational
    ///         only: the edge is realised by the 37-pocket wheel, not by shaving
    ///         the payout multiplier.
    uint256 internal constant NOMINAL_EDGE_BPS = 270;

    /// @dev Bit `p` set iff pocket `p` is RED on a European wheel. Reds are
    ///      {1,3,5,7,9,12,14,16,18,19,21,23,25,27,30,32,34,36}; every other
    ///      pocket in `1..36` is BLACK; `0` is green.
    uint256 internal constant RED_BITMASK = 0x154aad52aa;

    /// @notice The supported bet families. `selection` is interpreted per type:
    ///         - Straight: the chosen number in `[0, 36]`.
    ///         - Red/Black/Even/Odd/Low/High: unused (must be `0`).
    ///         - Dozen: `0`=>1-12, `1`=>13-24, `2`=>25-36.
    ///         - Column: `0`=>col1 (p%3==1), `1`=>col2 (p%3==2), `2`=>col3 (p%3==0).
    enum BetType {
        Straight, // 0
        Red, // 1
        Black, // 2
        Even, // 3
        Odd, // 4
        Low, // 5  (1-18)
        High, // 6  (19-36)
        Dozen, // 7
        Column // 8
    }

    error InvalidSelection();

    constructor(IHouseBankroll bankroll_) CommitRevealGame(bankroll_, NOMINAL_EDGE_BPS) {}

    // ---------------------------------------------------------------------
    // Betting
    // ---------------------------------------------------------------------

    /// @notice Place a roulette bet.
    /// @param clientSeedHash keccak256(abi.encode(msg.sender, clientSeed))
    /// @param betType which bet family (see {BetType})
    /// @param selection number / dozen / column index, interpreted per betType
    /// @param stake wagered chips (must be pre-approved to this contract)
    /// @return betId identifier of the new bet
    function placeBet(bytes32 clientSeedHash, BetType betType, uint256 selection, uint256 stake)
        external
        returns (uint256 betId)
    {
        uint256 mult = _validate(betType, selection);
        uint256 grossPayout = stake * mult;
        // Pack (betType, selection) into the single game parameter slot.
        uint256 gameParam = (uint256(betType) << 8) | selection;
        betId = _placeBet(clientSeedHash, stake, gameParam, grossPayout);
    }

    /// @notice Gross payout (total return on a win) for `stake` on `betType`.
    ///         Independent of the specific selection within a family.
    function quotePayout(BetType betType, uint256 stake) external pure returns (uint256) {
        return stake * payoutMultiplier(betType);
    }

    /// @notice Total-return multiplier for a winning bet of `betType`
    ///         (`stake * multiplier` is paid out): 36 straight, 3 dozen/column,
    ///         2 even-money.
    function payoutMultiplier(BetType betType) public pure returns (uint256) {
        if (betType == BetType.Straight) return 36; // 35:1
        if (betType == BetType.Dozen || betType == BetType.Column) return 3; // 2:1
        return 2; // even-money families, 1:1
    }

    /// @dev Validate a (betType, selection) pair and return its payout
    ///      multiplier. Reverts on an out-of-range selection.
    function _validate(BetType betType, uint256 selection) internal pure returns (uint256) {
        if (betType == BetType.Straight) {
            if (selection > MAX_NUMBER) revert InvalidSelection();
            return 36;
        }
        if (betType == BetType.Dozen || betType == BetType.Column) {
            if (selection > 2) revert InvalidSelection();
            return 3;
        }
        // Even-money families carry no selection.
        if (selection != 0) revert InvalidSelection();
        return 2;
    }

    // ---------------------------------------------------------------------
    // Resolution
    // ---------------------------------------------------------------------

    /// @inheritdoc CommitRevealGame
    function _evaluate(Bet memory b, uint256 rnd) internal pure override returns (bool win, uint256 roll) {
        uint256 pocket = rnd % POCKETS; // uniform in [0, 36]
        roll = pocket;
        BetType betType = BetType(b.gameParam >> 8);
        uint256 selection = b.gameParam & 0xFF;
        win = _isWinner(betType, selection, pocket);
    }

    /// @dev Pure win predicate: does `pocket` win a `betType`/`selection` bet?
    ///      The `0` pocket wins only a straight-up bet on `0`; it loses every
    ///      even-money, dozen and column bet.
    function _isWinner(BetType betType, uint256 selection, uint256 pocket) internal pure returns (bool) {
        if (betType == BetType.Straight) return pocket == selection;

        // All remaining bet types lose on the single zero.
        if (pocket == 0) return false;

        if (betType == BetType.Red) return _isRed(pocket);
        if (betType == BetType.Black) return !_isRed(pocket); // pocket in 1..36, not red => black
        if (betType == BetType.Even) return pocket % 2 == 0;
        if (betType == BetType.Odd) return pocket % 2 == 1;
        if (betType == BetType.Low) return pocket <= 18; // 1-18
        if (betType == BetType.High) return pocket >= 19; // 19-36
        if (betType == BetType.Dozen) {
            // selection 0 => (0,12], 1 => (12,24], 2 => (24,36]
            uint256 lo = selection * 12;
            return pocket > lo && pocket <= lo + 12;
        }
        // Column: selection 0 => p%3==1, 1 => p%3==2, 2 => p%3==0.
        if (selection == 2) return pocket % 3 == 0;
        return pocket % 3 == selection + 1;
    }

    /// @notice Whether a pocket is red on a European wheel (green `0` -> false).
    function _isRed(uint256 pocket) internal pure returns (bool) {
        return ((RED_BITMASK >> pocket) & 1) == 1;
    }

    // ---------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------

    /// @notice Off-chain helper mirroring on-chain resolution: the pocket a spin
    ///         lands on for a given seed / entropy / betId.
    function pocketFor(bytes32 clientSeed, bytes32 entropy, uint256 betId) external pure returns (uint256) {
        return uint256(keccak256(abi.encode(clientSeed, entropy, betId))) % POCKETS;
    }

    /// @notice Whether a bet family/selection wins on a given pocket (view of
    ///         the pure resolution rule, for UIs and tests).
    function isWinningPocket(BetType betType, uint256 selection, uint256 pocket) external pure returns (bool) {
        return _isWinner(betType, selection, pocket);
    }
}
