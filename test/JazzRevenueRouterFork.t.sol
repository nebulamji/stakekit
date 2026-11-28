// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {JazzRevenueRouter, IFeeFlowR} from "../src/JazzRevenueRouter.sol";

interface IFeeFlowRT {
    function getPrice() external view returns (uint256);
    function getSlot0() external view returns (uint16 epochId, uint256 initPrice, uint256 startTime);
    function buy(address[] calldata assets, address assetsReceiver, uint16 epochId, uint256 deadline, uint256 maxPayment)
        external
        returns (uint256 paid);
    function totalBurned() external view returns (uint256);
}

interface IERC20RT {
    function balanceOf(address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
    function transfer(address, uint256) external returns (bool);
}

/// @notice JazzRevenueRouter (two legs: the JazzFeeFlow burn basket and the City Jobs Pool) on Robinhood Chain mainnet
/// state with the LIVE JazzFeeFlow, whose auction sits at the floor today. Nothing here touches mainnet; the bidder is a
/// test address (our wallets never buy $JAZZ).
/// Run: forge test --match-contract JazzRevenueRouterFork --fork-url https://rpc.mainnet.chain.robinhood.com -vv
contract JazzRevenueRouterFork is Test {
    address constant FEE_FLOW = 0x338363c90595b8a35539c5F232108Cb4090f0d8e;
    address constant JOBS_POOL = 0xC13D826A266C798062fBdF9376761FbEA42C3ad0;
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address constant JAZZ = 0x1f243c6638a6BEcd787f326b240227687A3835Bc;
    uint256 constant SEED = 0.2e6; // 0.20 USDG: worth more than the 1,000 $JAZZ floor bid, so someone takes it

    JazzRevenueRouter router;
    address bidder = makeAddr("outsideBidder");
    address kb = makeAddr("forwarder"); // stands in for the weekly forward from 2906

    function setUp() public {
        if (block.chainid != 4663) return;
        router = new JazzRevenueRouter(IFeeFlowR(FEE_FLOW), JOBS_POOL, 6_667, USDG, SEED, 1 days); // 40/20 of the forward → 2/3 basket
        deal(USDG, kb, 10_000e6);
        deal(JAZZ, bidder, 100_000_000e18);
        vm.prank(bidder);
        IERC20RT(JAZZ).approve(FEE_FLOW, type(uint256).max);
    }

    function _forward(uint256 a) internal {
        vm.prank(kb);
        IERC20RT(USDG).transfer(address(router), a);
    }

    function _bid() internal returns (uint256 paid, uint256 got) {
        (uint16 e,,) = IFeeFlowRT(FEE_FLOW).getSlot0();
        address[] memory a = new address[](1);
        a[0] = USDG;
        uint256 before = IERC20RT(USDG).balanceOf(bidder);
        vm.prank(bidder);
        paid = IFeeFlowRT(FEE_FLOW).buy(a, bidder, e, block.timestamp + 60, type(uint256).max);
        got = IERC20RT(USDG).balanceOf(bidder) - before;
    }

    function test_router_floorGuard_seed_thenDrip() public {
        if (block.chainid != 4663) return;
        assertTrue(router.atFloor(), "the live auction sits at the floor today");
        uint256 jobs0 = IERC20RT(USDG).balanceOf(JOBS_POOL);

        // a week's forward (Option A ≈ 238 USDG/day of which 2/3 burn basket, 1/3 jobs here): 1,000 USDG
        _forward(1_000e6);
        (uint256 toJobs, uint256 toBasket) = router.flush(USDG);
        assertEq(toJobs, 1_000e6 - 666_700_000, "the Jobs Pool gets its share at once");
        assertEq(IERC20RT(USDG).balanceOf(JOBS_POOL) - jobs0, toJobs);
        assertEq(toBasket, SEED, "at the floor, only a seed goes to the basket");
        assertEq(router.heldForBasket(USDG), 666_700_000 - SEED, "the rest is held");

        // a second flush while the seed is still unsold sends no more to the basket
        (, uint256 again) = router.flush(USDG);
        assertEq(again, 0);

        // an outside bidder takes the seed at the floor: the auction restarts at its 1M $JAZZ minimum
        (uint256 paid, uint256 got) = _bid();
        assertEq(paid, 1_000e18);
        assertEq(got, SEED);
        assertFalse(router.atFloor());

        // the next flush only starts the drip clock... (the floor-mode flush already set it, so a few hours count)
        vm.warp(block.timestamp + 6 hours);
        (, uint256 drip) = router.flush(USDG);
        uint256 held = 666_700_000 - SEED;
        assertEq(drip, held * 6 hours / 1 days, "a quarter of the held basket after 6 h");
        emit log_named_uint("basket released after 6 h (USDG 6dp)", drip);

        // the bidder takes it at the auction's live price (1M restart decayed 6 h ≈ 750K $JAZZ), not at the 1,000 floor.
        // While the start price ramps (2x per sale from 1M), early baskets clear below their value; see the STATUS note.
        uint256 live = IFeeFlowRT(FEE_FLOW).getPrice();
        (uint256 p2, uint256 got2) = _bid();
        emit log_named_uint("its auction paid in $JAZZ (18dp), burned", p2);
        assertEq(got2, drip);
        assertEq(p2, live, "the live Dutch price");
        assertGt(p2, 700_000e18, "far above the 1,000 floor");
        (, uint256 nextStart,) = IFeeFlowRT(FEE_FLOW).getSlot0();
        assertEq(nextStart, 2 * p2, "the next start doubles the price paid: the ramp toward the basket's value");

        // 12 h later the auction is still live: the drip releases half of what's held
        vm.warp(block.timestamp + 12 hours);
        assertFalse(router.atFloor());
        (, uint256 half) = router.flush(USDG);
        assertEq(half, (held - drip) * 12 hours / 1 days);
        _bid();

        // a full day with no sale: the auction is back at the floor, and the guard sends only a seed again
        vm.warp(block.timestamp + 1 days);
        assertTrue(router.atFloor(), "stale again");
        (, uint256 s2) = router.flush(USDG);
        assertEq(s2, SEED, "only a seed while the auction is stale");
        assertEq(router.heldForBasket(USDG), held - drip - half - SEED);
        emit log_named_uint("totalBurned on the fork (18dp)", IFeeFlowRT(FEE_FLOW).totalBurned());
    }

    function test_router_isOwnerless_andSplitIsFixed() public {
        if (block.chainid != 4663) return;
        assertEq(router.basketBps(), 6_667);
        assertEq(router.jobsPool(), JOBS_POOL);
        // no owner/admin/withdraw entry points exist
        bytes4[4] memory sels = [bytes4(keccak256("owner()")), bytes4(keccak256("withdraw(address)")), bytes4(keccak256("setSplit(uint16)")), bytes4(keccak256("transferOwnership(address)"))];
        for (uint256 i; i < 4; i++) {
            (bool ok,) = address(router).call(abi.encodeWithSelector(sels[i], address(this)));
            assertFalse(ok);
        }
        // anyone can flush
        _forward(30e6);
        vm.prank(makeAddr("anyone"));
        router.flush(USDG);
    }

    function test_router_bySplitOnly_neverReSplitsHeldFunds() public {
        if (block.chainid != 4663) return;
        _forward(300e6);
        router.flush(USDG);
        uint256 heldBefore = router.heldForBasket(USDG);
        // a flush with nothing new arriving: the Jobs Pool gets nothing more; held basket funds stay basket funds
        (uint256 j,) = router.flush(USDG);
        assertEq(j, 0);
        assertEq(router.heldForBasket(USDG), heldBefore);
    }
}
