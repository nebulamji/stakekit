// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {JazzFeeFlow} from "../src/JazzFeeFlow.sol";

/// Deploys JazzFeeFlow on Robinhood Chain. The key comes from the environment (DEPLOYER_KEY), never the command line.
/// Simulate: forge script script/DeployJazzFeeFlow.s.sol --fork-url $RPC
/// Broadcast: DEPLOYER_KEY=… forge script script/DeployJazzFeeFlow.s.sol --rpc-url $RPC --broadcast
contract DeployJazzFeeFlow is Script {
    address constant JAZZ = 0x1f243c6638a6BEcd787f326b240227687A3835Bc;
    uint256 constant EPOCH = 1 days;
    uint256 constant MIN_INIT = 1_000_000e18; // the lowest start price: 1M $JAZZ
    uint256 constant MAX_INIT = 100_000_000e18; // the highest start price: 100M $JAZZ
    uint256 constant FLOOR = 1_000e18; // the price never falls below 1,000 $JAZZ

    function run() external returns (JazzFeeFlow f) {
        uint256 pk = vm.envOr("DEPLOYER_KEY", uint256(0));
        if (pk == 0) vm.startBroadcast();
        else vm.startBroadcast(pk);
        f = new JazzFeeFlow(JAZZ, EPOCH, MIN_INIT, MAX_INIT, FLOOR);
        vm.stopBroadcast();
        console2.log("JazzFeeFlow", address(f));
    }
}
