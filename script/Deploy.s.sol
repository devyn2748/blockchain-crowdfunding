// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Script.sol";
import "../src/compaign.sol";

/// Deploys one demo campaign to the local Anvil chain.
/// Anvil account 0 = organizer (deploys), account 1 = auditor, accounts 2-4 = donors.
contract Deploy is Script {
    function run() external {
        address auditor = vm.envOr("AUDITOR", address(0x70997970C51812dc3A010C7d01b50e0d17dc79C8));
        vm.startBroadcast();
        Campaign_funds c = new Campaign_funds(
            auditor, payable(msg.sender), "Little Steps Daycare: classroom equipment", 10 ether, 7 days
        );
        vm.stopBroadcast();
        console.log("Campaign_funds deployed at", address(c));
    }
}
