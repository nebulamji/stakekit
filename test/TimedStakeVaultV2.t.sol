// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {TimedStakeVaultV2} from "../src/TimedStakeVaultV2.sol";
import {MockToken} from "./StakeKit.t.sol";

abstract contract V2Base is Test {
    uint256 constant DAY = 1 days;
    MockToken coin;
    MockToken usdg;
    TimedStakeVaultV2 vault;

    function _setUpVault() internal {
        vm.warp(1_000 * DAY + 3 hours);
        coin = new MockToken("JAZZ", 18);
        usdg = new MockToken("USDG", 6);
        vault = new TimedStakeVaultV2(address(coin), address(usdg));
    }

    function _deposit(address who, uint256 amount, uint16 lockDays) internal returns (uint256 id) {
        coin.mint(who, amount);
        vm.startPrank(who);
        coin.approve(address(vault), amount);
        id = vault.deposit(amount, lockDays);
        vm.stopPrank();
    }

    function _fund(uint256 amount) internal {
        usdg.mint(address(this), amount);
        usdg.approve(address(vault), amount);
        vault.fund(1, amount);
    }

    function _today() internal view returns (uint256) {
        return vm.getBlockTimestamp() / DAY;
    }

    function _toDay(uint256 d) internal {
        vm.warp(d * DAY);
    }

    function _claim(uint256 id) internal returns (uint256 q) {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        address o = vault.position(id).owner;
        uint256 b = usdg.balanceOf(o);
        vault.claim(ids);
        q = usdg.balanceOf(o) - b;
    }
}

