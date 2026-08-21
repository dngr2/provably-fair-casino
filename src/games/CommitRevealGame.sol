// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IHouseBankroll} from "../interfaces/IHouseBankroll.sol";

/// @title CommitRevealGame
/// @notice Shared commit-reveal + future-blockhash lifecycle for single-player
///         house games (Dice, CoinFlip). Derived games implement only the
///         payout math and the win/roll evaluation.
///
/// @dev PROVABLY-FAIR MECHANISM & TRUST BOUNDARY
/// ------------------------------------------------------------------------
/// A bet's outcome is a deterministic function of three inputs, none of which
/// any single party controls at the moment the outcome becomes fixed:
///
///   outcome = keccak256(clientSeed, blockhash(targetBlock), betId)
///
///   * clientSeed  - chosen by the PLAYER and COMMITTED (as a hash) at bet time,
///                   then REVEALED on-chain in a later block. Because it is
///                   committed first, the player cannot change it after seeing
///                   anything, and because the house never learns it until the
///                   public reveal, the house cannot pre-compute or grind it.
///   * blockhash   - of a FUTURE block, chosen so it is mined strictly AFTER the
///                   reveal deadline. At reveal time this hash does not yet
///                   exist, so neither the player (who has just fixed their seed
///                   in public) nor the house can know the outcome.
///
/// Ordering is the whole trick: the player reveals BEFORE the entropy block is
/// mined. So the player cannot selectively abort losing bets (at reveal time
/// the result is still unknown), and the house has no secret input at all and
/// therefore cannot bias any outcome.
///
/// RESIDUAL LIMITATION (stated honestly): the block proposer of `targetBlock`
/// can, within the ~256-block horizon, influence its own block's hash (choose
/// to publish or not — a 1-bit grind per block). This is the classic
/// blockhash-RNG weakness. It makes this construction suitable for LOW-STAKES /
/// REFERENCE use only. A production, high-value casino MUST source randomness
/// from a VRF (e.g. Chainlink VRF) instead of a blockhash. This repository is a
/// study of the mechanics, not a hardened randomness oracle.
///
/// LIVENESS / NO STUCK FUNDS: if the player never reveals, or the entropy block
/// ages out of the 256-block blockhash window before anyone resolves, the bet
/// is VOIDED and the stake refunded, releasing the bankroll reservation. Since
/// the void decision points are all before the outcome is known (reveal) or
/// after the entropy is irrecoverable (expiry), voiding is never a profitable
/// abort.
abstract contract CommitRevealGame is ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ---------------------------------------------------------------------
    // Types
    // ---------------------------------------------------------------------

    enum Status {
        None,
        Pending, // committed, awaiting reveal
        Revealed, // seed revealed, awaiting entropy block + resolve
        Resolved, // outcome computed and settled
        Voided // stake refunded
    }

    struct Bet {
        address player;
        Status status;
        uint64 revealDeadline; // last block a reveal is accepted
        uint64 targetBlock; // blockhash(targetBlock) seeds the outcome
        uint256 stake;
        uint256 grossPayout; // max payout on a win
        uint256 gameParam; // game-specific (dice target / coinflip side)
        uint256 reservationId; // bankroll reservation handle
        bytes32 commitHash; // keccak256(player, clientSeed)
        bytes32 revealedSeed; // set on reveal
    }

    // ---------------------------------------------------------------------
    // Constants / immutables
    // ---------------------------------------------------------------------

    /// @notice Blocks after the bet during which the player may reveal.
    uint256 public constant REVEAL_WINDOW = 10;

    /// @notice Blockhash horizon; past this the entropy is irrecoverable.
    uint256 internal constant BLOCKHASH_HORIZON = 256;

    /// @notice House edge in basis points (e.g. 100 = 1%).
    uint256 public immutable edgeBps;

    IHouseBankroll public immutable bankroll;
    IERC20 public immutable chip;

    // ---------------------------------------------------------------------
    // Storage
    // ---------------------------------------------------------------------

    uint256 public betCount;
    mapping(uint256 => Bet) internal _bets;

    // ---------------------------------------------------------------------
    // Events
    // ---------------------------------------------------------------------

    event BetPlaced(
        uint256 indexed betId,
        address indexed player,
        uint256 stake,
        uint256 grossPayout,
        uint256 gameParam,
        uint64 revealDeadline,
        uint64 targetBlock
    );
    event BetRevealed(uint256 indexed betId, address indexed player);
    event BetResolved(uint256 indexed betId, address indexed player, uint256 roll, bool win, uint256 payout);
    event BetVoided(uint256 indexed betId, address indexed player, uint256 stake);

    // ---------------------------------------------------------------------
    // Errors
    // ---------------------------------------------------------------------

    error ZeroAddress();
    error InvalidEdge();
    error ZeroStake();
    error NonPositiveEdgePayout();
    error NotPlayer();
    error WrongStatus();
    error RevealWindowClosed();
    error RevealWindowOpen();
    error BadReveal();
    error NotYetResolvable();
    error EntropyUnavailable();
    error NotYetExpired();

    // ---------------------------------------------------------------------
    // Construction
    // ---------------------------------------------------------------------

    constructor(IHouseBankroll bankroll_, uint256 edgeBps_) {
        if (address(bankroll_) == address(0)) revert ZeroAddress();
        // Edge must be positive (house must have an edge) and below 100%.
        if (edgeBps_ == 0 || edgeBps_ >= 10_000) revert InvalidEdge();
        bankroll = bankroll_;
        edgeBps = edgeBps_;
        chip = IERC20(bankroll_.chip());
    }

    // ---------------------------------------------------------------------
    // Lifecycle: commit -> reveal -> resolve (| void)
    // ---------------------------------------------------------------------

    /// @dev Open a bet: pull the stake into the bankroll, reserve the gross
    ///      payout, and record the commitment. Called by derived game entry
    ///      points, which supply the validated game parameter and gross payout.
    /// @param clientSeedHash keccak256(abi.encode(msg.sender, clientSeed))
    /// @param stake wagered chips (pulled from msg.sender; must be pre-approved)
    /// @param gameParam game-specific parameter (dice target / coin side)
    /// @param grossPayout maximum payout on a win (>= stake)
    /// @return betId identifier of the new bet
    function _placeBet(bytes32 clientSeedHash, uint256 stake, uint256 gameParam, uint256 grossPayout)
        internal
        nonReentrant
        returns (uint256 betId)
    {
        if (stake == 0) revert ZeroStake();
        // A win must return strictly more than the stake, else the bet is
        // degenerate. This also enforces the house-edge rounding produced
        // something sensible for the chosen parameter.
        if (grossPayout <= stake) revert NonPositiveEdgePayout();

        // Move the stake into the vault FIRST so it is counted in totalAssets
        // when the reservation caps are checked.
        chip.safeTransferFrom(msg.sender, address(bankroll), stake);
        uint256 reservationId = bankroll.reserve(stake, grossPayout);

        uint64 revealDeadline = uint64(block.number + REVEAL_WINDOW);
        uint64 targetBlock = revealDeadline + 1;

        betId = betCount++;
        _bets[betId] = Bet({
            player: msg.sender,
            status: Status.Pending,
            revealDeadline: revealDeadline,
            targetBlock: targetBlock,
            stake: stake,
            grossPayout: grossPayout,
            gameParam: gameParam,
            reservationId: reservationId,
            commitHash: clientSeedHash,
            revealedSeed: bytes32(0)
        });

        emit BetPlaced(betId, msg.sender, stake, grossPayout, gameParam, revealDeadline, targetBlock);
    }

    /// @notice Reveal the client seed committed at bet time.
    /// @dev Must happen on or before `revealDeadline`, which is strictly before
    ///      the entropy block. This ordering is what prevents selective aborts.
    /// @param betId the bet to reveal
    /// @param clientSeed the preimage committed at bet time
    function reveal(uint256 betId, bytes32 clientSeed) external {
        Bet storage b = _bets[betId];
        if (b.status != Status.Pending) revert WrongStatus();
        if (msg.sender != b.player) revert NotPlayer();
        if (block.number > b.revealDeadline) revert RevealWindowClosed();
        if (keccak256(abi.encode(b.player, clientSeed)) != b.commitHash) revert BadReveal();

        b.revealedSeed = clientSeed;
        b.status = Status.Revealed;
        emit BetRevealed(betId, b.player);
    }

    /// @notice Resolve a revealed bet once its entropy block is available.
    /// @dev Permissionless: the seed is already public, so anyone (typically the
    ///      winning party) can settle. The outcome cannot be aborted here.
    /// @param betId the bet to resolve
    function resolve(uint256 betId) external nonReentrant {
        Bet storage b = _bets[betId];
        if (b.status != Status.Revealed) revert WrongStatus();
        if (block.number <= b.targetBlock) revert NotYetResolvable();

        bytes32 bh = blockhash(b.targetBlock);
        if (bh == bytes32(0)) revert EntropyUnavailable(); // aged out => must void

        uint256 rnd = uint256(keccak256(abi.encode(b.revealedSeed, bh, betId)));
        (bool win, uint256 roll, uint256 payout) = _resolveOutcome(b, rnd);

        b.status = Status.Resolved;
        bankroll.settle(b.reservationId, b.player, payout);

        emit BetResolved(betId, b.player, roll, win, payout);
    }

    /// @notice Void a bet and refund the stake when it can no longer be fairly
    ///         resolved: the reveal window closed with no reveal, or the entropy
    ///         block has aged past the blockhash horizon.
    /// @param betId the bet to void
    function voidBet(uint256 betId) external nonReentrant {
        Bet storage b = _bets[betId];

        if (b.status == Status.Pending) {
            // Reveal never happened; only voidable once the window has closed.
            if (block.number <= b.revealDeadline) revert RevealWindowOpen();
        } else if (b.status == Status.Revealed) {
            // Revealed but nobody resolved before the entropy expired.
            if (block.number <= uint256(b.targetBlock) + BLOCKHASH_HORIZON) revert NotYetExpired();
        } else {
            revert WrongStatus();
        }

        b.status = Status.Voided;
        bankroll.refund(b.reservationId, b.player, b.stake);
        emit BetVoided(betId, b.player, b.stake);
    }

    // ---------------------------------------------------------------------
    // Derived-game hooks
    // ---------------------------------------------------------------------

    /// @dev Evaluate a resolved bet's randomness into a win flag and a display
    ///      roll value. Implemented by each game.
    function _evaluate(Bet memory b, uint256 rnd) internal view virtual returns (bool win, uint256 roll);

    /// @dev Resolve randomness into (win, display roll, payout). The DEFAULT is
    ///      the binary model shared by Dice / CoinFlip / Roulette: a bet either
    ///      wins its single reserved gross payout or loses (0). Games with
    ///      VARIABLE payouts — e.g. Slots, whose different symbol combos pay
    ///      different multiples up to the reserved top jackpot — override this to
    ///      compute the exact combo payout. The returned `payout` MUST be
    ///      `<= b.grossPayout` (the amount reserved at bet time); the bankroll
    ///      also enforces this on `settle`, so solvency holds regardless.
    function _resolveOutcome(Bet memory b, uint256 rnd)
        internal
        view
        virtual
        returns (bool win, uint256 roll, uint256 payout)
    {
        (win, roll) = _evaluate(b, rnd);
        payout = win ? b.grossPayout : 0;
    }

    // ---------------------------------------------------------------------
    // Views / helpers
    // ---------------------------------------------------------------------

    /// @notice Read a bet's public state.
    function getBet(uint256 betId)
        external
        view
        returns (
            address player,
            Status status,
            uint64 revealDeadline,
            uint64 targetBlock,
            uint256 stake,
            uint256 grossPayout,
            uint256 gameParam,
            uint256 reservationId
        )
    {
        Bet storage b = _bets[betId];
        return
            (b.player, b.status, b.revealDeadline, b.targetBlock, b.stake, b.grossPayout, b.gameParam, b.reservationId);
    }

    /// @notice Off-chain helper to compute a commitment hash.
    function computeCommit(address player, bytes32 clientSeed) external pure returns (bytes32) {
        return keccak256(abi.encode(player, clientSeed));
    }
}
