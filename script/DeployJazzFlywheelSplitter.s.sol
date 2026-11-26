// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {JazzFlywheelSplitter} from "../src/JazzFlywheel.sol";
import {JazzGasForwarder} from "../src/JazzGasForwarder.sol";

/// Deploys JazzGasForwarder and JazzFlywheelSplitter v3 (legs 80 / 6 jobs / 5 fee flow / 5 season / 2 liquidity / 2 gas;
/// KB 11-26), reusing the deployed JazzLiquidityLock. Key from env DEPLOYER_KEY, never argv. Deploying moves no fees:
/// 2906's transferCreatorFeeRecipient waits for Pons and a confirm.
contract DeployJazzFlywheelSplitter is Script {
    address constant ESCROW = 0xd3AFEB2a57f70eF218Aa82451c51B2fb0416Ac9e;
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address constant JAZZ = 0x1f243c6638a6BEcd787f326b240227687A3835Bc;
    address constant CITY = 0x0C0B48Beba6c89CE591b0092B1F5EA83481D2906;
    address constant JOBS_POOL = 0xC13D826A266C798062fBdF9376761FbEA42C3ad0;
    address constant FEE_FLOW = 0x338363c90595b8a35539c5F232108Cb4090f0d8e;
    address constant SEASON_POOL = 0x9b35A148B9441Bd54c986c4B9e16ddA1715C2933;
    address constant LOCK = 0x63F78d8609baB6B1D1584407684dD7Ac8554DDBB; // JazzLiquidityLock, deployed 11-26 block 123656005
    address constant SAFE = 0xdFFe0CbE05cFF4978B781dA5F19ccf1ff0afc3C1; // JazzCats Safe: may re-point the gas leg
    address constant GAS_STATION = 0x429A965Fc8B7Fc214A33e1eA0DE6ECE6df59A174; // gas station v2 (11-26)

    function run() external returns (JazzFlywheelSplitter s, JazzGasForwarder g) {
        uint256 pk = vm.envOr("DEPLOYER_KEY", uint256(0));
        if (pk == 0) vm.startBroadcast();
        else vm.startBroadcast(pk);
        g = new JazzGasForwarder(USDG, JAZZ, FEE_FLOW, SAFE, GAS_STATION);
        s = new JazzFlywheelSplitter(ESCROW, USDG, JAZZ, CITY, JOBS_POOL, FEE_FLOW, SEASON_POOL, LOCK, address(g));
        vm.stopBroadcast();
        console2.log("JazzGasForwarder", address(g));
        console2.log("JazzFlywheelSplitter v3", address(s));
    }
}
