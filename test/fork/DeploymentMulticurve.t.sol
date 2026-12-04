// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.26;

import { IPoolManager } from "@v4-core/interfaces/IPoolManager.sol";
import { SqrtPriceMath } from "@v4-core/libraries/SqrtPriceMath.sol";
import { StateLibrary } from "@v4-core/libraries/StateLibrary.sol";
import { TickMath } from "@v4-core/libraries/TickMath.sol";
import { PoolSwapTest } from "@v4-core/test/PoolSwapTest.sol";
import { BalanceDelta, BalanceDeltaLibrary } from "@v4-core/types/BalanceDelta.sol";
import { Currency, CurrencyLibrary } from "@v4-core/types/Currency.sol";
import { PoolId, PoolIdLibrary } from "@v4-core/types/PoolId.sol";
import { PoolKey } from "@v4-core/types/PoolKey.sol";
import { LiquidityAmounts } from "@v4-periphery/libraries/LiquidityAmounts.sol";
import { Vm } from "forge-std/Vm.sol";
import { MockERC20 } from "lib/solady/test/utils/mocks/MockERC20.sol";
import { Airlock, CreateParams, ModuleState } from "src/Airlock.sol";
import { Bundler, NoClaimableAmount, SenderNotRecipient } from "src/Bundler.sol";
import { ON_INITIALIZATION_FLAG, ON_SWAP_FLAG } from "src/base/BaseDopplerHookInitializer.sol";
import { RehypeDopplerHookInitializer } from "src/dopplerHooks/RehypeDopplerHookInitializer.sol";
import { DopplerHookInitializer, InitData, PoolStatus } from "src/initializers/DopplerHookInitializer.sol";
import { IGovernanceFactory } from "src/interfaces/IGovernanceFactory.sol";
import { ILiquidityMigrator } from "src/interfaces/ILiquidityMigrator.sol";
import { IPoolInitializer } from "src/interfaces/IPoolInitializer.sol";
import { ITokenFactory } from "src/interfaces/ITokenFactory.sol";
import { Curve } from "src/libraries/Multicurve.sol";
import { DopplerERC20V1, NoReleasableAmount, VestingSchedule } from "src/tokens/DopplerERC20V1.sol";
import { BeneficiaryData } from "src/types/BeneficiaryData.sol";
import {
    FeeDistributionInfo,
    FeeRoutingMode,
    InitData as RehypeInitData,
    IntegratorInitConfig,
    SenderNotAirlockOwner,
    SenderNotAuthorized,
    SenderNotIntegrator
} from "src/types/RehypeTypes.sol";
import { DeploymentAddresses, DeploymentTestBase } from "test/fork/DeploymentTestBase.sol";

