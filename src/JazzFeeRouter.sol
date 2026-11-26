// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

interface IERC20R {
    function balanceOf(address) external view returns (uint256);
}

interface IRewardPool {
    function fund(uint256 i, uint256 amount) external;
    function poke(uint256 maxDays) external;
}

interface ITimedVaultR is IRewardPool {
    function coin() external view returns (address);
    function quote() external view returns (address);
}

/// @title JazzFeeRouter
/// @notice Splits the holders' share of a coin's creator fees (what a TimedSplitterV2 funds it with) between the coin's
/// holder pools, in fixed shares set at deployment:
///   - stakers: TimedStakeVault members, through its members-only `fund` (they also get every unit of rounding);
///   - CatPot: registered JazzCats, paid into each Cat's own wallet;
///   - operators: a sink for staking that does work (operator bonds). Until a sink is set, this share goes to stakers;
///   - qHooks: accrues here until qHooks' wallet is named, then anyone can pay it out.
/// Fees in the coin itself (rare) all go to stakers; CatPot takes the quote token only.
///
/// It looks like a reward pool to the splitter (`coin`, `quote`, `fund`, `poke`) and never reverts once it holds the
/// tokens: a pool that refuses a funding keeps its share owed here, retried by `distribute` (anyone). No owner, no
/// upgrade. The admin (the City's exit key) can only propose the operator sink and qHooks' wallet; each takes effect
/// after NOTICE of public notice, can be cancelled during it, and qHooks' wallet, once named, is fixed.
contract JazzFeeRouter {
    uint256 internal constant BPS = 10_000;
    uint256 public constant NOTICE = 7 days;

    address public immutable coin;
    address public immutable quote;
    ITimedVaultR public immutable stakers;
    IRewardPool public immutable catPot;
    address public immutable admin;
    uint16 public immutable STAKERS_BPS;
    uint16 public immutable CATPOT_BPS;
    uint16 public immutable OPERATOR_BPS;
    uint16 public immutable QHOOKS_BPS;

    address public operatorSink; // zero: the operator share goes to stakers
    address public qhooks; // zero: qHooks' share accrues
    address public pendingSink;
    uint64 public sinkAt;
    address public pendingQhooks;
    uint64 public qhooksAt;

    /// @notice Per asset: received, and owed to each destination but not yet delivered.
    mapping(address => uint256) public received;
    mapping(address => uint256) public stakersOwed;
    mapping(address => uint256) public catPotOwed;
    mapping(address => uint256) public operatorOwed;
    mapping(address => uint256) public qhooksOwed;
    /// @notice Per asset: delivered to each destination.
    mapping(address => uint256) public toStakers;
    mapping(address => uint256) public toCatPot;
    mapping(address => uint256) public toOperator;
    mapping(address => uint256) public toQhooks;

    uint256 private _entered;

    event Routed(address indexed asset, uint256 amount, uint256 stakers, uint256 catPot, uint256 operator, uint256 qhooks);
    event Delivered(address indexed asset, address indexed to, uint256 amount);
    event SinkProposed(address indexed sink, uint64 at);
    event SinkSet(address indexed sink);
    event QhooksProposed(address indexed wallet, uint64 at);
    event QhooksSet(address indexed wallet);
    event ProposalCancelled(address indexed was);

    modifier guarded() {
        require(_entered == 0, "Router: busy");
        _entered = 1;
        _;
        _entered = 0;
    }

    constructor(address stakers_, address catPot_, address admin_, uint16 stakersBps, uint16 catPotBps, uint16 operatorBps, uint16 qhooksBps) {
        require(stakers_.code.length != 0 && catPot_.code.length != 0 && admin_ != address(0), "Router: setup");
        require(uint256(stakersBps) + catPotBps + operatorBps + qhooksBps == BPS, "Router: shares");
        require(stakersBps >= 5_000 && stakersBps <= 7_000 && catPotBps >= 1_500 && catPotBps <= 3_000, "Router: bounds");
        stakers = ITimedVaultR(stakers_);
        coin = ITimedVaultR(stakers_).coin();
        quote = ITimedVaultR(stakers_).quote();
        catPot = IRewardPool(catPot_);
        admin = admin_;
        STAKERS_BPS = stakersBps;
        CATPOT_BPS = catPotBps;
        OPERATOR_BPS = operatorBps;
        QHOOKS_BPS = qhooksBps;
    }

    // ---------------------------------------------------------------- as a reward pool

    /// @notice Takes `amount` of currency `i` (0 = the coin, 1 = the quote) from the caller and routes it. Anyone.
    function fund(uint256 i, uint256 amount) external guarded {
        require(i < 2, "Router: currency");
        address asset = i == 0 ? coin : quote;
        uint256 before = IERC20R(asset).balanceOf(address(this));
        require(_call(asset, abi.encodeWithSignature("transferFrom(address,address,uint256)", msg.sender, address(this), amount)), "Router: pull");
        _route(asset, IERC20R(asset).balanceOf(address(this)) - before);
        _deliver(asset);
    }

    /// @notice Keeps both pools' day grids current. Never reverts.
    function poke(uint256 maxDays) external {
        try stakers.poke(maxDays) {} catch {}
        try catPot.poke(maxDays) {} catch {}
    }

    /// @notice Retries every delivery still owed (a pool that refused a funding, a sink that refused a transfer). Anyone.
    function distribute() external guarded {
        _deliver(quote);
        _deliver(coin);
    }

    /// @notice Pays qHooks what has accrued for it, once its wallet is named. Anyone.
    function payQhooks() external guarded {
        _payQhooks(quote);
        _payQhooks(coin);
    }

    // ---------------------------------------------------------------- the admin's two timelocked choices

    /// @notice Proposes where the operator share goes from NOTICE from now (zero: back to stakers). Admin only.
    function proposeOperatorSink(address sink) external {
        require(msg.sender == admin, "Router: admin");
        pendingSink = sink;
        sinkAt = uint64(block.timestamp + NOTICE);
        emit SinkProposed(sink, sinkAt);
    }

    /// @notice Carries out the proposed operator sink after its notice. Anyone.
    function setOperatorSink() external guarded {
        require(sinkAt != 0 && block.timestamp >= sinkAt, "Router: notice");
        operatorSink = pendingSink;
        delete pendingSink;
        delete sinkAt;
        emit SinkSet(operatorSink);
    }

    /// @notice Proposes qHooks' wallet, from NOTICE from now. Admin only, and only until it has been named.
    function proposeQhooks(address wallet) external {
        require(msg.sender == admin && qhooks == address(0) && wallet != address(0), "Router: qhooks");
        pendingQhooks = wallet;
        qhooksAt = uint64(block.timestamp + NOTICE);
        emit QhooksProposed(wallet, qhooksAt);
    }

    /// @notice Names qHooks' wallet after its notice, for good. Anyone.
    function setQhooks() external guarded {
        require(qhooks == address(0) && qhooksAt != 0 && block.timestamp >= qhooksAt, "Router: notice");
        qhooks = pendingQhooks;
        delete pendingQhooks;
        delete qhooksAt;
        emit QhooksSet(qhooks);
    }

    /// @notice Cancels a pending proposal during its notice (sink: true for the operator sink, false for qHooks). Admin only.
    function cancel(bool sink) external {
        require(msg.sender == admin, "Router: admin");
        if (sink) {
            emit ProposalCancelled(pendingSink);
            delete pendingSink;
            delete sinkAt;
        } else {
            emit ProposalCancelled(pendingQhooks);
            delete pendingQhooks;
            delete qhooksAt;
        }
    }

    // ---------------------------------------------------------------- routing

    function _route(address asset, uint256 amount) private {
        if (amount == 0) return;
        received[asset] += amount;
        uint256 c = 0;
        uint256 o = 0;
        uint256 q = 0;
        if (asset == quote) {
            c = amount * CATPOT_BPS / BPS;
            o = amount * OPERATOR_BPS / BPS;
            q = amount * QHOOKS_BPS / BPS;
        }
        uint256 s = amount - c - o - q; // stakers take the remainder: every unit is routed
        catPotOwed[asset] += c;
        qhooksOwed[asset] += q;
        if (operatorSink == address(0)) s += o;
        else operatorOwed[asset] += o;
        stakersOwed[asset] += s;
        emit Routed(asset, amount, s, c, operatorSink == address(0) ? 0 : o, q);
    }

    function _deliver(address asset) private {
        uint256 i = asset == coin ? 0 : 1;
        uint256 o = operatorOwed[asset];
        address sink = operatorSink;
        if (o != 0) {
            if (sink == address(0)) { // the sink was cleared: what it was owed goes to stakers (delivered below)
                operatorOwed[asset] = 0;
                stakersOwed[asset] += o;
            } else {
                operatorOwed[asset] = 0; // cleared before the transfer, restored if it fails
                if (_call(asset, abi.encodeWithSignature("transfer(address,uint256)", sink, o))) {
                    toOperator[asset] += o;
                    emit Delivered(asset, sink, o);
                } else {
                    operatorOwed[asset] = o;
                }
            }
        }
        uint256 s = stakersOwed[asset];
        if (s != 0) {
            stakersOwed[asset] = 0;
            if (_fund(stakers, asset, i, s)) {
                toStakers[asset] += s;
                emit Delivered(asset, address(stakers), s);
            } else {
                stakersOwed[asset] = s;
            }
        }
        uint256 c = catPotOwed[asset];
        if (c != 0) {
            catPotOwed[asset] = 0;
            if (_fund(catPot, asset, i, c)) {
                toCatPot[asset] += c;
                emit Delivered(asset, address(catPot), c);
            } else {
                catPotOwed[asset] = c;
            }
        }
    }

    /// Funds a pool by allowance; a pool that refuses keeps its share owed (and the allowance is withdrawn).
    function _fund(IRewardPool pool, address asset, uint256 i, uint256 amount) private returns (bool ok) {
        if (!_call(asset, abi.encodeWithSignature("approve(address,uint256)", address(pool), amount))) return false;
        try pool.fund(i, amount) {
            ok = true;
        } catch {}
        if (!ok) _call(asset, abi.encodeWithSignature("approve(address,uint256)", address(pool), 0));
    }

    function _payQhooks(address asset) private {
        address to = qhooks;
        uint256 amount = qhooksOwed[asset];
        if (to == address(0) || amount == 0) return;
        qhooksOwed[asset] = 0;
        if (_call(asset, abi.encodeWithSignature("transfer(address,uint256)", to, amount))) {
            toQhooks[asset] += amount;
            emit Delivered(asset, to, amount);
        } else {
            qhooksOwed[asset] = amount;
        }
    }

    function _call(address t, bytes memory data) private returns (bool) {
        if (t.code.length == 0) return false;
        (bool ok, bytes memory ret) = t.call(data);
        return ok && (ret.length == 0 || (ret.length >= 32 && abi.decode(ret, (bool))));
    }
}
