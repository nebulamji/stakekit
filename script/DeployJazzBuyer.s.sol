// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {JazzBuyer} from "../src/JazzBuyer.sol";

/// Deploys JazzBuyer (ownerless USDG -> $JAZZ buyer on the live pool). Key from env DEPLOYER_KEY, never argv.
contract DeployJazzBuyer is Script {
    function run() external returns (JazzBuyer b) {
        uint256 pk = vm.envOr("DEPLOYER_KEY", uint256(0));
        if (pk == 0) vm.startBroadcast();
        else vm.startBroadcast(pk);
        b = new JazzBuyer();
        vm.stopBroadcast();
        console2.log("JazzBuyer", address(b));
    }
}
