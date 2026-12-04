// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import { TestDeployment } from "script/TestDeployment.s.sol";
import { Airlock, ModuleState } from "src/Airlock.sol";
import { StreamableFeesLockerV2 } from "src/lockers/StreamableFeesLockerV2.sol";
import { BroadcastForbidden, DeploymentAddresses } from "test/fork/DeploymentTestBase.sol";

contract DeploymentSafetyTest is TestDeployment {
    function test_RejectsSingleBroadcast() public {
        vm.expectRevert(BroadcastForbidden.selector);
        this.assertActiveBroadcastRejected(false);
        vm.stopBroadcast();
    }

    function test_RejectsRecurrentBroadcast() public {
        vm.expectRevert(BroadcastForbidden.selector);
        this.assertActiveBroadcastRejected(true);
        vm.stopBroadcast();
    }

    /// @dev The external call enters before recording starts. Between starting broadcast and reverting,
    ///      the only external call is vm.readCallers, a cheatcode: no transaction can be recorded.
    function assertActiveBroadcastRejected(bool recurrent) external {
        if (recurrent) {
            vm.startBroadcast();
        } else {
            vm.broadcast();
        }
        _assertSimulation();
    }

    function test_AllowsStoppedBroadcast() public {
        vm.startBroadcast();
        vm.stopBroadcast();
        _assertSimulation();
    }

    /// @notice Run with the same --fork-url as the individual deployment scenarios.
    function test_DispatcherRestoresForkState() public {
        LaunchTypes memory launches = _loadForkLaunchTypes();
        DeploymentAddresses memory d = _loadDeploymentAddresses(launches);
        StreamableFeesLockerV2 locker = StreamableFeesLockerV2(payable(d.streamableFeesLockerV2));
        if (launches.staticLaunches || launches.dynamicLaunches) {
            // Revoke approval so restoration must undo the scenarios' authorization.
            vm.prank(locker.owner());
            locker.revokeMigrator(d.dopplerHookMigrator);
            require(!locker.approvedMigrators(d.dopplerHookMigrator), "migrator approval not revoked");
        }

        // Capture the fork state before running the enabled launch scenarios.
        uint256 timestamp = block.timestamp;
        uint256 deployerBalance = d.deployer.balance;
        uint256 treasuryBalance = d.treasury.balance;
        uint256 airlockBalance = d.airlock.balance;
        uint64 deployerNonce = vm.getNonce(d.deployer);
        uint64 dispatcherNonce = vm.getNonce(address(this));
        ModuleState tokenFactoryState = Airlock(payable(d.airlock)).getModuleState(d.tokenFactory);

        _testDeployment(d, launches);

        // Verify that the dispatcher restored state and removed test approvals.
        require(block.timestamp == timestamp, "dispatcher changed fork time");
        require(d.deployer.balance == deployerBalance, "dispatcher changed deployer balance");
        require(d.treasury.balance == treasuryBalance, "dispatcher changed treasury balance");
        require(d.airlock.balance == airlockBalance, "dispatcher changed airlock balance");
        require(vm.getNonce(d.deployer) == deployerNonce, "dispatcher changed deployer nonce");
        require(vm.getNonce(address(this)) == dispatcherNonce, "dispatcher changed its nonce");
        require(
            Airlock(payable(d.airlock)).getModuleState(d.tokenFactory) == tokenFactoryState,
            "dispatcher changed module authorization"
        );
        if (launches.staticLaunches || launches.dynamicLaunches) {
            require(!locker.approvedMigrators(d.dopplerHookMigrator), "dispatcher changed migrator approval");
        }
    }
}
