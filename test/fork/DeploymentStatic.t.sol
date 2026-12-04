// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import { MockERC20 } from "@solmate/test/utils/mocks/MockERC20.sol";
import { ERC20, SafeTransferLib } from "@solmate/utils/SafeTransferLib.sol";
import { IUniswapV3Pool } from "@v3-core/interfaces/IUniswapV3Pool.sol";
import { TickMath } from "@v4-core/libraries/TickMath.sol";
import { StdAssertions } from "forge-std/StdAssertions.sol";
import { Airlock, CreateParams, ModuleState } from "src/Airlock.sol";
import {
    InitData,
    LockableUniswapV3Initializer,
    PoolAlreadyExited,
    PoolStatus
} from "src/initializers/LockableUniswapV3Initializer.sol";
import { IGovernanceFactory } from "src/interfaces/IGovernanceFactory.sol";
import { IUniswapV2Pair } from "src/interfaces/IUniswapV2Pair.sol";
import { UniswapV2MigratorSplit } from "src/migrators/UniswapV2MigratorSplit.sol";
import { DopplerERC20V1 } from "src/tokens/DopplerERC20V1.sol";
import { DopplerERC20V1Factory } from "src/tokens/DopplerERC20V1Factory.sol";
import { BeneficiaryData } from "src/types/BeneficiaryData.sol";
import { DeploymentAddresses, DeploymentTestBase } from "test/fork/DeploymentTestBase.sol";
import {
    defaultDopplerERC20V1FactoryData,
    predictDopplerERC20V1Address
} from "test/shared/DopplerERC20V1FactoryHelper.sol";

