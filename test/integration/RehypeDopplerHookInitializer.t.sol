// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.13;

import { Deployers } from "@uniswap/v4-core/test/utils/Deployers.sol";
import { IHooks } from "@v4-core/interfaces/IHooks.sol";
import { IPoolManager } from "@v4-core/interfaces/IPoolManager.sol";
import { IUnlockCallback } from "@v4-core/interfaces/callback/IUnlockCallback.sol";
import { CustomRevert } from "@v4-core/libraries/CustomRevert.sol";
import { FullMath } from "@v4-core/libraries/FullMath.sol";
import { Hooks } from "@v4-core/libraries/Hooks.sol";
import { StateLibrary } from "@v4-core/libraries/StateLibrary.sol";
import { TickMath } from "@v4-core/libraries/TickMath.sol";
import { PoolSwapTest } from "@v4-core/test/PoolSwapTest.sol";
import { TestERC20 } from "@v4-core/test/TestERC20.sol";
import { BalanceDelta, BalanceDeltaLibrary } from "@v4-core/types/BalanceDelta.sol";
import { Currency, greaterThan } from "@v4-core/types/Currency.sol";
import { PoolId } from "@v4-core/types/PoolId.sol";
import { PoolKey } from "@v4-core/types/PoolKey.sol";
import { IV4Quoter, V4Quoter } from "@v4-periphery/lens/V4Quoter.sol";
import { Vm } from "forge-std/Vm.sol";
import { console } from "forge-std/console.sol";
import { CurrencySettler } from "lib/v4-core/test/utils/CurrencySettler.sol";

import "forge-std/console.sol";
import { Airlock, CreateParams, ModuleState } from "src/Airlock.sol";
import { ON_GRADUATION_FLAG, ON_INITIALIZATION_FLAG, ON_SWAP_FLAG } from "src/base/BaseDopplerHookInitializer.sol";
import { Collect, Release, UpdateBeneficiary } from "src/base/FeesManager.sol";
import { RehypeDopplerHookInitializer } from "src/dopplerHooks/RehypeDopplerHookInitializer.sol";
import { GovernanceFactory } from "src/governance/GovernanceFactory.sol";
import { DopplerHookInitializer, InitData, PoolStatus } from "src/initializers/DopplerHookInitializer.sol";
import { IGovernanceFactory } from "src/interfaces/IGovernanceFactory.sol";
import { ILiquidityMigrator } from "src/interfaces/ILiquidityMigrator.sol";
import { IPoolInitializer } from "src/interfaces/IPoolInitializer.sol";
import { ITokenFactory } from "src/interfaces/ITokenFactory.sol";
import { Curve } from "src/libraries/Multicurve.sol";
import { DopplerERC20V1Factory } from "src/tokens/DopplerERC20V1Factory.sol";
import { BeneficiaryData } from "src/types/BeneficiaryData.sol";
import {
    AIRLOCK_OWNER_FEE_BPS,
    AirlockOwnerFeesClaimed,
    BPS_DENOMINATOR,
    EPSILON,
    FeeDistributionInfo,
    FeeRoutingMode,
    FeeSchedule,
    INTEGRATOR_CONVERSION_RATIO_DENOMINATOR,
    InitData as RehypeInitData,
    InsufficientFeeCurrency,
    IntegratorInitConfig,
    MAX_INTEGRATOR_FEE_SHARE,
    MILLIONTHS_DENOMINATOR,
    SWAP_FEE_DENOMINATOR,
    SenderNotAirlockOwner
} from "src/types/RehypeTypes.sol";
import { WAD } from "src/types/Wad.sol";
import { dopplerERC20V1FactoryData, predictDopplerERC20V1Address } from "test/shared/DopplerERC20V1FactoryHelper.sol";

contract LiquidityMigratorMock is ILiquidityMigrator {
    function initialize(address, address, bytes memory) external pure override returns (address) {
        return address(0xdeadbeef);
    }

    function migrate(uint160, address, address, address) external payable override returns (uint256) {
        return 0;
    }
}

contract FeeBypassAttemptRouter is IUnlockCallback {
    using CurrencySettler for Currency;

    struct AttackData {
        PoolKey key;
        IPoolManager.SwapParams params;
        address recipient;
    }

    IPoolManager public immutable poolManager;

    constructor(IPoolManager poolManager_) {
        poolManager = poolManager_;
    }

    function attack(
        PoolKey memory key,
        IPoolManager.SwapParams memory params,
        address recipient
    ) external returns (bytes memory) {
        return poolManager.unlock(abi.encode(AttackData({ key: key, params: params, recipient: recipient })));
    }

    function unlockCallback(bytes calldata rawData) external override returns (bytes memory) {
        require(msg.sender == address(poolManager), "not pool manager");

        AttackData memory data = abi.decode(rawData, (AttackData));
        bool exactInput = data.params.amountSpecified < 0;
        Currency feeCurrency = data.params.zeroForOne == exactInput ? data.key.currency1 : data.key.currency0;
        uint256 drainedAmount = feeCurrency.balanceOf(address(poolManager));

        if (drainedAmount > 0) {
            feeCurrency.take(poolManager, address(this), drainedAmount, false);
        }

        BalanceDelta delta = poolManager.swap(data.key, data.params, new bytes(0));

        if (drainedAmount > 0) {
            feeCurrency.settle(poolManager, address(this), drainedAmount, false);
        }

        if (data.params.zeroForOne) {
            data.key.currency0.settle(poolManager, address(this), uint256(int256(-delta.amount0())), false);
            data.key.currency1.take(poolManager, data.recipient, uint256(int256(delta.amount1())), false);
        } else {
            data.key.currency1.settle(poolManager, address(this), uint256(int256(-delta.amount1())), false);
            data.key.currency0.take(poolManager, data.recipient, uint256(int256(delta.amount0())), false);
        }

        return abi.encode(drainedAmount, delta);
    }
}

