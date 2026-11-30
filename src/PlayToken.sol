// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @title PlayToken (BoilerPoints, BPT)
/// @notice Worthless test token so the demo never touches real money.
///         Anyone can claim 1,000 BPT from the faucet once per day.
contract PlayToken is ERC20 {
    uint256 public constant FAUCET_AMOUNT = 1_000 ether; // 1,000 BPT (18 decimals)
    uint256 public constant FAUCET_COOLDOWN = 1 days;

    mapping(address => uint256) public lastClaim;

    error FaucetCooldown(uint256 availableAt);

    constructor() ERC20("BoilerPoints", "BPT") {}

    function faucet() external {
        uint256 last = lastClaim[msg.sender];
        if (last != 0 && block.timestamp < last + FAUCET_COOLDOWN) {
            revert FaucetCooldown(last + FAUCET_COOLDOWN);
        }
        lastClaim[msg.sender] = block.timestamp;
        _mint(msg.sender, FAUCET_AMOUNT);
    }
}
