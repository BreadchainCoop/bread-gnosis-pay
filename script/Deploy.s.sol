// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {BreadCardTopUp} from "../src/BreadCardTopUp.sol";
import {GnosisAddresses as G} from "./GnosisAddresses.sol";

/// forge script script/Deploy.s.sol --rpc-url gnosis --broadcast --account <keystore>
contract Deploy is Script {
    function run() external returns (BreadCardTopUp topUp) {
        require(block.chainid == 100, "Gnosis Chain only");
        vm.startBroadcast();
        topUp = new BreadCardTopUp(G.BREAD, G.WXDAI, G.X3CRV, G.EURE, G.CURVE_3POOL, G.CURVE_EURE_POOL, G.CURVE_BREAD_POOL);
        vm.stopBroadcast();
        console.log("BreadCardTopUp deployed at", address(topUp));
    }
}
