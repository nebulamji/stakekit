// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {TimedStakeVaultV2} from "../src/TimedStakeVaultV2.sol";
import {JazzFeeRouter} from "../src/JazzFeeRouter.sol";
import {CatPot} from "../src/CatPot.sol";
import {TimedSplitterV2} from "../src/TimedSplitterV2.sol";
import {MockToken} from "./StakeKit.t.sol";
import {MockPonsEscrowV2} from "./StakeKitV2.t.sol";
import {MockPonsFactoryMove} from "./TimedSplitterV2.t.sol";

contract MockCats {
    mapping(uint256 => address) public ownerOf;
    function mint(address to, uint256 id) external { ownerOf[id] = to; }
    function move(uint256 id, address to) external { ownerOf[id] = to; }
}

/// A token-bound account: token() names the NFT that owns it.
contract MockTBA {
    uint256 public immutable chainId;
    address public immutable tokenContract;
    uint256 public immutable tokenId;
    constructor(address c, uint256 id) { chainId = block.chainid; tokenContract = c; tokenId = id; }
    function token() external view returns (uint256, address, uint256) { return (chainId, tokenContract, tokenId); }
}

/// ERC-6551 registry shape: a deterministic account per (implementation, salt, chain, token, id), deployed on demand.
contract MockRegistry {
    function _salt(address impl, bytes32 salt, uint256 chainId, address c, uint256 id) private pure returns (bytes32) {
        return keccak256(abi.encode(impl, salt, chainId, c, id));
    }
    function account(address impl, bytes32 salt, uint256 chainId, address c, uint256 id) public view returns (address) {
        bytes32 h = keccak256(abi.encodePacked(bytes1(0xff), address(this), _salt(impl, salt, chainId, c, id),
            keccak256(abi.encodePacked(type(MockTBA).creationCode, abi.encode(c, id)))));
        return address(uint160(uint256(h)));
    }
    function createAccount(address impl, bytes32 salt, uint256 chainId, address c, uint256 id) external returns (address a) {
        a = account(impl, salt, chainId, c, id);
        if (a.code.length == 0) new MockTBA{salt: _salt(impl, salt, chainId, c, id)}(c, id);
    }
}

abstract contract RouteBase is Test {
    uint256 constant DAY = 1 days;
    MockToken coin;
    MockToken usdg;
    TimedStakeVaultV2 vault;
    CatPot pot;
    JazzFeeRouter router;
    MockCats cats;
    MockRegistry registry;
    address admin = makeAddr("rabby");
    address related = makeAddr("2906");
    address alice = makeAddr("alice");
    address bobby = makeAddr("bobby");

    function _setUpRoute() internal {
        vm.warp(1_000 * DAY + 3 hours);
        coin = new MockToken("JAZZ", 18);
        usdg = new MockToken("USDG", 6);
        vault = new TimedStakeVaultV2(address(coin), address(usdg));
        cats = new MockCats();
        registry = new MockRegistry();
        address[] memory rel = new address[](2);
        rel[0] = related;
        rel[1] = admin;
        pot = new CatPot(address(cats), address(registry), address(new MockTBA(address(0), 0)), bytes32(0), address(vault), rel);
        router = new JazzFeeRouter(address(vault), address(pot), admin, 6_000, 2_500, 1_000, 500);
    }

    function _route(uint256 amount) internal {
        usdg.mint(address(this), amount);
        usdg.approve(address(router), amount);
        router.fund(1, amount);
    }

    function _today() internal view returns (uint256) {
        return vm.getBlockTimestamp() / DAY;
    }

    function _toDay(uint256 d) internal {
        vm.warp(d * DAY);
    }

    function _claimCat(uint256 id) internal returns (uint256 got) {
        address w = pot.walletOf(id);
        uint256 b = usdg.balanceOf(w);
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        pot.claim(ids);
        got = usdg.balanceOf(w) - b;
    }
}

