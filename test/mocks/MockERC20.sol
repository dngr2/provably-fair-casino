// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @dev Minimal freely-mintable ERC-20 for tests.
contract MockERC20 is ERC20 {
    constructor() ERC20("Mock Chip", "mCHIP") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}
