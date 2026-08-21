// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {HouseBankroll} from "../../src/HouseBankroll.sol";
import {MockERC20} from "../mocks/MockERC20.sol";

/// @dev Stateful invariant handler. It plays TWO roles against one bankroll:
///
///   * a registered GAME that opens reservations and settles/refunds them, and
///   * a set of LIQUIDITY PROVIDERS that deposit and withdraw.
///
/// Every action is bounded so it can never revert (verified by running the
/// suite under `fail_on_revert = true`, which requires 0 reverts). The handler
/// mirrors every chip movement into ghost totals so the test can assert an
/// exact balance-sheet identity in addition to the solvency inequality.
contract BankrollHandler is Test {
    HouseBankroll public immutable vault;
    MockERC20 public immutable chip;

    uint256 internal constant BPS = 10_000;

    address[3] public lps = [address(0x1111), address(0x2222), address(0x3333)];
    address internal constant PLAYER = address(0xB0B);

    // Open reservations opened by this handler-as-game.
    struct Res {
        uint256 gross;
        uint256 stake;
        bool open;
    }

    mapping(uint256 => Res) public res;
    uint256[] public openIds;

    // --- ghost balance-sheet totals -------------------------------------
    uint256 public gDeposited; // chips pulled in via deposits
    uint256 public gWithdrawn; // chips paid out via redemptions
    uint256 public gStaked; // chips pushed in as bet stakes
    uint256 public gPaidOut; // chips paid to winners
    uint256 public gRefunded; // chips returned as voided stakes
    uint256 public gOpenGross; // sum of gross over open reservations

    // call counters (visibility into non-hollow-ness)
    uint256 public callsDeposit;
    uint256 public callsWithdraw;
    uint256 public callsReserve;
    uint256 public callsSettle;
    uint256 public callsRefund;

    constructor(HouseBankroll vault_, MockERC20 chip_) {
        vault = vault_;
        chip = chip_;
    }

    function _lp(uint256 seed) internal view returns (address) {
        return lps[seed % lps.length];
    }

    // --- LP actions ------------------------------------------------------

    function deposit(uint256 actorSeed, uint256 amount) external {
        callsDeposit++;
        address lp = _lp(actorSeed);
        amount = bound(amount, 1, 1_000_000e18);
        chip.mint(lp, amount);
        vm.startPrank(lp);
        chip.approve(address(vault), amount);
        vault.deposit(amount, lp);
        vm.stopPrank();
        gDeposited += amount;
    }

    function withdraw(uint256 actorSeed, uint256 shareSeed) external {
        callsWithdraw++;
        address lp = _lp(actorSeed);
        uint256 maxShares = vault.maxRedeem(lp);
        if (maxShares == 0) return; // nothing withdrawable (revert-free no-op)
        uint256 shares = bound(shareSeed, 1, maxShares);
        vm.prank(lp);
        uint256 assets = vault.redeem(shares, lp, lp);
        gWithdrawn += assets;
    }

    // --- game actions (this contract is the registered game) -------------

    function openBet(uint256 stakeSeed, uint256 grossSeed) external {
        callsReserve++;
        uint256 assets = vault.totalAssets();
        if (assets == 0) return;
        uint256 maxBet = (assets * vault.maxBetBps()) / BPS;
        uint256 exposureCap = (assets * vault.maxExposureBps()) / BPS;
        uint256 reserved = vault.totalReserved();
        uint256 room = exposureCap > reserved ? exposureCap - reserved : 0;
        uint256 maxGross = maxBet < room ? maxBet : room;
        if (maxGross == 0) return;

        uint256 gross = bound(grossSeed, 1, maxGross);
        uint256 stake = bound(stakeSeed, 1, gross); // stake <= gross always

        // Mirror the real flow: push the stake into the vault, then reserve.
        chip.mint(address(this), stake);
        chip.transfer(address(vault), stake);
        gStaked += stake;

        uint256 id = vault.reserve(stake, gross);
        res[id] = Res({gross: gross, stake: stake, open: true});
        openIds.push(id);
        gOpenGross += gross;
    }

    function settleBet(uint256 idSeed, uint256 winSeed) external {
        callsSettle++;
        uint256 id = _pickOpen(idSeed);
        if (id == type(uint256).max) return;
        Res storage r = res[id];
        // Win pays the full reserved gross; loss pays nothing.
        uint256 payout = (winSeed % 2 == 0) ? r.gross : 0;
        vault.settle(id, PLAYER, payout);
        gPaidOut += payout;
        gOpenGross -= r.gross;
        r.open = false;
    }

    function refundBet(uint256 idSeed) external {
        callsRefund++;
        uint256 id = _pickOpen(idSeed);
        if (id == type(uint256).max) return;
        Res storage r = res[id];
        vault.refund(id, PLAYER, r.stake);
        gRefunded += r.stake;
        gOpenGross -= r.gross;
        r.open = false;
    }

    function _pickOpen(uint256 seed) internal view returns (uint256) {
        uint256 len = openIds.length;
        if (len == 0) return type(uint256).max;
        uint256 start = seed % len;
        for (uint256 k = 0; k < len; k++) {
            uint256 id = openIds[(start + k) % len];
            if (res[id].open) return id;
        }
        return type(uint256).max;
    }
}
