// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {JazzRevenueRouter, IFeeFlowR, IPonsEscrowR} from "../src/JazzRevenueRouter.sol";

/// Deploys JazzRevenueRouter as $JAZZ's whole creator-fee recipient (config B): 2906 keeps 80%; the flywheel legs are the
/// 20% (Jobs 6, burn 5, Season 5, gas 2, Cat compute 2 of gross = 30/25/25/10/10 of the 20%); harvest() claims from Pons's
/// escrow. Pons pays ONE creator-fee recipient (today the StakeKit splitter 0x6cF1…57A2, whose 20% to the staking vault is
/// immutable), so the 20% can only be re-routed by re-pointing that one recipient to this router.
/// Ownerless: the deployer has no power over the contract. The key comes from the environment (DEPLOYER_KEY), never argv.
/// Simulate: forge script script/DeployJazzRevenueRouter.s.sol --fork-url $RPC
/// Broadcast: DEPLOYER_KEY=… forge script script/DeployJazzRevenueRouter.s.sol --rpc-url $RPC --broadcast
contract DeployJazzRevenueRouter is Script {
    address constant CITY = 0x0C0B48Beba6c89CE591b0092B1F5EA83481D2906; // 2906, the project's 80%
    address constant JOBS_POOL = 0xC13D826A266C798062fBdF9376761FbEA42C3ad0;
    address constant FEE_FLOW = 0x338363c90595b8a35539c5F232108Cb4090f0d8e; // the burn leg
    address constant SEASON_POOL = 0x9b35A148B9441Bd54c986c4B9e16ddA1715C2933;
    address constant GAS = 0xf1c125d79CC03140659AB1b91cF40738C8ba8158; // JazzGasForwarder
    address constant COMPUTE = 0xFf122DFEC6029510aA36996ec6f5A67c84d75bDB; // house v2 (Cat compute), USDG/ETH only
    address constant JAZZ = 0x1f243c6638a6BEcd787f326b240227687A3835Bc;
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address constant ESCROW = 0xd3AFEB2a57f70eF218Aa82451c51B2fb0416Ac9e; // Pons creator-fee escrow
    uint256 constant SEED = 0.2e6; // 0.20 USDG: the floor guard's one-time seed
    uint256 constant DRIP = 1 days;

    function run() external returns (JazzRevenueRouter r) {
        JazzRevenueRouter.Leg[] memory l = new JazzRevenueRouter.Leg[](6);
        l[0] = JazzRevenueRouter.Leg(CITY, 8000, JazzRevenueRouter.Kind.PLAIN);
        l[1] = JazzRevenueRouter.Leg(JOBS_POOL, 600, JazzRevenueRouter.Kind.PLAIN);
        l[2] = JazzRevenueRouter.Leg(FEE_FLOW, 500, JazzRevenueRouter.Kind.BURN);
        l[3] = JazzRevenueRouter.Leg(SEASON_POOL, 500, JazzRevenueRouter.Kind.PLAIN);
        l[4] = JazzRevenueRouter.Leg(GAS, 200, JazzRevenueRouter.Kind.NO_JAZZ);
        l[5] = JazzRevenueRouter.Leg(COMPUTE, 200, JazzRevenueRouter.Kind.NO_JAZZ);
        uint256 pk = vm.envOr("DEPLOYER_KEY", uint256(0));
        if (pk == 0) vm.startBroadcast();
        else vm.startBroadcast(pk);
        r = new JazzRevenueRouter(l, IFeeFlowR(FEE_FLOW), JAZZ, USDG, SEED, DRIP, IPonsEscrowR(ESCROW));
        vm.stopBroadcast();
        console2.log("JazzRevenueRouter", address(r));
    }
}
