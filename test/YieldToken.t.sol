// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {YieldToken} from "../src/YieldToken.sol";
import {ERC20YieldSplit} from "../src/ERC20YieldSplit.sol";

contract YieldTokenTest is Test {
    YieldToken token;
    address manager = address(0xA11CE);
    address alice = address(0xA);
    address bob = address(0xB);

    uint256 constant ONE = 1e18;

    function setUp() public {
        token = new YieldToken("Yield", "YLD", manager);
        vm.prank(manager);
        token.mint(alice, 1_000 * ONE);
    }

    function _addProgram(uint64 start, uint64 end, uint256 apyBps) internal returns (uint256) {
        uint128 r = token.APYBpsToRate(apyBps);
        vm.prank(manager);
        return token.addYieldProgram(start, end, r);
    }

    // -----------------------------------------------------------------
    // Basic accounting
    // -----------------------------------------------------------------

    function test_initialMintHonoursAmount() public view {
        assertEq(token.balanceOf(alice), 1_000 * ONE);
        assertEq(token.totalSupply(), 1_000 * ONE);
    }

    function test_transferMovesShares() public {
        vm.prank(alice);
        token.transfer(bob, 400 * ONE);
        assertEq(token.balanceOf(alice), 600 * ONE);
        assertEq(token.balanceOf(bob),   400 * ONE);
    }

    // -----------------------------------------------------------------
    // Single yield program
    // -----------------------------------------------------------------

    function test_singleProgramAccruesOverTime() public {
        _addProgram(uint64(block.timestamp), 0, 1_000); // 10% perpetual
        skip(365 days);
        assertApproxEqRel(token.balanceOf(alice), 1_100 * ONE, 1e14);
    }

    function test_programWithEndDateStops() public {
        uint64 start = uint64(block.timestamp);
        uint64 end = start + uint64(365 days);
        _addProgram(start, end, 1_000); // 10% for 1 year, then off

        skip(365 days);
        assertApproxEqRel(token.balanceOf(alice), 1_100 * ONE, 1e14);

        skip(365 days); // another year — but program ended
        assertApproxEqRel(token.balanceOf(alice), 1_100 * ONE, 1e14);
    }

    function test_programDeactivationFreezesYield() public {
        uint256 id = _addProgram(uint64(block.timestamp), 0, 1_000);
        skip(365 days);
        // ~1100
        vm.prank(manager);
        token.deactivateYieldProgram(id);

        skip(365 days);
        assertApproxEqRel(token.balanceOf(alice), 1_100 * ONE, 1e14);
    }

    // -----------------------------------------------------------------
    // Accumulable programs (the new behavior)
    // -----------------------------------------------------------------

    function test_overlappingProgramsCompose() public {
        // Program A: 5% for 1 year, Program B: 3% for the same year.
        // Rates sum during the overlap → 8% effective for that 1y segment.
        // 1000 * (1 + 0.08 * 1) = 1080
        uint64 start = uint64(block.timestamp);
        uint64 end = start + uint64(365 days);
        _addProgram(start, end, 500);
        _addProgram(start, end, 300);

        skip(365 days);
        assertApproxEqRel(token.balanceOf(alice), 1_080 * ONE, 1e14);
    }

    function test_partialOverlapPrograms() public {
        // A: 10% from t=0 to t=2y. B: 10% from t=1y to t=3y.
        // Segments: [0,1y] only A (10%) → 1100
        //           [1y,2y] A+B (20%)  → 1100 * 1.20 = 1320
        //           [2y,3y] only B (10%)→ 1320 * 1.10 = 1452
        uint64 t0 = uint64(block.timestamp);
        _addProgram(t0,                          t0 + uint64(2 * 365 days), 1_000);
        _addProgram(t0 + uint64(365 days),       t0 + uint64(3 * 365 days), 1_000);

        skip(3 * 365 days);
        assertApproxEqRel(token.balanceOf(alice), 1_452 * ONE, 1e14);
    }

    function test_threeSequentialProgramsDifferentRates() public {
        uint64 t0 = uint64(block.timestamp);
        _addProgram(t0,                              t0 + uint64(365 days),     500);   // 5%
        _addProgram(t0 + uint64(365 days),           t0 + uint64(2 * 365 days), 2_000); // 20%
        _addProgram(t0 + uint64(2 * 365 days),       t0 + uint64(3 * 365 days), 0);     // 0%

        skip(3 * 365 days);
        // 1000 -> 1050 -> 1260 -> 1260
        assertApproxEqRel(token.balanceOf(alice), 1_260 * ONE, 2e14);
    }

    function test_programScheduledForFuture() public {
        uint64 future = uint64(block.timestamp + 30 days);
        _addProgram(future, future + uint64(365 days), 1_000);

        // Before start: no yield
        skip(15 days);
        assertEq(token.balanceOf(alice), 1_000 * ONE);

        // After start (15 + 365 days from setup, so 350 days into the program)
        skip(365 days);
        assertApproxEqRel(token.balanceOf(alice), 1_095.89e18, 1e14); // ~10% * 350/365
    }

    function test_cannotAddRetroactiveProgram() public {
        uint128 r = token.APYBpsToRate(500);
        vm.prank(manager);
        vm.expectRevert(ERC20YieldSplit.BadProgramWindow.selector);
        token.addYieldProgram(uint64(block.timestamp - 1), 0, r);
    }

    function test_cannotAddInvertedWindow() public {
        uint128 r = token.APYBpsToRate(500);
        uint64 start = uint64(block.timestamp + 100);
        vm.prank(manager);
        vm.expectRevert(ERC20YieldSplit.BadProgramWindow.selector);
        token.addYieldProgram(start, start - 1, r);
    }

    // -----------------------------------------------------------------
    // Splits (discrete events) compose with running programs
    // -----------------------------------------------------------------

    function test_splitDoublesAllBalances() public {
        vm.prank(alice);
        token.transfer(bob, 250 * ONE);

        vm.prank(manager);
        token.applySplit(2, 1);

        assertEq(token.balanceOf(alice), 1_500 * ONE);
        assertEq(token.balanceOf(bob),     500 * ONE);
        assertEq(token.totalSupply(),    2_000 * ONE);
    }

    function test_splitAfterTwoYearsCombinesWithYield() public {
        _addProgram(uint64(block.timestamp), 0, 1_000); // 10%
        skip(2 * 365 days);
        // Linear 2y at 10% = +20% → 1200
        assertApproxEqRel(token.balanceOf(alice), 1_200 * ONE, 1e14);

        vm.prank(manager);
        token.applySplit(2, 1);

        assertApproxEqRel(token.balanceOf(alice), 2_400 * ONE, 1e14);
    }

    function test_reverseSplitHalves() public {
        vm.prank(manager);
        token.applySplit(1, 2);
        assertEq(token.balanceOf(alice), 500 * ONE);
    }

    function test_doubleTodayHalveTomorrow() public {
        // Manager doubles all balances today.
        vm.prank(manager);
        token.applySplit(2, 1);
        assertEq(token.balanceOf(alice), 2_000 * ONE);

        // Next day: halves them.
        skip(1 days);
        vm.prank(manager);
        token.applySplit(1, 2);
        assertEq(token.balanceOf(alice), 1_000 * ONE);

        // No cooldown, no migration, no holder iteration.
    }

    function test_threeSplitsInOneTransaction() public {
        // Manager can chain arbitrary splits within the same block.
        vm.startPrank(manager);
        token.applySplit(2, 1); // 2000
        token.applySplit(3, 2); // 3000
        token.applySplit(1, 4); //  750
        vm.stopPrank();
        assertEq(token.balanceOf(alice), 750 * ONE);
    }

    function test_splitDoesNotInterruptRunningProgram() public {
        _addProgram(uint64(block.timestamp), 0, 1_000); // 10%
        skip(365 days); // 1100
        vm.prank(manager);
        token.applySplit(2, 1); // 2200
        skip(365 days); // 2200 * 1.10 = 2420
        assertApproxEqRel(token.balanceOf(alice), 2_420 * ONE, 2e14);
    }

    // -----------------------------------------------------------------
    // Transfers preserve yield correctly
    // -----------------------------------------------------------------

    function test_transferAfterAccrualUsesUpdatedIndex() public {
        _addProgram(uint64(block.timestamp), 0, 1_000);
        skip(365 days);

        vm.prank(alice);
        token.transfer(bob, 100 * ONE);

        assertApproxEqAbs(token.balanceOf(alice), 1_000 * ONE, 100);
        assertApproxEqAbs(token.balanceOf(bob),     100 * ONE, 100);

        skip(365 days);
        assertApproxEqRel(token.balanceOf(alice), 1_100 * ONE, 1e14);
        assertApproxEqRel(token.balanceOf(bob),     110 * ONE, 1e14);
    }

    // -----------------------------------------------------------------
    // Access control
    // -----------------------------------------------------------------

    function test_nonManagerCannotMint() public {
        vm.expectRevert(YieldToken.NotManager.selector);
        token.mint(bob, 1 * ONE);
    }

    function test_nonManagerCannotAddProgram() public {
        vm.expectRevert(YieldToken.NotManager.selector);
        token.addYieldProgram(uint64(block.timestamp), 0, 1);
    }

    function test_nonManagerCannotSplit() public {
        vm.expectRevert(YieldToken.NotManager.selector);
        token.applySplit(2, 1);
    }

    function test_managerHandover() public {
        vm.prank(manager);
        token.setManager(bob);
        vm.prank(bob);
        token.mint(alice, 1 * ONE);
        assertEq(token.balanceOf(alice), 1_001 * ONE);
    }

    // -----------------------------------------------------------------
    // Index history
    // -----------------------------------------------------------------

    function test_indexCheckpointsRecorded() public {
        uint256 before_ = token.indexHistoryLength();
        _addProgram(uint64(block.timestamp), 0, 1_000);
        skip(30 days);
        token.accrue();
        assertGt(token.indexHistoryLength(), before_);
    }

    // -----------------------------------------------------------------
    // Edge cases
    // -----------------------------------------------------------------

    function test_zeroProgramsNoYield() public {
        skip(10 * 365 days);
        assertEq(token.balanceOf(alice), 1_000 * ONE);
    }

    function test_burnReducesSupply() public {
        vm.prank(manager);
        token.burn(alice, 200 * ONE);
        assertEq(token.balanceOf(alice), 800 * ONE);
        assertEq(token.totalSupply(),    800 * ONE);
    }

    function test_splitRevertsOnZero() public {
        vm.prank(manager);
        vm.expectRevert(ERC20YieldSplit.BadSplit.selector);
        token.applySplit(0, 1);
    }
}
