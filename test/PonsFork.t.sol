// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {StakeKit} from "../src/StakeKit.sol";
import {StakeSplitter} from "../src/StakeSplitter.sol";
import {QStakeModule} from "../src/vendor/qhooks/QStakeModule.sol";

interface IERC20Like {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
    function approve(address, uint256) external returns (bool);
}

interface IPonsFactory {
    function transferCreatorFeeRecipient(address token, address recipient) external;
}

interface IPonsEscrowLike {
    function balanceOfToken(address recipient, address token) external view returns (uint256);
}

interface IPonsHook {
    function pendingCreatorTax(bytes32 poolId, address currency) external view returns (uint256);
}

struct PoolKey { address currency0; address currency1; uint24 fee; int24 tickSpacing; address hooks; }
struct SwapParams { bool zeroForOne; int256 amountSpecified; uint160 sqrtPriceLimitX96; }

interface IPoolManagerG {
    function unlock(bytes calldata data) external returns (bytes memory);
    function swap(PoolKey memory key, SwapParams memory params, bytes calldata hookData) external returns (int256);
    function sync(address currency) external;
    function settle() external payable returns (uint256);
    function take(address currency, address to, uint256 amount) external;
}

/// A trader buying a coin with USDG straight through the Uniswap v4 pool manager.
contract V4Buyer {
    IPoolManagerG constant PM = IPoolManagerG(0x8366a39CC670B4001A1121B8F6A443A643e40951);
    uint160 constant MAX_SQRT = 1461446703485210103287273052203988822378723970342 - 1;
    uint160 constant MIN_SQRT = 4295128739 + 1;

    function buy(PoolKey memory key, address quote, uint256 amountIn) external {
        PM.unlock(abi.encode(key, quote, amountIn));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        (PoolKey memory key, address quote, uint256 amountIn) = abi.decode(data, (PoolKey, address, uint256));
        bool zeroForOne = key.currency0 == quote;
        int256 d = PM.swap(key, SwapParams(zeroForOne, -int256(amountIn), zeroForOne ? MIN_SQRT : MAX_SQRT), "");
        int128 a0 = int128(d >> 128);
        int128 a1 = int128(d);
        _close(key.currency0, a0);
        _close(key.currency1, a1);
        return "";
    }

    function _close(address c, int128 a) internal {
        if (a < 0) {
            PM.sync(c);
            IERC20Like(c).transfer(address(PM), uint256(uint128(-a)));
            PM.settle();
        } else if (a > 0) {
            PM.take(c, address(this), uint256(uint128(a)));
        }
    }
}


