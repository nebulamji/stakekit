// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title DayGridRewards
/// @notice Shared accounting for New Jazz City's time-ruled reward pools (TimedStakeVaultV2, CatPot). A pool holds slots;
/// each slot has a weight unit and earns from a day boundary at least a day after it opens. Its weight is
/// unit x (BASE_UNITS + seniority steps): one step per full STEP_DAYS since the slot's clock started, up to MAX_STEPS.
/// A slot's clock normally starts when it activates; a slot added to an existing position (a longer lock) shares that
/// position's clock, so seniority keeps running. Rewards in two currencies (0 and 1) are funded into a queue and
/// streamed evenly over the next 7-day epoch, per unit of weight per second.
///
/// Every scheduled weight change lands on a fixed daily grid (activations, seniority steps, epoch rolls) with the
/// accumulator stored at each day boundary, so a slot's earnings are exact without anyone touching it; the only off-grid
/// change is closing a slot, which stops it earning at once. Children decide who opens and closes slots and where
/// earnings go.
abstract contract DayGridRewards {
    uint256 public constant DAY = 1 days;
    uint256 public constant EPOCH_DAYS = 7;
    uint256 public constant ACTIVATION_DAYS = 2;
    uint256 public constant MAX_CATCHUP_DAYS = 120;
    uint256 internal constant E18 = 1e18;
    uint256 internal constant E36 = 1e36;

    uint256 public immutable BASE_UNITS;
    uint256 public immutable STEP_DAYS;
    uint256 public immutable MAX_STEPS;
    uint256 public immutable genesisDay;

    struct Slot {
        uint64 activation; // day boundary it begins earning
        uint64 clockStart; // day boundary its seniority counts from (<= activation)
        uint64 endedAt; // 0 while open; once closed it earns nothing more
        uint64 settledAt; // earnings are counted up to here
        uint256 unit;
    }

    Slot[] internal _slots;
    mapping(uint256 => uint256[2]) internal _accSnap; // accumulator at settledAt (unused while settledAt == activation)
    /// @notice Earned and not yet paid, per slot and currency.
    mapping(uint256 => uint256[2]) public slotOwed;

    uint256 public totalWeight;
    uint256 public lastDay; // last day boundary processed
    uint64 public lastUpdate;
    uint256[2] public acc; // reward per unit of weight, scaled by 1e36
    uint256[2] public rate; // reward per second this epoch, scaled by 1e18
    uint256[2] public queued; // arrived this epoch; streams over the next one
    uint256[2] public funded; // all rewards ever received
    uint256[2] public paid; // all rewards ever taken out of the books (paid out, or forfeited onward)
    mapping(uint256 => uint256) public addAt; // weight joining at the start of a day
    mapping(uint256 => uint256) public subAt; // scheduled weight cancelled by a close
    mapping(uint256 => uint256[2]) internal _accAt; // accumulator at the start of a day

    uint256 private _lock = 1;

    event Funded(address indexed from, uint256 indexed currency, uint256 amount);
    event EpochStarted(uint256 indexed day, uint256 rate0, uint256 rate1);

    modifier guarded() {
        require(_lock == 1, "Grid: reentrant");
        _lock = 2;
        _;
        _lock = 1;
    }

    constructor(uint256 baseUnits_, uint256 stepDays_, uint256 maxSteps_) {
        require(baseUnits_ != 0 && stepDays_ != 0 && maxSteps_ <= 52, "Grid: shape");
        BASE_UNITS = baseUnits_;
        STEP_DAYS = stepDays_;
        MAX_STEPS = maxSteps_;
        genesisDay = block.timestamp / DAY;
        lastDay = genesisDay;
        lastUpdate = uint64(block.timestamp);
    }

    /// @notice Processes up to `maxDays` day boundaries. Only needed after a long quiet spell (over MAX_CATCHUP_DAYS days).
    function poke(uint256 maxDays) external guarded {
        _advance(maxDays);
    }

    // ---------------------------------------------------------------- views

    /// @notice Slot `slot`'s weight at time `t` (0 before activation and from its close on).
    function slotWeightAt(uint256 slot, uint256 t) public view returns (uint256) {
        Slot storage s = _slots[slot];
        if (t < s.activation || (s.endedAt != 0 && t >= s.endedAt)) return 0;
        return s.unit * (BASE_UNITS + _steps(s, t));
    }

    /// @notice What slot `slot` could be paid, counted up to the last update (anyone's interaction brings it to now).
    function slotEarned(uint256 slot) public view returns (uint256 amount0, uint256 amount1) {
        uint256[2] memory e = _earnedTo(slot, lastUpdate);
        return (slotOwed[slot][0] + e[0], slotOwed[slot][1] + e[1]);
    }

    function slotInfo(uint256 slot) external view returns (Slot memory) {
        return _slots[slot];
    }

    function slotCount() external view returns (uint256) {
        return _slots.length;
    }

    function accAt(uint256 day) external view returns (uint256 acc0, uint256 acc1) {
        return (_accAt[day][0], _accAt[day][1]);
    }

    /// @notice The day index at which the current epoch ends (rewards queued now start streaming then).
    function nextEpochDay() public view returns (uint256) {
        return lastDay + EPOCH_DAYS - (lastDay - genesisDay) % EPOCH_DAYS;
    }

    // ---------------------------------------------------------------- slots

    /// Opens a slot of weight unit `unit` that starts earning, and starts its seniority clock, at the start of the day
    /// after next. Call only when caught up.
    function _open(uint256 unit) internal returns (uint256 slot) {
        uint256 day = block.timestamp / DAY + ACTIVATION_DAYS;
        return _openAt(unit, day, day * DAY);
    }

    /// Opens a slot of weight unit `unit` that starts earning at the start of day `day` (after today) with its seniority
    /// counted from `clockStart` (a day boundary, not after that day). Call only when caught up.
    function _openAt(uint256 unit, uint256 day, uint256 clockStart) internal returns (uint256 slot) {
        require(unit != 0, "Grid: unit");
        require(day > block.timestamp / DAY && clockStart % DAY == 0 && clockStart <= day * DAY, "Grid: day");
        slot = _slots.length;
        _slots.push(Slot(uint64(day * DAY), uint64(clockStart), 0, uint64(day * DAY), unit));
        Slot storage s = _slots[slot];
        uint256 k = _steps(s, day * DAY);
        addAt[day] += unit * (BASE_UNITS + k);
        uint256 clockDay = clockStart / DAY;
        for (uint256 j = k + 1; j <= MAX_STEPS; ++j) addAt[clockDay + j * STEP_DAYS] += unit;
    }

    /// Stops slot `slot` earning now: books what it earned, takes its weight off and cancels the steps still ahead.
    /// Works before activation too (then it never earns). Call only when caught up.
    function _close(uint256 slot) internal {
        Slot storage s = _slots[slot];
        require(s.endedAt == 0, "Grid: closed");
        uint256 clockDay = s.clockStart / DAY;
        if (block.timestamp < s.activation) {
            uint256 k0 = _steps(s, s.activation); // its activation has not been applied yet
            subAt[s.activation / DAY] += s.unit * (BASE_UNITS + k0);
            for (uint256 j = k0 + 1; j <= MAX_STEPS; ++j) subAt[clockDay + j * STEP_DAYS] += s.unit;
        } else {
            _settle(slot);
            uint256 k = _steps(s, block.timestamp);
            totalWeight -= s.unit * (BASE_UNITS + k); // its activation and passed steps are all applied by now
            for (uint256 j = k + 1; j <= MAX_STEPS; ++j) subAt[clockDay + j * STEP_DAYS] += s.unit;
        }
        s.endedAt = uint64(block.timestamp);
        s.settledAt = uint64(block.timestamp);
        _accSnap[slot] = acc;
    }

    /// Books slot `slot`'s earnings up to now (or its close). Call only when caught up.
    function _settle(uint256 slot) internal {
        Slot storage s = _slots[slot];
        uint256 end = s.endedAt != 0 ? s.endedAt : block.timestamp;
        if (s.settledAt >= end) return;
        uint256[2] memory e = _earnedTo(slot, block.timestamp);
        slotOwed[slot][0] += e[0];
        slotOwed[slot][1] += e[1];
        s.settledAt = uint64(end);
        _accSnap[slot] = acc;
    }

    /// Takes slot `slot`'s owed amounts out of the books (the child sends them on).
    function _takeOwed(uint256 slot) internal returns (uint256 a0, uint256 a1) {
        a0 = slotOwed[slot][0];
        a1 = slotOwed[slot][1];
        slotOwed[slot][0] = 0;
        slotOwed[slot][1] = 0;
        paid[0] += a0;
        paid[1] += a1;
    }

    function _queue(uint256 i, uint256 amount, address from) internal {
        if (amount == 0) return;
        queued[i] += amount;
        funded[i] += amount;
        emit Funded(from, i, amount);
    }

    // ---------------------------------------------------------------- the grid

    function _caughtUp() internal {
        _advance(MAX_CATCHUP_DAYS);
        require(lastDay == block.timestamp / DAY, "Grid: call poke first");
    }

    /// Walks the daily grid to now: at each boundary, accrue, record the accumulator, apply scheduled weight, roll epochs.
    function _advance(uint256 maxDays) internal {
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
            // What the epoch streams, rounded up, comes off the queue: the stream can never pay out more than it took.
            // (r * EPOCH <= queued * 1e18, so this never exceeds the queue.)
            queued[i] -= (r * (EPOCH_DAYS * DAY) + E18 - 1) / E18;
        }
        emit EpochStarted(day, rate[0], rate[1]);
    }

    function _steps(Slot storage s, uint256 t) internal view returns (uint256 k) {
        k = (t - s.clockStart) / (STEP_DAYS * DAY);
        if (k > MAX_STEPS) k = MAX_STEPS;
    }

    /// Earnings of slot `slot` from settledAt to `t`, segment by segment between its seniority steps. Every step lands on
    /// a day boundary, so the accumulator at each one is on record. `t` is always lastUpdate here (callers: _settle when
    /// caught up, and the slotEarned view), so the last segment ends at the live accumulator.
    function _earnedTo(uint256 slot, uint256 t) internal view returns (uint256[2] memory e) {
        Slot storage s = _slots[slot];
        uint256 end = s.endedAt != 0 && s.endedAt < t ? s.endedAt : t;
        uint256 from = s.settledAt;
        if (from >= end) return e;
        uint256[2] memory start = from == s.activation ? _accAt[s.activation / DAY] : _accSnap[slot];
        uint256 k = _steps(s, from);
        while (true) {
            uint256 next = k < MAX_STEPS ? s.clockStart + (k + 1) * STEP_DAYS * DAY : type(uint256).max;
            bool last = next >= end;
            uint256[2] memory stop = last ? acc : _accAt[next / DAY];
            uint256 w = s.unit * (BASE_UNITS + k);
            for (uint256 i; i < 2; ++i) e[i] += w * (stop[i] - start[i]) / E36;
            if (last) break;
            start = stop;
            ++k;
        }
    }
}
