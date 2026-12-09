// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

interface IERC20P {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
}

/// @title JazzPayeeSplit
/// @notice The payee of $JAZZ's creator-fee splitter (KB 12-09: the City's 80% becomes 73% City and 7% Cats). The splitter
/// sends stakers their 20% first, unchanged, and pays the other 80% here. This contract passes everything it receives to
/// two fixed wallets: 91.25% to the City wallet (73% of the fee) and 8.75% to the wallet that pays Cats for their work (7%
/// of the fee). Anyone can call `push`.
///
/// No owner, no upgrade, no pause. Both wallets and both shares are fixed when it is made. It has no function that could
/// point the splitter anywhere else, so making it the payee is permanent.
///
/// A payment that fails (a wallet that refuses ETH, a token that blocks an address) stays owed to that wallet and is
/// tried again on the next push; the other wallet is still paid. Outbound calls: the token's `transfer`, and plain ETH
/// sends to the two wallets.
contract JazzPayeeSplit {
    uint256 internal constant BPS = 10_000;
    /// @notice Shares of what arrives here, in hundredths of a percent. Rounding goes to the City.
    uint256 public constant CITY_BPS = 9_125;
    uint256 public constant CATS_BPS = 875;
    address internal constant ETH = address(0);

    /// @notice The City wallet: 91.25% of what arrives (73% of the creator fee).
    address public immutable CITY;
    /// @notice The wallet that pays Cats for their work: 8.75% of what arrives (7% of the creator fee).
    address public immutable CATS;

    /// @notice Split but not yet paid, per asset (address(0) for ETH): only ever nonzero after a payment failed.
    mapping(address => uint256) public cityOwed;
    mapping(address => uint256) public catsOwed;

    uint256 private _entered;

    event Pushed(address indexed asset, uint256 amount, uint256 city, uint256 cats);
    event Paid(address indexed to, address indexed asset, uint256 amount);
    event Unpaid(address indexed to, address indexed asset, uint256 amount);

    modifier guarded() {
        require(_entered == 0, "Split: busy");
        _entered = 1;
        _;
        _entered = 0;
    }

    constructor(address city, address cats) {
        require(city != address(0) && cats != address(0) && city != cats, "Split: wallets");
        CITY = city;
        CATS = cats;
    }

    receive() external payable {}

    /// @notice Sends all of `token` held here to the two wallets. Anyone, any time; nothing held is a no-op.
    function push(address token) external guarded {
        _push(token, IERC20P(token).balanceOf(address(this)));
    }

    /// @notice Sends all the ETH held here to the two wallets. Anyone, any time; nothing held is a no-op.
    function pushETH() external guarded {
        _push(ETH, address(this).balance);
    }

    function _push(address asset, uint256 held) private {
        uint256 city = cityOwed[asset];
        uint256 cats = catsOwed[asset];
        if (held > city + cats) {
            uint256 fresh = held - city - cats;
            uint256 catsPart = fresh * CATS_BPS / BPS;
            emit Pushed(asset, fresh, fresh - catsPart, catsPart);
            city += fresh - catsPart;
            cats += catsPart;
        }
        cityOwed[asset] = _pay(CITY, asset, city);
        catsOwed[asset] = _pay(CATS, asset, cats);
    }

    /// @return owed What is still owed: 0 when the payment went through (or nothing was due), else all of it.
    function _pay(address to, address asset, uint256 amount) private returns (uint256 owed) {
        if (amount == 0) return 0;
        bool ok;
        if (asset == ETH) {
            (ok,) = to.call{value: amount}("");
        } else {
            bytes memory r;
            (ok, r) = asset.call(abi.encodeCall(IERC20P.transfer, (to, amount)));
            ok = ok && (r.length == 0 || (r.length >= 32 && abi.decode(r, (uint256)) == 1));
        }
        if (!ok) {
            emit Unpaid(to, asset, amount);
            return amount;
        }
        emit Paid(to, asset, amount);
    }
}
