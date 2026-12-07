// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.26;

import { Math } from "@openzeppelin/utils/math/Math.sol";
import { MockERC20 } from "@solmate/test/utils/mocks/MockERC20.sol";
import { ERC20 } from "@solmate/tokens/ERC20.sol";
import { FixedPointMathLib } from "@solmate/utils/FixedPointMathLib.sol";
import { IHooks } from "@v4-core/interfaces/IHooks.sol";
import { IPoolManager } from "@v4-core/interfaces/IPoolManager.sol";
import { CustomRevert } from "@v4-core/libraries/CustomRevert.sol";
import { Hooks } from "@v4-core/libraries/Hooks.sol";
import { LPFeeLibrary } from "@v4-core/libraries/LPFeeLibrary.sol";
import { StateLibrary } from "@v4-core/libraries/StateLibrary.sol";
import { SwapMath } from "@v4-core/libraries/SwapMath.sol";
import { TickMath } from "@v4-core/libraries/TickMath.sol";
import { PoolSwapTest } from "@v4-core/test/PoolSwapTest.sol";
import { Currency } from "@v4-core/types/Currency.sol";
import { PoolId, PoolIdLibrary } from "@v4-core/types/PoolId.sol";
import { PoolKey } from "@v4-core/types/PoolKey.sol";
import { Airlock, CreateParams, ModuleState } from "src/Airlock.sol";
import {
    CannotMigrate,
    Doppler,
    InvalidSwapAfterMaturityInsufficientProceeds,
    LOWER_SLUG_SALT
} from "src/initializers/Doppler.sol";
import { UniswapV4Initializer } from "src/initializers/UniswapV4Initializer.sol";
import { IGovernanceFactory } from "src/interfaces/IGovernanceFactory.sol";
import { ILiquidityMigrator } from "src/interfaces/ILiquidityMigrator.sol";
import { ILockablePoolToken } from "src/interfaces/ILockablePoolToken.sol";
import { ITokenFactory } from "src/interfaces/ITokenFactory.sol";
import { IUniswapV2Factory } from "src/interfaces/IUniswapV2Factory.sol";
import { IUniswapV2Locker } from "src/interfaces/IUniswapV2Locker.sol";
import { IUniswapV2Pair } from "src/interfaces/IUniswapV2Pair.sol";
import { StreamableFeesLockerV2 } from "src/lockers/StreamableFeesLockerV2.sol";
import { UniswapV2Locker } from "src/lockers/UniswapV2Locker.sol";
import { DopplerHookMigrator } from "src/migrators/DopplerHookMigrator.sol";
import { UniswapV2MigratorSplit } from "src/migrators/UniswapV2MigratorSplit.sol";
import { BeneficiaryData } from "src/types/BeneficiaryData.sol";
import { DEAD_ADDRESS } from "src/types/Constants.sol";
import { DeploymentAddresses, DeploymentTestBase } from "test/fork/DeploymentTestBase.sol";
import { MineV4Params, mineV4Ffi } from "test/shared/AirlockMiner.sol";
import { dopplerERC20V1FactoryData } from "test/shared/DopplerERC20V1FactoryHelper.sol";

