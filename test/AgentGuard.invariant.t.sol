// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {AgentGuard} from "../src/AgentGuard.sol";
import {PlayToken} from "../src/PlayToken.sol";

/// The fuzzer calls these functions in random order with random inputs,
/// pretending to be a hijacked agent. We record every successful payment.
contract Handler is Test {
    AgentGuard public guard;
    address public agent;
    address[] public recipients; // mix of allowed and NOT allowed

    uint256[] public paidTimes;
    uint256[] public paidAmounts;

    constructor(AgentGuard guard_, address agent_, address[] memory recipients_) {
        guard = guard_;
        agent = agent_;
        recipients = recipients_;
    }

    function pay(uint256 recipientSeed, uint256 amount) external {
        address to = recipients[recipientSeed % recipients.length];
        // mostly small (auto-pay) amounts so the fuzzer actually fills the budget,
        // with some above the threshold / per-tx cap mixed in
        amount = amount % 10 == 0 ? bound(amount, 1, 600 ether) : bound(amount, 1, 100 ether);
        vm.prank(agent);
        try guard.pay(to, amount, "inv") returns (bool executed, uint256) {
            if (executed) {
                paidTimes.push(block.timestamp);
                paidAmounts.push(amount);
            }
        } catch {}
    }

    function wait(uint256 secondsToWait) external {
        vm.warp(block.timestamp + bound(secondsToWait, 0, 3 hours));
    }

    function paymentCount() external view returns (uint256) {
        return paidTimes.length;
    }
}

contract AgentGuardInvariantTest is Test {
    AgentGuard guard;
    PlayToken token;
    Handler handler;

    address owner = makeAddr("owner");
    address agent = makeAddr("agent");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address attacker1 = makeAddr("attacker1");
    address attacker2 = makeAddr("attacker2");

    uint256 constant DAILY_CAP = 300 ether;

    function setUp() public {
        vm.warp(1_700_000_000);
        token = new PlayToken();
        guard = new AgentGuard(owner, token, agent, 500 ether, 100 ether, DAILY_CAP);
        deal(address(token), address(guard), 1_000_000 ether);

        vm.startPrank(owner);
        guard.setRecipient(alice, true);
        guard.setRecipient(bob, true);
        vm.stopPrank();

        address[] memory rs = new address[](4);
        rs[0] = alice;
        rs[1] = bob;
        rs[2] = attacker1;
        rs[3] = attacker2;
        handler = new Handler(guard, agent, rs);
        targetContract(address(handler));
    }

    /// Unapproved addresses never receive a single token.
    function invariant_AttackersNeverPaid() public view {
        assertEq(token.balanceOf(attacker1), 0);
        assertEq(token.balanceOf(attacker2), 0);
    }

    /// In ANY 24h window, total auto-paid <= dailyCap.
    function invariant_RollingWindowNeverExceeded() public view {
        uint256 n = handler.paymentCount();
        for (uint256 i = 0; i < n; i++) {
            uint256 sum;
            uint256 ti = handler.paidTimes(i);
            for (uint256 j = 0; j <= i; j++) {
                if (handler.paidTimes(j) + 1 days > ti) sum += handler.paidAmounts(j);
            }
            assertLe(sum, DAILY_CAP);
        }
    }

    /// Tokens only leave to approved recipients: wallet loss == what alice + bob got.
    function invariant_Accounting() public view {
        assertEq(1_000_000 ether - guard.balance(), token.balanceOf(alice) + token.balanceOf(bob));
    }

    /// The contract's own view always agrees with the cap.
    function invariant_ViewNeverAboveCap() public view {
        assertLe(guard.spentInWindow(), DAILY_CAP);
    }
}
