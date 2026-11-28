// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

interface IERC20R {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
}

interface IFeeFlowR {
    function getPrice() external view returns (uint256);
    function FLOOR_PRICE() external view returns (uint256);
    function burnHeld() external returns (uint256);
    function getSlot0() external view returns (uint16 epochId, uint256 initPrice, uint256 startTime);
    function EPOCH_PERIOD() external view returns (uint256);
}

/// Pons's creator-fee escrow (the surface JazzFlywheelSplitter v3 claims from).
interface IPonsEscrowR {
    function claimToken(address token) external;
    function claim() external returns (uint256);
}

/// @title JazzRevenueRouter (flywheel v2: KB 11-28, "I want 20%. Stuff it all in.")
/// @notice $JAZZ's flywheel budget, split at shares fixed at deploy. It can sit behind the 20% creator-fee leg (legs sum
/// to 100% of what arrives) or be the whole fee recipient (2906's 80% as a plain leg, the flywheel legs summing to 20%),
/// with `harvest()` claiming from Pons's escrow. Anyone may `harvest()` or `flush(token)`.
///
/// Leg kinds:
/// - PLAIN: its share of every asset.
/// - BURN: JazzFeeFlow. $JAZZ is sent there and burned at once (burnHeld; $JAZZ held by FeeFlow is never auctioned).
///   USDG joins its auction basket, sold for $JAZZ that bidders buy on the market and FeeFlow burns, so New Jazz City's
///   own wallets never buy $JAZZ. Any other asset (ETH, a stray token) is never auctioned: its burn share goes to leg 0.
/// - NO_JAZZ: gas and Cat compute are paid in USDG/ETH; their $JAZZ share is burned instead (the City doesn't sell $JAZZ).
///
/// Two guards on the basket, both from the 11-28 fork run on the live JazzFeeFlow (a stale auction sold a 95 USDG basket
/// for its 1,000 $JAZZ floor):
/// - Floor guard: while the auction sits at its floor, the USDG basket is topped up only to floorTarget(held): 10% of
///   the held share (RELEASE_BPS), at least the seed and at most MAX_TRANCHE, so it grows with the backlog until a
///   bidder takes it (restarting the auction at its minimum start price); the rest is held.
/// - One tranche per auction (Codex 11-28): while the auction is live, RELEASE_BPS of the held share goes to the basket
///   at most once per FeeFlow epoch, only in the epoch's first half (so it has time to sell before the floor), never
///   more than MAX_TRANCHE of USDG, and only once a buy has taken what the router last put in (a buyer may take only
///   some assets, which still starts an epoch). Time at the floor, a stalled auction, a large backlog, partial purchases
///   or the number of flushes never release more: one capped tranche (or the seed) is the most that can reach the floor.
/// No LP leg (the fork showed a locked bid is a standing City buy of $JAZZ with no LP fees). Rounding dust goes to leg 0.
/// No owner, no admin, no upgrade, no withdraw.
contract JazzRevenueRouter {
    enum Kind {
        PLAIN,
        BURN,
        NO_JAZZ
    }

    struct Leg {
        address to;
        uint16 bps;
        Kind kind;
    }

    uint256 internal constant BPS = 10_000;
    address public constant ETH = address(0);
    IFeeFlowR public immutable feeFlow;
    address public immutable jazz;
    address public immutable seedToken;
    uint256 public immutable seed;
    uint256 public immutable RELEASE_BPS;
    uint256 public immutable MAX_TRANCHE; // in seedToken (USDG) units: the most one tranche can be
    IPonsEscrowR public immutable escrow; // zero when the router sits behind another splitter's leg
    address public immutable usdg;

    Leg[] internal _legs;
    mapping(address token => uint256) public heldForBasket;
    mapping(address token => uint256) public releasedEpoch; // FeeFlow epochId + 1 of the last tranche, per asset
    mapping(address token => uint256) public afterDeposit; // FeeFlow's balance right after the router's last deposit
    mapping(address token => mapping(uint256 leg => uint256)) public paid; // per asset and leg, for the books
    uint256 private locked = 1;

    event Flushed(address indexed token, uint256 arrived, uint256 toBasket, uint256 heldForBasket, uint256 burned, bool atFloor);

    error RouterRefused(uint8 why); // 1 construction, 3 transfer, 4 reentry

    constructor(Leg[] memory legs_, IFeeFlowR feeFlow_, address jazz_, address usdg_, uint256 seed_, uint256 releaseBps_, uint256 maxTranche_, IPonsEscrowR escrow_) {
        if (address(feeFlow_).code.length == 0 || jazz_.code.length == 0 || usdg_.code.length == 0 || seed_ == 0 || releaseBps_ == 0
                || releaseBps_ > BPS || maxTranche_ < seed_
                || legs_.length < 2 || legs_.length > 8) revert RouterRefused(1);
        uint256 sum;
        uint256 burns;
        for (uint256 i; i < legs_.length; i++) {
            Leg memory l = legs_[i];
            if (l.to == address(0) || l.bps == 0) revert RouterRefused(1);
            if (l.kind == Kind.BURN) {
                if (l.to != address(feeFlow_)) revert RouterRefused(1);
                burns++;
            }
            sum += l.bps;
            _legs.push(l);
        }
        if (sum != BPS || burns != 1 || legs_[0].kind == Kind.BURN) revert RouterRefused(1); // leg 0 takes dust and non-basket burn shares
        feeFlow = feeFlow_;
        jazz = jazz_;
        usdg = usdg_;
        seedToken = usdg_;
        seed = seed_;
        RELEASE_BPS = releaseBps_;
        MAX_TRANCHE = maxTranche_;
        escrow = escrow_;
    }

    receive() external payable {}

    /// No-op. A StakeSplitterV2 calls its stakers' vault's `sync()` after every split; this lets the router sit behind
    /// one as its 20% leg (config A: Pons pays the splitter, the splitter pays 2906 its 80% and this router the 20%).
    /// It reads and writes nothing; anything that arrives is split by `harvest()` / `flush()`.
    function sync() external {}

    function legs() external view returns (Leg[] memory) {
        return _legs;
    }

    /// True while JazzFeeFlow's auction price sits at its floor (no sale in the last epoch period).
    /// The USDG the auction should hold while it sits at its floor, given `held` for the basket: held x RELEASE_BPS,
    /// at least `seed` and at most MAX_TRANCHE.
    function floorTarget(uint256 held) public view returns (uint256 t) {
        t = held * RELEASE_BPS / BPS;
        if (t < seed) t = seed;
        if (t > MAX_TRANCHE) t = MAX_TRANCHE;
    }

    function atFloor() public view returns (bool) {
        return feeFlow.getPrice() <= feeFlow.FLOOR_PRICE();
    }

    /// Claim what Pons's escrow holds for this router (when one is set) and split USDG, $JAZZ and ETH.
    function harvest() external {
        if (address(escrow) != address(0)) {
            try escrow.claimToken(usdg) {} catch {}
            try escrow.claimToken(jazz) {} catch {}
            try escrow.claim() {} catch {}
        }
        _flush(usdg);
        _flush(jazz);
        _flush(ETH);
    }

    /// Split what arrived in `token` (address(0) = ETH) since the last flush.
    function flush(address token) external {
        _flush(token);
    }

    function _flush(address token) internal {
        if (locked != 1) revert RouterRefused(4);
        locked = 2;
        uint256 held = heldForBasket[token];
        uint256 arrived = _balance(token) - held;
        uint256 toBasketNew;
        uint256 sent;
        uint256 n = _legs.length;
        uint256[] memory share = new uint256[](n);
        // Only $JAZZ (burned at once) and USDG (the capped asset) ever go to FeeFlow (Codex 11-28, round 5: one tranche
        // bound across the whole basket). Any other asset's burn share goes to leg 0, like rounding dust.
        bool basketAsset = token == jazz || token == seedToken;
        uint256 toLeg0;
        for (uint256 i; i < n; i++) {
            Leg memory l = _legs[i];
            uint256 s = arrived * l.bps / BPS;
            if (l.kind == Kind.BURN) {
                if (basketAsset) toBasketNew += s;
                else toLeg0 += s;
            } else if (l.kind == Kind.NO_JAZZ && token == jazz) {
                toBasketNew += s;
            } else {
                share[i] = s;
            }
            sent += s;
        }
        // rounding dust to leg 0 (to the basket when leg 0 is a NO_JAZZ leg and this is $JAZZ; leg 0 is never the burn leg)
        uint256 dust = arrived - sent;
        if (_legs[0].kind == Kind.NO_JAZZ && token == jazz) toBasketNew += dust;
        else share[0] += dust;
        share[0] += toLeg0;

        uint256 toBasket;
        uint256 burned;
        bool floor;
        if (token == jazz) {
            toBasket = held + toBasketNew; // $JAZZ held by FeeFlow is burned, never auctioned: no guard needed
            held = 0;
        } else {
            held += toBasketNew;
            floor = atFloor();
            if (floor) {
                if (token == seedToken) {
                    // the restart basket: held x RELEASE_BPS, at least the seed and at most MAX_TRANCHE (laptop 11-28:
                    // it grows with the backlog so a bidder will take it, and stays within one capped tranche)
                    uint256 target = floorTarget(held);
                    uint256 bal = IERC20R(token).balanceOf(address(feeFlow));
                    if (bal < target) {
                        uint256 top = target - bal; // never past the target
                        toBasket = held < top ? held : top;
                    }
                }
            } else if (held != 0) {
                (uint16 e,, uint256 startTime) = feeFlow.getSlot0();
                uint256 mark = uint256(e) + 1;
                // a new epoch, its first half, and a buy has taken what the router last put in (Codex 11-28)
                if (releasedEpoch[token] != mark && block.timestamp - startTime <= feeFlow.EPOCH_PERIOD() / 2 && _cleared(token)) {
                    toBasket = held * RELEASE_BPS / BPS;
                    if (toBasket == 0) toBasket = held;
                    if (token == seedToken && toBasket > MAX_TRANCHE) toBasket = MAX_TRANCHE;
                    releasedEpoch[token] = mark;
                }
            }
            held -= toBasket;
        }
        heldForBasket[token] = held;

        uint256 burnLeg;
        for (uint256 i; i < n; i++) {
            if (_legs[i].kind == Kind.BURN) burnLeg = i;
            if (share[i] != 0) {
                paid[token][i] += share[i];
                _send(token, _legs[i].to, share[i]);
            }
        }
        if (toBasket != 0) {
            paid[token][burnLeg] += toBasket;
            _send(token, address(feeFlow), toBasket);
            if (token == jazz) {
                try feeFlow.burnHeld() returns (uint256 b) { burned = b; } catch {}
            } else {
                afterDeposit[token] = _balanceOf(token, address(feeFlow));
            }
        }
        emit Flushed(token, arrived, toBasket, held, burned, floor);
        locked = 1;
    }

    function _balance(address token) internal view returns (uint256) {
        return _balanceOf(token, address(this));
    }

    /// True when the router never deposited `token` in FeeFlow, or a buy has taken it since: a buy sends the whole
    /// balance of every asset it names, so the balance is then below what it was right after the router's deposit.
    function _cleared(address token) internal view returns (bool) {
        uint256 a = afterDeposit[token];
        return a == 0 || _balanceOf(token, address(feeFlow)) < a;
    }

    function _balanceOf(address token, address who) internal view returns (uint256) {
        return token == ETH ? who.balance : IERC20R(token).balanceOf(who);
    }

    function _send(address token, address to, uint256 amount) internal {
        if (token == ETH) {
            (bool ok,) = to.call{value: amount}("");
            if (!ok) revert RouterRefused(3);
        } else if (!IERC20R(token).transfer(to, amount)) {
            revert RouterRefused(3);
        }
    }
}
