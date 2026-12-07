// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import { TestDeployment } from "script/TestDeployment.s.sol";
import { DeployAirlock } from "script/deploy/DeployAirlock.s.sol";
import { DeployAirlockMultisigTestnet } from "script/deploy/DeployAirlockMultisigTestnet.s.sol";
import { DeployBundler } from "script/deploy/DeployBundler.s.sol";
import { DeployDN404Factory } from "script/deploy/DeployDN404Factory.s.sol";
import { DeployDopplerERC20V1Factory } from "script/deploy/DeployDopplerERC20V1Factory.s.sol";
import { DeployDopplerHookInitializer } from "script/deploy/DeployDopplerHookInitializer.s.sol";
import { DeployDopplerHookMigrator } from "script/deploy/DeployDopplerHookMigrator.s.sol";
import { DeployDopplerLensQuoter } from "script/deploy/DeployDopplerLensQuoter.s.sol";
import { DeployGovernanceFactory } from "script/deploy/DeployGovernanceFactory.s.sol";
import { DeployLaunchpadGovernanceFactory } from "script/deploy/DeployLaunchpadGovernanceFactory.s.sol";
import { DeployLockableUniswapV3Initializer } from "script/deploy/DeployLockableUniswapV3Initializer.s.sol";
import { DeployNoOpGovernanceFactory } from "script/deploy/DeployNoOpGovernanceFactory.s.sol";
import { DeployNoOpMigrator } from "script/deploy/DeployNoOpMigrator.s.sol";
import { DeployRehypeDopplerHookInitializer } from "script/deploy/DeployRehypeDopplerHookInitializer.s.sol";
import { DeployStreamableFeesLockerV2 } from "script/deploy/DeployStreamableFeesLockerV2.s.sol";
import { DeployUniV2MigratorSplit } from "script/deploy/DeployUniV2MigratorSplit.s.sol";
import { DeployUniswapV4Initializer } from "script/deploy/DeployUniswapV4Initializer.s.sol";
import { AllMainnetsScript } from "script/utils/AllMainnetsScript.sol";
import { ChainIds } from "script/utils/ChainIds.sol";
import { DeploymentAddresses } from "test/fork/DeploymentTestBase.sol";

contract DeployDopplerScript is
    DeployAirlock,
    DeployAirlockMultisigTestnet,
    DeployBundler,
    DeployStreamableFeesLockerV2,
    DeployDopplerERC20V1Factory,
    DeployDN404Factory,
    DeployNoOpGovernanceFactory,
    DeployGovernanceFactory,
    DeployLaunchpadGovernanceFactory,
    DeployLockableUniswapV3Initializer,
    DeployUniswapV4Initializer,
    DeployDopplerHookInitializer,
    DeployRehypeDopplerHookInitializer,
    DeployNoOpMigrator,
    DeployUniV2MigratorSplit,
    DeployDopplerHookMigrator,
    DeployDopplerLensQuoter,
    TestDeployment
{
    bool internal isTestnet;

    function setUp() public virtual {
        _loadConfigForCurrentChain();
        isTestnet = _isConfiguredTestnet(block.chainid);
    }

    function run() public {
        LaunchTypes memory launches = _launchTypes();
        DeployContext memory context = _deployContext();
        DeploymentAddresses memory deployed;
        address airlockMultisig;

        if (isTestnet) {
            airlockMultisig = _deployAirlockMultisigTestnet(context);
        } else {
            airlockMultisig = context.config.get(context.chainId, "airlock_multisig").toAddress();
        }

        deployed.airlock = _deployAirlock(context, airlockMultisig);

        deployed.tokenFactory = _deployDopplerERC20V1Factory(context, deployed.airlock);
        _deployDN404Factory(context, deployed.airlock);

        deployed.noOpGovernanceFactory = _deployNoOpGovernanceFactory(context);
        deployed.governanceFactory = _deployGovernanceFactory(context, deployed.airlock);
        deployed.launchpadGovernanceFactory = _deployLaunchpadGovernanceFactory(context);

        deployed.noOpMigrator = _deployNoOpMigrator(context, deployed.airlock);

        // Static and dynamic launches share the same migration contracts.
        if (launches.staticLaunches || launches.dynamicLaunches) {
            deployed.streamableFeesLockerV2 = _deployStreamableFeesLockerV2(context, airlockMultisig);
            deployed.uniswapV2MigratorSplit = _deployUniV2MigratorSplit(context, deployed.airlock);
            deployed.dopplerHookMigrator =
                _deployDopplerHookMigrator(context, deployed.airlock, deployed.streamableFeesLockerV2);
        }
        if (launches.staticLaunches) {
            deployed.lockableUniswapV3Initializer = _deployLockableUniswapV3Initializer(context, deployed.airlock);
        }
        if (launches.dynamicLaunches) {
            deployed.uniswapV4Initializer = _deployUniswapV4Initializer(context, deployed.airlock);
        }
        if (launches.multicurveLaunches) {
            deployed.dopplerHookInitializer = _deployDopplerHookInitializer(context, deployed.airlock);
            deployed.bundler = _deployBundler(context, deployed.airlock);
            deployed.rehypeDopplerHookInitializer =
                _deployRehypeDopplerHookInitializer(context, deployed.dopplerHookInitializer, deployed.bundler);
        }

        // Only V4 launch types need the shared quote helper.
        if (launches.dynamicLaunches || launches.multicurveLaunches) {
            _deployDopplerLensQuoter(context);
            deployed.poolManager = context.config.get(context.chainId, "uniswap_v4_pool_manager").toAddress();
        }
        deployed.deployer = context.config.get(context.chainId, "deployer_owner").toAddress();
        deployed.treasury = vm.envOr("TEST_DEPLOYMENT_TREASURY", DEFAULT_TREASURY);
        _testDeployment(deployed, launches);
    }

    function _setUpChain(uint256 chainId, bool _isTestnet) internal {
        _loadConfigAndSelectFork(chainId, _isTestnet);
        isTestnet = _isTestnet;
    }
}

contract DeployDopplerScriptEthereum is DeployDopplerScript {
    function setUp() public override {
        _setUpChain(ChainIds.ETH_MAINNET, false);
    }
}

contract DeployDopplerScriptBsc is DeployDopplerScript {
    function setUp() public override {
        _setUpChain(ChainIds.BSC_MAINNET, false);
    }
}

contract DeployDopplerScriptMonad is DeployDopplerScript {
    function setUp() public override {
        _setUpChain(ChainIds.MONAD_MAINNET, false);
    }
}

contract DeployDopplerScriptRobinhood is DeployDopplerScript {
    function setUp() public override {
        _setUpChain(ChainIds.ROBINHOOD_MAINNET, false);
    }
}

contract DeployDopplerScriptArc is DeployDopplerScript {
    function setUp() public override {
        _setUpChain(ChainIds.ARC_MAINNET, false);
    }
}

contract DeployDopplerScriptBase is DeployDopplerScript {
    function setUp() public override {
        _setUpChain(ChainIds.BASE_MAINNET, false);
    }
}

contract DeployDopplerScriptArbitrum is DeployDopplerScript {
    function setUp() public override {
        _setUpChain(ChainIds.ARBITRUM_MAINNET, false);
    }
}

contract DeployDopplerScriptBaseSepolia is DeployDopplerScript {
    function setUp() public override {
        _setUpChain(ChainIds.BASE_SEPOLIA, true);
    }
}

contract DeployDopplerScriptAllMainnets is AllMainnetsScript {
    function run() public {
        _runAllMainnets("script/DeployDoppler.s.sol:DeployDopplerScript");
    }
}