/// @notice Nonbroadcast fork lifecycles using the deployed launch stack, never replacement protocol modules.
contract DeploymentMulticurveTest is DeploymentTestBase {
    using BalanceDeltaLibrary for BalanceDelta;
    using CurrencyLibrary for Currency;
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    uint256 internal constant SUPPLY = 1_000_000_000 ether;
    address internal constant TRADER = address(0xA11001);
    address internal constant INTEGRATOR = address(0xA11002);
    address internal constant VESTEE_A = address(0xA11003);
    address internal constant VESTEE_B = address(0xA11004);
    address internal constant FEE_A = address(0xA11005);
    address internal constant FEE_B = address(0xA11006);

    struct Launch {
        DeploymentAddresses d;
        RehypeDopplerHookInitializer rehype;
        Bundler bundler;
        DopplerERC20V1 token;
        PoolSwapTest router;
        PoolKey key;
        PoolId id;
        address numeraire;
        bool routed;
        uint256 start;
        uint128 bundled;
        uint128 tradeSize;
    }

    struct MatrixSnapshot {
        uint256[2] fees;
        uint256[2] integrator;
        uint256[2] beneficiary;
        uint256[2] direct;
        uint128 liquidity;
    }

    struct MatrixTrace {
        int256[2][3] swaps;
        uint256 count;
        uint256 grossOutput;
    }

    function test_nativeDirectMulticurve() public {
        LaunchTypes memory launches = _loadForkLaunchTypes();
        vm.skip(!launches.multicurveLaunches);
        _run(_loadDeploymentAddresses(launches), false);
    }

    function test_erc20RoutedMulticurve() public {
        LaunchTypes memory launches = _loadForkLaunchTypes();
        vm.skip(!launches.multicurveLaunches);
        _run(_loadDeploymentAddresses(launches), true);
    }

    function runScenario(DeploymentAddresses memory d) public {
        _assertSimulation();
        _run(d, false);
        _run(d, true);
    }

    function _run(DeploymentAddresses memory d, bool routed) internal {
        _prepareModules(d, routed);
        Launch memory l;
        l.d = d;
        l.routed = routed;
        l.rehype = RehypeDopplerHookInitializer(payable(d.rehypeDopplerHookInitializer));
        l.bundler = Bundler(payable(d.bundler));
        l.router = new PoolSwapTest(IPoolManager(d.poolManager));
        l.start = block.timestamp;
        // Fund the creator and trader in the selected numeraire.
        l.tradeSize = routed ? uint128(1000e6) : uint128(0.1 ether);
        uint128 bundleSize = routed ? uint128(10_000e6) : uint128(1 ether);
        if (routed) {
            MockERC20 usdc = new MockERC20("Fork USDC", "USDC", 6);
            l.numeraire = address(usdc);
            usdc.mint(d.deployer, bundleSize);
            usdc.mint(TRADER, uint256(l.tradeSize) * 20);
            vm.prank(d.deployer);
            usdc.approve(d.bundler, bundleSize);
        } else {
            // Native accounting is always 18 decimals, including Arc's EVM native currency.
            vm.deal(d.deployer, d.deployer.balance + bundleSize);
            vm.deal(TRADER, TRADER.balance + uint256(l.tradeSize) * 20);
        }
        // Create the pool and escrow the bundled purchase for vesting.
        CreateParams memory params = _createParams(l);
        address asset;
        address governance;
        address timelock;
        uint256 paidBefore = Currency.wrap(l.numeraire).balanceOf(d.deployer);
        vm.prank(d.deployer);
        (asset, l.key, governance, timelock, l.bundled) = l.bundler.bundle{ value: routed ? 0 : bundleSize }(
            params, Bundler.VestingParams(false, 10 days, 2 days), bundleSize, d.deployer
        );
        l.token = DopplerERC20V1(asset);
        l.id = l.key.toId();
        _ownerOnlyDevBuy(l);
        require(paidBefore - Currency.wrap(l.numeraire).balanceOf(d.deployer) == bundleSize, "bundle input not spent");
        require(l.bundled > 0 && l.token.balanceOf(d.bundler) == l.bundled, "bundle not escrowed");
        require(governance == address(0xdead), "unexpected governance");
        require(timelock == (routed ? d.treasury : address(0xdead)), "wrong governance destination");
        (,,,, PoolStatus status,,) = DopplerHookInitializer(payable(d.dopplerHookInitializer)).getState(asset);
        require(status == PoolStatus.Initialized, "empty beneficiaries must not lock pool");
        (,,, uint24 lpFee) = IPoolManager(d.poolManager).getSlot0(l.id);
        require(lpFee == 0, "pool LP fee must remain zero");
        require(l.rehype.getIntegratorFeeShare(l.id) == 100_000, "integrator must receive ten percent");
        _vestingBoundaries(l);

        // Check launch-tax decay at its start, midpoint, and end.
        _swap(l, false, l.tradeSize, 800_000);
        vm.warp(l.start + 15);
        _swap(l, false, l.tradeSize, 405_000);
        vm.warp(l.start + 30);
        _swap(l, false, l.tradeSize, 10_000);
        // Exercise payouts before and after changing the fee matrix.
        _feeCycle(l, false);
        _updateDistribution(l);
        _feeCycle(l, true);
        // Release vested tokens and confirm they remain tradable.
        _vestingClaims(l);
    }

    function _ownerOnlyDevBuy(Launch memory l) internal view {
        (uint128 fees0, uint128 fees1, uint128 beneficiary0, uint128 beneficiary1, uint128 owner0, uint128 owner1,) =
            l.rehype.getHookFees(l.id);
        bool asset0 = l.key.currency0 == Currency.wrap(address(l.token));
        uint256 ownerFee = asset0 ? owner0 : owner1;
        // Reconstruct gross output to check the owner's tax independently.
        uint256 grossOutput = l.token.balanceOf(l.d.bundler) + ownerFee;
        require(ownerFee > 0 && ownerFee == (grossOutput * 800_000 / 1_000_000) * 5 / 100, "bundle owner-only tax");
        require((asset0 ? owner1 : owner0) == 0, "bundle taxed input currency");
        require(uint256(fees0) + fees1 + beneficiary0 + beneficiary1 == 0, "bundle charged distributable fees");
        (uint128 pending0, uint128 pending1) = l.rehype.getPendingIntegratorFees(l.id);
        (uint128 claim0, uint128 claim1) = l.rehype.getClaimableIntegratorFees(l.id);
        require(uint256(pending0) + pending1 + claim0 + claim1 == 0, "bundle charged integrator fees");
    }

    function _prepareModules(DeploymentAddresses memory d, bool routed) internal {
        require(
            d.bundler.code.length != 0 && d.rehypeDopplerHookInitializer.code.length != 0, "missing launch contracts"
        );
        require(d.poolManager.code.length != 0, "missing PoolManager");
        require(
            d.deployer != address(0) && d.treasury != address(0) && d.deployer != d.treasury, "invalid launch parties"
        );
        Bundler bundler = Bundler(payable(d.bundler));
        DopplerHookInitializer initializer = DopplerHookInitializer(payable(d.dopplerHookInitializer));
        RehypeDopplerHookInitializer rehype = RehypeDopplerHookInitializer(payable(d.rehypeDopplerHookInitializer));
        require(
            address(bundler.airlock()) == d.airlock && address(bundler.poolManager()) == d.poolManager,
            "bundler mismatch"
        );
        require(
            address(initializer.airlock()) == d.airlock && address(initializer.poolManager()) == d.poolManager,
            "initializer mismatch"
        );
        require(rehype.INITIALIZER() == d.dopplerHookInitializer, "Rehype initializer mismatch");
        require(
            address(rehype.poolManager()) == d.poolManager && rehype.bundler() == d.bundler, "Rehype stack mismatch"
        );
        _whitelistModule(d.airlock, d.tokenFactory, ModuleState.TokenFactory);
        _whitelistModule(
            d.airlock, routed ? d.launchpadGovernanceFactory : d.noOpGovernanceFactory, ModuleState.GovernanceFactory
        );
        _whitelistModule(d.airlock, d.dopplerHookInitializer, ModuleState.PoolInitializer);
        _whitelistModule(d.airlock, d.noOpMigrator, ModuleState.LiquidityMigrator);
        address[] memory hooks = new address[](1);
        hooks[0] = d.rehypeDopplerHookInitializer;
        uint256[] memory flags = new uint256[](1);
        flags[0] = ON_INITIALIZATION_FLAG | ON_SWAP_FLAG;
        // Explicit simulation-only owner authorization for freshly deployed modules.
        vm.prank(Airlock(payable(d.airlock)).owner());
        initializer.setDopplerHookState(hooks, flags);
    }

    function _createParams(Launch memory l) internal pure returns (CreateParams memory) {
        Curve[] memory curves = new Curve[](3);
        // Offset raw USDC/token prices by 12 decimals relative to the 18/18 native pair.
        int24 offset = l.routed ? int24(-276_320) : int24(0);
        curves[0] = Curve(offset, offset + 240_000, 10, uint96(0.3 ether));
        curves[1] = Curve(offset + 80_000, offset + 240_000, 10, uint96(0.3 ether));
        curves[2] = Curve(offset + 160_000, offset + 240_000, 10, uint96(0.4 ether));
        BeneficiaryData[] memory feeBeneficiaries = new BeneficiaryData[](l.routed ? 2 : 0);
        if (l.routed) {
            feeBeneficiaries[0] = BeneficiaryData(FEE_A, uint96(0.3 ether));
            feeBeneficiaries[1] = BeneficiaryData(FEE_B, uint96(0.7 ether));
        }
        RehypeInitData memory rehypeData = RehypeInitData({
            numeraire: l.numeraire,
            buybackDst: l.d.treasury,
            startFee: 800_000,
            endFee: 10_000,
            durationSeconds: 30,
            startingTime: 0,
            feeRoutingMode: l.routed ? FeeRoutingMode.RouteToBeneficiaryFees : FeeRoutingMode.DirectBuyback,
            feeDistributionInfo: FeeDistributionInfo(0, 0.5 ether, 0, 0.5 ether, 0.5 ether, 0, 0, 0.5 ether),
            feeBeneficiaries: feeBeneficiaries,
            integratorConfig: IntegratorInitConfig(INTEGRATOR, 100_000, 1_000_000_000, 0, false)
        });
        // Empty pool beneficiaries are valid: Rehype does not call the Locked-only LP-fee update API.
        // These pools stay Initialized, unlike beneficiary-bearing pools which cannot exit liquidity.
        InitData memory init = InitData(
            0,
            8,
            offset + 200_000,
            curves,
            new BeneficiaryData[](0),
            l.d.rehypeDopplerHookInitializer,
            abi.encode(rehypeData),
            bytes("")
        );
        return CreateParams({
            initialSupply: SUPPLY,
            numTokensToSell: SUPPLY * 9 / 10,
            numeraire: l.numeraire,
            tokenFactory: ITokenFactory(l.d.tokenFactory),
            tokenFactoryData: _tokenData(),
            governanceFactory: IGovernanceFactory(
                l.routed ? l.d.launchpadGovernanceFactory : l.d.noOpGovernanceFactory
            ),
            governanceFactoryData: l.routed ? abi.encode(l.d.treasury) : bytes(""),
            poolInitializer: IPoolInitializer(l.d.dopplerHookInitializer),
            poolInitializerData: abi.encode(init),
            liquidityMigrator: ILiquidityMigrator(l.d.noOpMigrator),
            liquidityMigratorData: bytes(""),
            integrator: INTEGRATOR,
            salt: keccak256(abi.encode("DeploymentMulticurve", l.routed))
        });
    }

    function _tokenData() internal pure returns (bytes memory) {
        VestingSchedule[] memory schedules = new VestingSchedule[](3);
        schedules[0] = VestingSchedule(2 days, 10 days);
        schedules[1] = VestingSchedule(4 days, 20 days);
        schedules[2] = VestingSchedule(6 days, 30 days);
        address[] memory recipients = new address[](3);
        recipients[0] = VESTEE_A;
        recipients[1] = VESTEE_A;
        recipients[2] = VESTEE_B;
        uint256[] memory ids = new uint256[](3);
        ids[1] = 1;
        ids[2] = 2;
        uint256[] memory amounts = new uint256[](3);
        amounts[0] = SUPPLY * 2 / 100;
        amounts[1] = SUPPLY * 3 / 100;
        amounts[2] = SUPPLY * 5 / 100;
        return abi.encode(
            "Deployment Multicurve",
            "DMULTI",
            schedules,
            recipients,
            ids,
            amounts,
            "ipfs://deployment-multicurve",
            uint256(0),
            uint48(0),
            address(0),
            new address[](0)
        );
    }

    function _swap(Launch memory l, bool sell, uint256 amount, uint24 fee) internal returns (uint256 output) {
        Currency inputCurrency = Currency.wrap(sell ? address(l.token) : l.numeraire);
        Currency outputCurrency = Currency.wrap(sell ? l.numeraire : address(l.token));
        bool zeroForOne = l.key.currency0 == inputCurrency;
        uint256 inputBefore = inputCurrency.balanceOf(TRADER);
        uint256 outputBefore = outputCurrency.balanceOf(TRADER);
        (,,,, uint128 owner0, uint128 owner1,) = l.rehype.getHookFees(l.id);
        uint256 integratorBefore;
        if (sell) {
            (uint128 claim0, uint128 claim1) = l.rehype.getClaimableIntegratorFees(l.id);
            (uint128 pending0, uint128 pending1) = l.rehype.getPendingIntegratorFees(l.id);
            integratorBefore = zeroForOne ? uint256(claim1) + pending1 : uint256(claim0) + pending0;
        }
        if (!inputCurrency.isAddressZero()) {
            vm.prank(TRADER);
            DopplerERC20V1(Currency.unwrap(inputCurrency)).approve(address(l.router), amount);
        }
        vm.prank(TRADER);
        BalanceDelta delta = l.router.swap{ value: inputCurrency.isAddressZero() ? amount : 0 }(
            l.key,
            IPoolManager.SwapParams(
                zeroForOne, -int256(amount), zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            ),
            PoolSwapTest.TestSettings(false, false),
            bytes("")
        );
        output = uint256(uint128(zeroForOne ? delta.amount1() : delta.amount0()));
        require(output > 0 && outputCurrency.balanceOf(TRADER) - outputBefore == output, "swap output not received");
        require(inputBefore - inputCurrency.balanceOf(TRADER) == amount, "swap input not fully spent");
        (,,, uint24 lastFee,) = l.rehype.getFeeSchedule(l.id);
        require(lastFee == fee, "incorrect launch tax");
        (,,,, uint128 after0, uint128 after1,) = l.rehype.getHookFees(l.id);
        uint256 ownerFee = zeroForOne ? after1 - owner1 : after0 - owner0;
        uint256 expectedOwner = (output * fee / (1_000_000 - fee)) * 5 / 100;
        // Reconstructing gross output from net output introduces at most a few raw units of rounding.
        require(
            ownerFee > expectedOwner ? ownerFee - expectedOwner <= 5 : expectedOwner - ownerFee <= 5,
            "gross tax owner share incorrect"
        );
        if (sell) {
            (uint128 accrued0, uint128 accrued1) = l.rehype.getClaimableIntegratorFees(l.id);
            (uint128 pending0, uint128 pending1) = l.rehype.getPendingIntegratorFees(l.id);
            // Small sells can defer routing; pending and claimable numeraire both belong to the integrator.
            uint256 integratorFee =
                (zeroForOne ? uint256(accrued1) + pending1 : uint256(accrued0) + pending0) - integratorBefore;
            uint256 expectedIntegrator = (output * fee / (1_000_000 - fee)) / 10;
            require(
                integratorFee > 0
                    && (integratorFee > expectedIntegrator
                            ? integratorFee - expectedIntegrator <= 5
                            : expectedIntegrator - integratorFee <= 5),
                "integrator must reserve ten percent of gross sell tax"
            );
        }
    }

    function _feeCycle(Launch memory l, bool updated) internal {
        uint256 dstAsset = l.token.balanceOf(l.d.treasury);
        uint256 dstNumeraire = Currency.wrap(l.numeraire).balanceOf(l.d.treasury);
        (,, uint128 liquidityBefore,) = l.rehype.getPosition(l.id);
        _matrixSwap(l, updated, true);
        // This buy also flushes any sub-threshold numeraire fees deferred by the bounded sell.
        _matrixSwap(l, updated, false);
        (,, uint128 liquidityAfter,) = l.rehype.getPosition(l.id);
        require(liquidityAfter > liquidityBefore, "LP fee reinvestment missing");
        // Routed fees belong to beneficiaries; direct fees go to the treasury.
        if (l.routed) {
            require(l.token.balanceOf(l.d.treasury) == dstAsset, "routed asset paid buyback controller");
            require(
                Currency.wrap(l.numeraire).balanceOf(l.d.treasury) == dstNumeraire, "routed numeraire paid controller"
            );
            _harvestBeneficiaries(l);
        } else {
            require(l.token.balanceOf(l.d.treasury) > dstAsset, "asset buyback missing");
            require(Currency.wrap(l.numeraire).balanceOf(l.d.treasury) > dstNumeraire, "numeraire buyback missing");
            (,, uint128 pending0, uint128 pending1,,,) = l.rehype.getHookFees(l.id);
            uint256 before0 = l.key.currency0.balanceOf(l.d.treasury);
            uint256 before1 = l.key.currency1.balanceOf(l.d.treasury);
            l.rehype.collectFees(address(l.token));
            require(l.key.currency0.balanceOf(l.d.treasury) - before0 == pending0, "direct residual currency0 claim");
            require(l.key.currency1.balanceOf(l.d.treasury) - before1 == pending1, "direct residual currency1 claim");
            if (updated) require(pending0 > 0 && pending1 > 0, "updated beneficiary allocations missing");
        }
        _claimRoles(l);
    }

    function _matrixSnapshot(Launch memory l) internal view returns (MatrixSnapshot memory s) {
        bool asset0 = l.key.currency0 == Currency.wrap(address(l.token));
        (uint128 fees0, uint128 fees1, uint128 beneficiary0, uint128 beneficiary1,,,) = l.rehype.getHookFees(l.id);
        (uint128 pending0, uint128 pending1) = l.rehype.getPendingIntegratorFees(l.id);
        s.fees = asset0 ? [uint256(fees0), uint256(fees1)] : [uint256(fees1), uint256(fees0)];
        s.integrator = asset0 ? [uint256(pending0), uint256(pending1)] : [uint256(pending1), uint256(pending0)];
        s.beneficiary =
            asset0 ? [uint256(beneficiary0), uint256(beneficiary1)] : [uint256(beneficiary1), uint256(beneficiary0)];
        s.direct = [l.token.balanceOf(l.d.treasury), Currency.wrap(l.numeraire).balanceOf(l.d.treasury)];
        (,, s.liquidity,) = l.rehype.getPosition(l.id);
    }

    function _matrixTrace(Launch memory l, bool sell) internal view returns (MatrixTrace memory t) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool asset0 = l.key.currency0 == Currency.wrap(address(l.token));
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter != l.d.poolManager || logs[i].topics.length != 3
                    || logs[i].topics[0]
                        != keccak256("Swap(bytes32,address,int128,int128,uint160,uint128,int24,uint24)")
                    || logs[i].topics[1] != PoolId.unwrap(l.id)
            ) continue;
            (int128 amount0, int128 amount1,,,,) =
                abi.decode(logs[i].data, (int128, int128, uint160, uint128, int24, uint24));
            address sender = address(uint160(uint256(logs[i].topics[2])));
            if (sender == address(l.router)) {
                int128 output = sell == asset0 ? amount1 : amount0;
                require(output > 0, "missing gross swap output");
                t.grossOutput = uint256(uint128(output));
            } else if (sender == address(l.rehype)) {
                require(t.count < 3, "unexpected internal swap");
                t.swaps[t.count++] = asset0 ? [int256(amount0), int256(amount1)] : [int256(amount1), int256(amount0)];
            }
        }
        require(t.grossOutput > 0, "missing PoolManager swap");
    }

    function _matrixSwap(Launch memory l, bool updated, bool sell) internal {
        // Use pool swap events to reconcile tax and conversion amounts.
        MatrixSnapshot memory before = _matrixSnapshot(l);
        vm.recordLogs();
        uint256 output = _swap(l, sell, sell ? l.token.balanceOf(TRADER) / 2 : l.tradeSize / 10, 10_000);
        MatrixTrace memory trace = _matrixTrace(l, sell);
        uint256 tax = trace.grossOutput / 100;
        require(output + tax == trace.grossOutput, "matrix gross tax not reconciled");
        uint256 row = sell ? 1 : 0;
        before.fees[row] += tax - tax * 5 / 100 - tax / 10;
        before.integrator[row] += tax / 10;
        MatrixSnapshot memory after_ = _matrixSnapshot(l);
        // Rehype defers routing while both raw-currency budgets are at most 1e6.
        // Preserve those exact budgets; the following buy exercises their eventual routing.
        if (before.fees[0] + before.integrator[0] <= 1e6 && before.fees[1] + before.integrator[1] <= 1e6) {
            require(trace.count == 0 && after_.liquidity == before.liquidity, "deferred fees moved");
            for (uint256 i; i < 2; ++i) {
                require(
                    after_.fees[i] == before.fees[i] && after_.integrator[i] == before.integrator[i],
                    "deferred fee loss"
                );
                require(
                    after_.beneficiary[i] == before.beneficiary[i] && after_.direct[i] == before.direct[i],
                    "deferred payout"
                );
            }
            return;
        }
        // Allocate each currency's fees using the configured matrix weights.
        uint256[2] memory beneficiary;
        uint256[2] memory direct;
        uint256[2] memory lp;
        uint256 swapIndex;
        for (uint256 i; i < 2; ++i) {
            uint256 fees = before.fees[i];
            uint256 same = updated ? fees * (i == 0 ? 11 : 17) / 100 : 0;
            uint256 cross = updated ? fees * (i == 0 ? 19 : 13) / 100 : fees / 2;
            beneficiary[i] += updated ? fees * (i == 0 ? 29 : 31) / 100 : 0;
            lp[i] = updated ? fees * (i == 0 ? 41 : 39) / 100 : fees / 2;
            if (l.routed) beneficiary[i] += same;
            else direct[i] += same;
            // Only asset-denominated integrator fees convert; numeraire reservations settle unchanged.
            uint256 integratorInput = i == 0 ? before.integrator[0] : 0;
            uint256 input = cross + integratorInput;
            if (input > 0) {
                require(swapIndex < trace.count, "matrix conversion missing");
                int256[2] memory delta = trace.swaps[swapIndex++];
                require(delta[i] == -int256(input) && delta[1 - i] > 0, "matrix conversion input incorrect");
                uint256 converted = uint256(delta[1 - i]);
                converted -= converted * integratorInput / input;
                if (l.routed) beneficiary[1 - i] += converted;
                else direct[1 - i] += converted;
            }
        }
        // Account for actual LP rebalancing instead of hiding its remainder in a percentage tolerance.
        if (swapIndex < trace.count) {
            for (uint256 i; i < 2; ++i) {
                int256 budget = int256(lp[i]) + trace.swaps[swapIndex][i];
                require(budget >= 0, "LP swap exceeded matrix allocation");
                lp[i] = uint256(budget);
            }
            ++swapIndex;
        }
        require(swapIndex == trace.count, "unaccounted matrix swap");
        uint256[2] memory spent = _matrixLiquiditySpent(l, lp, after_.liquidity - before.liquidity);
        for (uint256 i; i < 2; ++i) {
            require(spent[i] <= lp[i], "LP deposit exceeded matrix allocation");
            beneficiary[i] += lp[i] - spent[i];
            require(after_.fees[i] == 0 && after_.integrator[i] == 0, "matrix fees left unrouted");
            require(
                after_.beneficiary[i] - before.beneficiary[i] == beneficiary[i],
                "matrix beneficiary allocation incorrect"
            );
            require(after_.direct[i] - before.direct[i] == direct[i], "matrix buyback allocation incorrect");
        }
    }

    function _matrixLiquiditySpent(
        Launch memory l,
        uint256[2] memory budget,
        uint128 liquidity
    ) internal view returns (uint256[2] memory spent) {
        (int24 lower, int24 upper,,) = l.rehype.getPosition(l.id);
        (uint160 price,,,) = IPoolManager(l.d.poolManager).getSlot0(l.id);
        bool asset0 = l.key.currency0 == Currency.wrap(address(l.token));
        uint160 lowerPrice = TickMath.getSqrtPriceAtTick(lower);
        uint160 upperPrice = TickMath.getSqrtPriceAtTick(upper);
        uint128 expectedLiquidity;
        if (budget[0] > 0 && budget[1] > 0) {
            // Reinvestment reserves one raw unit of each currency for Uniswap's upward deposit rounding.
            expectedLiquidity = LiquidityAmounts.getLiquidityForAmounts(
                price, lowerPrice, upperPrice, budget[asset0 ? 0 : 1] - 1, budget[asset0 ? 1 : 0] - 1
            );
        }
        require(liquidity == expectedLiquidity, "matrix LP allocation incorrect");
        uint256 amount0 = SqrtPriceMath.getAmount0Delta(price, upperPrice, liquidity, true);
        uint256 amount1 = SqrtPriceMath.getAmount1Delta(lowerPrice, price, liquidity, true);
        spent = asset0 ? [amount0, amount1] : [amount1, amount0];
    }

    function _harvestBeneficiaries(Launch memory l) internal {
        (,, uint128 pending0, uint128 pending1,,,) = l.rehype.getHookFees(l.id);
        uint256 cumulative0 = l.rehype.getCumulatedFees0(l.id);
        uint256 cumulative1 = l.rehype.getCumulatedFees1(l.id);
        require(pending0 > 0 && pending1 > 0, "beneficiaries must earn both currencies");
        uint256 balances0 = l.key.currency0.balanceOf(FEE_A) + l.key.currency0.balanceOf(FEE_B);
        uint256 balances1 = l.key.currency1.balanceOf(FEE_A) + l.key.currency1.balanceOf(FEE_B);
        // Harvest pending fees, then verify both beneficiary payments.
        l.rehype.collectFees(l.id);
        require(l.rehype.getCumulatedFees0(l.id) - cumulative0 == pending0, "harvest undercredited currency0");
        require(l.rehype.getCumulatedFees1(l.id) - cumulative1 == pending1, "harvest undercredited currency1");
        (,, uint128 remaining0, uint128 remaining1,,,) = l.rehype.getHookFees(l.id);
        require(remaining0 == 0 && remaining1 == 0, "harvest left pending fees");
        _claimBeneficiary(l, FEE_A, uint256(pending0) * 3 / 10, uint256(pending1) * 3 / 10);
        _claimBeneficiary(l, FEE_B, uint256(pending0) * 7 / 10, uint256(pending1) * 7 / 10);
        // The two independently floored shares leave at most one raw unit per currency.
        uint256 paid0 = l.key.currency0.balanceOf(FEE_A) + l.key.currency0.balanceOf(FEE_B) - balances0;
        uint256 paid1 = l.key.currency1.balanceOf(FEE_A) + l.key.currency1.balanceOf(FEE_B) - balances1;
        require(uint256(pending0) - paid0 <= 1, "currency0 harvest not paid");
        require(uint256(pending1) - paid1 <= 1, "currency1 harvest not paid");
    }

    function _claimBeneficiary(Launch memory l, address recipient, uint256 expected0, uint256 expected1) internal {
        require(expected0 > 0 && expected1 > 0, "beneficiary must earn both currencies");
        uint256 before0 = l.key.currency0.balanceOf(recipient);
        uint256 before1 = l.key.currency1.balanceOf(recipient);
        vm.prank(recipient);
        l.rehype.collectFees(address(l.token));
        require(l.key.currency0.balanceOf(recipient) - before0 == expected0, "wrong beneficiary currency0 share");
        require(l.key.currency1.balanceOf(recipient) - before1 == expected1, "wrong beneficiary currency1 share");
        vm.prank(recipient);
        l.rehype.collectFees(l.id);
        require(l.key.currency0.balanceOf(recipient) == before0 + expected0, "duplicate currency0 claim");
        require(l.key.currency1.balanceOf(recipient) == before1 + expected1, "duplicate currency1 claim");
    }

    function _claimRoles(Launch memory l) internal {
        vm.expectRevert(SenderNotIntegrator.selector);
        l.rehype.claimIntegratorFees(address(l.token), INTEGRATOR);
        vm.expectRevert(SenderNotAirlockOwner.selector);
        l.rehype.claimAirlockOwnerFees(address(l.token));
        (uint128 claim0, uint128 claim1) = l.rehype.getClaimableIntegratorFees(l.id);
        bool asset0 = l.key.currency0 == Currency.wrap(address(l.token));
        require((asset0 ? claim0 : claim1) == 0, "integrator must receive only numeraire");
        uint256 numeraireClaim = asset0 ? claim1 : claim0;
        require(numeraireClaim > 0, "integrator earned nothing");
        uint256 beforeNumeraire = Currency.wrap(l.numeraire).balanceOf(INTEGRATOR);
        vm.prank(INTEGRATOR);
        l.rehype.claimIntegratorFees(address(l.token), INTEGRATOR);
        require(
            Currency.wrap(l.numeraire).balanceOf(INTEGRATOR) - beforeNumeraire == numeraireClaim,
            "integrator claim not paid"
        );
        (claim0, claim1) = l.rehype.getClaimableIntegratorFees(l.id);
        require(claim0 == 0 && claim1 == 0, "integrator claim not consumed");
        address owner = Airlock(payable(l.d.airlock)).owner();
        (,,,, uint128 owner0, uint128 owner1,) = l.rehype.getHookFees(l.id);
        require(owner0 > 0 && owner1 > 0, "Airlock must earn both fee sides");
        uint256 before0 = l.key.currency0.balanceOf(owner);
        uint256 before1 = l.key.currency1.balanceOf(owner);
        vm.prank(owner);
        l.rehype.claimAirlockOwnerFees(address(l.token));
        require(l.key.currency0.balanceOf(owner) - before0 == owner0, "Airlock currency0 claim not paid");
        require(l.key.currency1.balanceOf(owner) - before1 == owner1, "Airlock currency1 claim not paid");
        (,,,, owner0, owner1,) = l.rehype.getHookFees(l.id);
        require(owner0 == 0 && owner1 == 0, "Airlock claim not consumed");
    }

    function _updateDistribution(Launch memory l) internal {
        // Token and Bundler vesting are immutable; the mutable matrix is Rehype fee distribution.
        vm.expectRevert(SenderNotAuthorized.selector);
        l.rehype
            .setFeeDistribution(
                l.id, 0.11 ether, 0.19 ether, 0.29 ether, 0.41 ether, 0.13 ether, 0.17 ether, 0.31 ether, 0.39 ether
            );
        vm.prank(l.d.treasury);
        l.rehype
            .setFeeDistribution(
                l.id, 0.11 ether, 0.19 ether, 0.29 ether, 0.41 ether, 0.13 ether, 0.17 ether, 0.31 ether, 0.39 ether
            );
    }

    function _vestingBoundaries(Launch memory l) internal {
        require(l.bundler.claimable(address(l.token)) == 0, "bundle claim before cliff");
        vm.prank(l.d.deployer);
        vm.expectRevert(NoClaimableAmount.selector);
        l.bundler.claim(address(l.token));
        for (uint256 i; i < 3; ++i) {
            vm.expectRevert(NoReleasableAmount.selector);
            l.token.releaseFor(i < 2 ? VESTEE_A : VESTEE_B, i, 0);
        }
    }

    function _vestingClaims(Launch memory l) internal {
        // Reject early claims, then release the bundled purchase at its cliff.
        vm.warp(l.start + 2 days - 1);
        _vestingBoundaries(l);
        vm.warp(l.start + 2 days);
        vm.expectRevert(SenderNotRecipient.selector);
        l.bundler.claim(address(l.token));
        uint256 before = l.token.balanceOf(l.d.deployer);
        uint256 initialDeployerBalance = before;
        uint256 firstClaim = uint256(l.bundled) * 2 / 10;
        vm.prank(l.d.deployer);
        l.bundler.claim(address(l.token));
        require(l.token.balanceOf(l.d.deployer) - before == firstClaim, "bundle cliff payout incorrect");
        uint256 traderBefore = l.token.balanceOf(TRADER);
        uint256 bundledSold = traderBefore / 100;
        require(bundledSold > 0 && bundledSold < firstClaim, "bounded bundled sale");
        vm.prank(l.d.deployer);
        l.token.transfer(TRADER, bundledSold);
        require(l.token.balanceOf(TRADER) == traderBefore + bundledSold, "released bundle not transferable");
        _swap(l, true, bundledSold, 10_000);
        require(l.token.balanceOf(TRADER) == traderBefore, "released bundle not sold");
        // Check each token schedule against its requested allocation and times.
        for (uint256 i; i < 3; ++i) {
            address recipient = i < 2 ? VESTEE_A : VESTEE_B;
            uint256 cliff = (i + 1) * 2 days;
            uint256 duration = (i + 1) * 10 days;
            uint256 allocated = SUPPLY * (i == 0 ? 2 : i == 1 ? 3 : 5) / 100;
            if (i > 0) {
                vm.warp(l.start + cliff - 1);
                vm.expectRevert(NoReleasableAmount.selector);
                l.token.releaseFor(recipient, i, 0);
            }
            vm.warp(l.start + cliff);
            uint256 beforeRecipient = l.token.balanceOf(recipient);
            l.token.releaseFor(recipient, i, 0);
            require(
                l.token.balanceOf(recipient) - beforeRecipient == allocated * cliff / duration,
                "token cliff payout incorrect"
            );
            vm.expectRevert(NoReleasableAmount.selector);
            l.token.releaseFor(recipient, i, 0);
        }
        // Exhaust the bundled escrow at its vesting end.
        vm.warp(l.start + 10 days);
        before = l.token.balanceOf(l.d.deployer);
        vm.prank(l.d.deployer);
        l.bundler.claim(address(l.token));
        require(l.token.balanceOf(l.d.deployer) - before == l.bundled - firstClaim, "bundle final payout incorrect");
        require(
            l.token.balanceOf(l.d.deployer) + bundledSold == initialDeployerBalance + l.bundled,
            "bundle claims and sale must conserve allocation"
        );
        require(
            l.token.balanceOf(l.d.bundler) == 0 && l.bundler.claimable(address(l.token)) == 0,
            "bundle escrow not exhausted"
        );
        // Release each token schedule's remaining allocation at maturity.
        for (uint256 i; i < 3; ++i) {
            address recipient = i < 2 ? VESTEE_A : VESTEE_B;
            uint256 allocated = SUPPLY * (i == 0 ? 2 : i == 1 ? 3 : 5) / 100;
            vm.warp(l.start + (i + 1) * 10 days);
            uint256 beforeRecipient = l.token.balanceOf(recipient);
            l.token.releaseFor(recipient, i, 0);
            require(l.token.balanceOf(recipient) - beforeRecipient == allocated * 4 / 5, "token final payout incorrect");
            vm.expectRevert(NoReleasableAmount.selector);
            l.token.releaseFor(recipient, i, 0);
        }
        // Sell released tokens and reconcile the recipients' total allocations.
        traderBefore = l.token.balanceOf(TRADER);
        uint256 vestedSold = traderBefore / 100;
        require(vestedSold > 0 && vestedSold < SUPPLY * 5 / 100, "bounded vested sale");
        vm.prank(VESTEE_A);
        l.token.transfer(TRADER, vestedSold);
        require(l.token.balanceOf(TRADER) == traderBefore + vestedSold, "released token allocation not transferable");
        _swap(l, true, vestedSold, 10_000);
        require(l.token.balanceOf(TRADER) == traderBefore, "released token allocation not sold");
        require(l.token.balanceOf(VESTEE_A) + vestedSold == SUPPLY * 5 / 100, "two schedules and sale not conserved");
        require(l.token.balanceOf(VESTEE_B) == SUPPLY * 5 / 100, "third schedule not fully paid");
        for (uint256 i; i < 3; ++i) {
            (uint256 allocated, uint256 released) = l.token.vestingOf(i < 2 ? VESTEE_A : VESTEE_B, i);
            uint256 expected = SUPPLY * (i == 0 ? 2 : i == 1 ? 3 : 5) / 100;
            require(allocated == expected && released == expected, "vesting allocation outstanding");
        }
        // A fresh buy flushes deferred sell reservations and accrues the other owner-fee side before role claims.
        _swap(l, false, l.tradeSize / 10, 10_000);
        (uint128 pending0, uint128 pending1) = l.rehype.getPendingIntegratorFees(l.id);
        require(
            (l.key.currency0 == Currency.wrap(l.numeraire) ? pending0 : pending1) == 0,
            "deferred sell reservation must become claimable"
        );
        if (l.routed) {
            _harvestBeneficiaries(l);
        } else {
            l.rehype.collectFees(address(l.token));
        }
        _claimRoles(l);
    }
}
