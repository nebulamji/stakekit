// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";

/// @notice Flywheel v2, item 1's first question, as a TEST-ONLY probe (no production module): on the LIVE $JAZZ/USDG
/// Uniswap v4 pool (Pons memeHook 0xE5e7…e044, LP fee 0, tick spacing 200), can an outside address add a single-sided
/// USDG range just below the price, does that position earn anything, and what happens to it when the price falls?
/// Run: forge test --match-contract JazzPoolLockedBidProbeFork --fork-url https://rpc.mainnet.chain.robinhood.com -vv
struct PoolKey {
    address currency0;
    address currency1;
    uint24 fee;
    int24 tickSpacing;
    address hooks;
}

struct ModifyLiquidityParams {
    int24 tickLower;
    int24 tickUpper;
    int256 liquidityDelta;
    bytes32 salt;
}

struct SwapParams {
    bool zeroForOne;
    int256 amountSpecified;
    uint160 sqrtPriceLimitX96;
}

interface IPoolManagerP {
    function unlock(bytes calldata data) external returns (bytes memory);
    function modifyLiquidity(PoolKey memory key, ModifyLiquidityParams memory params, bytes calldata hookData)
        external
        returns (int256 callerDelta, int256 feesAccrued);
    function swap(PoolKey memory key, SwapParams memory params, bytes calldata hookData) external returns (int256 swapDelta);
    function sync(address currency) external;
    function settle() external payable returns (uint256);
    function take(address currency, address to, uint256 amount) external;
    function extsload(bytes32 slot) external view returns (bytes32);
}

interface IERC20P {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
}

/// Adds/removes liquidity and swaps through the PoolManager's unlock callback, settling what it owes and taking what's owed.
contract LpProbe {
    IPoolManagerP public immutable pm;
    PoolKey public key;
    constructor(IPoolManagerP pm_, PoolKey memory k) { pm = pm_; key = k; }

    function modify(ModifyLiquidityParams memory p) external returns (int256 delta, int256 fees) {
        (delta, fees) = abi.decode(pm.unlock(abi.encode(uint8(0), abi.encode(p))), (int256, int256));
    }
    function swap(SwapParams memory p) external returns (int256 delta) {
        delta = abi.decode(pm.unlock(abi.encode(uint8(1), abi.encode(p))), (int256));
    }

    function unlockCallback(bytes calldata raw) external returns (bytes memory) {
        require(msg.sender == address(pm), "pm only");
        (uint8 kind, bytes memory body) = abi.decode(raw, (uint8, bytes));
        int256 d;
        bytes memory out;
        if (kind == 0) {
            (int256 delta, int256 fees) = pm.modifyLiquidity(key, abi.decode(body, (ModifyLiquidityParams)), "");
            d = delta;
            out = abi.encode(delta, fees);
        } else {
            d = pm.swap(key, abi.decode(body, (SwapParams)), "");
            out = abi.encode(d);
        }
        _clear(key.currency0, int128(d >> 128));
        _clear(key.currency1, int128(d));
        return out;
    }

    function _clear(address c, int128 amt) internal {
        if (amt < 0) {
            pm.sync(c);
            IERC20P(c).transfer(address(pm), uint256(uint128(-amt)));
            pm.settle();
        } else if (amt > 0) {
            pm.take(c, address(this), uint256(uint128(amt)));
        }
    }
}

