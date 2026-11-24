// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {TimedStakeVault} from "../src/TimedStakeVault.sol";

interface IModule {
    function staked(address) external view returns (uint256);
    function totalStaked() external view returns (uint256);
    function stream(uint256) external view returns (uint256 rate, uint64 finish, uint256 booked, uint256 idle);
}

interface IToken {
    function balanceOf(address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
    function transfer(address, uint256) external returns (bool);
}

/// TimedStakeVault on the live $JAZZ StakeKit vault (Robinhood Chain), at the latest block: deposits go into the real vault,
/// harvest pulls this vault's pro-rata share of the real stream, and a member earns it next epoch.
/// Run: forge test --match-contract TimedFork --fork-url https://rpc.mainnet.chain.robinhood.com
contract TimedForkTest is Test {
    address constant JAZZ = 0x1f243c6638a6BEcd787f326b240227687A3835Bc;
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address constant JAZZ_VAULT = 0x0E96f2514d87B7B48BE2E4ae506A9dc274B5183d;
    address constant CAT1 = 0x1479bE07E26976Fd712db34f7Bc1B8Ac523f806e; // a real $JAZZ holder, so no storage tricks are needed
    TimedStakeVault vault;
    address alice = makeAddr("alice");

    function setUp() public {
        vault = new TimedStakeVault(JAZZ_VAULT);
    }

    function test_onTheLiveJazzVault() public {
        assertEq(vault.coin(), JAZZ);
        assertEq(vault.quote(), USDG);
        uint256 amount = IToken(JAZZ).balanceOf(CAT1);
        if (amount == 0) amount = IModule(JAZZ_VAULT).staked(CAT1); // Cat #1 may have staked already
        vm.assume(amount != 0);
        deal(JAZZ, alice, amount);
        uint256 before = IModule(JAZZ_VAULT).totalStaked();
        vm.startPrank(alice);
        IToken(JAZZ).approve(address(vault), amount);
        uint256 id = vault.deposit(amount, 0);
        vm.stopPrank();
        assertEq(IModule(JAZZ_VAULT).staked(address(vault)), amount, "the vault holds the stake in the live vault");
        assertEq(IModule(JAZZ_VAULT).totalStaked(), before + amount);

        (uint256 r,,,) = IModule(JAZZ_VAULT).stream(1);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        (, uint256 q) = vault.harvest();
        if (r != 0) assertGt(q, 0, "a share of the live USDG stream");
        assertEq(IToken(USDG).balanceOf(address(vault)), q);

        // It streams over the next epoch to the only member; anything that streamed before she activated is kept and
        // streamed again the epoch after, so two epochs pay it all.
        vm.warp(vault.nextEpochDay() * 1 days + 14 days);
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        vault.claim(ids);
        assertApproxEqAbs(IToken(USDG).balanceOf(alice), q, 4);

        vm.prank(alice);
        vault.requestUnstake(id);
        vm.warp(vm.getBlockTimestamp() + 7 days);
        vm.prank(alice);
        vault.withdraw(id);
        assertEq(IToken(JAZZ).balanceOf(alice), amount, "exact principal back from the live vault");
        assertEq(IModule(JAZZ_VAULT).staked(address(vault)), 0);
    }
}
