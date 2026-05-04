// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC20YieldSplit} from "../src/ERC20YieldSplit.sol";

/// @dev Sample subclass demonstrating library-style integration.
///      Wires the abstract base to a two-role permission model:
///      `owner` can add/cancel programs and split, `treasurer` can mint/burn.
contract DualRoleToken is ERC20YieldSplit {
    address public owner;
    address public treasurer;

    error NotOwner();
    error NotTreasurer();

    modifier onlyOwner() { if (msg.sender != owner) revert NotOwner(); _; }
    modifier onlyTreasurer() { if (msg.sender != treasurer) revert NotTreasurer(); _; }

    constructor(address owner_, address treasurer_) ERC20YieldSplit("Dual", "DUO") {
        owner = owner_;
        treasurer = treasurer_;
    }

    function mint(address to, uint256 amount) external onlyTreasurer { _mint(to, amount); }
    function burn(address from, uint256 amount) external onlyTreasurer { _burn(from, amount); }
    function applySplit(uint256 n, uint256 d) external onlyOwner { _applySplit(n, d); }
    function addProgram(uint64 s, uint64 e, uint128 r) external onlyOwner returns (uint256) {
        return _addYieldProgram(s, e, r);
    }
    function cancelProgram(uint256 id) external onlyOwner { _deactivateYieldProgram(id); }
}

contract ERC20YieldSplitIntegrationTest is Test {
    DualRoleToken token;
    address ownerAddr = address(0x0E);
    address treasurer = address(0x07);
    address alice = address(0xA);

    uint256 constant ONE = 1e18;

    function setUp() public {
        token = new DualRoleToken(ownerAddr, treasurer);
        vm.prank(treasurer);
        token.mint(alice, 1_000 * ONE);
    }

    function test_libraryStyle_treasurerMints() public view {
        assertEq(token.balanceOf(alice), 1_000 * ONE);
    }

    function test_libraryStyle_ownerSplitsButTreasurerCannot() public {
        vm.prank(ownerAddr);
        token.applySplit(2, 1);
        assertEq(token.balanceOf(alice), 2_000 * ONE);

        vm.prank(treasurer);
        vm.expectRevert(DualRoleToken.NotOwner.selector);
        token.applySplit(2, 1);
    }

    function test_libraryStyle_treasurerMintsButOwnerCannot() public {
        vm.prank(ownerAddr);
        vm.expectRevert(DualRoleToken.NotTreasurer.selector);
        token.mint(alice, 1 * ONE);
    }

    function test_libraryStyle_yieldProgramRunsTransparently() public {
        uint128 r = token.APYBpsToRate(1_000); // 10%
        vm.prank(ownerAddr);
        token.addProgram(uint64(block.timestamp), 0, r);
        skip(365 days);
        assertApproxEqRel(token.balanceOf(alice), 1_100 * ONE, 1e14);
    }

    function test_libraryStyle_doubleTodayHalveTomorrow() public {
        vm.prank(ownerAddr);
        token.applySplit(2, 1);
        skip(1 days);
        vm.prank(ownerAddr);
        token.applySplit(1, 2);
        assertEq(token.balanceOf(alice), 1_000 * ONE);
    }
}