contract JazzPoolLockedBidProbeFork is Test {
    IPoolManagerP constant PM = IPoolManagerP(0x8366a39CC670B4001A1121B8F6A443A643e40951);
    address constant JAZZ = 0x1f243c6638a6BEcd787f326b240227687A3835Bc; // currency0
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168; // currency1
    address constant MEME_HOOK = 0xE5e702641Ea86F4ae6cC3cDaeD2B886f976Be044;
    bytes32 constant POOL_ID = 0xfa8639235a1e5e83447a1debb8f334e6132be1f6fa3b32602fc15ea47e9366a3;
    uint160 constant MIN_SQRT_PRICE_PLUS_ONE = 4295128740;

    LpProbe lp; // the "locked bid" position owner (an outside address, like the router would be)
    LpProbe seller; // an outside seller who sells $JAZZ down through the range

    function setUp() public {
        if (block.chainid != 4663) return;
        PoolKey memory k = PoolKey(JAZZ, USDG, 0, 200, MEME_HOOK);
        assertEq(keccak256(abi.encode(k)), POOL_ID, "the live pool key");
        lp = new LpProbe(PM, k);
        seller = new LpProbe(PM, k);
        deal(USDG, address(lp), 1_000e6);
        deal(JAZZ, address(seller), 1e30); // far more than any live depth, so the sale always crosses the range
    }

    function _tick() internal view returns (int24 t) {
        bytes32 s0 = PM.extsload(keccak256(abi.encode(POOL_ID, uint256(6))));
        t = int24(int256(uint256(s0) >> 160));
    }

    function test_probe_outsideSingleSidedUsdgRange_earnsNothing_andBuysJazzOnTheWayDown() public {
        if (block.chainid != 4663) return;
        assertEq(uint160(MEME_HOOK) & 0x3fff, 0x2044, "hook flags: beforeInitialize, afterSwap, afterSwapReturnDelta; no liquidity hooks");
        int24 t = _tick();
        int24 upper = (t >= 0 ? t / 200 : (t - 199) / 200) * 200 - 200; // the first full spacing below the price
        int24 lower = upper - 2_000; // ten spacings (about 18% in price)
        emit log_named_int("current tick", t);
        emit log_named_int("range lower tick", lower);
        emit log_named_int("range upper tick", upper);

        // 1. size the position: a trial add, quoted and then undone (Codex 11-28: it never spends the final budget), then
        // the real add at ≈900 USDG (amount1 is linear in liquidity)
        uint256 snap = vm.snapshotState();
        deal(USDG, address(lp), 1e15); // the trial is funded on its own (1e9 USDG), inside the snapshot, whatever 1e18 liquidity costs
        (int256 d0,) = lp.modify(ModifyLiquidityParams(lower, upper, 1e18, bytes32(0)));
        assertEq(int128(d0 >> 128), 0, "single-sided: no $JAZZ needed below the price");
        uint256 usdgPerUnit = uint256(uint128(-int128(d0)));
        vm.revertToState(snap);
        int256 L = int256(1e18 * 900e6 / usdgPerUnit);
        (int256 d1,) = lp.modify(ModifyLiquidityParams(lower, upper, L, bytes32(0)));
        uint256 usdgIn = uint256(uint128(-int128(d1)));
        emit log_named_uint("an outside address added USDG (6dp) to the range", usdgIn);

        // 2. the price falls through the range: an outside seller sells $JAZZ (zeroForOne)
        // sized against nothing fixed (Codex 11-28): sell until the price passes the range, whatever the live liquidity
        int256 sd = seller.swap(SwapParams(true, -5e29, MIN_SQRT_PRICE_PLUS_ONE));
        assertLe(_tick(), lower, "the sale took the price all the way through the range");
        emit log_named_int("seller: $JAZZ in (18dp, negative = paid)", int128(sd >> 128));
        emit log_named_int("seller: USDG out (6dp)", int128(sd));
        emit log_named_int("tick after the sale", _tick());

        // 3. poke the position (delta 0): what it earned
        (, int256 fees) = lp.modify(ModifyLiquidityParams(lower, upper, 0, bytes32(0)));
        emit log_named_int("fees accrued to the position: $JAZZ (18dp)", int128(fees >> 128));
        emit log_named_int("fees accrued to the position: USDG (6dp)", int128(fees));
        assertEq(fees, 0, "LP fee 0: the position earns nothing");

        // 4. what the position holds now (test only: a locked position would never be removed)
        (int256 out,) = lp.modify(ModifyLiquidityParams(lower, upper, -L, bytes32(0)));
        emit log_named_int("the position now holds $JAZZ (18dp)", int128(out >> 128));
        emit log_named_int("the position now holds USDG (6dp)", int128(out));
        assertGt(int128(out >> 128), 0, "its USDG bought $JAZZ as the price fell through it");
    }
}
