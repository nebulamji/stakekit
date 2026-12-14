// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";

/// @notice Flywheel v2 (ops/research/market/FLYWHEEL-V2-BURN-LP-2026-11-28.md), item 2: a JazzFeeFlow auction end to end
/// on the LIVE contract (0x3383…0d8e) and Robinhood Chain mainnet state. A USDG basket goes in, an outside bidder pays
/// $JAZZ, totalBurned moves. Our wallets never buy $JAZZ: the bidder here is a test address funded on the fork.
/// It also measures the trap: the live epoch has sat at the floor since 11-27, so the first basket clears at the floor.
/// Run: forge test --match-contract JazzFeeFlowLiveAuctionFork --fork-url https://rpc.mainnet.chain.robinhood.com -vv
interface IFeeFlowLive {
    function getPrice() external view returns (uint256);
    function getSlot0() external view returns (uint16 epochId, uint256 initPrice, uint256 startTime);
    function buy(address[] calldata assets, address assetsReceiver, uint16 epochId, uint256 deadline, uint256 maxPayment)
        external
        returns (uint256 paid);
    function totalBurned() external view returns (uint256);
    function auctions() external view returns (uint256);
    function EPOCH_PERIOD() external view returns (uint256);
    function FLOOR_PRICE() external view returns (uint256);
    function MIN_INIT_PRICE() external view returns (uint256);
    function MAX_INIT_PRICE() external view returns (uint256);
}

interface IERC20L {
    function balanceOf(address) external view returns (uint256);
    function totalSupply() external view returns (uint256);
    function approve(address, uint256) external returns (bool);
    function transfer(address, uint256) external returns (bool);
}

contract JazzFeeFlowLiveAuctionFork is Test {
    IFeeFlowLive constant FF = IFeeFlowLive(0x338363c90595b8a35539c5F232108Cb4090f0d8e);
    address constant JAZZ = 0x1f243c6638a6BEcd787f326b240227687A3835Bc;
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address bidder = makeAddr("outsideBidder");
    address depositor = makeAddr("router"); // stands in for the revenue router's flush

    function setUp() public {
        if (block.chainid != 4663) return;
        deal(JAZZ, bidder, 50_000_000e18);
        deal(USDG, depositor, 10_000e6);
        vm.prank(bidder);
        IERC20L(JAZZ).approve(address(FF), type(uint256).max);
    }

    function _deposit(uint256 usdg) internal {
        vm.prank(depositor);
        IERC20L(USDG).transfer(address(FF), usdg);
    }

    function _bid() internal returns (uint256 paid, uint256 got) {
        (uint16 e,,) = FF.getSlot0();
        address[] memory a = new address[](1);
        a[0] = USDG;
        uint256 before = IERC20L(USDG).balanceOf(bidder);
        vm.prank(bidder);
        paid = FF.buy(a, bidder, e, block.timestamp + 60, type(uint256).max);
        got = IERC20L(USDG).balanceOf(bidder) - before;
    }

    function test_liveParams_andTheFloorTrap() public {
        if (block.chainid != 4663) return;
        // the state these numbers assume, set explicitly so the test keeps running after live sales (Codex 11-28):
        // the current epoch past its period (at the floor) and an empty USDG basket
        vm.warp(block.timestamp + FF.EPOCH_PERIOD() + 1);
        deal(USDG, address(FF), 0);
        uint256 auctions0 = FF.auctions(); // compare changes from the fork's counters, not absolute values
        assertEq(FF.EPOCH_PERIOD(), 1 days);
        assertEq(FF.FLOOR_PRICE(), 1_000e18);
        assertEq(FF.MIN_INIT_PRICE(), 1_000_000e18);
        assertEq(FF.MAX_INIT_PRICE(), 100_000_000e18);
        assertEq(FF.getPrice(), FF.FLOOR_PRICE(), "the stale epoch sits at the floor");

        // The trap: a 95 USDG basket (Option A's daily burn leg) goes for the floor price.
        _deposit(95e6);
        uint256 supply = IERC20L(JAZZ).totalSupply();
        uint256 burned0 = FF.totalBurned(); // live burns (burnHeld) move it; compare the change only (Codex 11-28)
        (uint256 paid, uint256 got) = _bid();
        emit log_named_uint("first basket USDG (6dp)", got);
        emit log_named_uint("first basket paid in $JAZZ (18dp), burned", paid);
        assertEq(paid, 1_000e18, "95 USDG cleared for 1,000 $JAZZ");
        assertEq(got, 95e6);
        assertEq(FF.totalBurned() - burned0, paid, "totalBurned moves by the bid");
        assertEq(FF.auctions() - auctions0, 1, "one auction ran");
        assertEq(supply - IERC20L(JAZZ).totalSupply(), paid, "total supply fell by the bid");
        (, uint256 init,) = FF.getSlot0();
        assertEq(init, 1_000_000e18, "the next epoch starts at the 1M $JAZZ minimum");
    }

    /// The fix: a tiny seed first (0.01 USDG) restarts the epoch at 1M $JAZZ, so the real basket isn't sold at the floor.
    /// Then each day's basket clears when the falling price meets what a bidder thinks the basket is worth.
    function test_seedFirst_thenDailyBaskets() public {
        if (block.chainid != 4663) return;
        // the state these numbers assume, set explicitly so the test keeps running after live sales (Codex 11-28):
        // the current epoch past its period (at the floor) and an empty USDG basket
        vm.warp(block.timestamp + FF.EPOCH_PERIOD() + 1);
        deal(USDG, address(FF), 0);
        _deposit(0.01e6); // the seed
        (uint256 seedPaid,) = _bid();
        assertEq(seedPaid, 1_000e18);
        // Day 1: 95 USDG in. Test input: 1 $JAZZ = 0.0000713 USDG (a rate assumed for this test, not a quote), so the
        // basket equals ≈1.33M $JAZZ, above the 1M start, and it clears at the start price.
        _deposit(95e6);
        (uint256 p1,) = _bid();
        emit log_named_uint("day 1: 95 USDG cleared for $JAZZ (18dp)", p1);
        assertEq(p1, 1_000_000e18);
        // Day 2: next start = 2M; at the same test rate a bidder waits for ≈1.33M, about 8 h into the 24 h decay.
        _deposit(95e6);
        uint256 basketWei = 1_332_000e18;
        (, uint256 init2,) = FF.getSlot0();
        assertEq(init2, 2_000_000e18);
        uint256 wait = (init2 - basketWei) * 1 days / (init2 - FF.FLOOR_PRICE());
        vm.warp(block.timestamp + wait);
        (uint256 p2,) = _bid();
        emit log_named_uint("day 2: 95 USDG cleared for $JAZZ (18dp)", p2);
        emit log_named_uint("day 2: seconds the bidder waited", wait);
        assertApproxEqRel(p2, basketWei, 0.001e18, "clears near the basket's value");
        emit log_named_uint("total burned over seed + 2 days (18dp)", FF.totalBurned());
    }
}
