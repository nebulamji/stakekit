// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

interface IERC20T2 {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
    function approve(address, uint256) external returns (bool);
}

interface IPonsEscrowT2 {
    function balanceOfToken(address recipient, address token) external view returns (uint256);
    function claimToken(address token) external;
}

interface IPonsFactoryT2 {
    function transferCreatorFeeRecipient(address token, address recipient) external;
}

interface ITimedStakeVault2 {
    function coin() external view returns (address);
    function quote() external view returns (address);
    function fund(uint256 i, uint256 amount) external;
    function poke(uint256 maxDays) external;
}

/// @title TimedSplitterV2
/// @notice A Pons coin's creator-fee recipient that funds a TimedStakeVault. Every fee it claims from the Pons escrow is
/// split: HOLDER_BPS goes into the vault's members-only funding queue (`fund`), streamed over the vault's next 7-day epoch
/// under its rules, and the rest goes to the payee. Unlike a StakeKit splitter, nothing reaches the coin's plain staking
/// module, so only TimedStakeVault members earn the holders' share.
///
/// No owner, no upgrade; the holders' share, the vault and the escrow are fixed. The payee alone can move the payee's part
/// to a new wallet. If the vault refuses a funding (it never should), that share is kept for the holders and retried on the
/// next harvest; the payee is paid either way. `harvest` is permissionless.
///
/// Exit: the fee route is not a trap. The exit admin (the City wallet) can propose handing the coin's creator fees to a
/// new recipient; after EXIT_NOTICE of public notice anyone can carry it out, which harvests first (everything here is
/// split under these rules) and then moves the recipient on Pons. The admin can cancel during the notice. It cannot touch
/// funds, shares or the payee.
contract TimedSplitterV2 {
    uint256 internal constant BPS = 10_000;

    address public immutable coin;
    address public immutable quote;
    ITimedStakeVault2 public immutable vault;
    IPonsEscrowT2 public immutable escrow;
    uint16 public immutable HOLDER_BPS;
    IPonsFactoryT2 public immutable factory;
    address public immutable exitAdmin;
    uint256 public constant EXIT_NOTICE = 7 days;

    /// @notice A proposed new fee recipient for the coin, and when the exit can be carried out (0 = none).
    address public exitTo;
    uint64 public exitAt;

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
    event ExitProposed(address indexed to, uint64 at);
    event ExitCancelled(address indexed to);
    event Exited(address indexed to);

    modifier guarded() {
        require(_entered == 0, "Splitter: busy");
        _entered = 1;
        _;
        _entered = 0;
    }

    constructor(address vault_, address escrow_, address factory_, address exitAdmin_, uint16 holderBps_, address payee_) {
        require(vault_.code.length != 0 && escrow_.code.length != 0 && factory_.code.length != 0, "Splitter: setup");
        require(exitAdmin_ != address(0), "Splitter: exit admin");
        require(holderBps_ != 0 && holderBps_ <= BPS, "Splitter: share");
        require(payee_ != address(0), "Splitter: payee");
        vault = ITimedStakeVault2(vault_);
        coin = ITimedStakeVault2(vault_).coin();
        quote = ITimedStakeVault2(vault_).quote();
        escrow = IPonsEscrowT2(escrow_);
        factory = IPonsFactoryT2(factory_);
        exitAdmin = exitAdmin_;
        HOLDER_BPS = holderBps_;
        payee = payee_;
    }

    /// @notice Claims the coin's fees from the Pons escrow, funds the vault's members with HOLDER_BPS and pays the payee.
    function harvest() external guarded {
        _harvest();
    }

    /// @notice Proposes handing the coin's creator fees to `to`, from EXIT_NOTICE from now. Exit admin only.
    function proposeExit(address to) external {
        require(msg.sender == exitAdmin && to != address(0) && to != address(this), "Splitter: exit");
        exitTo = to;
        exitAt = uint64(block.timestamp + EXIT_NOTICE);
        emit ExitProposed(to, exitAt);
    }

    /// @notice Withdraws a proposed exit during its notice. Exit admin only.
    function cancelExit() external {
        require(msg.sender == exitAdmin && exitTo != address(0), "Splitter: exit");
        emit ExitCancelled(exitTo);
        delete exitTo;
        delete exitAt;
    }

    /// @notice After the notice, harvests (if it can) and then moves the coin's creator fees on Pons to the proposed
    /// recipient. Anyone. The move never depends on the harvest: a failure anywhere downstream cannot hold the route.
    function exit() external {
        address to = exitTo;
        require(to != address(0) && block.timestamp >= exitAt, "Splitter: notice");
        try this.harvest() {} catch {}
        require(_entered == 0, "Splitter: busy");
        _entered = 1;
        delete exitTo;
        delete exitAt;
        factory.transferCreatorFeeRecipient(coin, to);
        emit Exited(to);
        _entered = 0;
    }

    function _harvest() private {
        if (escrow.balanceOfToken(address(this), quote) != 0) escrow.claimToken(quote);
        if (escrow.balanceOfToken(address(this), coin) != 0) escrow.claimToken(coin);
        try vault.poke(120) {} catch {} // keeps the pools' day grids current; never holds up the payee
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
        uint256 bal = IERC20T2(asset).balanceOf(address(this));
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
        if (!_approve(asset, due)) return; // stays owed to the holders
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
        (bool ok, bytes memory r) = asset.call(abi.encodeCall(IERC20T2.transfer, (to, amount)));
        if (!(ok && (r.length == 0 || (r.length >= 32 && abi.decode(r, (bool)))))) {
            payeeOwed[asset] = amount; // stays owed; paid on a later harvest
            return;
        }
        emit PayeePaid(to, asset, amount);
    }

    function _approve(address asset, uint256 amount) private returns (bool) {
        (bool ok, bytes memory r) = asset.call(abi.encodeCall(IERC20T2.approve, (address(vault), amount)));
        return ok && (r.length == 0 || (r.length >= 32 && abi.decode(r, (bool))));
    }
}
