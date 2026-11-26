// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {JazzFlywheelSplitter, JazzLiquidityLock, PoolKeyW, IPoolManagerW} from "../src/JazzFlywheel.sol";

interface IERC20Y {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
}

interface IPonsAdminY {
    function setCreatorFeeRecipient(address token, address recipient) external;
    function executeCreatorFeeRecipientChange(address token) external;
    function transferCreatorFeeRecipient(address token, address recipient) external;
    function getLaunchedToken(address token)
        external
        view
        returns (address, address, address, address, address, uint256, uint256, uint256, uint256, uint256, uint256, uint256, uint256, uint256, uint256);
}

interface IEscrowY {
    function balanceOfToken(address recipient, address token) external view returns (uint256);
}


/// The flywheel against live Robinhood Chain, forked: Pons hands $JAZZ's fee stream back to 2906 (the filed takeover),
/// 2906 points it at the splitter, a trade pays the creator fee, anyone harvests, and the liquidity leg locks liquidity.
/// Run: forge test --match-contract JazzFlywheelFork --fork-url https://rpc.mainnet.chain.robinhood.com -vv
contract JazzFlywheelFork is Test {
    address constant FACTORY = 0x7eD598BcEf8bd9Edd8C97A195C6d13f40801EC7e;
    address constant PONS_OWNER = 0x263ed295dAFaE1d9AAdD6E56c4B6F9f38eE019Dd;
    address constant ESCROW = 0xd3AFEB2a57f70eF218Aa82451c51B2fb0416Ac9e;
    address constant PM = 0x8366a39CC670B4001A1121B8F6A443A643e40951;
    address constant JAZZ = 0x1f243c6638a6BEcd787f326b240227687A3835Bc;
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address constant CITY = 0x0C0B48Beba6c89CE591b0092B1F5EA83481D2906;
    address constant FEE_FLOW = 0x338363c90595b8a35539c5F232108Cb4090f0d8e; // live JazzFeeFlow
    address constant SEASON_POOL = 0x9b35A148B9441Bd54c986c4B9e16ddA1715C2933;

    address jobs = makeAddr("cityJobsPool");
    JazzLiquidityLock lock;
    JazzFlywheelSplitter s;

    function setUp() public {
        if (block.chainid != 4663) vm.skip(true);
        lock = new JazzLiquidityLock();
        s = new JazzFlywheelSplitter(ESCROW, USDG, JAZZ, CITY, jobs, FEE_FLOW, SEASON_POOL, address(lock));
    }

    function _fund(address token, address to, uint256 amt) internal {
        vm.prank(PM);
        IERC20Y(token).transfer(to, amt);
    }

    function _bal(address t, address w) internal view returns (uint256) {
        return IERC20Y(t).balanceOf(w);
    }

    function _recipient() internal view returns (address r) {
        (,,, r,,,,,,,,,,,) = IPonsAdminY(FACTORY).getLaunchedToken(JAZZ);
    }

    function _takeover() internal {
        if (_recipient() != CITY) {
            vm.prank(PONS_OWNER);
            IPonsAdminY(FACTORY).setCreatorFeeRecipient(JAZZ, CITY);
            vm.warp(vm.getBlockTimestamp() + 3 days + 1);
            IPonsAdminY(FACTORY).executeCreatorFeeRecipientChange(JAZZ);
        }
        assertEq(_recipient(), CITY, "Pons handed the stream back to 2906");
        vm.prank(CITY);
        IPonsAdminY(FACTORY).transferCreatorFeeRecipient(JAZZ, address(s));
        assertEq(_recipient(), address(s), "2906 pointed it at the flywheel");
    }

    function test_takeover_ponsTo2906_then2906ToFlywheel() public {
        _takeover();
        // Pons's own keeper sweeps pools into the escrow (its sweeper EOA, behind a guard that refuses on a fork), so
        // the claim path is proven on real credited fees below.
    }

    /// Real credited fees: the live StakeKit splitter has USDG credited and unclaimed at Pons's escrow. Put the
    /// flywheel's code at that address (same escrow, same claimToken) and harvest: the escrow pays, the legs split.
    function test_escrowClaimPath_onRealCreditedFees() public {
        address live = 0x6cF1456958a7853b4E9114e08b723745fCD857A2;
        uint256 credited = IEscrowY(ESCROW).balanceOfToken(live, USDG);
        assertGt(credited, 0, "the live splitter has fees waiting at the escrow");
        vm.etch(live, address(s).code);
        vm.store(live, bytes32(uint256(1)), bytes32(0)); // the flywheel's reentrancy flag slot
        uint256 held = _bal(USDG, live);
        uint256 total = credited + held;
        uint256[5] memory before = [_bal(USDG, CITY), _bal(USDG, jobs), _bal(USDG, FEE_FLOW), _bal(USDG, SEASON_POOL), _bal(USDG, address(lock))];
        JazzFlywheelSplitter(payable(live)).harvest();
        assertEq(IEscrowY(ESCROW).balanceOfToken(live, USDG), 0, "claimed from the escrow");
        uint256[5] memory got = [
            _bal(USDG, CITY) - before[0],
            _bal(USDG, jobs) - before[1],
            _bal(USDG, FEE_FLOW) - before[2],
            _bal(USDG, SEASON_POOL) - before[3],
            _bal(USDG, address(lock)) - before[4]
        ];
        console2.log("real credited USDG (micro) split", total);
        assertEq(got[1], total * 700 / 10_000, "7% City Jobs Pool");
        assertEq(got[2], total * 600 / 10_000, "6% JazzFeeFlow");
        assertEq(got[3], total * 500 / 10_000, "5% Season Pool");
        assertEq(got[4], total * 200 / 10_000, "2% liquidity lock");
        assertEq(got[0] + got[1] + got[2] + got[3] + got[4], total, "80% + dust to 2906");
    }

    function test_pushedAssetsSplitToo_ethSkipsLiquidity() public {
        _fund(USDG, address(s), 10_000e6);
        _fund(JAZZ, address(s), 1_000_000e18);
        vm.deal(address(s), 1 ether);
        uint256 flowEth = FEE_FLOW.balance;
        s.harvest();
        assertEq(_bal(USDG, jobs), 700e6);
        assertEq(_bal(USDG, SEASON_POOL) >= 500e6, true);
        assertEq(_bal(JAZZ, address(lock)), 20_000e18, "2% of $JAZZ to the lock");
        assertEq(address(lock).balance, 0, "no ETH to the lock");
        assertEq(FEE_FLOW.balance - flowEth, 0.08 ether, "ETH: 6% + the 2% liquidity share to the fee flow");
        (uint256 c, uint256 j, uint256 f, uint256 se, uint256 l) = s.paid(USDG);
        assertEq(c + j + f + se + l, 10_000e6);
    }

    function test_harvestWithNothingIsANoOp() public {
        s.harvest();
        (uint256 u, uint256 j, uint256 e) = s.pending();
        assertEq(u + j + e, 0);
    }

    function test_noOwnerNoExit() public {
        bytes4[5] memory sels = [
            bytes4(keccak256("owner()")),
            bytes4(keccak256("withdraw(address)")),
            bytes4(keccak256("transferCreatorFeeRecipient(address,address)")),
            bytes4(keccak256("setRecipients(address,address,address,address,address)")),
            bytes4(keccak256("removeLiquidity()"))
        ];
        for (uint256 i; i < sels.length; i++) {
            (bool ok1,) = address(s).call(abi.encodeWithSelector(sels[i], address(this), address(this)));
            (bool ok2,) = address(lock).call(abi.encodeWithSelector(sels[i], address(this), address(this)));
            assertFalse(ok1 || ok2, "no such function");
        }
    }

    function _positionLiquidity(int24 lo, int24 hi, bytes32 salt) internal view returns (uint128) {
        bytes32 state = keccak256(abi.encode(lock.POOL_ID(), uint256(6)));
        bytes32 key = keccak256(abi.encodePacked(address(lock), lo, hi, salt));
        bytes32 slot = keccak256(abi.encode(key, bytes32(uint256(state) + 6)));
        return uint128(uint256(IPoolManagerW(PM).extsload(slot)));
    }

    function test_liquidityLock_locksBothSides_onceADay() public {
        _fund(USDG, address(lock), 300e6);
        _fund(JAZZ, address(lock), 2_000_000e18);
        int24 tick = lock.currentTick();
        vm.recordLogs();
        lock.addLiquidity();
        assertLt(_bal(USDG, address(lock)), 1e6, "USDG placed (0.1% dust kept)");
        assertLt(_bal(JAZZ, address(lock)), 2_100e18, "$JAZZ placed (0.1% dust kept)");
        assertGt(lock.usdgLocked(), 299e6);
        assertGt(lock.jazzLocked(), 1_990_000e18);
        // positions owned by the lock, either side of the price
        int24 below = tick >= 0 ? (tick / 200) * 200 : ((tick - 199) / 200) * 200;
        if (below == tick) below -= 200;
        int24 above = below + 200;
        if (above <= tick) above += 200;
        assertGt(_positionLiquidity(below - 46_000, below, bytes32(0)), 0, "USDG range below the price");
        assertGt(_positionLiquidity(above, above + 46_000, bytes32(0)), 0, "$JAZZ range above the price");
        vm.expectRevert(JazzLiquidityLock.TooSoon.selector);
        lock.addLiquidity();
        _fund(USDG, address(lock), 50e6);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        lock.addLiquidity();
        assertEq(lock.adds(), 2);
    }

    function test_liquidityLock_callbackOnlyFromPoolManager() public {
        vm.expectRevert(JazzLiquidityLock.NotPoolManager.selector);
        lock.unlockCallback(abi.encode(uint256(1), uint256(0)));
        vm.prank(PM);
        vm.expectRevert(JazzLiquidityLock.NotPoolManager.selector);
        lock.unlockCallback(abi.encode(uint256(1), uint256(0)));
    }

    function test_flywheelEndToEnd_feeFlowAuctionsWhatTheSplitterSent() public {
        _fund(USDG, address(s), 10_000e6);
        s.harvest();
        uint256 basket = _bal(USDG, FEE_FLOW);
        assertGe(basket, 600e6);
        // a bidder burns $JAZZ for the basket the flywheel filled
        address bidder = makeAddr("bidder");
        _fund(JAZZ, bidder, 5_000_000e18);
        (bool ok, bytes memory r) = FEE_FLOW.staticcall(abi.encodeWithSignature("getSlot0()"));
        assertTrue(ok);
        (uint16 epoch,,) = abi.decode(r, (uint16, uint256, uint256));
        (, bytes memory p) = FEE_FLOW.staticcall(abi.encodeWithSignature("getPrice()"));
        uint256 price = abi.decode(p, (uint256));
        vm.startPrank(bidder);
        (ok,) = JAZZ.call(abi.encodeWithSignature("approve(address,uint256)", FEE_FLOW, price));
        address[] memory assets = new address[](1);
        assets[0] = USDG;
        (ok,) = FEE_FLOW.call(abi.encodeWithSignature("buy(address[],address,uint16,uint256,uint256)", assets, bidder, epoch, block.timestamp, price));
        vm.stopPrank();
        assertTrue(ok, "bid cleared");
        assertEq(_bal(USDG, bidder), basket);
    }
}
