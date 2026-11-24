// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

interface IERC20V2 {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
}

interface IWETH {
    function deposit() external payable;
}

interface IStakeVaultV2 {
    function sync() external;
}

/// Pons's creator-fee escrow: ERC-20 pairs are credited per token, native-ETH pairs in a separate ETH ledger; the
/// recipient claims itself (ETH is sent to the caller with all remaining gas).
interface IPonsEscrowV2 {
    function balanceOfToken(address recipient, address token) external view returns (uint256);
    function claimToken(address token) external;
    function balanceOf(address recipient) external view returns (uint256);
    function claim() external returns (uint256);
}

/// A Ripples launch hook: creator income is owed per quote token and account; anyone may claim it for the account.
interface IRipplesHook {
    function owed(address token, address account) external view returns (uint256);
    function claimFor(address token, address account) external returns (uint256);
}

struct FoboKey {
    address currency0;
    address currency1;
    uint24 fee;
    int24 tickSpacing;
    address hooks;
}

/// The FOBO hook: each pool's creator fees are owed until `claimCreator` pays them; anyone may send them to the creator.
interface IFoboHook {
    function claimCreator(FoboKey calldata key, address to) external;
}

/// @title StakeSplitterV2
/// @notice A coin's creator-fee recipient that shares the fees with the coin's stakers, on Pons, Ripples and FOBO, for
/// coins paired with an ERC-20 or with native ETH. Every fee that arrives is split at a share fixed when the splitter
/// was made: `HOLDER_BPS` goes to the coin's staking vault (QHooks' open QStakeModule, which streams it to stakers over
/// a day), the rest to the payee. Native ETH is wrapped to WETH for the vault and paid to the payee as ETH.
///
/// The holders' share is immutable and the splitter has no way to move the coin's fee stream: once a coin's creator
/// fees point here, they stay here. The payee can move its own part to another address; nothing reaches the holders'
/// part. There is no owner and no upgrade.
///
/// Outbound calls: the one escrow or hook named at creation (from the factory's fixed allowlist), which pays this
/// contract; WETH's `deposit`; the two tokens; the vault's `sync()`; and the payee (its ETH, with a plain call). Fees
/// pushed straight here, by transfer or by anyone else's claim, are split the same way: income is counted by balance.
contract StakeSplitterV2 {
    uint256 internal constant BPS = 10_000;
    address internal constant ETH = address(0);

    enum Adapter {
        PUSH,
        PONS,
        RIPPLES,
        FOBO
    }

    address public immutable coin;
    /// @notice What the coin trades against: an ERC-20, or address(0) for native ETH.
    address public immutable quote;
    address public immutable vault;
    address public immutable weth;
    Adapter public immutable adapter;
    /// @notice The escrow (Pons) or hook (Ripples, FOBO) fees are claimed from; zero for push.
    address public immutable target;
    /// @notice The stakers' share of every fee, in hundredths of a percent.
    uint16 public immutable HOLDER_BPS;
    uint24 internal immutable _foboFee;
    int24 internal immutable _foboSpacing;

    address public payee;
    /// @notice The payee's part of each asset (address(0) for ETH) that has not been paid yet.
    mapping(address => uint256) public payeeOwed;
    /// @notice Everything this splitter has received, per asset (address(0) for ETH), and what went to stakers.
    mapping(address => uint256) public received;
    mapping(address => uint256) public toHolders;

    uint256 private _entered;

    event Harvested(address indexed asset, uint256 amount, uint256 holders, uint256 payee);
    event PayeePaid(address indexed payee, address indexed asset, uint256 amount);
    event PayeeMoved(address indexed from, address indexed to);

    modifier guarded() {
        require(_entered == 0, "Splitter: busy");
        _entered = 1;
        _;
        _entered = 0;
    }

    constructor(
        address coin_,
        address quote_,
        address vault_,
        address weth_,
        Adapter adapter_,
        address target_,
        uint24 foboFee_,
        int24 foboSpacing_,
        uint16 holderBps_,
        address payee_
    ) {
        require(coin_ != quote_ && coin_ != ETH && vault_.code.length != 0, "Splitter: setup");
        require(quote_ != ETH || weth_.code.length != 0, "Splitter: weth");
        require((adapter_ == Adapter.PUSH) == (target_ == address(0)), "Splitter: target");
        require(holderBps_ != 0 && holderBps_ <= BPS, "Splitter: share");
        require(payee_ != address(0), "Splitter: payee");
        coin = coin_;
        quote = quote_;
        vault = vault_;
        weth = weth_;
        adapter = adapter_;
        target = target_;
        _foboFee = foboFee_;
        _foboSpacing = foboSpacing_;
        HOLDER_BPS = holderBps_;
        payee = payee_;
    }

    /// Native-ETH fees arrive here from the escrow or the pool manager, mid-claim, from anyone's claim.
    receive() external payable {}

    /// @notice Claims from the escrow or hook, splits everything new, streams the stakers' part and pays the payee.
    /// Anyone can call it.
    function harvest() external guarded {
        _collect();
        bool sent = _split(quote);
        if (_split(coin)) sent = true;
        if (sent) IStakeVaultV2(vault).sync();
        _pay(quote);
        _pay(coin);
    }

    /// @notice Moves the payee's part to `to` from now on. Only the payee can call it.
    function setPayee(address to) external {
        require(msg.sender == payee && to != address(0), "Splitter: payee");
        emit PayeeMoved(payee, to);
        payee = to;
    }

    /// @notice The FOBO pool key this splitter claims for (empty unless the adapter is FOBO).
    function foboKey() public view returns (FoboKey memory) {
        return FoboKey(quote, coin, _foboFee, _foboSpacing, target);
    }

    /// @notice What a harvest would split now (already here, per asset) and what is waiting at the escrow or hook.
    function pending() external view returns (uint256 quoteAmount, uint256 coinAmount, uint256 quoteWaiting, uint256 coinWaiting) {
        quoteAmount = _fresh(quote);
        coinAmount = _fresh(coin);
        if (adapter == Adapter.PONS) {
            quoteWaiting = quote == ETH ? IPonsEscrowV2(target).balanceOf(address(this)) : IPonsEscrowV2(target).balanceOfToken(address(this), quote);
            coinWaiting = IPonsEscrowV2(target).balanceOfToken(address(this), coin);
        } else if (adapter == Adapter.RIPPLES) {
            quoteWaiting = IRipplesHook(target).owed(quote, address(this));
        }
        // FOBO keeps each pool's creator balance in a struct with no public reader for it; harvest claims it.
    }

    function _collect() private {
        Adapter a = adapter;
        if (a == Adapter.PONS) {
            IPonsEscrowV2 e = IPonsEscrowV2(target);
            if (quote == ETH) {
                if (e.balanceOf(address(this)) != 0) e.claim();
            } else if (e.balanceOfToken(address(this), quote) != 0) {
                e.claimToken(quote);
            }
            if (e.balanceOfToken(address(this), coin) != 0) e.claimToken(coin);
        } else if (a == Adapter.RIPPLES) {
            if (IRipplesHook(target).owed(quote, address(this)) != 0) IRipplesHook(target).claimFor(quote, address(this));
        } else if (a == Adapter.FOBO) {
            IFoboHook(target).claimCreator(foboKey(), address(this)); // returns at zero
        }
    }

    function _balance(address asset) private view returns (uint256) {
        return asset == ETH ? address(this).balance : IERC20V2(asset).balanceOf(address(this));
    }

    function _fresh(address asset) private view returns (uint256) {
        uint256 bal = _balance(asset);
        uint256 owed = payeeOwed[asset];
        return bal > owed ? bal - owed : 0;
    }

    function _split(address asset) private returns (bool sent) {
        uint256 fresh = _fresh(asset);
        if (fresh == 0) return false;
        uint256 holders = fresh * HOLDER_BPS / BPS;
        received[asset] += fresh;
        payeeOwed[asset] += fresh - holders;
        emit Harvested(asset, fresh, holders, fresh - holders);
        if (holders == 0) return false;
        toHolders[asset] += holders;
        if (asset == ETH) {
            IWETH(weth).deposit{value: holders}();
            _send(weth, vault, holders);
        } else {
            _send(asset, vault, holders);
        }
        return true;
    }

    function _pay(address asset) private {
        uint256 amount = payeeOwed[asset];
        if (amount == 0) return;
        address to = payee;
        payeeOwed[asset] = 0;
        bool ok;
        if (asset == ETH) {
            (ok,) = to.call{value: amount}("");
        } else {
            bytes memory r;
            (ok, r) = asset.call(abi.encodeCall(IERC20V2.transfer, (to, amount)));
            ok = ok && (r.length == 0 || abi.decode(r, (bool)));
        }
        if (!ok) {
            payeeOwed[asset] = amount; // stays owed; paid on a later harvest
            return;
        }
        emit PayeePaid(to, asset, amount);
    }

    function _send(address asset, address to, uint256 amount) private {
        (bool ok, bytes memory r) = asset.call(abi.encodeCall(IERC20V2.transfer, (to, amount)));
        require(ok && (r.length == 0 || abi.decode(r, (bool))), "Splitter: transfer");
    }
}