/// A real Pons coin that graduated to its v4 pool. Its creator points the fee stream at a StakeKit splitter; an outside
/// trader buys; Pons's sweep credits the creator tax to the splitter; `harvest()` claims it from the escrow, sends the
/// stakers' share to the coin's QHooks staking vault and the rest to the creator; a staker earns it over a day; the
/// vault's builder share pays the city.
/// Run: forge test --match-contract PonsFork --fork-url https://rpc.mainnet.chain.robinhood.com -vv
contract PonsForkTest is Test {
    address constant FACTORY = 0x7eD598BcEf8bd9Edd8C97A195C6d13f40801EC7e;
    address constant ESCROW = 0xd3AFEB2a57f70eF218Aa82451c51B2fb0416Ac9e;
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address constant SIRIUS = 0x3b4A0048a00787A644932cD648Faa043410C163e;
    address constant HOOK = 0xE5e702641Ea86F4ae6cC3cDaeD2B886f976Be044;
    address constant SWEEP = 0xa1018c1D9655292A2dE0F7dEa9a0F848EaA8cA83; // Pons fee-sweep operator
    bytes32 constant POOL = 0x3206ce1c4d3f9fa25cfab95de7e743f61912fcb03efa6b3bff02cc577dcda22b; // SIRIUS/USDG v4 pool
    address constant CITY = 0x0C0B48Beba6c89CE591b0092B1F5EA83481D2906;

    function _recipientOf(address token) internal view returns (address r) {
        (bool ok, bytes memory rec) = FACTORY.staticcall(abi.encodeWithSignature("getLaunchedToken(address)", token));
        require(ok, "record");
        (,,, r) = abi.decode(rec, (address, address, address, address));
    }

    function test_fork_ponsGraduatedCoin_feesStreamToStakers_cityPaid() public {
        if (block.chainid != 4663) return;
        StakeKit kit = new StakeKit(CITY, 1_000, ESCROW);
        address creator = _recipientOf(SIRIUS);
        address staker = makeAddr("staker");

        // The creator makes a splitter (30% to stakers) and points SIRIUS's creator fees at it.
        vm.prank(creator);
        (address sp, address va) = kit.create(SIRIUS, USDG, 3_000, creator, true);
        StakeSplitter s = StakeSplitter(sp);
        QStakeModule v = QStakeModule(va);
        vm.prank(creator);
        IPonsFactory(FACTORY).transferCreatorFeeRecipient(SIRIUS, sp);
        assertEq(_recipientOf(SIRIUS), sp, "the stream now pays the splitter");
        assertEq(v.builder(), CITY);

        // A holder stakes SIRIUS.
        deal(SIRIUS, staker, 1_000_000e18);
        vm.startPrank(staker);
        IERC20Like(SIRIUS).approve(va, 1_000_000e18);
        v.stake(1_000_000e18);
        vm.stopPrank();

        // An outside trader buys 500 USDG of SIRIUS; Pons sweeps the tax and credits the current recipient.
        V4Buyer trader = new V4Buyer();
        deal(USDG, address(trader), 500e6);
        uint256 creatorBefore = IERC20Like(USDG).balanceOf(creator);
        trader.buy(PoolKey(SIRIUS, USDG, 0, 200, HOOK), USDG, 500e6);
        assertGt(IPonsHook(HOOK).pendingCreatorTax(POOL, SIRIUS), 0, "the trade added creator tax");
        vm.prank(SWEEP);
        (bool swept,) = HOOK.call(abi.encodeWithSignature("sweepPoolFees(bytes32,uint256,uint256)", POOL, uint256(1), uint256(0)));
        assertTrue(swept, "sweep ran");
        uint256 credited = IPonsEscrowLike(ESCROW).balanceOfToken(sp, USDG);
        emit log_named_decimal_uint("USDG credited to the splitter at the sweep", credited, 6);
        assertGt(credited, 0, "the sweep credits the splitter");

        // Anyone harvests: claim from the escrow, split, stream.
        vm.prank(makeAddr("keeper"));
        s.harvest();
        uint256 holders = credited * 3_000 / 10_000;
        assertEq(IPonsEscrowLike(ESCROW).balanceOfToken(sp, USDG), 0, "escrow claimed");
        assertEq(IERC20Like(USDG).balanceOf(va), holders, "stakers' 30% is in the vault");
        assertEq(IERC20Like(USDG).balanceOf(creator) - creatorBefore, credited - holders, "creator gets exactly the rest");
        emit log_named_decimal_uint("to stakers", holders, 6);
        emit log_named_decimal_uint("to the creator", credited - holders, 6);

        // A day later the staker has earned the stream, less the vault's 10% builder share, which pays the city.
        vm.warp(block.timestamp + 1 days + 1);
        vm.prank(staker);
        (, uint256 earned) = v.claim();
        uint256 cut = holders * 1_000 / 10_000;
        assertApproxEqAbs(earned, holders - cut, 2, "staker earns the stream");
        uint256 cityBefore = IERC20Like(USDG).balanceOf(CITY);
        v.claimBuilder();
        assertEq(IERC20Like(USDG).balanceOf(CITY) - cityBefore, cut, "the city is paid its builder share");
        emit log_named_decimal_uint("staker earned", earned, 6);
        emit log_named_decimal_uint("city fee", cut, 6);

        // The creator cannot take the stream back from the splitter.
        vm.prank(creator);
        vm.expectRevert();
        IPonsFactory(FACTORY).transferCreatorFeeRecipient(SIRIUS, creator);
    }
}
