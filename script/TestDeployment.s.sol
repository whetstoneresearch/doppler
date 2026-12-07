// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import { DeploymentDynamicTest } from "test/fork/DeploymentDynamic.t.sol";
import { DeploymentMulticurveTest } from "test/fork/DeploymentMulticurve.t.sol";
import { DeploymentStaticTest } from "test/fork/DeploymentStatic.t.sol";
import { BroadcastForbidden, DeploymentAddresses, DeploymentTestBase } from "test/fork/DeploymentTestBase.sol";

/// @notice Runs enabled deployment scenarios without recording transactions.
/// @dev Aggregate deployment scripts invoke this only after their final broadcast section has stopped.
abstract contract TestDeployment is DeploymentTestBase {
    function _testDeployment(DeploymentAddresses memory deployments, LaunchTypes memory launches) internal {
        _assertSimulation();
        require(deployments.deployer != address(0) && deployments.treasury != address(0), "zero deployment beneficiary");
        require(deployments.deployer != deployments.treasury, "deployment beneficiaries must differ");

        if (launches.multicurveLaunches) {
            uint256 snapshot = vm.snapshotState();
            DeploymentMulticurveTest(vm.deployCode("test/fork/DeploymentMulticurve.t.sol:DeploymentMulticurveTest"))
                .runScenario(deployments);
            require(vm.revertToStateAndDelete(snapshot), "multicurve snapshot restore failed");
        }

        if (launches.dynamicLaunches) {
            uint256 snapshot = vm.snapshotState();
            DeploymentDynamicTest(payable(vm.deployCode("test/fork/DeploymentDynamic.t.sol:DeploymentDynamicTest")))
                .runScenario(deployments);
            require(vm.revertToStateAndDelete(snapshot), "dynamic snapshot restore failed");
        }

        if (launches.staticLaunches) {
            uint256 snapshot = vm.snapshotState();
            DeploymentStaticTest(vm.deployCode("test/fork/DeploymentStatic.t.sol:DeploymentStaticTest"))
                .runScenario(deployments);
            require(vm.revertToStateAndDelete(snapshot), "static snapshot restore failed");
        }
    }
}

/// @notice Tests TOML deployments on the CLI-selected fork; --broadcast is always forbidden.
contract TestDeploymentScript is TestDeployment {
    function run() external {
        if (_shouldWriteConfig()) revert BroadcastForbidden();
        _assertSimulation();
        _loadConfig(DEPLOYMENTS_CONFIG_PATH, false);
        LaunchTypes memory launches = _launchTypes();
        _testDeployment(_loadDeploymentAddresses(launches), launches);
    }
}
