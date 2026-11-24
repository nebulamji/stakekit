// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

interface IERC20R {
    function transfer(address, uint256) external returns (bool);
}

/// The QHooks module surface the router reads (QModuleBase).
interface IBuilderVault {
    function claimBuilder() external returns (uint256, uint256);
    function builderPaid(uint256 i) external view returns (uint256);
    function currency(uint256 i) external view returns (address);
}

/// @title StakeFeeRouter
/// @notice The builder of every StakeKitV3 vault: each vault's builder share (10% of what its stakers receive) is paid
/// here and split for good: 70% to New Jazz City, 20% to the coin's bringer (whoever integrated it, named by the coin's
/// fee recipient at setup), 10% to QHooks, whose open staking module every vault is. With no bringer, its part goes to
/// New Jazz City. QHooks' part accrues here until New Jazz City names QHooks' wallet, once; then anyone can pay it out.
///
/// What a vault paid is read from the vault itself (`builderPaid`), so a builder payout that reached the router through
/// anyone's direct `claimBuilder()` is still split to the right people. Only vaults the factory registered are read.
/// No owner, no upgrade; the shares and New Jazz City's wallet are fixed at deployment.
contract StakeFeeRouter {
    uint256 internal constant BPS = 10_000;
    uint16 public constant NJC_BPS = 7_000;
    uint16 public constant BRINGER_BPS = 2_000;
    uint16 public constant QHOOKS_BPS = 1_000;

    address public immutable NJC;
    address public immutable FACTORY;
    /// @notice QHooks' wallet, named once by New Jazz City. Until then QHooks' part accrues in `qhooksOwed`.
    address public qhooks;

    mapping(address => bool) public isVault;
    mapping(address => address) public bringerOf;
    mapping(address => uint256[2]) internal _lastPaid;
    /// @notice QHooks' part, per asset, not yet paid out.
    mapping(address => uint256) public qhooksOwed;
    /// @notice Shares a recipient could not take when they were paid (account => asset => amount), for `withdraw`.
    mapping(address => mapping(address => uint256)) public owed;

    uint256 private _entered;

    event VaultRegistered(address indexed vault);
    event BringerSet(address indexed vault, address indexed bringer);
    event Settled(address indexed vault, address indexed asset, uint256 amount, uint256 toNjc, uint256 toBringer, uint256 toQhooks);
    event QhooksNamed(address indexed wallet);
    event QhooksPaid(address indexed wallet, address indexed asset, uint256 amount);
    event Owed(address indexed account, address indexed asset, uint256 amount);
    event Withdrawn(address indexed account, address indexed asset, uint256 amount);

    modifier guarded() {
        require(_entered == 0, "Router: busy");
        _entered = 1;
        _;
        _entered = 0;
    }

    constructor(address njc) {
        require(njc != address(0), "Router: njc");
        NJC = njc;
        FACTORY = msg.sender;
    }

    function registerVault(address vault) external {
        require(msg.sender == FACTORY, "Router: factory");
        if (!isVault[vault]) {
            isVault[vault] = true;
            emit VaultRegistered(vault);
        }
    }

    /// @notice The factory names a vault's bringer once, on a setup signed by the coin's fee recipient.
    function setBringer(address vault, address bringer) external {
        require(msg.sender == FACTORY, "Router: factory");
        if (bringerOf[vault] == address(0) && bringer != address(0)) {
            bringerOf[vault] = bringer;
            emit BringerSet(vault, bringer);
        }
    }

    /// @notice Collects a vault's builder share and splits everything it has paid since the last settle. Anyone can call it.
    function settle(address vault) external guarded {
        require(isVault[vault], "Router: vault");
        try IBuilderVault(vault).claimBuilder() {} catch {} // reverts when nothing is owed; the split below still runs
        address bringer = bringerOf[vault];
        for (uint256 i; i < 2; ++i) {
            uint256 paid = IBuilderVault(vault).builderPaid(i);
            uint256 last = _lastPaid[vault][i];
            if (paid <= last) continue;
            _lastPaid[vault][i] = paid;
            uint256 amount = paid - last;
            address asset = IBuilderVault(vault).currency(i);
            uint256 toQ = amount * QHOOKS_BPS / BPS;
            uint256 toB = bringer == address(0) ? 0 : amount * BRINGER_BPS / BPS;
            uint256 toN = amount - toQ - toB;
            qhooksOwed[asset] += toQ;
            _pay(asset, NJC, toN);
            if (toB != 0) _pay(asset, bringer, toB);
            emit Settled(vault, asset, amount, toN, toB, toQ);
        }
    }

    /// @notice New Jazz City names QHooks' wallet, once.
    function setQhooks(address wallet) external {
        require(msg.sender == NJC && qhooks == address(0) && wallet != address(0), "Router: qhooks");
        qhooks = wallet;
        emit QhooksNamed(wallet);
    }

    /// @notice Pays QHooks everything accrued for it in `asset`. Anyone can call it once QHooks' wallet is named.
    function payQhooks(address asset) external guarded {
        address to = qhooks;
        require(to != address(0), "Router: qhooks unset");
        uint256 amount = qhooksOwed[asset];
        require(amount != 0, "Router: nothing");
        qhooksOwed[asset] = 0;
        _send(asset, to, amount);
        emit QhooksPaid(to, asset, amount);
    }

    /// @notice Takes a share that could not be paid when it was due (for example a token that blocked the transfer).
    function withdraw(address asset) external guarded {
        uint256 amount = owed[msg.sender][asset];
        require(amount != 0, "Router: nothing");
        owed[msg.sender][asset] = 0;
        _send(asset, msg.sender, amount);
        emit Withdrawn(msg.sender, asset, amount);
    }

    /// @notice What a vault has paid the router since its last settle, per currency (0: the coin, 1: the pair).
    function unsettled(address vault) external view returns (uint256 coinAmount, uint256 quoteAmount) {
        uint256[2] memory last = _lastPaid[vault];
        uint256 p0 = IBuilderVault(vault).builderPaid(0);
        uint256 p1 = IBuilderVault(vault).builderPaid(1);
        coinAmount = p0 > last[0] ? p0 - last[0] : 0;
        quoteAmount = p1 > last[1] ? p1 - last[1] : 0;
    }

    function _pay(address asset, address to, uint256 amount) private {
        if (amount == 0) return;
        (bool ok, bytes memory r) = asset.call(abi.encodeCall(IERC20R.transfer, (to, amount)));
        if (ok && (r.length == 0 || abi.decode(r, (bool)))) return;
        owed[to][asset] += amount;
        emit Owed(to, asset, amount);
    }

    function _send(address asset, address to, uint256 amount) private {
        (bool ok, bytes memory r) = asset.call(abi.encodeCall(IERC20R.transfer, (to, amount)));
        require(ok && (r.length == 0 || abi.decode(r, (bool))), "Router: transfer");
    }
}
