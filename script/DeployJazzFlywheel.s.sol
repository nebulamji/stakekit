// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {JazzFlywheelSplitter, JazzLiquidityLock} from "../src/JazzFlywheel.sol";
import {JazzGasForwarder} from "../src/JazzGasForwarder.sol";

/// Deploys JazzLiquidityLock, then JazzFlywheelSplitter (Robinhood Chain). Key from env DEPLOYER_KEY, never argv.
/// Deploying changes nothing about the fee stream: it flows here only after Pons hands it back to 2906 and 2906 calls
/// transferCreatorFeeRecipient($JAZZ, splitter), which waits for KB / laptop Claude's confirm and a same-hour post.
contract DeployJazzFlywheel is Script {
    address constant ESCROW = 0xd3AFEB2a57f70eF218Aa82451c51B2fb0416Ac9e;
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address constant JAZZ = 0x1f243c6638a6BEcd787f326b240227687A3835Bc;
    address constant CITY = 0x0C0B48Beba6c89CE591b0092B1F5EA83481D2906;
    address constant JOBS_POOL = 0xC13D826A266C798062fBdF9376761FbEA42C3ad0;
    address constant FEE_FLOW = 0x338363c90595b8a35539c5F232108Cb4090f0d8e;
    address constant SEASON_POOL = 0x9b35A148B9441Bd54c986c4B9e16ddA1715C2933;
    address constant SAFE = 0xdFFe0CbE05cFF4978B781dA5F19ccf1ff0afc3C1;
    address constant GAS_STATION = 0x429A965Fc8B7Fc214A33e1eA0DE6ECE6df59A174;

    function run() external returns (JazzLiquidityLock lock, JazzFlywheelSplitter s) {
        uint256 pk = vm.envOr("DEPLOYER_KEY", uint256(0));
        if (pk == 0) vm.startBroadcast();
        else vm.startBroadcast(pk);
        lock = new JazzLiquidityLock();
        JazzGasForwarder g = new JazzGasForwarder(USDG, JAZZ, FEE_FLOW, SAFE, GAS_STATION);
        s = new JazzFlywheelSplitter(ESCROW, USDG, JAZZ, CITY, JOBS_POOL, FEE_FLOW, SEASON_POOL, address(lock), address(g));
        vm.stopBroadcast();
        console2.log("JazzLiquidityLock", address(lock));
        console2.log("JazzFlywheelSplitter", address(s));
    }
}
