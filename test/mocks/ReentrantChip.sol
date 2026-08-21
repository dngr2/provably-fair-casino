// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

interface IReentryTarget {
    function redeem(uint256 shares, address receiver, address owner) external returns (uint256);
    function balanceOf(address) external view returns (uint256);
}

/// @dev A malicious chip whose transfer re-enters the bankroll's `redeem`.
///      It records whether the reentrant call succeeded so a test can assert
///      the ReentrancyGuard blocked it. The token's own transfer still
///      completes so non-reentrant flows behave normally.
contract ReentrantChip is ERC20 {
    IReentryTarget public target;
    bool public armed;
    bool public reentered;
    bool public reentrySucceeded;

    constructor() ERC20("Reentrant Chip", "rCHIP") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setTarget(address t) external {
        target = IReentryTarget(t);
    }

    function arm(bool on) external {
        armed = on;
    }

    function _update(address from, address to, uint256 value) internal override {
        super._update(from, to, value);
        // Re-enter on the way out of the vault (vault paying/returning chips).
        if (armed && from == address(target) && address(target) != address(0)) {
            armed = false; // one-shot to avoid infinite recursion on failure paths
            reentered = true;
            try target.redeem(1, address(this), address(this)) returns (uint256) {
                reentrySucceeded = true;
            } catch {
                reentrySucceeded = false;
            }
        }
    }
}
