// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import { IHooks } from "@v4-core/interfaces/IHooks.sol";
import { TestERC20 } from "@v4-core/test/TestERC20.sol";
import { Currency } from "@v4-core/types/Currency.sol";
import { PoolId } from "@v4-core/types/PoolId.sol";
import { PoolKey } from "@v4-core/types/PoolKey.sol";
import { Test } from "forge-std/Test.sol";
import { BeneficiaryData, MIN_PROTOCOL_OWNER_SHARES } from "src/types/BeneficiaryData.sol";
import { WAD } from "src/types/Wad.sol";
import { FeesManagerImplementation, PoolManagerMock } from "test/unit/base/FeesManager.t.sol";

address constant PROTOCOL_OWNER = address(0xB16B055);

/// @dev We generate an array of beneficiaries ourselves to make sure its valid
function generateBeneficiaries(
    address protocolOwner,
    uint256 seed
) pure returns (BeneficiaryData[] memory beneficiaries) {
    uint256 length = seed % 50 + 1;
    beneficiaries = new BeneficiaryData[](length);

    uint256 S = length * (length + 1) / 2;
    uint96 totalShares;

    for (uint256 i = 1; i != beneficiaries.length; ++i) {
        uint96 shares = uint96((WAD - MIN_PROTOCOL_OWNER_SHARES) * i / S);
        totalShares += shares;

        beneficiaries[i] =
            BeneficiaryData({ beneficiary: address(uint160(uint160(protocolOwner) + i)), shares: shares });
    }

    beneficiaries[0] = BeneficiaryData({ beneficiary: protocolOwner, shares: uint96(WAD - totalShares) });
}

