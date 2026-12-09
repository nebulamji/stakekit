// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";

interface IERC20L {
    function balanceOf(address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
}

interface ISplitterL {
    function harvest() external;
    function received(address) external view returns (uint256);
    function toHolders(address) external view returns (uint256);
    function payee() external view returns (address);
    function HOLDER_BPS() external view returns (uint16);
    function vault() external view returns (address);
    function pending() external view returns (uint256, uint256, uint256, uint256);
}

interface IVaultL {
    function stake(uint256) external;
    function unstake(uint256) external;
    function claim() external returns (uint256, uint256);
    function exit() external;
    function sync() external;
    function staked(address) external view returns (uint256);
    function totalStaked() external view returns (uint256);
    function earned(address) external view returns (uint256, uint256);
    function income(uint256) external view returns (uint256);
    function builderOwed(uint256) external view returns (uint256);
    function builderPaid(uint256) external view returns (uint256);
    function builderBps() external view returns (uint16);
    function stream(uint256) external view returns (uint256 rate, uint64 finish, uint256 booked, uint256 idle);
}

/// The live $JAZZ route on Robinhood Chain, forked at the current block: the splitter $JAZZ's Pons creator fees point at,
/// and its QStakeModule vault. Read and simulated only; nothing is broadcast. Covers what the release handoff asks of the
/// deployed contracts: the 80/20 split and the 10% vault fee as configured, an existing staker's claim and exit, an
/// empty vault rolling income forward to the next staker, two stakers over time, no income, and the retired timed
/// wrapper never holding a stake.
/// Run: forge test --match-contract JazzLiveFork --fork-url https://rpc.mainnet.chain.robinhood.com -vv
contract JazzLiveFork is Test {
    address constant JAZZ = 0x1f243c6638a6BEcd787f326b240227687A3835Bc;
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    ISplitterL constant SPLITTER = ISplitterL(0x6cF1456958a7853b4E9114e08b723745fCD857A2);
    IVaultL constant VAULT = IVaultL(0x0E96f2514d87B7B48BE2E4ae506A9dc274B5183d);
    address constant CITY = 0x0C0B48Beba6c89CE591b0092B1F5EA83481D2906;
    address constant TIMED = 0x280Eef094c68f6d6c33100f7890a25BFFd89f0fB;
    address constant STAKER = 0xe8A07Ea7886CE0BE3DffF00B8fc518ae62FD1659; // the vault's only staker at the audit block

    address a = makeAddr("lateA");
    address b = makeAddr("lateB");

    function setUp() public {
        if (block.chainid != 4663) vm.skip(true);
    }

    function _usdg(address w) internal view returns (uint256) {
        return IERC20L(USDG).balanceOf(w);
    }

    function _stake(address who, uint256 amount) internal {
        deal(JAZZ, who, amount);
        vm.startPrank(who);
        IERC20L(JAZZ).approve(address(VAULT), amount);
        VAULT.stake(amount);
        vm.stopPrank();
    }

    address constant PAYEE_SPLIT = 0x9aD0d5F3aFc1920e0A702079B9c1E6920Ab648A8; // JazzPayeeSplit: 2906's part since the 73/20/7 switch

    function test_live_configuration() public view {
        assertEq(SPLITTER.vault(), address(VAULT));
        assertEq(SPLITTER.HOLDER_BPS(), 2000);
        assertEq(VAULT.builderBps(), 1000);
        assertTrue(SPLITTER.payee() == CITY || SPLITTER.payee() == PAYEE_SPLIT);
        assertEq(VAULT.staked(TIMED), 0, "the retired timed wrapper holds no stake");
    }

    /// A harvest splits what is new 20/80 in one transaction, and the vault books 90% of its part for stakers.
    function test_live_harvestSplitsExactly() public {
        uint256 r0 = SPLITTER.received(USDG);
        uint256 h0 = SPLITTER.toHolders(USDG);
        address payee = SPLITTER.payee(); // 2906, then JazzPayeeSplit once the 73/20/7 switch is signed
        uint256 payee0 = _usdg(payee);
        uint256 inc0 = VAULT.income(1);
        uint256 bo0 = VAULT.builderOwed(1) + VAULT.builderPaid(1);
        (,, uint256 waiting,) = SPLITTER.pending();
        vm.prank(makeAddr("anyone"));
        SPLITTER.harvest();
        uint256 gross = SPLITTER.received(USDG) - r0;
        uint256 holders = SPLITTER.toHolders(USDG) - h0;
        assertEq(gross, waiting, "harvest takes exactly what Pons credited");
        assertEq(holders, gross * 2000 / 10_000);
        assertEq(_usdg(payee) - payee0, gross - holders, "the payee gets the rest in the same transaction");
        uint256 vIn = VAULT.income(1) - inc0;
        uint256 cut = VAULT.builderOwed(1) + VAULT.builderPaid(1) - bo0;
        assertEq(vIn, holders);
        assertEq(cut, vIn * 1000 / 10_000, "10% builder share");
    }

    /// The existing staker can always claim and exit; exit returns the whole principal.
    function test_live_existingStakerClaimsAndExits() public {
        uint256 s = VAULT.staked(STAKER);
        vm.assume(s != 0);
        uint256 jazz0 = IERC20L(JAZZ).balanceOf(STAKER);
        uint256 usdg0 = _usdg(STAKER);
        (, uint256 owed) = VAULT.earned(STAKER);
        vm.prank(STAKER);
        VAULT.exit();
        assertEq(VAULT.staked(STAKER), 0);
        assertEq(IERC20L(JAZZ).balanceOf(STAKER) - jazz0, s, "principal back in full");
        assertGe(_usdg(STAKER) - usdg0, owed, "at least what was earned before the exit");
    }

    /// With nobody staked, income is not lost: it waits (idle) and streams to whoever stakes next.
    function test_live_emptyVaultRollsForward() public {
        uint256 s = VAULT.staked(STAKER);
        if (s != 0) {
            vm.prank(STAKER);
            VAULT.exit();
        }
        // Live state moves: once other wallets stake, exiting STAKER no longer empties the vault. Finding and exiting them all
        // means replaying the vault's Staked logs (the node keeps them, 10M blocks / 10K results a query), too slow and
        // flaky for a CI fork test. The rollover itself is proven without live state in
        // TimedStakeVault.t.sol (test_idleStreamCarriesToTheNextEpoch); here it is checked only while the vault can empty.
        if (VAULT.totalStaked() != 0) {
            emit log_named_uint("other wallets staked (18dp); the live empty-vault case is skipped", VAULT.totalStaked());
            vm.skip(true);
        }
        vm.warp(block.timestamp + 2 days); // the current stream ends with nobody staked
        vm.prank(makeAddr("anyone"));
        SPLITTER.harvest();
        VAULT.sync();
        (,,, uint256 idle) = VAULT.stream(1);
        (,, uint256 booked,) = VAULT.stream(1);
        assertGt(booked + idle, 0, "income is held for the next staker");
        _stake(a, 1_000e18);
        vm.warp(block.timestamp + 1 days + 1);
        (, uint256 got) = VAULT.earned(a);
        assertGt(got, 0, "the next staker receives what streamed while the vault was empty");
        uint256 before = _usdg(a);
        vm.prank(a);
        VAULT.claim();
        assertEq(_usdg(a) - before, got);
    }

    /// Two stakers over time: the one staked longer earns more for the same stake; neither earns from before it staked.
    function test_live_twoStakersOverTime() public {
        _stake(a, 10_000e18);
        vm.warp(block.timestamp + 6 hours);
        _stake(b, 10_000e18);
        (, uint256 bAtEntry) = VAULT.earned(b);
        assertEq(bAtEntry, 0, "no claim on anything before it staked");
        vm.warp(block.timestamp + 6 hours);
        (, uint256 ea) = VAULT.earned(a);
        (, uint256 eb) = VAULT.earned(b);
        assertGt(ea, eb);
        vm.prank(a);
        VAULT.exit();
        assertEq(IERC20L(JAZZ).balanceOf(a), 10_000e18);
    }

    /// No new income: a harvest with nothing credited changes nothing, and nobody's balance is touched.
    function test_live_noIncomeHarvestIsANoop() public {
        vm.prank(makeAddr("anyone"));
        SPLITTER.harvest(); // takes whatever is waiting now
        uint256 r = SPLITTER.received(USDG);
        uint256 city = _usdg(CITY);
        uint256 inc = VAULT.income(1);
        vm.prank(makeAddr("anyone"));
        SPLITTER.harvest();
        assertEq(SPLITTER.received(USDG), r);
        assertEq(_usdg(CITY), city);
        assertEq(VAULT.income(1), inc);
    }
}
