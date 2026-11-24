// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

interface IStakeModule {
    function token() external view returns (address);
    function quote() external view returns (address);
    function stake(uint256 amount) external;
    function unstake(uint256 amount) external;
    function claim() external returns (uint256 tokenAmount, uint256 quoteAmount);
    function staked(address who) external view returns (uint256);
}

interface IERC20Lite {
    function balanceOf(address) external view returns (uint256);
}

/// @title TimedStakeVault
/// @notice Staking with time rules, layered on a coin's StakeKit vault (QStakeModule). Every deposit is staked in that vault
/// as one large position, so this vault earns its pro-rata share of the coin's staker stream. It shares those rewards out
/// among its own members under these rules:
///   - Funding cycle: rewards that arrive during one 7-day epoch (the underlying stream, or `fund`) are streamed evenly
///     across the next epoch. A big payout is spread over the following week, so nobody can stake just before it.
///   - Activation: a deposit made on day d earns from the start of day d+2, so at least 24 hours after it arrives.
///   - Weight: amount x lock multiplier x seniority. The lock is 0, 30, 60 or 90 days from activation, worth 1x, 1.25x,
///     1.5x or 2x. Seniority adds 10% of the base for each full week earning, up to +50% after five weeks. Rewards accrue
///     per unit of weight per second, so a position earns in proportion to its weight and the time it is eligible.
///   - Unstake: once the lock has ended, `requestUnstake` stops the position earning at once. The coin can be withdrawn
///     7 days later. Rewards earned before the request stay claimable.
/// Every weight change lands on a fixed daily grid (activations, seniority steps, epoch rolls), with the accumulator stored
/// at each day boundary, so each position's earnings are exact without anyone having to touch it. No owner, no upgrade,
/// no fee and no way to move a member's coin or rewards except to that member.
contract TimedStakeVault {
    uint256 public constant DAY = 1 days;
    uint256 public constant EPOCH_DAYS = 7;
    uint256 public constant ACTIVATION_DAYS = 2;
    uint256 public constant COOLDOWN = 7 days;
    uint256 public constant STEP_DAYS = 7;
    uint256 public constant MAX_STEPS = 5;
    uint256 public constant MAX_CATCHUP_DAYS = 120;
    uint256 private constant BASE_UNITS = 10; // weight = unit x (10 + seniority steps)
    uint256 private constant E18 = 1e18;
    uint256 private constant E36 = 1e36;

    IStakeModule public immutable underlying;
    address public immutable coin; // currency 0: what members stake; rewards may also come in it
    address public immutable quote; // currency 1
    uint256 public immutable genesisDay;

    struct Position {
        address owner;
        uint16 lockDays;
        bool withdrawn;
        uint64 activation; // start of the day it begins earning
        uint64 lockEnd;
        uint64 requestedAt; // 0 until the owner asks to unstake
        uint64 settledAt; // earnings are counted up to here
        uint256 amount; // coin staked
        uint256 unit; // weight unit: amount x lock multiplier / 100_000
    }

    Position[] internal _positions;
    mapping(address => uint256[]) internal _positionsOf;
    mapping(uint256 => uint256[2]) internal _accSnap; // accumulator at settledAt (unused while settledAt == activation)
    mapping(uint256 => uint256[2]) public owed;

    uint256 public totalWeight;
    uint256 public totalPrincipal; // coin staked for members and not yet withdrawn
    uint256 public lastDay; // last day boundary processed
    uint64 public lastUpdate;
    uint256[2] public acc; // reward per unit of weight, scaled by 1e36
    uint256[2] public rate; // reward per second this epoch, scaled by 1e18
    uint256[2] public queued; // arrived this epoch; streams over the next one
    uint256[2] public funded; // all rewards ever received
    uint256[2] public paid; // all rewards ever paid out
    mapping(uint256 => uint256) public addAt; // weight joining at the start of a day
    mapping(uint256 => uint256) public subAt; // scheduled weight cancelled by an unstake request
    mapping(uint256 => uint256[2]) internal _accAt; // accumulator at the start of a day

    uint256 private _lock = 1;

    event Deposited(uint256 indexed id, address indexed owner, uint256 amount, uint16 lockDays, uint64 activation, uint64 lockEnd);
    event UnstakeRequested(uint256 indexed id, address indexed owner, uint64 withdrawableAt);
    event Withdrawn(uint256 indexed id, address indexed owner, uint256 amount);
    event Claimed(uint256 indexed id, address indexed owner, uint256 coinAmount, uint256 quoteAmount);
    event Funded(address indexed from, uint256 indexed currency, uint256 amount);
    event EpochStarted(uint256 indexed day, uint256 coinRate, uint256 quoteRate);

    modifier guarded() {
        require(_lock == 1, "Timed: reentrant");
        _lock = 2;
        _;
        _lock = 1;
    }

    constructor(address underlying_) {
        underlying = IStakeModule(underlying_);
        coin = IStakeModule(underlying_).token();
        quote = IStakeModule(underlying_).quote();
        require(coin != address(0) && quote != address(0) && coin != quote, "Timed: underlying");
        genesisDay = block.timestamp / DAY;
        lastDay = genesisDay;
        lastUpdate = uint64(block.timestamp);
    }

    // ---------------------------------------------------------------- members

    /// @notice Stakes `amount` of the coin, locked for `lockDays` (0, 30, 60 or 90) from activation. Returns the position id.
    function deposit(uint256 amount, uint16 lockDays) external guarded returns (uint256 id) {
        uint256 mult = multiplierBps(lockDays);
        _caughtUp();
        uint256 before = IERC20Lite(coin).balanceOf(address(this));
        _call(coin, abi.encodeWithSignature("transferFrom(address,address,uint256)", msg.sender, address(this), amount));
        uint256 got = IERC20Lite(coin).balanceOf(address(this)) - before;
        uint256 unit = got * mult / 100_000;
        require(unit != 0, "Timed: amount");
        uint256 inVault = underlying.staked(address(this));
        _call(coin, abi.encodeWithSignature("approve(address,uint256)", address(underlying), got));
        underlying.stake(got);
        require(underlying.staked(address(this)) - inVault == got, "Timed: stake"); // the coin must arrive whole

        uint256 day = block.timestamp / DAY + ACTIVATION_DAYS;
        addAt[day] += BASE_UNITS * unit;
        for (uint256 j = 1; j <= MAX_STEPS; ++j) addAt[day + j * STEP_DAYS] += unit;
        uint64 activation = uint64(day * DAY);
        uint64 lockEnd = activation + uint64(uint256(lockDays) * DAY);
        id = _positions.length;
        _positions.push(Position(msg.sender, lockDays, false, activation, lockEnd, 0, activation, got, unit));
        _positionsOf[msg.sender].push(id);
        totalPrincipal += got;
        emit Deposited(id, msg.sender, got, lockDays, activation, lockEnd);
    }

    /// @notice Stops position `id` earning now, once its lock has ended. Its coin can be withdrawn after the cooldown.
    function requestUnstake(uint256 id) external guarded {
        Position storage p = _positions[id];
        require(p.owner == msg.sender, "Timed: owner");
        require(p.requestedAt == 0, "Timed: requested");
        require(block.timestamp >= p.lockEnd, "Timed: locked"); // lockEnd >= activation, so it is earning by now
        _caughtUp();
        _settle(id);
        uint256 k = _steps(p, block.timestamp);
        totalWeight -= p.unit * (BASE_UNITS + k); // its activation and passed steps are all applied by now
        uint256 actDay = p.activation / DAY;
        for (uint256 j = k + 1; j <= MAX_STEPS; ++j) subAt[actDay + j * STEP_DAYS] += p.unit;
        p.requestedAt = uint64(block.timestamp);
        emit UnstakeRequested(id, msg.sender, uint64(block.timestamp + COOLDOWN));
    }

    /// @notice After the cooldown, returns position `id`'s coin and pays what it earned.
    function withdraw(uint256 id) external guarded {
        Position storage p = _positions[id];
        require(p.owner == msg.sender, "Timed: owner");
        require(p.requestedAt != 0 && block.timestamp >= p.requestedAt + COOLDOWN, "Timed: cooldown");
        require(!p.withdrawn, "Timed: withdrawn");
        _caughtUp();
        p.withdrawn = true;
        totalPrincipal -= p.amount;
        uint256 before = IERC20Lite(coin).balanceOf(address(this));
        underlying.unstake(p.amount);
        require(IERC20Lite(coin).balanceOf(address(this)) - before == p.amount, "Timed: unstake");
        _send(coin, msg.sender, p.amount);
        emit Withdrawn(id, msg.sender, p.amount);
        _payOwed(id);
    }

    /// @notice Pays what each listed position has earned to its owner. Anyone can call it.
    function claim(uint256[] calldata ids) external guarded {
        _caughtUp();
        for (uint256 i; i < ids.length; ++i) {
            _settle(ids[i]);
            _payOwed(ids[i]);
        }
    }

    // ---------------------------------------------------------------- funding

    /// @notice Collects this vault's earnings from the underlying vault into the queue for the next epoch. Anyone can call it.
    function harvest() external guarded returns (uint256 coinAmount, uint256 quoteAmount) {
        _caughtUp();
        uint256 c0 = IERC20Lite(coin).balanceOf(address(this));
        uint256 q0 = IERC20Lite(quote).balanceOf(address(this));
        (coinAmount, quoteAmount) = underlying.claim();
        // Rewards are counted from what the underlying says it paid, checked against what arrived (principal never sits here).
        require(IERC20Lite(coin).balanceOf(address(this)) - c0 == coinAmount, "Timed: claim");
        require(IERC20Lite(quote).balanceOf(address(this)) - q0 == quoteAmount, "Timed: claim");
        _queue(0, coinAmount, msg.sender);
        _queue(1, quoteAmount, msg.sender);
    }

    /// @notice Adds rewards in currency `i` (0 = the coin, 1 = the quote) that only this vault's members earn, streamed next epoch.
    function fund(uint256 i, uint256 amount) external guarded {
        require(i < 2, "Timed: currency");
        _caughtUp();
        address t = currency(i);
        uint256 before = IERC20Lite(t).balanceOf(address(this));
        _call(t, abi.encodeWithSignature("transferFrom(address,address,uint256)", msg.sender, address(this), amount));
        _queue(i, IERC20Lite(t).balanceOf(address(this)) - before, msg.sender);
    }

    /// @notice Processes up to `maxDays` day boundaries. Only needed after a long quiet spell (over MAX_CATCHUP_DAYS days).
    function poke(uint256 maxDays) external guarded {
        _advance(maxDays);
    }

    // ---------------------------------------------------------------- views

    function currency(uint256 i) public view returns (address) {
        return i == 0 ? coin : quote;
    }

    function multiplierBps(uint16 lockDays) public pure returns (uint256) {
        if (lockDays == 0) return 10_000;
        if (lockDays == 30) return 12_500;
        if (lockDays == 60) return 15_000;
        if (lockDays == 90) return 20_000;
        revert("Timed: lock is 0, 30, 60 or 90 days");
    }

    function positionCount() external view returns (uint256) {
        return _positions.length;
    }

    function position(uint256 id) external view returns (Position memory) {
        return _positions[id];
    }

    function positionsOf(address who) external view returns (uint256[] memory) {
        return _positionsOf[who];
    }

    /// @notice Position `id`'s weight at time `t` (0 before activation and from the unstake request on).
    function weightAt(uint256 id, uint256 t) public view returns (uint256) {
        Position storage p = _positions[id];
        if (t < p.activation || (p.requestedAt != 0 && t >= p.requestedAt)) return 0;
        return p.unit * (BASE_UNITS + _steps(p, t));
    }

    /// @notice What position `id` could claim, counted up to the last update (anyone's interaction brings it to now).
    function earned(uint256 id) external view returns (uint256 coinAmount, uint256 quoteAmount) {
        uint256[2] memory e = _earnedTo(id, lastUpdate);
        return (owed[id][0] + e[0], owed[id][1] + e[1]);
    }

    function accAt(uint256 day) external view returns (uint256 coinAcc, uint256 quoteAcc) {
        return (_accAt[day][0], _accAt[day][1]);
    }

    /// @notice The day index at which the current epoch ends (rewards queued now start streaming then).
    function nextEpochDay() public view returns (uint256) {
        return lastDay + EPOCH_DAYS - (lastDay - genesisDay) % EPOCH_DAYS;
    }

    // ---------------------------------------------------------------- accounting

    function _caughtUp() private {
        _advance(MAX_CATCHUP_DAYS);
        require(lastDay == block.timestamp / DAY, "Timed: call poke first");
    }

    /// Walks the daily grid to now: at each boundary, accrue, record the accumulator, apply scheduled weight, roll epochs.
    function _advance(uint256 maxDays) private {
        uint256 today = block.timestamp / DAY;
        uint256 d = lastDay;
        for (uint256 n; d < today && n < maxDays; ++n) {
            ++d;
            _accrue(d * DAY);
            _accAt[d] = acc;
            totalWeight = totalWeight + addAt[d] - subAt[d];
            if ((d - genesisDay) % EPOCH_DAYS == 0) _roll(d);
        }
        lastDay = d;
        if (d == today) _accrue(block.timestamp);
    }

    function _accrue(uint256 t) private {
        uint256 dt = t - lastUpdate;
        if (dt == 0) return;
        for (uint256 i; i < 2; ++i) {
            if (rate[i] == 0) continue;
            if (totalWeight != 0) acc[i] += rate[i] * dt * E18 / totalWeight;
            else queued[i] += rate[i] * dt / E18; // streamed while nobody was earning: kept for the next epoch
        }
        lastUpdate = uint64(t);
    }

    function _roll(uint256 day) private {
        for (uint256 i; i < 2; ++i) {
            uint256 r = queued[i] * E18 / (EPOCH_DAYS * DAY);
            rate[i] = r;
            queued[i] -= r * (EPOCH_DAYS * DAY) / E18; // rounding dust stays queued
        }
        emit EpochStarted(day, rate[0], rate[1]);
    }

    function _queue(uint256 i, uint256 amount, address from) private {
        if (amount == 0) return;
        queued[i] += amount;
        funded[i] += amount;
        emit Funded(from, i, amount);
    }

    function _steps(Position storage p, uint256 t) private view returns (uint256 k) {
        k = (t - p.activation) / (STEP_DAYS * DAY);
        if (k > MAX_STEPS) k = MAX_STEPS;
    }

    /// Earnings of position `id` from settledAt to `t`, segment by segment between its seniority steps. Every step lands on
    /// a day boundary, so the accumulator at each one is on record.
    function _earnedTo(uint256 id, uint256 t) private view returns (uint256[2] memory e) {
        Position storage p = _positions[id];
        uint256 end = p.requestedAt != 0 && p.requestedAt < t ? p.requestedAt : t;
        uint256 from = p.settledAt;
        if (from >= end) return e;
        uint256[2] memory start = from == p.activation ? _accAt[p.activation / DAY] : _accSnap[id];
        uint256 k = _steps(p, from);
        while (true) {
            uint256 next = k < MAX_STEPS ? p.activation + (k + 1) * STEP_DAYS * DAY : type(uint256).max;
            bool last = next >= end;
            uint256[2] memory stop = last ? acc : _accAt[next / DAY]; // end is always lastUpdate here (see callers)
            uint256 w = p.unit * (BASE_UNITS + k);
            for (uint256 i; i < 2; ++i) e[i] += w * (stop[i] - start[i]) / E36;
            if (last) break;
            start = stop;
            ++k;
        }
    }

    /// Books position `id`'s earnings up to now (or its unstake request). Call only when caught up.
    function _settle(uint256 id) private {
        Position storage p = _positions[id];
        uint256 end = p.requestedAt != 0 ? p.requestedAt : block.timestamp;
        if (p.settledAt >= end) return;
        uint256[2] memory e = _earnedTo(id, block.timestamp);
        owed[id][0] += e[0];
        owed[id][1] += e[1];
        p.settledAt = uint64(end);
        _accSnap[id] = acc;
    }

    function _payOwed(uint256 id) private {
        address to = _positions[id].owner;
        uint256 c = owed[id][0];
        uint256 q = owed[id][1];
        if (c == 0 && q == 0) return;
        owed[id][0] = 0;
        owed[id][1] = 0;
        paid[0] += c;
        paid[1] += q;
        if (c != 0) _send(coin, to, c);
        if (q != 0) _send(quote, to, q);
        emit Claimed(id, to, c, q);
    }

    function _send(address t, address to, uint256 amount) private {
        _call(t, abi.encodeWithSignature("transfer(address,uint256)", to, amount));
    }

    function _call(address t, bytes memory data) private {
        (bool ok, bytes memory ret) = t.call(data);
        require(ok && (ret.length == 0 || abi.decode(ret, (bool))) && t.code.length != 0, "Timed: transfer");
    }
}
