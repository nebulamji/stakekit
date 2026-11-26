// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {StakeKitV3} from "../src/StakeKitV3.sol";
import {StakeFeeRouter} from "../src/StakeFeeRouter.sol";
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

/// StakeKitV3 on a real Pons ETH coin: the creator names a bringer at setup and points the fees at the splitter; the
/// tax swept from the curve is claimed and split; a staker earns; the router splits the vault's builder share 70/20/10.
/// Run: forge test --match-contract V3Fork --fork-url https://rpc.mainnet.chain.robinhood.com -vv
contract V3ForkTest is Test {
    address constant NJC = 0x0C0B48Beba6c89CE591b0092B1F5EA83481D2906;
    address constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    address constant PONS_FACTORY = 0x7eD598BcEf8bd9Edd8C97A195C6d13f40801EC7e;
    address constant PONS_ESCROW = 0xd3AFEB2a57f70eF218Aa82451c51B2fb0416Ac9e;
    address constant FOBO_HOOK = 0x0Af57F62982D03066ef917AcAd87F771c06528Ec;

    /// Makes fresh tax on an ETH-paired Pons curve with a real buy, so the test does not depend on tax someone else left
    /// there. Returns false if the curve no longer takes buys (the coin graduated): the caller skips with that reason.
    function _ethBuy(address curve, address buyer) internal returns (bool) {
        vm.deal(buyer, 1 ether);
        vm.prank(buyer);
        (bool ok,) = curve.call{value: 0.05 ether}(abi.encodeWithSignature("buy(uint256,uint256,address)", 0.05 ether, uint256(0), buyer));
        return ok;
    }

    function test_fork_v3_ponsEthCoin_routerSplits() public {
        if (block.chainid != 4663) return;
        address[] memory r = new address[](1);
        r[0] = 0xBA7401628167fbcd8f9db9F6ad2dDA72aB41EAcc;
        StakeKitV3 kit = new StakeKitV3(NJC, WETH, PONS_FACTORY, PONS_ESCROW, r, FOBO_HOOK);
        StakeFeeRouter router = StakeFeeRouter(kit.ROUTER());
        address coin = 0x53D38BA0C217CD4d1f74a36503731023Fcd7f358; // OVHIVE
        address curve = 0x4aB8320c6792e9605B15772d8952f5b3d67A9875;
        address creator = 0xBd88C8AaD2928a4A116530Fa98F2E7D7d3ea56F9;
        address bringer = makeAddr("bringer");
        assertEq(kit.recipientOf(coin, address(0), StakeSplitterV2.Adapter.PONS, PONS_ESCROW), creator, "reads the live Pons recipient");
        vm.prank(creator);
        (address sp, address va) = kit.create(coin, address(0), 2_000, creator, StakeSplitterV2.Adapter.PONS, PONS_ESCROW, bringer);
        assertEq(router.bringerOf(va), bringer);
        vm.prank(creator);
        IPonsFactoryF(PONS_FACTORY).transferCreatorFeeRecipient(coin, sp);
        if (!_ethBuy(curve, makeAddr("eth buyer"))) { vm.skip(true); return; } // the coin left its curve: nothing to sweep here
        vm.prank(sp);
        (bool ok,) = curve.call(abi.encodeWithSignature("sweepFees(uint256)", uint256(0)));
        assertTrue(ok, "sweep");
        address staker = makeAddr("staker");
        deal(coin, staker, 1e24);
        vm.startPrank(staker);
        IERC20F(coin).approve(va, 1e24);
        QStakeModule(va).stake(1e24);
        vm.stopPrank();
        StakeSplitterV2(payable(sp)).harvest();
        uint256 holders = IERC20F(WETH).balanceOf(va);
        assertGt(holders, 0, "stakers' share in the vault");
        vm.warp(block.timestamp + 2 days);
        vm.prank(staker);
        QStakeModule(va).claim();
        uint256 njcBefore = IERC20F(WETH).balanceOf(NJC);
        router.settle(va);
        uint256 cut = holders / 10;
        assertApproxEqAbs(IERC20F(WETH).balanceOf(NJC) - njcBefore, cut * 7 / 10, 2, "New Jazz City 70%");
        assertApproxEqAbs(IERC20F(WETH).balanceOf(bringer), cut * 2 / 10, 2, "bringer 20%");
        assertApproxEqAbs(router.qhooksOwed(WETH), cut / 10, 2, "QHooks 10% held");
        emit log_named_decimal_uint("builder share (WETH)", cut, 18);
        emit log_named_decimal_uint("to New Jazz City", IERC20F(WETH).balanceOf(NJC) - njcBefore, 18);
        emit log_named_decimal_uint("to the bringer", IERC20F(WETH).balanceOf(bringer), 18);
        emit log_named_decimal_uint("held for QHooks", router.qhooksOwed(WETH), 18);
    }
}