contract TimedStakeVaultV2Test is V2Base {
    address alice = makeAddr("alice");
    address bobby = makeAddr("bobby");

    function setUp() public {
        _setUpVault();
    }

    function test_locksAndMultipliers() public view {
        assertEq(vault.multiplierBps(0), 10_000);
        assertEq(vault.multiplierBps(30), 12_500);
        assertEq(vault.multiplierBps(90), 17_500);
        assertEq(vault.multiplierBps(180), 25_000);
        assertEq(vault.multiplierBps(365), 40_000);
        assertEq(vault.multiplierBps(730), 50_000);
    }

    function test_anUnknownLockIsRefused() public {
        coin.mint(alice, 1e18);
        vm.startPrank(alice);
        coin.approve(address(vault), 1e18);
        vm.expectRevert("Vault: lock is 0, 30, 90, 180, 365 or 730 days");
        vault.deposit(1e18, 60);
        vm.stopPrank();
    }

    function test_holdsThePrincipalAndActivatesAtLeast24hLater() public {
        vm.warp((_today() + 1) * DAY - 1);
        uint256 id = _deposit(alice, 100e18, 0);
        TimedStakeVaultV2.Position memory p = vault.position(id);
        assertEq(coin.balanceOf(address(vault)), 100e18);
        assertEq(p.activation, (_today() + 2) * DAY);
        assertGe(p.activation, vm.getBlockTimestamp() + 24 hours);
        assertEq(vault.weightAt(id, p.activation - 1), 0);
        assertEq(vault.weightAt(id, p.activation), 20 * (100e18 / 10));
    }

    function test_seniorityIsFivePercentPerThirtyDaysToDouble() public {
        uint256 id = _deposit(alice, 100e18, 0);
        uint64 act = vault.position(id).activation;
        uint256 unit = 100e18 / 10;
        assertEq(vault.weightAt(id, act + 29 days), 20 * unit);
        assertEq(vault.weightAt(id, act + 30 days), 21 * unit);
        assertEq(vault.weightAt(id, act + 600 days), 40 * unit, "+100% at 20 months");
        assertEq(vault.weightAt(id, act + 2_000 days), 40 * unit, "capped");
    }

    function test_fundsStreamNextEpochAndLocksWeighTheShare() public {
        uint256 a = _deposit(alice, 100e18, 0);
        uint256 b = _deposit(bobby, 100e18, 730);
        uint256 e = vault.nextEpochDay();
        _toDay(e - 1);
        _fund(600e6);
        _toDay(e + 1);
        assertGt(_claim(a), 0);
        _toDay(e + 7);
        _claim(a);
        _claim(b);
        uint256 qa = usdg.balanceOf(alice);
        uint256 qb = usdg.balanceOf(bobby);
        assertApproxEqAbs(qa * 5, qb, 10, "730 days earns 5x");
        assertApproxEqAbs(qa + qb, 600e6, 4);
    }

    function test_extendRaisesTheMultiplierFromTheNextDayAndKeepsTheClock() public {
        uint256 a = _deposit(alice, 100e18, 0);
        uint64 act = vault.position(a).activation;
        _toDay(act / DAY + 40); // one seniority step in
        vm.prank(alice);
        vault.extend(a, 365);
        TimedStakeVaultV2.Position memory p = vault.position(a);
        assertEq(p.lockDays, 365);
        assertEq(p.lockEnd, act + 365 days, "the lock runs from activation");
        uint256 unit = 100e18 / 10;
        assertEq(vault.weightAt(a, vm.getBlockTimestamp()), 21 * unit, "unchanged today");
        assertEq(vault.weightAt(a, (_today() + 1) * DAY), 21 * unit * 4, "4x from tomorrow, seniority kept");
        assertEq(vault.weightAt(a, act + 60 days), 22 * unit * 4, "and it keeps stepping");
        vm.prank(alice);
        vm.expectRevert("Vault: longer only");
        vault.extend(a, 180);
    }

    function test_extendBeforeActivationCountsFromActivation() public {
        uint256 a = _deposit(alice, 100e18, 0);
        vm.prank(alice);
        vault.extend(a, 90);
        uint64 act = vault.position(a).activation;
        assertEq(vault.weightAt(a, act), 20 * (100e18 * 17_500 / 100_000));
    }

    function test_lockCooldownAndExactPrincipal() public {
        uint256 id = _deposit(alice, 100e18, 30);
        TimedStakeVaultV2.Position memory p = vault.position(id);
        vm.warp(p.lockEnd - 1);
        vm.prank(alice);
        vm.expectRevert("Vault: locked");
        vault.requestUnstake(id);
        vm.warp(p.lockEnd);
        vm.prank(alice);
        vault.requestUnstake(id);
        vm.warp(p.lockEnd + 7 days - 1);
        vm.prank(alice);
        vm.expectRevert("Vault: cooldown");
        vault.withdraw(id);
        vm.warp(p.lockEnd + 7 days);
        vm.prank(alice);
        vault.withdraw(id);
        assertEq(coin.balanceOf(alice), 100e18);
        vm.prank(alice);
        vm.expectRevert("Vault: withdrawn");
        vault.withdraw(id);
    }

    function test_aPendingExtensionIsCancelledByTheRequest() public {
        uint256 a = _deposit(alice, 100e18, 0);
        uint256 b = _deposit(bobby, 100e18, 0);
        uint64 act = vault.position(a).activation;
        _toDay(act / DAY + 100);
        vm.prank(alice);
        vault.extend(a, 30); // the new lock end (activation + 30 days) is already past
        vm.prank(alice);
        vault.requestUnstake(a); // same day: the extension, due tomorrow, is cancelled before it starts
        _toDay(_today() + 3);
        vault.poke(120);
        assertEq(vault.weightAt(a, vm.getBlockTimestamp()), 0);
        assertEq(vault.totalWeight(), vault.weightAt(b, vm.getBlockTimestamp()), "only bobby earns");
    }

    function test_nothingEarnsAfterTheRequest() public {
        uint256 a = _deposit(alice, 100e18, 0);
        uint256 b = _deposit(bobby, 100e18, 0);
        uint256 e = vault.nextEpochDay();
        _toDay(e - 1);
        _fund(700e6);
        _toDay(e + 1);
        vm.prank(alice);
        vault.requestUnstake(a);
        _toDay(e + 7);
        assertApproxEqAbs(_claim(a), 50e6, 2);
        assertApproxEqAbs(_claim(b), 650e6, 2);
    }

    function test_coinRewardsAreKeptApartFromPrincipal() public {
        uint256 a = _deposit(alice, 100e18, 0);
        coin.mint(address(this), 70e18);
        coin.approve(address(vault), 70e18);
        uint256 e = vault.nextEpochDay();
        _toDay(e - 1);
        vault.fund(0, 70e18);
        _toDay(e + 7);
        vm.prank(alice);
        vault.requestUnstake(a);
        vm.warp(vm.getBlockTimestamp() + 7 days);
        vm.prank(alice);
        vault.withdraw(a);
        assertApproxEqAbs(coin.balanceOf(alice), 170e18, 1e6, "principal plus the coin rewards");
        assertEq(vault.totalPrincipal(), 0);
    }
}

