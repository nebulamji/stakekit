// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {StakeKit} from "../src/StakeKit.sol";
import {StakeSplitter} from "../src/StakeSplitter.sol";
import {QStakeModule} from "../src/vendor/qhooks/QStakeModule.sol";

contract MockToken {
    string public symbol;
    uint8 public decimals;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    mapping(address => bool) public blocked; // a receiver that cannot take this token (an issuer's hold)

    constructor(string memory s, uint8 d) { symbol = s; decimals = d; }
    function mint(address to, uint256 a) external { balanceOf[to] += a; }
    function block_(address who, bool b) external { blocked[who] = b; }
    function approve(address s, uint256 a) external returns (bool) { allowance[msg.sender][s] = a; return true; }
    function transfer(address to, uint256 a) external returns (bool) { return _move(msg.sender, to, a); }
    function transferFrom(address f, address to, uint256 a) external returns (bool) {
        allowance[f][msg.sender] -= a;
        return _move(f, to, a);
    }
    function _move(address f, address to, uint256 a) private returns (bool) {
        require(!blocked[to], "blocked");
        balanceOf[f] -= a;
        balanceOf[to] += a;
        return true;
    }
}

/// Pons's escrow as the splitter sees it: credits per recipient, claimed by the recipient itself.
contract MockEscrow {
    mapping(address => mapping(address => uint256)) public balanceOfToken;
    function credit(address recipient, address token, uint256 a) external { balanceOfToken[recipient][token] += a; }
    function claimToken(address token) external {
        uint256 a = balanceOfToken[msg.sender][token];
        balanceOfToken[msg.sender][token] = 0;
        MockToken(token).transfer(msg.sender, a);
    }
}