contract JazzFeeRouterTest is RouteBase {
    function setUp() public {
        _setUpRoute();
    }

    function test_sharesAndBoundsAreChecked() public {
        vm.expectRevert("Router: shares");
        new JazzFeeRouter(address(vault), address(pot), admin, 6_000, 2_500, 1_000, 400);
        vm.expectRevert("Router: bounds");
        new JazzFeeRouter(address(vault), address(pot), admin, 7_500, 1_000, 1_000, 500);
        vm.expectRevert("Router: bounds");
        new JazzFeeRouter(address(vault), address(pot), admin, 5_000, 3_500, 1_000, 500);
    }

    function test_splits60_25_10_5_withTheOperatorShareToStakersUntilASinkIsSet() public {
        _route(1_000e6);
        assertEq(vault.funded(1), 700e6, "60% plus the unset operator 10%");
        assertEq(pot.funded(1), 250e6);
        assertEq(router.qhooksOwed(address(usdg)), 50e6, "qHooks accrues until named");
        assertEq(usdg.balanceOf(address(router)), 50e6);
    }

    function test_coinFeesAllGoToStakers() public {
        coin.mint(address(this), 100e18);
        coin.approve(address(router), 100e18);
        router.fund(0, 100e18);
        assertEq(vault.funded(0), 100e18);
        assertEq(pot.funded(1), 0);
    }

    function test_aRefusingPoolKeepsItsShareOwedAndNothingReverts() public {
        vm.mockCallRevert(address(pot), abi.encodeWithSelector(CatPot.fund.selector), "no");
        _route(1_000e6);
        assertEq(router.catPotOwed(address(usdg)), 250e6);
        assertEq(vault.funded(1), 700e6, "stakers are funded regardless");
        vm.clearMockedCalls();
        router.distribute();
        assertEq(pot.funded(1), 250e6, "retried");
        assertEq(router.catPotOwed(address(usdg)), 0);
    }

    function test_pokeNeverReverts() public {
        vm.mockCallRevert(address(vault), abi.encodeWithSelector(bytes4(keccak256("poke(uint256)"))), "no");
        vm.mockCallRevert(address(pot), abi.encodeWithSelector(bytes4(keccak256("poke(uint256)"))), "no");
        router.poke(120);
    }

    function test_operatorSinkNeedsSevenDaysNotice() public {
        address sink = makeAddr("operators");
        vm.expectRevert("Router: admin");
        router.proposeOperatorSink(sink);
        vm.prank(admin);
        router.proposeOperatorSink(sink);
        vm.warp(vm.getBlockTimestamp() + 7 days - 1);
        vm.expectRevert("Router: notice");
        router.setOperatorSink();
        vm.warp(vm.getBlockTimestamp() + 1);
        router.setOperatorSink();
        assertEq(router.operatorSink(), sink);
        _route(1_000e6);
        assertEq(usdg.balanceOf(sink), 100e6);
        assertEq(vault.funded(1), 600e6);
    }

    function test_qhooksIsNamedOnceAfterNoticeAndPaidByAnyone() public {
        _route(1_000e6);
        vm.prank(admin);
        router.proposeQhooks(admin); // a proposal is public for 7 days: qHooks and anyone can see it
        vm.prank(admin);
        router.cancel(false);
        address q = makeAddr("qhooks");
        vm.prank(admin);
        router.proposeQhooks(q);
        vm.expectRevert("Router: notice");
        router.setQhooks();
        vm.warp(vm.getBlockTimestamp() + 7 days);
        router.setQhooks();
        vm.prank(admin);
        vm.expectRevert("Router: qhooks");
        router.proposeQhooks(admin); // fixed for good once named
        router.payQhooks();
        assertEq(usdg.balanceOf(q), 50e6, "the backlog");
    }

    function testFuzz_everyUnitIsRouted(uint64 a, uint64 b) public {
        _route(a);
        _route(b);
        uint256 total = uint256(a) + b;
        assertEq(vault.funded(1) + pot.funded(1) + router.qhooksOwed(address(usdg)), total);
        assertEq(router.received(address(usdg)), total);
    }
}

