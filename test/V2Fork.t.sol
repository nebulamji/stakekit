// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {StakeKitV2} from "../src/StakeKitV2.sol";
import {StakeSplitterV2, FoboKey} from "../src/StakeSplitterV2.sol";
import {QStakeModule} from "../src/vendor/qhooks/QStakeModule.sol";

interface IERC20F {
    function balanceOf(address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
}

struct PoolKeyF {
    address currency0;
    address currency1;
    uint24 fee;
    int24 tickSpacing;
    address hooks;
}

struct SwapParamsF {
    bool zeroForOne;
    int256 amountSpecified;
    uint160 sqrtPriceLimitX96;
}

interface IPoolManagerF {
    function unlock(bytes calldata data) external returns (bytes memory);
    function swap(PoolKeyF memory key, SwapParamsF memory params, bytes calldata hookData) external returns (int256);
    function settle() external payable returns (uint256);
    function take(address currency, address to, uint256 amount) external;
}

/// A trader buying a coin with native ETH straight through the Uniswap v4 pool manager.
contract V4BuyerEth {
    IPoolManagerF constant PM = IPoolManagerF(0x8366a39CC670B4001A1121B8F6A443A643e40951);
    uint160 constant MIN_SQRT = 4295128739 + 1;

    function buy(PoolKeyF memory key, uint256 amountIn) external payable {
        PM.unlock(abi.encode(key, amountIn));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        (PoolKeyF memory key, uint256 amountIn) = abi.decode(data, (PoolKeyF, uint256));
        int256 d = PM.swap(key, SwapParamsF(true, -int256(amountIn), MIN_SQRT), "");
        int128 a0 = int128(d >> 128);
        int128 a1 = int128(d);
        if (a0 < 0) PM.settle{value: uint256(uint128(-a0))}();
        if (a1 > 0) PM.take(key.currency1, address(this), uint256(uint128(a1)));
        return "";
    }

    receive() external payable {}
}

interface IPonsFactoryF {
    function transferCreatorFeeRecipient(address token, address recipient) external;
}

interface IPonsEscrowF {
    function balanceOf(address recipient) external view returns (uint256);
}

interface IRipplesHookF {
    function poolIdOfToken(address token) external view returns (bytes32);
    function setCreatorFeeRecipient(bytes32 poolId, address recipient) external;
    function owed(address token, address account) external view returns (uint256);
}

interface IFoboHookF {
    function setCreator(FoboKey calldata key, address creator) external;
    function pools(bytes32 id) external view returns (address, address, uint40, int24, int24, int24, uint64, uint64, uint128, uint128, uint8, uint128, uint256, uint256, uint256);
}

/// Real launchpads at the latest block: an ETH-paired coin on each of Pons, Ripples and FOBO points its creator fees at
/// a StakeKitV2 splitter; fees accrue; `harvest()` claims them, wraps the stakers' share to WETH for the coin's QHooks
/// staking vault and pays the creator the rest in ETH; a staker earns it; the builder share pays the city.
/// Run: forge test --match-contract V2Fork --fork-url https://rpc.mainnet.chain.robinhood.com -vv
contract V2ForkTest is Test {
    address constant CITY = 0x0C0B48Beba6c89CE591b0092B1F5EA83481D2906;
    address constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    address constant PONS_FACTORY = 0x7eD598BcEf8bd9Edd8C97A195C6d13f40801EC7e;
    address constant PONS_ESCROW = 0xd3AFEB2a57f70eF218Aa82451c51B2fb0416Ac9e;
    address constant FOBO_HOOK = 0x0Af57F62982D03066ef917AcAd87F771c06528Ec;
    address constant RIPPLES_HOOK = 0xBA7401628167fbcd8f9db9F6ad2dDA72aB41EAcc;

    StakeKitV2 kit;

    function setUp() public {
        if (block.chainid != 4663) return;
        address[] memory r = new address[](7);
        r[0] = 0xBA7401628167fbcd8f9db9F6ad2dDA72aB41EAcc;
        r[1] = 0x237268690BD24EAaf06AceF14b2b58f75Ac52aCc;
        r[2] = 0xfE6538c38b099eEEAADceB870cd5BA253231Aacc;
        r[3] = 0x6172fD469E900F74eD04b1763daB4D2c2BFB6AcC;
        r[4] = 0xC759358c6b68085b2D7Ed71DE137f47766F36AcC;
        r[5] = 0x5Df831cbb133191E06a9088AEb98b0C5Fa1beacC;
        r[6] = 0xaF59944A7d03B914567cb0272b7E588A7aE7AAC4;
        kit = new StakeKitV2(CITY, 1_000, WETH, PONS_ESCROW, r, FOBO_HOOK);
    }

    function _stake(QStakeModule v, address coin, uint256 amount) internal returns (address staker) {
        staker = makeAddr("staker");
        deal(coin, staker, amount);
        vm.startPrank(staker);
        IERC20F(coin).approve(address(v), amount);
        v.stake(amount);
        vm.stopPrank();
    }

    function _settle(StakeSplitterV2 s, QStakeModule v, address creator, address coin, uint16 bps) internal {
        address keeper = makeAddr("keeper");
        uint256 creatorBefore = creator.balance;
        vm.prank(keeper);
        s.harvest();
        uint256 got = s.received(address(0));
        emit log_named_decimal_uint("ETH the splitter collected", got, 18);
        assertGt(got, 0, "fees reached the splitter");
        uint256 holders = got * bps / 10_000;
        assertEq(IERC20F(WETH).balanceOf(address(v)), holders, "stakers' share is in the vault as WETH");
        assertEq(creator.balance - creatorBefore, got - holders, "creator paid the rest in ETH");
        address staker = _stake(v, coin, 1e24);
        vm.warp(block.timestamp + 2 days);
        vm.prank(staker);
        (, uint256 earned) = v.claim();
        uint256 cut = holders * 1_000 / 10_000;
        assertApproxEqAbs(earned, holders - cut, 1e6, "the staker earns the stream");
        uint256 cityBefore = IERC20F(WETH).balanceOf(CITY);
        v.claimBuilder();
        assertEq(IERC20F(WETH).balanceOf(CITY) - cityBefore, cut, "the city's builder share");
        emit log_named_decimal_uint("staker earned (WETH)", earned, 18);
        emit log_named_decimal_uint("city builder share (WETH)", cut, 18);
    }

    /// Makes fresh tax on an ETH-paired Pons curve with a real buy, so the test does not depend on tax someone else left
    /// there. Returns false if the curve no longer takes buys (the coin graduated): the caller skips with that reason.
    function _ethBuy(address curve, address buyer) internal returns (bool) {
        vm.deal(buyer, 1 ether);
        vm.prank(buyer);
        (bool ok,) = curve.call{value: 0.05 ether}(abi.encodeWithSignature("buy(uint256,uint256,address)", 0.05 ether, uint256(0), buyer));
        return ok;
    }

    function test_fork_ponsEthCoin() public {
        if (block.chainid != 4663) return;
        address coin = 0x53D38BA0C217CD4d1f74a36503731023Fcd7f358; // OVHIVE, on its Pons curve, paired with ETH
        address curve = 0x4aB8320c6792e9605B15772d8952f5b3d67A9875;
        address creator = 0xBd88C8AaD2928a4A116530Fa98F2E7D7d3ea56F9;
        vm.prank(creator);
        (address sp, address va) = kit.create(coin, address(0), 2_000, creator, StakeSplitterV2.Adapter.PONS, PONS_ESCROW);
        assertEq(QStakeModule(va).quote(), WETH);
        vm.prank(creator);
        IPonsFactoryF(PONS_FACTORY).transferCreatorFeeRecipient(coin, sp);
        if (!_ethBuy(curve, makeAddr("eth buyer"))) { vm.skip(true); return; } // OVHIVE left its curve: nothing to sweep here
        // The fresh tax in the curve is swept to the escrow for the current recipient, the splitter.
        vm.prank(sp);
        (bool ok,) = curve.call(abi.encodeWithSignature("sweepFees(uint256)", uint256(0)));
        assertTrue(ok, "sweep");
        assertGt(IPonsEscrowF(PONS_ESCROW).balanceOf(sp), 0, "credited in ETH to the splitter");
        _settle(StakeSplitterV2(payable(sp)), QStakeModule(va), creator, coin, 2_000);
    }

    function test_fork_ripplesEthMarket() public {
        if (block.chainid != 4663) return;
        address coin = 0x1FD72C5C53dC8eF3899CCBccE16Dce6123f50000;
        address creator = 0xB08dBCd125E50Be5551d2EC6D236F5D61d4edE1C;
        vm.prank(creator);
        (address sp, address va) = kit.create(coin, address(0), 2_500, creator, StakeSplitterV2.Adapter.RIPPLES, RIPPLES_HOOK);
        bytes32 pid = IRipplesHookF(RIPPLES_HOOK).poolIdOfToken(coin);
        vm.prank(creator);
        IRipplesHookF(RIPPLES_HOOK).setCreatorFeeRecipient(pid, sp);
        V4BuyerEth trader = new V4BuyerEth();
        vm.deal(address(trader), 1 ether);
        trader.buy(PoolKeyF(address(0), coin, 0, 200, RIPPLES_HOOK), 0.05 ether);
        assertGt(IERC20F(coin).balanceOf(address(trader)), 0, "the trade filled");
        assertGt(IRipplesHookF(RIPPLES_HOOK).owed(address(0), sp), 0, "creator income owed to the splitter");
        _settle(StakeSplitterV2(payable(sp)), QStakeModule(va), creator, coin, 2_500);
    }

    function test_fork_foboEthCoin() public {
        if (block.chainid != 4663) return;
        address coin = 0x5116cf429B82421B54338aEf96879e13566aC2C0;
        address creator = 0x649de9c6158212F6Fe52e0E78d3c73F6F68b9bf6;
        vm.prank(creator);
        (address sp, address va) = kit.create(coin, address(0), 2_000, creator, StakeSplitterV2.Adapter.FOBO, FOBO_HOOK);
        StakeSplitterV2 s = StakeSplitterV2(payable(sp));
        FoboKey memory k = s.foboKey();
        vm.prank(creator);
        IFoboHookF(FOBO_HOOK).setCreator(k, sp);
        (, address c,,,,,,,,,,,,,) = IFoboHookF(FOBO_HOOK).pools(keccak256(abi.encode(k)));
        assertEq(c, sp, "the pool's creator fees go to the splitter");
        V4BuyerEth trader = new V4BuyerEth();
        vm.deal(address(trader), 1 ether);
        trader.buy(PoolKeyF(address(0), coin, k.fee, k.tickSpacing, FOBO_HOOK), 0.05 ether);
        assertGt(IERC20F(coin).balanceOf(address(trader)), 0, "the trade filled");
        _settle(s, QStakeModule(va), creator, coin, 2_000);
    }
}
