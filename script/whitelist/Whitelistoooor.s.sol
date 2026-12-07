// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import { DeployBase } from "script/DeployBase.s.sol";
import { AirlockMultisigTestnet } from "script/utils/AirlockMultisigTestnet.sol";
import { ChainIds } from "script/utils/ChainIds.sol";
import { ModuleState } from "src/Airlock.sol";
import { ON_INITIALIZATION_FLAG, ON_SWAP_FLAG } from "src/base/BaseDopplerHookInitializer.sol";

contract WhitelistoooorScript is DeployBase {
    function setUp() public {
        _loadConfigAndSelectFork(ChainIds.BASE_SEPOLIA, true);
    }

    function run() public {
        address airlock = config.get("airlock").toAddress();
        AirlockMultisigTestnet airlockMultisig = AirlockMultisigTestnet(config.get("airlock_multisig").toAddress());

        uint256 moduleCount = _moduleCount();
        address[] memory modules = new address[](moduleCount);
        ModuleState[] memory states = new ModuleState[](moduleCount);

        uint256 index;
        index = _appendModule(modules, states, index, "doppler_erc20_v1_factory", ModuleState.TokenFactory);
        index = _appendModule(modules, states, index, "dn404_factory", ModuleState.TokenFactory);
        index = _appendModule(modules, states, index, "no_op_governance_factory", ModuleState.GovernanceFactory);
        index = _appendModule(modules, states, index, "governance_factory", ModuleState.GovernanceFactory);
        index = _appendModule(modules, states, index, "launchpad_governance_factory", ModuleState.GovernanceFactory);
        index = _appendModule(modules, states, index, "doppler_hook_initializer", ModuleState.PoolInitializer);
        index = _appendModule(modules, states, index, "uniswap_v4_initializer", ModuleState.PoolInitializer);
        index = _appendModule(modules, states, index, "lockable_uniswap_v3_initializer", ModuleState.PoolInitializer);
        index = _appendModule(modules, states, index, "no_op_migrator", ModuleState.LiquidityMigrator);
        index = _appendModule(modules, states, index, "uniswap_v2_migrator_split", ModuleState.LiquidityMigrator);
        index = _appendModule(modules, states, index, "doppler_hook_migrator", ModuleState.LiquidityMigrator);
        require(index == moduleCount, "Module count mismatch");

        vm.startBroadcast();
        airlockMultisig.setModuleState(payable(airlock), modules, states);
        airlockMultisig.setDopplerHookState(
            payable(config.get("doppler_hook_initializer").toAddress()),
            config.get("rehype_doppler_hook_initializer").toAddress(),
            ON_INITIALIZATION_FLAG | ON_SWAP_FLAG
        );
        airlockMultisig.approveMigrator(
            payable(config.get("streamable_fees_locker_v2").toAddress()),
            config.get("doppler_hook_migrator").toAddress()
        );
        vm.stopBroadcast();
    }

    function _moduleCount() internal view returns (uint256 count) {
        count += _moduleExists("doppler_erc20_v1_factory");
        count += _moduleExists("dn404_factory");
        count += _moduleExists("no_op_governance_factory");
        count += _moduleExists("governance_factory");
        count += _moduleExists("launchpad_governance_factory");
        count += _moduleExists("doppler_hook_initializer");
        count += _moduleExists("uniswap_v4_initializer");
        count += _moduleExists("lockable_uniswap_v3_initializer");
        count += _moduleExists("no_op_migrator");
        count += _moduleExists("uniswap_v2_migrator_split");
        count += _moduleExists("doppler_hook_migrator");
    }

    function _moduleExists(string memory key) internal view returns (uint256) {
        return config.exists(key) ? 1 : 0;
    }

    function _appendModule(
        address[] memory modules,
        ModuleState[] memory states,
        uint256 index,
        string memory key,
        ModuleState state
    ) internal view returns (uint256) {
        if (!config.exists(key)) return index;

        modules[index] = config.get(key).toAddress();
        states[index] = state;
        return index + 1;
    }
}