contract CatPotTest is RouteBase {
    function setUp() public {
        _setUpRoute();
    }

    function test_onlyTheOwnerRegistersAndRelatedPartiesCannot() public {
        cats.mint(alice, 7);
        cats.mint(related, 8);
        vm.expectRevert("CatPot: owner");
        pot.register(7);
        vm.prank(related);
        vm.expectRevert("CatPot: related");
        pot.register(8);
        vm.prank(alice);
        pot.register(7);
        vm.prank(alice);
        vm.expectRevert("CatPot: registered");
        pot.register(7);
    }

    function test_aCatHeldThroughARelatedCatsWalletCannotRegister() public {
        cats.mint(related, 1); // Cat #1 is the City's
        MockTBA cat1Wallet = new MockTBA(address(cats), 1);
        cats.mint(address(cat1Wallet), 9); // a Cat moved into Cat #1's own wallet
        assertTrue(pot.relatedRoot(address(cat1Wallet)));
        vm.prank(address(cat1Wallet));
        vm.expectRevert("CatPot: related");
        pot.register(9);
    }

    function test_earningsLandInTheCatsWalletFromActivation() public {
        cats.mint(alice, 7);
        vm.prank(alice);
        pot.register(7);
        _toDay(pot.nextEpochDay() - 1);
        _route(1_000e6); // 250 to the pot, streamed over the next epoch
        _toDay(pot.nextEpochDay() + 7);
        uint256 got = _claimCat(7);
        assertApproxEqAbs(got, 250e6, 4, "the only Cat gets the pot");
        assertEq(usdg.balanceOf(alice), 0, "paid to the Cat's wallet, not its owner");
        assertTrue(pot.walletOf(7).code.length != 0, "the Cat's wallet was deployed on claim");
    }

    function test_seniorityReachesTwoXAfterTenWeeks() public {
        cats.mint(alice, 7);
        vm.prank(alice);
        pot.register(7);
        (uint256 slot,, uint64 act,,) = pot.registration(7);
        assertEq(pot.slotWeightAt(slot, act), 10);
        assertEq(pot.slotWeightAt(slot, act + 7 days), 11);
        assertEq(pot.slotWeightAt(slot, act + 70 days), 20);
        assertEq(pot.slotWeightAt(slot, act + 700 days), 20, "capped at 2x");
    }

    function test_aCatThatChangesHandsForfeitsToStakersAndStartsOver() public {
        cats.mint(alice, 7);
        cats.mint(bobby, 8);
        vm.prank(alice);
        pot.register(7);
        vm.prank(bobby);
        pot.register(8);
        _toDay(pot.nextEpochDay() - 1);
        _route(1_000e6);
        _toDay(pot.nextEpochDay() + 3);
        cats.move(7, bobby); // alice sells Cat 7 mid-epoch without claiming
        uint256 stakersBefore = vault.funded(1);
        assertEq(_claimCat(7), 0, "the new owner cannot collect the old registration");
        assertGt(vault.funded(1) - stakersBefore, 0, "it was forfeited to stakers");
        (uint256 slot,,,,) = pot.registration(7);
        assertEq(slot, type(uint256).max, "registration cleared");
        vm.prank(bobby);
        pot.register(7); // bobby starts from day one
        (, address owner, uint64 act,,) = pot.registration(7);
        assertEq(owner, bobby);
        assertEq(act, (_today() + 2) * DAY);
    }

    function test_claimingBeforeASaleKeepsTheShareWithTheCat() public {
        cats.mint(alice, 7);
        vm.prank(alice);
        pot.register(7);
        _toDay(pot.nextEpochDay() - 1);
        _route(1_000e6);
        _toDay(pot.nextEpochDay() + 7);
        uint256 got = _claimCat(7); // anyone can claim; the USDG sits in the Cat's wallet
        cats.move(7, bobby);
        assertEq(usdg.balanceOf(pot.walletOf(7)), got, "the buyer gets the Cat with what it received");
    }

    function test_relatedOwnerForfeitsThroughForfeit() public {
        cats.mint(alice, 7);
        vm.prank(alice);
        pot.register(7);
        _toDay(pot.nextEpochDay() - 1);
        _route(1_000e6);
        _toDay(pot.nextEpochDay() + 2);
        cats.move(7, related);
        uint256[] memory ids = new uint256[](1);
        ids[0] = 7;
        uint256 before = vault.funded(1);
        pot.forfeit(ids);
        assertGt(vault.funded(1) - before, 0);
    }

    function test_onlyTheQuoteFundsThePot() public {
        vm.expectRevert("CatPot: quote only");
        pot.fund(0, 1);
    }
}

/// Random registrations, sales, claims, forfeits, routed fees and time, over a handful of Cats and owners.
contract CatPotHandler is Test {
    CatPot pot;
    JazzFeeRouter router;
    MockCats cats;
    MockToken usdg;
    address[3] owners = [address(0xA11CE), address(0xB0B), address(0xCA7)];
    address relatedParty;
    uint256[] public slots;

    constructor(CatPot p, JazzFeeRouter r, MockCats c, MockToken u, address rel) {
        (pot, router, cats, usdg, relatedParty) = (p, r, c, u, rel);
        for (uint256 id = 1; id <= 6; ++id) cats.mint(owners[id % 3], id);
    }

    function _catchUp() internal {
        while (pot.lastDay() < vm.getBlockTimestamp() / 1 days) pot.poke(120);
    }

    function register(uint256 id) external {
        _catchUp();
        id = bound(id, 1, 6);
        address o = cats.ownerOf(id);
        if (o == relatedParty) return;
        (uint256 slot, address was,,,) = pot.registration(id);
        if (slot != type(uint256).max && was == o) return;
        vm.prank(o);
        pot.register(id);
        (slot,,,,) = pot.registration(id);
        slots.push(slot);
    }

    function sell(uint256 id, uint256 to) external {
        id = bound(id, 1, 6);
        cats.move(id, to % 5 == 0 ? relatedParty : owners[to % 3]);
    }

    function claim(uint256 id) external {
        _catchUp();
        uint256[] memory ids = new uint256[](1);
        ids[0] = bound(id, 1, 6);
        pot.claim(ids);
    }

    function forfeit(uint256 id) external {
        _catchUp();
        uint256[] memory ids = new uint256[](1);
        ids[0] = bound(id, 1, 6);
        pot.forfeit(ids);
    }

    function route(uint256 amount) external {
        _catchUp();
        amount = bound(amount, 1, 1e12);
        usdg.mint(address(this), amount);
        usdg.approve(address(router), amount);
        router.fund(1, amount);
    }

    function warp(uint256 secs) external {
        vm.warp(vm.getBlockTimestamp() + bound(secs, 1, 10 days));
        _catchUp();
        pot.poke(1);
    }

    function count() external view returns (uint256) {
        return slots.length;
    }
}

