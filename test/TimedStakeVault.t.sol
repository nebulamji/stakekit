// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {TimedStakeVault} from "../src/TimedStakeVault.sol";
import {QStakeModule} from "../src/vendor/qhooks/QStakeModule.sol";
import {MockToken} from "./StakeKit.t.sol";

abstract contract TimedBase is Test {
    uint256 constant DAY = 1 days;
    MockToken coin;
    MockToken usdg;
    QStakeModule module;
    TimedStakeVault vault;
    address builder = makeAddr("builder");
    address bot = makeAddr("bot");

    function _setUpVault() internal {
        vm.warp(1_000 * DAY + 3 hours); // mid-day, so day boundaries are exercised
        coin = new MockToken("JAZZ", 18);
        usdg = new MockToken("USDG", 6);
        module = new QStakeModule(address(coin), address(usdg), builder, 1_000);
        vault = new TimedStakeVault(address(module));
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

    function _toDay(uint256 day) internal {
        vm.warp(day * DAY);
    }

    function _claim(uint256 id) internal returns (uint256 q) {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        address o = vault.position(id).owner;
        uint256 b = usdg.balanceOf(o);
        vault.claim(ids);
        q = usdg.balanceOf(o) - b;
    }

    function _today() internal view returns (uint256) {
        return block.timestamp / DAY;
    }
}

contract TimedStakeVaultTest is TimedBase {
    address alice = makeAddr("alice");
    address bobby = makeAddr("bobby");

    function setUp() public {
        _setUpVault();
    }

    function test_activationIsAtLeast24hAndOnTheGrid() public {
        vm.warp((_today() + 1) * DAY - 1); // one second before midnight
        uint256 id = _deposit(alice, 100e18, 0);
        TimedStakeVault.Position memory p = vault.position(id);
        assertEq(p.activation, (_today() + 2) * DAY);
        assertGe(p.activation, block.timestamp + 24 hours);
        assertEq(vault.weightAt(id, p.activation - 1), 0);
        assertEq(vault.weightAt(id, p.activation), 10 * (100e18 / 10));
        assertEq(module.staked(address(vault)), 100e18, "principal goes straight into the underlying vault");
    }

    function test_nothingEarnsBeforeActivation() public {
        _toDay(vault.nextEpochDay() - 1);
        _fund(700e6);
        _toDay(vault.nextEpochDay()); // the epoch with 700 streaming starts now
        uint256 id = _deposit(alice, 100e18, 0); // activates in 2 days
        _toDay(_today() + 1);
        assertEq(_claim(id), 0);
        _toDay(_today() + 1); // activation boundary
        assertEq(_claim(id), 0, "earning starts at activation, nothing before");
        vm.warp(block.timestamp + 1 days);
        assertApproxEqAbs(_claim(id), 100e6, 2, "one day of a 700/7-day stream");
    }

    function test_fundsStreamNextEpochNotNow() public {
        uint256 id = _deposit(alice, 100e18, 0);
        uint256 e1 = vault.nextEpochDay();
        _toDay(e1 + 1); // alice is active; mid-epoch
        _fund(700e6);
        _toDay(e1 + 3);
        assertEq(_claim(id), 0, "funds that arrived this epoch wait for the next one");
        uint256 e2 = vault.nextEpochDay();
        _toDay(e2 + EPOCH());
        assertApproxEqAbs(_claim(id), 700e6, 2, "the whole week's funding, streamed over the next epoch");
    }

    function test_lockAndCooldown() public {
        uint256 id = _deposit(alice, 100e18, 30);
        TimedStakeVault.Position memory p = vault.position(id);
        vm.warp(p.lockEnd - 1);
        vm.prank(alice);
        vm.expectRevert("Timed: locked");
        vault.requestUnstake(id);
        vm.warp(p.lockEnd);
        vm.prank(alice);
        vault.requestUnstake(id);
        vm.warp(p.lockEnd + 7 days - 1);
        vm.prank(alice);
        vm.expectRevert("Timed: cooldown");
        vault.withdraw(id);
        vm.warp(p.lockEnd + 7 days);
        vm.prank(alice);
        vault.withdraw(id);
        assertEq(coin.balanceOf(alice), 100e18, "exact principal back");
        assertEq(module.staked(address(vault)), 0);
        vm.prank(alice);
        vm.expectRevert("Timed: withdrawn");
        vault.withdraw(id);
    }

    function test_onlyTheOwnerUnstakes() public {
        uint256 id = _deposit(alice, 100e18, 0);
        vm.warp(vault.position(id).activation);
        vm.prank(bobby);
        vm.expectRevert("Timed: owner");
        vault.requestUnstake(id);
    }

    function test_nothingEarnsAfterTheRequest() public {
        uint256 a = _deposit(alice, 100e18, 0);
        uint256 b = _deposit(bobby, 100e18, 0);
        uint256 e1 = vault.nextEpochDay();
        _toDay(e1 - 1);
        _fund(700e6);
        _toDay(e1 + 1); // both active, the 700 streams over [e1, e1+7)
        vm.prank(alice);
        vault.requestUnstake(a);
        _toDay(e1 + EPOCH());
        uint256 qa = _claim(a);
        uint256 qb = _claim(b);
        assertApproxEqAbs(qa, 50e6, 2, "alice: half of day one");
        assertApproxEqAbs(qb, 650e6, 2, "bobby: half of day one, then all of days two to seven");
    }

    function test_lockMultipliers() public {
        uint256 a = _deposit(alice, 100e18, 0);
        uint256 b = _deposit(bobby, 100e18, 90);
        uint256 e1 = vault.nextEpochDay();
        _toDay(e1 - 1);
        _fund(700e6);
        _toDay(e1 + EPOCH());
        uint256 qa = _claim(a);
        uint256 qb = _claim(b);
        assertApproxEqAbs(qa * 2, qb, 4, "90 days locked earns 2x");
        assertApproxEqAbs(qa + qb, 700e6, 4);
    }

    function test_seniorityStepsAreExactAndCapped() public {
        uint256 a = _deposit(alice, 100e18, 0);
        _toDay(vault.position(a).activation / DAY + 35); // five full weeks: alice is at +50%
        assertEq(vault.weightAt(a, block.timestamp), 15 * (100e18 / 10));
        _toDay(_today() + 70);
        assertEq(vault.weightAt(a, block.timestamp), 15 * (100e18 / 10), "capped at +50%");
        uint256 b = _deposit(bobby, 100e18, 0);
        uint256 e = vault.nextEpochDay();
        if (e < vault.position(b).activation / DAY) e += EPOCH();
        _toDay(e - 1);
        _fund(700e6);
        _toDay(e);
        _claim(a);
        _claim(b);
        _toDay(e + 1); // one day, both active, bobby has no seniority yet
        uint256 qa = _claim(a);
        uint256 qb = _claim(b);
        assertApproxEqAbs(qa * 10, qb * 15, 30, "15 : 10 weight");
    }

    function test_aStepMidEpochIsCountedFromItsDay() public {
        uint256 a = _deposit(alice, 100e18, 0);
        uint256 b = _deposit(bobby, 100e18, 0);
        uint256 act = vault.position(a).activation / DAY;
        uint256 e = vault.nextEpochDay();
        while (e + EPOCH() <= act + 7 || e > act + 7) e += EPOCH(); // an epoch that contains alice's first step
        if (e > act + 7) e -= EPOCH();
        vm.prank(bobby); // bobby leaves before the epoch, alice alone: her step changes nothing about her share
        vault.requestUnstake(b);
        _toDay(e - 1);
        _fund(700e6);
        _toDay(e + EPOCH());
        assertApproxEqAbs(_claim(a), 700e6, 4, "alone, she gets the whole stream across the step");
    }

    function test_requestCancelsFutureSteps() public {
        uint256 a = _deposit(alice, 100e18, 0);
        uint256 b = _deposit(bobby, 100e18, 0);
        uint256 act = vault.position(a).activation / DAY;
        _toDay(act + 8); // one step passed
        vm.prank(alice);
        vault.requestUnstake(a);
        _toDay(act + 60);
        vault.poke(1);
        assertEq(vault.totalWeight(), 15 * (100e18 / 10), "only bobby, fully seasoned; alice's later steps were cancelled");
        assertEq(vault.weightAt(a, block.timestamp), 0);
    }

    function test_harvestTakesTheVaultsShareOfTheUnderlyingStream() public {
        coin.mint(bot, 100e18);
        vm.startPrank(bot);
        coin.approve(address(module), 100e18);
        module.stake(100e18);
        vm.stopPrank();
        _deposit(alice, 300e18, 0); // the vault is 3/4 of the underlying stake
        usdg.mint(address(module), 1_000e6); // the coin's fee share arrives
        module.sync();
        vm.warp(block.timestamp + 1 days); // the underlying streams it over a day
        (, uint256 q) = vault.harvest();
        assertApproxEqAbs(q, 675e6, 2, "3/4 of 900 (the builder keeps 10%)");
        assertEq(vault.queued(1), q);
        assertEq(vault.funded(1), q);
    }

    function test_fundRejectsAnUnknownCurrency() public {
        vm.expectRevert("Timed: currency");
        vault.fund(2, 1);
    }

    function test_lockMustBeAStandardTerm() public {
        coin.mint(alice, 1e18);
        vm.startPrank(alice);
        coin.approve(address(vault), 1e18);
        vm.expectRevert("Timed: lock is 0, 30, 60 or 90 days");
        vault.deposit(1e18, 45);
        vm.stopPrank();
    }

    function test_idleStreamCarriesToTheNextEpoch() public {
        uint256 e1 = vault.nextEpochDay();
        _toDay(e1 - 1);
        _fund(700e6);
        _toDay(e1 + EPOCH() - 3); // four days stream with nobody earning, then alice deposits
        uint256 id = _deposit(alice, 100e18, 0);
        uint256 e2 = vault.nextEpochDay();
        _toDay(e2 + EPOCH());
        uint256 q = _claim(id);
        assertGt(q, 400e6 - 1, "the idle days were kept and streamed again");
        assertLe(q, 700e6);
    }

    function test_longQuietSpellNeedsAPoke() public {
        uint256 id = _deposit(alice, 100e18, 0);
        vm.warp(block.timestamp + 200 days);
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        vm.expectRevert("Timed: call poke first");
        vault.claim(ids);
        vault.poke(100);
        vault.claim(ids);
    }

    function EPOCH() internal pure returns (uint256) {
        return 7;
    }
}

/// Random deposits, unstakes, withdrawals, claims, harvests, funding and time, by three members and a direct staker.
contract TimedHandler is Test {
    TimedStakeVault vault;
    QStakeModule module;
    MockToken coin;
    MockToken usdg;
    address[3] members = [address(0xA11CE), address(0xB0B), address(0xCA7)];
    uint256[] public ids;
    uint256 public principalOut;

    constructor(TimedStakeVault v, QStakeModule m, MockToken c, MockToken u) {
        (vault, module, coin, usdg) = (v, m, c, u);
    }

    function _catchUp() internal {
        while (vault.lastDay() < block.timestamp / 1 days) vault.poke(120);
    }

    function deposit(uint256 who, uint256 amount, uint256 lock) external {
        _catchUp();
        address m = members[who % 3];
        amount = bound(amount, 1e18, 1e24);
        uint16[4] memory locks = [uint16(0), 30, 60, 90];
        coin.mint(m, amount);
        vm.startPrank(m);
        coin.approve(address(vault), amount);
        ids.push(vault.deposit(amount, locks[lock % 4]));
        vm.stopPrank();
    }

    function request(uint256 pick) external {
        if (ids.length == 0) return;
        _catchUp();
        uint256 id = ids[pick % ids.length];
        TimedStakeVault.Position memory p = vault.position(id);
        if (p.requestedAt != 0 || block.timestamp < p.lockEnd) return;
        vm.prank(p.owner);
        vault.requestUnstake(id);
    }

    function withdraw(uint256 pick) external {
        if (ids.length == 0) return;
        _catchUp();
        uint256 id = ids[pick % ids.length];
        TimedStakeVault.Position memory p = vault.position(id);
        if (p.requestedAt == 0 || p.withdrawn || block.timestamp < p.requestedAt + 7 days) return;
        uint256 b = coin.balanceOf(p.owner);
        uint256 owedCoin = vault.owed(id, 0);
        vm.prank(p.owner);
        vault.withdraw(id);
        assertEq(coin.balanceOf(p.owner) - b, p.amount + owedCoin, "exact principal (plus any coin rewards)");
        principalOut += p.amount;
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

    function underlyingIncome(uint256 amount) external {
        amount = bound(amount, 1, 1e12);
        usdg.mint(address(module), amount);
        module.sync();
    }

    function harvest() external {
        _catchUp();
        vault.harvest();
    }

    function warp(uint256 secs) external {
        vm.warp(block.timestamp + bound(secs, 1, 10 days));
        _catchUp();
        vault.poke(1); // brings lastUpdate to now
    }

    function count() external view returns (uint256) {
        return ids.length;
    }
}

contract TimedStakeVaultInvariants is StdInvariant, TimedBase {
    TimedHandler h;

    function setUp() public {
        _setUpVault();
        coin.mint(bot, 50e18); // a direct staker in the underlying vault, outside the rules
        vm.startPrank(bot);
        coin.approve(address(module), 50e18);
        module.stake(50e18);
        vm.stopPrank();
        h = new TimedHandler(vault, module, coin, usdg);
        targetContract(address(h));
    }

    /// Never pays out more than it received, per currency.
    function invariant_conservation() public view {
        assertLe(vault.paid(0), vault.funded(0));
        assertLe(vault.paid(1), vault.funded(1));
    }

    /// The vault's stake in the underlying is exactly its members' principal not yet withdrawn.
    function invariant_principal() public view {
        assertEq(module.staked(address(vault)), vault.totalPrincipal());
    }

    /// Everything members can claim is held, in each currency.
    function invariant_solvent() public view {
        uint256 c;
        uint256 q;
        for (uint256 i; i < h.count(); ++i) {
            (uint256 ec, uint256 eq) = vault.earned(h.ids(i));
            c += ec;
            q += eq;
        }
        assertLe(q, usdg.balanceOf(address(vault)), "quote owed <= held");
        assertLe(c, coin.balanceOf(address(vault)), "coin owed <= held (principal is never held here)");
        assertEq(usdg.balanceOf(address(vault)), vault.funded(1) - vault.paid(1), "every quote unit is funded and unpaid");
    }

    /// The scheduled weight on the grid equals the sum of every position's weight right now.
    function invariant_weightMatchesPositions() public view {
        if (vault.lastDay() != vault.lastUpdate() / 1 days) return;
        uint256 w;
        for (uint256 i; i < h.count(); ++i) w += vault.weightAt(h.ids(i), vault.lastUpdate());
        assertEq(vault.totalWeight(), w);
    }
}
