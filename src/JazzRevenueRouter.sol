// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

interface IERC20R {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
}

interface IFeeFlowR {
    function getPrice() external view returns (uint256);
    function FLOOR_PRICE() external view returns (uint256);
}

/// @title JazzRevenueRouter
/// @notice New Jazz City's revenue split (flywheel v2), fixed at deploy: a share of every token that arrives goes to
/// JazzFeeFlow's auction basket (sold for $JAZZ that is burned; outside bidders buy the $JAZZ, never our wallets), the
/// rest to the City Jobs Pool (paid agent work). `flush(token)` can be called by anyone.
///
/// Two guards, both from the 11-28 fork run on the live JazzFeeFlow:
/// - **Floor guard.** JazzFeeFlow's Dutch price decays to its floor (1,000 $JAZZ) a day after its last sale. A basket sent
///   while the price sits at the floor is sold for the floor. So while the auction is at the floor, a flush sends only a
///   small seed (once: not while the basket already holds one) and holds the rest. A bidder taking the seed restarts the
///   auction at its minimum start price.
/// - **Drip.** Once the auction is live, the held basket share goes out over `DRIP_PERIOD` (linear in the time since the
///   last basket send), so each day's auction clears near what the basket is worth instead of a large basket meeting a
///   low restart price.
/// The Jobs Pool share is sent in full on every flush.
///
/// No owner, no admin, no upgrade, no withdraw. Funds leave only to JazzFeeFlow or the Jobs Pool.
contract JazzRevenueRouter {
    IFeeFlowR public immutable feeFlow;
    address public immutable jobsPool;
    uint16 public immutable basketBps; // of each new arrival; the rest to the Jobs Pool
    address public immutable seedToken; // the token a seed is sent in (USDG)
    uint256 public immutable seed; // seed size in seedToken base units
    uint256 public immutable DRIP_PERIOD;

    mapping(address token => uint256) public heldForBasket; // basket share not yet sent
    mapping(address token => uint256) public dripFrom; // when the basket drip clock last started
    uint256 private locked = 1;

    event Flushed(address indexed token, uint256 arrived, uint256 toJobs, uint256 toBasket, uint256 heldForBasket, bool atFloor);

    error RouterRefused(uint8 why); // 1 construction, 3 transfer, 4 reentry

    constructor(IFeeFlowR feeFlow_, address jobsPool_, uint16 basketBps_, address seedToken_, uint256 seed_, uint256 dripPeriod_) {
        if (address(feeFlow_).code.length == 0 || jobsPool_ == address(0) || basketBps_ > 10_000 || seedToken_.code.length == 0 || seed_ == 0
                || dripPeriod_ == 0) revert RouterRefused(1);
        feeFlow = feeFlow_;
        jobsPool = jobsPool_;
        basketBps = basketBps_;
        seedToken = seedToken_;
        seed = seed_;
        DRIP_PERIOD = dripPeriod_;
    }

    /// True while JazzFeeFlow's auction price sits at its floor (no sale in the last epoch period).
    function atFloor() public view returns (bool) {
        return feeFlow.getPrice() <= feeFlow.FLOOR_PRICE();
    }

    /// Split what arrived since the last flush, pay the Jobs Pool its share, and send the basket what the guards allow.
    function flush(address token) external returns (uint256 toJobs, uint256 toBasket) {
        if (locked != 1) revert RouterRefused(4);
        locked = 2;
        uint256 bal = IERC20R(token).balanceOf(address(this));
        uint256 held = heldForBasket[token];
        uint256 arrived = bal - held;
        uint256 toBasketShare = arrived * basketBps / 10_000;
        toJobs = arrived - toBasketShare;
        held += toBasketShare;
        bool floor = atFloor();
        if (floor) {
            // only a seed, and only if the basket doesn't already hold one; the drip clock waits for a live auction
            if (token == seedToken && IERC20R(token).balanceOf(address(feeFlow)) < seed) toBasket = held < seed ? held : seed;
            dripFrom[token] = block.timestamp;
        } else {
            uint256 from = dripFrom[token];
            if (from == 0) {
                dripFrom[token] = block.timestamp; // the first flush starts the clock; nothing is released at once
            } else {
                uint256 elapsed = block.timestamp - from;
                toBasket = elapsed >= DRIP_PERIOD ? held : held * elapsed / DRIP_PERIOD;
                if (toBasket != 0) dripFrom[token] = block.timestamp;
            }
        }
        heldForBasket[token] = held - toBasket;
        if (toJobs != 0 && !IERC20R(token).transfer(jobsPool, toJobs)) revert RouterRefused(3);
        if (toBasket != 0 && !IERC20R(token).transfer(address(feeFlow), toBasket)) revert RouterRefused(3);
        emit Flushed(token, arrived, toJobs, toBasket, held - toBasket, floor);
        locked = 1;
    }
}
