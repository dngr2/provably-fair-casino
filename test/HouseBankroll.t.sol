// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BaseTest} from "./Base.t.sol";
import {HouseBankroll} from "../src/HouseBankroll.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {ReentrantChip} from "./mocks/ReentrantChip.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";

contract HouseBankrollTest is BaseTest {
    // A registered game EOA-style caller for direct reserve/settle unit tests.
    address internal gameActor = address(0x6A3E);

    function setUp() public override {
        super.setUp();
        vm.prank(owner);
        vault.registerGame(gameActor);
    }

    // --- registration / access control -----------------------------------

    function test_onlyOwner_registersGames() public {
        vm.prank(player);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, player));
        vault.registerGame(address(0xDEAD));
    }

    function test_nonGame_cannotReserve() public {
        vm.prank(player);
        vm.expectRevert(HouseBankroll.NotGame.selector);
        vault.reserve(1e18, 2e18);
    }

    function test_deregisterGame_blocksReserve() public {
        vm.prank(owner);
        vault.deregisterGame(gameActor);
        vm.prank(gameActor);
        vm.expectRevert(HouseBankroll.NotGame.selector);
        vault.reserve(1e18, 2e18);
    }

    // --- caps ------------------------------------------------------------

    function test_setCaps_validation() public {
        vm.startPrank(owner);
        vm.expectRevert(HouseBankroll.InvalidBps.selector);
        vault.setCaps(0, 5_000); // zero maxBet
        vm.expectRevert(HouseBankroll.InvalidBps.selector);
        vault.setCaps(6_000, 5_000); // maxBet > exposure
        vm.expectRevert(HouseBankroll.InvalidBps.selector);
        vault.setCaps(1_000, 10_001); // exposure > 100%
        vault.setCaps(2_000, 8_000); // ok
        vm.stopPrank();
        assertEq(vault.maxBetBps(), 2_000);
        assertEq(vault.maxExposureBps(), 8_000);
    }

    function test_reserve_revertsAboveMaxBet() public {
        uint256 assets = vault.totalAssets();
        uint256 tooBig = (assets * MAX_BET_BPS) / 10_000 + 1;
        vm.prank(gameActor);
        vm.expectRevert(HouseBankroll.BetTooLarge.selector);
        vault.reserve(0, tooBig);
    }

    function test_reserve_revertsAboveExposure() public {
        // maxBet 10%, exposure 50%. Fill up to exposure with 5 max bets, 6th fails.
        uint256 assets = vault.totalAssets();
        uint256 betGross = (assets * MAX_BET_BPS) / 10_000;
        for (uint256 i = 0; i < 5; i++) {
            vm.prank(gameActor);
            vault.reserve(0, betGross);
        }
        assertEq(vault.totalReserved(), betGross * 5);
        // 6th would exceed 50% exposure.
        vm.prank(gameActor);
        vm.expectRevert(HouseBankroll.ExposureTooHigh.selector);
        vault.reserve(0, betGross);
    }

    function test_reserve_zeroPayoutReverts() public {
        vm.prank(gameActor);
        vm.expectRevert(HouseBankroll.ZeroPayout.selector);
        vault.reserve(0, 0);
    }

    // --- reserve / settle / refund accounting ----------------------------

    function test_settle_win_paysPlayerAndReleasesReservation() public {
        uint256 stake = 100e18;
        uint256 gross = 200e18;
        uint256 id = _reserveAs(gameActor, stake, gross);
        assertEq(vault.totalReserved(), gross);

        uint256 beforeBal = chip.balanceOf(player);
        vm.prank(gameActor);
        vault.settle(id, player, gross);

        assertEq(chip.balanceOf(player), beforeBal + gross);
        assertEq(vault.totalReserved(), 0);
        (,, bool open) = vault.getReservation(id);
        assertFalse(open);
    }

    function test_settle_loss_keepsStakeAsProfit() public {
        uint256 stake = 100e18;
        uint256 gross = 200e18;
        uint256 assetsBefore = vault.totalAssets();
        uint256 id = _reserveAs(gameActor, stake, gross);
        // stake now inside the vault
        assertEq(vault.totalAssets(), assetsBefore + stake);

        vm.prank(gameActor);
        vault.settle(id, player, 0); // loss

        assertEq(vault.totalReserved(), 0);
        assertEq(vault.totalAssets(), assetsBefore + stake); // LPs richer by the stake
    }

    function test_settle_cannotPayMoreThanReserved() public {
        uint256 id = _reserveAs(gameActor, 100e18, 200e18);
        vm.prank(gameActor);
        vm.expectRevert(HouseBankroll.PayoutExceedsReserved.selector);
        vault.settle(id, player, 200e18 + 1);
    }

    function test_settle_wrongGameReverts() public {
        uint256 id = _reserveAs(gameActor, 100e18, 200e18);
        vm.prank(owner);
        vault.registerGame(address(0xBEEF));
        vm.prank(address(0xBEEF));
        vm.expectRevert(HouseBankroll.WrongGame.selector);
        vault.settle(id, player, 0);
    }

    function test_settle_doubleSettleReverts() public {
        uint256 id = _reserveAs(gameActor, 100e18, 200e18);
        vm.startPrank(gameActor);
        vault.settle(id, player, 0);
        vm.expectRevert(HouseBankroll.ReservationClosed.selector);
        vault.settle(id, player, 0);
        vm.stopPrank();
    }

    function test_refund_returnsStakeAndReleases() public {
        uint256 stake = 100e18;
        uint256 gross = 200e18;
        uint256 id = _reserveAs(gameActor, stake, gross);
        uint256 beforeBal = chip.balanceOf(player);

        vm.prank(gameActor);
        vault.refund(id, player, stake);

        assertEq(chip.balanceOf(player), beforeBal + stake);
        assertEq(vault.totalReserved(), 0);
    }

    function test_refund_cannotExceedReserved() public {
        uint256 id = _reserveAs(gameActor, 100e18, 200e18);
        vm.prank(gameActor);
        vm.expectRevert(HouseBankroll.PayoutExceedsReserved.selector);
        vault.refund(id, player, 200e18 + 1);
    }

    // --- solvency: balance always covers reservations --------------------

    function test_solvency_balanceCoversReserved() public {
        uint256 assets = vault.totalAssets();
        uint256 betGross = (assets * MAX_BET_BPS) / 10_000;
        for (uint256 i = 0; i < 5; i++) {
            vm.prank(gameActor);
            vault.reserve(0, betGross);
        }
        assertGe(chip.balanceOf(address(vault)), vault.totalReserved());
    }

    // --- ERC4626: withdrawals respect reservations -----------------------

    function test_maxWithdraw_limitedByReservations() public {
        // Reserve near the exposure cap, then LP cannot pull reserved funds.
        uint256 assets = vault.totalAssets();
        uint256 betGross = (assets * MAX_BET_BPS) / 10_000;
        for (uint256 i = 0; i < 5; i++) {
            vm.prank(gameActor);
            vault.reserve(0, betGross); // 50% reserved
        }
        uint256 free = vault.freeAssets();
        assertEq(vault.maxWithdraw(lp), free);
        assertLt(free, assets); // strictly less than everything
    }

    function test_withdraw_revertsWhenExceedingFree() public {
        uint256 assets = vault.totalAssets();
        uint256 betGross = (assets * MAX_BET_BPS) / 10_000;
        for (uint256 i = 0; i < 5; i++) {
            vm.prank(gameActor);
            vault.reserve(0, betGross);
        }
        uint256 free = vault.freeAssets();
        // Attempt to withdraw one wei more than free -> capped by maxWithdraw.
        vm.prank(lp);
        vm.expectRevert(abi.encodeWithSelector(ERC4626.ERC4626ExceededMaxWithdraw.selector, lp, free + 1, free));
        vault.withdraw(free + 1, lp, lp);
    }

    function test_withdraw_freeAssetsSucceeds() public {
        vm.prank(gameActor);
        uint256 id = vault.reserve(0, 50_000e18);
        uint256 free = vault.freeAssets();
        uint256 lpBefore = chip.balanceOf(lp);
        vm.prank(lp);
        vault.withdraw(free, lp, lp);
        assertEq(chip.balanceOf(lp), lpBefore + free);
        assertGe(chip.balanceOf(address(vault)), vault.totalReserved());
        // reservation still fully backed
        (,, bool open) = vault.getReservation(id);
        assertTrue(open);
    }

    // --- ERC4626: LPs win/lose with the house ----------------------------

    function test_shareValue_risesOnHouseWin() public {
        // Second LP joins, then a player loses a bet -> both LPs' shares rise.
        address lp2 = address(0x2D);
        _fund(lp2, 100_000e18);
        vm.startPrank(lp2);
        chip.approve(address(vault), 100_000e18);
        uint256 shares = vault.deposit(100_000e18, lp2);
        vm.stopPrank();

        uint256 assetsBefore = vault.convertToAssets(shares);

        // Player loses 10_000 chips into the vault.
        uint256 id = _reserveAs(gameActor, 10_000e18, 20_000e18);
        vm.prank(gameActor);
        vault.settle(id, player, 0);

        uint256 assetsAfter = vault.convertToAssets(shares);
        assertGt(assetsAfter, assetsBefore);
    }

    function test_inflationDefense_decimalsOffset() public view {
        // 18-decimal asset + 6 offset => 24-decimal shares.
        assertEq(vault.decimals(), 24);
    }

    // --- deregistration must not strand live reservations ----------------

    /// @dev A game deregistered while it still has an OPEN bet must remain able
    ///      to wind that bet down (resolve). Otherwise the reservation is stuck
    ///      open forever and its LP funds are permanently locked. The contract
    ///      documents exactly this guarantee ("does not touch its open bets").
    function test_deregisteredGame_canStillResolveOpenBet() public {
        bytes32 seed = keccak256("strand-seed");
        uint256 stake = 100e18;

        _fund(player, stake);
        vm.startPrank(player);
        chip.approve(address(dice), stake);
        uint256 betId = dice.placeBet(_commit(player, seed), 50, stake);
        vm.stopPrank();

        (,, uint64 revealDeadline, uint64 targetBlock,,,, uint256 resId) = dice.getBet(betId);
        vm.roll(revealDeadline);
        vm.prank(player);
        dice.reveal(betId, seed);

        // Owner pulls the game's registration WHILE the bet is still open.
        vm.prank(owner);
        vault.deregisterGame(address(dice));

        // Entropy block arrives; anyone resolves. This must NOT revert.
        bytes32 entropy = _findDiceEntropy(betId, seed, 50, false); // deterministic loss
        vm.roll(uint256(targetBlock) + 1);
        vm.setBlockhash(targetBlock, entropy);

        uint256 reservedBefore = vault.totalReserved();
        dice.resolve(betId);

        // Reservation released; LP funds freed instead of locked forever.
        (,, bool open) = vault.getReservation(resId);
        assertFalse(open, "reservation must be released after resolve");
        assertEq(vault.totalReserved(), reservedBefore - dice.quotePayout(50, stake));
    }

    /// @dev Same guarantee via the void path: a deregistered game must still be
    ///      able to refund a never-resolved bet.
    function test_deregisteredGame_canStillVoidOpenBet() public {
        bytes32 seed = keccak256("strand-seed-2");
        uint256 stake = 100e18;

        _fund(player, stake);
        vm.startPrank(player);
        chip.approve(address(dice), stake);
        uint256 betId = dice.placeBet(_commit(player, seed), 50, stake);
        vm.stopPrank();

        (,, uint64 revealDeadline,,,,, uint256 resId) = dice.getBet(betId);

        vm.prank(owner);
        vault.deregisterGame(address(dice));

        // Reveal window lapses with no reveal -> voidable. Must NOT revert.
        vm.roll(uint256(revealDeadline) + 1);
        uint256 playerBefore = chip.balanceOf(player);
        dice.voidBet(betId);

        assertEq(chip.balanceOf(player), playerBefore + stake, "stake must be refunded");
        (,, bool open) = vault.getReservation(resId);
        assertFalse(open, "reservation must be released after void");
        assertEq(vault.totalReserved(), 0);
    }

    /// @dev But a deregistered game must NOT be able to open NEW reservations.
    function test_deregisteredGame_cannotOpenNewReservation() public {
        vm.prank(owner);
        vault.deregisterGame(gameActor);
        vm.prank(gameActor);
        vm.expectRevert(HouseBankroll.NotGame.selector);
        vault.reserve(1e18, 2e18);
    }

    // --- reentrancy on the chip token ------------------------------------

    function test_reentrancy_onSettleIsBlocked() public {
        ReentrantChip evil = new ReentrantChip();
        vm.prank(owner);
        HouseBankroll evilVault = new HouseBankroll(IERC20(address(evil)), owner, MAX_BET_BPS, MAX_EXPOSURE_BPS);
        evil.setTarget(address(evilVault));

        vm.prank(owner);
        evilVault.registerGame(gameActor);

        // Fund + deposit as LP.
        evil.mint(lp, BANKROLL);
        vm.startPrank(lp);
        evil.approve(address(evilVault), BANKROLL);
        evilVault.deposit(BANKROLL, lp);
        vm.stopPrank();

        // Reserve then settle a win; the payout transfer re-enters redeem().
        uint256 stake = 100e18;
        uint256 gross = 200e18;
        evil.mint(gameActor, stake);
        vm.startPrank(gameActor);
        evil.transfer(address(evilVault), stake);
        uint256 id = evilVault.reserve(stake, gross);
        vm.stopPrank();

        evil.arm(true);
        vm.prank(gameActor);
        evilVault.settle(id, player, gross); // completes; reentrant redeem must fail

        assertTrue(evil.reentered(), "reentry attempt should have fired");
        assertFalse(evil.reentrySucceeded(), "ReentrancyGuard must block reentry");
    }

    // --- helpers ---------------------------------------------------------

    function _reserveAs(address game, uint256 stake, uint256 gross) internal returns (uint256 id) {
        _fund(game, stake);
        vm.startPrank(game);
        chip.transfer(address(vault), stake);
        id = vault.reserve(stake, gross);
        vm.stopPrank();
    }
}
