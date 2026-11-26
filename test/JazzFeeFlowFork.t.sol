// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {JazzFeeFlow} from "../src/JazzFeeFlow.sol";

interface IERC20F {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
    function approve(address, uint256) external returns (bool);
    function totalSupply() external view returns (uint256);
}

/// A token that tries to re-enter the auction while being paid out.
contract ReenterToken {
    JazzFeeFlow public flow;
    mapping(address => uint256) public balanceOf;

    function set(JazzFeeFlow f, address holder, uint256 amt) external {
        flow = f;
        balanceOf[holder] = amt;
    }

    function transfer(address, uint256) external returns (bool) {
        address[] memory a = new address[](1);
        a[0] = address(0);
        flow.buy(a, address(this), 1, type(uint256).max, type(uint256).max);
        return true;
    }
}

/// JazzFeeFlow against live $JAZZ, USDG and BULL on Robinhood Chain, forked. Nothing is broadcast.
/// Run: forge test --match-contract JazzFeeFlowFork --fork-url https://rpc.mainnet.chain.robinhood.com -vv
contract JazzFeeFlowFork is Test {
    address constant PM = 0x8366a39CC670B4001A1121B8F6A443A643e40951; // holds every route token; funds the fork
    address constant JAZZ = 0x1f243c6638a6BEcd787f326b240227687A3835Bc;
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address constant BULL = 0x30768B5482e5dd8a2487cE0BE61E01fA03Af37ff;

    uint256 constant DAY = 1 days;
    uint256 constant MIN_INIT = 100_000e18;
    uint256 constant MAX_INIT = 100_000_000e18;
    uint256 constant FLOOR = 1_000e18;

    JazzFeeFlow f;
    address bidder = makeAddr("bidder");
    address receiver = makeAddr("receiver");

    function setUp() public {
        if (block.chainid != 4663) vm.skip(true);
        f = new JazzFeeFlow(JAZZ, DAY, MIN_INIT, MAX_INIT, FLOOR);
        _fund(JAZZ, bidder, 10_000_000e18);
        vm.prank(bidder);
        IERC20F(JAZZ).approve(address(f), type(uint256).max);
    }

    function _fund(address token, address to, uint256 amt) internal {
        vm.prank(PM);
        IERC20F(token).transfer(to, amt);
    }

    function _at(uint256 secs) internal {
        vm.warp(vm.getBlockTimestamp() + secs);
        vm.roll(vm.getBlockNumber() + 1);
    }

    function _basket() internal returns (address[] memory a) {
        _fund(USDG, address(f), 25e6);
        _fund(BULL, address(f), 1_000_000e18);
        vm.deal(address(f), 0.01 ether);
        a = new address[](3);
        (a[0], a[1], a[2]) = (USDG, BULL, address(0));
    }

    function _epoch() internal view returns (uint16 id) {
        (id,,) = f.getSlot0();
    }

    function test_priceDecaysLinearlyToTheFloor() public {
        assertEq(f.getPrice(), MIN_INIT);
        _at(DAY / 2);
        assertEq(f.getPrice(), MIN_INIT - (MIN_INIT - FLOOR) / 2);
        _at(DAY / 2 - 1);
        assertGt(f.getPrice(), FLOOR);
        _at(1);
        assertEq(f.getPrice(), FLOOR);
        _at(30 days);
        assertEq(f.getPrice(), FLOOR, "stays at the floor");
    }

    function test_buyTakesTheBasketAndBurnsTheBid() public {
        address[] memory a = _basket();
        _at(6 hours);
        uint256 price = f.getPrice();
        uint256 supply0 = IERC20F(JAZZ).totalSupply();
        uint256 bal0 = IERC20F(JAZZ).balanceOf(bidder);
        uint16 id = _epoch();
        vm.prank(bidder);
        uint256 paid = f.buy(a, receiver, id, block.timestamp, price);
        assertEq(paid, price);
        assertEq(supply0 - IERC20F(JAZZ).totalSupply(), price, "total supply fell by the bid: a real burn");
        assertEq(bal0 - IERC20F(JAZZ).balanceOf(bidder), price);
        assertEq(IERC20F(USDG).balanceOf(receiver), 25e6);
        assertEq(IERC20F(BULL).balanceOf(receiver), 1_000_000e18);
        assertEq(receiver.balance, 0.01 ether);
        assertEq(IERC20F(USDG).balanceOf(address(f)), 0);
        assertEq(IERC20F(BULL).balanceOf(address(f)), 0);
        assertEq(address(f).balance, 0);
        assertEq(f.totalBurned(), price);
        assertEq(f.auctions(), 1);
    }

    function test_nextStartIsTwiceThePricePaid_clamped() public {
        address[] memory a = _basket();
        _at(DAY); // floor
        vm.prank(bidder);
        f.buy(a, receiver, 0, block.timestamp, FLOOR);
        (uint16 id, uint256 init, uint256 start) = f.getSlot0();
        assertEq(id, 1);
        assertEq(init, MIN_INIT, "2 x floor is under the minimum start");
        assertEq(start, block.timestamp);
        assertEq(f.getPrice(), MIN_INIT, "a new epoch starts at the top");

        // a high clear doubles the next start
        _fund(USDG, address(f), 1e6);
        vm.prank(bidder);
        f.buy(a, receiver, 1, block.timestamp, MIN_INIT);
        (, init,) = f.getSlot0();
        assertEq(init, 2 * MIN_INIT);
    }

    function test_maxInitPriceCaps() public {
        JazzFeeFlow g = new JazzFeeFlow(JAZZ, DAY, MIN_INIT, 150_000e18, FLOOR);
        vm.prank(bidder);
        IERC20F(JAZZ).approve(address(g), type(uint256).max);
        address[] memory a = new address[](1);
        a[0] = USDG;
        vm.prank(bidder);
        g.buy(a, receiver, 0, block.timestamp, MIN_INIT);
        (, uint256 init,) = g.getSlot0();
        assertEq(init, 150_000e18);
    }

    function test_bidGuards() public {
        address[] memory a = _basket();
        vm.startPrank(bidder);
        vm.expectRevert(JazzFeeFlow.EpochIdMismatch.selector);
        f.buy(a, receiver, 1, block.timestamp, MIN_INIT);
        vm.expectRevert(JazzFeeFlow.DeadlinePassed.selector);
        f.buy(a, receiver, 0, block.timestamp - 1, MIN_INIT);
        vm.expectRevert(JazzFeeFlow.MaxPaymentExceeded.selector);
        f.buy(a, receiver, 0, block.timestamp, MIN_INIT - 1);
        vm.expectRevert(JazzFeeFlow.EmptyAssets.selector);
        f.buy(new address[](0), receiver, 0, block.timestamp, MIN_INIT);
        address[] memory j = new address[](2);
        (j[0], j[1]) = (USDG, JAZZ);
        vm.expectRevert(JazzFeeFlow.JazzNotForSale.selector);
        f.buy(j, receiver, 0, block.timestamp, MIN_INIT);
        address[] memory d = new address[](2);
        (d[0], d[1]) = (USDG, USDG);
        vm.expectRevert(JazzFeeFlow.DuplicateAsset.selector);
        f.buy(d, receiver, 0, block.timestamp, MIN_INIT);
        vm.stopPrank();
    }

    function test_noApprovalNoBasket() public {
        address[] memory a = _basket();
        address stranger = makeAddr("stranger");
        _fund(JAZZ, stranger, 1_000_000e18);
        vm.prank(stranger);
        vm.expectRevert();
        f.buy(a, stranger, 0, block.timestamp, MIN_INIT);
        assertEq(IERC20F(USDG).balanceOf(address(f)), 25e6, "basket untouched");
    }

    function test_burnHeldBurnsDirectJazz() public {
        _fund(JAZZ, address(f), 25_000e18); // e.g. a Cat Calls fee
        uint256 supply0 = IERC20F(JAZZ).totalSupply();
        assertEq(f.burnHeld(), 25_000e18);
        assertEq(supply0 - IERC20F(JAZZ).totalSupply(), 25_000e18);
        assertEq(IERC20F(JAZZ).balanceOf(address(f)), 0);
        vm.expectRevert(JazzFeeFlow.NothingToBurn.selector);
        f.burnHeld();
    }

    function test_noOwnerNoWithdraw() public {
        _basket();
        bytes4[6] memory sels = [
            bytes4(keccak256("owner()")),
            bytes4(keccak256("withdraw(address)")),
            bytes4(keccak256("rescue(address,address,uint256)")),
            bytes4(keccak256("transferOwnership(address)")),
            bytes4(keccak256("setPrice(uint256)")),
            bytes4(keccak256("sweep(address,address)"))
        ];
        for (uint256 i; i < sels.length; i++) {
            (bool ok,) = address(f).call(abi.encodeWithSelector(sels[i], address(this), address(this), 1));
            assertFalse(ok, "no such function");
        }
        assertEq(IERC20F(USDG).balanceOf(address(f)), 25e6);
    }

    function test_reentryRefused() public {
        ReenterToken t = new ReenterToken();
        t.set(f, address(f), 1);
        address[] memory a = new address[](1);
        a[0] = address(t);
        vm.prank(bidder);
        vm.expectRevert(JazzFeeFlow.TransferFailed.selector); // the inner buy hits Reentrancy, so the payout fails
        f.buy(a, receiver, 0, block.timestamp, MIN_INIT);
    }

    function test_badConfigRefused() public {
        vm.expectRevert(JazzFeeFlow.BadConfig.selector);
        new JazzFeeFlow(JAZZ, DAY, FLOOR, MAX_INIT, FLOOR); // min start must exceed the floor
        vm.expectRevert(JazzFeeFlow.BadConfig.selector);
        new JazzFeeFlow(JAZZ, 10 minutes, MIN_INIT, MAX_INIT, FLOOR);
        vm.expectRevert(JazzFeeFlow.BadConfig.selector);
        new JazzFeeFlow(address(0), DAY, MIN_INIT, MAX_INIT, FLOOR);
    }
}