contract CatPotInvariants is StdInvariant, RouteBase {
    CatPotHandler h;

    function setUp() public {
        _setUpRoute();
        h = new CatPotHandler(pot, router, cats, usdg, related);
        targetContract(address(h));
    }

    /// Every unit the pot received is held, claimed into a Cat's wallet, or forfeited to stakers.
    function invariant_conservation() public view {
        assertLe(pot.paid(1), pot.funded(1));
        assertEq(usdg.balanceOf(address(pot)), pot.funded(1) - pot.paid(1) + pot.forfeitOwed());
    }

    /// Everything registered Cats could be paid is held.
    function invariant_solvent() public view {
        uint256 q;
        for (uint256 i; i < h.count(); ++i) {
            (, uint256 e) = pot.slotEarned(h.slots(i));
            q += e;
        }
        assertLe(q + pot.forfeitOwed(), usdg.balanceOf(address(pot)));
    }

    /// The scheduled weight on the grid equals the sum of every registration's weight right now.
    function invariant_weightMatchesRegistrations() public view {
        if (pot.lastDay() != pot.lastUpdate() / 1 days) return;
        uint256 w;
        for (uint256 i; i < h.count(); ++i) w += pot.slotWeightAt(h.slots(i), pot.lastUpdate());
        assertEq(pot.totalWeight(), w);
    }

    /// The router never keeps more than qHooks' accrual and any refused deliveries (none here).
    function invariant_routerHoldsOnlyWhatIsOwed() public view {
        assertEq(usdg.balanceOf(address(router)), router.qhooksOwed(address(usdg)) + router.catPotOwed(address(usdg))
            + router.stakersOwed(address(usdg)) + router.operatorOwed(address(usdg)));
    }
}

contract TimedSplitterV2IsolationTest is RouteBase {
    MockPonsEscrowV2 pons;
    MockPonsFactoryMove factory;
    TimedSplitterV2 s;

    function setUp() public {
        _setUpRoute();
        pons = new MockPonsEscrowV2();
        factory = new MockPonsFactoryMove();
        s = new TimedSplitterV2(address(router), address(pons), address(factory), admin, 2_000, admin);
        factory.set(address(coin), address(s));
    }

    function _fee(uint256 q) internal {
        usdg.mint(address(pons), q);
        pons.creditToken(address(s), address(usdg), q);
    }

    function test_feesFlowThroughTheRouterToEveryPool() public {
        _fee(1_000e6);
        s.harvest();
        assertEq(usdg.balanceOf(admin), 800e6, "80% to the payee");
        assertEq(vault.funded(1), 140e6, "60% + 10% of the 200");
        assertEq(pot.funded(1), 50e6);
        assertEq(router.qhooksOwed(address(usdg)), 10e6);
    }

    function test_aBrokenRouterNeverHoldsUpThePayee() public {
        vm.mockCallRevert(address(router), abi.encodeWithSelector(JazzFeeRouter.fund.selector), "no");
        vm.mockCallRevert(address(router), abi.encodeWithSelector(JazzFeeRouter.poke.selector), "no");
        _fee(1_000e6);
        s.harvest();
        assertEq(usdg.balanceOf(admin), 800e6, "paid regardless");
        assertEq(s.holdersOwed(address(usdg)), 200e6, "kept for the holders");
    }

    function test_exitMovesTheRouteEvenWhenTheHarvestFails() public {
        vm.prank(admin);
        s.proposeExit(bobby);
        vm.warp(vm.getBlockTimestamp() + 7 days);
        _fee(1_000e6);
        vm.mockCallRevert(address(pons), abi.encodeWithSelector(MockPonsEscrowV2.claimToken.selector), "escrow down");
        s.exit();
        assertEq(factory.recipient(address(coin)), bobby, "the route moved anyway");
    }
}
