// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {TimedSplitter} from "../src/TimedSplitter.sol";
import {TimedStakeVault} from "../src/TimedStakeVault.sol";
import {QStakeModule} from "../src/vendor/qhooks/QStakeModule.sol";
import {MockToken} from "./StakeKit.t.sol";
import {MockPonsEscrowV2} from "./StakeKitV2.t.sol";

contract TimedSplitterTest is Test {
    MockToken coin;
    MockToken usdg;
    TimedStakeVault vault;
    MockPonsEscrowV2 pons;
    TimedSplitter s;
    address payee = makeAddr("payee");
    address alice = makeAddr("alice");

    function setUp() public {
        vm.warp(1_000 days + 3 hours);
        coin = new MockToken("JAZZ", 18);
        usdg = new MockToken("USDG", 6);
        QStakeModule module = new QStakeModule(address(coin), address(usdg), makeAddr("builder"), 1_000);
        vault = new TimedStakeVault(address(module));
        pons = new MockPonsEscrowV2();
        s = new TimedSplitter(address(vault), address(pons), 2_000, payee);
    }

    function _fee(uint256 q) internal {
        usdg.mint(address(pons), q);
        pons.creditToken(address(s), address(usdg), q);
    }

    function test_twentyPercentFundsMembersEightyPaysThePayee() public {
        _fee(1_000e6);
        s.harvest();
        assertEq(usdg.balanceOf(payee), 800e6);
        assertEq(vault.queued(1), 200e6, "the holders' share waits for the vault's next epoch");
        assertEq(vault.funded(1), 200e6);
        assertEq(s.toHolders(address(usdg)), 200e6);
        assertEq(usdg.balanceOf(address(s)), 0);
    }

    function test_coinFeesFundTheCoinSide() public {
        coin.mint(address(pons), 100e18);
        pons.creditToken(address(s), address(coin), 100e18);
        s.harvest();
        assertEq(coin.balanceOf(payee), 80e18);
        assertEq(vault.queued(0), 20e18);
    }

    function test_membersEarnItNextEpoch() public {
        coin.mint(alice, 100e18);
        vm.startPrank(alice);
        coin.approve(address(vault), 100e18);
        uint256 id = vault.deposit(100e18, 0);
        vm.stopPrank();
        _fee(1_000e6);
        s.harvest();
        vm.warp((vault.nextEpochDay() + 7) * 1 days);
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        vault.claim(ids);
        assertApproxEqAbs(usdg.balanceOf(alice), 200e6, 4, "the only member gets the whole holders' share");
    }

    function test_aRefusedFundingStaysOwedAndThePayeeIsStillPaid() public {
        _fee(1_000e6);
        vm.mockCallRevert(address(vault), abi.encodeWithSelector(TimedStakeVault.fund.selector), "no");
        s.harvest();
        assertEq(usdg.balanceOf(payee), 800e6, "paid regardless");
        assertEq(s.holdersOwed(address(usdg)), 200e6);
        vm.clearMockedCalls();
        s.harvest();
        assertEq(s.holdersOwed(address(usdg)), 0);
        assertEq(vault.queued(1), 200e6, "funded on the next harvest");
    }

    function test_onlyThePayeeMovesThePayee() public {
        vm.expectRevert("Splitter: payee");
        s.setPayee(alice);
        vm.prank(payee);
        s.setPayee(alice);
        _fee(100e6);
        s.harvest();
        assertEq(usdg.balanceOf(alice), 80e6);
    }

    function testFuzz_everyUnitIsAccounted(uint64 a, uint64 b) public {
        _fee(a);
        s.harvest();
        _fee(b);
        s.harvest();
        uint256 total = uint256(a) + b;
        assertEq(usdg.balanceOf(payee) + vault.funded(1), total);
        assertEq(s.received(address(usdg)), total);
    }
}
