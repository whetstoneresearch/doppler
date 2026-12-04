// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import { VmSafe } from "forge-std/Vm.sol";
import { DeployBase } from "script/DeployBase.s.sol";
import { Airlock, ModuleState } from "src/Airlock.sol";

struct DeploymentAddresses {
    address airlock;
    address bundler;
    address tokenFactory;
    address noOpGovernanceFactory;
    address governanceFactory;
    address launchpadGovernanceFactory;
    address dopplerHookInitializer;
    address rehypeDopplerHookInitializer;
    address uniswapV4Initializer;
    address lockableUniswapV3Initializer;
    address noOpMigrator;
    address dopplerHookMigrator;
    address uniswapV2MigratorSplit;
    address streamableFeesLockerV2;
    address poolManager;
    address deployer;
    address treasury;
}

/// @notice Thrown before simulation-only actions when transaction recording is active.
error BroadcastForbidden();

/// @notice Shared read-only deployment lookup and simulation guards for fork scenarios.
abstract contract DeploymentTestBase is DeployBase {
    address internal constant DEFAULT_TREASURY = address(0xBEEF);

    struct LaunchTypes {
        bool staticLaunches;
        bool dynamicLaunches;
        bool multicurveLaunches;
    }

    /// @dev Unqualified forge tests default to Base; an explicit CLI fork is retained.
    function _loadForkLaunchTypes() internal returns (LaunchTypes memory) {
        _assertSimulation();
        try vm.activeFork() returns (uint256) { }
        catch {
            vm.createSelectFork("base");
        }
        _loadConfig(DEPLOYMENTS_CONFIG_PATH, false);
        return _launchTypes();
    }

    /// @notice Returns the launch types enabled for the current chain.
    function _launchTypes() internal view returns (LaunchTypes memory) {
        return LaunchTypes({
            staticLaunches: config.get(block.chainid, "deploy_static_launches").toBool(),
            dynamicLaunches: config.get(block.chainid, "deploy_dynamic_launches").toBool(),
            multicurveLaunches: config.get(block.chainid, "deploy_multicurve_launches").toBool()
        });
    }

    /// @dev Standalone tests load config with writeToFile disabled; aggregate scripts reuse their loaded config.
    ///      No deployment test calls a config setter; aggregate scripts retain their current fork.
    function _loadDeploymentAddresses(LaunchTypes memory launches)
        internal
        view
        returns (DeploymentAddresses memory d)
    {
        uint256 chainId = block.chainid;
        d.airlock = config.get(chainId, "airlock").toAddress();
        d.tokenFactory = config.get(chainId, "doppler_erc20_v1_factory").toAddress();
        d.noOpGovernanceFactory = config.get(chainId, "no_op_governance_factory").toAddress();
        d.governanceFactory = config.get(chainId, "governance_factory").toAddress();
        d.launchpadGovernanceFactory = config.get(chainId, "launchpad_governance_factory").toAddress();
        d.noOpMigrator = config.get(chainId, "no_op_migrator").toAddress();
        if (launches.multicurveLaunches) {
            d.bundler = config.get(chainId, "bundler").toAddress();
            d.dopplerHookInitializer = config.get(chainId, "doppler_hook_initializer").toAddress();
            d.rehypeDopplerHookInitializer = config.get(chainId, "rehype_doppler_hook_initializer").toAddress();
        }
        if (launches.dynamicLaunches) {
            d.uniswapV4Initializer = config.get(chainId, "uniswap_v4_initializer").toAddress();
        }
        if (launches.staticLaunches) {
            d.lockableUniswapV3Initializer = config.get(chainId, "lockable_uniswap_v3_initializer").toAddress();
        }
        // Static and dynamic launches share both migration destinations and the fee locker.
        if (launches.staticLaunches || launches.dynamicLaunches) {
            d.dopplerHookMigrator = config.get(chainId, "doppler_hook_migrator").toAddress();
            d.uniswapV2MigratorSplit = config.get(chainId, "uniswap_v2_migrator_split").toAddress();
            d.streamableFeesLockerV2 = config.get(chainId, "streamable_fees_locker_v2").toAddress();
        }
        if (launches.dynamicLaunches || launches.multicurveLaunches) {
            d.poolManager = config.get(chainId, "uniswap_v4_pool_manager").toAddress();
        }
        d.deployer = config.get(chainId, "deployer_owner").toAddress();
        d.treasury = vm.envOr("TEST_DEPLOYMENT_TREASURY", DEFAULT_TREASURY);
        require(d.deployer != address(0) && d.treasury != address(0), "zero deployment beneficiary");
        require(d.deployer != d.treasury, "deployment beneficiaries must differ");
    }

    /// @dev A completed broadcast section is allowed: only active caller modes can record transactions.
    function _assertSimulation() internal view {
        (VmSafe.CallerMode mode,,) = vm.readCallers();
        if (mode == VmSafe.CallerMode.Broadcast || mode == VmSafe.CallerMode.RecurrentBroadcast) {
            revert BroadcastForbidden();
        }
    }

    /// @dev Explicitly authorizes fresh modules as the real Airlock owner, in simulation only.
    function _whitelistModule(address airlock, address module, ModuleState state) internal {
        _assertSimulation();
        require(airlock.code.length != 0, "airlock is not deployed");
        require(module.code.length != 0, "module is not deployed");
        address[] memory modules = new address[](1);
        modules[0] = module;
        ModuleState[] memory states = new ModuleState[](1);
        states[0] = state;
        Airlock target = Airlock(payable(airlock));
        vm.prank(target.owner());
        target.setModuleState(modules, states);
        require(target.getModuleState(module) == state, "module whitelist mismatch");
    }
}
