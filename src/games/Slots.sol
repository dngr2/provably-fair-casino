// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IHouseBankroll} from "../interfaces/IHouseBankroll.sol";
import {CommitRevealGame} from "./CommitRevealGame.sol";

/// @title Slots
/// @notice A 3-reel slot machine on the shared HouseBankroll vault and the same
///         commit-reveal + future-blockhash randomness as Dice / CoinFlip /
///         Roulette. A spin resolves the shared RNG into one 256-bit word, splits
///         it into three INDEPENDENT slices (one per reel), and maps each slice
///         through a WEIGHTED reel strip to one of six symbols. The three symbols
///         are then scored against a fixed paytable.
///
/// @dev REEL STRIP & SYMBOL WEIGHTS (identical strip on all three reels)
/// ------------------------------------------------------------------------
/// Each reel is a strip of `STRIP = 100` stops. A slice picks a stop uniformly in
/// `[0, 99]`; the stop maps to a symbol by the cumulative weight table below, so
/// each symbol's per-reel probability is explicit and publicly known:
///
///   | Symbol  | id | weight | per-reel probability | stop range  |
///   |---------|----|--------|----------------------|-------------|
///   | Cherry  | 0  |   30   | 30 / 100 = 0.30      | [ 0, 30)    |
///   | Lemon   | 1  |   25   | 25 / 100 = 0.25      | [30, 55)    |
///   | Bell    | 2  |   20   | 20 / 100 = 0.20      | [55, 75)    |
///   | Bar     | 3  |   15   | 15 / 100 = 0.15      | [75, 90)    |
///   | Seven   | 4  |    8   |  8 / 100 = 0.08      | [90, 98)    |
///   | Diamond | 5  |    2   |  2 / 100 = 0.02      | [98, 100)   |
///
/// PAYTABLE (total-return multiplier; the player receives `stake * multiplier`)
/// ------------------------------------------------------------------------
/// Only the single best line is paid per spin:
///
///   | Combo                        | multiplier | per-spin probability      |
///   |------------------------------|------------|---------------------------|
///   | 3x Diamond  (JACKPOT)        |   1000     | 0.02^3        = 8.0e-6    |
///   | 3x Seven                     |    200     | 0.08^3        = 5.12e-4  |
///   | 3x Bar                       |     50     | 0.15^3        = 3.375e-3 |
///   | 3x Bell                      |     20     | 0.20^3        = 8.0e-3   |
///   | 3x Lemon                     |     10     | 0.25^3        = 1.5625e-2|
///   | 3x Cherry                    |      5     | 0.30^3        = 2.70e-2  |
///   | exactly two Cherries         |      1     | 3*0.30^2*0.70 = 0.189    |
///
/// The "two Cherries" line returns the stake (a money-back push); three Cherries
/// pays the 5x line, so a triple always strictly beats a pair. Any other board
/// loses.
///
/// RTP / HOUSE EDGE (computed, house-favorable)
/// ------------------------------------------------------------------------
/// Expected return per staked chip = sum(probability * multiplier):
///
///   RTP = 8e-6*1000 + 5.12e-4*200 + 3.375e-3*50 + 8e-3*20
///       + 1.5625e-2*10 + 2.70e-2*5 + 0.189*1
///       = 4597 / 5000 = 0.9194  (91.94%)
///
///   HOUSE EDGE = 1 - RTP = 403 / 5000 = 0.0806  (8.06%, i.e. 806 bps)
///
/// The edge is STRUCTURAL: it lives in the gap between the paytable multipliers
/// and the symbol probabilities, exactly like Roulette's single-zero edge. The
/// `edgeBps` immutable is fixed at the nominal `806` bps for reference only and
/// is NOT used in the payout math.
///
/// MAX PAYOUT / BANKROLL RESERVATION
/// ------------------------------------------------------------------------
/// The largest line is the `1000x` Diamond jackpot, so every spin RESERVES
/// exactly `JACKPOT_MULT * stake` from the bankroll at bet time — bounding LP
/// exposure to the worst case regardless of outcome, mirroring how Roulette
/// reserves its top (straight-up) payout. On resolve the actual combo multiplier
/// is paid (always `<= JACKPOT_MULT`, so `payout <= reserved gross`); on
/// void-expiry the stake is refunded and the reservation released exactly once.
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
contract Slots is CommitRevealGame {
    // ---------------------------------------------------------------------
    // Reel strip / symbols
    // ---------------------------------------------------------------------

    /// @notice Number of stops on each reel strip.
    uint256 public constant STRIP = 100;

    /// @notice Number of reels spun per bet.
    uint256 public constant REELS = 3;

    /// @notice Symbol ids, in ascending stop order.
    uint8 public constant CHERRY = 0;
    uint8 public constant LEMON = 1;
    uint8 public constant BELL = 2;
    uint8 public constant BAR = 3;
    uint8 public constant SEVEN = 4;
    uint8 public constant DIAMOND = 5;

    /// @notice Top paytable multiplier (3x Diamond). Every spin reserves exactly
    ///         `JACKPOT_MULT * stake`, bounding bankroll exposure.
    uint256 public constant JACKPOT_MULT = 1000;

    /// @notice Consolation multiplier for exactly two Cherries (money-back push).
    uint256 public constant TWO_CHERRY_MULT = 1;

    /// @notice Nominal structural house edge (1 - RTP = 806 bps). Informational
    ///         only: the edge is realised by the paytable-vs-weights gap, not by
    ///         shaving the payout multiplier.
    uint256 internal constant NOMINAL_EDGE_BPS = 806;

    constructor(IHouseBankroll bankroll_) CommitRevealGame(bankroll_, NOMINAL_EDGE_BPS) {}

    // ---------------------------------------------------------------------
    // Betting
    // ---------------------------------------------------------------------

    /// @notice Spin the reels for `stake` chips.
    /// @dev Reserves the top jackpot payout (`JACKPOT_MULT * stake`) so the
    ///      worst case is fully backed; the actual combo payout is settled on
    ///      resolve.
    /// @param clientSeedHash keccak256(abi.encode(msg.sender, clientSeed))
    /// @param stake wagered chips (must be pre-approved to this contract)
    /// @return betId identifier of the new spin
    function placeBet(bytes32 clientSeedHash, uint256 stake) external returns (uint256 betId) {
        uint256 grossPayout = stake * JACKPOT_MULT;
        // gameParam is unused for slots (the board is derived from the RNG).
        betId = _placeBet(clientSeedHash, stake, 0, grossPayout);
    }

    /// @notice Gross payout reserved for a `stake` spin (the jackpot worst case).
    function quotePayout(uint256 stake) external pure returns (uint256) {
        return stake * JACKPOT_MULT;
    }

    // ---------------------------------------------------------------------
    // Resolution
    // ---------------------------------------------------------------------

    /// @inheritdoc CommitRevealGame
    /// @dev Slots pays VARIABLE amounts (the specific combo multiplier), so it
    ///      overrides the binary default and computes the exact payout here.
    function _resolveOutcome(Bet memory b, uint256 rnd)
        internal
        pure
        override
        returns (bool win, uint256 roll, uint256 payout)
    {
        (uint8 s0, uint8 s1, uint8 s2) = _spin(rnd);
        roll = _packBoard(s0, s1, s2);
        uint256 mult = _multiplier(s0, s1, s2);
        payout = b.stake * mult; // <= b.stake * JACKPOT_MULT == reserved gross
        win = mult != 0;
    }

    /// @inheritdoc CommitRevealGame
    /// @dev Provided for the shared lifecycle's win/roll display; the authoritative
    ///      payout is computed in {_resolveOutcome}.
    function _evaluate(Bet memory, uint256 rnd) internal pure override returns (bool win, uint256 roll) {
        (uint8 s0, uint8 s1, uint8 s2) = _spin(rnd);
        roll = _packBoard(s0, s1, s2);
        win = _multiplier(s0, s1, s2) != 0;
    }

    // ---------------------------------------------------------------------
    // Reel derivation & scoring (pure)
    // ---------------------------------------------------------------------

    /// @dev Split the 256-bit RNG word into three independent 64-bit slices, one
    ///      per reel, and map each to a symbol via the weighted strip.
    function _spin(uint256 rnd) internal pure returns (uint8 s0, uint8 s1, uint8 s2) {
        s0 = _symbolAt(uint256(uint64(rnd)) % STRIP);
        s1 = _symbolAt(uint256(uint64(rnd >> 64)) % STRIP);
        s2 = _symbolAt(uint256(uint64(rnd >> 128)) % STRIP);
    }

    /// @dev Map a reel stop in `[0, STRIP)` to its symbol via cumulative weights.
    function _symbolAt(uint256 stop) internal pure returns (uint8) {
        if (stop < 30) return CHERRY; // weight 30
        if (stop < 55) return LEMON; // weight 25
        if (stop < 75) return BELL; // weight 20
        if (stop < 90) return BAR; // weight 15
        if (stop < 98) return SEVEN; // weight 8
        return DIAMOND; // weight 2
    }

    /// @dev Total-return multiplier for a board. Only the best line pays: a
    ///      three-of-a-kind pays its per-symbol multiplier; otherwise exactly two
    ///      Cherries returns the stake (1x); anything else pays nothing.
    function _multiplier(uint8 s0, uint8 s1, uint8 s2) internal pure returns (uint256) {
        if (s0 == s1 && s1 == s2) return _threeOfAKind(s0);
        if (_cherryCount(s0, s1, s2) == 2) return TWO_CHERRY_MULT;
        return 0;
    }

    /// @dev Per-symbol three-of-a-kind total-return multiplier.
    function _threeOfAKind(uint8 sym) internal pure returns (uint256) {
        if (sym == DIAMOND) return JACKPOT_MULT; // 1000
        if (sym == SEVEN) return 200;
        if (sym == BAR) return 50;
        if (sym == BELL) return 20;
        if (sym == LEMON) return 10;
        return 5; // CHERRY
    }

    /// @dev Count Cherry symbols on the board.
    function _cherryCount(uint8 s0, uint8 s1, uint8 s2) internal pure returns (uint256 n) {
        if (s0 == CHERRY) n++;
        if (s1 == CHERRY) n++;
        if (s2 == CHERRY) n++;
    }

    /// @dev Pack the three symbols into a single display word for the resolve
    ///      event: `s0 | (s1 << 8) | (s2 << 16)`.
    function _packBoard(uint8 s0, uint8 s1, uint8 s2) internal pure returns (uint256) {
        return uint256(s0) | (uint256(s1) << 8) | (uint256(s2) << 16);
    }

    // ---------------------------------------------------------------------
    // Views (off-chain / test mirrors of the pure on-chain logic)
    // ---------------------------------------------------------------------

    /// @notice The symbol a reel stop maps to (weighted strip), for UIs / tests.
    function symbolAt(uint256 stop) external pure returns (uint8) {
        return _symbolAt(stop % STRIP);
    }

    /// @notice The three symbols a spin lands on for a given (seed, entropy,
    ///         betId), mirroring the exact on-chain derivation.
    function reelSymbols(bytes32 clientSeed, bytes32 entropy, uint256 betId)
        external
        pure
        returns (uint8 s0, uint8 s1, uint8 s2)
    {
        uint256 rnd = uint256(keccak256(abi.encode(clientSeed, entropy, betId)));
        return _spin(rnd);
    }

    /// @notice Total-return multiplier the paytable awards a given board.
    function payoutMultiplier(uint8 s0, uint8 s1, uint8 s2) external pure returns (uint256) {
        return _multiplier(s0, s1, s2);
    }
}
