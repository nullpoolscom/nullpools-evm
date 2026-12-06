// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {NullpoolsFeeDistributor} from "../src/NullpoolsFeeDistributor.sol";
import {NullpoolsUpgradeable} from "../src/NullpoolsUpgradeable.sol";
import {UpgradeableTestDeploy} from "./UpgradeableTestDeploy.sol";

contract MockFeeToken {
    mapping(address account => uint256 balance) public balanceOf;

    function mint(address recipient, uint256 amount) external {
        balanceOf[recipient] += amount;
    }

    function transfer(address recipient, uint256 amount) external returns (bool) {
        require(balanceOf[msg.sender] >= amount, "balance");
        balanceOf[msg.sender] -= amount;
        balanceOf[recipient] += amount;
        return true;
    }
}

contract NullpoolsFeeDistributorTest is Test {
    address private constant POOL_MANAGER = address(0xBEEF);
    address private constant TREASURY = address(0xCAFE);
    address private constant CREATOR = address(0xABCD);
    bytes32 private constant POOL_A = keccak256("pool-a");
    bytes32 private constant POOL_B = keccak256("pool-b");

    NullpoolsFeeDistributor private distributor;
    MockFeeToken private token;

    function setUp() public {
        distributor = UpgradeableTestDeploy.feeDistributor(
            address(this), address(this), POOL_MANAGER, TREASURY
        );
        distributor.configureHook(address(this));
        token = new MockFeeToken();
    }

    function testAccountsAndPaysCreatorAndTreasurySharesFromSingleFee() public {
        token.mint(address(distributor), 6_000);
        distributor.accountFee(POOL_A, address(token), CREATOR, 4_000, 2_000);

        assertEq(distributor.creatorAccrued(POOL_A, address(token), CREATOR), 4_000);
        assertEq(distributor.treasuryAccrued(address(token)), 2_000);
        assertEq(distributor.totalLiability(address(token)), 6_000);

        vm.prank(CREATOR);
        distributor.claimCreator(POOL_A, address(token), CREATOR);
        vm.prank(TREASURY);
        distributor.claimTreasury(address(token), TREASURY);

        assertEq(token.balanceOf(CREATOR), 4_000);
        assertEq(token.balanceOf(TREASURY), 2_000);
        assertEq(distributor.totalLiability(address(token)), 0);
    }

    function testRejectsEmptyFeeAllocation() public {
        vm.expectRevert(NullpoolsFeeDistributor.InvalidFeeAmount.selector);
        distributor.accountFee(POOL_A, address(token), CREATOR, 0, 0);
    }

    function testRejectsUnbackedFeeCredits() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                NullpoolsFeeDistributor.InsufficientBacking.selector,
                address(token),
                uint256(0),
                uint256(0),
                uint256(1)
            )
        );
        distributor.accountFee(POOL_A, address(token), CREATOR, 1, 0);
    }

    function testOnlyAuthorizedHookCanAccountFees() public {
        token.mint(address(distributor), 600);
        vm.prank(address(0xBAD));
        vm.expectRevert(NullpoolsFeeDistributor.OnlyHook.selector);
        distributor.accountFee(POOL_A, address(token), CREATOR, 400, 200);
    }

    function testOnlyTreasuryCanWithdrawTreasuryFees() public {
        token.mint(address(distributor), 600);
        distributor.accountFee(POOL_A, address(token), CREATOR, 400, 200);

        vm.prank(address(0xBAD));
        vm.expectRevert(NullpoolsFeeDistributor.OnlyTreasury.selector);
        distributor.claimTreasury(address(token), address(0xBAD));
    }

    function testCreatorCannotClaimAnotherCreatorsBalance() public {
        token.mint(address(distributor), 600);
        distributor.accountFee(POOL_A, address(token), CREATOR, 400, 200);

        vm.prank(address(0xBAD));
        vm.expectRevert(NullpoolsFeeDistributor.NothingToClaim.selector);
        distributor.claimCreator(POOL_A, address(token), address(0xBAD));
    }

    function testCreatorBalancesAreIsolatedPerPoolAndToken() public {
        token.mint(address(distributor), 1_200);
        distributor.accountFee(POOL_A, address(token), CREATOR, 400, 200);
        distributor.accountFee(POOL_B, address(token), CREATOR, 400, 200);

        assertEq(distributor.creatorAccrued(POOL_A, address(token), CREATOR), 400);
        assertEq(distributor.creatorAccrued(POOL_B, address(token), CREATOR), 400);
        assertEq(distributor.treasuryAccrued(address(token)), 400);

        vm.prank(CREATOR);
        distributor.claimCreator(POOL_A, address(token), CREATOR);

        assertEq(distributor.creatorAccrued(POOL_A, address(token), CREATOR), 0);
        assertEq(distributor.creatorAccrued(POOL_B, address(token), CREATOR), 400);
        assertEq(token.balanceOf(CREATOR), 400);
    }

    function testEmergencySweepOnlyRecoversSurplusAboveCreatorAndTreasuryLiabilities() public {
        token.mint(address(distributor), 6_000);
        distributor.accountFee(POOL_A, address(token), CREATOR, 4_000, 2_000);
        distributor.pauseEmergency();

        vm.expectRevert(
            abi.encodeWithSelector(
                NullpoolsUpgradeable.InsufficientEmergencySurplus.selector,
                address(token),
                1,
                0
            )
        );
        distributor.emergencyWithdrawERC20(address(token), address(0xD00D), 1);

        token.mint(address(distributor), 500);
        assertEq(distributor.availableEmergencyERC20(address(token)), 500);
        assertEq(
            distributor.emergencyWithdrawERC20Balance(address(token), address(0xD00D)),
            500
        );
        assertEq(token.balanceOf(address(distributor)), 6_000);
        assertEq(distributor.totalLiability(address(token)), 6_000);
        assertEq(distributor.creatorAccrued(POOL_A, address(token), CREATOR), 4_000);
        assertEq(distributor.treasuryAccrued(address(token)), 2_000);
    }

    function testEmergencyNativeSweepPreservesCreatorAndTreasuryLiabilities() public {
        vm.deal(address(distributor), 1 ether);
        distributor.accountFee(POOL_A, address(0), CREATOR, 0.4 ether, 0.6 ether);
        distributor.pauseEmergency();

        vm.expectRevert(
            abi.encodeWithSelector(
                NullpoolsUpgradeable.InsufficientEmergencySurplus.selector,
                address(0),
                1 ether,
                0
            )
        );
        distributor.emergencyWithdrawNative(payable(address(0xD00D)), 1 ether);

        vm.deal(address(distributor), 1.25 ether);
        assertEq(distributor.availableEmergencyNative(), 0.25 ether);
        distributor.emergencyWithdrawNative(payable(address(0xD00D)), 0.25 ether);

        assertEq(address(distributor).balance, 1 ether);
        assertEq(distributor.totalLiability(address(0)), 1 ether);
        assertEq(distributor.creatorAccrued(POOL_A, address(0), CREATOR), 0.4 ether);
        assertEq(distributor.treasuryAccrued(address(0)), 0.6 ether);
    }

    function testRejectsNativeCurrencySentFromUnexpectedAddress() public {
        vm.deal(address(0xBAD), 1 ether);
        vm.prank(address(0xBAD));
        (bool success,) = address(distributor).call{value: 1 ether}("");
        assertFalse(success);
    }
}
