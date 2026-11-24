// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {StakeKitV2} from "../src/StakeKitV2.sol";
import {StakeSplitterV2, FoboKey} from "../src/StakeSplitterV2.sol";
import {QStakeModule} from "../src/vendor/qhooks/QStakeModule.sol";
import {MockToken} from "./StakeKit.t.sol";

contract MockWETH is MockToken {
    constructor() MockToken("WETH", 18) {}
    function deposit() external payable { this.mint(msg.sender, msg.value); }
}

/// Pons's escrow, both ledgers: ERC-20 credits per token, and native ETH, claimed by the recipient (sent with all gas).
contract MockPonsEscrowV2 {
    mapping(address => mapping(address => uint256)) public balanceOfToken;
    mapping(address => uint256) public balanceOf;
    function credit(address recipient) external payable { balanceOf[recipient] += msg.value; }
    function creditToken(address recipient, address token, uint256 a) external { balanceOfToken[recipient][token] += a; }
    function claimToken(address token) external {
        uint256 a = balanceOfToken[msg.sender][token];
        balanceOfToken[msg.sender][token] = 0;
        MockToken(token).transfer(msg.sender, a);
    }
    function claim() external returns (uint256 a) {
        a = balanceOf[msg.sender];
        require(a != 0, "NoBalance");
        balanceOf[msg.sender] = 0;
        (bool ok,) = msg.sender.call{value: a}("");
        require(ok, "TransferFailed");
    }
}

/// A Ripples hook: owed per quote and account, claimable by anyone for the account; reverts at zero.
contract MockRipplesHook {
    mapping(address => mapping(address => uint256)) public owed;
    mapping(address => bytes32) public poolIdOfToken;
    function launch(address token) external { poolIdOfToken[token] = keccak256(abi.encode(token)); }
    function accrue(address token, address account, uint256 a) external payable { owed[token][account] += a; }
    function claimFor(address token, address account) external returns (uint256 a) {
        a = owed[token][account];
        require(a != 0, "NothingOwed");
        owed[token][account] = 0;
        if (token == address(0)) {
            (bool ok,) = account.call{value: a}("");
            require(ok, "pay");
        } else {
            MockToken(token).transfer(account, a);
        }
    }
}

/// The FOBO hook: one creator balance per pool; claimCreator pays it, returning at zero.
contract MockFoboHook {
    mapping(bytes32 => uint256) public creatorOwed;
    mapping(bytes32 => address) public creator;
    function keyFor(address quote, address token) public view returns (FoboKey memory) { return FoboKey(quote, token, 0, 60, address(this)); }
    function _id(FoboKey memory k) internal pure returns (bytes32) { return keccak256(abi.encode(k)); }
    function accrue(address quote, address token, address c, uint256 a) external payable {
        bytes32 id = _id(keyFor(quote, token));
        creator[id] = c;
        creatorOwed[id] += a;
    }
    function claimCreator(FoboKey calldata key, address to) external {
        bytes32 id = _id(key);
        uint256 a = creatorOwed[id];
        if (a == 0) return;
        require(to == creator[id] || msg.sender == creator[id], "NotCreator");
        creatorOwed[id] = 0;
        if (key.currency0 == address(0)) {
            (bool ok,) = to.call{value: a}("");
            require(ok, "pay");
        } else {
            MockToken(key.currency0).transfer(to, a);
        }
    }
}

contract RejectsEth {}

