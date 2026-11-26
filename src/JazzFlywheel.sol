// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

interface IERC20W {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
}

/// Pons's creator-fee escrow (the same surface StakeSplitterV2 claims from): ERC-20 credits per token, ETH separately;
/// the recipient claims for itself.
interface IPonsEscrowW {
    function balanceOfToken(address recipient, address token) external view returns (uint256);
    function claimToken(address token) external;
    function balanceOf(address recipient) external view returns (uint256);
    function claim() external returns (uint256);
}

/// @title JazzFlywheelSplitter (v3: the gas leg)
/// @notice $JAZZ's creator-fee recipient, once 2906 points the fee stream here (after Pons hands it back). Anyone may
/// `harvest()`: it claims what Pons's escrow holds for this contract and, in the same transaction, splits every
/// asset it holds (USDG, $JAZZ, ETH, whether claimed or pushed):
///   80%  New Jazz City (2906), unchanged;
///   20%  the flywheel: 6% City Jobs Pool (pays accepted work through City Jobs escrow), 5% JazzFeeFlow (auctioned
///        for $JAZZ that is burned), 5% Season Pool (the season's prizes, as published), 2% JazzLiquidityLock
///        (liquidity locked in the $JAZZ/USDG pool for good), 2% gas (KB 11-26: "take 1% out of city jobs pool and
///        1% out of burn auction … = gas station"), paid to a JazzGasForwarder that keeps the City's agents running.
/// ETH never goes to the liquidity lock (the pool is $JAZZ/USDG); its liquidity share goes to JazzFeeFlow. $JAZZ never
/// goes to gas (gas is paid in ETH, and the City doesn't sell $JAZZ to pay it); its gas share goes to JazzFeeFlow and
/// is burned. Rounding dust goes to 2906.
/// No owner, no admin, no pause, no upgrade; recipients and shares are fixed at deployment.
contract JazzFlywheelSplitter {
    uint256 internal constant BPS = 10_000;
    uint16 public constant CITY_BPS = 8_000;
    uint16 public constant JOBS_BPS = 600; // was 700: 1% of fees moved to gas
    uint16 public constant FEE_FLOW_BPS = 500; // was 600: 1% of fees moved to gas
    uint16 public constant SEASON_BPS = 500;
    uint16 public constant LIQUIDITY_BPS = 200;
    uint16 public constant GAS_BPS = 200;
    address public constant ETH = address(0);

    IPonsEscrowW public immutable ESCROW;
    address public immutable USDG;
    address public immutable JAZZ;
    address public immutable CITY;
    address public immutable JOBS_POOL;
    address public immutable FEE_FLOW;
    address public immutable SEASON_POOL;
    address public immutable LIQUIDITY;
    address public immutable GAS;

    /// @notice Everything split so far, per asset and leg (0 city, 1 jobs, 2 fee flow, 3 season, 4 liquidity, 5 gas).
    mapping(address => uint256[6]) internal _paid;
    bool internal _locked;

    event Split(address indexed asset, uint256 total, uint256 city, uint256 jobs, uint256 feeFlow, uint256 season, uint256 liquidity, uint256 gas);

    error Reentrancy();
    error TransferFailed();
    error BadConfig();

    constructor(
        address escrow,
        address usdg,
        address jazz,
        address city,
        address jobsPool,
        address feeFlow,
        address seasonPool,
        address liquidity,
        address gas
    ) {
        if (
            escrow == address(0) || usdg == address(0) || jazz == address(0) || city == address(0) || jobsPool == address(0)
                || feeFlow == address(0) || seasonPool == address(0) || liquidity == address(0) || gas == address(0)
        ) revert BadConfig();
        ESCROW = IPonsEscrowW(escrow);
        (USDG, JAZZ, CITY, JOBS_POOL, FEE_FLOW, SEASON_POOL, LIQUIDITY) = (usdg, jazz, city, jobsPool, feeFlow, seasonPool, liquidity);
        GAS = gas;
    }

    receive() external payable {}

    /// @notice Claim from Pons's escrow and split USDG, $JAZZ and ETH. Anyone, any time; a no-op when empty.
    function harvest() external {
        if (_locked) revert Reentrancy();
        _locked = true;
        if (ESCROW.balanceOfToken(address(this), USDG) != 0) ESCROW.claimToken(USDG);
        if (ESCROW.balanceOfToken(address(this), JAZZ) != 0) ESCROW.claimToken(JAZZ);
        if (ESCROW.balanceOf(address(this)) != 0) ESCROW.claim();
        _split(USDG);
        _split(JAZZ);
        _split(ETH);
        _locked = false;
    }

    /// @notice What `harvest` would split now: held here plus waiting at the escrow, per asset.
    function pending() external view returns (uint256 usdg, uint256 jazz, uint256 eth) {
        usdg = IERC20W(USDG).balanceOf(address(this)) + ESCROW.balanceOfToken(address(this), USDG);
        jazz = IERC20W(JAZZ).balanceOf(address(this)) + ESCROW.balanceOfToken(address(this), JAZZ);
        eth = address(this).balance + ESCROW.balanceOf(address(this));
    }

    function paid(address asset)
        external
        view
        returns (uint256 city, uint256 jobs, uint256 feeFlow, uint256 season, uint256 liquidity, uint256 gas)
    {
        uint256[6] memory p = _paid[asset];
        return (p[0], p[1], p[2], p[3], p[4], p[5]);
    }

    function _split(address asset) internal {
        uint256 total = asset == ETH ? address(this).balance : IERC20W(asset).balanceOf(address(this));
        if (total == 0) return;
        uint256 jobs = total * JOBS_BPS / BPS;
        uint256 flow = total * FEE_FLOW_BPS / BPS;
        uint256 season = total * SEASON_BPS / BPS;
        uint256 liq = total * LIQUIDITY_BPS / BPS;
        uint256 gas = total * GAS_BPS / BPS;
        if (asset == ETH) {
            flow += liq;
            liq = 0;
        }
        if (asset == JAZZ) {
            flow += gas; // never sell $JAZZ for gas: burn it instead
            gas = 0;
        }
        uint256 city = total - jobs - flow - season - liq - gas;
        uint256[6] storage p = _paid[asset];
        p[0] += city;
        p[1] += jobs;
        p[2] += flow;
        p[3] += season;
        p[4] += liq;
        p[5] += gas;
        _send(asset, CITY, city);
        _send(asset, JOBS_POOL, jobs);
        _send(asset, FEE_FLOW, flow);
        _send(asset, SEASON_POOL, season);
        _send(asset, LIQUIDITY, liq);
        _send(asset, GAS, gas);
        emit Split(asset, total, city, jobs, flow, season, liq, gas);
    }

    function _send(address asset, address to, uint256 amount) internal {
        if (amount == 0) return;
        if (asset == ETH) {
            (bool ok,) = to.call{value: amount}("");
            if (!ok) revert TransferFailed();
        } else if (!IERC20W(asset).transfer(to, amount)) {
            revert TransferFailed();
        }
    }
}

