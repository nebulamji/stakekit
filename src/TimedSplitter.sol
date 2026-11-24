// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

interface IERC20T {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
    function approve(address, uint256) external returns (bool);
}

interface IPonsEscrowT {
    function balanceOfToken(address recipient, address token) external view returns (uint256);
    function claimToken(address token) external;
}

interface ITimedStakeVault {
    function coin() external view returns (address);
    function quote() external view returns (address);
    function fund(uint256 i, uint256 amount) external;
    function poke(uint256 maxDays) external;
}

/// @title TimedSplitter
/// @notice A Pons coin's creator-fee recipient that funds a TimedStakeVault. Every fee it claims from the Pons escrow is
/// split: HOLDER_BPS goes into the vault's members-only funding queue (`fund`), streamed over the vault's next 7-day epoch
/// under its rules, and the rest goes to the payee. Unlike a StakeKit splitter, nothing reaches the coin's plain staking
/// module, so only TimedStakeVault members earn the holders' share.
///
/// No owner, no upgrade; the holders' share, the vault and the escrow are fixed. The payee alone can move the payee's part
/// to a new wallet. If the vault refuses a funding (it never should), that share is kept for the holders and retried on the
/// next harvest; the payee is paid either way. `harvest` is permissionless.
contract TimedSplitter {
    uint256 internal constant BPS = 10_000;

    address public immutable coin;
    address public immutable quote;
    ITimedStakeVault public immutable vault;
    IPonsEscrowT public immutable escrow;
    uint16 public immutable HOLDER_BPS;

    address public payee;
    /// @notice Per asset: the payee's part not yet paid, and the holders' part not yet funded into the vault.
    mapping(address => uint256) public payeeOwed;
    mapping(address => uint256) public holdersOwed;
    /// @notice Per asset: everything received, and everything funded into the vault for its members.
    mapping(address => uint256) public received;
    mapping(address => uint256) public toHolders;

    uint256 private _entered;

    event Harvested(address indexed asset, uint256 amount, uint256 holders, uint256 payee);
    event HoldersFunded(address indexed asset, uint256 amount);
    event PayeePaid(address indexed payee, address indexed asset, uint256 amount);
    event PayeeMoved(address indexed from, address indexed to);

    modifier guarded() {
        require(_entered == 0, "Splitter: busy");
        _entered = 1;
        _;
        _entered = 0;
    }

    constructor(address vault_, address escrow_, uint16 holderBps_, address payee_) {
        require(vault_.code.length != 0 && escrow_.code.length != 0, "Splitter: setup");
        require(holderBps_ != 0 && holderBps_ <= BPS, "Splitter: share");
        require(payee_ != address(0), "Splitter: payee");
        vault = ITimedStakeVault(vault_);
        coin = ITimedStakeVault(vault_).coin();
        quote = ITimedStakeVault(vault_).quote();
        escrow = IPonsEscrowT(escrow_);
        HOLDER_BPS = holderBps_;
        payee = payee_;
    }

    /// @notice Claims the coin's fees from the Pons escrow, funds the vault's members with HOLDER_BPS and pays the payee.
    function harvest() external guarded {
        if (escrow.balanceOfToken(address(this), quote) != 0) escrow.claimToken(quote);
        if (escrow.balanceOfToken(address(this), coin) != 0) escrow.claimToken(coin);
        vault.poke(120); // keeps the vault's day grid current so `fund` never refuses for being behind
        _split(quote, 1);
        _split(coin, 0);
        _pay(quote);
        _pay(coin);
    }

    /// @notice Moves the payee's part to `to` from now on. Only the payee can call it.
    function setPayee(address to) external {
        require(msg.sender == payee && to != address(0), "Splitter: payee");
        emit PayeeMoved(payee, to);
        payee = to;
    }

    /// @notice What a harvest would split now (already here) and what is waiting at the escrow, per asset.
    function pending() external view returns (uint256 quoteAmount, uint256 coinAmount, uint256 quoteWaiting, uint256 coinWaiting) {
        quoteAmount = _fresh(quote);
        coinAmount = _fresh(coin);
        quoteWaiting = escrow.balanceOfToken(address(this), quote);
        coinWaiting = escrow.balanceOfToken(address(this), coin);
    }

    function _fresh(address asset) private view returns (uint256) {
        uint256 bal = IERC20T(asset).balanceOf(address(this));
        uint256 held = payeeOwed[asset] + holdersOwed[asset];
        return bal > held ? bal - held : 0;
    }

    function _split(address asset, uint256 i) private {
        uint256 fresh = _fresh(asset);
        if (fresh != 0) {
            uint256 holders = fresh * HOLDER_BPS / BPS;
            received[asset] += fresh;
            payeeOwed[asset] += fresh - holders;
            holdersOwed[asset] += holders;
            emit Harvested(asset, fresh, holders, fresh - holders);
        }
        uint256 due = holdersOwed[asset];
        if (due == 0) return;
        _approve(asset, due);
        try vault.fund(i, due) {
            holdersOwed[asset] = 0;
            toHolders[asset] += due;
            emit HoldersFunded(asset, due);
        } catch {
            _approve(asset, 0); // stays owed to the holders; funded on a later harvest
        }
    }

    function _pay(address asset) private {
        uint256 amount = payeeOwed[asset];
        if (amount == 0) return;
        address to = payee;
        payeeOwed[asset] = 0;
        (bool ok, bytes memory r) = asset.call(abi.encodeCall(IERC20T.transfer, (to, amount)));
        if (!(ok && (r.length == 0 || abi.decode(r, (bool))))) {
            payeeOwed[asset] = amount; // stays owed; paid on a later harvest
            return;
        }
        emit PayeePaid(to, asset, amount);
    }

    function _approve(address asset, uint256 amount) private {
        (bool ok, bytes memory r) = asset.call(abi.encodeCall(IERC20T.approve, (address(vault), amount)));
        require(ok && (r.length == 0 || abi.decode(r, (bool))), "Splitter: approve");
    }
}
