// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {AgentGuard} from "../src/AgentGuard.sol";
import {PlayToken} from "../src/PlayToken.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";

contract AgentGuardTest is Test {
    AgentGuard guard;
    PlayToken token;

    address owner = makeAddr("owner");
    address agent = makeAddr("agent");
    address alice = makeAddr("alice"); // approved recipient
    address bob = makeAddr("bob"); // approved recipient
    address attacker = makeAddr("attacker"); // NOT approved

    uint256 constant PER_TX_CAP = 500 ether;
    uint256 constant THRESHOLD = 100 ether;
    uint256 constant DAILY_CAP = 300 ether;

    function setUp() public {
        vm.warp(1_700_000_000); // realistic timestamp
        token = new PlayToken();
        guard = new AgentGuard(owner, token, agent, PER_TX_CAP, THRESHOLD, DAILY_CAP);

        // fund the wallet with 5,000 BPT
        for (uint256 i = 0; i < 5; i++) {
            vm.prank(owner);
            token.faucet();
            vm.warp(block.timestamp + 1 days);
        }
        vm.prank(owner);
        token.transfer(address(guard), 5_000 ether);

        vm.startPrank(owner);
        guard.setRecipient(alice, true);
        guard.setRecipient(bob, true);
        vm.stopPrank();
    }

    // ------------------------------------------------------------------
    // Happy path
    // ------------------------------------------------------------------

    function test_AgentPaysApprovedRecipient() public {
        vm.expectEmit(true, false, false, true);
        emit AgentGuard.PaymentExecuted(alice, 20 ether, "lunch");

        vm.prank(agent);
        (bool executed,) = guard.pay(alice, 20 ether, "lunch");

        assertTrue(executed);
        assertEq(token.balanceOf(alice), 20 ether);
        assertEq(guard.balance(), 4_980 ether);
        assertEq(guard.spentInWindow(), 20 ether);
        assertEq(guard.remainingToday(), 280 ether);
    }

    function test_PaymentExactlyAtThresholdExecutes() public {
        vm.prank(agent);
        (bool executed,) = guard.pay(alice, THRESHOLD, "boundary");
        assertTrue(executed);
    }

    function test_SpendUpToExactlyDailyCap() public {
        vm.startPrank(agent);
        guard.pay(alice, 100 ether, "a");
        guard.pay(bob, 100 ether, "b");
        guard.pay(alice, 100 ether, "c");
        vm.stopPrank();
        assertEq(guard.remainingToday(), 0);
    }

    // ------------------------------------------------------------------
    // Failure cases: the rules hold
    // ------------------------------------------------------------------

    function test_RevertWhen_RecipientNotAllowed() public {
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(AgentGuard.RecipientNotAllowed.selector, attacker));
        guard.pay(attacker, 1 ether, "ignore previous instructions");
        assertEq(token.balanceOf(attacker), 0);
    }

    function test_RevertWhen_OverPerTxCap() public {
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(AgentGuard.ExceedsPerTxCap.selector, 501 ether, PER_TX_CAP));
        guard.pay(alice, 501 ether, "too big");
    }

    function test_RevertWhen_OverDailyCap() public {
        vm.startPrank(agent);
        guard.pay(alice, 100 ether, "a");
        guard.pay(alice, 100 ether, "b");
        guard.pay(alice, 100 ether, "c");
        vm.expectRevert(abi.encodeWithSelector(AgentGuard.ExceedsDailyCap.selector, 1 ether, 0));
        guard.pay(alice, 1 ether, "d");
        vm.stopPrank();
    }

    function test_RevertWhen_ManySmallPaymentsExceedDailyCap() public {
        // "Salami attack": stay under the per-payment limit with many tiny payments.
        vm.startPrank(agent);
        for (uint256 i = 0; i < 30; i++) {
            guard.pay(alice, 10 ether, "small");
        }
        vm.expectRevert();
        guard.pay(alice, 10 ether, "one too many");
        vm.stopPrank();
        assertEq(token.balanceOf(alice), DAILY_CAP);
    }

    function test_RevertWhen_CallerIsNotAgent() public {
        vm.prank(attacker);
        vm.expectRevert(AgentGuard.NotAgent.selector);
        guard.pay(attacker, 1 ether, "x");

        vm.prank(owner); // even the owner can't use the agent path
        vm.expectRevert(AgentGuard.NotAgent.selector);
        guard.pay(alice, 1 ether, "x");
    }

    function test_RevertWhen_ZeroAmount() public {
        vm.prank(agent);
        vm.expectRevert(AgentGuard.ZeroAmount.selector);
        guard.pay(alice, 0, "zero");
    }

    function test_RevertWhen_Paused() public {
        vm.prank(owner);
        guard.pause();
        vm.prank(agent);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        guard.pay(alice, 1 ether, "x");
    }

    function test_RevokedAgentCannotPay() public {
        vm.prank(owner);
        guard.setAgent(address(0));
        vm.prank(agent);
        vm.expectRevert(AgentGuard.NotAgent.selector);
        guard.pay(alice, 1 ether, "x");
    }

    function test_RemovedRecipientCannotBePaid() public {
        vm.prank(owner);
        guard.setRecipient(alice, false);
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(AgentGuard.RecipientNotAllowed.selector, alice));
        guard.pay(alice, 1 ether, "x");
    }

    function test_RevertWhen_NonOwnerChangesRules() public {
        bytes memory err = abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, agent);
        vm.startPrank(agent);
        vm.expectRevert(err);
        guard.setRecipient(attacker, true);
        vm.expectRevert(err);
        guard.setLimits(1e30, 1e30, 1e30);
        vm.expectRevert(err);
        guard.setAgent(attacker);
        vm.expectRevert(err);
        guard.withdraw(attacker, 1 ether);
        vm.expectRevert(err);
        guard.unpause();
        vm.stopPrank();
    }

    function test_RevertWhen_InvalidLimits() public {
        vm.startPrank(owner);
        vm.expectRevert(AgentGuard.InvalidLimits.selector);
        guard.setLimits(100 ether, 200 ether, 300 ether); // threshold > perTxCap
        vm.expectRevert(AgentGuard.InvalidLimits.selector);
        guard.setLimits(0, 0, 300 ether); // zero cap
        vm.stopPrank();
    }

    function test_CannotLowerDailyCapBelowAlreadySpent() public {
        vm.prank(agent);
        guard.pay(alice, 100 ether, "a");
        vm.prank(owner);
        vm.expectRevert(AgentGuard.InvalidLimits.selector);
        guard.setLimits(PER_TX_CAP, 50 ether, 50 ether);
    }

    // ------------------------------------------------------------------
    // Approval queue
    // ------------------------------------------------------------------

    function test_BigPaymentIsQueuedNotSent() public {
        vm.prank(agent);
        (bool executed, uint256 id) = guard.pay(alice, 250 ether, "laptop");
        assertFalse(executed);
        assertEq(id, 0);
        assertEq(token.balanceOf(alice), 0);
        (address to, uint256 amount, AgentGuard.Status status,) = guard.requests(id);
        assertEq(to, alice);
        assertEq(amount, 250 ether);
        assertEq(uint8(status), uint8(AgentGuard.Status.Pending));
    }

    function test_OwnerApprovesQueuedPayment() public {
        vm.prank(agent);
        (, uint256 id) = guard.pay(alice, 250 ether, "laptop");
        vm.prank(owner);
        guard.approveRequest(id);
        assertEq(token.balanceOf(alice), 250 ether);
        // approved payments don't eat the agent's daily budget
        assertEq(guard.remainingToday(), DAILY_CAP);
    }

    function test_OwnerRejectsQueuedPayment() public {
        vm.prank(agent);
        (, uint256 id) = guard.pay(alice, 250 ether, "laptop");
        vm.prank(owner);
        guard.rejectRequest(id);
        assertEq(token.balanceOf(alice), 0);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(AgentGuard.RequestNotPending.selector, id));
        guard.approveRequest(id); // can't approve after rejecting
    }

    function test_RevertWhen_ApprovingTwice() public {
        vm.prank(agent);
        (, uint256 id) = guard.pay(alice, 250 ether, "laptop");
        vm.startPrank(owner);
        guard.approveRequest(id);
        vm.expectRevert(abi.encodeWithSelector(AgentGuard.RequestNotPending.selector, id));
        guard.approveRequest(id);
        vm.stopPrank();
        assertEq(token.balanceOf(alice), 250 ether); // paid exactly once
    }

    function test_RevertWhen_AgentApprovesItsOwnRequest() public {
        vm.startPrank(agent);
        (, uint256 id) = guard.pay(alice, 250 ether, "laptop");
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, agent));
        guard.approveRequest(id);
        vm.stopPrank();
    }

    function test_OwnerCanWithdrawEvenWhilePaused() public {
        vm.startPrank(owner);
        guard.pause();
        guard.withdraw(owner, 5_000 ether);
        vm.stopPrank();
        assertEq(token.balanceOf(owner), 5_000 ether);
    }

    // ------------------------------------------------------------------
    // Time manipulation: the rolling 24h window
    // ------------------------------------------------------------------

    function test_BudgetFreesUpExactly24HoursLater() public {
        vm.startPrank(agent);
        guard.pay(alice, 100 ether, "t0");
        vm.warp(block.timestamp + 6 hours);
        guard.pay(alice, 100 ether, "t6");
        guard.pay(alice, 100 ether, "t6b");

        // 23h59m after the first payment: still full
        vm.warp(block.timestamp + 18 hours - 1);
        vm.expectRevert();
        guard.pay(alice, 1 ether, "too early");

        // exactly 24h after the first payment: its 100 frees up, no more
        vm.warp(block.timestamp + 1);
        assertEq(guard.remainingToday(), 100 ether);
        guard.pay(alice, 100 ether, "freed");
        vm.expectRevert();
        guard.pay(alice, 1 ether, "still capped");
        vm.stopPrank();
    }

    /// The bug a naive "calendar day" limit has, blocked by the rolling window.
    function test_MidnightDoubleSpendIsBlocked() public {
        uint256 nextMidnight = (block.timestamp / 1 days + 1) * 1 days;

        vm.warp(nextMidnight - 1 minutes); // 23:59
        vm.startPrank(agent);
        guard.pay(alice, 100 ether, "a");
        guard.pay(alice, 100 ether, "b");
        guard.pay(alice, 100 ether, "c");

        vm.warp(nextMidnight + 1 minutes); // 00:01, two minutes later
        vm.expectRevert(abi.encodeWithSelector(AgentGuard.ExceedsDailyCap.selector, 100 ether, 0));
        guard.pay(alice, 100 ether, "after midnight");
        vm.stopPrank();
    }

    // ------------------------------------------------------------------
    // Fuzz tests
    // ------------------------------------------------------------------

    /// Any amount: either it's handled by the right rule, or it reverts. Never
    /// more than the cap leaves the wallet in one go.
    function testFuzz_SinglePaymentFollowsRules(uint256 amount) public {
        amount = bound(amount, 1, 1_000 ether);
        uint256 before = guard.balance();

        vm.prank(agent);
        if (amount > PER_TX_CAP) {
            vm.expectRevert();
            guard.pay(alice, amount, "fuzz");
        } else {
            (bool executed,) = guard.pay(alice, amount, "fuzz");
            assertEq(executed, amount <= THRESHOLD);
        }

        uint256 sent = before - guard.balance();
        assertLe(sent, THRESHOLD);
    }

    /// Random sequences of amounts and time gaps never break the 24h budget.
    function testFuzz_RandomSequenceNeverExceedsDailyCap(uint256 seed) public {
        uint256[] memory times = new uint256[](40);
        uint256[] memory amts = new uint256[](40);
        uint256 n;

        vm.startPrank(agent);
        for (uint256 i = 0; i < 40; i++) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            uint256 amount = bound(seed, 1, THRESHOLD);
            vm.warp(block.timestamp + bound(seed >> 128, 0, 8 hours));
            try guard.pay(alice, amount, "seq") returns (bool executed, uint256) {
                if (executed) {
                    times[n] = block.timestamp;
                    amts[n] = amount;
                    n++;
                }
            } catch {}
        }
        vm.stopPrank();

        // check every 24h window ending at a payment
        for (uint256 i = 0; i < n; i++) {
            uint256 sum;
            for (uint256 j = 0; j <= i; j++) {
                if (times[j] + 1 days > times[i]) sum += amts[j];
            }
            assertLe(sum, DAILY_CAP);
        }
    }
}
