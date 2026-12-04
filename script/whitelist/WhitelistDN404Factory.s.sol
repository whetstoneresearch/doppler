// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import { DeployBase } from "script/DeployBase.s.sol";
import { AirlockMultisigTestnet } from "script/utils/AirlockMultisigTestnet.sol";
import { ChainIds, checkChainId } from "script/utils/ChainIds.sol";
import { Airlock, ModuleState } from "src/Airlock.sol";

contract WhitelistDN404FactoryBaseSepoliaScript is DeployBase {
    function run() public {
        checkChainId(ChainIds.BASE_SEPOLIA);
        _loadConfig("./deployments.config.toml", true);

        address airlock = config.get("airlock").toAddress();
        address airlockMultisig = config.get("airlock_multisig").toAddress();
        address dn404Factory = config.get("dn404_factory").toAddress();

        vm.startBroadcast();
        AirlockMultisigTestnet(airlockMultisig).setModuleState(payable(airlock), dn404Factory, ModuleState.TokenFactory);
        vm.stopBroadcast();

        require(
            Airlock(payable(airlock)).getModuleState(dn404Factory) == ModuleState.TokenFactory,
            "DN404Factory not whitelisted"
        );
    }
}
