// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {DayGridRewards} from "./DayGridRewards.sol";

interface IERC20C {
    function balanceOf(address) external view returns (uint256);
}

interface IERC721C {
    function ownerOf(uint256 id) external view returns (address);
}

interface IERC6551RegistryC {
    function account(address implementation, bytes32 salt, uint256 chainId, address tokenContract, uint256 tokenId) external view returns (address);
    function createAccount(address implementation, bytes32 salt, uint256 chainId, address tokenContract, uint256 tokenId) external returns (address);
}

interface IStakersC {
    function quote() external view returns (address);
    function fund(uint256 i, uint256 amount) external;
}

/// @title CatPot
/// @notice The JazzCats' part of $JAZZ's creator fees, shared as fees arrive (nothing is promised). A Cat's owner
/// registers the Cat; from the start of the day after next it receives an equal share per Cat of what arrives, plus 10%
/// for each full week registered, up to 2x after ten weeks (accounting: DayGridRewards; what arrives in one 7-day epoch
/// is shared over the next). A Cat's share is paid into its own ERC-6551 wallet, so what it has received travels with
/// it. Anyone can trigger a claim.
///
/// A registration belongs to the owner who made it. If the Cat changes hands, or its owner turns out to be one of the
/// related parties named at deployment (directly, or through a chain of ERC-6551 wallets), its unclaimed share is
/// forfeited to $JAZZ stakers (TimedStakeVault members) and the new owner must register again, starting from day one.
/// Related parties cannot register at all. The block covers the wallets named here (and wallets nested under them), not
/// a related party who moves a Cat to a fresh wallet; nothing in this contract can tell those apart.
/// No owner, no upgrade.
contract CatPot is DayGridRewards {
    uint256 public constant MAX_NESTING = 4;
    uint256 private constant READ_GAS = 100_000;

    IERC721C public immutable cats;
    IERC6551RegistryC public immutable registry;
    address public immutable accountImplementation;
    bytes32 public immutable accountSalt;
    IStakersC public immutable stakers;
    address public immutable quote;

    mapping(address => bool) public isRelated;

    struct Registration {
        uint256 slot; // position id + 1; 0 = not registered
        address owner;
    }

    mapping(uint256 => Registration) internal _reg;
    /// @notice Forfeited earnings not yet passed to stakers (retried by `retryForfeits`).
    uint256 public forfeitOwed;
    uint256 public forfeited;

    event Registered(uint256 indexed catId, address indexed owner, uint256 slot, uint64 activation);
    event Claimed(uint256 indexed catId, address indexed wallet, uint256 amount);
    event Forfeited(uint256 indexed catId, address indexed owner, uint256 amount);
    event ForfeitsPassed(uint256 amount);

    constructor(address cats_, address registry_, address implementation_, bytes32 salt_, address stakers_, address[] memory related_)
        DayGridRewards(10, 7, 10)
    {
        require(cats_.code.length != 0 && registry_.code.length != 0 && implementation_.code.length != 0 && stakers_.code.length != 0, "CatPot: setup");
        cats = IERC721C(cats_);
        registry = IERC6551RegistryC(registry_);
        accountImplementation = implementation_;
        accountSalt = salt_;
        stakers = IStakersC(stakers_);
        quote = IStakersC(stakers_).quote();
        for (uint256 i; i < related_.length; ++i) isRelated[related_[i]] = true;
    }

    // ---------------------------------------------------------------- Cats

    /// @notice Registers Cat `catId` for its owner (the caller). A registration left by a previous owner is forfeited first.
    function register(uint256 catId) external guarded {
        _caughtUp();
        address owner = cats.ownerOf(catId);
        require(msg.sender == owner, "CatPot: owner");
        require(!relatedRoot(owner), "CatPot: related");
        Registration storage r = _reg[catId];
        if (r.slot != 0) {
            require(r.owner != owner, "CatPot: registered");
            _forfeit(catId);
        }
        uint256 slot = _open(1);
        _reg[catId] = Registration(slot + 1, owner);
        emit Registered(catId, owner, slot, _slots[slot].activation);
    }

    /// @notice Pays each listed Cat's earnings into its own wallet; a Cat that changed hands forfeits instead. Anyone.
    function claim(uint256[] calldata catIds) external guarded {
        _caughtUp();
        for (uint256 i; i < catIds.length; ++i) {
            uint256 catId = catIds[i];
            Registration storage r = _reg[catId];
            if (r.slot == 0) continue;
            if (!_stillTheirs(catId, r.owner)) {
                _forfeit(catId);
                continue;
            }
            uint256 slot = r.slot - 1;
            _settle(slot);
            (, uint256 amount) = _takeOwed(slot);
            if (amount == 0) continue;
            address wallet = registry.createAccount(accountImplementation, accountSalt, block.chainid, address(cats), catId);
            _send(wallet, amount);
            emit Claimed(catId, wallet, amount);
        }
        _passForfeits();
    }

    /// @notice Forfeits each listed registration whose Cat changed hands or whose owner is a related party. Anyone.
    function forfeit(uint256[] calldata catIds) external guarded {
        _caughtUp();
        for (uint256 i; i < catIds.length; ++i) {
            Registration storage r = _reg[catIds[i]];
            if (r.slot != 0 && !_stillTheirs(catIds[i], r.owner)) _forfeit(catIds[i]);
        }
        _passForfeits();
    }

    /// @notice Passes forfeited earnings still held here on to stakers. Anyone.
    function retryForfeits() external guarded {
        _passForfeits();
    }

    // ---------------------------------------------------------------- funding

    /// @notice Adds `amount` of the quote token (currency 1; the only one CatPot takes) for registered Cats, streamed next epoch.
    function fund(uint256 i, uint256 amount) external guarded {
        require(i == 1, "CatPot: quote only");
        _caughtUp();
        uint256 before = IERC20C(quote).balanceOf(address(this));
        require(_call(quote, abi.encodeWithSignature("transferFrom(address,address,uint256)", msg.sender, address(this), amount)), "CatPot: pull");
        _queue(1, IERC20C(quote).balanceOf(address(this)) - before, msg.sender);
    }

    // ---------------------------------------------------------------- views

    /// @notice Whether `who` is, or sits under (through up to MAX_NESTING ERC-6551 wallets), a related party. Unreadable
    /// or deeper chains count as related.
    function relatedRoot(address who) public view returns (bool) {
        address a = who;
        for (uint256 depth; depth <= MAX_NESTING; ++depth) {
            if (isRelated[a]) return true;
            if (a.code.length == 0) return false; // a plain wallet at the top
            (bool ok, bytes memory d) = _read(a, abi.encodeWithSignature("token()"), 96);
            if (!ok) return false; // a contract that is not a token-bound account
            (uint256 chainId, address tokenContract, uint256 tokenId) = abi.decode(d, (uint256, address, uint256));
            if (chainId != block.chainid || tokenContract.code.length == 0) return false; // bound to a token elsewhere
            (ok, d) = _read(tokenContract, abi.encodeWithSignature("ownerOf(uint256)", tokenId), 32);
            if (!ok) return true; // cannot tell who holds the token above it
            a = abi.decode(d, (address));
        }
        return true; // nested deeper than MAX_NESTING
    }

    /// @notice Cat `catId`'s own ERC-6551 wallet, where its earnings are paid (deployed on first claim if needed).
    function walletOf(uint256 catId) external view returns (address) {
        return registry.account(accountImplementation, accountSalt, block.chainid, address(cats), catId);
    }

    /// @notice A Cat's registration: its position id (type(uint256).max if none), who registered it, when it starts earning,
    /// its weight now (10 = base) and what it could be paid (counted to the last update).
    function registration(uint256 catId) external view returns (uint256 slot, address owner, uint64 activation, uint256 weight, uint256 claimable) {
        Registration storage r = _reg[catId];
        if (r.slot == 0) return (type(uint256).max, address(0), 0, 0, 0);
        slot = r.slot - 1;
        (, claimable) = slotEarned(slot);
        return (slot, r.owner, _slots[slot].activation, slotWeightAt(slot, block.timestamp), claimable);
    }

    // ---------------------------------------------------------------- internals

    /// A view call with capped gas that copies at most `size` bytes back, so a contract cannot answer with a return bomb.
    function _read(address target, bytes memory data, uint256 size) private view returns (bool ok, bytes memory out) {
        out = new bytes(size);
        uint256 gasCap = READ_GAS;
        assembly {
            ok := staticcall(gasCap, target, add(data, 32), mload(data), add(out, 32), size)
            if lt(returndatasize(), size) { ok := 0 }
        }
    }

    function _stillTheirs(uint256 catId, address owner) private view returns (bool) {
        (bool ok, bytes memory d) = address(cats).staticcall(abi.encodeWithSignature("ownerOf(uint256)", catId));
        return ok && d.length >= 32 && abi.decode(d, (address)) == owner && !relatedRoot(owner);
    }

    function _forfeit(uint256 catId) private {
        Registration memory r = _reg[catId];
        uint256 slot = r.slot - 1;
        _close(slot);
        (, uint256 amount) = _takeOwed(slot);
        delete _reg[catId];
        forfeitOwed += amount;
        forfeited += amount;
        emit Forfeited(catId, r.owner, amount);
    }

    function _passForfeits() private {
        uint256 amount = forfeitOwed;
        if (amount == 0) return;
        if (!_call(quote, abi.encodeWithSignature("approve(address,uint256)", address(stakers), amount))) return;
        try stakers.fund(1, amount) {
            forfeitOwed = 0;
            emit ForfeitsPassed(amount);
        } catch {
            _call(quote, abi.encodeWithSignature("approve(address,uint256)", address(stakers), 0));
        }
    }

    function _send(address to, uint256 amount) private {
        require(_call(quote, abi.encodeWithSignature("transfer(address,uint256)", to, amount)), "CatPot: transfer");
    }

    function _call(address t, bytes memory data) private returns (bool) {
        if (t.code.length == 0) return false;
        (bool ok, bytes memory ret) = t.call(data);
        return ok && (ret.length == 0 || (ret.length >= 32 && abi.decode(ret, (bool))));
    }
}
