// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "../lib/v4-core/lib/openzeppelin-contracts/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {NullpoolsUpgradeable} from "../src/NullpoolsUpgradeable.sol";

contract UpgradeableHarnessV1 is NullpoolsUpgradeable {
    uint256 public value;
    uint256 public protectedNative;

    function initialize(address admin, uint256 initialValue) external initializer {
        __NullpoolsUpgradeable_init(admin);
        value = initialValue;
    }

    function setValue(uint256 nextValue) external whenNotEmergencyPaused {
        value = nextValue;
    }

    function setProtectedNative(uint256 amount) external {
        protectedNative = amount;
    }

    function _protectedNativeBalance() internal view override returns (uint256) {
        return protectedNative;
    }

    function version() external pure virtual returns (uint256) {
        return 1;
    }

    receive() external payable {}
}

contract UpgradeableHarnessV2 is UpgradeableHarnessV1 {
    function version() external pure override returns (uint256) {
        return 2;
    }
}

contract NullpoolsUpgradeableTest is Test {
    address private constant ADMIN = address(0xA11CE);
    address private constant RECIPIENT = address(0xBEEF);

    function _deploy() private returns (UpgradeableHarnessV1 harness) {
        UpgradeableHarnessV1 implementation = new UpgradeableHarnessV1();
        harness = UpgradeableHarnessV1(
            payable(
            address(
                new ERC1967Proxy(
                    address(implementation),
                    abi.encodeCall(UpgradeableHarnessV1.initialize, (ADMIN, 42))
                )
            )
            )
        );
    }

    function testUupsUpgradePreservesProxyStorage() public {
        UpgradeableHarnessV1 harness = _deploy();
        UpgradeableHarnessV2 nextImplementation = new UpgradeableHarnessV2();

        vm.prank(ADMIN);
        harness.upgradeToAndCall(address(nextImplementation), "");

        assertEq(harness.value(), 42);
        assertEq(harness.version(), 2);
    }

    function testEmergencyRecoveryCannotConsumeProtectedNativeBalance() public {
        UpgradeableHarnessV1 harness = _deploy();
        vm.deal(address(harness), 3 ether);
        harness.setProtectedNative(1 ether);

        vm.prank(ADMIN);
        harness.pauseEmergency();

        vm.prank(ADMIN);
        vm.expectRevert(NullpoolsUpgradeable.EmergencyPauseRequired.selector);
        harness.setValue(7);

        vm.prank(ADMIN);
        vm.expectRevert(
            abi.encodeWithSelector(
                NullpoolsUpgradeable.InsufficientEmergencySurplus.selector,
                address(0),
                3 ether,
                2 ether
            )
        );
        harness.emergencyWithdrawNative(payable(RECIPIENT), 3 ether);

        vm.prank(ADMIN);
        harness.emergencyWithdrawNative(payable(RECIPIENT), 2 ether);

        assertEq(RECIPIENT.balance, 2 ether);
        assertEq(address(harness).balance, 1 ether);
    }

    function testOnlyUpgradeAdminCanPauseOrUpgrade() public {
        UpgradeableHarnessV1 harness = _deploy();
        UpgradeableHarnessV2 nextImplementation = new UpgradeableHarnessV2();

        vm.prank(address(0xBAD));
        vm.expectRevert(NullpoolsUpgradeable.OnlyUpgradeAdmin.selector);
        harness.pauseEmergency();

        vm.prank(address(0xBAD));
        vm.expectRevert(NullpoolsUpgradeable.OnlyUpgradeAdmin.selector);
        harness.upgradeToAndCall(address(nextImplementation), "");
    }
}
