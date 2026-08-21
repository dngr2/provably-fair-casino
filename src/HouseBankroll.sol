// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IHouseBankroll} from "./interfaces/IHouseBankroll.sol";

/// @title HouseBankroll
/// @notice An ERC-4626 vault holding the chip token that backs casino bets.
///         Liquidity providers deposit chips to become "the house": they earn
///         the house edge on losing bets and pay winning bets, so their share
///         value rises and falls with realised results.
///
/// @dev MONEY FLOW (single-custody model)
/// ------------------------------------------------------------------------
/// All chips live in this vault. A registered game runs one bet like so:
///
///   1. The game transfers the player's `stake` INTO this vault (so it is part
///      of `totalAssets`), then calls `reserve(stake, grossPayout)`. The gross
///      payout (stake + potential winnings) is locked in `totalReserved`.
///   2. On resolution the game calls exactly one of:
///        - `settle(id, player, grossPayout)`  -> player WON: pay gross out.
///        - `settle(id, player, 0)`            -> player LOST: stake stays => LP profit.
///        - `refund(id, player, stake)`        -> bet VOIDED: return the stake.
///
/// SOLVENCY (the load-bearing invariant)
/// ------------------------------------------------------------------------
/// `chip.balanceOf(this) >= totalReserved` holds at all times. It is enforced
/// structurally: a reservation is only accepted if the post-reservation
/// `totalReserved <= totalAssets * maxExposureBps / 10000` with
/// `maxExposureBps <= 10000`, so reserved payout can never exceed the vault's
/// own balance. Every settle pays <= the reserved gross and every refund pays
/// <= the reserved gross, so both shrink the balance by no more than they
/// shrink `totalReserved`. LP withdrawals are capped at `freeAssets`
/// (unreserved balance), so LPs can never pull funds already committed to open
/// bets. A game can never pay out more than it reserved.
///
/// INFLATION DEFENSE
/// ------------------------------------------------------------------------
/// Uses OpenZeppelin's ERC4626 virtual shares/assets plus a decimals offset,
/// neutralising the classic first-depositor share-inflation grief.
///
/// TRUST BOUNDARY
/// ------------------------------------------------------------------------
/// Registered games are trusted, owner-vetted contracts. They report the stake
/// and payout of each bet; the vault does not re-derive game outcomes. The
/// safety CAPS bound the worst case regardless: no single bet may reserve more
/// than `maxBetBps` of assets, and total open exposure may not exceed
/// `maxExposureBps`, so even a buggy game cannot make the vault insolvent or
/// let a player extract more than a bet's reserved payout.
contract HouseBankroll is ERC4626, Ownable, ReentrancyGuard, IHouseBankroll {
    using SafeERC20 for IERC20;

    // ---------------------------------------------------------------------
    // Types
    // ---------------------------------------------------------------------

    struct Reservation {
        address game; // game that opened it
        uint256 gross; // reserved gross payout
        bool open; // still outstanding
    }

    // ---------------------------------------------------------------------
    // Constants
    // ---------------------------------------------------------------------

    uint256 internal constant BPS = 10_000;

    /// @notice Extra virtual decimals of precision for inflation defense.
    uint8 internal constant DECIMALS_OFFSET = 6;

    // ---------------------------------------------------------------------
    // Storage
    // ---------------------------------------------------------------------

    /// @notice Registered games allowed to reserve/settle/refund.
    mapping(address => bool) public isGame;

    /// @notice Reservation records by id.
    mapping(uint256 => Reservation) private _reservations;

    /// @notice Number of reservations ever created (monotonic id source).
    uint256 public reservationCount;

    /// @inheritdoc IHouseBankroll
    uint256 public totalReserved;

    /// @notice Max fraction (bps of totalAssets) a single bet may reserve.
    uint256 public maxBetBps;

    /// @notice Max fraction (bps of totalAssets) of aggregate open exposure.
    uint256 public maxExposureBps;

    // ---------------------------------------------------------------------
    // Events
    // ---------------------------------------------------------------------

    event GameRegistered(address indexed game);
    event GameDeregistered(address indexed game);
    event CapsUpdated(uint256 maxBetBps, uint256 maxExposureBps);
    event Reserved(uint256 indexed id, address indexed game, uint256 stake, uint256 grossPayout);
    event Settled(uint256 indexed id, address indexed player, uint256 payout);
    event Refunded(uint256 indexed id, address indexed player, uint256 stake);

    // ---------------------------------------------------------------------
    // Errors
    // ---------------------------------------------------------------------

    error NotGame();
    error ZeroAddress();
    error InvalidBps();
    error ZeroPayout();
    error BetTooLarge();
    error ExposureTooHigh();
    error ExceedsFreeLiquidity();
    error ReservationClosed();
    error WrongGame();
    error PayoutExceedsReserved();

    // ---------------------------------------------------------------------
    // Construction
    // ---------------------------------------------------------------------

    /// @param chipToken the ERC-20 chip used for wagers and LP deposits
    /// @param initialOwner owner (registers games, tunes caps)
    /// @param maxBetBps_ single-bet reservation cap (bps of assets), <= BPS
    /// @param maxExposureBps_ aggregate exposure cap (bps of assets), <= BPS
    constructor(IERC20 chipToken, address initialOwner, uint256 maxBetBps_, uint256 maxExposureBps_)
        ERC20("House Bankroll Share", "hCHIP")
        ERC4626(chipToken)
        Ownable(initialOwner)
    {
        if (address(chipToken) == address(0)) revert ZeroAddress();
        _setCaps(maxBetBps_, maxExposureBps_);
    }

    // ---------------------------------------------------------------------
    // Owner administration
    // ---------------------------------------------------------------------

    /// @notice Authorise a game contract to reserve/settle against the vault.
    function registerGame(address game) external onlyOwner {
        if (game == address(0)) revert ZeroAddress();
        isGame[game] = true;
        emit GameRegistered(game);
    }

    /// @notice Revoke a game's authorisation. Does not touch its open bets;
    ///         those can still be settled/refunded so no funds get stuck.
    function deregisterGame(address game) external onlyOwner {
        isGame[game] = false;
        emit GameDeregistered(game);
    }

    /// @notice Update the single-bet and aggregate-exposure caps.
    function setCaps(uint256 maxBetBps_, uint256 maxExposureBps_) external onlyOwner {
        _setCaps(maxBetBps_, maxExposureBps_);
    }

    function _setCaps(uint256 maxBetBps_, uint256 maxExposureBps_) internal {
        // maxExposureBps <= BPS is what guarantees balance >= totalReserved.
        // A single bet may not exceed aggregate exposure.
        if (maxBetBps_ == 0 || maxBetBps_ > maxExposureBps_ || maxExposureBps_ > BPS) revert InvalidBps();
        maxBetBps = maxBetBps_;
        maxExposureBps = maxExposureBps_;
        emit CapsUpdated(maxBetBps_, maxExposureBps_);
    }

    // ---------------------------------------------------------------------
    // Game hooks (reserve / settle / refund)
    // ---------------------------------------------------------------------

    modifier onlyGame() {
        if (!isGame[msg.sender]) revert NotGame();
        _;
    }

    /// @inheritdoc IHouseBankroll
    function reserve(uint256 stake, uint256 grossPayout) external onlyGame nonReentrant returns (uint256 id) {
        if (grossPayout == 0) revert ZeroPayout();

        // `stake` is already inside the vault (game transferred it in first), so
        // totalAssets already reflects it. Caps are measured against that.
        uint256 assets = totalAssets();
        // Single-bet cap.
        if (grossPayout > Math.mulDiv(assets, maxBetBps, BPS)) revert BetTooLarge();
        // Aggregate exposure cap. With maxExposureBps <= BPS this keeps
        // totalReserved <= assets == balanceOf(this), i.e. solvency.
        uint256 newReserved = totalReserved + grossPayout;
        if (newReserved > Math.mulDiv(assets, maxExposureBps, BPS)) revert ExposureTooHigh();

        totalReserved = newReserved;
        id = reservationCount++;
        _reservations[id] = Reservation({game: msg.sender, gross: grossPayout, open: true});

        emit Reserved(id, msg.sender, stake, grossPayout);
    }

    /// @inheritdoc IHouseBankroll
    /// @dev Not gated by `onlyGame`: settling an EXISTING reservation is
    ///      restricted to the game that opened it (`r.game == msg.sender`), and
    ///      reservations can only be created by a registered game via `reserve`.
    ///      Gating on current registration instead would strand a deregistered
    ///      game's live bets (reservation stuck open, LP funds locked forever),
    ///      contradicting the deregisterGame guarantee.
    function settle(uint256 id, address player, uint256 payout) external nonReentrant {
        Reservation storage r = _reservations[id];
        if (!r.open) revert ReservationClosed();
        if (r.game != msg.sender) revert WrongGame();
        if (payout > r.gross) revert PayoutExceedsReserved();

        // Release the reservation BEFORE paying (checks-effects-interactions).
        r.open = false;
        totalReserved -= r.gross;

        if (payout != 0) {
            IERC20(asset()).safeTransfer(player, payout);
        }
        emit Settled(id, player, payout);
    }

    /// @inheritdoc IHouseBankroll
    /// @dev Not gated by `onlyGame`, for the same reason as `settle`: refunding
    ///      an existing reservation is restricted to its originating game, and a
    ///      deregistered game must still be able to wind its open bets down.
    function refund(uint256 id, address player, uint256 stake) external nonReentrant {
        Reservation storage r = _reservations[id];
        if (!r.open) revert ReservationClosed();
        if (r.game != msg.sender) revert WrongGame();
        // The stake is part of the reserved gross, so this can never pay out
        // more than was reserved.
        if (stake > r.gross) revert PayoutExceedsReserved();

        r.open = false;
        totalReserved -= r.gross;

        if (stake != 0) {
            IERC20(asset()).safeTransfer(player, stake);
        }
        emit Refunded(id, player, stake);
    }

    // ---------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------

    /// @inheritdoc IHouseBankroll
    function chip() external view returns (address) {
        return asset();
    }

    /// @inheritdoc IHouseBankroll
    function freeAssets() public view returns (uint256) {
        uint256 bal = totalAssets();
        return bal > totalReserved ? bal - totalReserved : 0;
    }

    /// @notice Read a reservation record.
    function getReservation(uint256 id) external view returns (address game, uint256 gross, bool open) {
        Reservation storage r = _reservations[id];
        return (r.game, r.gross, r.open);
    }

    // ---------------------------------------------------------------------
    // ERC-4626 overrides: reservations must stay locked in the vault
    // ---------------------------------------------------------------------

    /// @dev Virtual-share offset for first-depositor inflation defense.
    function _decimalsOffset() internal pure override returns (uint8) {
        return DECIMALS_OFFSET;
    }

    /// @notice LPs may only withdraw unreserved assets.
    function maxWithdraw(address owner) public view override returns (uint256) {
        uint256 ownerAssets = super.maxWithdraw(owner);
        uint256 free = freeAssets();
        return ownerAssets < free ? ownerAssets : free;
    }

    /// @notice LPs may only redeem shares backed by unreserved assets.
    function maxRedeem(address owner) public view override returns (uint256) {
        uint256 ownerShares = super.maxRedeem(owner);
        uint256 freeShares = _convertToShares(freeAssets(), Math.Rounding.Floor);
        return ownerShares < freeShares ? ownerShares : freeShares;
    }

    /// @dev Hard guard: a withdrawal may never dip the balance below the
    ///      outstanding reserved payout, even via a direct withdraw/redeem call.
    function _withdraw(address caller, address receiver, address owner, uint256 assets, uint256 shares)
        internal
        override
        nonReentrant
    {
        uint256 bal = totalAssets();
        if (bal < assets || bal - assets < totalReserved) revert ExceedsFreeLiquidity();
        super._withdraw(caller, receiver, owner, assets, shares);
    }

    /// @dev Reentrancy guard on the deposit path (chip pulls could re-enter).
    function _deposit(address caller, address receiver, uint256 assets, uint256 shares) internal override nonReentrant {
        super._deposit(caller, receiver, assets, shares);
    }
}