/// @notice Standalone: forge test --match-contract DeploymentStaticTest --fork-url <configured-chain-rpc>.
contract DeploymentStaticTest is DeploymentTestBase, StdAssertions {
    using SafeTransferLib for ERC20;

    uint256 internal constant SUPPLY = 1_000_000_000e18;
    address internal callbackPool;

    function test_staticPermanentDeployment() public {
        LaunchTypes memory launches = _loadForkLaunchTypes();
        vm.skip(!launches.staticLaunches);
        runScenario(_loadDeploymentAddresses(launches));
    }

    function runScenario(DeploymentAddresses memory d) public {
        _assertSimulation();
        Airlock airlock = Airlock(payable(d.airlock));
        LockableUniswapV3Initializer initializer = LockableUniswapV3Initializer(d.lockableUniswapV3Initializer);
        UniswapV2MigratorSplit migrator = UniswapV2MigratorSplit(payable(d.uniswapV2MigratorSplit));
        DopplerERC20V1Factory tokenFactory = DopplerERC20V1Factory(d.tokenFactory);

        // Explicit simulation-only whitelisting also supports modules freshly returned by DeployDoppler.
        _whitelistModule(d.airlock, d.tokenFactory, ModuleState.TokenFactory);
        _whitelistModule(d.airlock, d.noOpGovernanceFactory, ModuleState.GovernanceFactory);
        _whitelistModule(d.airlock, address(initializer), ModuleState.PoolInitializer);
        _whitelistModule(d.airlock, address(migrator), ModuleState.LiquidityMigrator);
        assertEq(address(initializer.airlock()), d.airlock, "V3 initializer Airlock mismatch");
        assertEq(address(migrator.airlock()), d.airlock, "V2 migrator Airlock mismatch");
        assertEq(address(tokenFactory.airlock()), d.airlock, "Token factory Airlock mismatch");
        require(address(initializer.factory()).code.length != 0, "Configured initializer has no V3 factory");
        require(address(migrator.factory()).code.length != 0, "Configured migrator has no V2 factory");
        MockERC20 numeraire = new MockERC20("Mock Numeraire", "NUM", 18);
        numeraire.mint(address(this), 2000e18);

        // Assign fee shares; nonempty beneficiaries make the pool permanent.
        address owner = airlock.owner();
        address beneficiary = makeAddr("static beneficiary");
        address integrator = makeAddr("static integrator");
        BeneficiaryData[] memory beneficiaries = new BeneficiaryData[](3);
        beneficiaries[0] = BeneficiaryData(owner, 0.05e18);
        beneficiaries[1] = BeneficiaryData(beneficiary, 0.85e18);
        beneficiaries[2] = BeneficiaryData(integrator, 0.1e18);
        for (uint256 i; i < beneficiaries.length; ++i) {
            for (uint256 j = i + 1; j < beneficiaries.length; ++j) {
                if (beneficiaries[j].beneficiary < beneficiaries[i].beneficiary) {
                    (beneficiaries[i], beneficiaries[j]) = (beneficiaries[j], beneficiaries[i]);
                }
            }
        }

        // Orient the curve to the token order and allocate the full supply.
        bytes32 salt = keccak256("deployment-static-permanent-v1");
        bool assetIsToken0 = predictDopplerERC20V1Address(tokenFactory, salt) < address(numeraire);
        InitData memory init = InitData({
            fee: 3000,
            tickLower: assetIsToken0 ? int24(-200_040) : int24(167_520),
            tickUpper: assetIsToken0 ? int24(-167_520) : int24(200_040),
            numPositions: 10,
            // 100% of supply is on the curve: 90% in bins, 10% in its permanently locked LP tail.
            // maxShareToBeSold=1e18 would instead mint a zero-liquidity tail, rejected by V3 mint.
            maxShareToBeSold: 0.9e18,
            beneficiaries: beneficiaries
        });
        (address asset, address pool,, address timelock, address migrationPool) = airlock.create(
            CreateParams({
                initialSupply: SUPPLY,
                numTokensToSell: SUPPLY,
                numeraire: address(numeraire),
                tokenFactory: tokenFactory,
                tokenFactoryData: defaultDopplerERC20V1FactoryData(),
                governanceFactory: IGovernanceFactory(d.noOpGovernanceFactory),
                governanceFactoryData: "",
                poolInitializer: initializer,
                poolInitializerData: abi.encode(init),
                liquidityMigrator: migrator,
                liquidityMigratorData: abi.encode(d.treasury, uint256(0.1e18)),
                integrator: integrator,
                salt: salt
            })
        );
        assertEq(
            pool,
            initializer.factory().getPool(asset, address(numeraire), init.fee),
            "Not the configured V3 factory pool"
        );
        assertEq(
            migrationPool, migrator.factory().getPair(asset, address(numeraire)), "V2 split destination not initialized"
        );
        (,,,,, uint256 allocated, PoolStatus status) = initializer.getState(pool);
        assertEq(allocated, ERC20(asset).totalSupply(), "Not all supply allocated to the curve");
        assertEq(uint256(status), uint256(PoolStatus.Locked), "Liquidity is not permanently locked");
        // V3 integer-liquidity rounding leaves at most 1e6 token wei (1e-12 tokens) across 11 positions.
        // No treasury/vesting allocation is hidden in this tolerance: all dust is accounted at the timelock.
        uint256 dust = SUPPLY - ERC20(asset).balanceOf(pool);
        assertLe(dust, 1e6, "Too much supply outside the curve");
        assertEq(ERC20(asset).balanceOf(timelock), dust, "Unaccounted supply outside curve");
        assertEq(ERC20(asset).balanceOf(d.airlock), 0, "Airlock retained launch tokens");
        assertEq(ERC20(asset).balanceOf(address(initializer)), 0, "Initializer retained launch tokens");

        // Generate fees in both currencies without unlocking liquidity.
        uint256 protocolBefore = airlock.getProtocolFees(address(numeraire));
        uint256 integratorBefore = airlock.getIntegratorFees(integrator, address(numeraire));
        uint256 bought = _trade(pool, address(numeraire), 1e18);
        _trade(pool, asset, bought / 2);
        _collectAndAssert(initializer, pool, beneficiaries);
        _assertCannotMigrate(airlock, initializer, asset, pool, migrationPool);

        // Neither time nor reaching the ordinary migration threshold can bypass the permanent lock.
        vm.warp(block.timestamp + 100 * 365 days);
        _trade(pool, address(numeraire), 1000e18);
        (, int24 tick,,,,,) = IUniswapV3Pool(pool).slot0();
        if (assetIsToken0) assertGe(int256(tick), int256(init.tickUpper), "Did not cross far tick");
        else assertLe(int256(tick), int256(init.tickLower), "Did not cross far tick");
        _assertCannotMigrate(airlock, initializer, asset, pool, migrationPool);
        vm.prank(owner);
        vm.expectRevert(PoolAlreadyExited.selector);
        airlock.migrate(asset);
        // Rejected migrations must leave trading and fee claims usable.
        _trade(pool, asset, ERC20(asset).balanceOf(address(this)) / 10);
        _trade(pool, address(numeraire), 1e18);
        _collectAndAssert(initializer, pool, beneficiaries);

        // Locked pools pay owner/integrator as beneficiaries above. Airlock._handleFees is migration-only:
        // no additional fee entitlement may be fabricated, including by a failed migrate's unlock/ownership calls.
        assertEq(
            airlock.getProtocolFees(address(numeraire)), protocolBefore, "Locked pool accrued migration protocol fees"
        );
        assertEq(
            airlock.getIntegratorFees(integrator, address(numeraire)),
            integratorBefore,
            "Locked pool accrued migration integrator fees"
        );
        _assertNoNewAirlockClaims(airlock, asset, owner, integrator, 0, 0);
        _assertNoNewAirlockClaims(airlock, address(numeraire), owner, integrator, protocolBefore, integratorBefore);
    }

    function _trade(address pool, address tokenIn, uint256 amountIn) internal returns (uint256 received) {
        IUniswapV3Pool v3 = IUniswapV3Pool(pool);
        bool zeroForOne = tokenIn == v3.token0();
        address tokenOut = zeroForOne ? v3.token1() : v3.token0();
        uint256 beforeIn = ERC20(tokenIn).balanceOf(address(this));
        uint256 beforeOut = ERC20(tokenOut).balanceOf(address(this));
        callbackPool = pool;
        (int256 delta0, int256 delta1) = v3.swap(
            address(this),
            zeroForOne,
            int256(amountIn),
            zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1,
            ""
        );
        callbackPool = address(0);
        uint256 spent = uint256(zeroForOne ? delta0 : delta1);
        received = uint256(-(zeroForOne ? delta1 : delta0));
        assertEq(spent, amountIn, "Trade failed to consume the exact input");
        assertGt(received, 0, "Trade produced no output");
        assertEq(beforeIn - ERC20(tokenIn).balanceOf(address(this)), spent, "Input not paid");
        assertEq(ERC20(tokenOut).balanceOf(address(this)) - beforeOut, received, "Output not received");
    }

    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external {
        require(msg.sender == callbackPool && callbackPool != address(0), "Unexpected V3 swap callback");
        if (amount0Delta > 0) {
            ERC20(IUniswapV3Pool(msg.sender).token0()).safeTransfer(msg.sender, uint256(amount0Delta));
        }
        if (amount1Delta > 0) {
            ERC20(IUniswapV3Pool(msg.sender).token1()).safeTransfer(msg.sender, uint256(amount1Delta));
        }
    }

    function _collectAndAssert(
        LockableUniswapV3Initializer initializer,
        address pool,
        BeneficiaryData[] memory beneficiaries
    ) internal {
        ERC20 token0 = ERC20(IUniswapV3Pool(pool).token0());
        ERC20 token1 = ERC20(IUniswapV3Pool(pool).token1());
        uint256[3] memory before0;
        uint256[3] memory before1;
        for (uint256 i; i < beneficiaries.length; ++i) {
            before0[i] = token0.balanceOf(beneficiaries[i].beneficiary);
            before1[i] = token1.balanceOf(beneficiaries[i].beneficiary);
        }
        uint128 liquidity = IUniswapV3Pool(pool).liquidity();
        uint256 poolBefore0 = token0.balanceOf(pool);
        uint256 poolBefore1 = token1.balanceOf(pool);
        // Distribute collected fees without reducing pool liquidity.
        (uint256 fees0, uint256 fees1) = initializer.collectFees(pool);
        assertGt(fees0, 0, "Sells/buys did not accrue token0 fees");
        assertGt(fees1, 0, "Sells/buys did not accrue token1 fees");
        uint256 distributed0;
        uint256 distributed1;
        for (uint256 i; i < beneficiaries.length; ++i) {
            uint256 expected0 =
                i == beneficiaries.length - 1 ? fees0 - distributed0 : fees0 * beneficiaries[i].shares / 1e18;
            uint256 expected1 =
                i == beneficiaries.length - 1 ? fees1 - distributed1 : fees1 * beneficiaries[i].shares / 1e18;
            assertGt(expected0, 0, "Beneficiary earned no token0 fees");
            assertGt(expected1, 0, "Beneficiary earned no token1 fees");
            assertEq(token0.balanceOf(beneficiaries[i].beneficiary) - before0[i], expected0, "Wrong token0 fee payment");
            assertEq(token1.balanceOf(beneficiaries[i].beneficiary) - before1[i], expected1, "Wrong token1 fee payment");
            distributed0 += expected0;
            distributed1 += expected1;
        }
        assertEq(poolBefore0 - token0.balanceOf(pool), distributed0, "Token0 fees not conserved");
        assertEq(poolBefore1 - token1.balanceOf(pool), distributed1, "Token1 fees not conserved");
        assertEq(uint256(IUniswapV3Pool(pool).liquidity()), uint256(liquidity), "Fee claim burned liquidity");
        // A second collection must not pay the same fees again.
        (fees0, fees1) = initializer.collectFees(pool);
        assertEq(fees0, 0, "Double token0 fee claim");
        assertEq(fees1, 0, "Double token1 fee claim");
    }

    function _assertCannotMigrate(
        Airlock airlock,
        LockableUniswapV3Initializer initializer,
        address asset,
        address pool,
        address migrationPool
    ) internal {
        IUniswapV3Pool v3 = IUniswapV3Pool(pool);
        uint256 balance0 = ERC20(v3.token0()).balanceOf(pool);
        uint256 balance1 = ERC20(v3.token1()).balanceOf(pool);
        uint128 liquidity = v3.liquidity();
        // initialize sets Locked for nonempty beneficiaries; exitLiquidity requires Initialized and throws
        // PoolAlreadyExited BEFORE the far-tick check. There is no unlock transition for this initializer.
        vm.expectRevert(PoolAlreadyExited.selector);
        airlock.migrate(asset);
        // Even the privileged Airlock cannot exit a permanently locked pool directly.
        vm.prank(address(airlock));
        vm.expectRevert(PoolAlreadyExited.selector);
        initializer.exitLiquidity(pool);
        assertEq(ERC20(v3.token0()).balanceOf(pool), balance0, "Rejected migration moved token0");
        assertEq(ERC20(v3.token1()).balanceOf(pool), balance1, "Rejected migration moved token1");
        assertEq(uint256(v3.liquidity()), uint256(liquidity), "Rejected migration burned liquidity");
        assertGt(uint256(liquidity), 0, "Permanent pool lost active liquidity");
        (,,,,,, PoolStatus status) = initializer.getState(pool);
        assertEq(uint256(status), uint256(PoolStatus.Locked), "Migration changed permanent lock");
        assertEq(DopplerERC20V1(asset).owner(), address(airlock), "Failed migration transferred ownership");
        assertTrue(DopplerERC20V1(asset).isPoolLocked(), "Failed migration unlocked destination");
        assertEq(DopplerERC20V1(asset).pool(), migrationPool, "Wrong locked migration destination");
        assertEq(IUniswapV2Pair(migrationPool).totalSupply(), 0, "Rejected migration minted V2 liquidity");
        assertEq(ERC20(asset).balanceOf(migrationPool), 0, "Rejected migration moved assets to V2");
    }

    function _assertNoNewAirlockClaims(
        Airlock airlock,
        address token,
        address owner,
        address integrator,
        uint256 protocolBaseline,
        uint256 integratorBaseline
    ) internal {
        assertEq(airlock.getProtocolFees(token), protocolBaseline, "Unexpected protocol entitlement");
        assertEq(airlock.getIntegratorFees(integrator, token), integratorBaseline, "Unexpected integrator entitlement");
        uint256 ownerBefore = ERC20(token).balanceOf(owner);
        uint256 integratorBefore = ERC20(token).balanceOf(integrator);
        bytes memory underflow = abi.encodeWithSignature("Panic(uint256)", uint256(0x11));
        vm.prank(owner);
        vm.expectRevert(underflow);
        airlock.collectProtocolFees(owner, token, protocolBaseline + 1);
        vm.prank(integrator);
        vm.expectRevert(underflow);
        airlock.collectIntegratorFees(integrator, token, integratorBaseline + 1);
        assertEq(ERC20(token).balanceOf(owner), ownerBefore, "Unaccrued protocol fees paid out");
        assertEq(ERC20(token).balanceOf(integrator), integratorBefore, "Unaccrued integrator fees paid out");
    }
}