contract StakeKitTest is Test {
    // The deterministic deployer's runtime (Arachnid's CREATE2 proxy), present at this address on Robinhood Chain.
    bytes constant DETERMINISTIC = hex"7fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffe03601600081602082378035828234f58015156039578182fd5b8082525050506014600cf3";
    address constant CITY = 0x0C0B48Beba6c89CE591b0092B1F5EA83481D2906;

    StakeKit kit;
    MockToken coin;
    MockToken usdg;
    MockEscrow escrow;
    address creator = makeAddr("creator");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    function setUp() public {
        vm.etch(0x4e59b44847b379578588920cA78FbF26c0B4956C, DETERMINISTIC);
        coin = new MockToken("COIN", 18);
        usdg = new MockToken("USDG", 6);
        escrow = new MockEscrow();
        kit = new StakeKit(CITY, 1_000, address(escrow));
        usdg.mint(address(escrow), 1e30);
        coin.mint(alice, 1_000_000e18);
        coin.mint(bob, 1_000_000e18);
    }

    function _create(uint16 bps, bool pons) internal returns (StakeSplitter s, QStakeModule v) {
        vm.prank(creator);
        (address sp, address va) = kit.create(address(coin), address(usdg), bps, creator, pons);
        return (StakeSplitter(sp), QStakeModule(va));
    }

    function _stake(QStakeModule v, address who, uint256 a) internal {
        vm.startPrank(who);
        coin.approve(address(v), a);
        v.stake(a);
        vm.stopPrank();
    }

    function test_vaultIsQHooksModuleAtItsMarketplaceAddress() public {
        (, QStakeModule v) = _create(2_500, false);
        assertEq(address(v), kit.vaultFor(address(coin), address(usdg)));
        assertEq(v.token(), address(coin));
        assertEq(v.quote(), address(usdg));
        assertEq(v.builder(), CITY);
        assertEq(v.builderBps(), 1_000);
        assertEq(keccak256(type(QStakeModule).creationCode), kit.QSTAKE_CREATION_HASH());
        bytes32 h = keccak256(abi.encodePacked(bytes1(0xff), kit.DEPLOYER(), kit.MODULE_SALT(),
            keccak256(bytes.concat(type(QStakeModule).creationCode, abi.encode(address(coin), address(usdg), CITY, uint16(1_000))))));
        assertEq(address(v), address(uint160(uint256(h))));
    }

    function test_deployVaultTwiceReturnsTheSameVault() public {
        address a = kit.deployVault(address(coin), address(usdg));
        address b = kit.deployVault(address(coin), address(usdg));
        assertEq(a, b);
    }

    function test_pushedFeesSplitStreamToStakersAndPayTheFeeToTheCity() public {
        (StakeSplitter s, QStakeModule v) = _create(2_500, false);
        _stake(v, alice, 100e18);
        usdg.mint(address(s), 1_000e6); // a launchpad that pays its recipient by transfer
        s.harvest();
        assertEq(usdg.balanceOf(creator), 750e6, "payee gets 75%");
        assertEq(s.toHolders(address(usdg)), 250e6, "stakers get 25%");
        vm.warp(block.timestamp + 1 days + 1);
        vm.prank(alice);
        (, uint256 q) = v.claim();
        assertApproxEqAbs(q, 225e6, 2, "alice earns the 25% less the 10% builder share");
        v.claimBuilder();
        assertEq(usdg.balanceOf(CITY), 25e6, "the city's 10% of what the vault received");
    }

    function test_ponsEscrowIsClaimedBySplitter() public {
        (StakeSplitter s, QStakeModule v) = _create(3_000, true);
        _stake(v, alice, 1e18);
        escrow.credit(address(s), address(usdg), 400e6);
        (,, uint256 inEscrow,) = s.pending();
        assertEq(inEscrow, 400e6);
        s.harvest();
        assertEq(escrow.balanceOfToken(address(s), address(usdg)), 0);
        assertEq(usdg.balanceOf(address(v)), 120e6);
        assertEq(usdg.balanceOf(creator), 280e6);
    }

    function test_coinFeesAreSharedToo() public {
        (StakeSplitter s, QStakeModule v) = _create(5_000, false);
        _stake(v, alice, 10e18);
        coin.mint(address(s), 100e18);
        s.harvest();
        assertEq(coin.balanceOf(creator), 50e18);
        assertEq(v.totalStaked(), 10e18, "income in the coin is never counted as stake");
        vm.warp(block.timestamp + 2 days);
        vm.prank(alice);
        (uint256 t,) = v.claim();
        assertApproxEqAbs(t, 45e18, 1e6);
    }

    function test_payeeThatCannotReceiveKeepsItsPartOwedAndHoldersStillPaid() public {
        (StakeSplitter s, QStakeModule v) = _create(2_000, false);
        usdg.block_(creator, true);
        usdg.mint(address(s), 100e6);
        s.harvest();
        assertEq(usdg.balanceOf(address(v)), 20e6);
        assertEq(s.payeeOwed(address(usdg)), 80e6);
        usdg.mint(address(s), 100e6);
        s.harvest();
        assertEq(usdg.balanceOf(address(v)), 40e6, "owed part is never re-split");
        assertEq(s.payeeOwed(address(usdg)), 160e6);
        usdg.block_(creator, false);
        s.harvest();
        assertEq(usdg.balanceOf(creator), 160e6);
        assertEq(s.payeeOwed(address(usdg)), 0);
    }

    function test_onlyPayeeMovesPayeeAndHoldersShareCannotBeReached() public {
        (StakeSplitter s,) = _create(2_000, false);
        vm.expectRevert("Splitter: payee");
        vm.prank(alice);
        s.setPayee(alice);
        vm.prank(creator);
        s.setPayee(bob);
        usdg.mint(address(s), 10e6);
        s.harvest();
        assertEq(usdg.balanceOf(bob), 8e6);
        assertEq(s.HOLDER_BPS(), 2_000);
    }

    function test_shareBoundsAndEscrowRules() public {
        vm.expectRevert("Splitter: share");
        kit.create(address(coin), address(usdg), 0, creator, false);
        vm.expectRevert("Splitter: share");
        kit.create(address(coin), address(usdg), 10_001, creator, false);
        StakeKit pushOnly = new StakeKit(CITY, 1_000, address(0));
        vm.expectRevert("StakeKit: escrow");
        pushOnly.create(address(coin), address(usdg), 1_000, creator, true);
        vm.expectRevert("StakeKit: fee");
        new StakeKit(CITY, 1_001, address(0));
        vm.expectRevert("StakeKit: fee");
        new StakeKit(address(0), 100, address(0));
    }

    function test_justInTimeStakerEarnsAlmostNothing() public {
        (StakeSplitter s, QStakeModule v) = _create(10_000, false);
        _stake(v, alice, 100e18);
        vm.warp(block.timestamp + 1 days);
        _stake(v, bob, 100e18); // bob stakes right before the payout
        usdg.mint(address(s), 1_000e6);
        s.harvest();
        vm.warp(block.timestamp + 60);
        vm.startPrank(bob);
        (, uint256 q) = v.claim();
        v.unstake(100e18);
        vm.stopPrank();
        assertLt(q, 1e6, "under 1 USDG of 900 streamed");
    }

    function test_harvestWithNothingNewDoesNothing() public {
        (StakeSplitter s, QStakeModule v) = _create(2_000, true);
        s.harvest();
        assertEq(usdg.balanceOf(address(v)), 0);
        assertEq(kit.splitterCount(), 1);
    }

    /// Payout invariant: everything that arrives is split exactly; stakers' part reaches the vault, payee's part the
    /// payee; nothing is created or lost, across many harvests.
    function testFuzz_splitConservesEveryUnit(uint16 bps, uint96[5] memory fees) public {
        bps = uint16(bound(bps, 1, 10_000));
        (StakeSplitter s, QStakeModule v) = _create(bps, false);
        uint256 total;
        for (uint256 i; i < fees.length; ++i) {
            usdg.mint(address(s), fees[i]);
            total += fees[i];
            s.harvest();
        }
        assertEq(s.received(address(usdg)), total);
        assertEq(usdg.balanceOf(address(v)) + usdg.balanceOf(creator), total);
        assertEq(usdg.balanceOf(address(v)), s.toHolders(address(usdg)));
        assertLe(s.toHolders(address(usdg)), total * bps / 10_000);
        assertEq(usdg.balanceOf(address(s)), 0);
    }

    /// Stakers and the builder together never take more than the vault received.
    function testFuzz_vaultPaysNoMoreThanItReceived(uint96 fee, uint64 a, uint64 b, uint32 gap) public {
        a = uint64(bound(a, 1, type(uint64).max));
        b = uint64(bound(b, 1, type(uint64).max));
        (StakeSplitter s, QStakeModule v) = _create(4_000, false);
        _stake(v, alice, a);
        usdg.mint(address(s), fee);
        s.harvest();
        vm.warp(block.timestamp + bound(gap, 0, 2 days));
        _stake(v, bob, b);
        vm.warp(block.timestamp + 2 days);
        vm.prank(alice);
        (, uint256 qa) = v.claim();
        vm.prank(bob);
        (, uint256 qb) = v.claim();
        if (v.builderBps() != 0 && (usdg.balanceOf(address(v)) > 0)) {
            try v.claimBuilder() {} catch {}
        }
        assertLe(qa + qb + usdg.balanceOf(CITY), s.toHolders(address(usdg)));
    }
}
