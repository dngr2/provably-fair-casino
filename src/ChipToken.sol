// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

/// @title ChipToken
/// @notice Play-money ERC-20 "chip" used to wager in the reference casino.
///
/// @dev This is a TEST/REFERENCE token. It has a permissionless faucet and an
///      owner mint so anyone can obtain chips to exercise the games on a
///      testnet or local chain. It is NOT money and carries no value. Do not
///      reuse this faucet pattern for a token intended to hold value.
contract ChipToken is ERC20, Ownable {
    /// @notice Maximum chips a single faucet call dispenses.
    uint256 public constant FAUCET_AMOUNT = 1_000e18;

    constructor(address initialOwner) ERC20("Casino Chip", "CHIP") Ownable(initialOwner) {}

    /// @notice Owner mint (e.g. to seed the initial bankroll in a deployment).
    function mint(address to, uint256 amount) external onlyOwner {
        _mint(to, amount);
    }

    /// @notice Permissionless play-money faucet.
    function faucet() external {
        _mint(msg.sender, FAUCET_AMOUNT);
    }
}
