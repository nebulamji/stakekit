// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

interface IERC20Min {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
}

interface IStakeVault {
    function sync() external;
}

/// Pons's creator-fee escrow: credits a coin's creator fees to its recipient, which claims them itself.
interface IPonsEscrow {
    function balanceOfToken(address recipient, address token) external view returns (uint256);
    function claimToken(address token) external;
}

/// @title StakeSplitter
/// @notice A coin's creator-fee recipient that shares the fees with the coin's stakers. Point a coin's creator fees
/// here and every fee that arrives is split at a share fixed when the splitter was made: `HOLDER_BPS` goes to the
/// coin's staking vault (QHooks' open QStakeModule, which streams it to stakers over a day), the rest to the payee.
///
/// The holders' share is immutable: a buyer is asked to hold partly because of it, and a share that could be lowered
/// later is not one worth pricing in. The payee can move its own part to another address; nothing reaches the
/// holders' part. There is no owner and no upgrade.
///
/// The only outbound calls are: the escrow named at creation (one of the factory's allowlisted escrows, or none),
/// which pays this contract; the two tokens; and the vault's `sync()`. Fees pushed straight to this address (any
/// launchpad that pays its recipient by transfer) are split the same way. A payee that cannot take its part leaves
/// it on the ledger, to be paid on a later harvest; the holders' part is sent regardless.
contract StakeSplitter {
    uint256 internal constant BPS = 10_000;

    address public immutable coin;
    address public immutable quote;
    address public immutable vault;
    /// @notice The fee escrow this splitter claims from (Pons), or zero when fees are pushed to it.
    address public immutable escrow;
    /// @notice The stakers' share of every fee, in hundredths of a percent.
    uint16 public immutable HOLDER_BPS;

    address public payee;
    /// @notice The payee's part of each asset that has not been paid yet.
    mapping(address => uint256) public payeeOwed;
    /// @notice Everything this splitter has received, per asset, and what went to stakers.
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

    constructor(address coin_, address quote_, address vault_, address escrow_, uint16 holderBps_, address payee_) {
        require(coin_ != quote_ && vault_.code.length != 0, "Splitter: setup");
        require(holderBps_ != 0 && holderBps_ <= BPS, "Splitter: share");
        require(payee_ != address(0), "Splitter: payee");
        coin = coin_;
        quote = quote_;
        vault = vault_;
        escrow = escrow_;
        HOLDER_BPS = holderBps_;
        payee = payee_;
    }

    /// @notice Claims from the escrow (if any), splits everything new, streams the stakers' part and pays the payee.
    /// Anyone can call it.
    function harvest() external guarded {
        if (escrow != address(0)) {
            _claim(quote);
            _claim(coin);
        }
        bool sent = _split(quote);
        if (_split(coin)) sent = true;
        if (sent) IStakeVault(vault).sync();
        _pay(quote);
        _pay(coin);
    }

    /// @notice Moves the payee's part to `to` from now on. Only the payee can call it.
    function setPayee(address to) external {
        require(msg.sender == payee && to != address(0), "Splitter: payee");
        emit PayeeMoved(payee, to);
        payee = to;
    }

    /// @notice What a harvest would split now, per asset, before any escrow claim.
    function pending() external view returns (uint256 quoteAmount, uint256 coinAmount, uint256 quoteInEscrow, uint256 coinInEscrow) {
        quoteAmount = _fresh(quote);
        coinAmount = _fresh(coin);
        if (escrow != address(0)) {
            quoteInEscrow = IPonsEscrow(escrow).balanceOfToken(address(this), quote);
            coinInEscrow = IPonsEscrow(escrow).balanceOfToken(address(this), coin);
        }
    }

    function _claim(address asset) private {
        if (IPonsEscrow(escrow).balanceOfToken(address(this), asset) != 0) IPonsEscrow(escrow).claimToken(asset);
    }

    function _fresh(address asset) private view returns (uint256) {
        uint256 bal = IERC20Min(asset).balanceOf(address(this));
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
        _send(asset, vault, holders);
        return true;
    }

    function _pay(address asset) private {
        uint256 amount = payeeOwed[asset];
        if (amount == 0) return;
        address to = payee;
        (bool ok, bytes memory r) = asset.call(abi.encodeCall(IERC20Min.transfer, (to, amount)));
        if (!ok || (r.length != 0 && !abi.decode(r, (bool)))) return; // stays owed; paid on a later harvest
        payeeOwed[asset] = 0;
        emit PayeePaid(to, asset, amount);
    }

    function _send(address asset, address to, uint256 amount) private {
        (bool ok, bytes memory r) = asset.call(abi.encodeCall(IERC20Min.transfer, (to, amount)));
        require(ok && (r.length == 0 || abi.decode(r, (bool))), "Splitter: transfer");
    }
}