contract StakeKitV2Test is Test {
    bytes constant DETERMINISTIC = hex"7fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffe03601600081602082378035828234f58015156039578182fd5b8082525050506014600cf3";
    address constant CITY = 0x0C0B48Beba6c89CE591b0092B1F5EA83481D2906;
    address constant ETH = address(0);

    StakeKitV2 kit;
    MockWETH weth;
    MockToken coin;
    MockToken usdg;
    MockPonsEscrowV2 pons;
    MockRipplesHook ripples;
    MockFoboHook fobo;
    address creator = makeAddr("creator");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    function setUp() public {
        vm.etch(0x4e59b44847b379578588920cA78FbF26c0B4956C, DETERMINISTIC);
        weth = new MockWETH();
        coin = new MockToken("COIN", 18);
        usdg = new MockToken("USDG", 6);
        pons = new MockPonsEscrowV2();
        ripples = new MockRipplesHook();
        fobo = new MockFoboHook();
        address[] memory r = new address[](1);
        r[0] = address(ripples);
        kit = new StakeKitV2(CITY, 1_000, address(weth), address(pons), r, address(fobo));
        ripples.launch(address(coin));
        coin.mint(alice, 1_000_000e18);
        coin.mint(bob, 1_000_000e18);
        usdg.mint(address(pons), 1e30);
        usdg.mint(address(ripples), 1e30);
        usdg.mint(address(fobo), 1e30);
        vm.deal(address(this), 1_000 ether);
    }

    function _create(address quote, uint16 bps, StakeSplitterV2.Adapter a, address target) internal returns (StakeSplitterV2 s, QStakeModule v) {
        vm.prank(creator);
        (address sp, address va) = kit.create(address(coin), quote, bps, creator, a, target);
        return (StakeSplitterV2(payable(sp)), QStakeModule(va));
    }

    function _stake(QStakeModule v, address who, uint256 amount) internal {
        vm.startPrank(who);
        coin.approve(address(v), amount);
        v.stake(amount);
        vm.stopPrank();
    }

    function test_ethCoinGetsAWethVaultAtTheMarketplaceAddress() public {
        (StakeSplitterV2 s, QStakeModule v) = _create(ETH, 2_000, StakeSplitterV2.Adapter.PONS, address(pons));
        assertEq(v.quote(), address(weth));
        assertEq(address(v), kit.vaultFor(address(coin), ETH));
        assertEq(address(v), kit.vaultFor(address(coin), address(weth)), "one vault for the coin against ETH or WETH");
        assertEq(v.builder(), CITY);
        assertEq(s.quote(), ETH);
    }

    function test_ponsEthFeesWrapToStakersAndPayTheCreatorInEth() public {
        (StakeSplitterV2 s, QStakeModule v) = _create(ETH, 2_000, StakeSplitterV2.Adapter.PONS, address(pons));
        _stake(v, alice, 100e18);
        pons.credit{value: 1 ether}(address(s));
        (,, uint256 waiting,) = s.pending();
        assertEq(waiting, 1 ether);
        uint256 before = creator.balance;
        s.harvest();
        assertEq(pons.balanceOf(address(s)), 0, "claimed");
        assertEq(weth.balanceOf(address(v)), 0.2 ether, "20% wrapped to the vault");
        assertEq(creator.balance - before, 0.8 ether, "creator paid in ETH");
        assertEq(address(s).balance, 0);
        vm.warp(block.timestamp + 1 days + 1);
        vm.prank(alice);
        (, uint256 q) = v.claim();
        assertApproxEqAbs(q, 0.18 ether, 1e6, "alice earns the stream less the 10% builder share");
        v.claimBuilder();
        assertEq(weth.balanceOf(CITY), 0.02 ether);
    }

    function test_ponsErc20PairStillWorks() public {
        (StakeSplitterV2 s, QStakeModule v) = _create(address(usdg), 3_000, StakeSplitterV2.Adapter.PONS, address(pons));
        pons.creditToken(address(s), address(usdg), 100e6);
        s.harvest();
        assertEq(usdg.balanceOf(address(v)), 30e6);
        assertEq(usdg.balanceOf(creator), 70e6);
    }

    function test_ripplesEthClaimForPaysTheSplitter() public {
        (StakeSplitterV2 s, QStakeModule v) = _create(ETH, 2_500, StakeSplitterV2.Adapter.RIPPLES, address(ripples));
        vm.deal(address(ripples), 2 ether);
        ripples.accrue(ETH, address(s), 2 ether);
        (,, uint256 waiting,) = s.pending();
        assertEq(waiting, 2 ether);
        s.harvest();
        assertEq(weth.balanceOf(address(v)), 0.5 ether);
        assertEq(creator.balance, 1.5 ether);
        s.harvest(); // nothing owed: no NothingOwed revert
    }

    function test_ripplesStockQuote() public {
        (StakeSplitterV2 s, QStakeModule v) = _create(address(usdg), 5_000, StakeSplitterV2.Adapter.RIPPLES, address(ripples));
        ripples.accrue(address(usdg), address(s), 10e6);
        s.harvest();
        assertEq(usdg.balanceOf(address(v)), 5e6);
    }

    function test_foboEthClaimCreatorAndItsKeeperPushingInBetween() public {
        (StakeSplitterV2 s, QStakeModule v) = _create(ETH, 2_000, StakeSplitterV2.Adapter.FOBO, address(fobo));
        FoboKey memory k = s.foboKey();
        assertEq(k.currency0, ETH); assertEq(k.currency1, address(coin)); assertEq(k.tickSpacing, 60); assertEq(k.hooks, address(fobo));
        vm.deal(address(fobo), 3 ether);
        fobo.accrue(ETH, address(coin), address(s), 1 ether);
        fobo.claimCreator(k, address(s)); // FOBO's keeper pays the creator (the splitter) on its own
        fobo.accrue(ETH, address(coin), address(s), 1 ether);
        s.harvest(); // the pushed ETH and the claimed ETH split the same way
        assertEq(weth.balanceOf(address(v)), 0.4 ether);
        assertEq(creator.balance, 1.6 ether);
        s.harvest(); // zero: returns quietly
    }

    function test_pushModeTakesPlainEthAndTokens() public {
        (StakeSplitterV2 s, QStakeModule v) = _create(ETH, 1_000, StakeSplitterV2.Adapter.PUSH, address(0));
        (bool ok,) = address(s).call{value: 1 ether}("");
        assertTrue(ok);
        coin.mint(address(s), 100e18);
        s.harvest();
        assertEq(weth.balanceOf(address(v)), 0.1 ether);
        assertEq(coin.balanceOf(creator), 90e18);
        assertEq(v.totalStaked(), 0, "coin income is never counted as stake");
    }

    function test_payeeThatRejectsEthStaysOwedAndHoldersStillPaid() public {
        RejectsEth r = new RejectsEth();
        vm.prank(creator);
        (address sp, address va) = kit.create(address(coin), ETH, 2_000, address(r), StakeSplitterV2.Adapter.PUSH, address(0));
        StakeSplitterV2 s = StakeSplitterV2(payable(sp));
        (bool ok,) = sp.call{value: 1 ether}("");
        assertTrue(ok);
        s.harvest();
        assertEq(weth.balanceOf(va), 0.2 ether);
        assertEq(s.payeeOwed(ETH), 0.8 ether);
        (ok,) = sp.call{value: 1 ether}("");
        s.harvest();
        assertEq(weth.balanceOf(va), 0.4 ether, "owed ETH is never re-split");
        assertEq(s.payeeOwed(ETH), 1.6 ether);
        vm.prank(address(r));
        s.setPayee(bob);
        s.harvest();
        assertEq(bob.balance, 1.6 ether);
        assertEq(s.payeeOwed(ETH), 0);
    }

    function test_allowlistIsEnforced() public {
        vm.expectRevert("StakeKit: escrow");
        kit.create(address(coin), ETH, 1_000, creator, StakeSplitterV2.Adapter.PONS, address(0xBEEF));
        vm.expectRevert("StakeKit: ripples");
        kit.create(address(coin), ETH, 1_000, creator, StakeSplitterV2.Adapter.RIPPLES, address(0xBEEF));
        MockToken other = new MockToken("OTHER", 18);
        vm.expectRevert("StakeKit: ripples");
        kit.create(address(other), ETH, 1_000, creator, StakeSplitterV2.Adapter.RIPPLES, address(ripples));
        vm.expectRevert("StakeKit: fobo");
        kit.create(address(coin), ETH, 1_000, creator, StakeSplitterV2.Adapter.FOBO, address(0xBEEF));
        vm.expectRevert("StakeKit: target");
        kit.create(address(coin), ETH, 1_000, creator, StakeSplitterV2.Adapter.PUSH, address(pons));
        vm.expectRevert("Splitter: share");
        kit.create(address(coin), ETH, 0, creator, StakeSplitterV2.Adapter.PUSH, address(0));
    }

    function test_justInTimeStakerEarnsAlmostNothingOnEth() public {
        (StakeSplitterV2 s, QStakeModule v) = _create(ETH, 10_000, StakeSplitterV2.Adapter.PUSH, address(0));
        _stake(v, alice, 100e18);
        vm.warp(block.timestamp + 1 days);
        _stake(v, bob, 100e18);
        (bool ok,) = address(s).call{value: 10 ether}("");
        assertTrue(ok);
        s.harvest();
        vm.warp(block.timestamp + 60);
        vm.prank(bob);
        (, uint256 q) = v.claim();
        assertLt(q, 0.01 ether, "under 0.01 of 9 ETH streamed");
    }

    /// Every wei that arrives is split exactly: the stakers' part reaches the vault as WETH, the rest the payee as ETH.
    function testFuzz_ethSplitConservesEveryWei(uint16 bps, uint64[4] memory fees) public {
        bps = uint16(bound(bps, 1, 10_000));
        (StakeSplitterV2 s, QStakeModule v) = _create(ETH, bps, StakeSplitterV2.Adapter.PONS, address(pons));
        uint256 total;
        uint256 before = creator.balance;
        for (uint256 i; i < fees.length; ++i) {
            if (fees[i] == 0) continue;
            pons.credit{value: fees[i]}(address(s));
            total += fees[i];
            s.harvest();
        }
        assertEq(s.received(ETH), total);
        assertEq(weth.balanceOf(address(v)) + (creator.balance - before), total);
        assertEq(weth.balanceOf(address(v)), s.toHolders(ETH));
        assertEq(address(s).balance, 0);
    }

    /// Stakers and the builder together never take more than the vault received.
    function testFuzz_ethVaultPaysNoMoreThanItReceived(uint64 fee, uint64 a, uint64 b, uint32 gap) public {
        a = uint64(bound(a, 1, type(uint64).max));
        b = uint64(bound(b, 1, type(uint64).max));
        (StakeSplitterV2 s, QStakeModule v) = _create(ETH, 4_000, StakeSplitterV2.Adapter.PUSH, address(0));
        _stake(v, alice, a);
        (bool ok,) = address(s).call{value: fee}("");
        assertTrue(ok);
        s.harvest();
        vm.warp(block.timestamp + bound(gap, 0, 2 days));
        _stake(v, bob, b);
        vm.warp(block.timestamp + 2 days);
        vm.prank(alice);
        (, uint256 qa) = v.claim();
        vm.prank(bob);
        (, uint256 qb) = v.claim();
        try v.claimBuilder() {} catch {}
        assertLe(qa + qb + weth.balanceOf(CITY), s.toHolders(ETH));
    }

    receive() external payable {}
}
