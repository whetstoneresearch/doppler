// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import { console } from "forge-std/console.sol";
import { DeployBase } from "script/DeployBase.s.sol";
import { AllMainnetsScript } from "script/utils/AllMainnetsScript.sol";
import { ChainIds } from "script/utils/ChainIds.sol";
import { UniswapV2MigratorSplit } from "src/migrators/UniswapV2MigratorSplit.sol";

abstract contract DeployUniV2MigratorSplit is DeployBase {
    function _deployUniV2MigratorSplit(DeployContext memory context) internal returns (address migrator) {
        address airlock = context.config.get(context.chainId, "airlock").toAddress();
        return _deployUniV2MigratorSplit(context, airlock);
    }

    function _deployUniV2MigratorSplit(
        DeployContext memory context,
        address airlock
    ) internal returns (address migrator) {
        address uniswapV2Factory = context.config.get(context.chainId, "uniswap_v2_factory").toAddress();
        address weth = context.config.get(context.chainId, "weth").toAddress();
        bytes memory initCode = abi.encodePacked(
            vm.getCode("src/migrators/UniswapV2MigratorSplit.sol:UniswapV2MigratorSplit"),
            abi.encode(airlock, uniswapV2Factory, weth)
        );

        bool alreadyDeployed;
        (migrator, alreadyDeployed) = _deployOrUseExistingVersionedCreate3(
            context,
            bytes32(0),
            address(0),
            type(UniswapV2MigratorSplit).name,
            UNISWAP_V2_MIGRATOR_SPLIT_VERSION,
            initCode
        );

        address locker = _verifyUniV2MigratorSplitDeployment(migrator, airlock, uniswapV2Factory, weth);
        _setConfigAddress(context, "uniswap_v2_migrator_split", migrator);
        _setConfigAddress(context, "uniswap_v2_locker", locker);

        if (alreadyDeployed) {
            console.log("UniswapV2MigratorSplit already deployed to:", migrator);
        } else {
            console.log("UniswapV2MigratorSplit deployed to:", migrator);
        }
        console.log("UniswapV2Locker deployed to:", locker);
    }

    function _verifyUniV2MigratorSplitDeployment(
        address addr,
        address airlock,
        address uniswapV2Factory,
        address weth
    ) internal view returns (address locker) {
        UniswapV2MigratorSplit migrator = UniswapV2MigratorSplit(payable(addr));
        require(address(migrator.airlock()) == airlock, "UniswapV2MigratorSplit airlock mismatch");
        require(address(migrator.factory()) == uniswapV2Factory, "UniswapV2MigratorSplit factory mismatch");
        require(address(migrator.weth()) == weth, "UniswapV2MigratorSplit weth mismatch");

        locker = address(migrator.locker());
        require(locker != address(0) && locker.code.length != 0, "UniswapV2Locker missing");
    }
}

contract DeployUniV2MigratorSplitScript is DeployUniV2MigratorSplit {
    function setUp() public virtual {
        _loadConfigForCurrentChain();
    }

    function run() public virtual {
        deploy();
    }

    function deploy() public returns (address migrator) {
        return _deployUniV2MigratorSplit(_deployContext());
    }
}

contract DeployUniV2MigratorSplitScriptEthereum is DeployUniV2MigratorSplitScript {
    function setUp() public override {
        _loadConfigAndSelectFork(ChainIds.ETH_MAINNET, false);
    }
}

contract DeployUniV2MigratorSplitScriptBsc is DeployUniV2MigratorSplitScript {
    function setUp() public override {
        _loadConfigAndSelectFork(ChainIds.BSC_MAINNET, false);
    }
}

contract DeployUniV2MigratorSplitScriptMonad is DeployUniV2MigratorSplitScript {
    function setUp() public override {
        _loadConfigAndSelectFork(ChainIds.MONAD_MAINNET, false);
    }
}

contract DeployUniV2MigratorSplitScriptRobinhood is DeployUniV2MigratorSplitScript {
    function setUp() public override {
        _loadConfigAndSelectFork(ChainIds.ROBINHOOD_MAINNET, false);
    }
}

contract DeployUniV2MigratorSplitScriptArc is DeployUniV2MigratorSplitScript {
    function setUp() public override {
        _loadConfigAndSelectFork(ChainIds.ARC_MAINNET, false);
    }
}

contract DeployUniV2MigratorSplitScriptBase is DeployUniV2MigratorSplitScript {
    function setUp() public override {
        _loadConfigAndSelectFork(ChainIds.BASE_MAINNET, false);
    }
}

contract DeployUniV2MigratorSplitScriptArbitrum is DeployUniV2MigratorSplitScript {
    function setUp() public override {
        _loadConfigAndSelectFork(ChainIds.ARBITRUM_MAINNET, false);
    }
}

contract DeployUniV2MigratorSplitScriptBaseSepolia is DeployUniV2MigratorSplitScript {
    function setUp() public override {
        _loadConfigAndSelectFork(ChainIds.BASE_SEPOLIA, true);
    }
}

contract DeployUniV2MigratorSplitScriptAllMainnets is AllMainnetsScript {
    function run() public {
        _runAllMainnets("script/deploy/DeployUniV2MigratorSplit.s.sol:DeployUniV2MigratorSplitScript");
    }
}
