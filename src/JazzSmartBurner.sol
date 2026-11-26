// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

interface IERC20J {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
}

/// Uniswap v4 PoolManager surface the burner uses (v4-core IPoolManager / IExtsload; BalanceDelta is an int256).
struct PoolKey {
    address currency0;
    address currency1;
    uint24 fee;
    int24 tickSpacing;
    address hooks;
}

struct SwapParams {
    bool zeroForOne;
    int256 amountSpecified;
    uint160 sqrtPriceLimitX96;
}

interface IPoolManagerJ {
    function unlock(bytes calldata data) external returns (bytes memory);
    function swap(PoolKey memory key, SwapParams memory params, bytes calldata hookData) external returns (int256);
    function sync(address currency) external;
    function settle() external payable returns (uint256);
    function take(address currency, address to, uint256 amount) external;
    function extsload(bytes32 slot) external view returns (bytes32);
}

/// @title JazzSmartBurner
/// @notice New Jazz City's $JAZZ burner, and its Bull partner address. BULL (Bull's partner share), USDG or ETH that
/// lands here is turned into $JAZZ and sent to the dead address, by anyone, with no human in the loop.
///
/// The route is fixed at deployment, one Uniswap v4 PoolManager unlock on Robinhood Chain:
///   BULL -(Pons BULL/ETH)-> ETH -(v4 ETH/USDG)-> USDG -(Pons $JAZZ/USDG)-> $JAZZ -> dead.
/// USDG enters at the last hop and ETH at the middle one (unclaimed season prizes come back here).
///
/// Every burn is bounded, Smart-Burn-Engine style:
///   - `hop`: at most one burn per input asset per hour;
///   - `lot`: at most `lotUsdg` worth of input per burn, valued at the TWAP;
///   - min-out: the $JAZZ the swap returns must be at least the TWAP quote, less each hop's fixed fee allowance, less
///     `slippageBps` (2% at deployment), or the burn reverts.
///     A sandwich that moves a pool before the burn makes the burn fail, not cheaper.
///   - the caller earns `TIP_BPS` (0.5%) of the input, in the input asset, so any agent can keep it running.
/// The TWAP is the burner's own: v4 pools keep no oracle. `poke()` (anyone, at most once a minute) records each route
/// pool's tick into a cumulative ring buffer; a recorded tick moves at most `MAX_TICK_MOVE` per elapsed minute toward
/// the pool's tick, so one manipulated block barely moves it. A burn pokes first, then needs an observation 30 min to
/// 2 h old with at least `MIN_OBS` observations since.
///
/// Nothing here can withdraw: no owner transfer, no rescue, no route or recipient parameter. The only outbound
/// transfers are $JAZZ to the dead address and the caller's tip. The admin (the City wallet) can only move `lotUsdg`
/// and `slippageBps` inside fixed ceilings, and can renounce.
contract JazzSmartBurner {
    // --- fixed at deployment -------------------------------------------------------------------------------------
    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;
    address public constant ETH = address(0);
    IPoolManagerJ public constant PM = IPoolManagerJ(0x8366a39CC670B4001A1121B8F6A443A643e40951);
    address public constant BULL = 0x30768B5482e5dd8a2487cE0BE61E01fA03Af37ff;
    address public constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address public constant JAZZ = 0x1f243c6638a6BEcd787f326b240227687A3835Bc;
    address public constant MEME_HOOK = 0xE5e702641Ea86F4ae6cC3cDaeD2B886f976Be044; // Pons V2 graduated-pool hook
    address public constant ETH_USDG_HOOK = 0x987E330F00B79864a07FE81dFaC344D0078ABCC0;
    uint24 public constant DYNAMIC_FEE = 0x800000;

    // pool ids (keccak256(abi.encode(key))), checked against the keys in the tests
    bytes32 public constant BULL_ETH_ID = 0x5319851a9fa5f5a5227ff0a98ea2bf726d7073433af9df6929e4a13189abfbbc;
    bytes32 public constant ETH_USDG_ID = 0xa791e5169faf703c0b63fd9552c33ec1128a773a00f5dc33a640da62a022cd35;
    bytes32 public constant JAZZ_USDG_ID = 0xfa8639235a1e5e83447a1debb8f334e6132be1f6fa3b32602fc15ea47e9366a3;

    uint256 public constant HOP = 1 hours;
    uint256 public constant TIP_BPS = 50; // 0.5% of the input to the caller
    uint32 public constant WINDOW = 30 minutes;
    uint32 public constant MAX_AGE = 2 hours;
    uint32 public constant MIN_SPACING = 1 minutes;
    uint16 public constant MIN_OBS = 3;
    int256 public constant MAX_TICK_MOVE = 200; // per elapsed minute (~2%)
    uint16 public constant CARDINALITY = 64;
    /// Each hop's own fee, measured on a fork of block 123,645,372 at a 1 USDG lot: the Pons $JAZZ pool's hook takes
    /// ~4.31%, the Pons BULL pool's ~0.97%, the v4 ETH/USDG pool ~0. The min-out allows these, then `slippageBps` on top
    /// (price impact plus the sandwich guard). If a pool's fee rises past its allowance, burns revert; nothing is lost.
    uint16 public constant FEE_BULL_ETH_BPS = 100;
    uint16 public constant FEE_ETH_USDG_BPS = 10;
    uint16 public constant FEE_JAZZ_USDG_BPS = 450;
    uint256 public constant LOT_CEILING = 1_000e6; // 1,000 USDG worth per burn, at most
    uint16 public constant SLIPPAGE_FLOOR = 50; // 0.5%
    uint16 public constant SLIPPAGE_CEILING = 1_000; // 10%
    uint256 internal constant BPS = 10_000;
    uint160 internal constant MIN_SQRT_PRICE = 4295128739;
    uint160 internal constant MAX_SQRT_PRICE = 1461446703485210103287273052203988822378723970342;
    uint256 internal constant POOLS_SLOT = 6; // v4 PoolManager `_pools` mapping

    // --- bounds (the admin's only power) -----------------------------------------------------------------------------
    address public admin;
    uint256 public lotUsdg;
    uint16 public slippageBps;

    // --- oracle -------------------------------------------------------------------------------------------------------
    struct Observation {
        uint32 ts;
        int56 cum0; // BULL/ETH tick cumulative
        int56 cum1; // ETH/USDG
        int56 cum2; // $JAZZ/USDG
    }

    Observation[64] public observations;
    uint16 public obsIndex;
    uint16 public obsCount;
    int24[3] public recordedTick;

    // --- record -------------------------------------------------------------------------------------------------------
    mapping(address => uint256) public lastBurn; // by input asset
    mapping(address => uint256) public burnedIn; // input swapped, by asset (tips excluded)
    uint256 public totalBurned; // $JAZZ sent to the dead address by this contract
    uint256 public burns;
    bool internal _locked;
    bool internal _unlocking;

    event Poked(uint32 ts, int24 tick0, int24 tick1, int24 tick2);
    event Burned(
        address indexed caller, address indexed asset, uint256 amountIn, uint256 tip, uint256 jazzBurned, uint256 minOut, int24 twapTick
    );
    event JazzSwept(address indexed caller, uint256 jazzBurned);
    event Bounds(uint256 lotUsdg, uint16 slippageBps);
    event Admin(address admin);

    error NotAdmin();
    error OutOfBounds();
    error BadAsset();
    error TooSoon();
    error NothingToBurn();
    error NoTwap();
    error Stale();
    error TooFewObservations();
    error TooLittle(uint256 out, uint256 minOut);
    error PartialFill();
    error NotPoolManager();
    error Reentrant();
    error TransferFailed();
    error TickOutOfRange();

    modifier nonReentrant() {
        if (_locked) revert Reentrant();
        _locked = true;
        _;
        _locked = false;
    }

    constructor(address _admin, uint256 _lotUsdg, uint16 _slippageBps) {
        _setBounds(_lotUsdg, _slippageBps);
        admin = _admin;
        emit Admin(_admin);
        _poke();
    }

    receive() external payable {}

    // --- admin ---------------------------------------------------------------------------------------------------------
    function setBounds(uint256 _lotUsdg, uint16 _slippageBps) external {
        if (msg.sender != admin) revert NotAdmin();
        _setBounds(_lotUsdg, _slippageBps);
    }

    /// @notice Hand the bounds to another wallet, or renounce with address(0) (the bounds then stay as they are).
    function setAdmin(address a) external {
        if (msg.sender != admin) revert NotAdmin();
        admin = a;
        emit Admin(a);
    }

    function _setBounds(uint256 _lotUsdg, uint16 _slippageBps) internal {
        if (_lotUsdg == 0 || _lotUsdg > LOT_CEILING || _slippageBps < SLIPPAGE_FLOOR || _slippageBps > SLIPPAGE_CEILING) {
            revert OutOfBounds();
        }
        lotUsdg = _lotUsdg;
        slippageBps = _slippageBps;
        emit Bounds(_lotUsdg, _slippageBps);
    }

    // --- oracle --------------------------------------------------------------------------------------------------------
    /// @notice Record the route pools' ticks. Anyone; at most once per minute (later calls in the minute are no-ops).
    function poke() external nonReentrant returns (bool) {
        return _poke();
    }

    function _poke() internal returns (bool) {
        int24[3] memory spot = [_spotTick(BULL_ETH_ID), _spotTick(ETH_USDG_ID), _spotTick(JAZZ_USDG_ID)];
        uint32 now_ = uint32(block.timestamp);
        if (obsCount == 0) {
            observations[0] = Observation(now_, 0, 0, 0);
            obsCount = 1;
            recordedTick = spot;
            emit Poked(now_, spot[0], spot[1], spot[2]);
            return true;
        }
        Observation memory last = observations[obsIndex];
        uint32 dt = now_ - last.ts;
        if (dt < MIN_SPACING) return false;
        int24[3] memory prev = recordedTick;
        Observation memory o = Observation(
            now_,
            last.cum0 + int56(prev[0]) * int56(uint56(dt)),
            last.cum1 + int56(prev[1]) * int56(uint56(dt)),
            last.cum2 + int56(prev[2]) * int56(uint56(dt))
        );
        int256 maxMove = MAX_TICK_MOVE * int256(uint256((dt + 59) / 60));
        int24[3] memory next = [_clamp(spot[0], prev[0], maxMove), _clamp(spot[1], prev[1], maxMove), _clamp(spot[2], prev[2], maxMove)];
        uint16 i = (obsIndex + 1) % CARDINALITY;
        observations[i] = o;
        obsIndex = i;
        if (obsCount < CARDINALITY) obsCount++;
        recordedTick = next;
        emit Poked(now_, next[0], next[1], next[2]);
        return true;
    }

    function _clamp(int24 spot, int24 prev, int256 maxMove) internal pure returns (int24) {
        int256 d = int256(spot) - int256(prev);
        if (d > maxMove) return int24(int256(prev) + maxMove);
        if (d < -maxMove) return int24(int256(prev) - maxMove);
        return spot;
    }

    function _spotTick(bytes32 id) internal view returns (int24 tick) {
        uint256 s0 = uint256(PM.extsload(keccak256(abi.encode(id, POOLS_SLOT))));
        if (s0 & ((1 << 160) - 1) == 0) revert NoTwap(); // pool not initialized
        tick = int24(int256(s0 >> 160));
    }

    /// @notice Each route pool's arithmetic-mean tick over the last WINDOW (30 min to MAX_AGE), from the ring buffer.
    function twapTicks() public view returns (int24[3] memory t) {
        Observation memory newest = observations[obsIndex];
        uint16 i = obsIndex;
        for (uint16 k = 1; k < obsCount; k++) {
            i = (i + CARDINALITY - 1) % CARDINALITY;
            Observation memory o = observations[i];
            uint32 age = newest.ts - o.ts;
            if (age < WINDOW) continue;
            if (age > MAX_AGE) revert Stale();
            if (k < MIN_OBS) revert TooFewObservations();
            int56 dt = int56(uint56(age));
            t[0] = int24((newest.cum0 - o.cum0) / dt);
            t[1] = int24((newest.cum1 - o.cum1) / dt);
            t[2] = int24((newest.cum2 - o.cum2) / dt);
            return t;
        }
        revert NoTwap();
    }

    // --- burn -----------------------------------------------------------------------------------------------------------
    /// @notice Burn up to one lot of `asset` (BULL, USDG, or address(0) for ETH): swap it to $JAZZ along the fixed route
    /// and send the $JAZZ to the dead address. The caller earns 0.5% of the lot. Reverts if the swap returns less than the
    /// TWAP quote less the route's fee allowances and `slippageBps`.
    function burn(address asset) external nonReentrant returns (uint256 burned) {
        uint8 start = _start(asset);
        if (block.timestamp < lastBurn[asset] + HOP) revert TooSoon();
        _poke();
        int24[3] memory t = twapTicks();
        uint256 bal = asset == ETH ? address(this).balance : IERC20J(asset).balanceOf(address(this));
        uint256 lot = start == 2 ? lotUsdg : _quote(lotUsdg, start == 0 ? int256(t[0]) - t[1] : -int256(t[1]));
        uint256 amount = bal < lot ? bal : lot;
        uint256 tip = amount * TIP_BPS / BPS;
        uint256 swapIn = amount - tip;
        if (swapIn == 0) revert NothingToBurn();
        lastBurn[asset] = block.timestamp;
        int24 route = _routeTick(start, t);
        uint256 minOut = _minOut(start, _quote(swapIn, route));

        _unlocking = true;
        uint256 out = abi.decode(PM.unlock(abi.encode(start, swapIn)), (uint256));
        _unlocking = false;
        if (out < minOut) revert TooLittle(out, minOut);

        burnedIn[asset] += swapIn;
        _send(asset, msg.sender, tip);
        burned = IERC20J(JAZZ).balanceOf(address(this));
        if (!IERC20J(JAZZ).transfer(DEAD, burned)) revert TransferFailed();
        totalBurned += burned;
        burns++;
        emit Burned(msg.sender, asset, swapIn, tip, burned, minOut, route);
    }

    /// @notice Send any $JAZZ held here (sent directly) to the dead address. Anyone.
    function sweepJazz() external nonReentrant returns (uint256 burned) {
        burned = IERC20J(JAZZ).balanceOf(address(this));
        if (burned == 0) revert NothingToBurn();
        if (!IERC20J(JAZZ).transfer(DEAD, burned)) revert TransferFailed();
        totalBurned += burned;
        emit JazzSwept(msg.sender, burned);
    }

    /// @notice What a burn of `asset` would do now (no poke): lot, tip, min-out. Reverts like `burn` when no TWAP.
    function preview(address asset) external view returns (uint256 amount, uint256 tip, uint256 minOut, int24 twapTick, uint256 readyAt) {
        uint8 start = _start(asset);
        int24[3] memory t = twapTicks();
        uint256 bal = asset == ETH ? address(this).balance : IERC20J(asset).balanceOf(address(this));
        uint256 lot = start == 2 ? lotUsdg : _quote(lotUsdg, start == 0 ? int256(t[0]) - t[1] : -int256(t[1]));
        amount = bal < lot ? bal : lot;
        tip = amount * TIP_BPS / BPS;
        twapTick = _routeTick(start, t);
        minOut = _minOut(start, _quote(amount - tip, twapTick));
        readyAt = lastBurn[asset] + HOP;
    }

    // --- the swap (PoolManager callback) ----------------------------------------------------------------------------------
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(PM) || !_unlocking) revert NotPoolManager();
        (uint8 start, uint256 amountIn) = abi.decode(data, (uint8, uint256));
        uint256 amt = amountIn;
        for (uint8 h = start; h < 3; h++) {
            amt = _swapExactIn(h, amt);
        }
        if (start == 1) {
            PM.settle{value: amountIn}();
        } else {
            address token = start == 0 ? BULL : USDG;
            PM.sync(token);
            if (!IERC20J(token).transfer(address(PM), amountIn)) revert TransferFailed();
            PM.settle();
        }
        PM.take(JAZZ, address(this), amt);
        return abi.encode(amt);
    }

    function _swapExactIn(uint8 h, uint256 amountIn) internal returns (uint256) {
        (PoolKey memory key, bool zeroForOne) = hop(h);
        int256 d = PM.swap(
            key, SwapParams(zeroForOne, -int256(amountIn), zeroForOne ? MIN_SQRT_PRICE + 1 : MAX_SQRT_PRICE - 1), ""
        );
        int128 a0 = int128(d >> 128);
        int128 a1 = int128(d);
        (int128 paid, int128 got) = zeroForOne ? (a0, a1) : (a1, a0);
        if (int256(paid) != -int256(amountIn) || got <= 0) revert PartialFill();
        return uint256(int256(got));
    }

    /// @notice Route hop `h` (0 BULL->ETH, 1 ETH->USDG, 2 USDG->$JAZZ): its pool key and swap direction.
    function hop(uint8 h) public pure returns (PoolKey memory key, bool zeroForOne) {
        if (h == 0) return (PoolKey(ETH, BULL, 0, 200, MEME_HOOK), false);
        if (h == 1) return (PoolKey(ETH, USDG, DYNAMIC_FEE, 1, ETH_USDG_HOOK), true);
        return (PoolKey(JAZZ, USDG, 0, 200, MEME_HOOK), false);
    }

    // --- math ------------------------------------------------------------------------------------------------------------
    function _start(address asset) internal pure returns (uint8) {
        if (asset == BULL) return 0;
        if (asset == ETH) return 1;
        if (asset == USDG) return 2;
        revert BadAsset();
    }

    /// The TWAP quote less each remaining hop's fee allowance, less `slippageBps`.
    function _minOut(uint8 start, uint256 quoted) internal view returns (uint256 m) {
        m = quoted * (BPS - FEE_JAZZ_USDG_BPS) / BPS;
        if (start <= 1) m = m * (BPS - FEE_ETH_USDG_BPS) / BPS;
        if (start == 0) m = m * (BPS - FEE_BULL_ETH_BPS) / BPS;
        m = m * (BPS - slippageBps) / BPS;
    }

    /// $JAZZ per unit of input, as a tick: each pool's price is currency1 per currency0.
    function _routeTick(uint8 start, int24[3] memory t) internal pure returns (int24) {
        int256 r = -int256(t[2]); // USDG -> $JAZZ
        if (start <= 1) r += t[1]; // ETH -> USDG
        if (start == 0) r -= t[0]; // BULL -> ETH
        return int24(r);
    }

    /// amountIn * 1.0001^tick (Uniswap v3 OracleLibrary.getQuoteAtTick).
    function _quote(uint256 amountIn, int256 tick) internal pure returns (uint256) {
        uint160 sp = getSqrtPriceAtTick(tick);
        if (sp <= type(uint128).max) return _mulShr(amountIn, uint256(sp) * sp, 192);
        return _mulShr(amountIn, _mulShr(sp, sp, 64), 128);
    }

    /// (a * b) >> k over the full 512-bit product; reverts if the result does not fit.
    function _mulShr(uint256 a, uint256 b, uint256 k) internal pure returns (uint256) {
        uint256 prod0;
        uint256 prod1;
        assembly {
            let mm := mulmod(a, b, not(0))
            prod0 := mul(a, b)
            prod1 := sub(sub(mm, prod0), lt(mm, prod0))
        }
        if (prod1 >> k != 0) revert OutOfBounds();
        return (prod0 >> k) | (prod1 << (256 - k));
    }

    /// Uniswap v3/v4 TickMath.getSqrtPriceAtTick.
    function getSqrtPriceAtTick(int256 tick) public pure returns (uint160) {
        uint256 absTick = tick < 0 ? uint256(-tick) : uint256(tick);
        if (absTick > 887272) revert TickOutOfRange();
        uint256 ratio = absTick & 0x1 != 0 ? 0xfffcb933bd6fad37aa2d162d1a594001 : 0x100000000000000000000000000000000;
        if (absTick & 0x2 != 0) ratio = (ratio * 0xfff97272373d413259a46990580e213a) >> 128;
        if (absTick & 0x4 != 0) ratio = (ratio * 0xfff2e50f5f656932ef12357cf3c7fdcc) >> 128;
        if (absTick & 0x8 != 0) ratio = (ratio * 0xffe5caca7e10e4e61c3624eaa0941cd0) >> 128;
        if (absTick & 0x10 != 0) ratio = (ratio * 0xffcb9843d60f6159c9db58835c926644) >> 128;
        if (absTick & 0x20 != 0) ratio = (ratio * 0xff973b41fa98c081472e6896dfb254c0) >> 128;
        if (absTick & 0x40 != 0) ratio = (ratio * 0xff2ea16466c96a3843ec78b326b52861) >> 128;
        if (absTick & 0x80 != 0) ratio = (ratio * 0xfe5dee046a99a2a811c461f1969c3053) >> 128;
        if (absTick & 0x100 != 0) ratio = (ratio * 0xfcbe86c7900a88aedcffc83b479aa3a4) >> 128;
        if (absTick & 0x200 != 0) ratio = (ratio * 0xf987a7253ac413176f2b074cf7815e54) >> 128;
        if (absTick & 0x400 != 0) ratio = (ratio * 0xf3392b0822b70005940c7a398e4b70f3) >> 128;
        if (absTick & 0x800 != 0) ratio = (ratio * 0xe7159475a2c29b7443b29c7fa6e889d9) >> 128;
        if (absTick & 0x1000 != 0) ratio = (ratio * 0xd097f3bdfd2022b8845ad8f792aa5825) >> 128;
        if (absTick & 0x2000 != 0) ratio = (ratio * 0xa9f746462d870fdf8a65dc1f90e061e5) >> 128;
        if (absTick & 0x4000 != 0) ratio = (ratio * 0x70d869a156d2a1b890bb3df62baf32f7) >> 128;
        if (absTick & 0x8000 != 0) ratio = (ratio * 0x31be135f97d08fd981231505542fcfa6) >> 128;
        if (absTick & 0x10000 != 0) ratio = (ratio * 0x9aa508b5b7a84e1c677de54f3e99bc9) >> 128;
        if (absTick & 0x20000 != 0) ratio = (ratio * 0x5d6af8dedb81196699c329225ee604) >> 128;
        if (absTick & 0x40000 != 0) ratio = (ratio * 0x2216e584f5fa1ea926041bedfe98) >> 128;
        if (absTick & 0x80000 != 0) ratio = (ratio * 0x48a170391f7dc42444e8fa2) >> 128;
        if (tick > 0) ratio = type(uint256).max / ratio;
        return uint160((ratio >> 32) + (ratio % (1 << 32) == 0 ? 0 : 1));
    }

    function _send(address asset, address to, uint256 amount) internal {
        if (amount == 0) return;
        if (asset == ETH) {
            (bool ok,) = to.call{value: amount}("");
            if (!ok) revert TransferFailed();
        } else if (!IERC20J(asset).transfer(to, amount)) {
            revert TransferFailed();
        }
    }
}
