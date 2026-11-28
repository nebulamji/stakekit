// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {stdStorage, StdStorage} from "forge-std/StdStorage.sol";
import {JazzRevenueRouter, IFeeFlowR, IPonsEscrowR} from "../src/JazzRevenueRouter.sol";
import {StakeSplitterV2} from "../src/StakeSplitterV2.sol";

interface IFeeFlowRT {
    function getPrice() external view returns (uint256);
    function getSlot0() external view returns (uint16 epochId, uint256 initPrice, uint256 startTime);
    function buy(address[] calldata assets, address assetsReceiver, uint16 epochId, uint256 deadline, uint256 maxPayment)
        external
        returns (uint256 paid);
    function totalBurned() external view returns (uint256);
}

interface IPonsAdminR {
    function setCreatorFeeRecipient(address token, address recipient) external;
    function executeCreatorFeeRecipientChange(address token) external;
    function getLaunchedToken(address token)
        external
        view
        returns (address, address, address, address, address, uint256, uint256, uint256, uint256, uint256, uint256, uint256, uint256, uint256, uint256);
}

interface IERC20RT {
    function balanceOf(address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
    function transfer(address, uint256) external returns (bool);
}

/// @notice Flywheel v2 at KB's 20% (11-28): JazzRevenueRouter with the previously committed legs, on Robinhood Chain
/// mainnet state with the LIVE JazzFeeFlow (whose auction sits at the floor today), the real City Jobs Pool, Season Pool,
/// gas forwarder and Pons escrow. Nothing here touches mainnet; the bidder is a test address (our wallets never buy $JAZZ).
/// Run: forge test --match-contract JazzRevenueRouterFork --fork-url https://rpc.mainnet.chain.robinhood.com -vv
contract JazzRevenueRouterFork is Test {
    using stdStorage for StdStorage;

    address constant FEE_FLOW = 0x338363c90595b8a35539c5F232108Cb4090f0d8e;
    address constant CITY = 0x0C0B48Beba6c89CE591b0092B1F5EA83481D2906;
    address constant JOBS_POOL = 0xC13D826A266C798062fBdF9376761FbEA42C3ad0;
    address constant SEASON_POOL = 0x9b35A148B9441Bd54c986c4B9e16ddA1715C2933;
    address constant GAS = 0xf1c125d79CC03140659AB1b91cF40738C8ba8158; // JazzGasForwarder
    address constant ESCROW = 0xd3AFEB2a57f70eF218Aa82451c51B2fb0416Ac9e; // Pons creator-fee escrow
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address constant JAZZ = 0x1f243c6638a6BEcd787f326b240227687A3835Bc;
    address constant FACTORY = 0x7eD598BcEf8bd9Edd8C97A195C6d13f40801EC7e; // PonsV2LaunchFactory
    address constant PONS_OWNER = 0x263ed295dAFaE1d9AAdD6E56c4B6F9f38eE019Dd; // its owner (timelocked recipient changes)
    address constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73; // the live splitter 0x6cF1…57A2's weth()
    uint256 constant SEED = 0.2e6;
    uint256 constant RELEASE = 1000; // one tranche per FeeFlow epoch: 10% of the held basket share
    uint256 constant MAX_TRANCHE = 25e6; // 25 USDG at most per tranche

    /// floorTarget(held), as the router computes it: 10% of the held share, at least the seed, at most MAX_TRANCHE.
    function _ft(uint256 h) internal pure returns (uint256 t) {
        t = h * RELEASE / 10_000;
        if (t < SEED) t = SEED;
        if (t > MAX_TRANCHE) t = MAX_TRANCHE;
    }
    // Cat compute (laptop 11-28 04:0xZ): house v2, which pays the house Cats' Orbio/Texel/BrainChain costs. USDG/ETH only.
    address constant compute = 0xFf122DFEC6029510aA36996ec6f5A67c84d75bDB;
    address bidder = makeAddr("outsideBidder");
    address forwarder = makeAddr("feeArrival");

    function setUp() public {
        if (block.chainid != 4663) return;
        // The state these tests assume, set explicitly (Codex 11-28; the official RPC can't pin an old block): the
        // auction past its epoch, so at the floor, and FeeFlow holding no USDG.
        vm.warp(vm.getBlockTimestamp() + 1 days + 1);
        deal(USDG, FEE_FLOW, 0);
        deal(JAZZ, FEE_FLOW, 0); // exact burn deltas: burnHeld burns whatever $JAZZ FeeFlow already holds (Codex 11-28)
        deal(USDG, forwarder, 100_000e6);
        deal(JAZZ, forwarder, 100_000_000e18);
        deal(JAZZ, bidder, 100_000_000e18);
        vm.prank(bidder);
        IERC20RT(JAZZ).approve(FEE_FLOW, type(uint256).max);
    }

    function _leg(address to, uint16 bps, JazzRevenueRouter.Kind k) internal pure returns (JazzRevenueRouter.Leg memory) {
        return JazzRevenueRouter.Leg(to, bps, k);
    }

    /// Config A, THE DEPLOY CONFIG (laptop 11-28: Pons points only the 20% leg at the router; 2906's 80% and the splitter
    /// stay as they are): its legs are 100% of what arrives (= 6/5/5/2/2 of gross).
    function _routerA() internal returns (JazzRevenueRouter) {
        JazzRevenueRouter.Leg[] memory l = new JazzRevenueRouter.Leg[](5);
        l[0] = _leg(JOBS_POOL, 3000, JazzRevenueRouter.Kind.PLAIN);
        l[1] = _leg(FEE_FLOW, 2500, JazzRevenueRouter.Kind.BURN);
        l[2] = _leg(SEASON_POOL, 2500, JazzRevenueRouter.Kind.PLAIN);
        l[3] = _leg(GAS, 1000, JazzRevenueRouter.Kind.NO_JAZZ);
        l[4] = _leg(compute, 1000, JazzRevenueRouter.Kind.NO_JAZZ);
        return new JazzRevenueRouter(l, IFeeFlowR(FEE_FLOW), JAZZ, USDG, SEED, RELEASE, MAX_TRANCHE, IPonsEscrowR(address(0)));
    }

    /// Config B (an alternative, not the deploy config): the whole fee recipient, 2906's 80% plus the flywheel legs summing
    /// to 20%, harvesting from Pons's escrow.
    function _routerB() internal returns (JazzRevenueRouter) {
        JazzRevenueRouter.Leg[] memory l = new JazzRevenueRouter.Leg[](6);
        l[0] = _leg(CITY, 8000, JazzRevenueRouter.Kind.PLAIN);
        l[1] = _leg(JOBS_POOL, 600, JazzRevenueRouter.Kind.PLAIN);
        l[2] = _leg(FEE_FLOW, 500, JazzRevenueRouter.Kind.BURN);
        l[3] = _leg(SEASON_POOL, 500, JazzRevenueRouter.Kind.PLAIN);
        l[4] = _leg(GAS, 200, JazzRevenueRouter.Kind.NO_JAZZ);
        l[5] = _leg(compute, 200, JazzRevenueRouter.Kind.NO_JAZZ);
        return new JazzRevenueRouter(l, IFeeFlowR(FEE_FLOW), JAZZ, USDG, SEED, RELEASE, MAX_TRANCHE, IPonsEscrowR(ESCROW));
    }

    function _bal(address t, address who) internal view returns (uint256) {
        return IERC20RT(t).balanceOf(who);
    }

    function _bid() internal returns (uint256 paid) {
        (uint16 e,,) = IFeeFlowRT(FEE_FLOW).getSlot0();
        address[] memory a = new address[](1);
        a[0] = USDG;
        vm.prank(bidder);
        paid = IFeeFlowRT(FEE_FLOW).buy(a, bidder, e, vm.getBlockTimestamp() + 60, type(uint256).max);
    }

    function test_A_usdg_exactShares_seedGuard_noDustLost() public {
        if (block.chainid != 4663) return;
        JazzRevenueRouter r = _routerA();
        assertTrue(r.atFloor(), "the auction sits at the floor (set up)");
        uint256[4] memory b0 = [_bal(USDG, JOBS_POOL), _bal(USDG, SEASON_POOL), _bal(USDG, GAS), _bal(USDG, compute)];
        vm.prank(forwarder);
        IERC20RT(USDG).transfer(address(r), 1_000_000_001); // 1,000.000001 USDG: rounding dust on purpose
        r.flush(USDG);
        assertEq(_bal(USDG, JOBS_POOL) - b0[0], 300_000_000 + 1, "jobs 30% (+ dust to leg 0)");
        assertEq(_bal(USDG, SEASON_POOL) - b0[1], 250_000_000, "season 25%");
        assertEq(_bal(USDG, GAS) - b0[2], 100_000_000, "gas 10%");
        assertEq(_bal(USDG, compute) - b0[3], 100_000_000, "compute 10%");
        assertEq(r.heldForBasket(USDG), 250_000_000 - _ft(250_000_000), "at the floor, only the restart basket goes (10% of the held share, capped)");
        assertEq(r.paid(USDG, 1), _ft(250_000_000));
        assertEq(300_000_001 + 250_000_000 + 100_000_000 + 100_000_000 + _ft(250_000_000) + r.heldForBasket(USDG), 1_000_000_001, "nothing lost");
        // a bidder takes the seed; the auction restarts; one tranche of the held share goes to the basket
        _bid();
        assertFalse(r.atFloor());
        r.flush(USDG);
        uint256 held = 250_000_000 - _ft(250_000_000);
        assertEq(r.heldForBasket(USDG), held - held * RELEASE / 10_000, "one tranche per auction");
    }

    /// Codex 11-28 (P1 x2, P2): one tranche per FeeFlow epoch. Days at the floor release nothing; the restart after a
    /// long stall releases ONE tranche, not the backlog; more flushes in the same epoch release nothing; when nobody
    /// buys, the unsold tranche is the most that reaches the floor, and nothing more goes until a bidder buys.
    function test_A_oneTranchePerAuction_stall_flushCount_floor() public {
        if (block.chainid != 4663) return;
        JazzRevenueRouter r = _routerA();
        vm.prank(forwarder);
        IERC20RT(USDG).transfer(address(r), 1_000e6); // a 250 USDG basket share
        r.flush(USDG);
        uint256 held = r.heldForBasket(USDG);
        assertEq(held, 250e6 - _ft(250e6), "at the floor only the restart basket went");
        vm.warp(vm.getBlockTimestamp() + 10 days);
        r.flush(USDG);
        assertEq(r.heldForBasket(USDG), held, "ten days at the floor release nothing");
        _bid(); // a bidder takes the seed: a new, live epoch
        assertFalse(r.atFloor());
        r.flush(USDG);
        uint256 tranche = held * RELEASE / 10_000;
        assertEq(r.heldForBasket(USDG), held - tranche, "the restart after a long stall releases one tranche, not the backlog");
        assertEq(_bal(USDG, FEE_FLOW), tranche);
        vm.warp(vm.getBlockTimestamp() + 6 hours);
        r.flush(USDG);
        vm.warp(vm.getBlockTimestamp() + 6 hours);
        r.flush(USDG);
        assertEq(r.heldForBasket(USDG), held - tranche, "more flushes in the same epoch release nothing");
        vm.warp(vm.getBlockTimestamp() + 1 days); // nobody bought: the price reaches the floor
        assertTrue(r.atFloor());
        r.flush(USDG);
        assertEq(r.heldForBasket(USDG), held - tranche, "at the floor with an unsold tranche >= seed: nothing more goes");
        assertEq(_bal(USDG, FEE_FLOW), tranche, "the most that can clear at the floor is one tranche");
        _bid(); // the next bidder takes it; the next live epoch gets the next tranche
        r.flush(USDG);
        uint256 rest = held - tranche;
        assertEq(r.heldForBasket(USDG), rest - rest * RELEASE / 10_000, "the next tranche, one per epoch");
    }

    function _bidOnly(address asset) internal {
        (uint16 e,,) = IFeeFlowRT(FEE_FLOW).getSlot0();
        address[] memory a = new address[](1);
        a[0] = asset;
        vm.prank(bidder);
        IFeeFlowRT(FEE_FLOW).buy(a, bidder, e, vm.getBlockTimestamp() + 60, type(uint256).max);
    }

    /// Codex 11-28 (round 2, P1): a buyer who takes only ETH still starts a new epoch, but the USDG tranche is still in
    /// FeeFlow, so no second USDG tranche goes in on top of it; once a buyer takes the USDG, the next one goes.
    function test_A_partialPurchase_neverStacksTranches() public {
        if (block.chainid != 4663) return;
        JazzRevenueRouter r = _routerA();
        vm.prank(forwarder);
        IERC20RT(USDG).transfer(address(r), 1_000e6);
        r.flush(USDG); // at the floor: the seed
        _bid(); // live
        r.flush(USDG);
        uint256 held = 250e6 - _ft(250e6);
        uint256 tranche = held * RELEASE / 10_000;
        assertEq(_bal(USDG, FEE_FLOW), tranche, "one tranche in the basket");
        _bidOnly(address(0)); // a buyer takes only ETH (none there): a new epoch, the USDG tranche stays
        r.flush(USDG);
        assertEq(r.heldForBasket(USDG), held - tranche, "no second tranche while the first is still in FeeFlow");
        assertEq(_bal(USDG, FEE_FLOW), tranche);
        // a large new inflow must not make the unsold tranche count as dust (Codex 11-28, round 3)
        vm.prank(forwarder);
        IERC20RT(USDG).transfer(address(r), 50_000e6);
        r.flush(USDG);
        assertEq(_bal(USDG, FEE_FLOW), tranche, "still one tranche: the tolerance doesn't grow with the backlog");
        uint256 held2 = r.heldForBasket(USDG);
        _bid(); // a buyer takes the USDG
        r.flush(USDG);
        assertEq(r.heldForBasket(USDG), held2 - MAX_TRANCHE, "then the next tranche, capped at MAX_TRANCHE");
    }

    /// Codex 11-28 (round 4, P1): a large backlog never makes a large tranche (absolute cap), and nothing is released in
    /// the second half of an epoch, when it could reach the floor before anyone bids.
    function test_A_trancheCap_andFirstHalfOnly() public {
        if (block.chainid != 4663) return;
        JazzRevenueRouter r = _routerA();
        vm.prank(forwarder);
        IERC20RT(USDG).transfer(address(r), 20_000e6); // a 5,000 USDG basket share after a long stall
        r.flush(USDG); // at the floor: the seed only
        _bid();
        vm.warp(vm.getBlockTimestamp() + 12 hours + 1); // past the epoch's first half
        r.flush(USDG);
        assertEq(r.heldForBasket(USDG), 5_000e6 - MAX_TRANCHE, "nothing in the second half of an epoch (the floor basket was capped too)");
        _bidOnly(address(0)); // a new epoch (nothing of ours in FeeFlow to block it)
        r.flush(USDG);
        assertEq(_bal(USDG, FEE_FLOW), MAX_TRANCHE, "10% of 4,999.8 would be 499.98: the cap holds it at 25");
        assertEq(r.heldForBasket(USDG), 5_000e6 - 2 * MAX_TRANCHE);
    }

    /// Codex 11-28 (round 4, P2): an unsold tranche smaller than the seed still blocks the next one when a buyer takes
    /// only another asset (the router tracks its own deposit, not a size threshold).
    function test_A_belowSeedTranche_partialPurchase_neverStacks() public {
        if (block.chainid != 4663) return;
        JazzRevenueRouter r = _routerA();
        vm.prank(forwarder);
        IERC20RT(USDG).transfer(address(r), 1e6); // a 0.25 USDG basket share
        r.flush(USDG); // the 0.20 seed
        _bid();
        r.flush(USDG);
        uint256 tranche = (0.25e6 - SEED) * RELEASE / 10_000; // 0.005 USDG, below the seed
        assertEq(_bal(USDG, FEE_FLOW), tranche);
        _bidOnly(address(0)); // a new epoch; the small USDG tranche is still there
        r.flush(USDG);
        assertEq(_bal(USDG, FEE_FLOW), tranche, "no second tranche on top of a small unsold one");
    }

    /// Codex 11-28 (round 5, P1): only USDG is ever auctioned (and $JAZZ burned), so the one-tranche bound holds for the
    /// whole basket. ETH's burn share goes to leg 0 and nothing is held for an ETH auction.
    function test_A_eth_neverAuctioned_burnShareToLeg0() public {
        if (block.chainid != 4663) return;
        JazzRevenueRouter r = _routerA();
        uint256 ff0 = FEE_FLOW.balance;
        uint256[4] memory b0 = [JOBS_POOL.balance, SEASON_POOL.balance, GAS.balance, compute.balance];
        vm.deal(address(this), 1 ether);
        (bool ok,) = address(r).call{value: 1 ether}("");
        assertTrue(ok);
        _bid(); // a live auction: still nothing in ETH goes to FeeFlow
        r.flush(address(0));
        assertEq(FEE_FLOW.balance, ff0, "no ETH ever enters the auction");
        assertEq(r.heldForBasket(address(0)), 0, "and none is held for it");
        assertEq(JOBS_POOL.balance - b0[0], 0.55 ether, "leg 0: its 30% + the burn leg's 25%");
        assertEq(SEASON_POOL.balance - b0[1], 0.25 ether);
        assertEq(GAS.balance - b0[2], 0.1 ether);
        assertEq(compute.balance - b0[3], 0.1 ether);
    }

    /// Codex 11-28 (P2): when FeeFlow already holds part of the floor basket, the top-up brings it to floorTarget, never
    /// past it.
    function test_A_floorTopUp_neverPastTheTarget() public {
        if (block.chainid != 4663) return;
        JazzRevenueRouter r = _routerA();
        deal(USDG, FEE_FLOW, SEED / 2);
        vm.prank(forwarder);
        IERC20RT(USDG).transfer(address(r), 1_000e6);
        r.flush(USDG);
        assertEq(_bal(USDG, FEE_FLOW), _ft(250e6), "topped up to the floor target");
        assertEq(r.heldForBasket(USDG), 250e6 - (_ft(250e6) - SEED / 2), "the rest is held");
        vm.prank(forwarder);
        IERC20RT(USDG).transfer(address(r), 1_000e6);
        r.flush(USDG);
        assertEq(_bal(USDG, FEE_FLOW), MAX_TRANCHE, "never past the target (the cap)");
    }

    /// laptop 11-28 (the pricing call): at the floor the restart basket grows with the backlog, from the seed up to
    /// MAX_TRANCHE, so the auction restarts at a basket a bidder will take; never more than one capped tranche.
    function test_A_floorBasket_growsWithBacklog_toTheCap() public {
        if (block.chainid != 4663) return;
        JazzRevenueRouter r = _routerA();
        vm.prank(forwarder);
        IERC20RT(USDG).transfer(address(r), 1e6); // a 0.25 USDG basket share
        r.flush(USDG);
        assertEq(_bal(USDG, FEE_FLOW), SEED, "a small backlog: the seed");
        vm.prank(forwarder);
        IERC20RT(USDG).transfer(address(r), 100e6); // +25 USDG
        r.flush(USDG);
        assertGt(_bal(USDG, FEE_FLOW), SEED, "the basket grew with the backlog");
        assertEq(_bal(USDG, FEE_FLOW), (25.05e6) * RELEASE / 10_000, "10% of the 25.05 USDG held before the top-up");
        vm.prank(forwarder);
        IERC20RT(USDG).transfer(address(r), 10_000e6); // a large backlog
        r.flush(USDG);
        assertEq(_bal(USDG, FEE_FLOW), MAX_TRANCHE, "capped at one tranche");
    }

    function test_A_jazz_basketGasComputeShares_areBurned() public {
        if (block.chainid != 4663) return;
        JazzRevenueRouter r = _routerA();
        uint256 burned0 = IFeeFlowRT(FEE_FLOW).totalBurned();
        uint256 jobs0 = _bal(JAZZ, JOBS_POOL);
        uint256 season0 = _bal(JAZZ, SEASON_POOL);
        uint256 gas0 = _bal(JAZZ, GAS);
        uint256 comp0 = _bal(JAZZ, compute);
        vm.prank(forwarder);
        IERC20RT(JAZZ).transfer(address(r), 1_000_000e18);
        r.flush(JAZZ);
        assertEq(_bal(JAZZ, JOBS_POOL) - jobs0, 300_000e18, "jobs get their $JAZZ share");
        assertEq(_bal(JAZZ, SEASON_POOL) - season0, 250_000e18, "season too");
        assertEq(_bal(JAZZ, GAS), gas0, "gas never takes $JAZZ");
        assertEq(_bal(JAZZ, compute), comp0, "compute never takes $JAZZ");
        assertEq(IFeeFlowRT(FEE_FLOW).totalBurned() - burned0, 450_000e18, "basket 25% + gas 10% + compute 10% burned at once");
        assertEq(r.heldForBasket(JAZZ), 0);
    }

    /// Config A as deployed: Pons pays ONE recipient, so the router sits behind a new StakeSplitterV2 (the live splitter's
    /// code: 80% to 2906, HOLDER_BPS 2000 to the router as its "vault"), which claims from the real Pons escrow.
    function _splitterA(JazzRevenueRouter r) internal returns (StakeSplitterV2) {
        return new StakeSplitterV2(JAZZ, USDG, address(r), WETH, StakeSplitterV2.Adapter.PONS, ESCROW, 0, 0, 2000, CITY);
    }

    function test_A_behindStakeSplitterV2_80to2906_20toRouter_fromPonsEscrow() public {
        if (block.chainid != 4663) return;
        JazzRevenueRouter r = _routerA();
        StakeSplitterV2 s = _splitterA(r);
        // a creator-fee credit at the escrow for the new splitter (written into fork state, as a Pons sweep would)
        stdstore.target(ESCROW).sig("balanceOfToken(address,address)").with_key(address(s)).with_key(USDG).checked_write(uint256(5_000e6));
        deal(USDG, ESCROW, _bal(USDG, ESCROW) + 5_000e6);
        uint256[5] memory b0 = [_bal(USDG, CITY), _bal(USDG, JOBS_POOL), _bal(USDG, SEASON_POOL), _bal(USDG, GAS), _bal(USDG, compute)];
        s.harvest(); // calls the router's no-op sync()
        assertEq(_bal(USDG, CITY) - b0[0], 4_000e6, "2906 keeps exactly 80%, paid by the splitter");
        assertEq(_bal(USDG, address(r)), 1_000e6, "the router receives exactly 20%");
        r.harvest(); // escrow 0: flush only
        assertEq(_bal(USDG, JOBS_POOL) - b0[1], 300e6, "jobs 6% of gross");
        assertEq(_bal(USDG, SEASON_POOL) - b0[2], 250e6, "season 5%");
        assertEq(_bal(USDG, GAS) - b0[3], 100e6, "gas 2%");
        assertEq(_bal(USDG, compute) - b0[4], 100e6, "compute 2%");
        assertEq(r.paid(USDG, 1) + r.heldForBasket(USDG), 250e6, "burn basket 5% (seed now, rest held at the floor)");
        assertEq(_bal(USDG, CITY) - b0[0], 4_000e6, "nothing more to 2906 from the router");
        s.harvest(); // nothing new: no revert, nothing moves
        assertEq(_bal(USDG, address(s)), 0, "the splitter keeps nothing");
    }

    /// Config A end to end: Pons's owner moves $JAZZ's recipient to the new splitter (the live one can't call
    /// transferCreatorFeeRecipient), then a USDG and a $JAZZ credit at the real escrow go splitter -> 2906 / router -> legs.
    function test_A_e2e_ponsOwnerSwitch_usdgAndJazz_splitterThenRouter() public {
        if (block.chainid != 4663) return;
        JazzRevenueRouter r = _routerA();
        StakeSplitterV2 s = _splitterA(r);
        vm.prank(PONS_OWNER);
        IPonsAdminR(FACTORY).setCreatorFeeRecipient(JAZZ, address(s));
        vm.warp(vm.getBlockTimestamp() + 3 days + 1);
        IPonsAdminR(FACTORY).executeCreatorFeeRecipientChange(JAZZ);
        (,,, address rec,,,,,,,,,,,) = IPonsAdminR(FACTORY).getLaunchedToken(JAZZ);
        assertEq(rec, address(s), "Pons pays the new splitter");
        stdstore.target(ESCROW).sig("balanceOfToken(address,address)").with_key(address(s)).with_key(USDG).checked_write(uint256(5_000e6));
        stdstore.target(ESCROW).sig("balanceOfToken(address,address)").with_key(address(s)).with_key(JAZZ).checked_write(uint256(1_000_000e18));
        deal(USDG, ESCROW, _bal(USDG, ESCROW) + 5_000e6);
        deal(JAZZ, ESCROW, _bal(JAZZ, ESCROW) + 1_000_000e18);
        uint256[5] memory u0 = [_bal(USDG, CITY), _bal(USDG, JOBS_POOL), _bal(USDG, SEASON_POOL), _bal(USDG, GAS), _bal(USDG, compute)];
        uint256[5] memory j0 = [_bal(JAZZ, CITY), _bal(JAZZ, JOBS_POOL), _bal(JAZZ, SEASON_POOL), _bal(JAZZ, GAS), _bal(JAZZ, compute)];
        uint256 burned0 = IFeeFlowRT(FEE_FLOW).totalBurned();
        s.harvest();
        assertEq(_bal(USDG, CITY) - u0[0], 4_000e6, "2906: 80% of USDG");
        assertEq(_bal(JAZZ, CITY) - j0[0], 800_000e18, "2906: 80% of $JAZZ");
        assertEq(_bal(USDG, address(r)), 1_000e6, "router: 20% of USDG");
        assertEq(_bal(JAZZ, address(r)), 200_000e18, "router: 20% of $JAZZ");
        r.harvest();
        assertEq(_bal(USDG, JOBS_POOL) - u0[1], 300e6, "jobs 6% of gross USDG");
        assertEq(_bal(USDG, SEASON_POOL) - u0[2], 250e6, "season 5%");
        assertEq(_bal(USDG, GAS) - u0[3], 100e6, "gas 2%");
        assertEq(_bal(USDG, compute) - u0[4], 100e6, "compute 2%");
        assertEq(r.paid(USDG, 1) + r.heldForBasket(USDG), 250e6, "burn basket 5%");
        assertEq(_bal(JAZZ, JOBS_POOL) - j0[1], 60_000e18, "jobs: 30% of the router's $JAZZ");
        assertEq(_bal(JAZZ, SEASON_POOL) - j0[2], 50_000e18, "season: 25%");
        assertEq(_bal(JAZZ, GAS), j0[3], "gas never takes $JAZZ");
        assertEq(_bal(JAZZ, compute), j0[4], "compute never takes $JAZZ");
        assertEq(IFeeFlowRT(FEE_FLOW).totalBurned() - burned0, 90_000e18, "basket 25% + gas 10% + compute 10% of the $JAZZ burned");
        assertEq(_bal(JAZZ, address(r)), 0, "the router keeps no $JAZZ");
        assertEq(_bal(USDG, CITY) - u0[0], 4_000e6, "nothing more to 2906 from the router");
        s.harvest();
        assertEq(_bal(USDG, address(s)) + _bal(JAZZ, address(s)), 0, "the splitter keeps nothing");
    }

    /// Config B: the flywheel legs are exactly 20% of gross; 2906 keeps exactly 80%; harvest claims from the real escrow.
    function test_B_fullRecipient_twentyPercentSum_harvestFromPonsEscrow() public {
        if (block.chainid != 4663) return;
        JazzRevenueRouter r = _routerB();
        // a creator-fee credit at the escrow for the router (written into fork state, as a Pons sweep would)
        stdstore.target(ESCROW).sig("balanceOfToken(address,address)").with_key(address(r)).with_key(USDG).checked_write(uint256(5_000e6));
        deal(USDG, ESCROW, _bal(USDG, ESCROW) + 5_000e6);
        uint256[5] memory b0 = [_bal(USDG, CITY), _bal(USDG, JOBS_POOL), _bal(USDG, SEASON_POOL), _bal(USDG, GAS), _bal(USDG, compute)];
        r.harvest();
        uint256 city = _bal(USDG, CITY) - b0[0];
        uint256 flywheel = (_bal(USDG, JOBS_POOL) - b0[1]) + (_bal(USDG, SEASON_POOL) - b0[2]) + (_bal(USDG, GAS) - b0[3])
            + (_bal(USDG, compute) - b0[4]) + r.paid(USDG, 2) + r.heldForBasket(USDG);
        assertEq(city, 4_000e6, "2906 keeps exactly 80%");
        assertEq(flywheel, 1_000e6, "the five flywheel legs sum to exactly 20% of gross");
        assertEq(_bal(USDG, JOBS_POOL) - b0[1], 300e6, "jobs 6%");
        assertEq(_bal(USDG, SEASON_POOL) - b0[2], 250e6, "season 5%");
        assertEq(_bal(USDG, GAS) - b0[3], 100e6, "gas 2%");
        assertEq(_bal(USDG, compute) - b0[4], 100e6, "compute 2%");
        assertEq(r.paid(USDG, 2) + r.heldForBasket(USDG), 250e6, "burn basket 5% (seed now, rest held at the floor)");
    }

    function test_construction_refusesAnyOtherShape() public {
        if (block.chainid != 4663) return;
        JazzRevenueRouter.Leg[] memory l = new JazzRevenueRouter.Leg[](2);
        l[0] = _leg(CITY, 5000, JazzRevenueRouter.Kind.PLAIN);
        l[1] = _leg(FEE_FLOW, 4999, JazzRevenueRouter.Kind.BURN);
        vm.expectRevert(abi.encodeWithSelector(JazzRevenueRouter.RouterRefused.selector, uint8(1)));
        new JazzRevenueRouter(l, IFeeFlowR(FEE_FLOW), JAZZ, USDG, SEED, RELEASE, MAX_TRANCHE, IPonsEscrowR(address(0))); // sums to 9,999
        l[1] = _leg(CITY, 5000, JazzRevenueRouter.Kind.BURN);
        vm.expectRevert(abi.encodeWithSelector(JazzRevenueRouter.RouterRefused.selector, uint8(1)));
        new JazzRevenueRouter(l, IFeeFlowR(FEE_FLOW), JAZZ, USDG, SEED, RELEASE, MAX_TRANCHE, IPonsEscrowR(address(0))); // burn leg isn't FeeFlow
        l[1] = _leg(JOBS_POOL, 5000, JazzRevenueRouter.Kind.PLAIN);
        vm.expectRevert(abi.encodeWithSelector(JazzRevenueRouter.RouterRefused.selector, uint8(1)));
        new JazzRevenueRouter(l, IFeeFlowR(FEE_FLOW), JAZZ, USDG, SEED, RELEASE, MAX_TRANCHE, IPonsEscrowR(address(0))); // no burn leg
        l[1] = _leg(FEE_FLOW, 5000, JazzRevenueRouter.Kind.BURN);
        vm.expectRevert(abi.encodeWithSelector(JazzRevenueRouter.RouterRefused.selector, uint8(1)));
        new JazzRevenueRouter(l, IFeeFlowR(FEE_FLOW), JAZZ, USDG, SEED, 10_001, MAX_TRANCHE, IPonsEscrowR(address(0))); // tranche > 100%
        vm.expectRevert(abi.encodeWithSelector(JazzRevenueRouter.RouterRefused.selector, uint8(1)));
        new JazzRevenueRouter(l, IFeeFlowR(FEE_FLOW), JAZZ, USDG, SEED, 0, MAX_TRANCHE, IPonsEscrowR(address(0))); // no tranche
        vm.expectRevert(abi.encodeWithSelector(JazzRevenueRouter.RouterRefused.selector, uint8(1)));
        new JazzRevenueRouter(l, IFeeFlowR(FEE_FLOW), JAZZ, USDG, SEED, RELEASE, SEED - 1, IPonsEscrowR(address(0))); // cap below the seed
        l[0] = _leg(FEE_FLOW, 5000, JazzRevenueRouter.Kind.BURN);
        l[1] = _leg(CITY, 5000, JazzRevenueRouter.Kind.PLAIN);
        vm.expectRevert(abi.encodeWithSelector(JazzRevenueRouter.RouterRefused.selector, uint8(1)));
        new JazzRevenueRouter(l, IFeeFlowR(FEE_FLOW), JAZZ, USDG, SEED, RELEASE, MAX_TRANCHE, IPonsEscrowR(address(0))); // leg 0 is the burn leg
    }

    function test_ownerless() public {
        if (block.chainid != 4663) return;
        JazzRevenueRouter r = _routerA();
        bytes4[4] memory sels = [bytes4(keccak256("owner()")), bytes4(keccak256("withdraw(address)")), bytes4(keccak256("setLegs(uint256)")), bytes4(keccak256("transferOwnership(address)"))];
        for (uint256 i; i < 4; i++) {
            (bool ok,) = address(r).call(abi.encodeWithSelector(sels[i], address(this)));
            assertFalse(ok);
        }
        vm.prank(forwarder);
        IERC20RT(USDG).transfer(address(r), 30e6);
        vm.prank(makeAddr("anyone"));
        r.flush(USDG);
    }
}