contract DeploymentDynamicTest is DeploymentTestBase {
    using PoolIdLibrary for PoolKey;

    uint256 private constant SUPPLY = 1_000_000_000e18;
    // Fixture valuation, not an oracle: $2,000/native; native EVM amounts always have 18 decimals (including Arc).
    uint256 private constant NATIVE_USD_PRICE = 2000;
    address private constant INTEGRATOR = address(uint160(uint256(keccak256("dynamic integrator"))));
    address private constant SPLIT_RECIPIENT = address(uint160(uint256(keccak256("dynamic split"))));
    address private constant LAUNCHPAD = address(uint160(uint256(keccak256("dynamic launchpad"))));
    address private constant BENEFICIARY = address(uint160(uint256(keccak256("dynamic beneficiary"))));

    struct Launch {
        Airlock airlock;
        address asset;
        address numeraire;
        address governance;
        address timelock;
        address migrationPool;
        Doppler auction;
        PoolKey key;
        PoolSwapTest router;
        uint256 minimum;
        uint256 maximum;
        uint256 start;
        uint256 protocolBefore;
        uint256 integratorBefore;
    }

    receive() external payable { }

    function test_dynamicNativeDeployment() public {
        LaunchTypes memory launches = _loadForkLaunchTypes();
        vm.skip(!launches.dynamicLaunches);
        _native(_loadDeploymentAddresses(launches));
    }

    function test_dynamicERC20Deployment() public {
        LaunchTypes memory launches = _loadForkLaunchTypes();
        vm.skip(!launches.dynamicLaunches);
        _erc20(_loadDeploymentAddresses(launches));
    }

    function runScenario(DeploymentAddresses memory d) public {
        _assertSimulation();
        _native(d);
        _erc20(d);
    }

    function _native(DeploymentAddresses memory d) internal {
        _assertSimulation();
        DopplerHookMigrator migrator = DopplerHookMigrator(payable(d.dopplerHookMigrator));
        require(d.dopplerHookMigrator.code.length > 0, "Missing DopplerHookMigrator");
        require(address(migrator.airlock()) == d.airlock, "Migrator Airlock mismatch");
        require(address(migrator.poolManager()) == d.poolManager, "Migrator manager mismatch");
        StreamableFeesLockerV2 locker = migrator.locker();
        require(address(locker) == d.streamableFeesLockerV2, "Locker deployment mismatch");
        require(locker.owner() == Airlock(payable(d.airlock)).owner(), "Locker beneficiary owner mismatch");
        // Fresh deployments need explicit migrator authorization in this simulation.
        vm.prank(locker.owner());
        locker.approveMigrator(address(migrator));
        require(locker.approvedMigrators(address(migrator)), "Migrator not approved by deployed locker");
        BeneficiaryData[] memory beneficiaries = new BeneficiaryData[](3);
        beneficiaries[0] = BeneficiaryData(BENEFICIARY, 0.5e18);
        beneficiaries[1] = BeneficiaryData(INTEGRATOR, 0.45e18);
        beneficiaries[2] = BeneficiaryData(locker.owner(), 0.05e18);
        for (uint256 i; i < beneficiaries.length; ++i) {
            for (uint256 j = i + 1; j < beneficiaries.length; ++j) {
                if (beneficiaries[i].beneficiary > beneficiaries[j].beneficiary) {
                    (beneficiaries[i], beneficiaries[j]) = (beneficiaries[j], beneficiaries[i]);
                }
            }
        }
        // Create a native auction with a V4 migration destination.
        Launch memory l = _create(
            d,
            address(0),
            abi.encode(
                uint24(3000),
                false,
                int24(8),
                uint32(365 days),
                beneficiaries,
                address(0),
                bytes(""),
                SPLIT_RECIPIENT,
                uint256(0.1e18)
            )
        );
        require(l.governance.code.length > 0 && l.timelock.code.length > 0, "Governance was not deployed");
        _tradeAuction(l);
        _failedMaturity(l);
        // Raise the minimum, then migrate exactly at maturity.
        _swapV4(l, l.key, true, 35 ether);
        uint256 proceeds = _proceeds(l.auction);
        require(proceeds >= l.minimum && proceeds < l.maximum, "Native proceeds outside maturity window");
        require(!l.auction.earlyExit(), "Native auction exited before maximum");
        vm.warp(l.start + 2 days - 1);
        vm.expectRevert(CannotMigrate.selector);
        l.airlock.migrate(l.asset);
        vm.warp(l.start + 2 days);
        _migrateAndClaim(l, 0.1e18);

        // Trade the destination pool and distribute fees to its beneficiaries.
        (, PoolKey memory migratedKey,,,, address optionalHook,,) = migrator.getAssetData(address(0), l.asset);
        require(optionalHook == address(0), "Unexpected Doppler/Rehype migrator hook");
        require(address(migratedKey.hooks) == address(migrator), "Wrong migration pool");
        uint256 bought = _swapV4(l, migratedKey, true, 1 ether);
        _swapV4(l, migratedKey, false, bought / 2);
        PoolId id = migratedKey.toId();
        locker.collectFees(id);
        uint256 fees0 = locker.getCumulatedFees0(id);
        uint256 fees1 = locker.getCumulatedFees1(id);
        require(fees0 > 0 && fees1 > 0, "Post-migration swaps accrued no bidirectional fees");
        for (uint256 i; i < beneficiaries.length; ++i) {
            address beneficiary = beneficiaries[i].beneficiary;
            uint256 nativeBefore = beneficiary.balance;
            uint256 assetBefore = ERC20(l.asset).balanceOf(beneficiary);
            vm.prank(beneficiary);
            locker.collectFees(id);
            require(
                beneficiary.balance - nativeBefore == fees0 * beneficiaries[i].shares / 1e18,
                "Native beneficiary fee mismatch"
            );
            require(
                ERC20(l.asset).balanceOf(beneficiary) - assetBefore == fees1 * beneficiaries[i].shares / 1e18,
                "Asset beneficiary fee mismatch"
            );
        }
        _assertNoNewAirlockFees(l);
    }

    function _erc20(DeploymentAddresses memory d) internal {
        _assertSimulation();
        // Fund the six-decimal auction and select its V2 destination.
        MockERC20 usdc = new MockERC20("Mock USD Coin", "USDC", 6);
        usdc.mint(address(this), 2_000_000e6);
        UniswapV2MigratorSplit migrator = UniswapV2MigratorSplit(payable(d.uniswapV2MigratorSplit));
        require(d.uniswapV2MigratorSplit.code.length > 0, "Missing UniswapV2MigratorSplit");
        require(address(migrator.airlock()) == d.airlock, "V2 migrator Airlock mismatch");
        require(address(migrator.factory()).code.length > 0, "Missing deployed V2 factory");
        Launch memory l = _create(d, address(usdc), abi.encode(SPLIT_RECIPIENT, uint256(0.2e18)));
        require(l.governance == DEAD_ADDRESS && l.timelock == LAUNCHPAD, "Wrong Launchpad governance recipient");
        _tradeAuction(l);
        _failedMaturity(l);
        // Cross maximum proceeds to permit migration before maturity.
        _swapV4(l, l.key, true, 260_000e6);
        require(
            _proceeds(l.auction) >= l.maximum && l.auction.earlyExit(),
            "USDC maximum did not trigger economic early exit"
        );
        require(block.timestamp < l.start + 2 days, "Early migration must precede maturity");
        _migrateAndClaim(l, 0.2e18);

        // Verify the locked LP share before generating V2 trading fees.
        IUniswapV2Pair pair = IUniswapV2Pair(l.migrationPool);
        UniswapV2Locker locker = migrator.locker();
        uint256 locked = pair.balanceOf(address(locker));
        uint256 received = pair.balanceOf(LAUNCHPAD);
        require(locked > 0 && locked == (locked + received) / 20, "Only fixed five percent of LP must be locked");
        (uint112 initial0, uint112 initial1, uint32 unlockDate, address recipient) = locker.getState(address(pair));
        (uint112 reserve0, uint112 reserve1,) = pair.getReserves();
        require(
            initial0 == locked * reserve0 / pair.totalSupply() && initial1 == locked * reserve1 / pair.totalSupply(),
            "Locked principal does not match initial LP share"
        );
        require(unlockDate == block.timestamp + 365 days && recipient == LAUNCHPAD, "Wrong year-long LP lock");
        uint256 bought = _swapV2(pair, address(usdc), 10_000e6);
        _swapV2(pair, l.asset, bought / 2);
        _assertNoNewAirlockFees(l);
        // V2 fees remain in reserves. Only the locked 5% exposes a separate protocol-fee claim, at year end.
        vm.warp(uint256(unlockDate) - 1);
        vm.expectRevert(IUniswapV2Locker.MinUnlockDateNotReached.selector);
        locker.claimFeesAndExit(address(pair));
        require(pair.balanceOf(address(locker)) == locked, "Early exit moved locked LP");
        vm.warp(unlockDate);
        _exitV2(l, pair, locker, locked);
    }

    function _create(
        DeploymentAddresses memory d,
        address numeraire,
        bytes memory migratorData
    ) internal returns (Launch memory l) {
        l.airlock = Airlock(payable(d.airlock));
        l.numeraire = numeraire;
        l.protocolBefore = l.airlock.getProtocolFees(numeraire);
        l.integratorBefore = l.airlock.getIntegratorFees(INTEGRATOR, numeraire);
        l.minimum = numeraire == address(0) ? 50_000 * 1e18 / NATIVE_USD_PRICE : 50_000e6;
        l.maximum = numeraire == address(0) ? 250_000 * 1e18 / NATIVE_USD_PRICE : 250_000e6;
        l.start = block.timestamp + 1;
        require(d.poolManager.code.length > 0, "Missing PoolManager");
        UniswapV4Initializer initializer = UniswapV4Initializer(d.uniswapV4Initializer);
        require(d.uniswapV4Initializer.code.length > 0, "Missing UniswapV4Initializer");
        require(
            address(initializer.poolManager()) == d.poolManager && address(initializer.airlock()) == d.airlock,
            "Initializer dependency mismatch"
        );
        address governanceFactory = numeraire == address(0) ? d.governanceFactory : d.launchpadGovernanceFactory;
        address migrator = numeraire == address(0) ? d.dopplerHookMigrator : d.uniswapV2MigratorSplit;
        _whitelistModule(d.airlock, d.tokenFactory, ModuleState.TokenFactory);
        _whitelistModule(d.airlock, governanceFactory, ModuleState.GovernanceFactory);
        _whitelistModule(d.airlock, d.uniswapV4Initializer, ModuleState.PoolInitializer);
        _whitelistModule(d.airlock, migrator, ModuleState.LiquidityMigrator);
        bytes memory tokenData = dopplerERC20V1FactoryData(
            numeraire == address(0) ? "Native Dynamic" : "USDC Dynamic",
            "DYNAMIC",
            "",
            0,
            0,
            address(0),
            new address[](0)
        );
        // Token1 is the asset: inverse raw-unit price. USDC ticks account for its six decimals.
        int24 startTick = numeraire == address(0) ? int24(100_000) : int24(300_000);
        bytes memory initData = abi.encode(
            l.minimum,
            l.maximum,
            l.start,
            l.start + 2 days,
            startTick,
            startTick + 60_000,
            uint256(1 hours),
            int24(800),
            false,
            uint256(3),
            uint24(3000),
            int24(8)
        );
        (bytes32 salt, address hook, address predicted) = mineV4Ffi(
            MineV4Params(
                d.airlock,
                d.poolManager,
                SUPPLY,
                SUPPLY,
                numeraire,
                ITokenFactory(d.tokenFactory),
                tokenData,
                initializer,
                initData
            ),
            vm
        );
        address deployedHook;
        (l.asset, deployedHook, l.governance, l.timelock, l.migrationPool) = l.airlock
            .create(
                CreateParams({
                    initialSupply: SUPPLY,
                    numTokensToSell: SUPPLY,
                    numeraire: numeraire,
                    tokenFactory: ITokenFactory(d.tokenFactory),
                    tokenFactoryData: tokenData,
                    governanceFactory: IGovernanceFactory(governanceFactory),
                    governanceFactoryData: numeraire == address(0)
                        ? abi.encode("Native Dynamic", uint48(1 days), uint32(7 days), uint256(0))
                        : abi.encode(LAUNCHPAD),
                    poolInitializer: initializer,
                    poolInitializerData: initData,
                    liquidityMigrator: ILiquidityMigrator(migrator),
                    liquidityMigratorData: migratorData,
                    integrator: INTEGRATOR,
                    salt: salt
                })
            );
        require(l.asset == predicted && deployedHook == hook, "Mined deployment mismatch");
        l.auction = Doppler(payable(hook));
        require(
            l.auction.minimumProceeds() == l.minimum && l.auction.maximumProceeds() == l.maximum,
            "Wrong auction thresholds"
        );
        require(l.auction.endingTime() - l.auction.startingTime() == 2 days, "Wrong auction duration");
        l.key =
            PoolKey(Currency.wrap(numeraire), Currency.wrap(l.asset), LPFeeLibrary.DYNAMIC_FEE_FLAG, 8, IHooks(hook));
        l.router = new PoolSwapTest(IPoolManager(d.poolManager));
        ERC20(l.asset).approve(address(l.router), type(uint256).max);
        if (numeraire == address(0)) vm.deal(address(this), 1000 ether);
        else ERC20(numeraire).approve(address(l.router), type(uint256).max);
        require(
            l.airlock.getProtocolFees(l.asset) == 0 && l.airlock.getIntegratorFees(INTEGRATOR, l.asset) == 0,
            "New asset has existing Airlock fees"
        );
        vm.warp(l.start);
    }

    function _tradeAuction(Launch memory l) internal {
        vm.expectRevert(CannotMigrate.selector);
        l.airlock.migrate(l.asset);
        uint256 bought = _swapV4(l, l.key, true, l.minimum / 10);
        uint256 proceedsAfterBuy = _proceeds(l.auction);
        _swapV4(l, l.key, false, bought / 2);
        require(
            _proceeds(l.auction) < proceedsAfterBuy && _proceeds(l.auction) < l.minimum,
            "Sell failed to reduce sub-minimum proceeds"
        );
        // Cross the first hourly boundary, then resume after three idle hours.
        vm.warp(l.start + 1 hours - 1);
        _swapV4(l, l.key, false, bought / 4);
        (uint40 epoch,, uint256 sold,,,) = l.auction.state();
        require(epoch == 1, "Auction advanced before hourly boundary");
        vm.warp(l.start + 1 hours);
        _buyInEpoch(l, 2, sold);
        (,, sold,,,) = l.auction.state();
        vm.warp(l.start + 4 hours);
        _buyInEpoch(l, 5, sold);
        vm.expectRevert(CannotMigrate.selector);
        l.airlock.migrate(l.asset);
        // Doppler has no public fee claim: Airlock credits fees only when exitLiquidity runs at migration.
        _assertNoNewAirlockFees(l);
    }

    function _buyInEpoch(Launch memory l, uint40 expectedEpoch, uint256 soldBefore) internal {
        uint256 proceedsBefore = _proceeds(l.auction);
        uint256 quoteBefore = _balance(l.numeraire, address(this));
        uint256 bought = _swapV4(l, l.key, true, l.minimum / 20);
        (uint40 epoch,, uint256 sold, uint256 proceeds, uint256 soldLastEpoch,) = l.auction.state();
        require(epoch == expectedEpoch && soldLastEpoch == soldBefore, "Epoch settlement missed prior sales");
        require(sold == soldBefore + bought, "Rebalanced buy did not account for delivered assets");
        require(
            proceeds - proceedsBefore == (quoteBefore - _balance(l.numeraire, address(this))) * 997 / 1000,
            "Rebalanced buy proceeds differ from net payment"
        );
        require(proceeds > proceedsBefore && proceeds < l.minimum, "Rebalanced buy outside sub-minimum window");
    }

    function _failedMaturity(Launch memory l) internal {
        // Branch from the live auction without changing its successful path.
        uint256 snapshot = vm.snapshotState();
        uint256 proceeds = _proceeds(l.auction);
        require(proceeds > 0 && proceeds < l.minimum, "Failed maturity needs sub-minimum proceeds");
        vm.warp(l.start + 2 days);
        vm.expectRevert(CannotMigrate.selector);
        l.airlock.migrate(l.asset);
        // A failed auction rejects new buys without taking payment.
        uint256 quoteBefore = _balance(l.numeraire, address(this));
        uint256 assets = ERC20(l.asset).balanceOf(address(this));
        vm.expectRevert(
            abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                address(l.auction),
                IHooks.beforeSwap.selector,
                abi.encodeWithSelector(InvalidSwapAfterMaturityInsufficientProceeds.selector),
                abi.encodeWithSelector(Hooks.HookCallFailed.selector)
            )
        );
        l.router.swap{ value: l.numeraire == address(0) ? l.minimum / 20 : 0 }(
            l.key,
            IPoolManager.SwapParams({
                zeroForOne: true,
                amountSpecified: -int256(l.minimum / 20),
                sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
            }),
            PoolSwapTest.TestSettings(false, false),
            ""
        );
        require(
            _balance(l.numeraire, address(this)) == quoteBefore && ERC20(l.asset).balanceOf(address(this)) == assets,
            "Rejected maturity buy changed trader balances"
        );
        // Sell all remaining assets back through the refund curve.
        (,, uint256 soldBefore,,,) = l.auction.state();
        uint256 refund = _swapV4(l, l.key, false, assets / 2);
        refund += _refundRemainder(l, assets - assets / 2);
        require(l.auction.insufficientProceeds() && !l.auction.earlyExit(), "Auction did not enter refund phase");
        require(ERC20(l.asset).balanceOf(address(this)) == 0, "Refund did not accept all outstanding assets");
        require(_balance(l.numeraire, address(this)) == quoteBefore + refund, "Refund settlement mismatch");
        // Refunds use the average-clearing-price slug, not reverse trades against the live auction.
        // Doppler deliberately freezes historical proceeds and sales once refund mode starts.
        (,, uint256 soldAfter, uint256 proceedsAfter,,) = l.auction.state();
        require(soldAfter == soldBefore && proceedsAfter == proceeds, "Refund rewrote historical auction accounting");
        vm.expectRevert(CannotMigrate.selector);
        l.airlock.migrate(l.asset);
        _assertNoNewAirlockFees(l);
        // Resume the pre-maturity auction for the successful migration.
        require(vm.revertToStateAndDelete(snapshot), "Failed maturity snapshot restore failed");
        require(block.timestamp == l.start + 4 hours && !l.auction.insufficientProceeds(), "Refund branch leaked state");
    }

    function _refundRemainder(Launch memory l, uint256 assets) internal returns (uint256 refund) {
        (uint160 price,,,) = StateLibrary.getSlot0(l.auction.poolManager(), l.key.toId());
        (int24 endTick,, uint128 liquidity,) = l.auction.positions(LOWER_SLUG_SALT);
        // Only the refund slug remains. Its fee override is zero, even though the auction charged 0.3%.
        (, uint256 expectedIn, uint256 expectedOut,) =
            SwapMath.computeSwapStep(price, TickMath.getSqrtPriceAtTick(endTick), liquidity, -int256(assets), 0);
        require(expectedIn == assets, "Refund slug cannot repurchase remaining assets");
        refund = _swapV4(l, l.key, false, assets);
        require(refund == expectedOut, "Refund charged fees or settled at the wrong clearing price");
    }

    function _migrateAndClaim(Launch memory l, uint256 splitShare) internal {
        // Preview actual exit balances before Airlock allocates fees.
        uint256 snapshot = vm.snapshotState();
        uint256 quoteBefore = _balance(l.numeraire, address(l.airlock));
        uint256 assetBefore = ERC20(l.asset).balanceOf(address(l.airlock));
        UniswapV4Initializer initializer = UniswapV4Initializer(l.auction.initializer());
        vm.prank(address(l.airlock));
        ILockablePoolToken(l.asset).unlockPool();
        vm.prank(address(l.airlock));
        (, address token0, uint128 fees0, uint128 balance0, address token1, uint128 fees1, uint128 balance1) =
            initializer.exitLiquidity(address(l.auction));
        require(token0 == l.numeraire && token1 == l.asset, "Exit currency mismatch");
        require(
            _balance(token0, address(l.airlock)) - quoteBefore == balance0
                && ERC20(token1).balanceOf(address(l.airlock)) - assetBefore == balance1,
            "Exit balances differ from delivered currencies"
        );
        // Restore the preview, then check the full migration against it.
        require(vm.revertToStateAndDelete(snapshot), "Exit preview snapshot restore failed");
        uint256 splitBefore = _balance(l.numeraire, SPLIT_RECIPIENT);
        _assertNoNewAirlockFees(l);
        l.airlock.migrate(l.asset);
        require(
            _balance(l.numeraire, SPLIT_RECIPIENT) - splitBefore == (uint256(balance0) - fees0) * splitShare / 1e18,
            "Wrong proceeds split payout"
        );
        _claimAirlock(l, token0, balance0, fees0);
        _claimAirlock(l, token1, balance1, fees1);
    }

    function _claimAirlock(Launch memory l, address token, uint256 balance, uint256 fees) internal {
        uint256 protocolBaseline = token == l.numeraire ? l.protocolBefore : 0;
        uint256 integratorBaseline = token == l.numeraire ? l.integratorBefore : 0;
        uint256 protocol = l.airlock.getProtocolFees(token);
        uint256 integrator = l.airlock.getIntegratorFees(INTEGRATOR, token);
        require(
            protocol > protocolBaseline && integrator > integratorBaseline, "Migration did not accrue both fee shares"
        );
        protocol -= protocolBaseline;
        integrator -= integratorBaseline;
        uint256 expectedProtocol = Math.min(Math.max(fees / 20, (balance - fees) / 1000), fees / 5);
        require(protocol == expectedProtocol && integrator == fees - expectedProtocol, "Wrong migration fee allocation");
        address owner = l.airlock.owner();
        uint256 ownerBefore = _balance(token, owner);
        uint256 integratorBefore = _balance(token, INTEGRATOR);
        vm.prank(owner);
        l.airlock.collectProtocolFees(owner, token, protocol);
        vm.prank(INTEGRATOR);
        l.airlock.collectIntegratorFees(INTEGRATOR, token, integrator);
        require(_balance(token, owner) - ownerBefore == protocol, "Protocol fee payout mismatch");
        require(_balance(token, INTEGRATOR) - integratorBefore == integrator, "Integrator fee payout mismatch");
        require(
            l.airlock.getProtocolFees(token) == protocolBaseline
                && l.airlock.getIntegratorFees(INTEGRATOR, token) == integratorBaseline,
            "Airlock claim changed pre-launch fees"
        );
    }

    function _assertNoNewAirlockFees(Launch memory l) internal view {
        // Airlock credits fees only at migration; later swaps must preserve the pre-launch ledgers.
        require(
            l.airlock.getProtocolFees(l.numeraire) == l.protocolBefore && l.airlock.getProtocolFees(l.asset) == 0,
            "Unexpected Airlock credit outside migration"
        );
        require(
            l.airlock.getIntegratorFees(INTEGRATOR, l.numeraire) == l.integratorBefore
                && l.airlock.getIntegratorFees(INTEGRATOR, l.asset) == 0,
            "Unexpected integrator credit outside migration"
        );
    }

    function _swapV4(
        Launch memory l,
        PoolKey memory key,
        bool buy,
        uint256 amount
    ) internal returns (uint256 received) {
        address input = buy ? l.numeraire : l.asset;
        address output = buy ? l.asset : l.numeraire;
        bool zeroForOne = input == Currency.unwrap(key.currency0);
        uint256 inputBefore = _balance(input, address(this));
        uint256 outputBefore = _balance(output, address(this));
        l.router.swap{ value: input == address(0) ? amount : 0 }(
            key,
            IPoolManager.SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: -int256(amount),
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings(false, false),
            ""
        );
        received = _balance(output, address(this)) - outputBefore;
        require(
            received > 0 && _balance(input, address(this)) < inputBefore, "V4 swap did not exchange economic balances"
        );
    }

    function _swapV2(IUniswapV2Pair pair, address input, uint256 amount) internal returns (uint256 received) {
        bool zeroForOne = input == pair.token0();
        address output = zeroForOne ? pair.token1() : pair.token0();
        (uint112 reserve0, uint112 reserve1,) = pair.getReserves();
        (uint256 reserveIn, uint256 reserveOut) = zeroForOne ? (reserve0, reserve1) : (reserve1, reserve0);
        uint256 expected = amount * 997 * reserveOut / (reserveIn * 1000 + amount * 997);
        uint256 beforeInput = ERC20(input).balanceOf(address(this));
        uint256 beforeOutput = ERC20(output).balanceOf(address(this));
        require(ERC20(input).transfer(address(pair), amount), "V2 input transfer failed");
        pair.swap(zeroForOne ? 0 : expected, zeroForOne ? expected : 0, address(this), "");
        received = ERC20(output).balanceOf(address(this)) - beforeOutput;
        require(
            received == expected && received > 0 && beforeInput - ERC20(input).balanceOf(address(this)) == amount,
            "V2 swap balance mismatch"
        );
    }

    function _exitV2(Launch memory l, IUniswapV2Pair pair, UniswapV2Locker locker, uint256 locked) internal {
        (uint112 initial0, uint112 initial1,, address recipient) = locker.getState(address(pair));
        (uint112 reserve0, uint112 reserve1,) = pair.getReserves();
        uint256 supply = pair.totalSupply();
        // Canonical V2 burn mints the factory's protocol share before calculating redemption.
        if (IUniswapV2Factory(pair.factory()).feeTo() != address(0) && pair.kLast() != 0) {
            uint256 rootK = FixedPointMathLib.sqrt(uint256(reserve0) * reserve1);
            uint256 rootKLast = FixedPointMathLib.sqrt(pair.kLast());
            if (rootK > rootKLast) supply += supply * (rootK - rootKLast) / (rootK * 5 + rootKLast);
        }
        require(pair.balanceOf(address(pair)) == 0, "Unexpected LP already awaiting burn");
        uint256 invariant = uint256(initial0) * initial1;
        uint256[2] memory principal = [
            FixedPointMathLib.sqrt(FixedPointMathLib.mulDivDown(invariant, reserve0, reserve1)),
            FixedPointMathLib.sqrt(FixedPointMathLib.mulDivDown(invariant, reserve1, reserve0))
        ];
        address[2] memory tokens = [pair.token0(), pair.token1()];
        uint256[2] memory poolBefore;
        uint256[2] memory recipientBefore;
        uint256[2] memory ownerBefore;
        uint256[2] memory lockerBefore;
        address owner = l.airlock.owner();
        for (uint256 i; i < 2; ++i) {
            poolBefore[i] = ERC20(tokens[i]).balanceOf(address(pair));
            recipientBefore[i] = ERC20(tokens[i]).balanceOf(recipient);
            ownerBefore[i] = ERC20(tokens[i]).balanceOf(owner);
            lockerBefore[i] = ERC20(tokens[i]).balanceOf(address(locker));
        }
        // Redeem locked LP and separate principal from earned trading fees.
        locker.claimFeesAndExit(address(pair));
        require(pair.balanceOf(address(locker)) == 0, "Year-end exit did not burn locked LP");
        require(pair.totalSupply() == supply - locked, "V2 burn supply mismatch");
        for (uint256 i; i < 2; ++i) {
            uint256 redeemed = locked * poolBefore[i] / supply;
            uint256 expectedPrincipal = Math.min(principal[i], redeemed);
            uint256 expectedFees = redeemed - expectedPrincipal;
            require(expectedPrincipal > 0 && expectedFees > 0, "V2 fixture accrued no principal or fees");
            require(
                ERC20(tokens[i]).balanceOf(recipient) - recipientBefore[i] == expectedPrincipal,
                "V2 principal allocation mismatch"
            );
            require(ERC20(tokens[i]).balanceOf(owner) - ownerBefore[i] == expectedFees, "V2 fee allocation mismatch");
            require(
                poolBefore[i] - ERC20(tokens[i]).balanceOf(address(pair)) == redeemed
                    && ERC20(tokens[i]).balanceOf(address(locker)) == lockerBefore[i],
                "V2 redemption did not conserve tokens"
            );
        }
    }

    function _proceeds(Doppler auction) internal view returns (uint256 proceeds) {
        (,,, proceeds,,) = auction.state();
    }

    function _balance(address token, address account) internal view returns (uint256) {
        return token == address(0) ? account.balance : ERC20(token).balanceOf(account);
    }
}