struct PoolKeyW {
    address currency0;
    address currency1;
    uint24 fee;
    int24 tickSpacing;
    address hooks;
}

struct ModifyLiquidityParamsW {
    int24 tickLower;
    int24 tickUpper;
    int256 liquidityDelta;
    bytes32 salt;
}

interface IPoolManagerW {
    function unlock(bytes calldata data) external returns (bytes memory);
    function modifyLiquidity(PoolKeyW memory key, ModifyLiquidityParamsW memory params, bytes calldata hookData)
        external
        returns (int256 callerDelta, int256 feesAccrued);
    function sync(address currency) external;
    function settle() external payable returns (uint256);
    function extsload(bytes32 slot) external view returns (bytes32);
}

/// @title JazzLiquidityLock
/// @notice The flywheel's liquidity leg. USDG and $JAZZ that reach it are added to the $JAZZ/USDG pool (Pons V2,
/// Uniswap v4 PoolManager) as positions this contract owns and can never remove: there is no remove, collect,
/// withdraw, owner or upgrade path, so the liquidity is locked for good.
///
/// No swap, so no price impact, no swap fee and no sandwich: `addLiquidity()` (anyone, at most once a day) places all
/// USDG held as a one-sided range just below the pool price (buy-side depth: it fills as the price comes down) and
/// all $JAZZ held as a one-sided range just above (sell-side depth). Each range spans `WIDTH` ticks.
/// Moving the pool to misplace a range costs the mover the Pons hook's ~4.3% per swap each way; with at most one add
/// a day of a few dollars of fees, that never pays.
contract JazzLiquidityLock {
    IPoolManagerW public constant PM = IPoolManagerW(0x8366a39CC670B4001A1121B8F6A443A643e40951);
    address public constant JAZZ = 0x1f243c6638a6BEcd787f326b240227687A3835Bc;
    address public constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address public constant HOOK = 0xE5e702641Ea86F4ae6cC3cDaeD2B886f976Be044; // Pons V2 memeHook
    bytes32 public constant POOL_ID = 0xfa8639235a1e5e83447a1debb8f334e6132be1f6fa3b32602fc15ea47e9366a3;
    int24 public constant TICK_SPACING = 200;
    int24 public constant WIDTH = 46_000; // ~100x in price
    uint256 public constant HOP = 1 days;
    int24 internal constant MIN_TICK = -887_200; // usable for spacing 200
    int24 internal constant MAX_TICK = 887_200;

    uint256 public lastAdd;
    uint256 public adds;
    uint256 public usdgLocked;
    uint256 public jazzLocked;
    bool internal _unlocking;
    address internal _caller;

    event LiquidityLocked(
        address indexed caller, uint256 usdg, uint256 jazz, int24 tick, int24 usdgLower, int24 usdgUpper, int24 jazzLower, int24 jazzUpper
    );

    error TooSoon();
    error NothingToAdd();
    error NotPoolManager();
    error TransferFailed();
    error MathOverflow();

    /// @notice Lock everything held into the pool, one-sided either side of the current price. Anyone, once a day.
    function addLiquidity() external {
        if (block.timestamp < lastAdd + HOP) revert TooSoon();
        uint256 u = IERC20W(USDG).balanceOf(address(this));
        uint256 j = IERC20W(JAZZ).balanceOf(address(this));
        if (u == 0 && j == 0) revert NothingToAdd();
        lastAdd = block.timestamp;
        _unlocking = true;
        _caller = msg.sender;
        PM.unlock(abi.encode(u, j));
        _unlocking = false;
        _caller = address(0);
        adds++;
    }

    function poolKey() public pure returns (PoolKeyW memory) {
        return PoolKeyW(JAZZ, USDG, 0, TICK_SPACING, HOOK);
    }

    function currentTick() public view returns (int24) {
        return int24(int256(uint256(PM.extsload(keccak256(abi.encode(POOL_ID, uint256(6))))) >> 160));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(PM) || !_unlocking) revert NotPoolManager();
        (uint256 u, uint256 j) = abi.decode(data, (uint256, uint256));
        int24 tick = currentTick();
        // the nearest spacing-aligned ticks strictly below and above the price
        int24 below = _floor(tick);
        if (below == tick) below -= TICK_SPACING;
        int24 above = below + TICK_SPACING;
        if (above <= tick) above += TICK_SPACING;
        (int24 uLo, int24 uHi) = (_max(below - WIDTH, MIN_TICK), below);
        (int24 jLo, int24 jHi) = (above, _min(above + WIDTH, MAX_TICK));
        uint256 usedU;
        uint256 usedJ;
        // $JAZZ is currency0, USDG currency1: below the price a range holds only USDG, above it only $JAZZ.
        if (u > 0) {
            uint128 L = _liquidityFor1(u * 999 / 1000, uLo, uHi);
            if (L > 0) usedU = _add(uLo, uHi, L, true);
        }
        if (j > 0) {
            uint128 L = _liquidityFor0(j * 999 / 1000, jLo, jHi);
            if (L > 0) usedJ = _add(jLo, jHi, L, false);
        }
        if (usedU == 0 && usedJ == 0) revert NothingToAdd();
        usdgLocked += usedU;
        jazzLocked += usedJ;
        emit LiquidityLocked(_caller, usedU, usedJ, tick, uLo, uHi, jLo, jHi);
        return "";
    }

    function _add(int24 lo, int24 hi, uint128 L, bool usdgSide) internal returns (uint256 owed) {
        (int256 delta,) = PM.modifyLiquidity(poolKey(), ModifyLiquidityParamsW(lo, hi, int256(uint256(L)), bytes32(adds)), "");
        int128 a0 = int128(delta >> 128);
        int128 a1 = int128(delta);
        address token = usdgSide ? USDG : JAZZ;
        int128 d = usdgSide ? a1 : a0;
        if ((usdgSide ? a0 : a1) != 0 || d > 0) revert MathOverflow(); // one-sided: only the intended token is owed
        owed = uint256(int256(-d));
        PM.sync(token);
        if (!IERC20W(token).transfer(address(PM), owed)) revert TransferFailed();
        PM.settle();
    }

    /// L for `amount1` of currency1 in [lo, hi] below the price: amount1 * 2^96 / (sqrtHi - sqrtLo).
    function _liquidityFor1(uint256 amount1, int24 lo, int24 hi) internal pure returns (uint128) {
        uint256 a = getSqrtPriceAtTick(lo);
        uint256 b = getSqrtPriceAtTick(hi);
        return _toU128(mulDiv(amount1, 1 << 96, b - a));
    }

    /// L for `amount0` of currency0 in [lo, hi] above the price: amount0 * sqrtLo * sqrtHi / 2^96 / (sqrtHi - sqrtLo).
    function _liquidityFor0(uint256 amount0, int24 lo, int24 hi) internal pure returns (uint128) {
        uint256 a = getSqrtPriceAtTick(lo);
        uint256 b = getSqrtPriceAtTick(hi);
        return _toU128(mulDiv(mulDiv(amount0, a, 1 << 96), b, b - a));
    }

    function _toU128(uint256 x) internal pure returns (uint128) {
        if (x > type(uint128).max) revert MathOverflow();
        return uint128(x);
    }

    function _floor(int24 t) internal pure returns (int24) {
        int24 c = t / TICK_SPACING;
        if (t < 0 && t % TICK_SPACING != 0) c--;
        return c * TICK_SPACING;
    }

    function _max(int24 a, int24 b) internal pure returns (int24) {
        return a > b ? a : b;
    }

    function _min(int24 a, int24 b) internal pure returns (int24) {
        return a < b ? a : b;
    }

    /// Uniswap v3/v4 FullMath.mulDiv (512-bit).
    function mulDiv(uint256 a, uint256 b, uint256 denominator) internal pure returns (uint256 result) {
        unchecked {
            uint256 prod0;
            uint256 prod1;
            assembly {
                let mm := mulmod(a, b, not(0))
                prod0 := mul(a, b)
                prod1 := sub(sub(mm, prod0), lt(mm, prod0))
            }
            if (denominator <= prod1) revert MathOverflow();
            if (prod1 == 0) return prod0 / denominator;
            uint256 remainder;
            assembly {
                remainder := mulmod(a, b, denominator)
                prod1 := sub(prod1, gt(remainder, prod0))
                prod0 := sub(prod0, remainder)
            }
            uint256 twos = denominator & (0 - denominator);
            assembly {
                denominator := div(denominator, twos)
                prod0 := div(prod0, twos)
                twos := add(div(sub(0, twos), twos), 1)
            }
            prod0 |= prod1 * twos;
            uint256 inv = (3 * denominator) ^ 2;
            inv *= 2 - denominator * inv;
            inv *= 2 - denominator * inv;
            inv *= 2 - denominator * inv;
            inv *= 2 - denominator * inv;
            inv *= 2 - denominator * inv;
            inv *= 2 - denominator * inv;
            result = prod0 * inv;
        }
    }

    /// Uniswap v3/v4 TickMath.getSqrtPriceAtTick.
    function getSqrtPriceAtTick(int24 tick) public pure returns (uint160) {
        uint256 absTick = tick < 0 ? uint256(-int256(tick)) : uint256(int256(tick));
        if (absTick > 887272) revert MathOverflow();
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
}
