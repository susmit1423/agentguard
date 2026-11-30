// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title AgentGuard
/// @notice A token wallet an AI agent can spend from, with the safety rules
///         enforced on-chain instead of in the agent's prompt.
///
///   Owner (human)  -> sets rules, approves big payments, pauses, revokes the agent
///   Agent (AI key) -> can only call pay(), and only within the rules
///
/// Rules checked on every agent payment:
///   1. recipient is on the owner's allowlist
///   2. amount <= perTxCap                     (hard maximum, otherwise revert)
///   3. amount >  approvalThreshold            -> queued for the owner, not sent
///   4. total auto-paid in the last 24 hours  <= dailyCap (ROLLING window)
contract AgentGuard is Ownable, Pausable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant WINDOW = 24 hours;

    IERC20 public immutable token;
    address public agent;

    uint256 public perTxCap;
    uint256 public approvalThreshold;
    uint256 public dailyCap;

    mapping(address => bool) public allowedRecipient;

    // ---------- rolling 24h window (a FIFO queue of recent payments) ----------
    struct Spend {
        uint64 time;
        uint192 amount;
    }

    Spend[] private _spends; // every auto-executed payment, oldest first
    uint256 private _head; // index of the oldest payment still inside the window
    uint256 private _windowSpent; // running sum of payments inside the window

    // ---------- approval queue ----------
    enum Status {
        None,
        Pending,
        Approved,
        Rejected
    }

    struct Request {
        address to;
        uint256 amount;
        Status status;
        string memo;
    }

    Request[] public requests;

    // ---------- events ----------
    event AgentChanged(address indexed oldAgent, address indexed newAgent);
    event LimitsChanged(uint256 perTxCap, uint256 approvalThreshold, uint256 dailyCap);
    event RecipientSet(address indexed recipient, bool allowed);
    event PaymentExecuted(address indexed to, uint256 amount, string memo);
    event PaymentQueued(uint256 indexed requestId, address indexed to, uint256 amount, string memo);
    event RequestApproved(uint256 indexed requestId);
    event RequestRejected(uint256 indexed requestId);
    event Withdrawn(address indexed to, uint256 amount);

    // ---------- errors (the agent reads these to explain failures) ----------
    error NotAgent();
    error ZeroAmount();
    error ZeroAddress();
    error RecipientNotAllowed(address to);
    error ExceedsPerTxCap(uint256 amount, uint256 cap);
    error ExceedsDailyCap(uint256 amount, uint256 remaining);
    error InvalidLimits();
    error RequestNotPending(uint256 requestId);

    modifier onlyAgent() {
        if (msg.sender != agent) revert NotAgent();
        _;
    }

    constructor(
        address owner_,
        IERC20 token_,
        address agent_,
        uint256 perTxCap_,
        uint256 approvalThreshold_,
        uint256 dailyCap_
    ) Ownable(owner_) {
        if (address(token_) == address(0)) revert ZeroAddress();
        token = token_;
        agent = agent_;
        _setLimits(perTxCap_, approvalThreshold_, dailyCap_);
        emit AgentChanged(address(0), agent_);
    }

    // =====================================================================
    //                          AGENT ENTRY POINT
    // =====================================================================

    /// @notice The only function the AI agent's key can call.
    /// @return executed true if paid now, false if queued for owner approval
    /// @return requestId id of the queued request (0 and meaningless if executed)
    function pay(address to, uint256 amount, string calldata memo)
        external
        onlyAgent
        whenNotPaused
        nonReentrant
        returns (bool executed, uint256 requestId)
    {
        if (amount == 0) revert ZeroAmount();
        if (!allowedRecipient[to]) revert RecipientNotAllowed(to);
        if (amount > perTxCap) revert ExceedsPerTxCap(amount, perTxCap);

        // Big payment: park it for a human instead of sending it.
        if (amount > approvalThreshold) {
            requestId = requests.length;
            requests.push(Request({to: to, amount: amount, status: Status.Pending, memo: memo}));
            emit PaymentQueued(requestId, to, amount, memo);
            return (false, requestId);
        }

        // Small payment: must fit inside the rolling 24h budget.
        _expireOldSpends();
        uint256 remaining = dailyCap - _windowSpent; // _windowSpent <= dailyCap always holds
        if (amount > remaining) revert ExceedsDailyCap(amount, remaining);

        _spends.push(Spend({time: uint64(block.timestamp), amount: uint192(amount)}));
        _windowSpent += amount;

        token.safeTransfer(to, amount);
        emit PaymentExecuted(to, amount, memo);
        return (true, 0);
    }

    // =====================================================================
    //                          OWNER CONTROLS
    // =====================================================================

    function approveRequest(uint256 requestId) external onlyOwner nonReentrant {
        Request storage r = requests[requestId];
        if (r.status != Status.Pending) revert RequestNotPending(requestId);
        r.status = Status.Approved;
        token.safeTransfer(r.to, r.amount);
        emit RequestApproved(requestId);
        emit PaymentExecuted(r.to, r.amount, r.memo);
    }

    function rejectRequest(uint256 requestId) external onlyOwner {
        Request storage r = requests[requestId];
        if (r.status != Status.Pending) revert RequestNotPending(requestId);
        r.status = Status.Rejected;
        emit RequestRejected(requestId);
    }

    /// @notice Kill switch: replace the agent key (address(0) revokes it entirely).
    function setAgent(address newAgent) external onlyOwner {
        emit AgentChanged(agent, newAgent);
        agent = newAgent;
    }

    function setRecipient(address recipient, bool allowed) external onlyOwner {
        if (recipient == address(0)) revert ZeroAddress();
        allowedRecipient[recipient] = allowed;
        emit RecipientSet(recipient, allowed);
    }

    function setLimits(uint256 perTxCap_, uint256 approvalThreshold_, uint256 dailyCap_) external onlyOwner {
        _expireOldSpends();
        // Never let the cap drop below what's already spent in the window,
        // otherwise `dailyCap - _windowSpent` would underflow.
        if (dailyCap_ < _windowSpent) revert InvalidLimits();
        _setLimits(perTxCap_, approvalThreshold_, dailyCap_);
    }

    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    /// @notice Owner can always pull funds out (works even while paused).
    function withdraw(address to, uint256 amount) external onlyOwner nonReentrant {
        if (to == address(0)) revert ZeroAddress();
        token.safeTransfer(to, amount);
        emit Withdrawn(to, amount);
    }

    // =====================================================================
    //                              VIEWS
    // =====================================================================

    /// @notice How much the agent has auto-spent in the last 24 hours.
    function spentInWindow() public view returns (uint256 total) {
        for (uint256 i = _head; i < _spends.length; i++) {
            if (_spends[i].time + WINDOW > block.timestamp) total += _spends[i].amount;
        }
    }

    function remainingToday() external view returns (uint256) {
        return dailyCap - spentInWindow();
    }

    function requestCount() external view returns (uint256) {
        return requests.length;
    }

    function balance() external view returns (uint256) {
        return token.balanceOf(address(this));
    }

    // =====================================================================
    //                             INTERNAL
    // =====================================================================

    /// @dev Pop payments older than 24h off the front of the queue.
    ///      Each payment is pushed once and popped once, so the cost is
    ///      amortized O(1) per payment.
    function _expireOldSpends() internal {
        uint256 len = _spends.length;
        uint256 head = _head;
        uint256 spent = _windowSpent;
        while (head < len && _spends[head].time + WINDOW <= block.timestamp) {
            spent -= _spends[head].amount;
            delete _spends[head]; // gas refund
            head++;
        }
        _head = head;
        _windowSpent = spent;
    }

    function _setLimits(uint256 perTxCap_, uint256 approvalThreshold_, uint256 dailyCap_) internal {
        // threshold <= perTxCap, and an auto-payment must be able to fit in a day.
        if (perTxCap_ == 0 || approvalThreshold_ > perTxCap_ || approvalThreshold_ > dailyCap_) {
            revert InvalidLimits();
        }
        perTxCap = perTxCap_;
        approvalThreshold = approvalThreshold_;
        dailyCap = dailyCap_;
        emit LimitsChanged(perTxCap_, approvalThreshold_, dailyCap_);
    }
}
