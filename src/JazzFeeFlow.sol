// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

interface IJazz {
    function balanceOf(address) external view returns (uint256);
    function burn(uint256) external;
    function burnFrom(address, uint256) external;
}

/// @title JazzFeeFlow
/// @notice New Jazz City's fee basket, sold for $JAZZ that is burned. Modeled on Swell's / Euler's Fee Flow.
///
/// Fees in any token (BULL from Bull's partner share, USDG, ETH, anything else) accumulate here. The basket is always up
/// for a descending-price auction paid in $JAZZ: the price starts at `initPrice` and falls linearly to `FLOOR_PRICE` over
/// `EPOCH_PERIOD`, then stays at the floor. The first bidder to accept the price takes every asset they name, and
/// the $JAZZ they pay is burned from their wallet in the same transaction (`burnFrom`, so total supply falls). That
/// starts the next epoch at `price x PRICE_MULTIPLIER`, clamped to [MIN_INIT_PRICE, MAX_INIT_PRICE]: the start price
/// follows what the market last paid, with no oracle and no owner.
///
/// $JAZZ sent here directly (Cat Calls fees) is never auctioned: `burnHeld()` burns it, by anyone.
///
/// No owner, no admin, no upgrade, no withdraw. Assets leave only to a bidder who paid the price, in $JAZZ, burned.
/// Bidders buy $JAZZ on the market to win baskets, so the burn happens off the pool and nothing here moves its price.
contract JazzFeeFlow {
    address public constant ETH = address(0);
    uint256 public constant PRICE_MULTIPLIER = 2e18; // next start = 2x the last price paid
    uint256 internal constant ONE = 1e18;

    IJazz public immutable JAZZ;
    uint256 public immutable EPOCH_PERIOD;
    uint256 public immutable MIN_INIT_PRICE;
    uint256 public immutable MAX_INIT_PRICE;
    uint256 public immutable FLOOR_PRICE;

    struct Slot0 {
        uint8 locked; // 1 unlocked, 2 locked
        uint16 epochId; // wraps; only used to bind a bid to the epoch the bidder saw
        uint192 initPrice;
        uint40 startTime;
    }

    Slot0 internal slot0;
    uint256 public totalBurned; // $JAZZ burned by auctions and burnHeld
    uint256 public auctions; // baskets sold

    event Buy(address indexed buyer, address indexed assetsReceiver, uint256 jazzBurned, uint16 epochId);
    event BasketItem(uint16 indexed epochId, address indexed asset, uint256 amount);
    event HeldBurned(address indexed caller, uint256 jazzBurned);
    event Epoch(uint16 indexed epochId, uint256 initPrice, uint256 startTime);

    error Reentrancy();
    error DeadlinePassed();
    error EpochIdMismatch();
    error MaxPaymentExceeded();
    error EmptyAssets();
    error JazzNotForSale();
    error DuplicateAsset();
    error NothingToBurn();
    error TransferFailed();
    error BadConfig();

    modifier nonReentrant() {
        if (slot0.locked == 2) revert Reentrancy();
        slot0.locked = 2;
        _;
        slot0.locked = 1;
    }

    constructor(address jazz, uint256 epochPeriod, uint256 minInitPrice, uint256 maxInitPrice, uint256 floorPrice) {
        if (
            jazz == address(0) || epochPeriod < 1 hours || epochPeriod > 30 days || floorPrice == 0 || minInitPrice <= floorPrice
                || maxInitPrice < minInitPrice || maxInitPrice > type(uint192).max
        ) revert BadConfig();
        JAZZ = IJazz(jazz);
        EPOCH_PERIOD = epochPeriod;
        MIN_INIT_PRICE = minInitPrice;
        MAX_INIT_PRICE = maxInitPrice;
        FLOOR_PRICE = floorPrice;
        slot0 = Slot0(1, 0, uint192(minInitPrice), uint40(block.timestamp));
        emit Epoch(0, minInitPrice, block.timestamp);
    }

    receive() external payable {}

    /// @notice The $JAZZ price of the whole basket right now.
    function getPrice() public view returns (uint256) {
        Slot0 memory s = slot0;
        uint256 elapsed = block.timestamp - s.startTime;
        if (elapsed >= EPOCH_PERIOD) return FLOOR_PRICE;
        uint256 init = s.initPrice;
        return init - (init - FLOOR_PRICE) * elapsed / EPOCH_PERIOD;
    }

    function getSlot0() external view returns (uint16 epochId, uint256 initPrice, uint256 startTime) {
        Slot0 memory s = slot0;
        return (s.epochId, s.initPrice, s.startTime);
    }

    /// @notice Buy the named assets (their whole balances here) for the current price in $JAZZ, burned from your wallet.
    /// Approve this contract for at least `maxPayment` $JAZZ first.
    /// @param assets tokens to take (address(0) = ETH); $JAZZ is never for sale.
    /// @param assetsReceiver where the assets go.
    /// @param epochId the epoch you priced (from getSlot0), so a bid can't land in a later, different auction.
    /// @param deadline last timestamp the bid is valid.
    /// @param maxPayment the most $JAZZ you will burn.
    function buy(address[] calldata assets, address assetsReceiver, uint16 epochId, uint256 deadline, uint256 maxPayment)
        external
        nonReentrant
        returns (uint256 paid)
    {
        if (block.timestamp > deadline) revert DeadlinePassed();
        if (assets.length == 0) revert EmptyAssets();
        Slot0 memory s = slot0;
        if (epochId != s.epochId) revert EpochIdMismatch();
        paid = getPrice();
        if (paid > maxPayment) revert MaxPaymentExceeded();

        JAZZ.burnFrom(msg.sender, paid);
        totalBurned += paid;
        auctions++;

        for (uint256 i; i < assets.length; i++) {
            address a = assets[i];
            if (a == address(JAZZ)) revert JazzNotForSale();
            for (uint256 j; j < i; j++) {
                if (assets[j] == a) revert DuplicateAsset();
            }
            uint256 amount = a == ETH ? address(this).balance : IJazz(a).balanceOf(address(this));
            if (amount > 0) _send(a, assetsReceiver, amount);
            emit BasketItem(s.epochId, a, amount);
        }
        emit Buy(msg.sender, assetsReceiver, paid, s.epochId);

        uint256 next = paid * PRICE_MULTIPLIER / ONE;
        if (next < MIN_INIT_PRICE) next = MIN_INIT_PRICE;
        if (next > MAX_INIT_PRICE) next = MAX_INIT_PRICE;
        unchecked {
            s.epochId++;
        }
        slot0 = Slot0(2, s.epochId, uint192(next), uint40(block.timestamp)); // modifier sets locked back to 1
        emit Epoch(s.epochId, next, block.timestamp);
    }

    /// @notice Burn every $JAZZ held here (fees paid straight in $JAZZ, e.g. Cat Calls). Anyone.
    function burnHeld() external nonReentrant returns (uint256 burned) {
        burned = JAZZ.balanceOf(address(this));
        if (burned == 0) revert NothingToBurn();
        JAZZ.burn(burned);
        totalBurned += burned;
        emit HeldBurned(msg.sender, burned);
    }

    function _send(address asset, address to, uint256 amount) internal {
        if (asset == ETH) {
            (bool ok,) = to.call{value: amount}("");
            if (!ok) revert TransferFailed();
            return;
        }
        (bool success, bytes memory data) = asset.call(abi.encodeWithSelector(0xa9059cbb, to, amount));
        if (!success || (data.length != 0 && !abi.decode(data, (bool)))) revert TransferFailed();
    }
}