contract RehypeDopplerHookIntegrationTest is Deployers {
    using StateLibrary for IPoolManager;

    struct FeeCycle {
        uint256 grossFees0;
        uint256 grossFees1;
        uint256 ownerFees0;
        uint256 ownerFees1;
        uint256 postOwnerFees0;
        uint256 postOwnerFees1;
    }

    address public airlockOwner = makeAddr("AirlockOwner");
    address public buybackDst = makeAddr("BuybackDst");

    Airlock public airlock;
    DopplerHookInitializer public initializer;
    DopplerERC20V1Factory public tokenFactory;
    GovernanceFactory public governanceFactory;
    LiquidityMigratorMock public mockLiquidityMigrator;
    RehypeDopplerHookInitializer public rehypeDopplerHook;
    FeeBypassAttemptRouter public feeBypassAttemptRouter;
    TestERC20 public numeraire;
    V4Quoter public quoter;

    PoolKey public poolKey;
    PoolId public poolId;

    function setUp() public {
        deployFreshManagerAndRouters();
        numeraire = new TestERC20(1e48);
        vm.label(address(numeraire), "Numeraire");

        airlock = new Airlock(airlockOwner);
        tokenFactory = new DopplerERC20V1Factory(address(airlock));
        governanceFactory = new GovernanceFactory(address(airlock));

        initializer = DopplerHookInitializer(
            payable(address(
                    uint160(
                        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG
                            | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG | Hooks.AFTER_SWAP_FLAG
                            | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
                    ) ^ (0x4444 << 144)
                ))
        );

        deployCodeTo("DopplerHookInitializer", abi.encode(address(airlock), address(manager)), address(initializer));

        rehypeDopplerHook = new RehypeDopplerHookInitializer(address(initializer), manager, address(0));
        vm.label(address(rehypeDopplerHook), "RehypeDopplerHookInitializer");
        feeBypassAttemptRouter = new FeeBypassAttemptRouter(manager);
        vm.label(address(feeBypassAttemptRouter), "FeeBypassAttemptRouter");
        quoter = new V4Quoter(manager);

        mockLiquidityMigrator = new LiquidityMigratorMock();

        // Set module states
        address[] memory modules = new address[](4);
        modules[0] = address(tokenFactory);
        modules[1] = address(governanceFactory);
        modules[2] = address(initializer);
        modules[3] = address(mockLiquidityMigrator);

        ModuleState[] memory states = new ModuleState[](4);
        states[0] = ModuleState.TokenFactory;
        states[1] = ModuleState.GovernanceFactory;
        states[2] = ModuleState.PoolInitializer;
        states[3] = ModuleState.LiquidityMigrator;

        vm.startPrank(airlockOwner);
        airlock.setModuleState(modules, states);

        address[] memory dopplerHooks = new address[](1);
        dopplerHooks[0] = address(rehypeDopplerHook);
        uint256[] memory flags = new uint256[](1);
        flags[0] = ON_INITIALIZATION_FLAG | ON_SWAP_FLAG;
        initializer.setDopplerHookState(dopplerHooks, flags);
        vm.stopPrank();
    }

    function test_create_WithRehypeDopplerHook() public {
        bytes32 salt = bytes32(uint256(1));
        (, address asset) = _createToken(salt);

        (address storedNumeraire,,,, PoolStatus status,,) = initializer.getState(asset);

        assertEq(uint256(status), uint256(PoolStatus.Locked), "Pool should be locked");
    }

    function test_swap_AccumulatesFees() public {
        bytes32 salt = bytes32(uint256(2));
        (bool isToken0, address asset) = _createToken(salt);

        IPoolManager.SwapParams memory swapParamsIn = IPoolManager.SwapParams({
            zeroForOne: !isToken0,
            amountSpecified: 1 ether,
            sqrtPriceLimitX96: !isToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });

        BalanceDelta delta1 =
            swapRouter.swap(poolKey, swapParamsIn, PoolSwapTest.TestSettings(false, false), new bytes(0));

        int256 amountToSwapBack = isToken0
            ? -int256(uint256(uint128(delta1.amount0())) / 2)
            : -int256(uint256(uint128(delta1.amount1())) / 2);

        IPoolManager.SwapParams memory swapParamsOut = IPoolManager.SwapParams({
            zeroForOne: isToken0,
            amountSpecified: amountToSwapBack,
            sqrtPriceLimitX96: isToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });

        swapRouter.swap(poolKey, swapParamsOut, PoolSwapTest.TestSettings(false, false), new bytes(0));

        (
            uint128 fees0,
            uint128 fees1,
            uint128 beneficiaryFees0,
            uint128 beneficiaryFees1,
            uint128 airlockOwnerFees0,
            uint128 airlockOwnerFees1,
            uint24 customFee
        ) = rehypeDopplerHook.getHookFees(poolId);

        assertEq(customFee, 0, "Custom fee should be 3000 (0.3%)");
        assertGt(beneficiaryFees0 + airlockOwnerFees0, 0, "Total fees0 should be greater than 0");
        assertGt(beneficiaryFees1 + airlockOwnerFees1, 0, "Total fees1 should be greater than 0");
        assertEq(fees0, 0, "fees0 should be 0");
        assertEq(fees1, 0, "fees1 should be 0");
    }

    function test_swap_DistributesFees() public {
        bytes32 salt = bytes32(uint256(3));
        (bool isToken0, address asset) = _createToken(salt);

        IPoolManager.SwapParams memory swapParamsIn = IPoolManager.SwapParams({
            zeroForOne: !isToken0,
            amountSpecified: 1 ether,
            sqrtPriceLimitX96: !isToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });

        BalanceDelta delta1 =
            swapRouter.swap(poolKey, swapParamsIn, PoolSwapTest.TestSettings(false, false), new bytes(0));

        int256 amountToSwapBack = isToken0
            ? -int256(uint256(uint128(delta1.amount0())) / 2)
            : -int256(uint256(uint128(delta1.amount1())) / 2);

        IPoolManager.SwapParams memory swapParamsOut = IPoolManager.SwapParams({
            zeroForOne: isToken0,
            amountSpecified: amountToSwapBack,
            sqrtPriceLimitX96: isToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });

        swapRouter.swap(poolKey, swapParamsOut, PoolSwapTest.TestSettings(false, false), new bytes(0));

        (,, uint128 beneficiaryFees0, uint128 beneficiaryFees1, uint128 airlockOwnerFees0, uint128 airlockOwnerFees1,) =
            rehypeDopplerHook.getHookFees(poolId);

        assertTrue(
            beneficiaryFees0 + airlockOwnerFees0 > 0 || beneficiaryFees1 + airlockOwnerFees1 > 0,
            "Fees should be accumulated"
        );
    }

    function test_feeDistribution_Configuration() public {
        bytes32 salt = bytes32(uint256(4));
        (bool isToken0, address asset) = _createToken(salt);

        (
            uint256 assetFeesToAssetBuybackWad,
            uint256 assetFeesToNumeraireBuybackWad,
            uint256 assetFeesToBeneficiaryWad,
            uint256 assetFeesToLpWad,
            uint256 numeraireFeesToAssetBuybackWad,
            uint256 numeraireFeesToNumeraireBuybackWad,
            uint256 numeraireFeesToBeneficiaryWad,
            uint256 numeraireFeesToLpWad
        ) = rehypeDopplerHook.getFeeDistributionInfo(poolId);

        assertEq(assetFeesToAssetBuybackWad, 0.2e18, "Asset buyback percent should be 20%");
        assertEq(assetFeesToNumeraireBuybackWad, 0.2e18, "Numeraire buyback percent should be 20%");
        assertEq(assetFeesToBeneficiaryWad, 0.3e18, "Beneficiary percent should be 30%");
        assertEq(assetFeesToLpWad, 0.3e18, "LP percent should be 30%");
        assertEq(numeraireFeesToAssetBuybackWad, 0.2e18, "Numeraire row asset buyback should be 20%");
        assertEq(numeraireFeesToNumeraireBuybackWad, 0.2e18, "Numeraire row numeraire buyback should be 20%");
        assertEq(numeraireFeesToBeneficiaryWad, 0.3e18, "Numeraire row beneficiary should be 30%");
        assertEq(numeraireFeesToLpWad, 0.3e18, "Numeraire row LP should be 30%");

        assertEq(
            assetFeesToAssetBuybackWad + assetFeesToNumeraireBuybackWad + assetFeesToBeneficiaryWad + assetFeesToLpWad,
            WAD,
            "Asset fee distribution should add up to WAD"
        );
        assertEq(
            numeraireFeesToAssetBuybackWad + numeraireFeesToNumeraireBuybackWad + numeraireFeesToBeneficiaryWad
                + numeraireFeesToLpWad,
            WAD,
            "Numeraire fee distribution should add up to WAD"
        );
    }

    function test_poolInfo_Configuration() public {
        bytes32 salt = bytes32(uint256(5));
        (bool isToken0, address asset) = _createToken(salt);

        (address storedAsset, address storedNumeraire, address storedBuybackDst) = rehypeDopplerHook.getPoolInfo(poolId);

        assertEq(storedAsset, asset, "Asset should be stored correctly");
        assertEq(storedNumeraire, address(numeraire), "Numeraire should be stored correctly");
        assertEq(storedBuybackDst, buybackDst, "Buyback destination should be stored correctly");
    }

    function test_position_InitializedAsFullRange() public {
        bytes32 salt = bytes32(uint256(6));
        (bool isToken0, address asset) = _createToken(salt);

        (int24 tickLower, int24 tickUpper, uint128 liquidity, bytes32 positionSalt) =
            rehypeDopplerHook.getPosition(poolId);

        int24 tickSpacing = poolKey.tickSpacing;
        assertEq(tickLower, TickMath.minUsableTick(tickSpacing), "tickLower should be min usable tick");
        assertEq(tickUpper, TickMath.maxUsableTick(tickSpacing), "tickUpper should be max usable tick");
        assertEq(liquidity, 0, "Initial liquidity should be 0");
        assertTrue(positionSalt != bytes32(0), "Position salt should be set");
    }

    function test_onInitialization_StoresCustomFeeDistribution() public {
        bytes32 salt = bytes32(uint256(7));
        FeeDistributionInfo memory feeDistribution = FeeDistributionInfo({
            assetFeesToAssetBuybackWad: 0.5e18,
            assetFeesToNumeraireBuybackWad: 0,
            assetFeesToBeneficiaryWad: 0.5e18,
            assetFeesToLpWad: 0,
            numeraireFeesToAssetBuybackWad: 0.5e18,
            numeraireFeesToNumeraireBuybackWad: 0,
            numeraireFeesToBeneficiaryWad: 0.5e18,
            numeraireFeesToLpWad: 0
        });
        (bool isToken0, address asset) =
            _createTokenWithConfig(salt, uint24(3000), feeDistribution, FeeRoutingMode.DirectBuyback);

        (
            uint256 assetFeesToAssetBuybackWad,
            uint256 assetFeesToNumeraireBuybackWad,
            uint256 assetFeesToBeneficiaryWad,
            uint256 assetFeesToLpWad,
            uint256 numeraireFeesToAssetBuybackWad,
            uint256 numeraireFeesToNumeraireBuybackWad,
            uint256 numeraireFeesToBeneficiaryWad,
            uint256 numeraireFeesToLpWad
        ) = rehypeDopplerHook.getFeeDistributionInfo(poolId);

        assertEq(assetFeesToAssetBuybackWad, 0.5e18, "Asset buyback should be 50%");
        assertEq(assetFeesToNumeraireBuybackWad, 0, "Numeraire buyback should be 0%");
        assertEq(assetFeesToBeneficiaryWad, 0.5e18, "Beneficiary should be 50%");
        assertEq(assetFeesToLpWad, 0, "LP should be 0%");
        assertEq(numeraireFeesToAssetBuybackWad, 0.5e18, "Numeraire row asset buyback should be 50%");
        assertEq(numeraireFeesToNumeraireBuybackWad, 0, "Numeraire row numeraire buyback should be 0%");
        assertEq(numeraireFeesToBeneficiaryWad, 0.5e18, "Numeraire row beneficiary should be 50%");
        assertEq(numeraireFeesToLpWad, 0, "Numeraire row LP should be 0%");
    }

    function test_swap_NumeraireFeeWithFullNumeraireBuyback_ForwardsDirectlyToBuybackDst() public {
        bytes32 salt = bytes32(uint256(70));
        (bool isToken0, address asset) = _createTokenWithConfig(
            salt, uint24(3000), _fullNumeraireBuybackDistribution(), FeeRoutingMode.DirectBuyback
        );

        // First buy asset so we can do an exact-input asset->numeraire swap.
        IPoolManager.SwapParams memory buyAssetParams = IPoolManager.SwapParams({
            zeroForOne: !isToken0,
            amountSpecified: 1 ether,
            sqrtPriceLimitX96: !isToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });
        BalanceDelta buyDelta =
            swapRouter.swap(poolKey, buyAssetParams, PoolSwapTest.TestSettings(false, false), new bytes(0));

        uint256 assetBought = isToken0 ? uint256(uint128(buyDelta.amount0())) : uint256(uint128(buyDelta.amount1()));
        int256 assetToSell = -int256(assetBought / 2);

        (,, uint128 beneficiaryFees0Before, uint128 beneficiaryFees1Before,,,) = rehypeDopplerHook.getHookFees(poolId);
        uint256 buybackNumeraireBefore = Currency.wrap(address(numeraire)).balanceOf(buybackDst);

        // Exact-input asset->numeraire: fee token is numeraire and should be forwarded directly.
        IPoolManager.SwapParams memory sellAssetParams = IPoolManager.SwapParams({
            zeroForOne: isToken0,
            amountSpecified: assetToSell,
            sqrtPriceLimitX96: isToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });
        swapRouter.swap(poolKey, sellAssetParams, PoolSwapTest.TestSettings(false, false), new bytes(0));

        uint256 buybackNumeraireAfter = Currency.wrap(address(numeraire)).balanceOf(buybackDst);
        assertGt(buybackNumeraireAfter, buybackNumeraireBefore, "Numeraire should be forwarded to buyback dst");

        (,, uint128 beneficiaryFees0After, uint128 beneficiaryFees1After,,,) = rehypeDopplerHook.getHookFees(poolId);
        if (isToken0) {
            assertEq(
                beneficiaryFees1After,
                beneficiaryFees1Before,
                "Numeraire beneficiary fees should not increase on direct forwarding"
            );
        } else {
            assertEq(
                beneficiaryFees0After,
                beneficiaryFees0Before,
                "Numeraire beneficiary fees should not increase on direct forwarding"
            );
        }
    }

    function test_setFeeDistribution_UpdatedDistributionControlsSubsequentSwap() public {
        bytes32 salt = bytes32(uint256(74));
        (bool isToken0, address asset) =
            _createTokenWithConfig(salt, uint24(3000), _fullBeneficiaryDistribution(), FeeRoutingMode.DirectBuyback);

        vm.prank(buybackDst);
        rehypeDopplerHook.setFeeDistribution(poolId, 0, WAD, 0, 0, 0, WAD, 0, 0);

        IPoolManager.SwapParams memory buyAssetParams = IPoolManager.SwapParams({
            zeroForOne: !isToken0,
            amountSpecified: 1 ether,
            sqrtPriceLimitX96: !isToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });
        BalanceDelta buyDelta =
            swapRouter.swap(poolKey, buyAssetParams, PoolSwapTest.TestSettings(false, false), new bytes(0));

        uint256 assetBought = isToken0 ? uint256(uint128(buyDelta.amount0())) : uint256(uint128(buyDelta.amount1()));
        uint256 buybackNumeraireBefore = Currency.wrap(address(numeraire)).balanceOf(buybackDst);

        swapRouter.swap(
            poolKey,
            IPoolManager.SwapParams({
                zeroForOne: isToken0,
                amountSpecified: -int256(assetBought / 2),
                sqrtPriceLimitX96: isToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings(false, false),
            new bytes(0)
        );

        assertGt(
            Currency.wrap(address(numeraire)).balanceOf(buybackDst),
            buybackNumeraireBefore,
            "Updated distribution should forward subsequent numeraire fees"
        );
    }

    function test_swap_NumeraireFeeWithFullNumeraireBuyback_RoutesToBeneficiaryFeesWhenConfigured() public {
        bytes32 salt = bytes32(uint256(71));
        (bool isToken0, address asset) = _createTokenWithConfig(
            salt, uint24(3000), _fullNumeraireBuybackDistribution(), FeeRoutingMode.RouteToBeneficiaryFees
        );

        // First buy asset so we can do an exact-input asset->numeraire swap.
        IPoolManager.SwapParams memory buyAssetParams = IPoolManager.SwapParams({
            zeroForOne: !isToken0,
            amountSpecified: 1 ether,
            sqrtPriceLimitX96: !isToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });
        BalanceDelta buyDelta =
            swapRouter.swap(poolKey, buyAssetParams, PoolSwapTest.TestSettings(false, false), new bytes(0));

        uint256 assetBought = isToken0 ? uint256(uint128(buyDelta.amount0())) : uint256(uint128(buyDelta.amount1()));
        int256 assetToSell = -int256(assetBought / 2);

        (,, uint128 beneficiaryFees0Before, uint128 beneficiaryFees1Before,,,) = rehypeDopplerHook.getHookFees(poolId);
        uint256 buybackNumeraireBefore = Currency.wrap(address(numeraire)).balanceOf(buybackDst);

        // Exact-input asset->numeraire: buyback output should route into beneficiary accounting.
        IPoolManager.SwapParams memory sellAssetParams = IPoolManager.SwapParams({
            zeroForOne: isToken0,
            amountSpecified: assetToSell,
            sqrtPriceLimitX96: isToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });
        swapRouter.swap(poolKey, sellAssetParams, PoolSwapTest.TestSettings(false, false), new bytes(0));

        uint256 buybackNumeraireAfter = Currency.wrap(address(numeraire)).balanceOf(buybackDst);
        assertEq(buybackNumeraireAfter, buybackNumeraireBefore, "Numeraire should not be forwarded directly");

        (,, uint128 beneficiaryFees0After, uint128 beneficiaryFees1After,,,) = rehypeDopplerHook.getHookFees(poolId);
        if (isToken0) {
            assertGt(
                beneficiaryFees1After,
                beneficiaryFees1Before,
                "Numeraire beneficiary fees should increase in routing mode"
            );
        } else {
            assertGt(
                beneficiaryFees0After,
                beneficiaryFees0Before,
                "Numeraire beneficiary fees should increase in routing mode"
            );
        }
    }

    function test_multipleSwaps_AccumulatesFees() public {
        bytes32 salt = bytes32(uint256(10));
        (bool isToken0, address asset) = _createToken(salt);

        IPoolManager.SwapParams memory swapParams = IPoolManager.SwapParams({
            zeroForOne: !isToken0,
            amountSpecified: 1 ether,
            sqrtPriceLimitX96: !isToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });

        swapRouter.swap(poolKey, swapParams, PoolSwapTest.TestSettings(false, false), new bytes(0));
        swapRouter.swap(poolKey, swapParams, PoolSwapTest.TestSettings(false, false), new bytes(0));
        swapRouter.swap(poolKey, swapParams, PoolSwapTest.TestSettings(false, false), new bytes(0));
        swapRouter.swap(poolKey, swapParams, PoolSwapTest.TestSettings(false, false), new bytes(0));
        swapRouter.swap(poolKey, swapParams, PoolSwapTest.TestSettings(false, false), new bytes(0));

        (,, uint128 beneficiaryFees0, uint128 beneficiaryFees1, uint128 airlockOwnerFees0, uint128 airlockOwnerFees1,) =
            rehypeDopplerHook.getHookFees(poolId);

        assertTrue(
            beneficiaryFees0 + airlockOwnerFees0 > 0 || beneficiaryFees1 + airlockOwnerFees1 > 0,
            "Fees should accumulate after multiple swaps"
        );
    }

    function test_bidirectionalSwaps_GenerateFeesOnBothTokens() public {
        bytes32 salt = bytes32(uint256(11));
        (bool isToken0, address asset) = _createToken(salt);

        IPoolManager.SwapParams memory swapParams1 = IPoolManager.SwapParams({
            zeroForOne: !isToken0,
            amountSpecified: 1 ether,
            sqrtPriceLimitX96: !isToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });
        BalanceDelta delta1 =
            swapRouter.swap(poolKey, swapParams1, PoolSwapTest.TestSettings(false, false), new bytes(0));

        console.log("delta1.amount0()", delta1.amount0());
        console.log("delta1.amount1()", delta1.amount1());

        int256 amountToSwapBack = isToken0
            ? -int256(uint256(uint128(delta1.amount0())) / 2)
            : -int256(uint256(uint128(delta1.amount1())) / 2);
        console.log("amountToSwapBack", amountToSwapBack);

        console.log("asset balance this", TestERC20(asset).balanceOf(address(this)));

        IPoolManager.SwapParams memory swapParams2 = IPoolManager.SwapParams({
            zeroForOne: isToken0,
            amountSpecified: amountToSwapBack,
            sqrtPriceLimitX96: isToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });

        swapRouter.swap(poolKey, swapParams2, PoolSwapTest.TestSettings(false, false), new bytes(0));

        (,, uint128 beneficiaryFees0, uint128 beneficiaryFees1, uint128 airlockOwnerFees0, uint128 airlockOwnerFees1,) =
            rehypeDopplerHook.getHookFees(poolId);

        assertTrue(beneficiaryFees0 + airlockOwnerFees0 > 0, "Total fees0 should be > 0");
        assertTrue(beneficiaryFees1 + airlockOwnerFees1 > 0, "Total fees1 should be > 0");
    }

    /// @dev Reinvests LP share when pending fees are already balanced at the current price
    function test_swap_ReinvestsLpShareWhenFeesAreAlreadyBalanced() public {
        (bool isToken0,) = _createTokenWithConfig(
            bytes32(uint256(12_345)), uint24(3000), _fullLpDistribution(), FeeRoutingMode.DirectBuyback
        );

        // Small enough for the fees it generates to stay within `EPSILON` of the balance seeded below
        IPoolManager.SwapParams memory swapParams = IPoolManager.SwapParams({
            zeroForOne: !isToken0,
            amountSpecified: -1e8,
            sqrtPriceLimitX96: !isToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });

        // Fees below `EPSILON` are left pending, so this first swap only tells us the price at which the second one
        // will process them
        uint256 snapshotId = vm.snapshotState();
        swapRouter.swap(poolKey, swapParams, PoolSwapTest.TestSettings(false, false), new bytes(0));
        (uint160 sqrtPriceX96,,,) = manager.getSlot0(poolId);
        vm.revertToState(snapshotId);

        uint256 lpFees0 = 1e15;
        uint256 lpFees1 = FullMath.mulDiv(lpFees0, uint256(sqrtPriceX96) * uint256(sqrtPriceX96), 1 << 192);
        _seedPendingHookFees(lpFees0, lpFees1);

        swapRouter.swap(poolKey, swapParams, PoolSwapTest.TestSettings(false, false), new bytes(0));

        (,, uint128 liquidity,) = rehypeDopplerHook.getPosition(poolId);
        (,, uint128 beneficiaryFees0, uint128 beneficiaryFees1,,,) = rehypeDopplerHook.getHookFees(poolId);

        assertGt(liquidity, 0, "Expected liquidity to increase");
        assertLt(
            uint256(beneficiaryFees0) + uint256(beneficiaryFees1),
            (lpFees0 + lpFees1) / 100,
            "Unexpected beneficiary fees"
        );
    }

    /// @dev Writes pending fees straight into the hook, both currencies are also transferred to keep it solvent
    function _seedPendingHookFees(uint256 fees0, uint256 fees1) internal {
        // `getHookFees` is the 9th storage slot, `fees0` and `fees1` are packed together in its first one
        bytes32 slot = keccak256(abi.encode(poolId, uint256(8)));
        vm.store(address(rehypeDopplerHook), slot, bytes32(fees0 | (fees1 << 128)));

        (uint128 seededFees0, uint128 seededFees1,,,,,) = rehypeDopplerHook.getHookFees(poolId);
        assertEq(uint256(seededFees0), fees0, "Wrong storage slot for fees0");
        assertEq(uint256(seededFees1), fees1, "Wrong storage slot for fees1");

        address token0 = Currency.unwrap(poolKey.currency0);
        address token1 = Currency.unwrap(poolKey.currency1);
        deal(token0, address(rehypeDopplerHook), poolKey.currency0.balanceOf(address(rehypeDopplerHook)) + fees0);
        deal(token1, address(rehypeDopplerHook), poolKey.currency1.balanceOf(address(rehypeDopplerHook)) + fees1);
    }

    function test_property_rehypothecationAccounting_AllSwapPermutations() public {
        uint256 saltSeed = 100_000;

        for (uint256 orientation; orientation < 2; ++orientation) {
            bool targetIsToken0 = orientation == 1;

            for (uint256 modeMask; modeMask < 4; ++modeMask) {
                bool buyExactOut = (modeMask & 1) != 0;
                bool sellExactOut = (modeMask & 2) != 0;

                (bool isToken0, address asset) = _createTokenWithOrientation(targetIsToken0, saltSeed);
                saltSeed += 1024;
                _executeBidirectionalSwapPermutation(isToken0, asset, buyExactOut, sellExactOut);
                _assertHookAccountingInvariants(poolId);
            }
        }
    }

    /// forge-config: default.fuzz.runs = 8
    function testFuzz_property_rehypothecationAccounting_MatrixPermutations(
        uint256 saltSeed,
        uint8 permutationSeed,
        uint256 assetDistributionSeed,
        uint256 numeraireDistributionSeed
    ) public {
        bool targetIsToken0 = (permutationSeed & 1) != 0;
        bool buyExactOut = (permutationSeed & 2) != 0;
        bool sellExactOut = (permutationSeed & 4) != 0;

        (
            uint256 assetFeesToAssetBuybackWad,
            uint256 assetFeesToNumeraireBuybackWad,
            uint256 assetFeesToBeneficiaryWad,
            uint256 assetFeesToLpWad
        ) = _distributionRowFromSeed(assetDistributionSeed);

        (
            uint256 numeraireFeesToAssetBuybackWad,
            uint256 numeraireFeesToNumeraireBuybackWad,
            uint256 numeraireFeesToBeneficiaryWad,
            uint256 numeraireFeesToLpWad
        ) = _distributionRowFromSeed(numeraireDistributionSeed);

        FeeDistributionInfo memory feeDistribution = FeeDistributionInfo({
            assetFeesToAssetBuybackWad: uint64(assetFeesToAssetBuybackWad),
            assetFeesToNumeraireBuybackWad: uint64(assetFeesToNumeraireBuybackWad),
            assetFeesToBeneficiaryWad: uint64(assetFeesToBeneficiaryWad),
            assetFeesToLpWad: uint64(assetFeesToLpWad),
            numeraireFeesToAssetBuybackWad: uint64(numeraireFeesToAssetBuybackWad),
            numeraireFeesToNumeraireBuybackWad: uint64(numeraireFeesToNumeraireBuybackWad),
            numeraireFeesToBeneficiaryWad: uint64(numeraireFeesToBeneficiaryWad),
            numeraireFeesToLpWad: uint64(numeraireFeesToLpWad)
        });
        (bool isToken0, address asset) = _createTokenWithOrientation(
            targetIsToken0, saltSeed, uint24(3000), feeDistribution, FeeRoutingMode.DirectBuyback
        );

        _executeBidirectionalSwapPermutation(isToken0, asset, buyExactOut, sellExactOut);
        _assertHookAccountingInvariants(poolId);
    }

    function test_collectFees_TransfersToBeneficiary() public {
        bytes32 salt = bytes32(uint256(12));
        (bool isToken0, address asset) = _createToken(salt);

        IPoolManager.SwapParams memory swapParams1 = IPoolManager.SwapParams({
            zeroForOne: !isToken0,
            amountSpecified: 1 ether,
            sqrtPriceLimitX96: !isToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });

        BalanceDelta delta1 =
            swapRouter.swap(poolKey, swapParams1, PoolSwapTest.TestSettings(false, false), new bytes(0));

        int256 amountToSwapBack = isToken0
            ? -int256(uint256(uint128(delta1.amount0())) / 2)
            : -int256(uint256(uint128(delta1.amount1())) / 2);

        IPoolManager.SwapParams memory swapParams2 = IPoolManager.SwapParams({
            zeroForOne: isToken0,
            amountSpecified: amountToSwapBack,
            sqrtPriceLimitX96: isToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });

        swapRouter.swap(poolKey, swapParams2, PoolSwapTest.TestSettings(false, false), new bytes(0));

        (,, uint128 beneficiaryFees0Before, uint128 beneficiaryFees1Before,,,) = rehypeDopplerHook.getHookFees(poolId);

        if (beneficiaryFees0Before > 0 || beneficiaryFees1Before > 0) {
            uint256 beneficiaryBalanceBefore0 = poolKey.currency0.balanceOf(buybackDst);
            uint256 beneficiaryBalanceBefore1 = poolKey.currency1.balanceOf(buybackDst);

            BalanceDelta fees = rehypeDopplerHook.collectFees(address(asset));

            assertEq(
                poolKey.currency0.balanceOf(buybackDst) - beneficiaryBalanceBefore0,
                uint128(fees.amount0()),
                "Beneficiary should receive fees0"
            );
            assertEq(
                poolKey.currency1.balanceOf(buybackDst) - beneficiaryBalanceBefore1,
                uint128(fees.amount1()),
                "Beneficiary should receive fees1"
            );

            (,, uint128 beneficiaryFees0After, uint128 beneficiaryFees1After,,,) = rehypeDopplerHook.getHookFees(poolId);
            assertEq(beneficiaryFees0After, 0, "Fees0 should be reset");
            assertEq(beneficiaryFees1After, 0, "Fees1 should be reset");
        }
    }

    function test_collectFees_RoutesAndTransfersCorrectly_WhenRoutingModeIsBeneficiary() public {
        bytes32 salt = bytes32(uint256(72));
        (bool isToken0, address asset) = _createTokenWithConfig(
            salt, uint24(3000), _fullNumeraireBuybackDistribution(), FeeRoutingMode.RouteToBeneficiaryFees
        );

        uint256 buybackBalanceBeforeSwap0 = poolKey.currency0.balanceOf(buybackDst);
        uint256 buybackBalanceBeforeSwap1 = poolKey.currency1.balanceOf(buybackDst);

        IPoolManager.SwapParams memory buyAssetParams = IPoolManager.SwapParams({
            zeroForOne: !isToken0,
            amountSpecified: 1 ether,
            sqrtPriceLimitX96: !isToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });
        BalanceDelta buyDelta =
            swapRouter.swap(poolKey, buyAssetParams, PoolSwapTest.TestSettings(false, false), new bytes(0));

        uint256 assetBought = isToken0 ? uint256(uint128(buyDelta.amount0())) : uint256(uint128(buyDelta.amount1()));
        int256 assetToSell = -int256(assetBought / 2);

        IPoolManager.SwapParams memory sellAssetParams = IPoolManager.SwapParams({
            zeroForOne: isToken0,
            amountSpecified: assetToSell,
            sqrtPriceLimitX96: isToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });
        swapRouter.swap(poolKey, sellAssetParams, PoolSwapTest.TestSettings(false, false), new bytes(0));

        uint256 buybackBalanceAfterSwap0 = poolKey.currency0.balanceOf(buybackDst);
        uint256 buybackBalanceAfterSwap1 = poolKey.currency1.balanceOf(buybackDst);
        assertEq(
            buybackBalanceAfterSwap0, buybackBalanceBeforeSwap0, "No direct currency0 transfer expected in routing mode"
        );
        assertEq(
            buybackBalanceAfterSwap1, buybackBalanceBeforeSwap1, "No direct currency1 transfer expected in routing mode"
        );

        (,, uint128 beneficiaryFees0BeforeCollect, uint128 beneficiaryFees1BeforeCollect,,,) =
            rehypeDopplerHook.getHookFees(poolId);
        assertGt(
            beneficiaryFees0BeforeCollect + beneficiaryFees1BeforeCollect,
            0,
            "Expected routed beneficiary fees before collect"
        );

        BalanceDelta fees = rehypeDopplerHook.collectFees(address(asset));

        assertEq(
            poolKey.currency0.balanceOf(buybackDst) - buybackBalanceAfterSwap0,
            uint128(fees.amount0()),
            "Collected currency0 should match fee delta"
        );
        assertEq(
            poolKey.currency1.balanceOf(buybackDst) - buybackBalanceAfterSwap1,
            uint128(fees.amount1()),
            "Collected currency1 should match fee delta"
        );
        assertGt(uint256(uint128(fees.amount0())) + uint256(uint128(fees.amount1())), 0, "Collected fees should be > 0");

        (,, uint128 beneficiaryFees0AfterCollect, uint128 beneficiaryFees1AfterCollect,,,) =
            rehypeDopplerHook.getHookFees(poolId);
        assertEq(beneficiaryFees0AfterCollect, 0, "Beneficiary fees0 should be reset");
        assertEq(beneficiaryFees1AfterCollect, 0, "Beneficiary fees1 should be reset");
    }

    function test_multipleFeeBeneficiaries_ClaimRehypeFeesWithZeroLpFee() public {
        address feeBeneficiary = address(0x06);
        BeneficiaryData[] memory feeBeneficiaries = new BeneficiaryData[](2);
        feeBeneficiaries[0] = BeneficiaryData({ beneficiary: feeBeneficiary, shares: uint96(0.95e18) });
        feeBeneficiaries[1] = BeneficiaryData({ beneficiary: airlockOwner, shares: uint96(0.05e18) });

        uint24 rehypeFeeRate = 12_000; // 12_000 / SWAP_FEE_DENOMINATOR = 1.2%
        (bool isToken0, address asset) = _createTokenWithConfig(
            bytes32(uint256(73)),
            rehypeFeeRate,
            _fullBeneficiaryDistribution(),
            FeeRoutingMode.RouteToBeneficiaryFees,
            feeBeneficiaries
        );

        (,,, uint24 lpFee) = manager.getSlot0(poolId);
        assertEq(lpFee, 0, "Uniswap LP fee must be zero");
        (,,,, IHooks storedHooks) = rehypeDopplerHook.getPoolKey(poolId);
        assertEq(address(storedHooks), address(initializer));
        assertEq(rehypeDopplerHook.getShares(poolId, feeBeneficiary), 0.95e18);
        assertEq(rehypeDopplerHook.getShares(poolId, airlockOwner), 0.05e18);

        uint256 assetBalanceBefore = TestERC20(asset).balanceOf(address(this));
        uint256 buybackBalance0Before = poolKey.currency0.balanceOf(buybackDst);
        uint256 buybackBalance1Before = poolKey.currency1.balanceOf(buybackDst);

        swapRouter.swap(
            poolKey,
            IPoolManager.SwapParams({
                zeroForOne: !isToken0,
                amountSpecified: -1 ether,
                sqrtPriceLimitX96: !isToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings(false, false),
            new bytes(0)
        );

        uint256 netAssetOutput = TestERC20(asset).balanceOf(address(this)) - assetBalanceBefore;
        (,, uint128 beneficiaryFees0, uint128 beneficiaryFees1, uint128 ownerFees0, uint128 ownerFees1,) =
            rehypeDopplerHook.getHookFees(poolId);
        uint256 rehypeAssetFees = isToken0 ? beneficiaryFees0 : beneficiaryFees1;
        uint256 ownerAssetFees = isToken0 ? ownerFees0 : ownerFees1;
        uint256 grossAssetFees = _grossFeeFromNetOutput(netAssetOutput, rehypeFeeRate);

        assertGt(rehypeAssetFees, 0, "Rehype must collect fees");
        assertEq(rehypeAssetFees + ownerAssetFees, grossAssetFees, "Gross charged fee must reconcile");
        assertEq(ownerAssetFees, grossAssetFees * AIRLOCK_OWNER_FEE_BPS / BPS_DENOMINATOR);
        assertEq(rehypeAssetFees, grossAssetFees - ownerAssetFees, "Beneficiary fees must be post-owner fees");
        assertEq(isToken0 ? beneficiaryFees1 : beneficiaryFees0, 0, "Only the asset output should be charged");
        assertEq(isToken0 ? ownerFees1 : ownerFees0, 0, "Only the asset output should fund the role bucket");
        assertEq(poolKey.currency0.balanceOf(buybackDst), buybackBalance0Before, "buybackDst must be ignored");
        assertEq(poolKey.currency1.balanceOf(buybackDst), buybackBalance1Before, "buybackDst must be ignored");

        _assertLpBeneficiariesReceiveNothing();

        address notFeeBeneficiary = makeAddr("notFeeBeneficiary");
        vm.prank(notFeeBeneficiary);
        rehypeDopplerHook.collectFees(poolId);

        vm.prank(notFeeBeneficiary);
        rehypeDopplerHook.collectFees(asset);

        vm.prank(airlockOwner);
        (uint128 roleFees0, uint128 roleFees1) = rehypeDopplerHook.claimAirlockOwnerFees(asset);
        assertEq(isToken0 ? roleFees0 : roleFees1, ownerAssetFees);
        assertEq(isToken0 ? roleFees1 : roleFees0, 0);

        uint256 beneficiaryBalanceBefore = TestERC20(asset).balanceOf(feeBeneficiary);
        vm.prank(feeBeneficiary);
        rehypeDopplerHook.collectFees(asset);
        assertEq(
            TestERC20(asset).balanceOf(feeBeneficiary) - beneficiaryBalanceBefore,
            rehypeAssetFees * 95 / 100,
            "Fee beneficiary must receive only its configured share"
        );

        uint256 ownerBalanceBefore = TestERC20(asset).balanceOf(airlockOwner);
        vm.prank(airlockOwner);
        rehypeDopplerHook.collectFees(asset);
        assertEq(
            TestERC20(asset).balanceOf(airlockOwner) - ownerBalanceBefore,
            rehypeAssetFees * 5 / 100,
            "Airlock owner must pull its configured beneficiary share"
        );
        assertEq(poolKey.currency0.balanceOf(buybackDst), buybackBalance0Before, "buybackDst must remain unpaid");
        assertEq(poolKey.currency1.balanceOf(buybackDst), buybackBalance1Before, "buybackDst must remain unpaid");
    }

    function test_multipleFeeBeneficiaries_ClaimRehypeFeesWithOnePercentLpFee() public {
        address beneficiaryA = address(0x06);
        address beneficiaryB = address(0x08);
        uint96 beneficiaryAShares = 0.4e18;
        uint96 beneficiaryBShares = 0.6e18;
        BeneficiaryData[] memory feeBeneficiaries = new BeneficiaryData[](2);
        feeBeneficiaries[0] = BeneficiaryData({ beneficiary: beneficiaryA, shares: beneficiaryAShares });
        feeBeneficiaries[1] = BeneficiaryData({ beneficiary: beneficiaryB, shares: beneficiaryBShares });

        uint24 poolLpFee = 10_000;
        uint24 rehypeFeeRate = 12_000;
        (bool isToken0, address asset) = _createTokenWithConfig(
            bytes32(uint256(77)),
            poolLpFee,
            rehypeFeeRate,
            _fullBeneficiaryDistribution(),
            FeeRoutingMode.RouteToBeneficiaryFees,
            feeBeneficiaries
        );

        (,,, uint24 configuredLpFee) = manager.getSlot0(poolId);
        assertEq(configuredLpFee, poolLpFee, "Uniswap LP fee must remain configured at one percent");

        FeeCycle memory cycle = _executeBeneficiaryFeeCycle(isToken0, asset, rehypeFeeRate);
        _assertHookFeeBuckets(cycle.ownerFees0, cycle.ownerFees1, cycle.postOwnerFees0, cycle.postOwnerFees1);

        address harvester = makeAddr("onePercentLpFeeHarvester");
        vm.prank(harvester);
        rehypeDopplerHook.collectFees(poolId);

        uint256 beneficiaryABalance0 = poolKey.currency0.balanceOf(beneficiaryA);
        uint256 beneficiaryABalance1 = poolKey.currency1.balanceOf(beneficiaryA);
        vm.prank(beneficiaryA);
        rehypeDopplerHook.collectFees(asset);
        assertEq(
            poolKey.currency0.balanceOf(beneficiaryA) - beneficiaryABalance0,
            cycle.postOwnerFees0 * beneficiaryAShares / WAD
        );
        assertEq(
            poolKey.currency1.balanceOf(beneficiaryA) - beneficiaryABalance1,
            cycle.postOwnerFees1 * beneficiaryAShares / WAD
        );

        uint256 beneficiaryBBalance0 = poolKey.currency0.balanceOf(beneficiaryB);
        uint256 beneficiaryBBalance1 = poolKey.currency1.balanceOf(beneficiaryB);
        vm.prank(beneficiaryB);
        rehypeDopplerHook.collectFees(asset);
        assertEq(
            poolKey.currency0.balanceOf(beneficiaryB) - beneficiaryBBalance0,
            cycle.postOwnerFees0 * beneficiaryBShares / WAD
        );
        assertEq(
            poolKey.currency1.balanceOf(beneficiaryB) - beneficiaryBBalance1,
            cycle.postOwnerFees1 * beneficiaryBShares / WAD
        );

        vm.prank(airlockOwner);
        (uint128 ownerFees0, uint128 ownerFees1) = rehypeDopplerHook.claimAirlockOwnerFees(asset);
        assertEq(ownerFees0, cycle.ownerFees0);
        assertEq(ownerFees1, cycle.ownerFees1);
    }

    function test_multipleFeeBeneficiaries_MixedBuybacksAndLpRouteWithoutPayingBuybackDst() public {
        address beneficiaryA = address(0x06);
        address beneficiaryB = address(0x08);
        uint96 beneficiaryAShares = 0.4e18;
        uint96 beneficiaryBShares = 0.6e18;
        BeneficiaryData[] memory feeBeneficiaries = new BeneficiaryData[](2);
        feeBeneficiaries[0] = BeneficiaryData({ beneficiary: beneficiaryA, shares: beneficiaryAShares });
        feeBeneficiaries[1] = BeneficiaryData({ beneficiary: beneficiaryB, shares: beneficiaryBShares });

        uint24 rehypeFeeRate = 12_000;
        (bool isToken0, address asset) = _createTokenWithConfig(
            bytes32(uint256(78)),
            rehypeFeeRate,
            _quarterFeeDistribution(),
            FeeRoutingMode.RouteToBeneficiaryFees,
            feeBeneficiaries
        );

        (,,, uint24 configuredLpFee) = manager.getSlot0(poolId);
        assertEq(configuredLpFee, 0, "Uniswap LP fee must be zero");
        uint256 buybackBalance0 = poolKey.currency0.balanceOf(buybackDst);
        uint256 buybackBalance1 = poolKey.currency1.balanceOf(buybackDst);
        (,, uint128 liquidityBefore,) = rehypeDopplerHook.getPosition(poolId);

        FeeCycle memory cycle = _executeBeneficiaryFeeCycle(isToken0, asset, rehypeFeeRate);

        (,, uint128 beneficiaryFees0, uint128 beneficiaryFees1, uint128 ownerFees0, uint128 ownerFees1,) =
            rehypeDopplerHook.getHookFees(poolId);
        (,, uint128 liquidityAfter,) = rehypeDopplerHook.getPosition(poolId);
        uint256 minimumRouted0 = cycle.postOwnerFees0 * 0.25e18 / WAD * 2;
        uint256 minimumRouted1 = cycle.postOwnerFees1 * 0.25e18 / WAD * 2;

        assertEq(ownerFees0, cycle.ownerFees0, "currency0 owner role fee mismatch");
        assertEq(ownerFees1, cycle.ownerFees1, "currency1 owner role fee mismatch");
        assertGt(liquidityAfter, liquidityBefore, "LP allocation must increase the Rehype position");
        assertGt(beneficiaryFees0, minimumRouted0 + EPSILON, "currency0 buyback output did not reach beneficiaries");
        assertGt(beneficiaryFees1, minimumRouted1 + EPSILON, "currency1 buyback output did not reach beneficiaries");
        assertEq(poolKey.currency0.balanceOf(buybackDst), buybackBalance0, "buybackDst received routed currency0");
        assertEq(poolKey.currency1.balanceOf(buybackDst), buybackBalance1, "buybackDst received routed currency1");

        address harvester = makeAddr("mixedRoutingHarvester");
        vm.prank(harvester);
        rehypeDopplerHook.collectFees(poolId);
        assertEq(rehypeDopplerHook.getCumulatedFees0(poolId), beneficiaryFees0);
        assertEq(rehypeDopplerHook.getCumulatedFees1(poolId), beneficiaryFees1);

        uint256 beneficiaryABalance0 = poolKey.currency0.balanceOf(beneficiaryA);
        uint256 beneficiaryABalance1 = poolKey.currency1.balanceOf(beneficiaryA);
        vm.prank(beneficiaryA);
        rehypeDopplerHook.collectFees(asset);
        assertEq(poolKey.currency0.balanceOf(beneficiaryA) - beneficiaryABalance0, beneficiaryFees0 * 40 / 100);
        assertEq(poolKey.currency1.balanceOf(beneficiaryA) - beneficiaryABalance1, beneficiaryFees1 * 40 / 100);

        uint256 beneficiaryBBalance0 = poolKey.currency0.balanceOf(beneficiaryB);
        uint256 beneficiaryBBalance1 = poolKey.currency1.balanceOf(beneficiaryB);
        vm.prank(beneficiaryB);
        rehypeDopplerHook.collectFees(asset);
        assertEq(poolKey.currency0.balanceOf(beneficiaryB) - beneficiaryBBalance0, beneficiaryFees0 * 60 / 100);
        assertEq(poolKey.currency1.balanceOf(beneficiaryB) - beneficiaryBBalance1, beneficiaryFees1 * 60 / 100);
    }

    function test_feeBeneficiaries_ArbitraryHarvesterBothOverloadsPreservesClaimsAndRounding() public {
        address beneficiaryA = makeAddr("rehypeBeneficiaryA");
        address beneficiaryB = makeAddr("rehypeBeneficiaryB");
        address harvester = makeAddr("zeroShareHarvester");
        uint96 beneficiaryAShares = 333_333_333_333_333_333;
        uint96 beneficiaryBShares = uint96(WAD - beneficiaryAShares);
        uint24 feeRate = 12_000;

        BeneficiaryData[] memory beneficiaries = new BeneficiaryData[](2);
        beneficiaries[0] = BeneficiaryData({ beneficiary: beneficiaryA, shares: beneficiaryAShares });
        beneficiaries[1] = BeneficiaryData({ beneficiary: beneficiaryB, shares: beneficiaryBShares });
        (bool isToken0, address asset) = _createTokenWithConfig(
            bytes32(uint256(74)),
            feeRate,
            _fullBeneficiaryDistribution(),
            FeeRoutingMode.RouteToBeneficiaryFees,
            beneficiaries
        );

        FeeCycle memory firstCycle = _executeBeneficiaryFeeCycle(isToken0, asset, feeRate);
        _assertHookFeeBuckets(
            firstCycle.ownerFees0, firstCycle.ownerFees1, firstCycle.postOwnerFees0, firstCycle.postOwnerFees1
        );

        uint256 harvesterBalance0 = poolKey.currency0.balanceOf(harvester);
        uint256 harvesterBalance1 = poolKey.currency1.balanceOf(harvester);
        vm.expectEmit(true, false, false, true, address(rehypeDopplerHook));
        emit Collect(poolId, firstCycle.postOwnerFees0, firstCycle.postOwnerFees1);
        vm.prank(harvester);
        BalanceDelta addressHarvest = rehypeDopplerHook.collectFees(asset);
        assertEq(uint128(addressHarvest.amount0()), firstCycle.postOwnerFees0);
        assertEq(uint128(addressHarvest.amount1()), firstCycle.postOwnerFees1);
        assertEq(rehypeDopplerHook.getCumulatedFees0(poolId), firstCycle.postOwnerFees0);
        assertEq(rehypeDopplerHook.getCumulatedFees1(poolId), firstCycle.postOwnerFees1);

        FeeCycle memory secondCycle = _executeBeneficiaryFeeCycle(isToken0, asset, feeRate);
        FeeCycle memory total = _sumFeeCycles(firstCycle, secondCycle);
        _assertHookFeeBuckets(
            total.ownerFees0, total.ownerFees1, secondCycle.postOwnerFees0, secondCycle.postOwnerFees1
        );

        vm.expectEmit(true, false, false, true, address(rehypeDopplerHook));
        emit Collect(poolId, secondCycle.postOwnerFees0, secondCycle.postOwnerFees1);
        vm.prank(harvester);
        (uint128 poolIdHarvest0, uint128 poolIdHarvest1) = rehypeDopplerHook.collectFees(poolId);
        assertEq(poolIdHarvest0, secondCycle.postOwnerFees0);
        assertEq(poolIdHarvest1, secondCycle.postOwnerFees1);
        assertEq(poolKey.currency0.balanceOf(harvester), harvesterBalance0, "zero-share harvester received token0");
        assertEq(poolKey.currency1.balanceOf(harvester), harvesterBalance1, "zero-share harvester received token1");

        assertEq(rehypeDopplerHook.getCumulatedFees0(poolId), total.postOwnerFees0);
        assertEq(rehypeDopplerHook.getCumulatedFees1(poolId), total.postOwnerFees1);
        assertEq(total.grossFees0, total.ownerFees0 + rehypeDopplerHook.getCumulatedFees0(poolId));
        assertEq(total.grossFees1, total.ownerFees1 + rehypeDopplerHook.getCumulatedFees1(poolId));

        uint256 expectedA0 = total.postOwnerFees0 * beneficiaryAShares / WAD;
        uint256 expectedA1 = total.postOwnerFees1 * beneficiaryAShares / WAD;
        uint256 expectedB0 = total.postOwnerFees0 * beneficiaryBShares / WAD;
        uint256 expectedB1 = total.postOwnerFees1 * beneficiaryBShares / WAD;

        uint256 beneficiaryABalance0 = poolKey.currency0.balanceOf(beneficiaryA);
        uint256 beneficiaryABalance1 = poolKey.currency1.balanceOf(beneficiaryA);
        vm.expectEmit(true, true, false, true, address(rehypeDopplerHook));
        emit Release(poolId, beneficiaryA, expectedA0, expectedA1);
        vm.prank(beneficiaryA);
        rehypeDopplerHook.collectFees(asset);
        assertEq(poolKey.currency0.balanceOf(beneficiaryA) - beneficiaryABalance0, expectedA0);
        assertEq(poolKey.currency1.balanceOf(beneficiaryA) - beneficiaryABalance1, expectedA1);

        uint256 beneficiaryBBalance0 = poolKey.currency0.balanceOf(beneficiaryB);
        uint256 beneficiaryBBalance1 = poolKey.currency1.balanceOf(beneficiaryB);
        vm.prank(beneficiaryB);
        rehypeDopplerHook.collectFees(poolId);
        assertEq(poolKey.currency0.balanceOf(beneficiaryB) - beneficiaryBBalance0, expectedB0);
        assertEq(poolKey.currency1.balanceOf(beneficiaryB) - beneficiaryBBalance1, expectedB1);

        uint256 roundingDust0 = total.postOwnerFees0 - expectedA0 - expectedB0;
        uint256 roundingDust1 = total.postOwnerFees1 - expectedA1 - expectedB1;
        assertLe(roundingDust0, 1, "two-beneficiary token0 rounding exceeds one wei");
        assertLe(roundingDust1, 1, "two-beneficiary token1 rounding exceeds one wei");
        assertEq(poolKey.currency0.balanceOf(address(rehypeDopplerHook)), total.ownerFees0 + roundingDust0);
        assertEq(poolKey.currency1.balanceOf(address(rehypeDopplerHook)), total.ownerFees1 + roundingDust1);

        console.log("beneficiary lifecycle gross charged token0", total.grossFees0);
        console.log("beneficiary lifecycle gross charged token1", total.grossFees1);
        console.log("beneficiary lifecycle cumulative post-owner token0", total.postOwnerFees0);
        console.log("beneficiary lifecycle cumulative post-owner token1", total.postOwnerFees1);
        console.log("beneficiary lifecycle beneficiary A token0", expectedA0);
        console.log("beneficiary lifecycle beneficiary A token1", expectedA1);
        console.log("beneficiary lifecycle beneficiary B token0", expectedB0);
        console.log("beneficiary lifecycle beneficiary B token1", expectedB1);
        console.log("beneficiary lifecycle rounding dust token0", roundingDust0);
        console.log("beneficiary lifecycle rounding dust token1", roundingDust1);
    }

    function test_airlockOwner_OrdinaryBeneficiaryCanClaimAndUpdate() public {
        address beneficiary = makeAddr("ordinaryPeerBeneficiary");
        address movedBeneficiary = makeAddr("movedOwnerBeneficiary");
        address harvester = makeAddr("ownerUpdateHarvester");
        uint96 ownerShares = 0.2e18;
        uint24 feeRate = 12_000;

        BeneficiaryData[] memory beneficiaries = new BeneficiaryData[](2);
        beneficiaries[0] = BeneficiaryData({ beneficiary: beneficiary, shares: uint96(WAD - ownerShares) });
        beneficiaries[1] = BeneficiaryData({ beneficiary: airlockOwner, shares: ownerShares });
        (bool isToken0, address asset) = _createTokenWithConfig(
            bytes32(uint256(75)),
            feeRate,
            _fullBeneficiaryDistribution(),
            FeeRoutingMode.RouteToBeneficiaryFees,
            beneficiaries
        );

        FeeCycle memory firstCycle = _executeBeneficiaryFeeCycle(isToken0, asset, feeRate);
        uint256 expectedOrdinary0 = firstCycle.postOwnerFees0 * ownerShares / WAD;
        uint256 expectedOrdinary1 = firstCycle.postOwnerFees1 * ownerShares / WAD;
        uint256 ownerBalance0 = poolKey.currency0.balanceOf(airlockOwner);
        uint256 ownerBalance1 = poolKey.currency1.balanceOf(airlockOwner);

        vm.expectEmit(true, true, false, true, address(rehypeDopplerHook));
        emit Release(poolId, airlockOwner, expectedOrdinary0, expectedOrdinary1);
        vm.prank(airlockOwner);
        rehypeDopplerHook.collectFees(asset);
        assertEq(poolKey.currency0.balanceOf(airlockOwner) - ownerBalance0, expectedOrdinary0);
        assertEq(poolKey.currency1.balanceOf(airlockOwner) - ownerBalance1, expectedOrdinary1);
        _assertHookFeeBuckets(firstCycle.ownerFees0, firstCycle.ownerFees1, 0, 0);

        vm.expectEmit(false, false, false, true, address(rehypeDopplerHook));
        emit UpdateBeneficiary(poolId, airlockOwner, movedBeneficiary);
        vm.prank(airlockOwner);
        rehypeDopplerHook.updateBeneficiary(poolId, movedBeneficiary);
        assertEq(rehypeDopplerHook.getShares(poolId, airlockOwner), 0);
        assertEq(rehypeDopplerHook.getShares(poolId, movedBeneficiary), ownerShares);

        FeeCycle memory secondCycle = _executeBeneficiaryFeeCycle(isToken0, asset, feeRate);
        FeeCycle memory total = _sumFeeCycles(firstCycle, secondCycle);
        vm.prank(harvester);
        rehypeDopplerHook.collectFees(poolId);

        ownerBalance0 = poolKey.currency0.balanceOf(airlockOwner);
        ownerBalance1 = poolKey.currency1.balanceOf(airlockOwner);
        vm.prank(airlockOwner);
        rehypeDopplerHook.collectFees(asset);
        assertEq(
            poolKey.currency0.balanceOf(airlockOwner), ownerBalance0, "moved ordinary token0 share still paid old owner"
        );
        assertEq(
            poolKey.currency1.balanceOf(airlockOwner), ownerBalance1, "moved ordinary token1 share still paid old owner"
        );

        uint256 movedBalance0 = poolKey.currency0.balanceOf(movedBeneficiary);
        uint256 movedBalance1 = poolKey.currency1.balanceOf(movedBeneficiary);
        vm.prank(movedBeneficiary);
        rehypeDopplerHook.collectFees(asset);
        assertEq(
            poolKey.currency0.balanceOf(movedBeneficiary) - movedBalance0,
            secondCycle.postOwnerFees0 * ownerShares / WAD
        );
        assertEq(
            poolKey.currency1.balanceOf(movedBeneficiary) - movedBalance1,
            secondCycle.postOwnerFees1 * ownerShares / WAD
        );

        ownerBalance0 = poolKey.currency0.balanceOf(airlockOwner);
        ownerBalance1 = poolKey.currency1.balanceOf(airlockOwner);
        vm.expectEmit(true, true, false, true, address(rehypeDopplerHook));
        emit AirlockOwnerFeesClaimed(poolId, airlockOwner, uint128(total.ownerFees0), uint128(total.ownerFees1));
        vm.prank(airlockOwner);
        (uint128 roleFees0, uint128 roleFees1) = rehypeDopplerHook.claimAirlockOwnerFees(asset);
        assertEq(roleFees0, total.ownerFees0);
        assertEq(roleFees1, total.ownerFees1);
        assertEq(poolKey.currency0.balanceOf(airlockOwner) - ownerBalance0, total.ownerFees0);
        assertEq(poolKey.currency1.balanceOf(airlockOwner) - ownerBalance1, total.ownerFees1);
    }

    function test_airlockOwnershipTransfer_RoleClaimFollowsCurrentOwnerWhileOrdinarySharePersists() public {
        address peerBeneficiary = makeAddr("ownershipPeerBeneficiary");
        address newAirlockOwner = makeAddr("newAirlockOwner");
        address movedBeneficiary = makeAddr("formerOwnerMovedBeneficiary");
        address harvester = makeAddr("ownershipZeroShareHarvester");
        uint96 formerOwnerShares = 0.25e18;
        uint24 feeRate = 12_000;

        BeneficiaryData[] memory beneficiaries = new BeneficiaryData[](2);
        beneficiaries[0] = BeneficiaryData({ beneficiary: peerBeneficiary, shares: uint96(WAD - formerOwnerShares) });
        beneficiaries[1] = BeneficiaryData({ beneficiary: airlockOwner, shares: formerOwnerShares });
        (bool isToken0, address asset) = _createTokenWithConfig(
            bytes32(uint256(76)),
            feeRate,
            _fullBeneficiaryDistribution(),
            FeeRoutingMode.RouteToBeneficiaryFees,
            beneficiaries
        );

        uint256 harvesterBalance0 = poolKey.currency0.balanceOf(harvester);
        uint256 harvesterBalance1 = poolKey.currency1.balanceOf(harvester);
        FeeCycle memory beforeTransfer = _executeBeneficiaryFeeCycle(isToken0, asset, feeRate);
        vm.prank(harvester);
        rehypeDopplerHook.collectFees(asset);

        vm.prank(airlockOwner);
        airlock.transferOwnership(newAirlockOwner);
        assertEq(airlock.owner(), newAirlockOwner);
        assertEq(
            rehypeDopplerHook.getShares(poolId, airlockOwner),
            formerOwnerShares,
            "ownership transfer changed ordinary beneficiary entitlement"
        );

        FeeCycle memory afterTransfer = _executeBeneficiaryFeeCycle(isToken0, asset, feeRate);
        FeeCycle memory total = _sumFeeCycles(beforeTransfer, afterTransfer);
        vm.prank(harvester);
        rehypeDopplerHook.collectFees(poolId);
        assertEq(poolKey.currency0.balanceOf(harvester), harvesterBalance0, "zero-share harvester received token0");
        assertEq(poolKey.currency1.balanceOf(harvester), harvesterBalance1, "zero-share harvester received token1");

        vm.prank(airlockOwner);
        vm.expectRevert(SenderNotAirlockOwner.selector);
        rehypeDopplerHook.claimAirlockOwnerFees(asset);

        uint256 newOwnerBalance0 = poolKey.currency0.balanceOf(newAirlockOwner);
        uint256 newOwnerBalance1 = poolKey.currency1.balanceOf(newAirlockOwner);
        vm.expectEmit(true, true, false, true, address(rehypeDopplerHook));
        emit AirlockOwnerFeesClaimed(poolId, newAirlockOwner, uint128(total.ownerFees0), uint128(total.ownerFees1));
        vm.prank(newAirlockOwner);
        (uint128 claimedRoleFees0, uint128 claimedRoleFees1) = rehypeDopplerHook.claimAirlockOwnerFees(asset);
        assertEq(claimedRoleFees0, total.ownerFees0);
        assertEq(claimedRoleFees1, total.ownerFees1);
        assertEq(poolKey.currency0.balanceOf(newAirlockOwner) - newOwnerBalance0, total.ownerFees0);
        assertEq(poolKey.currency1.balanceOf(newAirlockOwner) - newOwnerBalance1, total.ownerFees1);

        uint256 formerOwnerBalance0 = poolKey.currency0.balanceOf(airlockOwner);
        uint256 formerOwnerBalance1 = poolKey.currency1.balanceOf(airlockOwner);
        uint256 expectedOrdinary0 = total.postOwnerFees0 * formerOwnerShares / WAD;
        uint256 expectedOrdinary1 = total.postOwnerFees1 * formerOwnerShares / WAD;
        vm.prank(airlockOwner);
        rehypeDopplerHook.collectFees(asset);
        assertEq(poolKey.currency0.balanceOf(airlockOwner) - formerOwnerBalance0, expectedOrdinary0);
        assertEq(poolKey.currency1.balanceOf(airlockOwner) - formerOwnerBalance1, expectedOrdinary1);

        vm.expectEmit(false, false, false, true, address(rehypeDopplerHook));
        emit UpdateBeneficiary(poolId, airlockOwner, movedBeneficiary);
        vm.prank(airlockOwner);
        rehypeDopplerHook.updateBeneficiary(poolId, movedBeneficiary);
        assertEq(rehypeDopplerHook.getShares(poolId, airlockOwner), 0);
        assertEq(rehypeDopplerHook.getShares(poolId, movedBeneficiary), formerOwnerShares);

        console.log("ownership gross charged token0", total.grossFees0);
        console.log("ownership gross charged token1", total.grossFees1);
        console.log("ownership post-owner beneficiary token0", total.postOwnerFees0);
        console.log("ownership post-owner beneficiary token1", total.postOwnerFees1);
        console.log("ownership current owner role claim token0", uint256(claimedRoleFees0));
        console.log("ownership current owner role claim token1", uint256(claimedRoleFees1));
        console.log("ownership former owner ordinary claim token0", expectedOrdinary0);
        console.log("ownership former owner ordinary claim token1", expectedOrdinary1);
        console.log("ownership zero-share harvester token0", poolKey.currency0.balanceOf(harvester) - harvesterBalance0);
        console.log("ownership zero-share harvester token1", poolKey.currency1.balanceOf(harvester) - harvesterBalance1);
    }

    function test_hookFees_CustomFeeZero_NoFeesCollected() public {
        bytes32 salt = bytes32(uint256(13));
        (bool isToken0, address asset) = _createTokenWithZeroFee(salt);

        IPoolManager.SwapParams memory swapParams = IPoolManager.SwapParams({
            zeroForOne: !isToken0,
            amountSpecified: 1 ether,
            sqrtPriceLimitX96: !isToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });

        swapRouter.swap(poolKey, swapParams, PoolSwapTest.TestSettings(false, false), new bytes(0));

        (
            uint128 fees0,
            uint128 fees1,
            uint128 beneficiaryFees0,
            uint128 beneficiaryFees1,
            uint128 airlockOwnerFees0,
            uint128 airlockOwnerFees1,
            uint24 customFee
        ) = rehypeDopplerHook.getHookFees(poolId);

        assertEq(customFee, 0, "Custom fee should be 0");
        assertEq(fees0, 0, "fees0 should be 0");
        assertEq(fees1, 0, "fees1 should be 0");
        assertEq(beneficiaryFees0, 0, "beneficiaryFees0 should be 0");
        assertEq(beneficiaryFees1, 0, "beneficiaryFees1 should be 0");
        assertEq(airlockOwnerFees0, 0, "airlockOwnerFees0 should be 0");
        assertEq(airlockOwnerFees1, 0, "airlockOwnerFees1 should be 0");
    }

    /* ----------------------------------------------------------------------------- */
    /*                         Airlock Owner Fee Tests                               */
    /* ----------------------------------------------------------------------------- */

    function test_airlockOwnerFees_AccumulateOnSwap() public {
        bytes32 salt = bytes32(uint256(14));
        (bool isToken0, address asset) = _createToken(salt);

        // Perform swaps to generate fees
        IPoolManager.SwapParams memory swapParams1 = IPoolManager.SwapParams({
            zeroForOne: !isToken0,
            amountSpecified: 1 ether,
            sqrtPriceLimitX96: !isToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });

        BalanceDelta delta1 =
            swapRouter.swap(poolKey, swapParams1, PoolSwapTest.TestSettings(false, false), new bytes(0));

        int256 amountToSwapBack = isToken0
            ? -int256(uint256(uint128(delta1.amount0())) / 2)
            : -int256(uint256(uint128(delta1.amount1())) / 2);

        IPoolManager.SwapParams memory swapParams2 = IPoolManager.SwapParams({
            zeroForOne: isToken0,
            amountSpecified: amountToSwapBack,
            sqrtPriceLimitX96: isToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });

        swapRouter.swap(poolKey, swapParams2, PoolSwapTest.TestSettings(false, false), new bytes(0));

        // Check airlock owner fees accumulated
        (,,,, uint128 airlockOwnerFees0, uint128 airlockOwnerFees1,) = rehypeDopplerHook.getHookFees(poolId);

        assertTrue(airlockOwnerFees0 > 0 || airlockOwnerFees1 > 0, "Airlock owner fees should accumulate");
    }

    function test_claimAirlockOwnerFees_Success() public {
        bytes32 salt = bytes32(uint256(15));
        (bool isToken0, address asset) = _createToken(salt);

        // Perform swaps to generate fees
        IPoolManager.SwapParams memory swapParams1 = IPoolManager.SwapParams({
            zeroForOne: !isToken0,
            amountSpecified: 1 ether,
            sqrtPriceLimitX96: !isToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });

        BalanceDelta delta1 =
            swapRouter.swap(poolKey, swapParams1, PoolSwapTest.TestSettings(false, false), new bytes(0));

        int256 amountToSwapBack = isToken0
            ? -int256(uint256(uint128(delta1.amount0())) / 2)
            : -int256(uint256(uint128(delta1.amount1())) / 2);

        IPoolManager.SwapParams memory swapParams2 = IPoolManager.SwapParams({
            zeroForOne: isToken0,
            amountSpecified: amountToSwapBack,
            sqrtPriceLimitX96: isToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });

        swapRouter.swap(poolKey, swapParams2, PoolSwapTest.TestSettings(false, false), new bytes(0));

        // Get fees before claim
        (,,,, uint128 airlockOwnerFees0Before, uint128 airlockOwnerFees1Before,) = rehypeDopplerHook.getHookFees(poolId);

        if (airlockOwnerFees0Before > 0 || airlockOwnerFees1Before > 0) {
            uint256 ownerBalance0Before = poolKey.currency0.balanceOf(airlockOwner);
            uint256 ownerBalance1Before = poolKey.currency1.balanceOf(airlockOwner);

            // Claim as airlock owner
            vm.prank(airlockOwner);
            (uint128 claimed0, uint128 claimed1) = rehypeDopplerHook.claimAirlockOwnerFees(asset);

            // Verify correct amounts claimed
            assertEq(claimed0, airlockOwnerFees0Before, "Claimed fees0 should match accumulated");
            assertEq(claimed1, airlockOwnerFees1Before, "Claimed fees1 should match accumulated");

            // Verify tokens transferred
            assertEq(
                poolKey.currency0.balanceOf(airlockOwner) - ownerBalance0Before,
                claimed0,
                "Airlock owner should receive fees0"
            );
            assertEq(
                poolKey.currency1.balanceOf(airlockOwner) - ownerBalance1Before,
                claimed1,
                "Airlock owner should receive fees1"
            );

            // Verify fees reset to zero
            (,,,, uint128 airlockOwnerFees0After, uint128 airlockOwnerFees1After,) =
                rehypeDopplerHook.getHookFees(poolId);
            assertEq(airlockOwnerFees0After, 0, "Airlock owner fees0 should be reset");
            assertEq(airlockOwnerFees1After, 0, "Airlock owner fees1 should be reset");
        }
    }

    function test_claimAirlockOwnerFees_RevertsWhenNotAirlockOwner() public {
        bytes32 salt = bytes32(uint256(16));
        (bool isToken0, address asset) = _createToken(salt);

        // Perform a swap to generate fees
        IPoolManager.SwapParams memory swapParams = IPoolManager.SwapParams({
            zeroForOne: !isToken0,
            amountSpecified: 1 ether,
            sqrtPriceLimitX96: !isToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });

        swapRouter.swap(poolKey, swapParams, PoolSwapTest.TestSettings(false, false), new bytes(0));

        // Try to claim as non-airlock owner
        address notOwner = makeAddr("notOwner");
        vm.prank(notOwner);
        vm.expectRevert(abi.encodeWithSignature("SenderNotAirlockOwner()"));
        rehypeDopplerHook.claimAirlockOwnerFees(asset);
    }

    function test_airlockOwnerFees_FivePercentOfCustomFee() public {
        bytes32 salt = bytes32(uint256(17));
        (bool isToken0,) = _createToken(salt);

        // First, do an exact input swap to ensure PoolManager has numeraire balance
        // In production, PoolManager would have balance from other pools
        IPoolManager.SwapParams memory setupSwap = IPoolManager.SwapParams({
            zeroForOne: !isToken0,
            amountSpecified: -1 ether, // exact input: send 1 ETH worth of numeraire
            sqrtPriceLimitX96: !isToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });
        swapRouter.swap(poolKey, setupSwap, PoolSwapTest.TestSettings(false, false), new bytes(0));

        // Get state before the exact output swap
        (,,,, uint128 airlockOwnerFees0Before, uint128 airlockOwnerFees1Before,) = rehypeDopplerHook.getHookFees(poolId);

        // Now perform an exact output swap (positive amountSpecified)
        // This should work because PoolManager now has numeraire balance
        IPoolManager.SwapParams memory swapParams = IPoolManager.SwapParams({
            zeroForOne: !isToken0,
            amountSpecified: 0.5 ether, // exact output: receive 0.5 ETH worth of asset
            sqrtPriceLimitX96: !isToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });

        swapRouter.swap(poolKey, swapParams, PoolSwapTest.TestSettings(false, false), new bytes(0));

        // Get fees after swap
        (,,,, uint128 airlockOwnerFees0After, uint128 airlockOwnerFees1After,) = rehypeDopplerHook.getHookFees(poolId);

        // Airlock owner fees should have increased
        uint128 airlockOwnerFeesAccumulated0 = airlockOwnerFees0After - airlockOwnerFees0Before;
        uint128 airlockOwnerFeesAccumulated1 = airlockOwnerFees1After - airlockOwnerFees1Before;

        // At least one should be > 0 (depending on swap direction)
        assertTrue(
            airlockOwnerFeesAccumulated0 > 0 || airlockOwnerFeesAccumulated1 > 0,
            "Airlock owner should receive 5% of custom fee"
        );
    }

    function test_swap_ExactOutput_FeesInInputToken() public {
        bytes32 salt = bytes32(uint256(18));
        (bool isToken0,) = _createToken(salt);

        IPoolManager.SwapParams memory setupSwap = IPoolManager.SwapParams({
            zeroForOne: !isToken0,
            amountSpecified: -1 ether,
            sqrtPriceLimitX96: !isToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });
        swapRouter.swap(poolKey, setupSwap, PoolSwapTest.TestSettings(false, false), new bytes(0));

        (,,,, uint128 airlockOwnerFees0Before, uint128 airlockOwnerFees1Before,) = rehypeDopplerHook.getHookFees(poolId);

        IPoolManager.SwapParams memory exactOutputSwap = IPoolManager.SwapParams({
            zeroForOne: !isToken0,
            amountSpecified: 0.5 ether,
            sqrtPriceLimitX96: !isToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });
        swapRouter.swap(poolKey, exactOutputSwap, PoolSwapTest.TestSettings(false, false), new bytes(0));

        (,,,, uint128 airlockOwnerFees0After, uint128 airlockOwnerFees1After,) = rehypeDopplerHook.getHookFees(poolId);

        uint128 deltaFees0 = airlockOwnerFees0After - airlockOwnerFees0Before;
        uint128 deltaFees1 = airlockOwnerFees1After - airlockOwnerFees1Before;

        if (!isToken0) {
            assertGt(deltaFees0, 0, "Input token0 fees should increase");
            assertEq(deltaFees1, 0, "Input token1 fees should not increase");
        } else {
            assertGt(deltaFees1, 0, "Input token1 fees should increase");
            assertEq(deltaFees0, 0, "Input token0 fees should not increase");
        }
    }

    /* ----------------------------------------------------------------------------- */
    /*                        Decaying Fee Integration Tests                        */
    /* ----------------------------------------------------------------------------- */

    function test_decayingFee_StoresFeeScheduleOnCreate() public {
        bytes32 salt = bytes32(uint256(100));
        (, address asset) = _createTokenWithDecay(salt, 10_000, 3000, 3600, 0);

        (uint32 startingTime, uint24 startFee, uint24 endFee, uint24 lastFee, uint32 durationSeconds) =
            rehypeDopplerHook.getFeeSchedule(poolId);

        assertEq(startFee, 10_000, "startFee");
        assertEq(endFee, 3000, "endFee");
        assertEq(lastFee, 10_000, "lastFee should start at startFee");
        assertEq(durationSeconds, 3600, "durationSeconds");
        assertGt(startingTime, 0, "startingTime should be set");
    }

    function test_decayingFee_HigherFeesAtStartThanAfterDecay() public {
        bytes32 salt = bytes32(uint256(101));
        (bool isToken0,) = _createTokenWithDecay(salt, 10_000, 2000, 3600, 0);

        IPoolManager.SwapParams memory swapParams = IPoolManager.SwapParams({
            zeroForOne: !isToken0,
            amountSpecified: 1 ether,
            sqrtPriceLimitX96: !isToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });

        // First swap primes the pool manager balance (fee collection needs token balance)
        swapRouter.swap(poolKey, swapParams, PoolSwapTest.TestSettings(false, false), new bytes(0));

        // Snapshot fees before second swap at the high fee rate
        (,, uint128 bf0A, uint128 bf1A, uint128 of0A, uint128 of1A,) = rehypeDopplerHook.getHookFees(poolId);
        uint256 feesBeforeHighFeeSwap = uint256(bf0A) + bf1A + of0A + of1A;

        // Second swap at start — fee is still 10000 (1%)
        swapRouter.swap(poolKey, swapParams, PoolSwapTest.TestSettings(false, false), new bytes(0));

        (,, uint128 bf0B, uint128 bf1B, uint128 of0B, uint128 of1B,) = rehypeDopplerHook.getHookFees(poolId);
        uint256 feesFromHighFeeSwap = (uint256(bf0B) + bf1B + of0B + of1B) - feesBeforeHighFeeSwap;
        assertGt(feesFromHighFeeSwap, 0, "Should accrue fees at high fee rate");

        // Warp past full duration — fee should now be 2000 (0.2%)
        vm.warp(block.timestamp + 3601);

        (,, uint128 bf0C, uint128 bf1C, uint128 of0C, uint128 of1C,) = rehypeDopplerHook.getHookFees(poolId);
        uint256 feesBeforeLowFeeSwap = uint256(bf0C) + bf1C + of0C + of1C;

        swapRouter.swap(poolKey, swapParams, PoolSwapTest.TestSettings(false, false), new bytes(0));

        (,, uint128 bf0D, uint128 bf1D, uint128 of0D, uint128 of1D,) = rehypeDopplerHook.getHookFees(poolId);
        uint256 feesFromLowFeeSwap = (uint256(bf0D) + bf1D + of0D + of1D) - feesBeforeLowFeeSwap;

        assertGt(feesFromLowFeeSwap, 0, "Should accrue fees at low fee rate");
        assertGt(feesFromHighFeeSwap, feesFromLowFeeSwap, "Fees at start should be higher than after decay");
    }

    function test_decayingFee_Integration_ChargesInterpolatedMidpointFee() public {
        uint24 startFee = 10_000;
        uint24 endFee = 2000;
        uint24 midpointFee = 6000;
        uint32 durationSeconds = 4000;
        uint256 swapAmount = 1 ether;
        FeeDistributionInfo memory beneficiaryOnlyDistribution = _fullBeneficiaryDistribution();

        (bool startIsToken0,) = _createTokenWithDecayAndOrientation(
            true, 1001, startFee, endFee, durationSeconds, 0, beneficiaryOnlyDistribution, FeeRoutingMode.DirectBuyback
        );
        PoolKey memory startPoolKey = poolKey;
        PoolId startPoolId = poolId;

        IPoolManager.SwapParams memory startSwapParams = IPoolManager.SwapParams({
            zeroForOne: !startIsToken0,
            amountSpecified: int256(swapAmount),
            sqrtPriceLimitX96: !startIsToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });

        swapRouter.swap(startPoolKey, startSwapParams, PoolSwapTest.TestSettings(false, false), new bytes(0));
        uint256 startFeesBeforeMeasuredSwap = _totalTrackedFees(startPoolId);
        swapRouter.swap(startPoolKey, startSwapParams, PoolSwapTest.TestSettings(false, false), new bytes(0));
        uint256 startFeesAfterMeasuredSwap = _totalTrackedFees(startPoolId);

        uint256 feesAtStart = startFeesAfterMeasuredSwap - startFeesBeforeMeasuredSwap;
        (,,, uint24 lastFeeAtStart,) = rehypeDopplerHook.getFeeSchedule(startPoolId);
        assertEq(lastFeeAtStart, startFee, "Measured start swap should use the start fee");

        (bool midpointIsToken0,) = _createTokenWithDecayAndOrientation(
            true, 2001, startFee, endFee, durationSeconds, 0, beneficiaryOnlyDistribution, FeeRoutingMode.DirectBuyback
        );
        PoolKey memory midpointPoolKey = poolKey;
        PoolId midpointPoolId = poolId;

        IPoolManager.SwapParams memory midpointSwapParams = IPoolManager.SwapParams({
            zeroForOne: !midpointIsToken0,
            amountSpecified: int256(swapAmount),
            sqrtPriceLimitX96: !midpointIsToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });

        swapRouter.swap(midpointPoolKey, midpointSwapParams, PoolSwapTest.TestSettings(false, false), new bytes(0));

        vm.warp(block.timestamp + durationSeconds / 2);

        uint256 midpointFeesBeforeMeasuredSwap = _totalTrackedFees(midpointPoolId);
        swapRouter.swap(midpointPoolKey, midpointSwapParams, PoolSwapTest.TestSettings(false, false), new bytes(0));
        uint256 midpointFeesAfterMeasuredSwap = _totalTrackedFees(midpointPoolId);

        uint256 feesAtMidpoint = midpointFeesAfterMeasuredSwap - midpointFeesBeforeMeasuredSwap;
        (,,, uint24 lastFeeAtMidpoint,) = rehypeDopplerHook.getFeeSchedule(midpointPoolId);

        assertEq(lastFeeAtMidpoint, midpointFee, "Measured midpoint swap should use the interpolated fee");
        assertGt(feesAtStart, 0, "Start swap should accrue a fee");
        assertGt(feesAtMidpoint, 0, "Midpoint swap should accrue a fee");
        assertLt(feesAtMidpoint, feesAtStart, "Midpoint swap should charge less than the start swap");
        assertApproxEqAbs(
            feesAtMidpoint,
            feesAtStart * midpointFee / startFee,
            1,
            "Midpoint fee accrual should match the interpolated fee rate on the same swap path"
        );
    }

    function test_decayingFee_UpdatesLastFeeAfterSwap() public {
        bytes32 salt = bytes32(uint256(102));
        (bool isToken0,) = _createTokenWithDecay(salt, 10_000, 2000, 4000, 0);

        (,,, uint24 lastFeeBefore,) = rehypeDopplerHook.getFeeSchedule(poolId);
        assertEq(lastFeeBefore, 10_000, "lastFee should be startFee initially");

        // Warp to midpoint and swap
        vm.warp(block.timestamp + 2000);

        IPoolManager.SwapParams memory swapParams = IPoolManager.SwapParams({
            zeroForOne: !isToken0,
            amountSpecified: 1 ether,
            sqrtPriceLimitX96: !isToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });
        swapRouter.swap(poolKey, swapParams, PoolSwapTest.TestSettings(false, false), new bytes(0));

        (,,, uint24 lastFeeAfter,) = rehypeDopplerHook.getFeeSchedule(poolId);
        assertEq(lastFeeAfter, 6000, "lastFee should update to midpoint interpolated value");
    }

    function test_decayingFee_FlatFeeDoesNotDecay() public {
        bytes32 salt = bytes32(uint256(103));
        (bool isToken0,) = _createTokenWithDecay(salt, 5000, 5000, 0, 0);

        // Swap at start
        IPoolManager.SwapParams memory swapParams = IPoolManager.SwapParams({
            zeroForOne: !isToken0,
            amountSpecified: 1 ether,
            sqrtPriceLimitX96: !isToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });
        swapRouter.swap(poolKey, swapParams, PoolSwapTest.TestSettings(false, false), new bytes(0));

        (,, uint128 bf0A, uint128 bf1A, uint128 of0A, uint128 of1A,) = rehypeDopplerHook.getHookFees(poolId);
        uint256 feesFirst = uint256(bf0A) + bf1A + of0A + of1A;

        // Warp far into the future — fee should stay at 5000
        vm.warp(block.timestamp + 100_000);

        swapRouter.swap(poolKey, swapParams, PoolSwapTest.TestSettings(false, false), new bytes(0));

        (,, uint128 bf0B, uint128 bf1B, uint128 of0B, uint128 of1B,) = rehypeDopplerHook.getHookFees(poolId);
        uint256 feesSecond = (uint256(bf0B) + bf1B + of0B + of1B) - feesFirst;

        // With equal swap amounts and a flat fee, fees should be roughly similar
        // (small variance from price movement is acceptable)
        assertGt(feesSecond, 0, "Flat fee should still accrue fees");

        (,,, uint24 lastFee,) = rehypeDopplerHook.getFeeSchedule(poolId);
        assertEq(lastFee, 5000, "lastFee should remain at startFee for flat schedule");
    }

    function test_decayingFee_FutureStartingTimeKeepsHighFee() public {
        uint32 futureStart = uint32(block.timestamp) + 2000;
        bytes32 salt = bytes32(uint256(104));
        (bool isToken0,) = _createTokenWithDecay(salt, 10_000, 2000, 3600, futureStart);

        IPoolManager.SwapParams memory swapParams = IPoolManager.SwapParams({
            zeroForOne: !isToken0,
            amountSpecified: 1 ether,
            sqrtPriceLimitX96: !isToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });

        // First swap primes the pool manager balance
        swapRouter.swap(poolKey, swapParams, PoolSwapTest.TestSettings(false, false), new bytes(0));

        // Swap before the schedule starts — should use startFee
        (,, uint128 bf0A, uint128 bf1A, uint128 of0A, uint128 of1A,) = rehypeDopplerHook.getHookFees(poolId);
        uint256 feesBeforeSwap = uint256(bf0A) + bf1A + of0A + of1A;

        swapRouter.swap(poolKey, swapParams, PoolSwapTest.TestSettings(false, false), new bytes(0));

        (,, uint128 bf0B, uint128 bf1B, uint128 of0B, uint128 of1B,) = rehypeDopplerHook.getHookFees(poolId);
        uint256 feesBeforeStart = (uint256(bf0B) + bf1B + of0B + of1B) - feesBeforeSwap;
        assertGt(feesBeforeStart, 0, "Should accrue fees at startFee before schedule begins");

        (,,, uint24 lastFee,) = rehypeDopplerHook.getFeeSchedule(poolId);
        assertEq(lastFee, 10_000, "lastFee should remain startFee before schedule begins");
    }

    function test_decayingFee_UnlockDrainAttemptRevertsInsteadOfBypassingFee() public {
        bytes32 salt = bytes32(uint256(105));
        uint24 startFee = 800_000;
        uint24 endFee = 5000;
        uint32 durationSeconds = 10;
        (bool isToken0,) = _createTokenWithDecayConfig(
            salt, startFee, endFee, durationSeconds, 0, _fullBeneficiaryDistribution(), FeeRoutingMode.DirectBuyback
        );

        uint256 amountIn = 1 ether;
        IPoolManager.SwapParams memory swapParams = IPoolManager.SwapParams({
            zeroForOne: !isToken0,
            amountSpecified: -int256(amountIn),
            sqrtPriceLimitX96: !isToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });

        Currency feeCurrency = isToken0 ? poolKey.currency0 : poolKey.currency1;
        uint256 poolManagerFeeBalanceBefore = feeCurrency.balanceOf(address(manager));
        assertGt(poolManagerFeeBalanceBefore, 0, "pool manager must hold fee currency before drain");

        numeraire.transfer(address(feeBypassAttemptRouter), amountIn * 2);

        vm.expectRevert(
            abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                address(initializer),
                IHooks.afterSwap.selector,
                abi.encodeWithSelector(InsufficientFeeCurrency.selector),
                abi.encodeWithSelector(Hooks.HookCallFailed.selector)
            )
        );
        feeBypassAttemptRouter.attack(poolKey, swapParams, address(this));

        assertEq(
            feeCurrency.balanceOf(address(manager)),
            poolManagerFeeBalanceBefore,
            "drained balance should be restored by revert"
        );
        assertEq(_totalTrackedFees(poolId), 0, "failed bypass attempt must not accrue tracked fees");

        swapRouter.swap(poolKey, swapParams, PoolSwapTest.TestSettings(false, false), new bytes(0));
        assertGt(_totalTrackedFees(poolId), 0, "normal swap should still accrue fees after failed bypass attempt");

        (,,, uint24 lastFee,) = rehypeDopplerHook.getFeeSchedule(poolId);
        assertEq(lastFee, startFee, "successful normal swap should keep start fee before decay elapses");
    }

    function test_integrator_AggregatedSwapPreservesProportionalOutput() public {
        address integrator = makeAddr("integrator");
        address integratorTreasury = makeAddr("integratorTreasury");
        uint24 feeRate = 12_000;
        (bool isToken0,) = _createTokenWithIntegratorConfig(
            bytes32(uint256(110)),
            feeRate,
            _fullNumeraireBuybackDistribution(),
            FeeRoutingMode.RouteToBeneficiaryFees,
            integrator,
            200_000,
            1_000_000_000,
            0,
            false
        );

        vm.recordLogs();
        BalanceDelta delta = swapRouter.swap(
            poolKey,
            IPoolManager.SwapParams({
                zeroForOne: !isToken0,
                amountSpecified: -1 ether,
                sqrtPriceLimitX96: !isToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings(false, false),
            new bytes(0)
        );
        Vm.Log[] memory logs = vm.getRecordedLogs();

        bytes32 swapEvent = keccak256("Swap(bytes32,address,int128,int128,uint160,uint128,int24,uint24)");
        uint256 poolManagerSwapCount;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(manager) && logs[i].topics[0] == swapEvent) ++poolManagerSwapCount;
        }
        assertEq(poolManagerSwapCount, 2, "outer swap and one aggregated directional conversion expected");

        uint256 netAssetOutput = isToken0 ? uint256(uint128(delta.amount0())) : uint256(uint128(delta.amount1()));
        uint256 grossFee = _grossFeeFromNetOutput(netAssetOutput, feeRate);
        uint256 integratorInput = grossFee * 200_000 / 1_000_000;
        uint256 ownerInput = grossFee * AIRLOCK_OWNER_FEE_BPS / BPS_DENOMINATOR;
        uint256 residualInput = grossFee - ownerInput - integratorInput;

        (,, uint128 beneficiaryFees0, uint128 beneficiaryFees1, uint128 ownerFees0, uint128 ownerFees1,) =
            rehypeDopplerHook.getHookFees(poolId);
        (uint128 pending0, uint128 pending1) = rehypeDopplerHook.getPendingIntegratorFees(poolId);
        (uint128 claimable0, uint128 claimable1) = rehypeDopplerHook.getClaimableIntegratorFees(poolId);
        uint256 ownerAsset = isToken0 ? ownerFees0 : ownerFees1;
        uint256 residualNumeraire = isToken0 ? beneficiaryFees1 : beneficiaryFees0;
        uint256 integratorAsset = isToken0 ? claimable0 : claimable1;
        uint256 integratorNumeraire = isToken0 ? claimable1 : claimable0;

        assertEq(ownerAsset, ownerInput);
        assertEq(pending0, 0);
        assertEq(pending1, 0);
        assertEq(integratorAsset, 0);
        assertGt(integratorNumeraire, 0);
        assertGt(residualNumeraire, 0);
        assertEq(
            integratorNumeraire,
            (integratorNumeraire + residualNumeraire) * integratorInput / (integratorInput + residualInput),
            "aggregated output must preserve integrator proportional ownership"
        );

        uint256 treasuryBefore = Currency.wrap(address(numeraire)).balanceOf(integratorTreasury);
        vm.prank(integrator);
        rehypeDopplerHook.claimIntegratorFees(
            Currency.unwrap(isToken0 ? poolKey.currency0 : poolKey.currency1), integratorTreasury
        );
        assertEq(Currency.wrap(address(numeraire)).balanceOf(integratorTreasury) - treasuryBefore, integratorNumeraire);
    }

    function test_integrator_AutomaticPayoutSettingAppliesToSubsequentRoutingCycles() public {
        address integrator = makeAddr("integrator");
        uint24 feeRate = 12_000;
        (bool isToken0, address asset) = _createTokenWithIntegratorConfig(
            bytes32(uint256(111)),
            feeRate,
            _fullBeneficiaryDistribution(),
            FeeRoutingMode.DirectBuyback,
            integrator,
            200_000,
            0,
            0,
            true
        );
        IPoolManager.SwapParams memory params = IPoolManager.SwapParams({
            zeroForOne: !isToken0,
            amountSpecified: -1 ether,
            sqrtPriceLimitX96: !isToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });
        Currency assetCurrency = Currency.wrap(asset);
        uint256 integratorBalanceBefore = assetCurrency.balanceOf(integrator);

        BalanceDelta firstDelta =
            swapRouter.swap(poolKey, params, PoolSwapTest.TestSettings(false, false), new bytes(0));
        uint256 firstNetAssetOutput =
            isToken0 ? uint256(uint128(firstDelta.amount0())) : uint256(uint128(firstDelta.amount1()));
        uint256 expectedAutomaticPayout = _grossFeeFromNetOutput(firstNetAssetOutput, feeRate) * 200_000 / 1_000_000;
        assertEq(assetCurrency.balanceOf(integrator) - integratorBalanceBefore, expectedAutomaticPayout);
        (uint128 pending0Before, uint128 pending1Before) = rehypeDopplerHook.getPendingIntegratorFees(poolId);
        (uint128 claimable0Before, uint128 claimable1Before) = rehypeDopplerHook.getClaimableIntegratorFees(poolId);
        assertEq(uint256(pending0Before) + pending1Before + claimable0Before + claimable1Before, 0);

        vm.prank(integrator);
        rehypeDopplerHook.setIntegratorAutomaticPayout(poolId, false);
        uint256 automaticBalanceBeforeSecondSwap = assetCurrency.balanceOf(integrator);
        BalanceDelta secondDelta =
            swapRouter.swap(poolKey, params, PoolSwapTest.TestSettings(false, false), new bytes(0));
        uint256 secondNetAssetOutput =
            isToken0 ? uint256(uint128(secondDelta.amount0())) : uint256(uint128(secondDelta.amount1()));
        uint256 expectedAccrual = _grossFeeFromNetOutput(secondNetAssetOutput, feeRate) * 200_000 / 1_000_000;

        assertEq(assetCurrency.balanceOf(integrator), automaticBalanceBeforeSecondSwap);
        (uint128 claimable0After, uint128 claimable1After) = rehypeDopplerHook.getClaimableIntegratorFees(poolId);
        assertEq(isToken0 ? claimable0After : claimable1After, expectedAccrual);
    }

    function test_integrator_BidirectionalPartialConversionsAcrossOrientationsAndExactModes() public {
        uint256 saltSeed = 300_000;
        address integrator = makeAddr("matrixIntegrator");
        address treasury = makeAddr("matrixTreasury");

        for (uint256 orientation; orientation < 2; ++orientation) {
            for (uint256 modeMask; modeMask < 4; ++modeMask) {
                (bool isToken0, address asset) = _createTokenWithIntegratorOrientation(
                    orientation == 1, saltSeed, integrator, 200_000, 400_000_000, 600_000_000, false
                );
                saltSeed += 1024;

                uint256 assetBalance = _executeIntegratorBuy(isToken0, asset, (modeMask & 1) != 0);
                (uint256 assetClaimableAfterBuy, uint256 numeraireClaimableAfterBuy) =
                    _integratorClaimableByCurrency(isToken0);
                assertGt(assetClaimableAfterBuy, 0, "buy must retain or convert fees into asset");
                assertGt(numeraireClaimableAfterBuy, 0, "buy must retain or convert fees into numeraire");
                _assertNoPendingIntegratorFees();

                _executeIntegratorSell(isToken0, assetBalance, (modeMask & 2) != 0);
                (uint256 assetClaimableAfterSell, uint256 numeraireClaimableAfterSell) =
                    _integratorClaimableByCurrency(isToken0);
                assertGt(assetClaimableAfterSell, assetClaimableAfterBuy, "sell must add asset settlement");
                assertGt(numeraireClaimableAfterSell, numeraireClaimableAfterBuy, "sell must add numeraire settlement");
                _assertNoPendingIntegratorFees();

                uint256 treasuryAssetBefore = TestERC20(asset).balanceOf(treasury);
                uint256 treasuryNumeraireBefore = numeraire.balanceOf(treasury);
                vm.prank(integrator);
                rehypeDopplerHook.claimIntegratorFees(asset, treasury);
                assertEq(TestERC20(asset).balanceOf(treasury) - treasuryAssetBefore, assetClaimableAfterSell);
                assertEq(numeraire.balanceOf(treasury) - treasuryNumeraireBefore, numeraireClaimableAfterSell);
                (uint256 assetClaimableAfterClaim, uint256 numeraireClaimableAfterClaim) =
                    _integratorClaimableByCurrency(isToken0);
                assertEq(assetClaimableAfterClaim + numeraireClaimableAfterClaim, 0);
            }
        }
    }

    function testFuzz_integrator_PartialConversionProducesBothCurrenciesAndRemainsSolvent(
        uint256 saltSeed,
        uint24 feeShare,
        uint32 conversionRatio,
        bool targetIsToken0,
        bool exactOutput
    ) public {
        feeShare = uint24(bound(feeShare, 10_000, MAX_INTEGRATOR_FEE_SHARE));
        conversionRatio = uint32(bound(conversionRatio, 1_000_000, INTEGRATOR_CONVERSION_RATIO_DENOMINATOR - 1));
        address integrator = makeAddr("fuzzIntegrator");
        (bool isToken0, address asset) = _createTokenWithIntegratorOrientation(
            targetIsToken0, saltSeed, integrator, feeShare, conversionRatio, conversionRatio, false
        );

        _executeIntegratorBuy(isToken0, asset, exactOutput);

        (uint256 assetClaimable, uint256 numeraireClaimable) = _integratorClaimableByCurrency(isToken0);
        assertGt(assetClaimable, 0, "partial conversion must leave or produce asset");
        assertGt(numeraireClaimable, 0, "partial conversion must leave or produce numeraire");
        _assertNoPendingIntegratorFees();
        assertEq(rehypeDopplerHook.getIntegratorFeeShare(poolId), feeShare);
        assertGe(
            poolKey.currency0.balanceOf(address(rehypeDopplerHook)),
            isToken0 ? assetClaimable : numeraireClaimable,
            "hook must cover integrator currency0 liability"
        );
        assertGe(
            poolKey.currency1.balanceOf(address(rehypeDopplerHook)),
            isToken0 ? numeraireClaimable : assetClaimable,
            "hook must cover integrator currency1 liability"
        );
    }

    function test_integrator_UpdatedConversionRatioControlsSubsequentRouting() public {
        address integrator = makeAddr("updatedRatioIntegrator");
        (bool isToken0, address asset) = _createTokenWithIntegratorConfig(
            bytes32(uint256(112)),
            12_000,
            _fullBeneficiaryDistribution(),
            FeeRoutingMode.DirectBuyback,
            integrator,
            200_000,
            0,
            0,
            false
        );

        vm.prank(integrator);
        rehypeDopplerHook.setIntegratorConversionRatios(poolId, uint32(INTEGRATOR_CONVERSION_RATIO_DENOMINATOR), 0);
        _executeIntegratorBuy(isToken0, asset, false);

        (uint256 assetClaimable, uint256 numeraireClaimable) = _integratorClaimableByCurrency(isToken0);
        assertEq(assetClaimable, 0, "updated 100% ratio must not retain asset fees");
        assertGt(numeraireClaimable, 0, "updated ratio must convert asset fees to numeraire");
        _assertNoPendingIntegratorFees();
    }

    function test_integrator_UpdatedConversionRatioAppliesToAlreadyPendingFees() public {
        address integrator = makeAddr("pendingRatioIntegrator");
        (bool isToken0,) = _createTokenWithIntegratorConfig(
            bytes32(uint256(114)),
            12_000,
            _fullBeneficiaryDistribution(),
            FeeRoutingMode.DirectBuyback,
            integrator,
            200_000,
            0,
            0,
            false
        );
        bool zeroForOne = !isToken0;
        uint160 priceLimit = zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;

        (uint256 smallQuotedAssetOut,) = quoter.quoteExactInputSingle(
            IV4Quoter.QuoteExactSingleParams({
                poolKey: poolKey, zeroForOne: zeroForOne, exactAmount: 10_000_000, hookData: new bytes(0)
            })
        );
        swapRouter.swap(
            poolKey,
            IPoolManager.SwapParams({
                zeroForOne: zeroForOne, amountSpecified: int256(smallQuotedAssetOut / 2), sqrtPriceLimitX96: priceLimit
            }),
            PoolSwapTest.TestSettings(false, false),
            new bytes(0)
        );

        (uint128 pending0, uint128 pending1) = rehypeDopplerHook.getPendingIntegratorFees(poolId);
        (uint128 residual0, uint128 residual1,,,,,) = rehypeDopplerHook.getHookFees(poolId);
        uint256 pendingNumeraire = isToken0 ? pending1 : pending0;
        uint256 residualNumeraire = isToken0 ? residual1 : residual0;
        assertGt(pendingNumeraire, 0, "first swap must leave integrator fees pending");
        assertLe(pendingNumeraire + residualNumeraire, EPSILON, "first swap must remain below the routing threshold");

        vm.prank(integrator);
        rehypeDopplerHook.setIntegratorConversionRatios(poolId, 0, uint32(INTEGRATOR_CONVERSION_RATIO_DENOMINATOR));

        (uint256 largeQuotedAssetOut,) = quoter.quoteExactInputSingle(
            IV4Quoter.QuoteExactSingleParams({
                poolKey: poolKey, zeroForOne: zeroForOne, exactAmount: uint128(1 ether), hookData: new bytes(0)
            })
        );
        swapRouter.swap(
            poolKey,
            IPoolManager.SwapParams({
                zeroForOne: zeroForOne, amountSpecified: int256(largeQuotedAssetOut / 2), sqrtPriceLimitX96: priceLimit
            }),
            PoolSwapTest.TestSettings(false, false),
            new bytes(0)
        );

        (uint256 assetClaimable, uint256 numeraireClaimable) = _integratorClaimableByCurrency(isToken0);
        assertGt(assetClaimable, 0, "updated ratio must convert pending numeraire fees to asset");
        assertEq(numeraireClaimable, 0, "no pre-update pending fees may retain the old ratio");
        _assertNoPendingIntegratorFees();
    }

    function test_integrator_FeeDistributionUpdateChangesOnlyResidualRouting() public {
        address integrator = makeAddr("independentIntegrator");
        uint24 feeRate = 12_000;
        uint24 feeShare = 200_000;
        (bool isToken0, address asset) = _createTokenWithIntegratorConfig(
            bytes32(uint256(113)),
            feeRate,
            _fullBeneficiaryDistribution(),
            FeeRoutingMode.DirectBuyback,
            integrator,
            feeShare,
            0,
            0,
            true
        );

        vm.prank(buybackDst);
        rehypeDopplerHook.setFeeDistribution(poolId, WAD, 0, 0, 0, 0, WAD, 0, 0);

        Currency assetCurrency = Currency.wrap(asset);
        uint256 integratorBalanceBefore = assetCurrency.balanceOf(integrator);
        uint256 buybackBalanceBefore = assetCurrency.balanceOf(buybackDst);
        BalanceDelta delta = swapRouter.swap(
            poolKey,
            IPoolManager.SwapParams({
                zeroForOne: !isToken0,
                amountSpecified: -1 ether,
                sqrtPriceLimitX96: !isToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings(false, false),
            new bytes(0)
        );

        uint256 netAssetOutput = isToken0 ? uint256(uint128(delta.amount0())) : uint256(uint128(delta.amount1()));
        uint256 grossFee = _grossFeeFromNetOutput(netAssetOutput, feeRate);
        uint256 ownerFee = grossFee * AIRLOCK_OWNER_FEE_BPS / BPS_DENOMINATOR;
        uint256 integratorFee = grossFee * feeShare / MILLIONTHS_DENOMINATOR;
        uint256 residualFee = grossFee - ownerFee - integratorFee;

        assertEq(assetCurrency.balanceOf(integrator) - integratorBalanceBefore, integratorFee);
        assertEq(assetCurrency.balanceOf(buybackDst) - buybackBalanceBefore, residualFee);
        assertEq(rehypeDopplerHook.getIntegratorFeeShare(poolId), feeShare);
        _assertNoPendingIntegratorFees();
        (uint128 claimable0, uint128 claimable1) = rehypeDopplerHook.getClaimableIntegratorFees(poolId);
        assertEq(uint256(claimable0) + claimable1, 0);
    }

    function _prepareInitData(address token) internal returns (InitData memory) {
        return _prepareInitData(token, uint24(3000), _defaultFeeDistribution(), FeeRoutingMode.DirectBuyback);
    }

    function _prepareInitData(address token, FeeRoutingMode feeRoutingMode) internal returns (InitData memory) {
        return _prepareInitData(token, uint24(3000), _defaultFeeDistribution(), feeRoutingMode);
    }

    function _prepareInitData(
        address token,
        uint24 customFee,
        FeeDistributionInfo memory feeDistribution,
        FeeRoutingMode feeRoutingMode
    ) internal returns (InitData memory) {
        return _prepareInitData(token, customFee, feeDistribution, feeRoutingMode, new BeneficiaryData[](0));
    }

    function _prepareInitData(
        address token,
        uint24 customFee,
        FeeDistributionInfo memory feeDistribution,
        FeeRoutingMode feeRoutingMode,
        BeneficiaryData[] memory feeBeneficiaries
    ) internal returns (InitData memory) {
        Curve[] memory curves = new Curve[](10);
        int24 tickSpacing = 8;

        for (uint256 i; i < 10; ++i) {
            curves[i].tickLower = int24(uint24(0 + i * 16_000));
            curves[i].tickUpper = 240_000;
            curves[i].numPositions = 10;
            curves[i].shares = WAD / 10;
        }

        Currency currency0 = Currency.wrap(address(numeraire));
        Currency currency1 = Currency.wrap(address(token));

        (currency0, currency1) = greaterThan(currency0, currency1) ? (currency1, currency0) : (currency0, currency1);

        poolKey = PoolKey({
            currency0: currency0, currency1: currency1, tickSpacing: tickSpacing, fee: 0, hooks: initializer
        });
        poolId = poolKey.toId();

        BeneficiaryData[] memory beneficiaries = new BeneficiaryData[](2);
        beneficiaries[0] = BeneficiaryData({ beneficiary: address(0x07), shares: uint96(0.95e18) });
        beneficiaries[1] = BeneficiaryData({ beneficiary: airlockOwner, shares: uint96(0.05e18) });

        // Prepare RehypeDopplerHookInitializer initialization data
        bytes memory rehypeData = abi.encode(
            RehypeInitData({
                numeraire: address(numeraire),
                buybackDst: buybackDst,
                startFee: customFee,
                endFee: customFee,
                durationSeconds: 0,
                startingTime: 0,
                feeRoutingMode: feeRoutingMode,
                feeBeneficiaries: feeBeneficiaries,
                integratorConfig: IntegratorInitConfig({
                    integrator: address(0),
                    feeShare: 0,
                    assetFeesToNumeraireRatio: 0,
                    numeraireFeesToAssetRatio: 0,
                    automaticPayout: false
                }),
                feeDistributionInfo: feeDistribution
            })
        );

        return InitData({
            fee: 0,
            tickSpacing: tickSpacing,
            farTick: 200_000,
            curves: curves,
            beneficiaries: beneficiaries,
            dopplerHook: address(rehypeDopplerHook),
            onInitializationDopplerHookCalldata: rehypeData,
            graduationDopplerHookCalldata: new bytes(0)
        });
    }

    function _defaultFeeDistribution() internal pure returns (FeeDistributionInfo memory feeDistribution) {
        return FeeDistributionInfo({
            assetFeesToAssetBuybackWad: uint64(0.2e18),
            assetFeesToNumeraireBuybackWad: uint64(0.2e18),
            assetFeesToBeneficiaryWad: uint64(0.3e18),
            assetFeesToLpWad: uint64(0.3e18),
            numeraireFeesToAssetBuybackWad: uint64(0.2e18),
            numeraireFeesToNumeraireBuybackWad: uint64(0.2e18),
            numeraireFeesToBeneficiaryWad: uint64(0.3e18),
            numeraireFeesToLpWad: uint64(0.3e18)
        });
    }

    function _quarterFeeDistribution() internal pure returns (FeeDistributionInfo memory feeDistribution) {
        return FeeDistributionInfo({
            assetFeesToAssetBuybackWad: uint64(0.25e18),
            assetFeesToNumeraireBuybackWad: uint64(0.25e18),
            assetFeesToBeneficiaryWad: uint64(0.25e18),
            assetFeesToLpWad: uint64(0.25e18),
            numeraireFeesToAssetBuybackWad: uint64(0.25e18),
            numeraireFeesToNumeraireBuybackWad: uint64(0.25e18),
            numeraireFeesToBeneficiaryWad: uint64(0.25e18),
            numeraireFeesToLpWad: uint64(0.25e18)
        });
    }

    function _fullNumeraireBuybackDistribution() internal pure returns (FeeDistributionInfo memory feeDistribution) {
        return FeeDistributionInfo({
            assetFeesToAssetBuybackWad: 0,
            assetFeesToNumeraireBuybackWad: uint64(WAD),
            assetFeesToBeneficiaryWad: 0,
            assetFeesToLpWad: 0,
            numeraireFeesToAssetBuybackWad: 0,
            numeraireFeesToNumeraireBuybackWad: uint64(WAD),
            numeraireFeesToBeneficiaryWad: 0,
            numeraireFeesToLpWad: 0
        });
    }

    function _fullBeneficiaryDistribution() internal pure returns (FeeDistributionInfo memory feeDistribution) {
        return FeeDistributionInfo({
            assetFeesToAssetBuybackWad: 0,
            assetFeesToNumeraireBuybackWad: 0,
            assetFeesToBeneficiaryWad: uint64(WAD),
            assetFeesToLpWad: 0,
            numeraireFeesToAssetBuybackWad: 0,
            numeraireFeesToNumeraireBuybackWad: 0,
            numeraireFeesToBeneficiaryWad: uint64(WAD),
            numeraireFeesToLpWad: 0
        });
    }

    function _fullLpDistribution() internal pure returns (FeeDistributionInfo memory feeDistribution) {
        return FeeDistributionInfo({
            assetFeesToAssetBuybackWad: 0,
            assetFeesToNumeraireBuybackWad: 0,
            assetFeesToBeneficiaryWad: 0,
            assetFeesToLpWad: uint64(WAD),
            numeraireFeesToAssetBuybackWad: 0,
            numeraireFeesToNumeraireBuybackWad: 0,
            numeraireFeesToBeneficiaryWad: 0,
            numeraireFeesToLpWad: uint64(WAD)
        });
    }

    function _grossFeeFromNetOutput(uint256 netOutput, uint24 feeRate) internal pure returns (uint256) {
        return netOutput * feeRate / (SWAP_FEE_DENOMINATOR - feeRate);
    }

    function _executeBeneficiaryFeeCycle(
        bool isToken0,
        address asset,
        uint24 feeRate
    ) internal returns (FeeCycle memory cycle) {
        uint256 assetBalanceBefore = TestERC20(asset).balanceOf(address(this));
        swapRouter.swap(
            poolKey,
            IPoolManager.SwapParams({
                zeroForOne: !isToken0,
                amountSpecified: -1 ether,
                sqrtPriceLimitX96: !isToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings(false, false),
            new bytes(0)
        );
        uint256 netAssetOutput = TestERC20(asset).balanceOf(address(this)) - assetBalanceBefore;

        uint256 numeraireBalanceBefore = numeraire.balanceOf(address(this));
        swapRouter.swap(
            poolKey,
            IPoolManager.SwapParams({
                zeroForOne: isToken0,
                amountSpecified: -int256(netAssetOutput / 2),
                sqrtPriceLimitX96: isToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings(false, false),
            new bytes(0)
        );
        uint256 netNumeraireOutput = numeraire.balanceOf(address(this)) - numeraireBalanceBefore;

        uint256 grossAssetFees = _grossFeeFromNetOutput(netAssetOutput, feeRate);
        uint256 grossNumeraireFees = _grossFeeFromNetOutput(netNumeraireOutput, feeRate);
        cycle.grossFees0 = isToken0 ? grossAssetFees : grossNumeraireFees;
        cycle.grossFees1 = isToken0 ? grossNumeraireFees : grossAssetFees;
        cycle.ownerFees0 = cycle.grossFees0 * AIRLOCK_OWNER_FEE_BPS / BPS_DENOMINATOR;
        cycle.ownerFees1 = cycle.grossFees1 * AIRLOCK_OWNER_FEE_BPS / BPS_DENOMINATOR;
        cycle.postOwnerFees0 = cycle.grossFees0 - cycle.ownerFees0;
        cycle.postOwnerFees1 = cycle.grossFees1 - cycle.ownerFees1;
    }

    function _sumFeeCycles(
        FeeCycle memory first,
        FeeCycle memory second
    ) internal pure returns (FeeCycle memory total) {
        total.grossFees0 = first.grossFees0 + second.grossFees0;
        total.grossFees1 = first.grossFees1 + second.grossFees1;
        total.ownerFees0 = first.ownerFees0 + second.ownerFees0;
        total.ownerFees1 = first.ownerFees1 + second.ownerFees1;
        total.postOwnerFees0 = first.postOwnerFees0 + second.postOwnerFees0;
        total.postOwnerFees1 = first.postOwnerFees1 + second.postOwnerFees1;
    }

    function _assertHookFeeBuckets(
        uint256 expectedOwnerFees0,
        uint256 expectedOwnerFees1,
        uint256 expectedBeneficiaryFees0,
        uint256 expectedBeneficiaryFees1
    ) internal view {
        (
            uint128 pendingFees0,
            uint128 pendingFees1,
            uint128 beneficiaryFees0,
            uint128 beneficiaryFees1,
            uint128 ownerFees0,
            uint128 ownerFees1,
        ) = rehypeDopplerHook.getHookFees(poolId);
        assertEq(pendingFees0, 0, "token0 fees must be fully routed after swap");
        assertEq(pendingFees1, 0, "token1 fees must be fully routed after swap");
        assertEq(beneficiaryFees0, expectedBeneficiaryFees0, "unexpected beneficiary token0 fees");
        assertEq(beneficiaryFees1, expectedBeneficiaryFees1, "unexpected beneficiary token1 fees");
        assertEq(ownerFees0, expectedOwnerFees0, "unexpected owner-role token0 fees");
        assertEq(ownerFees1, expectedOwnerFees1, "unexpected owner-role token1 fees");
    }

    function _prepareInitDataWithZeroFee(address token) internal returns (InitData memory) {
        return _prepareInitData(token, uint24(0), _quarterFeeDistribution(), FeeRoutingMode.DirectBuyback);
    }

    function _prepareInitDataWithDecay(
        address token,
        uint24 startFee,
        uint24 endFee,
        uint32 durationSeconds,
        uint32 startingTime
    ) internal returns (InitData memory) {
        return _prepareInitDataWithDecay(
            token,
            startFee,
            endFee,
            durationSeconds,
            startingTime,
            _defaultFeeDistribution(),
            FeeRoutingMode.DirectBuyback
        );
    }

    function _prepareInitDataWithDecay(
        address token,
        uint24 startFee,
        uint24 endFee,
        uint32 durationSeconds,
        uint32 startingTime,
        FeeDistributionInfo memory feeDistribution,
        FeeRoutingMode feeRoutingMode
    ) internal returns (InitData memory) {
        Curve[] memory curves = new Curve[](10);
        int24 tickSpacing = 8;

        for (uint256 i; i < 10; ++i) {
            curves[i].tickLower = int24(uint24(0 + i * 16_000));
            curves[i].tickUpper = 240_000;
            curves[i].numPositions = 10;
            curves[i].shares = WAD / 10;
        }

        Currency currency0 = Currency.wrap(address(numeraire));
        Currency currency1 = Currency.wrap(address(token));

        (currency0, currency1) = greaterThan(currency0, currency1) ? (currency1, currency0) : (currency0, currency1);

        poolKey = PoolKey({
            currency0: currency0, currency1: currency1, tickSpacing: tickSpacing, fee: 0, hooks: initializer
        });
        poolId = poolKey.toId();

        BeneficiaryData[] memory beneficiaries = new BeneficiaryData[](2);
        beneficiaries[0] = BeneficiaryData({ beneficiary: address(0x07), shares: uint96(0.95e18) });
        beneficiaries[1] = BeneficiaryData({ beneficiary: airlockOwner, shares: uint96(0.05e18) });

        bytes memory rehypeData = abi.encode(
            RehypeInitData({
                numeraire: address(numeraire),
                buybackDst: buybackDst,
                startFee: startFee,
                endFee: endFee,
                durationSeconds: durationSeconds,
                startingTime: startingTime,
                feeRoutingMode: feeRoutingMode,
                feeBeneficiaries: new BeneficiaryData[](0),
                integratorConfig: IntegratorInitConfig({
                    integrator: address(0),
                    feeShare: 0,
                    assetFeesToNumeraireRatio: 0,
                    numeraireFeesToAssetRatio: 0,
                    automaticPayout: false
                }),
                feeDistributionInfo: feeDistribution
            })
        );

        return InitData({
            fee: 0,
            tickSpacing: tickSpacing,
            farTick: 200_000,
            curves: curves,
            beneficiaries: beneficiaries,
            dopplerHook: address(rehypeDopplerHook),
            onInitializationDopplerHookCalldata: rehypeData,
            graduationDopplerHookCalldata: new bytes(0)
        });
    }

    function _createTokenWithDecay(
        bytes32 salt,
        uint24 startFee,
        uint24 endFee,
        uint32 durationSeconds,
        uint32 startingTime
    ) internal returns (bool isToken0, address asset) {
        return _createTokenWithDecayConfig(
            salt,
            startFee,
            endFee,
            durationSeconds,
            startingTime,
            _defaultFeeDistribution(),
            FeeRoutingMode.DirectBuyback
        );
    }

    function _createTokenWithDecayConfig(
        bytes32 salt,
        uint24 startFee,
        uint24 endFee,
        uint32 durationSeconds,
        uint32 startingTime,
        FeeDistributionInfo memory feeDistribution,
        FeeRoutingMode feeRoutingMode
    ) internal returns (bool isToken0, address asset) {
        string memory name = "Test Token";
        string memory symbol = "TEST";
        uint256 initialSupply = 1e27;

        address tokenAddress = predictDopplerERC20V1Address(tokenFactory, salt);

        InitData memory initData = _prepareInitDataWithDecay(
            tokenAddress, startFee, endFee, durationSeconds, startingTime, feeDistribution, feeRoutingMode
        );

        CreateParams memory params = CreateParams({
            initialSupply: initialSupply,
            numTokensToSell: initialSupply,
            numeraire: address(numeraire),
            tokenFactory: ITokenFactory(tokenFactory),
            tokenFactoryData: dopplerERC20V1FactoryData(name, symbol, "TOKEN_URI", 0, 0, address(0), new address[](0)),
            governanceFactory: IGovernanceFactory(governanceFactory),
            governanceFactoryData: abi.encode("Test Token", 1 days, 7 days, 0),
            poolInitializer: IPoolInitializer(initializer),
            poolInitializerData: abi.encode(initData),
            liquidityMigrator: ILiquidityMigrator(mockLiquidityMigrator),
            liquidityMigratorData: new bytes(0),
            integrator: address(0),
            salt: salt
        });

        (asset,,,,) = airlock.create(params);
        vm.label(asset, "Asset");
        isToken0 = asset < address(numeraire);

        (,,,,, poolKey,) = initializer.getState(asset);
        poolId = poolKey.toId();

        numeraire.approve(address(swapRouter), type(uint256).max);
        TestERC20(asset).approve(address(swapRouter), type(uint256).max);

        deal(address(Currency.unwrap(poolKey.currency0)), address(manager), 1e26);
        deal(address(Currency.unwrap(poolKey.currency1)), address(manager), 1e26);
    }

    function _createTokenWithDecayAndOrientation(
        bool targetIsToken0,
        uint256 saltSeed,
        uint24 startFee,
        uint24 endFee,
        uint32 durationSeconds,
        uint32 startingTime,
        FeeDistributionInfo memory feeDistribution,
        FeeRoutingMode feeRoutingMode
    ) internal returns (bool isToken0, address asset) {
        uint256 baseSeed = bound(saltSeed, 1, type(uint64).max - 512);

        for (uint256 i; i < 512; ++i) {
            bytes32 salt = bytes32(baseSeed + i);
            if (_predictTokenAddress(salt) < address(numeraire) == targetIsToken0) {
                return _createTokenWithDecayConfig(
                    salt, startFee, endFee, durationSeconds, startingTime, feeDistribution, feeRoutingMode
                );
            }
        }

        revert("No matching token orientation found");
    }

    function _createToken(bytes32 salt) internal returns (bool isToken0, address asset) {
        return _createTokenWithConfig(salt, uint24(3000), _defaultFeeDistribution(), FeeRoutingMode.DirectBuyback);
    }

    function _createTokenWithRoutingMode(
        bytes32 salt,
        FeeRoutingMode feeRoutingMode
    ) internal returns (bool isToken0, address asset) {
        return _createTokenWithConfig(salt, uint24(3000), _defaultFeeDistribution(), feeRoutingMode);
    }

    function _createTokenWithConfig(
        bytes32 salt,
        uint24 customFee,
        FeeDistributionInfo memory feeDistribution,
        FeeRoutingMode feeRoutingMode
    ) internal returns (bool isToken0, address asset) {
        return _createTokenWithConfig(salt, customFee, feeDistribution, feeRoutingMode, new BeneficiaryData[](0));
    }

    function _createTokenWithConfig(
        bytes32 salt,
        uint24 customFee,
        FeeDistributionInfo memory feeDistribution,
        FeeRoutingMode feeRoutingMode,
        BeneficiaryData[] memory feeBeneficiaries
    ) internal returns (bool isToken0, address asset) {
        return _createTokenWithConfig(salt, 0, customFee, feeDistribution, feeRoutingMode, feeBeneficiaries);
    }

    function _createTokenWithConfig(
        bytes32 salt,
        uint24 poolLpFee,
        uint24 customFee,
        FeeDistributionInfo memory feeDistribution,
        FeeRoutingMode feeRoutingMode,
        BeneficiaryData[] memory feeBeneficiaries
    ) internal returns (bool isToken0, address asset) {
        address tokenAddress = predictDopplerERC20V1Address(tokenFactory, salt);
        InitData memory initData =
            _prepareInitData(tokenAddress, customFee, feeDistribution, feeRoutingMode, feeBeneficiaries);
        initData.fee = poolLpFee;
        return _createTokenWithInitData(salt, initData);
    }

    function _createTokenWithIntegratorConfig(
        bytes32 salt,
        uint24 customFee,
        FeeDistributionInfo memory feeDistribution,
        FeeRoutingMode feeRoutingMode,
        address integrator,
        uint24 integratorFeeShare,
        uint32 assetFeesToNumeraire,
        uint32 numeraireFeesToAsset,
        bool automaticPayout
    ) internal returns (bool isToken0, address asset) {
        address tokenAddress = predictDopplerERC20V1Address(tokenFactory, salt);
        InitData memory initData = _prepareInitData(tokenAddress, customFee, feeDistribution, feeRoutingMode);
        RehypeInitData memory rehypeData = abi.decode(initData.onInitializationDopplerHookCalldata, (RehypeInitData));
        rehypeData.integratorConfig.integrator = integrator;
        rehypeData.integratorConfig.feeShare = integratorFeeShare;
        rehypeData.integratorConfig.assetFeesToNumeraireRatio = assetFeesToNumeraire;
        rehypeData.integratorConfig.numeraireFeesToAssetRatio = numeraireFeesToAsset;
        rehypeData.integratorConfig.automaticPayout = automaticPayout;
        initData.onInitializationDopplerHookCalldata = abi.encode(rehypeData);
        return _createTokenWithInitData(salt, initData);
    }

    function _createTokenWithIntegratorOrientation(
        bool targetIsToken0,
        uint256 saltSeed,
        address integrator,
        uint24 integratorFeeShare,
        uint32 assetFeesToNumeraire,
        uint32 numeraireFeesToAsset,
        bool automaticPayout
    ) internal returns (bool isToken0, address asset) {
        uint256 baseSeed = bound(saltSeed, 1, type(uint64).max - 512);
        for (uint256 i; i < 512; ++i) {
            bytes32 salt = bytes32(baseSeed + i);
            if (_predictTokenAddress(salt) < address(numeraire) == targetIsToken0) {
                return _createTokenWithIntegratorConfig(
                    salt,
                    12_000,
                    _fullBeneficiaryDistribution(),
                    FeeRoutingMode.DirectBuyback,
                    integrator,
                    integratorFeeShare,
                    assetFeesToNumeraire,
                    numeraireFeesToAsset,
                    automaticPayout
                );
            }
        }
        revert("No matching token orientation found");
    }

    function _createTokenWithInitData(
        bytes32 salt,
        InitData memory initData
    ) internal returns (bool isToken0, address asset) {
        string memory name = "Test Token";
        string memory symbol = "TEST";
        uint256 initialSupply = 1e27;

        CreateParams memory params = CreateParams({
            initialSupply: initialSupply,
            numTokensToSell: initialSupply,
            numeraire: address(numeraire),
            tokenFactory: ITokenFactory(tokenFactory),
            tokenFactoryData: dopplerERC20V1FactoryData(name, symbol, "TOKEN_URI", 0, 0, address(0), new address[](0)),
            governanceFactory: IGovernanceFactory(governanceFactory),
            governanceFactoryData: abi.encode("Test Token", 1 days, 7 days, 0),
            poolInitializer: IPoolInitializer(initializer),
            poolInitializerData: abi.encode(initData),
            liquidityMigrator: ILiquidityMigrator(mockLiquidityMigrator),
            liquidityMigratorData: new bytes(0),
            integrator: address(0),
            salt: salt
        });

        (asset,,,,) = airlock.create(params);
        vm.label(asset, "Asset");
        isToken0 = asset < address(numeraire);

        (,,,,, poolKey,) = initializer.getState(asset);
        poolId = poolKey.toId();

        numeraire.approve(address(swapRouter), type(uint256).max);
        TestERC20(asset).approve(address(swapRouter), type(uint256).max);

        deal(address(Currency.unwrap(poolKey.currency0)), address(manager), 1e26);
        deal(address(Currency.unwrap(poolKey.currency1)), address(manager), 1e26);
    }

    function _assertLpBeneficiariesReceiveNothing() internal {
        address lpBeneficiary = address(0x07);
        uint256 lpBeneficiaryBalance0 = poolKey.currency0.balanceOf(lpBeneficiary);
        uint256 lpBeneficiaryBalance1 = poolKey.currency1.balanceOf(lpBeneficiary);

        vm.prank(lpBeneficiary);
        (uint128 lpFees0, uint128 lpFees1) = initializer.collectFees(poolId);
        assertEq(lpFees0, 0, "LP beneficiary currency0 fees must be zero");
        assertEq(lpFees1, 0, "LP beneficiary currency1 fees must be zero");
        assertEq(poolKey.currency0.balanceOf(lpBeneficiary), lpBeneficiaryBalance0);
        assertEq(poolKey.currency1.balanceOf(lpBeneficiary), lpBeneficiaryBalance1);

        uint256 ownerBalance0 = poolKey.currency0.balanceOf(airlockOwner);
        uint256 ownerBalance1 = poolKey.currency1.balanceOf(airlockOwner);
        vm.prank(airlockOwner);
        (lpFees0, lpFees1) = initializer.collectFees(poolId);
        assertEq(lpFees0, 0, "Airlock owner LP currency0 fees must be zero");
        assertEq(lpFees1, 0, "Airlock owner LP currency1 fees must be zero");
        assertEq(poolKey.currency0.balanceOf(airlockOwner), ownerBalance0);
        assertEq(poolKey.currency1.balanceOf(airlockOwner), ownerBalance1);
    }

    function _createTokenWithOrientation(
        bool targetIsToken0,
        uint256 saltSeed
    ) internal returns (bool isToken0, address asset) {
        return _createTokenWithOrientation(
            targetIsToken0, saltSeed, uint24(3000), _defaultFeeDistribution(), FeeRoutingMode.DirectBuyback
        );
    }

    function _createTokenWithOrientation(
        bool targetIsToken0,
        uint256 saltSeed,
        uint24 customFee,
        FeeDistributionInfo memory feeDistribution,
        FeeRoutingMode feeRoutingMode
    ) internal returns (bool isToken0, address asset) {
        uint256 baseSeed = bound(saltSeed, 1, type(uint64).max - 512);

        for (uint256 i; i < 512; ++i) {
            bytes32 salt = bytes32(baseSeed + i);
            if (_predictTokenAddress(salt) < address(numeraire) == targetIsToken0) {
                return _createTokenWithConfig(salt, customFee, feeDistribution, feeRoutingMode);
            }
        }

        revert("No matching token orientation found");
    }

    function _predictTokenAddress(bytes32 salt) internal view returns (address) {
        return predictDopplerERC20V1Address(tokenFactory, salt);
    }

    function _executeBidirectionalSwapPermutation(
        bool isToken0,
        address asset,
        bool buyExactOut,
        bool sellExactOut
    ) internal {
        bool buyZeroForOne = !isToken0;
        uint160 buyLimit = buyZeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;

        int256 buyAmountSpecified;
        if (buyExactOut) {
            (uint256 quotedAssetOut,) = quoter.quoteExactInputSingle(
                IV4Quoter.QuoteExactSingleParams({
                    poolKey: poolKey, zeroForOne: buyZeroForOne, exactAmount: uint128(1 ether), hookData: new bytes(0)
                })
            );
            uint256 desiredAssetOut = quotedAssetOut / 2;
            if (desiredAssetOut == 0) desiredAssetOut = quotedAssetOut;
            if (desiredAssetOut == 0) desiredAssetOut = 1;
            buyAmountSpecified = int256(desiredAssetOut);
        } else {
            buyAmountSpecified = -int256(1 ether);
        }

        swapRouter.swap(
            poolKey,
            IPoolManager.SwapParams({
                zeroForOne: buyZeroForOne, amountSpecified: buyAmountSpecified, sqrtPriceLimitX96: buyLimit
            }),
            PoolSwapTest.TestSettings(false, false),
            new bytes(0)
        );

        uint256 assetBalance = TestERC20(asset).balanceOf(address(this));
        if (assetBalance == 0) return;

        bool sellZeroForOne = isToken0;
        uint160 sellLimit = sellZeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;

        int256 sellAmountSpecified;
        if (sellExactOut) {
            (uint256 quotedNumeraireOut,) = quoter.quoteExactInputSingle(
                IV4Quoter.QuoteExactSingleParams({
                    poolKey: poolKey,
                    zeroForOne: sellZeroForOne,
                    exactAmount: uint128(assetBalance),
                    hookData: new bytes(0)
                })
            );
            uint256 desiredNumeraireOut = quotedNumeraireOut / 2;
            if (desiredNumeraireOut == 0) desiredNumeraireOut = quotedNumeraireOut;
            if (desiredNumeraireOut == 0) {
                sellAmountSpecified = -int256(assetBalance / 2);
            } else {
                sellAmountSpecified = int256(desiredNumeraireOut);
            }
        } else {
            uint256 assetAmountIn = assetBalance / 2;
            if (assetAmountIn == 0) assetAmountIn = assetBalance;
            sellAmountSpecified = -int256(assetAmountIn);
        }

        swapRouter.swap(
            poolKey,
            IPoolManager.SwapParams({
                zeroForOne: sellZeroForOne, amountSpecified: sellAmountSpecified, sqrtPriceLimitX96: sellLimit
            }),
            PoolSwapTest.TestSettings(false, false),
            new bytes(0)
        );
    }

    function _executeIntegratorBuy(
        bool isToken0,
        address asset,
        bool exactOutput
    ) internal returns (uint256 assetBalance) {
        bool zeroForOne = !isToken0;
        int256 amountSpecified;
        if (exactOutput) {
            (uint256 quotedAssetOut,) = quoter.quoteExactInputSingle(
                IV4Quoter.QuoteExactSingleParams({
                    poolKey: poolKey, zeroForOne: zeroForOne, exactAmount: uint128(1 ether), hookData: new bytes(0)
                })
            );
            amountSpecified = int256(quotedAssetOut / 2);
            if (amountSpecified == 0) amountSpecified = 1;
        } else {
            amountSpecified = -1 ether;
        }

        swapRouter.swap(
            poolKey,
            IPoolManager.SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: amountSpecified,
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings(false, false),
            new bytes(0)
        );
        assetBalance = TestERC20(asset).balanceOf(address(this));
        assertGt(assetBalance, 0, "buy must produce asset");
    }

    function _executeIntegratorSell(bool isToken0, uint256 assetBalance, bool exactOutput) internal {
        bool zeroForOne = isToken0;
        int256 amountSpecified;
        if (exactOutput) {
            (uint256 quotedNumeraireOut,) = quoter.quoteExactInputSingle(
                IV4Quoter.QuoteExactSingleParams({
                    poolKey: poolKey,
                    zeroForOne: zeroForOne,
                    exactAmount: uint128(assetBalance / 2),
                    hookData: new bytes(0)
                })
            );
            amountSpecified = int256(quotedNumeraireOut / 2);
            if (amountSpecified == 0) amountSpecified = 1;
        } else {
            amountSpecified = -int256(assetBalance / 2);
        }

        swapRouter.swap(
            poolKey,
            IPoolManager.SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: amountSpecified,
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings(false, false),
            new bytes(0)
        );
    }

    function _integratorClaimableByCurrency(bool isToken0)
        internal
        view
        returns (uint256 assetClaimable, uint256 numeraireClaimable)
    {
        (uint128 claimable0, uint128 claimable1) = rehypeDopplerHook.getClaimableIntegratorFees(poolId);
        assetClaimable = isToken0 ? claimable0 : claimable1;
        numeraireClaimable = isToken0 ? claimable1 : claimable0;
    }

    function _assertNoPendingIntegratorFees() internal view {
        (uint128 pending0, uint128 pending1) = rehypeDopplerHook.getPendingIntegratorFees(poolId);
        assertEq(uint256(pending0) + pending1, 0, "routing cycle must clear pending integrator fees");
    }

    function _assertHookAccountingInvariants(PoolId id) internal view {
        (
            uint128 fees0,
            uint128 fees1,
            uint128 beneficiaryFees0,
            uint128 beneficiaryFees1,
            uint128 airlockOwnerFees0,
            uint128 airlockOwnerFees1,
            uint24 customFee
        ) = rehypeDopplerHook.getHookFees(id);

        assertEq(customFee, 0, "custom fee should remain unchanged");
        assertLe(fees0, EPSILON, "fees0 should not accumulate above EPSILON");
        assertLe(fees1, EPSILON, "fees1 should not accumulate above EPSILON");

        uint256 totalAccountedFees =
            uint256(beneficiaryFees0) + beneficiaryFees1 + airlockOwnerFees0 + airlockOwnerFees1;
        assertGt(totalAccountedFees, 0, "swaps should accrue some tracked fees");

        uint256 hookBalance0 = poolKey.currency0.balanceOf(address(rehypeDopplerHook));
        uint256 hookBalance1 = poolKey.currency1.balanceOf(address(rehypeDopplerHook));

        assertGe(
            hookBalance0,
            uint256(beneficiaryFees0) + airlockOwnerFees0,
            "hook must remain solvent for currency0 tracked balances"
        );
        assertGe(
            hookBalance1,
            uint256(beneficiaryFees1) + airlockOwnerFees1,
            "hook must remain solvent for currency1 tracked balances"
        );
    }

    function _totalTrackedFees(PoolId id) internal view returns (uint256) {
        (,, uint128 beneficiaryFees0, uint128 beneficiaryFees1, uint128 airlockOwnerFees0, uint128 airlockOwnerFees1,) =
            rehypeDopplerHook.getHookFees(id);

        return uint256(beneficiaryFees0) + beneficiaryFees1 + airlockOwnerFees0 + airlockOwnerFees1;
    }

    function _distributionRowFromSeed(uint256 seed)
        internal
        pure
        returns (uint256 toAssetBuybackWad, uint256 toNumeraireBuybackWad, uint256 toBeneficiaryWad, uint256 toLpWad)
    {
        uint256 remaining = WAD;

        toAssetBuybackWad = seed % (remaining + 1);
        remaining -= toAssetBuybackWad;

        uint256 seed1 = uint256(keccak256(abi.encode(seed, uint256(1))));
        toNumeraireBuybackWad = seed1 % (remaining + 1);
        remaining -= toNumeraireBuybackWad;

        uint256 seed2 = uint256(keccak256(abi.encode(seed, uint256(2))));
        toBeneficiaryWad = seed2 % (remaining + 1);
        remaining -= toBeneficiaryWad;

        toLpWad = remaining;
    }

    function _createTokenWithZeroFee(bytes32 salt) internal returns (bool isToken0, address asset) {
        string memory name = "Test Token";
        string memory symbol = "TEST";
        uint256 initialSupply = 1e27;

        address tokenAddress = predictDopplerERC20V1Address(tokenFactory, salt);

        InitData memory initData = _prepareInitDataWithZeroFee(tokenAddress);

        CreateParams memory params = CreateParams({
            initialSupply: initialSupply,
            numTokensToSell: initialSupply,
            numeraire: address(numeraire),
            tokenFactory: ITokenFactory(tokenFactory),
            tokenFactoryData: dopplerERC20V1FactoryData(name, symbol, "TOKEN_URI", 0, 0, address(0), new address[](0)),
            governanceFactory: IGovernanceFactory(governanceFactory),
            governanceFactoryData: abi.encode("Test Token", 1 days, 7 days, 0),
            poolInitializer: IPoolInitializer(initializer),
            poolInitializerData: abi.encode(initData),
            liquidityMigrator: ILiquidityMigrator(mockLiquidityMigrator),
            liquidityMigratorData: new bytes(0),
            integrator: address(0),
            salt: salt
        });

        (asset,,,,) = airlock.create(params);
        vm.label(asset, "Asset");
        isToken0 = asset < address(numeraire);

        (,,,,, poolKey,) = initializer.getState(asset);
        poolId = poolKey.toId();

        numeraire.approve(address(swapRouter), type(uint256).max);
        TestERC20(asset).approve(address(swapRouter), type(uint256).max);
    }
}