contract FeesManagerHandler is Test {
    FeesManagerImplementation public implementation;
    PoolManagerMock public poolManager;

    mapping(PoolId poolId => mapping(address beneficiary => uint256 claimed0)) public ghost_claimed0;
    mapping(PoolId poolId => mapping(address beneficiary => uint256 claimed1)) public ghost_claimed1;
    mapping(PoolId poolId => mapping(address beneficiary => uint256 owedScaled0)) public ghost_owedScaled0;
    mapping(PoolId poolId => mapping(address beneficiary => uint256 owedScaled1)) public ghost_owedScaled1;
    mapping(PoolId poolId => mapping(address beneficiary => uint256 shares)) public ghost_shares;

    mapping(PoolId poolId => uint256 totalOwed0) public ghost_totalOwed0;
    mapping(PoolId poolId => uint256 totalOwed1) public ghost_totalOwed1;
    mapping(PoolId poolId => uint256 totalFees0) public ghost_totalFees0;
    mapping(PoolId poolId => uint256 totalFees1) public ghost_totalFees1;
    mapping(PoolId poolId => uint256 totalClaimed0) public ghost_totalClaimed0;
    mapping(PoolId poolId => uint256 totalClaimed1) public ghost_totalClaimed1;

    mapping(Currency currency => mapping(address beneficiary => uint256 balance)) public ghost_balanceOf;
    mapping(Currency currency => uint256 owed) public ghost_balanceOwed;

    mapping(PoolId poolId => BeneficiaryData[] beneficiaries) internal _beneficiaries;

    PoolId[] internal _poolIds;
    mapping(PoolId poolId => PoolKey poolKey) public _poolKeys;
    uint256 internal _tokenSalt;

    constructor(FeesManagerImplementation implementation_, PoolManagerMock poolManager_) {
        implementation = implementation_;
        poolManager = poolManager_;
    }

    function entrypoint(uint256 fees0, uint256 fees1) public {
        // 2% of the time we store new beneficiaries, 98% of the time we collect fees
        if (fees0 % 100 < 2) {
            return storeBeneficiaries(fees0);
        }

        return collectFees(fees0, fees1);
    }

    /// @dev Cannot let the fuzzer pass random beneficiaries as it'll be too
    function storeBeneficiaries(uint256 seed) public {
        TestERC20 token0 = _deployToken();
        TestERC20 token1 = _deployToken();

        PoolKey memory poolKey = PoolKey({
            currency0: Currency.wrap(address(token0)),
            currency1: Currency.wrap(address(token1)),
            fee: 0,
            hooks: IHooks(address(0)),
            tickSpacing: 0
        });

        PoolId poolId = poolKey.toId();
        _poolKeys[poolId] = poolKey;

        BeneficiaryData[] memory beneficiaries = generateBeneficiaries(PROTOCOL_OWNER, seed);

        _poolIds.push(poolId);
        for (uint256 i; i != beneficiaries.length; ++i) {
            BeneficiaryData memory beneficiary = beneficiaries[i];

            _beneficiaries[poolId].push(beneficiary);
            ghost_shares[poolId][beneficiary.beneficiary] = beneficiary.shares;
        }
        implementation.storeBeneficiaries(poolKey, beneficiaries);
    }

    function _deployToken() internal returns (TestERC20 token) {
        bytes32 initCodeHash = keccak256(abi.encodePacked(type(TestERC20).creationCode, abi.encode(uint256(0))));
        while (true) {
            bytes32 salt = keccak256(abi.encode("FeesManagerHandler.TestERC20", ++_tokenSalt));
            address predicted = vm.computeCreate2Address(salt, initCodeHash, address(this));
            if (predicted.code.length == 0 && vm.getNonce(predicted) == 0) {
                return new TestERC20{ salt: salt }(0);
            }
        }
    }

    function collectFees(uint256 fees0, uint256 fees1) public {
        PoolId poolId = _poolIds[uint256(keccak256(abi.encode(msg.sender))) % _poolIds.length];

        fees0 = bound(fees0, 0, type(uint48).max);
        fees1 = bound(fees1, 0, type(uint48).max);
        poolManager.setFees(_poolKeys[poolId], fees0, fees1);

        // We assume all fees are owed at the beginning, then we'll adjust if the sender is a beneficiary
        ghost_totalOwed0[poolId] += fees0;
        ghost_totalOwed1[poolId] += fees1;

        // We track the balanced owed for each currency this way to avoid looping through all the pools
        ghost_balanceOwed[_poolKeys[poolId].currency0] += fees0;
        ghost_balanceOwed[_poolKeys[poolId].currency1] += fees1;

        // Track WAD-scaled owed fees per beneficiary so truncation occurs only on claim, matching FeesManager
        for (uint256 i; i != _beneficiaries[poolId].length; ++i) {
            BeneficiaryData memory beneficiaryData = _beneficiaries[poolId][i];
            ghost_owedScaled0[poolId][beneficiaryData.beneficiary] += beneficiaryData.shares * fees0;
            ghost_owedScaled1[poolId][beneficiaryData.beneficiary] += beneficiaryData.shares * fees1;
        }

        if (ghost_shares[poolId][msg.sender] > 0) {
            uint256 owed0 = ghost_owedScaled0[poolId][msg.sender] / WAD;
            uint256 owed1 = ghost_owedScaled1[poolId][msg.sender] / WAD;

            ghost_claimed0[poolId][msg.sender] += owed0;
            ghost_claimed1[poolId][msg.sender] += owed1;
            ghost_owedScaled0[poolId][msg.sender] = 0;
            ghost_owedScaled1[poolId][msg.sender] = 0;

            ghost_balanceOf[_poolKeys[poolId].currency0][msg.sender] += owed0;
            ghost_balanceOf[_poolKeys[poolId].currency1][msg.sender] += owed1;

            ghost_totalClaimed0[poolId] += owed0;
            ghost_totalClaimed1[poolId] += owed1;
            ghost_totalOwed0[poolId] -= owed0;
            ghost_totalOwed1[poolId] -= owed1;
            ghost_balanceOwed[_poolKeys[poolId].currency0] -= owed0;
            ghost_balanceOwed[_poolKeys[poolId].currency1] -= owed1;
        }

        vm.prank(msg.sender);
        implementation.collectFees(poolId);

        ghost_totalFees0[poolId] += fees0;
        ghost_totalFees1[poolId] += fees1;
    }

    function updateBeneficiary(address newBeneficiary) public {
        PoolId poolId = _poolIds[uint256(keccak256(abi.encode(msg.sender))) % _poolIds.length];
        implementation.updateBeneficiary(poolId, newBeneficiary);
    }

    function getOwed(PoolId poolId, address beneficiary) public view returns (uint256 owed0, uint256 owed1) {
        uint256 cumulatedFees0 = implementation.getCumulatedFees0(poolId);
        uint256 cumulatedFees1 = implementation.getCumulatedFees1(poolId);

        uint256 lastCumulatedFees0 = implementation.getLastCumulatedFees0(poolId, beneficiary);
        uint256 lastCumulatedFees1 = implementation.getLastCumulatedFees1(poolId, beneficiary);

        owed0 = ((cumulatedFees0 - lastCumulatedFees0) * implementation.getShares(poolId, beneficiary)) / WAD;
        owed1 = ((cumulatedFees1 - lastCumulatedFees1) * implementation.getShares(poolId, beneficiary)) / WAD;
    }

    function getPoolIds() public view returns (PoolId[] memory) {
        return _poolIds;
    }

    function getPoolKey(PoolId poolId) public view returns (PoolKey memory) {
        return _poolKeys[poolId];
    }

    function getBeneficiaries(PoolId poolId_) public view returns (BeneficiaryData[] memory) {
        return _beneficiaries[poolId_];
    }
}

