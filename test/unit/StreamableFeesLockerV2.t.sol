// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.13;

import { Ownable } from "@openzeppelin/access/Ownable.sol";
import { MockERC20 } from "@solmate/test/utils/mocks/MockERC20.sol";
import { Constants } from "@uniswap/v4-core/test/utils/Constants.sol";
import { Deployers } from "@uniswap/v4-core/test/utils/Deployers.sol";
import { IHooks } from "@v4-core/interfaces/IHooks.sol";
import { CustomRevert } from "@v4-core/libraries/CustomRevert.sol";
import { Currency, CurrencyLibrary } from "@v4-core/types/Currency.sol";
import { PoolId } from "@v4-core/types/PoolId.sol";
import { PoolKey } from "@v4-core/types/PoolKey.sol";

import {
    CallerNotRecipient,
    Lock,
    LockNotExpired,
    MigratorApproval,
    NotApprovedMigrator,
    StreamAlreadyUnlocked,
    StreamableFeesLockerV2
} from "src/lockers/StreamableFeesLockerV2.sol";
import { BeneficiaryData } from "src/types/BeneficiaryData.sol";
import { DEAD_ADDRESS } from "src/types/Constants.sol";
import { Position } from "src/types/Position.sol";

contract BlacklistMockERC20 is MockERC20 {
    mapping(address account => bool blocked) public isBlocked;

    constructor() MockERC20("Blacklist Token", "BLOCK", 18) { }

    function setBlocked(address account, bool blocked) external {
        isBlocked[account] = blocked;
    }

    function transfer(address to, uint256 amount) public override returns (bool) {
        require(!isBlocked[to], "Recipient blacklisted");
        return super.transfer(to, amount);
    }
}
error NativeReceiveRejected();

contract RevertingNativeRecipient {
    receive() external payable {
        revert NativeReceiveRejected();
    }
}

