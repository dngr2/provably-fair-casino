// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {ChipToken} from "../src/ChipToken.sol";
import {HouseBankroll} from "../src/HouseBankroll.sol";
import {Dice} from "../src/games/Dice.sol";
import {CoinFlip} from "../src/games/CoinFlip.sol";
import {Roulette} from "../src/games/Roulette.sol";
import {Slots} from "../src/games/Slots.sol";

/// @notice Deploys the reference casino: a play-money chip, the bankroll vault,
///         and the three games, wiring the games into the vault.
///
/// @dev REFERENCE DEPLOYMENT ONLY. This wires up play-money contracts for study
///      and testnet use. Deploying anything resembling this to accept real-money
///      wagers from the public may require gambling licensing and KYC/AML in
///      your jurisdiction; that is the deployer's responsibility, not this
///      code's. See README.
contract Deploy is Script {
    // Tunables (basis points).
    uint256 internal constant EDGE_BPS = 100; // 1% house edge
    uint256 internal constant MAX_BET_BPS = 1_000; // 10% of assets per bet
    uint256 internal constant MAX_EXPOSURE_BPS = 5_000; // 50% aggregate exposure

    function run()
        external
        returns (ChipToken chip, HouseBankroll vault, Dice dice, CoinFlip coin, Roulette roulette, Slots slots)
    {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(pk);

        vm.startBroadcast(pk);

        chip = new ChipToken(deployer);
        vault = new HouseBankroll(chip, deployer, MAX_BET_BPS, MAX_EXPOSURE_BPS);

        dice = new Dice(vault, EDGE_BPS);
        coin = new CoinFlip(vault, EDGE_BPS);
        roulette = new Roulette(vault); // structural single-zero edge; no edgeBps
        slots = new Slots(vault); // structural paytable edge; no edgeBps

        vault.registerGame(address(dice));
        vault.registerGame(address(coin));
        vault.registerGame(address(roulette));
        vault.registerGame(address(slots));

        vm.stopBroadcast();

        console2.log("ChipToken     ", address(chip));
        console2.log("HouseBankroll ", address(vault));
        console2.log("Dice          ", address(dice));
        console2.log("CoinFlip      ", address(coin));
        console2.log("Roulette      ", address(roulette));
        console2.log("Slots         ", address(slots));
    }
}
