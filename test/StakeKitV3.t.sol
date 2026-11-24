// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {StakeKitV3} from "../src/StakeKitV3.sol";
import {StakeFeeRouter} from "../src/StakeFeeRouter.sol";
import {StakeSplitterV2, FoboKey} from "../src/StakeSplitterV2.sol";
import {QStakeModule} from "../src/vendor/qhooks/QStakeModule.sol";
import {MockToken} from "./StakeKit.t.sol";
import {MockWETH, MockPonsEscrowV2, MockRipplesHook, MockFoboHook} from "./StakeKitV2.t.sol";

/// Pons's factory record as StakeKitV3 reads it: word 3 is the coin's creator-fee recipient.
contract MockPonsFactory {
    mapping(address => address) public recipient;
    function set(address coin, address r) external { recipient[coin] = r; }
    function getLaunchedToken(address coin) external view returns (address, address, address, address, address, uint256, uint256, uint256,
        uint256, uint256, uint256, uint256, uint256, uint256, uint256) {
        return (coin, address(0), address(0), recipient[coin], address(0), 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
    }
}

/// A Ripples hook whose launch config names the creator-fee recipient at word 14.
contract MockRipplesHookV3 is MockRipplesHook {
    address public feeRecipient;
    function setRecipient(address r) external { feeRecipient = r; }
    function configOf(bytes32) external view returns (address, address, address, address, address, address, address, uint96, uint96, uint96,
        uint64, uint64, uint64, uint96, address, uint256) {
        return (address(0), address(0), address(0), address(0), address(0), address(0), address(0), 0, 0, 0, 0, 0, 0, 0, feeRecipient, 0);
    }
}

/// The FOBO hook's pools(id): word 1 is the pool's creator.
contract MockFoboHookV3 is MockFoboHook {
    function setCreatorOf(address quote, address token, address c) external { creator[keccak256(abi.encode(keyFor(quote, token)))] = c; }
    function pools(bytes32 id) external view returns (address, address, uint40, int24, int24, int24, uint64, uint64, uint128, uint128, uint8,
        uint128, uint256, uint256, uint256) {
        return (address(0), creator[id], 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, creatorOwed[id], 0);
    }
}

contract StakeKitV3Test is Test {
    bytes constant DETERMINISTIC = hex"7fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffe03601600081602082378035828234f58015156039578182fd5b8082525050506014600cf3";
    address constant NJC = 0x0C0B48Beba6c89CE591b0092B1F5EA83481D2906;
    address constant ETH = address(0);

    StakeKitV3 kit;
    StakeFeeRouter router;
    MockWETH weth;
    MockToken coin;
    MockPonsFactory ponsFactory;
    MockPonsEscrowV2 pons;
    MockRipplesHookV3 ripples;
    MockFoboHookV3 fobo;
    address creator = makeAddr("creator");
    address bringer = makeAddr("bringer");
    address alice = makeAddr("alice");
    address stranger = makeAddr("stranger");

    function setUp() public {
        vm.etch(0x4e59b44847b379578588920cA78FbF26c0B4956C, DETERMINISTIC);
        weth = new MockWETH();
        coin = new MockToken("COIN", 18);
        ponsFactory = new MockPonsFactory();
        pons = new MockPonsEscrowV2();
        ripples = new MockRipplesHookV3();
        fobo = new MockFoboHookV3();
        address[] memory r = new address[](1);
        r[0] = address(ripples);
        kit = new StakeKitV3(NJC, address(weth), address(ponsFactory), address(pons), r, address(fobo));
        router = StakeFeeRouter(kit.ROUTER());
        ponsFactory.set(address(coin), creator);
        ripples.launch(address(coin));
        ripples.setRecipient(creator);
        fobo.setCreatorOf(ETH, address(coin), creator);
        coin.mint(alice, 1_000_000e18);
        vm.deal(address(this), 1_000 ether);
    }

    function _create(address from, address who) internal returns (StakeSplitterV2 s, QStakeModule v) {
        vm.prank(from);
        (address sp, address va) = kit.create(address(coin), ETH, 2_000, creator, StakeSplitterV2.Adapter.PONS, address(pons), who);
        return (StakeSplitterV2(payable(sp)), QStakeModule(va));
    }

    function _flow(StakeSplitterV2 s, QStakeModule v, uint256 fee) internal {
        vm.startPrank(alice);
        coin.approve(address(v), 100e18);
        v.stake(100e18);
        vm.stopPrank();
        pons.credit{value: fee}(address(s));
        s.harvest();
        vm.warp(block.timestamp + 2 days);
        vm.prank(alice);
        v.claim();
    }

    function test_vaultsPayTheRouterAndTheRouterIsTheFactorys() public {
        (, QStakeModule v) = _create(creator, bringer);
        assertEq(v.builder(), address(router));
        assertEq(v.builderBps(), 1_000);
        assertEq(router.FACTORY(), address(kit));
        assertEq(router.NJC(), NJC);
        assertTrue(router.isVault(address(v)));
        assertEq(address(v), kit.vaultFor(address(coin), ETH));
    }

    function test_routerSplits70_20_10WithTheRecipientsBringer() public {
        (StakeSplitterV2 s, QStakeModule v) = _create(creator, bringer);
        assertEq(router.bringerOf(address(v)), bringer);
        _flow(s, v, 10 ether); // 2 ETH to the vault (WETH); builder share 0.2
        router.settle(address(v));
        assertEq(weth.balanceOf(NJC), 0.14 ether);
        assertEq(weth.balanceOf(bringer), 0.04 ether);
        assertEq(router.qhooksOwed(address(weth)), 0.02 ether);
        assertEq(weth.balanceOf(address(router)), 0.02 ether, "only QHooks' part stays");
    }

    function test_aStrangerCannotNameTheBringer() public {
        (StakeSplitterV2 s, QStakeModule v) = _create(stranger, stranger);
        assertEq(router.bringerOf(address(v)), address(0));
        vm.prank(creator); // the recipient's own setup can still name one
        kit.create(address(coin), ETH, 2_500, creator, StakeSplitterV2.Adapter.PONS, address(pons), bringer);
        assertEq(router.bringerOf(address(v)), bringer);
        _flow(s, v, 10 ether);
        router.settle(address(v));
        assertEq(weth.balanceOf(bringer), 0.04 ether);
    }

    function test_noBringerMeansNewJazzCityGetsItsPart() public {
        (StakeSplitterV2 s, QStakeModule v) = _create(creator, address(0));
        _flow(s, v, 10 ether);
        router.settle(address(v));
        assertEq(weth.balanceOf(NJC), 0.18 ether);
        assertEq(router.qhooksOwed(address(weth)), 0.02 ether);
    }

    function test_bringerIsFixedOnceSet() public {
        (, QStakeModule v) = _create(creator, bringer);
        vm.prank(creator);
        kit.create(address(coin), ETH, 3_000, creator, StakeSplitterV2.Adapter.PONS, address(pons), stranger);
        assertEq(router.bringerOf(address(v)), bringer);
    }

    function test_aDirectClaimBuilderIsStillSplitRight() public {
        (StakeSplitterV2 s, QStakeModule v) = _create(creator, bringer);
        _flow(s, v, 10 ether);
        vm.prank(stranger);
        v.claimBuilder(); // pays the router directly, outside settle
        (, uint256 q) = router.unsettled(address(v));
        assertEq(q, 0.2 ether);
        router.settle(address(v));
        assertEq(weth.balanceOf(NJC), 0.14 ether);
        assertEq(weth.balanceOf(bringer), 0.04 ether);
        router.settle(address(v)); // nothing new: no double pay
        assertEq(weth.balanceOf(NJC), 0.14 ether);
    }

    function test_settleReadsOnlyRegisteredVaults() public {
        FakeVault fake = new FakeVault();
        vm.expectRevert("Router: vault");
        router.settle(address(fake));
        vm.expectRevert("Router: factory");
        router.registerVault(address(1));
        vm.expectRevert("Router: factory");
        router.setBringer(address(1), stranger);
    }

    function test_qhooksIsNamedOnceByNewJazzCityThenPaid() public {
        (StakeSplitterV2 s, QStakeModule v) = _create(creator, bringer);
        _flow(s, v, 10 ether);
        router.settle(address(v));
        vm.expectRevert("Router: qhooks unset");
        router.payQhooks(address(weth));
        vm.expectRevert("Router: qhooks");
        vm.prank(stranger);
        router.setQhooks(stranger);
        address q = makeAddr("qhooks");
        vm.prank(NJC);
        router.setQhooks(q);
        vm.expectRevert("Router: qhooks");
        vm.prank(NJC);
        router.setQhooks(stranger);
        router.payQhooks(address(weth));
        assertEq(weth.balanceOf(q), 0.02 ether, "the backlog accrued for QHooks");
        assertEq(router.qhooksOwed(address(weth)), 0);
    }

    function test_aBringerThatCannotReceiveIsOwedAndWithdraws() public {
        (StakeSplitterV2 s, QStakeModule v) = _create(creator, bringer);
        weth.block_(bringer, true);
        _flow(s, v, 10 ether);
        router.settle(address(v));
        assertEq(router.owed(bringer, address(weth)), 0.04 ether);
        assertEq(weth.balanceOf(NJC), 0.14 ether, "New Jazz City is paid regardless");
        weth.block_(bringer, false);
        vm.prank(bringer);
        router.withdraw(address(weth));
        assertEq(weth.balanceOf(bringer), 0.04 ether);
    }

    function test_ripplesAndFoboRecipientsNameBringers() public {
        vm.prank(creator);
        (, address va) = kit.create(address(coin), ETH, 2_000, creator, StakeSplitterV2.Adapter.RIPPLES, address(ripples), bringer);
        assertEq(router.bringerOf(va), bringer);
        assertEq(kit.recipientOf(address(coin), ETH, StakeSplitterV2.Adapter.FOBO, address(fobo)), creator);
        assertEq(kit.recipientOf(address(coin), ETH, StakeSplitterV2.Adapter.RIPPLES, address(ripples)), creator);
        assertEq(kit.recipientOf(address(coin), ETH, StakeSplitterV2.Adapter.PONS, address(pons)), creator);
        assertEq(kit.recipientOf(address(coin), ETH, StakeSplitterV2.Adapter.PUSH, address(0)), address(0));
    }

    /// The router passes on exactly what each vault paid it: New Jazz City + bringer + QHooks' accrual == builder share.
    function testFuzz_routerConservesEveryUnit(uint64 fee, bool withBringer) public {
        fee = uint64(bound(fee, 1e9, type(uint64).max));
        (StakeSplitterV2 s, QStakeModule v) = _create(creator, withBringer ? bringer : address(0));
        _flow(s, v, fee);
        router.settle(address(v));
        uint256 paid = v.builderPaid(1);
        assertEq(weth.balanceOf(NJC) + weth.balanceOf(bringer) + router.qhooksOwed(address(weth)), paid);
        assertEq(weth.balanceOf(address(router)), router.qhooksOwed(address(weth)));
    }

    receive() external payable {}
}

contract FakeVault {
    function claimBuilder() external pure returns (uint256, uint256) { return (0, 0); }
    function builderPaid(uint256) external pure returns (uint256) { return 1e30; }
    function currency(uint256) external pure returns (address) { return address(0); }
}
