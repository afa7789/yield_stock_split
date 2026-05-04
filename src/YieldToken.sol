// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20YieldSplit} from "./ERC20YieldSplit.sol";

/// @title YieldToken
/// @notice Reference implementation that wires {ERC20YieldSplit} to a single
///         `manager` address. Use this as a starting point or as a working
///         example of how to plug the abstract base into your own access
///         control (Ownable, AccessControl, multisig, DAO, etc.).
contract YieldToken is ERC20YieldSplit {
    address public manager;

    event ManagerChanged(address indexed oldManager, address indexed newManager);

    error NotManager();

    modifier onlyManager() {
        if (msg.sender != manager) revert NotManager();
        _;
    }

    constructor(string memory name_, string memory symbol_, address manager_)
        ERC20YieldSplit(name_, symbol_)
    {
        if (manager_ == address(0)) revert ZeroAddress();
        manager = manager_;
    }

    // --- Supply ---

    function mint(address to, uint256 amount) external onlyManager {
        _mint(to, amount);
    }

    function burn(address from, uint256 amount) external onlyManager {
        _burn(from, amount);
    }

    // --- Yield programs ---

    function addYieldProgram(uint64 start, uint64 end, uint128 ratePerSecond)
        external
        onlyManager
        returns (uint256)
    {
        return _addYieldProgram(start, end, ratePerSecond);
    }

    function deactivateYieldProgram(uint256 id) external onlyManager {
        _deactivateYieldProgram(id);
    }

    // --- Discrete events ---

    function applySplit(uint256 numerator, uint256 denominator) external onlyManager {
        _applySplit(numerator, denominator);
    }

    // --- Manager handover ---

    function setManager(address newManager) external onlyManager {
        if (newManager == address(0)) revert ZeroAddress();
        emit ManagerChanged(manager, newManager);
        manager = newManager;
    }
}
