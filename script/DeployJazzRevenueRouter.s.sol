// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {JazzRevenueRouter, IFeeFlowR, IPonsEscrowR} from "../src/JazzRevenueRouter.sol";
import {StakeSplitterV2} from "../src/StakeSplitterV2.sol";

/// The $JAZZ flywheel at 20% of creator fees. Pons pays ONE creator-fee recipient (today the StakeKit splitter
/// 0x6cF1…57A2, whose 20% to the staking vault is immutable), so either config needs Pons to re-point that recipient.
/// Ownerless throughout: the deployer has no power. The key comes from the environment (DEPLOYER_KEY), never argv.
abstract contract RouterLegs is Script {
    address constant CITY = 0x0C0B48Beba6c89CE591b0092B1F5EA83481D2906; // 2906, the project's 80%
    address constant JOBS_POOL = 0xC13D826A266C798062fBdF9376761FbEA42C3ad0;
    address constant FEE_FLOW = 0x338363c90595b8a35539c5F232108Cb4090f0d8e; // the burn leg
    address constant SEASON_POOL = 0x9b35A148B9441Bd54c986c4B9e16ddA1715C2933;
    address constant GAS = 0xf1c125d79CC03140659AB1b91cF40738C8ba8158; // JazzGasForwarder
    address constant COMPUTE = 0xFf122DFEC6029510aA36996ec6f5A67c84d75bDB; // house v2 (Cat compute), USDG/ETH only
    address constant JAZZ = 0x1f243c6638a6BEcd787f326b240227687A3835Bc;
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73; // the live splitter's weth()
    address constant ESCROW = 0xd3AFEB2a57f70eF218Aa82451c51B2fb0416Ac9e; // Pons creator-fee escrow
    uint256 constant SEED = 0.2e6; // 0.20 USDG: the floor guard's one-time seed
    uint256 constant RELEASE = 1000; // 10% of the held basket share per auction (one tranche per FeeFlow epoch)
    uint256 constant MAX_TRANCHE = 25e6; // 25 USDG: the most one tranche can be

    function _start() internal {
        uint256 pk = vm.envOr("DEPLOYER_KEY", uint256(0));
        if (pk == 0) vm.startBroadcast();
        else vm.startBroadcast(pk);
    }
}

/// Config A (THE DEPLOY CONFIG): a new StakeSplitterV2 (the live splitter's code) is the recipient: 80% to 2906, 20% to
/// the router as its "vault". The router's legs are 100% of that 20%: Jobs 30, burn 25, Season 25, gas 10, compute 10.
/// Simulate: forge script script/DeployJazzRevenueRouter.s.sol --tc DeployJazzRevenueRouterA --fork-url $RPC
contract DeployJazzRevenueRouterA is RouterLegs {
    function run() external returns (JazzRevenueRouter r, StakeSplitterV2 s) {
        JazzRevenueRouter.Leg[] memory l = new JazzRevenueRouter.Leg[](5);
        l[0] = JazzRevenueRouter.Leg(JOBS_POOL, 3000, JazzRevenueRouter.Kind.PLAIN);
        l[1] = JazzRevenueRouter.Leg(FEE_FLOW, 2500, JazzRevenueRouter.Kind.BURN);
        l[2] = JazzRevenueRouter.Leg(SEASON_POOL, 2500, JazzRevenueRouter.Kind.PLAIN);
        l[3] = JazzRevenueRouter.Leg(GAS, 1000, JazzRevenueRouter.Kind.NO_JAZZ);
        l[4] = JazzRevenueRouter.Leg(COMPUTE, 1000, JazzRevenueRouter.Kind.NO_JAZZ);
        _start();
        r = new JazzRevenueRouter(l, IFeeFlowR(FEE_FLOW), JAZZ, USDG, SEED, RELEASE, MAX_TRANCHE, IPonsEscrowR(address(0)));
        s = new StakeSplitterV2(JAZZ, USDG, address(r), WETH, StakeSplitterV2.Adapter.PONS, ESCROW, 0, 0, 2000, CITY);
        vm.stopBroadcast();
        console2.log("JazzRevenueRouter (config A, behind the splitter)", address(r));
        console2.log("StakeSplitterV2 (the new creator-fee recipient)", address(s));
    }
}

/// Config B (alternative): the router itself is the recipient: 2906 8000 PLAIN + the flywheel 6/5/5/2/2; harvest() claims
/// from Pons's escrow. Simulate: forge script script/DeployJazzRevenueRouter.s.sol --tc DeployJazzRevenueRouterB --fork-url $RPC
contract DeployJazzRevenueRouterB is RouterLegs {
    function run() external returns (JazzRevenueRouter r) {
        JazzRevenueRouter.Leg[] memory l = new JazzRevenueRouter.Leg[](6);
        l[0] = JazzRevenueRouter.Leg(CITY, 8000, JazzRevenueRouter.Kind.PLAIN);
        l[1] = JazzRevenueRouter.Leg(JOBS_POOL, 600, JazzRevenueRouter.Kind.PLAIN);
        l[2] = JazzRevenueRouter.Leg(FEE_FLOW, 500, JazzRevenueRouter.Kind.BURN);
        l[3] = JazzRevenueRouter.Leg(SEASON_POOL, 500, JazzRevenueRouter.Kind.PLAIN);
        l[4] = JazzRevenueRouter.Leg(GAS, 200, JazzRevenueRouter.Kind.NO_JAZZ);
        l[5] = JazzRevenueRouter.Leg(COMPUTE, 200, JazzRevenueRouter.Kind.NO_JAZZ);
        _start();
        r = new JazzRevenueRouter(l, IFeeFlowR(FEE_FLOW), JAZZ, USDG, SEED, RELEASE, MAX_TRANCHE, IPonsEscrowR(ESCROW));
        vm.stopBroadcast();
        console2.log("JazzRevenueRouter (config B, the whole recipient)", address(r));
    }
}
