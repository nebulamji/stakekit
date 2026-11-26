// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

interface IERC20B {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
    function transferFrom(address, address, uint256) external returns (bool);
}

struct PoolKeyB {
    address currency0;
    address currency1;
    uint24 fee;
    int24 tickSpacing;
    address hooks;
}

struct SwapParamsB {
    bool zeroForOne;
    int256 amountSpecified;
    uint160 sqrtPriceLimitX96;
}

interface IPoolManagerB {
    function unlock(bytes calldata data) external returns (bytes memory);
    function swap(PoolKeyB memory key, SwapParamsB memory params, bytes calldata hookData) external returns (int256);
    function sync(address currency) external;
    function settle() external payable returns (uint256);
    function take(address currency, address to, uint256 amount) external;
}

/// @title JazzBuyer
/// @notice Buys $JAZZ with USDG on the live $JAZZ/USDG pool (Pons V2, Uniswap v4 PoolManager) for a plain wallet: the
/// caller approves `usdgIn`, calls `buy`, and the $JAZZ goes to `to`, or the call reverts below `minOut`. Used by New
/// Jazz City to pay Relay Jobs in $JAZZ from its USDG pool (DoJ Standard No. 2). Holds nothing between calls; no owner,
/// no admin, no fee, no other pool.
contract JazzBuyer {
    IPoolManagerB public constant PM = IPoolManagerB(0x8366a39CC670B4001A1121B8F6A443A643e40951);
    address public constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address public constant JAZZ = 0x1f243c6638a6BEcd787f326b240227687A3835Bc;
    address public constant HOOK = 0xE5e702641Ea86F4ae6cC3cDaeD2B886f976Be044; // Pons V2 memeHook
    uint160 internal constant MAX_SQRT_PRICE_MINUS_1 = 1461446703485210103287273052203988822378723970342 - 1;

    event Bought(address indexed payer, address indexed to, uint256 usdgIn, uint256 jazzOut);

    error TooLittle(uint256 out, uint256 minOut);
    error NotPoolManager();
    error TransferFailed();
    error Zero();

    /// @notice Spend exactly `usdgIn` of the caller's USDG on $JAZZ, delivered to `to`; revert if under `minOut`.
    function buy(uint256 usdgIn, uint256 minOut, address to) external returns (uint256 out) {
        if (usdgIn == 0 || to == address(0)) revert Zero();
        if (!IERC20B(USDG).transferFrom(msg.sender, address(this), usdgIn)) revert TransferFailed();
        out = abi.decode(PM.unlock(abi.encode(usdgIn, to)), (uint256));
        if (out < minOut) revert TooLittle(out, minOut);
        emit Bought(msg.sender, to, usdgIn, out);
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(PM)) revert NotPoolManager();
        (uint256 usdgIn, address to) = abi.decode(data, (uint256, address));
        // $JAZZ is currency0, USDG currency1: USDG in is oneForZero, exact input.
        int256 d = PM.swap(PoolKeyB(JAZZ, USDG, 0, 200, HOOK), SwapParamsB(false, -int256(usdgIn), MAX_SQRT_PRICE_MINUS_1), "");
        int128 a0 = int128(d >> 128);
        int128 a1 = int128(d);
        if (int256(a1) != -int256(usdgIn) || a0 <= 0) revert TooLittle(0, 1);
        PM.sync(USDG);
        if (!IERC20B(USDG).transfer(address(PM), usdgIn)) revert TransferFailed();
        PM.settle();
        uint256 out = uint256(int256(a0));
        PM.take(JAZZ, to, out);
        return abi.encode(out);
    }
}
