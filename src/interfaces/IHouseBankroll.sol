// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title IHouseBankroll
/// @notice Minimal interface a registered game uses to reserve and settle
///         potential payouts against the shared house bankroll.
/// @dev The full accounting/solvency model lives in HouseBankroll. Games only
///      ever touch these three mutating entry points plus the read helpers.
interface IHouseBankroll {
    /// @notice Reserve a bet's maximum gross payout against the bankroll.
    /// @dev MUST be called by a registered game AFTER the player's `stake` has
    ///      already been transferred into the bankroll (so it is counted in
    ///      `totalAssets`). Enforces the single-bet and aggregate-exposure caps.
    /// @param stake the player's wagered amount already deposited into the vault
    /// @param grossPayout the maximum amount the player could be paid on a win
    /// @return id the reservation identifier (used by settle/refund)
    function reserve(uint256 stake, uint256 grossPayout) external returns (uint256 id);

    /// @notice Settle a reserved bet, paying the player `payout` (0 on a loss).
    /// @dev `payout` may not exceed the reservation's reserved gross payout.
    ///      On a loss (`payout == 0`) the player's stake stays in the vault as
    ///      liquidity-provider profit. Releases the reservation.
    /// @param id reservation to settle
    /// @param player recipient of a winning payout
    /// @param payout amount to pay the player (<= reserved gross; 0 = loss)
    function settle(uint256 id, address player, uint256 payout) external;

    /// @notice Void a reserved bet and return the player's stake.
    /// @dev Releases the reservation and refunds exactly `stake`. Used by games
    ///      when a bet is cancelled (reveal missed / entropy expired). `stake`
    ///      may not exceed the reservation's reserved gross payout.
    /// @param id reservation to void
    /// @param player recipient of the refunded stake
    /// @param stake amount to refund (the original wager)
    function refund(uint256 id, address player, uint256 stake) external;

    /// @notice The ERC-20 chip token backing the vault.
    function chip() external view returns (address);

    /// @notice Total gross payout currently reserved across all open bets.
    function totalReserved() external view returns (uint256);

    /// @notice Assets not locked by outstanding reservations.
    function freeAssets() external view returns (uint256);
}
