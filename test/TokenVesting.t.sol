// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {TokenVesting} from "../src/TokenVesting.sol";
import {DeployTokenVesting} from "../script/DeployTokenVesting.s.sol";
import {MockERC20} from "test/mocks/MockERC20.sol";
import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

contract TokenVestingTest is Test {
    MockERC20 token;
    TokenVesting vesting;
    address OWNER = makeAddr("owner");
    address EMPLOYEE = makeAddr("employee");
    address NEW_OWNER = makeAddr("newOwner");
    uint256 constant TOTAL = 100 * 10 ** 8;

    function setUp() public {
        token = new MockERC20("WBITCOIN", "BTC", 8);
        vesting = new TokenVesting(token, OWNER);
        token.mint(OWNER, TOTAL);
        vm.prank(OWNER);
        token.approve(address(vesting), TOTAL);
    }

    function test_CreateVestingStoresScheduleAndPullsTokens() public {
        vm.prank(OWNER);
        vesting.createVesting(EMPLOYEE, TOTAL, uint64(block.timestamp));
        assertEq(token.balanceOf(address(vesting)), TOTAL);
        assertEq(token.balanceOf(address(OWNER)), 0);
        TokenVesting.VestingSchedule memory s = vesting.getVestingSchedule(EMPLOYEE);
        assertEq(s.totalAmount, TOTAL);
    }

    function test_ClaimBeforeFirstUnLockReverts() public {
        vm.prank(OWNER);
        vesting.createVesting(EMPLOYEE, TOTAL, uint64(block.timestamp));
        vm.expectRevert(abi.encodeWithSelector(TokenVesting.TokenVesting__NothingToClaim.selector, EMPLOYEE));
        vm.prank(EMPLOYEE);
        vesting.claim();
    }

    function test_ClaimAndWithdrawFirstTranche() public {
        vm.prank(OWNER);
        vesting.createVesting(EMPLOYEE, TOTAL, uint64(block.timestamp));
        vm.warp(block.timestamp + 365 days);
        vm.startPrank(EMPLOYEE);
        vesting.claim();
        vesting.withdraw();
        vm.stopPrank();
        assertEq(token.balanceOf(address(EMPLOYEE)), TOTAL / 4);
        assertEq(token.balanceOf(address(vesting)), TOTAL - (TOTAL / 4));
        assertEq(vesting.withdrawnAmount(EMPLOYEE), TOTAL / 4);
    }

    function test_ClaimInWindowTheWithdrawAfterWindow() public {
        vm.prank(OWNER);
        vesting.createVesting(EMPLOYEE, TOTAL, uint64(block.timestamp));
        vm.warp(block.timestamp + 365 days);
        vm.startPrank(EMPLOYEE);
        vesting.claim();
        vm.warp(block.timestamp + 150 days);
        vesting.withdraw();
        vm.stopPrank();
        assertEq(token.balanceOf(address(EMPLOYEE)), TOTAL / 4);
        vm.expectRevert(abi.encodeWithSelector(TokenVesting.TokenVesting__NothingToReclaim.selector, EMPLOYEE));
        vm.prank(OWNER);
        vesting.reclaimExpired(EMPLOYEE);
    }

    function test_UnclaimedTrancheExpiresAndOwnerReclaims() public {
        vm.prank(OWNER);
        vesting.createVesting(EMPLOYEE, TOTAL, uint64(block.timestamp));
        vm.warp(block.timestamp + 365 days + 120 days);
        vm.expectRevert(abi.encodeWithSelector(TokenVesting.TokenVesting__NothingToClaim.selector, EMPLOYEE));
        vm.prank(EMPLOYEE);
        vesting.claim();
        vm.prank(OWNER);
        vesting.reclaimExpired(EMPLOYEE);
        assertEq(token.balanceOf(address(OWNER)), TOTAL / 4);
    }

    function test_ClaimTwiceSameTrancheReverts() public {
        vm.prank(OWNER);
        vesting.createVesting(EMPLOYEE, TOTAL, uint64(block.timestamp));
        vm.warp(block.timestamp + 365 days);
        vm.startPrank(EMPLOYEE);
        vesting.claim();
        vm.expectRevert(abi.encodeWithSelector(TokenVesting.TokenVesting__NothingToClaim.selector, EMPLOYEE));
        vesting.claim();
        vm.stopPrank();
    }

    function test_RevokeReturnsOnlyLockedTranches() public {
        vm.prank(OWNER);
        vesting.createVesting(EMPLOYEE, TOTAL, uint64(block.timestamp));
        vm.warp(block.timestamp + 365 days);
        vm.prank(OWNER);
        vesting.revoke(EMPLOYEE);
        assertEq(token.balanceOf(address(OWNER)), TOTAL * 3 / 4);
        vm.startPrank(EMPLOYEE);
        vesting.claim();
        vesting.withdraw();
        vm.stopPrank();
        assertEq(token.balanceOf(address(EMPLOYEE)), TOTAL / 4);
    }

    function test_RevokeCannotTakeClaimedTranche() public {
        vm.prank(OWNER);
        vesting.createVesting(EMPLOYEE, TOTAL, uint64(block.timestamp));
        vm.warp(block.timestamp + 365 days);
        vm.prank(EMPLOYEE);
        vesting.claim();
        vm.prank(OWNER);
        vesting.revoke(EMPLOYEE);
        assertEq(token.balanceOf(address(OWNER)), TOTAL * 3 / 4);
        vm.prank(EMPLOYEE);
        vesting.withdraw();
        assertEq(token.balanceOf(address(EMPLOYEE)), TOTAL / 4);
    }

    function test_CreateVestingRevertsIfNotOwner() public {
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, EMPLOYEE));
        vm.prank(EMPLOYEE);
        vesting.createVesting(EMPLOYEE, TOTAL, uint64(block.timestamp));
    }

    function test_CreateVestingRevertsIfAmountIsZero() public {
        vm.expectRevert(TokenVesting.TokenVesting__InvalidAmount.selector);
        vm.prank(OWNER);
        vesting.createVesting(EMPLOYEE, 0, uint64(block.timestamp));
    }

    function test_CreateVestingRevertsIfVestingAlreadyExists() public {
        vm.startPrank(OWNER);
        vesting.createVesting(EMPLOYEE, TOTAL, uint64(block.timestamp));
        vm.expectRevert(abi.encodeWithSelector(TokenVesting.TokenVesting__VestingAlreadyExists.selector, EMPLOYEE));
        vesting.createVesting(EMPLOYEE, TOTAL, uint64(block.timestamp));
        vm.stopPrank();
    }

    function test_CreateVestingRevertsIfAmountNotMultiipleOfFour() public {
        vm.expectRevert(
            abi.encodeWithSelector(TokenVesting.TokenVesting__AmountNotMultipleOfTrancheCount.selector, TOTAL + 1)
        );
        vm.prank(OWNER);
        vesting.createVesting(EMPLOYEE, TOTAL + 1, uint64(block.timestamp));
    }

    function test_RenounceOwnershipRevets() public {
        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(TokenVesting.TokenVesting__RenounceOwnershipDisabled.selector));
        vesting.renounceOwnership();
    }

    function test_TransferOwnershipTwoSteps() public {
        vm.prank(OWNER);
        vesting.transferOwnership(NEW_OWNER);
        assertEq(vesting.owner(), OWNER);
        vm.prank(NEW_OWNER);
        vesting.acceptOwnership();
        assertEq(vesting.owner(), NEW_OWNER);
    }

    function test_ClaimWindowBoundaries() public {
        uint256 start = block.timestamp;
        vm.prank(OWNER);
        vesting.createVesting(EMPLOYEE, TOTAL, uint64(start));
        vm.warp(start + 365 days - 1);
        vesting.claimableAmount(EMPLOYEE);
        assertEq(vesting.claimableAmount(EMPLOYEE), 0);
        vm.warp(start + 365 days);
        vesting.claimableAmount(EMPLOYEE);
        assertEq(vesting.claimableAmount(EMPLOYEE), TOTAL / 4);
        vm.warp(start + 365 days + 120 days - 1);
        assertEq(vesting.claimableAmount(EMPLOYEE), TOTAL / 4);
        vm.warp(start + 365 days + 120 days);
        assertEq(vesting.claimableAmount(EMPLOYEE), 0);
    }

    function testFuzz_FullScheduleWithdrawsExactTotal(uint256 amount) public {
        amount = bound(amount, 1, 1_000_000) * 4;
        uint256 start = block.timestamp;

        token.mint(OWNER, amount);
        vm.prank(OWNER);
        token.approve(address(vesting), amount);
        vm.prank(OWNER);
        vesting.createVesting(EMPLOYEE, amount, uint64(start));
        for (uint256 i = 1; i <= 4; i++) {
            vm.warp(start + i * 365 days);
            vm.startPrank(EMPLOYEE);
            vesting.claim();
            vesting.withdraw();
            vm.stopPrank();
        }
        assertEq(token.balanceOf(address(EMPLOYEE)), amount);
    }
}