contract FeesManagerInvariants is Test {
    FeesManagerHandler public handler;
    FeesManagerImplementation public implementation;
    PoolManagerMock public poolManager;

    constructor() {
        poolManager = new PoolManagerMock();
        implementation = new FeesManagerImplementation(PROTOCOL_OWNER, poolManager);

        handler = new FeesManagerHandler(implementation, poolManager);

        bytes4[] memory selectors = new bytes4[](1);
        selectors[0] = handler.entrypoint.selector;

        targetSelector(FuzzSelector({ addr: address(handler), selectors: selectors }));
        targetContract(address(handler));

        // Let's always start with at least one pool with beneficiaries
        handler.storeBeneficiaries(block.timestamp);
    }

    function invariant_OwedFeesMatchBalances() public view {
        PoolId[] memory poolIds = handler.getPoolIds();

        for (uint256 i; i != poolIds.length; ++i) {
            PoolKey memory poolKey = handler.getPoolKey(poolIds[i]);

            assertEq(
                poolKey.currency0.balanceOf(address(implementation)),
                handler.ghost_balanceOwed(poolKey.currency0),
                "Total owed0 should match token0 balance"
            );
            assertEq(
                poolKey.currency1.balanceOf(address(implementation)),
                handler.ghost_balanceOwed(poolKey.currency1),
                "Total owed1 should match token1 balance"
            );
        }
    }

    function invariant_ClaimedMatchBalances() public view {
        PoolId[] memory poolIds = handler.getPoolIds();

        for (uint256 i; i != poolIds.length; ++i) {
            PoolId poolId = poolIds[i];
            PoolKey memory poolKey = handler.getPoolKey(poolId);
            BeneficiaryData[] memory beneficiaries = handler.getBeneficiaries(poolId);

            for (uint256 j; j != beneficiaries.length; ++j) {
                BeneficiaryData memory beneficiary = beneficiaries[j];

                assertEq(
                    poolKey.currency0.balanceOf(beneficiary.beneficiary),
                    handler.ghost_balanceOf(poolKey.currency0, beneficiary.beneficiary),
                    "Claimed0 should match token0 balance"
                );
                assertEq(
                    poolKey.currency1.balanceOf(beneficiary.beneficiary),
                    handler.ghost_balanceOf(poolKey.currency1, beneficiary.beneficiary),
                    "Claimed1 should match token1 balance"
                );
            }
        }
    }
}
