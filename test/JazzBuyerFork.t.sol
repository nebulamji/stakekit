// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {JazzBuyer} from "../src/JazzBuyer.sol";

interface IERC20T {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
    function approve(address, uint256) external returns (bool);
}

/// JazzBuyer against the live $JAZZ/USDG pool, forked. Run: forge test --match-contract JazzBuyerFork --fork-url <RH RPC>
contract JazzBuyerFork is Test {
    address constant PM = 0x8366a39CC670B4001A1121B8F6A443A643e40951;
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address constant JAZZ = 0x1f243c6638a6BEcd787f326b240227687A3835Bc;
    JazzBuyer b;
    address pool = makeAddr("cityJobsPool");
    address winner = makeAddr("winner");

    function setUp() public {
        if (block.chainid != 4663) vm.skip(true);
        b = new JazzBuyer();
        vm.prank(PM);
        IERC20T(USDG).transfer(pool, 100e6);
    }

    function test_buysJazzForTheWinner_exactInput() public {
        vm.startPrank(pool);
        IERC20T(USDG).approve(address(b), 10e6);
        uint256 out = b.buy(10e6, 1, winner);
        vm.stopPrank();
        assertEq(IERC20T(JAZZ).balanceOf(winner), out);
        assertEq(IERC20T(USDG).balanceOf(pool), 90e6, "exactly 10 USDG spent");
        assertEq(IERC20T(USDG).balanceOf(address(b)), 0);
        assertEq(IERC20T(JAZZ).balanceOf(address(b)), 0, "holds nothing");
        console2.log("10 USDG bought JAZZ", out / 1e18);
    }

    function test_minOutGuard() public {
        vm.startPrank(pool);
        IERC20T(USDG).approve(address(b), 10e6);
        vm.expectRevert();
        b.buy(10e6, 10_000_000_000e18, winner);
        vm.stopPrank();
        assertEq(IERC20T(USDG).balanceOf(pool), 100e6, "nothing spent on a refused buy");
    }

    function test_onlyPoolManagerCallsBack_andNoZero() public {
        vm.expectRevert(JazzBuyer.NotPoolManager.selector);
        b.unlockCallback(abi.encode(uint256(1), winner));
        vm.expectRevert(JazzBuyer.Zero.selector);
        b.buy(0, 0, winner);
    }
}