contract StreamableFeesLockerV2Test is Deployers {
    StreamableFeesLockerV2 public locker;
    address public owner = makeAddr("Owner");

    function setUp() public {
        deployFreshManagerAndRouters();
        deployMintAndApprove2Currencies();
        locker = new StreamableFeesLockerV2(manager, owner);
    }

    function test_approveMigrator_ApprovesNewMigrator() public {
        address migrator = makeAddr("Migrator");

        vm.prank(owner);
        vm.expectEmit();
        emit MigratorApproval(migrator, true);
        locker.approveMigrator(migrator);

        assertTrue(locker.approvedMigrators(migrator), "Migrator should be approved");
    }

    function test_approveMigrator_RevertsWhenSenderNotOwner() public {
        address migrator = makeAddr("Migrator");
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(this)));
        locker.approveMigrator(migrator);
    }

    function test_revokeMigrator_RevokesMigrator() public {
        address migrator = makeAddr("Migrator");

        vm.prank(owner);
        locker.approveMigrator(migrator);

        vm.prank(owner);
        vm.expectEmit();
        emit MigratorApproval(migrator, false);
        locker.revokeMigrator(migrator);

        assertFalse(locker.approvedMigrators(migrator), "Migrator should be revoked");
    }

    function test_lock_RevertsWhenSenderNotApprovedMigrator() public {
        (
            PoolKey memory key,
            uint32 lockDuration,
            address recipient,
            BeneficiaryData[] memory beneficiaries,
            Position[] memory positions
        ) = _prepareLockData();

        vm.expectRevert(NotApprovedMigrator.selector);
        locker.lock(key, lockDuration, recipient, beneficiaries, positions);
    }

    function test_lock() public {
        currency0.transfer(address(locker), 100e18);
        currency1.transfer(address(locker), 100e18);

        (
            PoolKey memory key,
            uint32 lockDuration,
            address recipient,
            BeneficiaryData[] memory beneficiaries,
            Position[] memory positions
        ) = _prepareLockData();

        manager.initialize(key, Constants.SQRT_PRICE_1_1);

        vm.prank(owner);
        locker.approveMigrator(address(this));

        vm.expectEmit();
        emit Lock(key.toId(), beneficiaries, block.timestamp + lockDuration);
        locker.lock(key, lockDuration, recipient, beneficiaries, positions);
    }

    function test_collectFees_MaxDuration() public {
        vm.warp(1_788_134_400);
        PoolKey memory key = _lock(type(uint32).max, makeAddr("Recipient"));

        locker.collectFees(key.toId());

        (,,,, bool isUnlocked) = locker.streams(key.toId());
        assertFalse(isUnlocked, "Position should remain locked");
    }

    function test_unlock_MaxDurationUnlocksAtUint256UnlockDate() public {
        uint256 startDate = 1_788_134_400;
        uint32 lockDuration = type(uint32).max;
        address recipient = makeAddr("Recipient");
        vm.warp(startDate);
        PoolKey memory key = _lock(lockDuration, recipient);
        donateRouter.donate(key, 1e18, 2e18, ZERO_BYTES);

        uint256 recipientBalance0 = currency0.balanceOf(recipient);
        uint256 recipientBalance1 = currency1.balanceOf(recipient);
        vm.warp(startDate + uint256(lockDuration));
        vm.prank(recipient);
        locker.unlock(key.toId());

        (,,,, bool isUnlocked) = locker.streams(key.toId());
        assertTrue(isUnlocked, "Position should be unlocked");
        assertGt(currency0.balanceOf(recipient), recipientBalance0, "Recipient should receive currency0 principal");
        assertGt(currency1.balanceOf(recipient), recipientBalance1, "Recipient should receive currency1 principal");
        assertGt(locker.getCumulatedFees0(key.toId()), 0, "Final currency0 fees should be accounted");
        assertGt(locker.getCumulatedFees1(key.toId()), 0, "Final currency1 fees should be accounted");

        uint256 ownerBalance0 = currency0.balanceOf(owner);
        uint256 ownerBalance1 = currency1.balanceOf(owner);
        vm.prank(owner);
        locker.collectFees(key.toId());
        assertGt(currency0.balanceOf(owner), ownerBalance0, "Owner should receive final currency0 fees");
        assertGt(currency1.balanceOf(owner), ownerBalance1, "Owner should receive final currency1 fees");

        vm.prank(recipient);
        vm.expectRevert(StreamAlreadyUnlocked.selector);
        locker.unlock(key.toId());
    }

    function test_unlock_RevertsWhenCallerIsNotRecipient() public {
        address recipient = makeAddr("Recipient");
        PoolKey memory key = _lock(1 days, recipient);
        vm.warp(block.timestamp + 1 days);

        vm.expectRevert(CallerNotRecipient.selector);
        locker.unlock(key.toId());
    }

    function test_unlock_RevertsBeforeLockExpires() public {
        address recipient = makeAddr("Recipient");
        PoolKey memory key = _lock(1 days, recipient);

        vm.prank(recipient);
        vm.expectRevert(LockNotExpired.selector);
        locker.unlock(key.toId());
    }

    function test_collectFees_AfterFailedUnlockTransfer() public {
        address recipient = makeAddr("BlacklistedRecipient");
        BlacklistMockERC20 blockedToken = new BlacklistMockERC20();
        MockERC20 otherToken = new MockERC20("Other Token", "OTHER", 18);
        blockedToken.mint(address(this), 200e18);
        otherToken.mint(address(this), 200e18);
        blockedToken.approve(address(donateRouter), type(uint256).max);
        otherToken.approve(address(donateRouter), type(uint256).max);

        if (address(blockedToken) < address(otherToken)) {
            currency0 = Currency.wrap(address(blockedToken));
            currency1 = Currency.wrap(address(otherToken));
        } else {
            currency0 = Currency.wrap(address(otherToken));
            currency1 = Currency.wrap(address(blockedToken));
        }

        PoolKey memory key = _lock(1 days, recipient);
        blockedToken.setBlocked(recipient, true);
        vm.warp(block.timestamp + 1 days);
        _assertUnlockRevertsWithWrappedError(
            key.toId(),
            recipient,
            address(blockedToken),
            bytes4(keccak256("transfer(address,uint256)")),
            abi.encodeWithSignature("Error(string)", "Recipient blacklisted"),
            abi.encodeWithSelector(CurrencyLibrary.ERC20TransferFailed.selector)
        );

        (,,,, bool isUnlocked) = locker.streams(key.toId());
        assertFalse(isUnlocked, "Failed transfer should leave the position locked");

        donateRouter.donate(key, 1e18, 2e18, ZERO_BYTES);
        uint256 ownerBalance0 = currency0.balanceOf(owner);
        uint256 ownerBalance1 = currency1.balanceOf(owner);
        vm.prank(owner);
        locker.collectFees(key.toId());

        assertGt(locker.getCumulatedFees0(key.toId()), 0, "Currency0 fees should remain collectable");
        assertGt(locker.getCumulatedFees1(key.toId()), 0, "Currency1 fees should remain collectable");
        assertGt(currency0.balanceOf(owner), ownerBalance0, "Owner should receive currency0 fees");
        assertGt(currency1.balanceOf(owner), ownerBalance1, "Owner should receive currency1 fees");
        (,,,, isUnlocked) = locker.streams(key.toId());
        assertFalse(isUnlocked, "Fee collection should not unlock the position");
    }

    function test_collectFees_AfterFailedNativeUnlockTransfer() public {
        RevertingNativeRecipient recipient = new RevertingNativeRecipient();
        currency0 = CurrencyLibrary.ADDRESS_ZERO;
        vm.deal(address(this), 200e18);
        PoolKey memory key = _lock(1 days, address(recipient));
        vm.warp(block.timestamp + 1 days);

        _assertUnlockRevertsWithWrappedError(
            key.toId(),
            address(recipient),
            address(recipient),
            bytes4(0),
            abi.encodeWithSelector(NativeReceiveRejected.selector),
            abi.encodeWithSelector(CurrencyLibrary.NativeTransferFailed.selector)
        );

        (,,,, bool isUnlocked) = locker.streams(key.toId());
        assertFalse(isUnlocked, "Failed native transfer should leave the position locked");

        donateRouter.donate{ value: 1e18 }(key, 1e18, 2e18, ZERO_BYTES);
        uint256 ownerBalance0 = currency0.balanceOf(owner);
        uint256 ownerBalance1 = currency1.balanceOf(owner);
        vm.prank(owner);
        locker.collectFees(key.toId());

        assertGt(locker.getCumulatedFees0(key.toId()), 0, "Native fees should remain collectable");
        assertGt(locker.getCumulatedFees1(key.toId()), 0, "Token fees should remain collectable");
        assertGt(currency0.balanceOf(owner), ownerBalance0, "Owner should receive native fees");
        assertGt(currency1.balanceOf(owner), ownerBalance1, "Owner should receive token fees");
        (,,,, isUnlocked) = locker.streams(key.toId());
        assertFalse(isUnlocked, "Fee collection should not unlock the position");
    }

    function test_collectFees_DeadRecipientMaxDuration() public {
        vm.warp(1_788_134_400);
        PoolKey memory key = _lock(type(uint32).max, DEAD_ADDRESS);

        locker.collectFees(key.toId());

        (,,,, bool isUnlocked) = locker.streams(key.toId());
        assertFalse(isUnlocked, "Dead recipient position should remain locked");
    }

    function _assertUnlockRevertsWithWrappedError(
        PoolId poolId,
        address caller,
        address expectedTarget,
        bytes4 expectedSelector,
        bytes memory expectedReason,
        bytes memory expectedDetails
    ) internal {
        vm.prank(caller);
        try locker.unlock(poolId) {
            fail("Expected unlock to revert");
        } catch (bytes memory err) {
            assertGe(err.length, 4, "Missing revert selector");
            assertEq(bytes4(err), CustomRevert.WrappedError.selector, "Unexpected revert selector");
            bytes memory payload = new bytes(err.length - 4);
            for (uint256 i; i < payload.length; ++i) {
                payload[i] = err[i + 4];
            }
            (address target, bytes4 selector, bytes memory reason, bytes memory details) =
                abi.decode(payload, (address, bytes4, bytes, bytes));
            assertEq(target, expectedTarget, "Unexpected target");
            assertEq(selector, expectedSelector, "Unexpected selector");
            assertEq(reason, expectedReason, "Unexpected reason");
            assertEq(details, expectedDetails, "Unexpected details");
        }
    }

    function _lock(uint32 lockDuration, address recipient) internal returns (PoolKey memory key) {
        BeneficiaryData[] memory beneficiaries;
        Position[] memory positions;
        (key,,, beneficiaries, positions) = _prepareLockData();

        currency0.transfer(address(locker), 100e18);
        currency1.transfer(address(locker), 100e18);
        manager.initialize(key, Constants.SQRT_PRICE_1_1);

        vm.prank(owner);
        locker.approveMigrator(address(this));
        locker.lock(key, lockDuration, recipient, beneficiaries, positions);
    }

    function _prepareLockData()
        internal
        returns (
            PoolKey memory key,
            uint32 lockDuration,
            address recipient,
            BeneficiaryData[] memory beneficiaries,
            Position[] memory positions
        )
    {
        key = PoolKey({
            currency0: currency0, currency1: currency1, fee: 3000, tickSpacing: 1, hooks: IHooks(address(0))
        });

        recipient = makeAddr("Recipient");
        lockDuration = 1 days;

        beneficiaries = new BeneficiaryData[](2);
        beneficiaries[0] = BeneficiaryData({ beneficiary: makeAddr("Beneficiary1"), shares: 0.95e18 });
        beneficiaries[1] = BeneficiaryData({ beneficiary: owner, shares: 0.05e18 });

        positions = new Position[](2);
        positions[0].salt = bytes32(0);
        positions[0].tickLower = -100_000;
        positions[0].tickUpper = 100_000;
        positions[0].liquidity = 1e18;
        positions[1].salt = bytes32(uint256(1));
        positions[1].tickLower = -50_000;
        positions[1].tickUpper = 50_000;
        positions[1].liquidity = 1e18;
    }
}
