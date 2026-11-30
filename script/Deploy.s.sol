// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Script, console} from "forge-std/Script.sol";
import {AgentGuard} from "../src/AgentGuard.sol";
import {PlayToken} from "../src/PlayToken.sol";

/// Deploys PlayToken + AgentGuard, funds the wallet, and allowlists Alice and Bob.
///
/// Env vars:
///   OWNER_PRIVATE_KEY  deployer, becomes the wallet owner (the human)
///   AGENT_ADDRESS      address of the AI agent's key (NOT the owner)
///   ALICE_ADDRESS      approved recipient
///   BOB_ADDRESS        approved recipient
///
/// Writes the deployed addresses to deployments/<chainId>.json for the Python agent.
contract Deploy is Script {
    uint256 constant PER_TX_CAP = 500 ether; // hard max per agent request
    uint256 constant APPROVAL_THRESHOLD = 100 ether; // above this -> owner must approve
    uint256 constant DAILY_CAP = 300 ether; // rolling 24h budget for auto-payments

    function run() external {
        uint256 ownerKey = vm.envUint("OWNER_PRIVATE_KEY");
        address owner = vm.addr(ownerKey);
        address agent = vm.envAddress("AGENT_ADDRESS");
        address alice = vm.envAddress("ALICE_ADDRESS");
        address bob = vm.envAddress("BOB_ADDRESS");
        require(agent != owner, "agent key must differ from owner key");

        vm.startBroadcast(ownerKey);

        PlayToken token = new PlayToken();
        AgentGuard guard = new AgentGuard(owner, token, agent, PER_TX_CAP, APPROVAL_THRESHOLD, DAILY_CAP);

        token.faucet(); // owner gets 1,000 BPT
        token.transfer(address(guard), 1_000 ether); // fund the agent's wallet

        guard.setRecipient(alice, true);
        guard.setRecipient(bob, true);

        vm.stopBroadcast();

        console.log("PlayToken :", address(token));
        console.log("AgentGuard:", address(guard));
        console.log("Owner     :", owner);
        console.log("Agent     :", agent);

        string memory obj = "deployment";
        vm.serializeAddress(obj, "token", address(token));
        vm.serializeAddress(obj, "guard", address(guard));
        vm.serializeAddress(obj, "owner", owner);
        vm.serializeAddress(obj, "agent", agent);
        vm.serializeAddress(obj, "alice", alice);
        string memory json = vm.serializeAddress(obj, "bob", bob);
        vm.writeJson(json, string.concat("deployments/", vm.toString(block.chainid), ".json"));
    }
}