contract V2Handler is Test {
    TimedStakeVaultV2 vault;
    MockToken coin;
    MockToken usdg;
    address[3] members = [address(0xA11CE), address(0xB0B), address(0xCA7)];
    uint16[6] locks = [uint16(0), 30, 90, 180, 365, 730];
    uint256[] public ids;

    constructor(TimedStakeVaultV2 v, MockToken c, MockToken u) {
        (vault, coin, usdg) = (v, c, u);
    }

    function _catchUp() internal {
        while (vault.lastDay() < vm.getBlockTimestamp() / 1 days) vault.poke(120);
    }

    function deposit(uint256 who, uint256 amount, uint256 lock) external {
        _catchUp();
        address m = members[who % 3];
        amount = bound(amount, 1e18, 1e24);
        coin.mint(m, amount);
        vm.startPrank(m);
        coin.approve(address(vault), amount);
        ids.push(vault.deposit(amount, locks[lock % 6]));
        vm.stopPrank();
    }

    function extend(uint256 pick, uint256 lock) external {
        if (ids.length == 0) return;
        _catchUp();
        uint256 id = ids[pick % ids.length];
        TimedStakeVaultV2.Position memory p = vault.position(id);
        uint16 l = locks[lock % 6];
        if (p.requestedAt != 0 || l <= p.lockDays) return;
        vm.prank(p.owner);
        vault.extend(id, l);
    }

    function request(uint256 pick) external {
        if (ids.length == 0) return;
        _catchUp();
        uint256 id = ids[pick % ids.length];
        TimedStakeVaultV2.Position memory p = vault.position(id);
        if (p.requestedAt != 0 || vm.getBlockTimestamp() < p.lockEnd) return;
        vm.prank(p.owner);
        vault.requestUnstake(id);
    }

    function withdraw(uint256 pick) external {
        if (ids.length == 0) return;
        _catchUp();
        uint256 id = ids[pick % ids.length];
        TimedStakeVaultV2.Position memory p = vault.position(id);
        if (p.requestedAt == 0 || p.withdrawn || vm.getBlockTimestamp() < p.requestedAt + 7 days) return;
        uint256 b = coin.balanceOf(p.owner);
        uint256 owedCoin = vault.owed(id, 0);
        vm.prank(p.owner);
        vault.withdraw(id);
        assertEq(coin.balanceOf(p.owner) - b, p.amount + owedCoin, "exact principal plus coin rewards");
    }

    function claim(uint256 pick) external {
        if (ids.length == 0) return;
        _catchUp();
        uint256[] memory one = new uint256[](1);
        one[0] = ids[pick % ids.length];
        vault.claim(one);
    }

    function fund(uint256 amount, bool inCoin) external {
        _catchUp();
        amount = bound(amount, 1, 1e12);
        MockToken t = inCoin ? coin : usdg;
        t.mint(address(this), amount);
        t.approve(address(vault), amount);
        vault.fund(inCoin ? 0 : 1, amount);
    }

    function warp(uint256 secs) external {
        vm.warp(vm.getBlockTimestamp() + bound(secs, 1, 40 days));
        _catchUp();
        vault.poke(1);
    }

    function count() external view returns (uint256) {
        return ids.length;
    }
}

contract TimedStakeVaultV2Invariants is StdInvariant, V2Base {
    V2Handler h;

    function setUp() public {
        _setUpVault();
        h = new V2Handler(vault, coin, usdg);
        targetContract(address(h));
    }

    function invariant_conservation() public view {
        assertLe(vault.paid(0), vault.funded(0));
        assertLe(vault.paid(1), vault.funded(1));
    }

    /// Principal plus unpaid coin rewards are held; every quote unit is funded and unpaid.
    function invariant_solvent() public view {
        assertEq(coin.balanceOf(address(vault)), vault.totalPrincipal() + vault.funded(0) - vault.paid(0));
        assertEq(usdg.balanceOf(address(vault)), vault.funded(1) - vault.paid(1));
        uint256 c;
        uint256 q;
        for (uint256 i; i < h.count(); ++i) {
            (uint256 ec, uint256 eq) = vault.earned(h.ids(i));
            c += ec;
            q += eq;
        }
        assertLe(c, vault.funded(0) - vault.paid(0));
        assertLe(q, vault.funded(1) - vault.paid(1));
    }

    /// The scheduled weight on the grid equals the sum of every position's weight (all its slots) right now.
    function invariant_weightMatchesPositions() public view {
        if (vault.lastDay() != vault.lastUpdate() / 1 days) return;
        uint256 w;
        for (uint256 i; i < h.count(); ++i) w += vault.weightAt(h.ids(i), vault.lastUpdate());
        assertEq(vault.totalWeight(), w);
    }
}
