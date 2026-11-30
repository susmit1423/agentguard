// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";

/// A deliberately BAD spending limit, kept only to demonstrate the bug that
/// AgentGuard's rolling window fixes. It resets the budget at midnight (UTC).
contract NaiveCalendarDayLimit {
    uint256 public immutable dailyCap;
    uint256 public currentDay;
    uint256 public spentToday;

    constructor(uint256 cap) {
        dailyCap = cap;
    }

    function spend(uint256 amount) external {
        uint256 today = block.timestamp / 1 days;
        if (today != currentDay) {
            currentDay = today;
            spentToday = 0; // <- budget resets at midnight, regardless of recent spending
        }
        require(spentToday + amount <= dailyCap, "over daily cap");
        spentToday += amount;
    }
}

contract NaiveLimitTest is Test {
    /// Shows the boundary problem: 2x the "daily" cap spent within 2 minutes.
    function test_NaiveLimitAllowsDoubleSpendAcrossMidnight() public {
        vm.warp(1_700_000_000);
        NaiveCalendarDayLimit naive = new NaiveCalendarDayLimit(300 ether);
        uint256 nextMidnight = (block.timestamp / 1 days + 1) * 1 days;

        vm.warp(nextMidnight - 1 minutes); // 23:59
        naive.spend(300 ether);

        vm.warp(nextMidnight + 1 minutes); // 00:01
        naive.spend(300 ether); // succeeds: 600 spent in 2 minutes

        assertEq(naive.spentToday(), 300 ether);
        // => total in the last 2 minutes = 600 ether = 2x the cap
    }
}
