// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {JazzSmartBurner, IPoolManagerJ, IERC20J, PoolKey, SwapParams} from "../src/JazzSmartBurner.sol";

/// Moves the live $JAZZ/USDG pool on the fork (a sandwicher's front-run).
contract Mover {
    IPoolManagerJ constant PM = IPoolManagerJ(0x8366a39CC670B4001A1121B8F6A443A643e40951);
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address constant JAZZ = 0x1f243c6638a6BEcd787f326b240227687A3835Bc;
    address constant MEME_HOOK = 0xE5e702641Ea86F4ae6cC3cDaeD2B886f976Be044;

    function buyJazz(uint256 usdgIn) external {
        PM.unlock(abi.encode(usdgIn));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        uint256 amt = abi.decode(data, (uint256));
        int256 d = PM.swap(
            PoolKey(JAZZ, USDG, 0, 200, MEME_HOOK),
            SwapParams(false, -int256(amt), 1461446703485210103287273052203988822378723970342 - 1),
            ""
        );
        PM.sync(USDG);
        IERC20J(USDG).transfer(address(PM), amt);
        PM.settle();
        PM.take(JAZZ, address(this), uint256(int256(int128(d >> 128))));
        return "";
    }
}

/// The burner against the live Robinhood Chain pools, forked. Nothing is broadcast.
/// Run: forge test --match-contract JazzSmartBurnerFork --fork-url https://rpc.mainnet.chain.robinhood.com -vv
contract JazzSmartBurnerFork is Test {
    IPoolManagerJ constant PM = IPoolManagerJ(0x8366a39CC670B4001A1121B8F6A443A643e40951);
    address constant BULL = 0x30768B5482e5dd8a2487cE0BE61E01fA03Af37ff;
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address constant JAZZ = 0x1f243c6638a6BEcd787f326b240227687A3835Bc;
    address constant DEAD = 0x000000000000000000000000000000000000dEaD;
    address constant CITY = 0x0C0B48Beba6c89CE591b0092B1F5EA83481D2906;

    JazzSmartBurner b;
    address keeper = makeAddr("keeper");

    function setUp() public {
        if (block.chainid != 4663) vm.skip(true);
        b = new JazzSmartBurner(CITY, 100e6, 200);
    }

    function _fund(address token, address to, uint256 amt) internal {
        vm.prank(address(PM));
        IERC20J(token).transfer(to, amt);
    }

    function _step(uint256 secs) internal {
        vm.warp(vm.getBlockTimestamp() + secs);
        vm.roll(vm.getBlockNumber() + 1);
    }

    function _warmup() internal {
        for (uint256 i; i < 5; i++) {
            _step(10 minutes);
            b.poke();
        }
    }

    function _bal(address token, address who) internal view returns (uint256) {
        return IERC20J(token).balanceOf(who);
    }

    function _selector(bytes memory err) internal pure returns (bytes4 s) {
        assembly {
            s := mload(add(err, 32))
        }
    }

    function test_poolKeysAreTheLivePools() public view {
        bytes32[3] memory ids = [b.BULL_ETH_ID(), b.ETH_USDG_ID(), b.JAZZ_USDG_ID()];
        for (uint8 h; h < 3; h++) {
            (PoolKey memory k,) = b.hop(h);
            assertEq(keccak256(abi.encode(k)), ids[h], "pool key hashes to the live pool id");
            uint256 s0 = uint256(PM.extsload(keccak256(abi.encode(ids[h], uint256(6)))));
            assertGt(s0 & ((1 << 160) - 1), 0, "pool initialized");
        }
    }

    function test_tickMathMatchesUniswap() public view {
        assertEq(b.getSqrtPriceAtTick(0), 2 ** 96);
        assertEq(b.getSqrtPriceAtTick(-887272), 4295128739);
        assertEq(b.getSqrtPriceAtTick(887272), 1461446703485210103287273052203988822378723970342);
        bytes32[3] memory ids = [b.BULL_ETH_ID(), b.ETH_USDG_ID(), b.JAZZ_USDG_ID()];
        for (uint8 h; h < 3; h++) {
            uint256 s0 = uint256(PM.extsload(keccak256(abi.encode(ids[h], uint256(6)))));
            uint160 sp = uint160(s0 & ((1 << 160) - 1));
            int24 tick = int24(int256(s0 >> 160));
            assertLe(b.getSqrtPriceAtTick(tick), sp, "price at tick <= pool price");
            assertGt(b.getSqrtPriceAtTick(int256(tick) + 1), sp, "price at tick+1 > pool price");
        }
    }

    function test_noTransferTaxOnRouteTokens() public {
        address x = makeAddr("x");
        _fund(BULL, x, 1_000e18);
        _fund(JAZZ, x, 1_000e18);
        _fund(USDG, x, 1_000e6);
        assertEq(_bal(BULL, x), 1_000e18);
        assertEq(_bal(JAZZ, x), 1_000e18);
        assertEq(_bal(USDG, x), 1_000e6);
    }

    function test_burnBull_byAnyone_paysTip_burnsAll() public {
        _warmup();
        _fund(BULL, address(b), 10_000_000e18);
        (uint256 amount, uint256 tip, uint256 minOut, int24 twap,) = b.preview(BULL);
        uint256 dead0 = _bal(JAZZ, DEAD);
        vm.prank(keeper);
        uint256 burned = b.burn(BULL);
        assertEq(_bal(JAZZ, DEAD) - dead0, burned, "every $JAZZ went to the dead address");
        assertEq(_bal(JAZZ, address(b)), 0);
        assertEq(_bal(BULL, keeper), tip, "caller got the 0.5% tip in BULL");
        assertEq(tip, amount * 50 / 10_000);
        assertEq(_bal(BULL, address(b)), 10_000_000e18 - amount, "one lot only");
        assertGe(burned, minOut);
        assertEq(b.totalBurned(), burned);
        console2.log("BULL lot", amount / 1e18);
        console2.log("twap tick", int256(twap));
        console2.log("burned JAZZ", burned / 1e18);
        console2.log("margin over min-out (bps)", (burned - minOut) * 10_000 / minOut);
    }

    function test_burnUsdg_prizeLeftovers() public {
        _warmup();
        _fund(USDG, address(b), 250e6);
        uint256 dead0 = _bal(JAZZ, DEAD);
        (, , uint256 minOut,,) = b.preview(USDG);
        uint256 burned = b.burn(USDG);
        assertEq(_bal(USDG, address(b)), 150e6, "one 100 USDG lot");
        assertEq(_bal(JAZZ, DEAD) - dead0, burned);
        console2.log("USDG 99.5 -> JAZZ", burned / 1e18);
        console2.log("margin over min-out (bps)", (burned - minOut) * 10_000 / minOut);
    }

    function test_burnEth_prizeLeftovers() public {
        _warmup();
        vm.deal(address(b), 1 ether);
        uint256 dead0 = _bal(JAZZ, DEAD);
        (uint256 amount,, uint256 minOut,,) = b.preview(address(0));
        vm.prank(keeper);
        uint256 burned = b.burn(address(0));
        assertEq(address(b).balance, 1 ether - amount);
        assertEq(keeper.balance, amount * 50 / 10_000, "ETH tip");
        assertEq(_bal(JAZZ, DEAD) - dead0, burned);
        console2.log("ETH lot (gwei)", amount / 1e9);
        console2.log("margin over min-out (bps)", (burned - minOut) * 10_000 / minOut);
    }

    function test_hop_oneBurnPerAssetPerHour() public {
        _warmup();
        _fund(BULL, address(b), 10_000_000e18);
        b.burn(BULL);
        vm.expectRevert(JazzSmartBurner.TooSoon.selector);
        b.burn(BULL);
        _fund(USDG, address(b), 10e6);
        b.burn(USDG); // another asset has its own hop
        for (uint256 i; i < 6; i++) {
            _step(10 minutes);
            b.poke();
        }
        b.burn(BULL);
    }

    function test_noTwapRightAfterDeploy() public {
        _fund(BULL, address(b), 1_000_000e18);
        vm.expectRevert(JazzSmartBurner.NoTwap.selector);
        b.burn(BULL);
    }

    function test_tooFewObservations() public {
        _fund(BULL, address(b), 1_000_000e18);
        _step(40 minutes);
        vm.expectRevert(JazzSmartBurner.TooFewObservations.selector);
        b.burn(BULL);
    }

    function test_staleOracleRefuses() public {
        _warmup();
        _fund(BULL, address(b), 1_000_000e18);
        _step(3 hours);
        vm.expectRevert(JazzSmartBurner.Stale.selector);
        b.burn(BULL);
    }

    function test_sandwichFails() public {
        _warmup();
        _fund(BULL, address(b), 10_000_000e18);
        Mover m = new Mover();
        _fund(USDG, address(m), 3_000e6);
        m.buyJazz(3_000e6); // pushes $JAZZ up ~30%: the burn would get far fewer $JAZZ
        try b.burn(BULL) {
            fail("burn after a front-run must revert");
        } catch (bytes memory err) {
            assertEq(_selector(err), JazzSmartBurner.TooLittle.selector, "min-out from the TWAP stops it");
        }
        assertEq(_bal(BULL, address(b)), 10_000_000e18, "nothing spent");
    }

    function test_smallFrontRunAlsoFails() public {
        _warmup();
        _fund(USDG, address(b), 200e6);
        Mover m = new Mover();
        _fund(USDG, address(m), 400e6);
        m.buyJazz(400e6); // ~4% move: smaller than the hook's own fee, still caught
        try b.burn(USDG) {
            fail("burn after a 4% front-run must revert");
        } catch (bytes memory err) {
            assertEq(_selector(err), JazzSmartBurner.TooLittle.selector);
        }
    }

    function test_manipulatedPokeMovesRecordedTickAtMost2PctPerMinute() public {
        _warmup();
        int24 before = b.recordedTick(2);
        Mover m = new Mover();
        _fund(USDG, address(m), 3_000e6);
        m.buyJazz(3_000e6);
        _step(1 minutes);
        b.poke();
        int256 moved = int256(b.recordedTick(2)) - before;
        assertLe(moved < 0 ? -moved : moved, 200, "clamped");
    }

    function test_pokeAtMostOncePerMinute() public {
        _step(2 minutes);
        assertTrue(b.poke());
        assertFalse(b.poke());
        assertEq(b.obsCount(), 2);
    }

    function test_adminOnlyMovesBoundsInsideCeilings() public {
        vm.expectRevert(JazzSmartBurner.NotAdmin.selector);
        b.setBounds(200e6, 200);
        vm.startPrank(CITY);
        vm.expectRevert(JazzSmartBurner.OutOfBounds.selector);
        b.setBounds(1_000e6 + 1, 200);
        vm.expectRevert(JazzSmartBurner.OutOfBounds.selector);
        b.setBounds(200e6, 49);
        vm.expectRevert(JazzSmartBurner.OutOfBounds.selector);
        b.setBounds(200e6, 1_001);
        vm.expectRevert(JazzSmartBurner.OutOfBounds.selector);
        b.setBounds(0, 200);
        b.setBounds(200e6, 200);
        assertEq(b.lotUsdg(), 200e6);
        assertEq(b.slippageBps(), 200);
        b.setAdmin(address(0));
        vm.expectRevert(JazzSmartBurner.NotAdmin.selector);
        b.setBounds(100e6, 250);
        vm.stopPrank();
    }

    function test_callbackOnlyFromPoolManagerDuringBurn() public {
        vm.expectRevert(JazzSmartBurner.NotPoolManager.selector);
        b.unlockCallback(abi.encode(uint8(2), uint256(1e6)));
        vm.prank(address(PM));
        vm.expectRevert(JazzSmartBurner.NotPoolManager.selector);
        b.unlockCallback(abi.encode(uint8(2), uint256(1e6)));
    }

    function test_onlyRouteAssets() public {
        _warmup();
        vm.expectRevert(JazzSmartBurner.BadAsset.selector);
        b.burn(JAZZ);
        vm.expectRevert(JazzSmartBurner.BadAsset.selector);
        b.burn(makeAddr("anyToken"));
    }

    function test_sweepJazzToDead() public {
        _fund(JAZZ, address(b), 5_000e18);
        uint256 dead0 = _bal(JAZZ, DEAD);
        assertEq(b.sweepJazz(), 5_000e18);
        assertEq(_bal(JAZZ, DEAD) - dead0, 5_000e18);
        vm.expectRevert(JazzSmartBurner.NothingToBurn.selector);
        b.sweepJazz();
    }

    function test_emptyBurnerHasNothingToBurn() public {
        _warmup();
        vm.expectRevert(JazzSmartBurner.NothingToBurn.selector);
        b.burn(BULL);
    }
}
