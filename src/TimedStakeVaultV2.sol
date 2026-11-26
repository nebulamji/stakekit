// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {DayGridRewards} from "./DayGridRewards.sol";

interface IERC20V {
    function balanceOf(address) external view returns (uint256);
}

/// @title TimedStakeVaultV2
/// @notice Long-term staking for a coin. Members stake the coin here, and the coin's fee router (or anyone, through
/// `fund`) shares fees with them as they arrive, in the coin (currency 0) or its quote token (currency 1). Nothing is
/// promised: members share whatever arrives, under these rules (accounting: DayGridRewards):
///   - Funding cycle: rewards that arrive during one 7-day epoch are streamed evenly across the next epoch, so nobody can
///     stake just before a payout.
///   - Activation: a deposit made on day d earns from the start of day d+2, so at least 24 hours after it arrives.
///   - Weight: amount x lock multiplier x seniority. Locks run from activation: 0, 30, 90, 180, 365 or 730 days, worth 1x,
///     1.25x, 1.75x, 2.5x, 4x or 5x. Seniority adds 5% of the base for each full 30 days earning, up to +100% after 20
///     months. Fees are shared per unit of weight per second, so a position's share follows its weight and the time it
///     is eligible.
///   - Extend: a position's lock can only grow. The higher multiplier counts from the next day; seniority keeps running.
///   - Unstake: once the lock has ended, `requestUnstake` takes the position out of the sharing at once. The coin can be
///     withdrawn 7 days later. Its share up to the request stays claimable.
/// The coin staked here is held here, apart from shared fees. No owner, no upgrade, no fee and no way to move a member's
/// coin or share except to that member.
contract TimedStakeVaultV2 is DayGridRewards {
    uint256 public constant COOLDOWN = 7 days;

    address public immutable coin;
    address public immutable quote;

    struct Position {
        address owner;
        uint16 lockDays;
        bool withdrawn;
        uint64 activation;
        uint64 lockEnd;
        uint64 requestedAt; // 0 until the owner asks to unstake
        uint64 settledAt;
        uint256 amount; // coin staked
        uint256 unit; // weight unit now: amount x lock multiplier / 100_000
    }

    struct Member {
        address owner;
        uint16 lockDays;
        bool withdrawn;
        uint64 lockEnd;
        uint256 amount;
        uint256 unit;
    }

    Member[] internal _members;
    mapping(uint256 => uint256[]) internal _slotsOf; // a position's slots: the deposit, then one per extension
    mapping(address => uint256[]) internal _positionsOf;
    uint256 public totalPrincipal; // coin staked by members and not yet withdrawn

    event Deposited(uint256 indexed id, address indexed owner, uint256 amount, uint16 lockDays, uint64 activation, uint64 lockEnd);
    event Extended(uint256 indexed id, uint16 lockDays, uint64 lockEnd, uint64 from, uint256 unit);
    event UnstakeRequested(uint256 indexed id, address indexed owner, uint64 withdrawableAt);
    event Withdrawn(uint256 indexed id, address indexed owner, uint256 amount);
    event Claimed(uint256 indexed id, address indexed owner, uint256 coinAmount, uint256 quoteAmount);

    constructor(address coin_, address quote_) DayGridRewards(20, 30, 20) {
        require(coin_.code.length != 0 && quote_.code.length != 0 && coin_ != quote_, "Vault: tokens");
        coin = coin_;
        quote = quote_;
    }

    // ---------------------------------------------------------------- members

    /// @notice Stakes `amount` of the coin, locked for `lockDays` (0, 30, 90, 180, 365 or 730) from activation.
    function deposit(uint256 amount, uint16 lockDays) external guarded returns (uint256 id) {
        uint256 mult = multiplierBps(lockDays);
        _caughtUp();
        uint256 got = _pull(coin, amount);
        uint256 unit = got * mult / 100_000;
        uint256 slot = _open(unit);
        uint64 activation = _slots[slot].activation;
        uint64 lockEnd = activation + uint64(uint256(lockDays) * DAY);
        id = _members.length;
        _members.push(Member(msg.sender, lockDays, false, lockEnd, got, unit));
        _slotsOf[id].push(slot);
        _positionsOf[msg.sender].push(id);
        totalPrincipal += got;
        emit Deposited(id, msg.sender, got, lockDays, activation, lockEnd);
    }

    /// @notice Lengthens position `id`'s lock to `lockDays` (longer only). The higher multiplier counts from the next day
    /// (or from activation, if that is later); seniority keeps its clock.
    function extend(uint256 id, uint16 lockDays) external guarded {
        Member storage m = _members[id];
        require(m.owner == msg.sender, "Vault: owner");
        Slot storage first = _slots[_slotsOf[id][0]];
        require(first.endedAt == 0, "Vault: requested");
        require(lockDays > m.lockDays, "Vault: longer only");
        uint256 unit = m.amount * multiplierBps(lockDays) / 100_000;
        uint256 extra = unit - m.unit;
        require(extra != 0, "Vault: no change");
        _caughtUp();
        uint256 day = block.timestamp / DAY + 1;
        if (day < first.activation / DAY) day = first.activation / DAY;
        _slotsOf[id].push(_openAt(extra, day, first.clockStart));
        m.lockDays = lockDays;
        m.lockEnd = first.activation + uint64(uint256(lockDays) * DAY);
        m.unit = unit;
        emit Extended(id, lockDays, m.lockEnd, uint64(day * DAY), unit);
    }

    /// @notice Stops position `id` earning now, once its lock has ended. Its coin can be withdrawn after the cooldown.
    function requestUnstake(uint256 id) external guarded {
        Member storage m = _members[id];
        require(m.owner == msg.sender, "Vault: owner");
        require(_slots[_slotsOf[id][0]].endedAt == 0, "Vault: requested");
        require(block.timestamp >= m.lockEnd, "Vault: locked"); // lockEnd >= activation, so it is earning by now
        _caughtUp();
        uint256[] storage slots = _slotsOf[id];
        for (uint256 i; i < slots.length; ++i) _close(slots[i]);
        emit UnstakeRequested(id, msg.sender, uint64(block.timestamp + COOLDOWN));
    }

    /// @notice After the cooldown, returns position `id`'s coin and pays what it earned.
    function withdraw(uint256 id) external guarded {
        Member storage m = _members[id];
        uint64 requestedAt = _slots[_slotsOf[id][0]].endedAt;
        require(m.owner == msg.sender, "Vault: owner");
        require(requestedAt != 0 && block.timestamp >= requestedAt + COOLDOWN, "Vault: cooldown");
        require(!m.withdrawn, "Vault: withdrawn");
        _caughtUp();
        m.withdrawn = true;
        totalPrincipal -= m.amount;
        _send(coin, msg.sender, m.amount);
        emit Withdrawn(id, msg.sender, m.amount);
        _payOwed(id);
    }

    /// @notice Pays what each listed position has earned to its owner. Anyone can call it.
    function claim(uint256[] calldata ids) external guarded {
        _caughtUp();
        for (uint256 i; i < ids.length; ++i) {
            require(ids[i] < _members.length, "Vault: id");
            uint256[] storage slots = _slotsOf[ids[i]];
            for (uint256 j; j < slots.length; ++j) _settle(slots[j]);
            _payOwed(ids[i]);
        }
    }

    // ---------------------------------------------------------------- funding

    /// @notice Adds rewards in currency `i` (0 = the coin, 1 = the quote) for members, streamed over the next epoch. Anyone.
    function fund(uint256 i, uint256 amount) external guarded {
        require(i < 2, "Vault: currency");
        _caughtUp();
        _queue(i, _pull(currency(i), amount), msg.sender);
    }

    // ---------------------------------------------------------------- views

    function currency(uint256 i) public view returns (address) {
        return i == 0 ? coin : quote;
    }

    function multiplierBps(uint16 lockDays) public pure returns (uint256) {
        if (lockDays == 0) return 10_000;
        if (lockDays == 30) return 12_500;
        if (lockDays == 90) return 17_500;
        if (lockDays == 180) return 25_000;
        if (lockDays == 365) return 40_000;
        if (lockDays == 730) return 50_000;
        revert("Vault: lock is 0, 30, 90, 180, 365 or 730 days");
    }

    function positionCount() external view returns (uint256) {
        return _members.length;
    }

    function position(uint256 id) external view returns (Position memory) {
        Member storage m = _members[id];
        Slot storage s = _slots[_slotsOf[id][0]];
        return Position(m.owner, m.lockDays, m.withdrawn, s.activation, m.lockEnd, s.endedAt, s.settledAt, m.amount, m.unit);
    }

    function positionsOf(address who) external view returns (uint256[] memory) {
        return _positionsOf[who];
    }

    function slotsOf(uint256 id) external view returns (uint256[] memory) {
        return _slotsOf[id];
    }

    /// @notice Position `id`'s weight at time `t` (0 before activation and from the unstake request on).
    function weightAt(uint256 id, uint256 t) external view returns (uint256 w) {
        uint256[] storage slots = _slotsOf[id];
        for (uint256 i; i < slots.length; ++i) w += slotWeightAt(slots[i], t);
    }

    /// @notice What position `id` could claim, counted up to the last update (anyone's interaction brings it to now).
    function earned(uint256 id) external view returns (uint256 coinAmount, uint256 quoteAmount) {
        uint256[] storage slots = _slotsOf[id];
        for (uint256 i; i < slots.length; ++i) {
            (uint256 c, uint256 q) = slotEarned(slots[i]);
            coinAmount += c;
            quoteAmount += q;
        }
    }

    /// @notice Earned and booked for position `id` but not yet paid, in currency `i`.
    function owed(uint256 id, uint256 i) external view returns (uint256 amount) {
        uint256[] storage slots = _slotsOf[id];
        for (uint256 j; j < slots.length; ++j) amount += slotOwed[slots[j]][i];
    }

    // ---------------------------------------------------------------- transfers

    function _payOwed(uint256 id) private {
        uint256 c = 0;
        uint256 q = 0;
        uint256[] storage slots = _slotsOf[id];
        for (uint256 j; j < slots.length; ++j) {
            (uint256 a0, uint256 a1) = _takeOwed(slots[j]);
            c += a0;
            q += a1;
        }
        if (c == 0 && q == 0) return;
        address to = _members[id].owner;
        if (c != 0) _send(coin, to, c);
        if (q != 0) _send(quote, to, q);
        emit Claimed(id, to, c, q);
    }

    function _pull(address t, uint256 amount) private returns (uint256 got) {
        uint256 before = IERC20V(t).balanceOf(address(this));
        _call(t, abi.encodeWithSignature("transferFrom(address,address,uint256)", msg.sender, address(this), amount));
        got = IERC20V(t).balanceOf(address(this)) - before;
    }

    function _send(address t, address to, uint256 amount) private {
        _call(t, abi.encodeWithSignature("transfer(address,uint256)", to, amount));
    }

    function _call(address t, bytes memory data) private {
        (bool ok, bytes memory ret) = t.call(data);
        require(ok && (ret.length == 0 || (ret.length >= 32 && abi.decode(ret, (bool)))), "Vault: transfer");
    }
}
