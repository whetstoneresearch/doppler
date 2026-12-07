// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import { Hooks } from "@v4-core/libraries/Hooks.sol";
import { Vm } from "forge-std/Vm.sol";
import { LibClone } from "solady/utils/LibClone.sol";
import { Doppler } from "src/initializers/Doppler.sol";
import { DopplerHookInitializer } from "src/initializers/DopplerHookInitializer.sol";
import { UniswapV4Initializer } from "src/initializers/UniswapV4Initializer.sol";
import { ITokenFactory } from "src/interfaces/ITokenFactory.sol";
import { DopplerHookMigrator } from "src/migrators/DopplerHookMigrator.sol";
import { DopplerERC20V1Factory } from "src/tokens/DopplerERC20V1Factory.sol";
import { predictDopplerERC20V1Address } from "test/shared/DopplerERC20V1FactoryHelper.sol";

/* -------------------------------------------------------------------------------- */
/*                                DopplerHookMigrator                               */
/* -------------------------------------------------------------------------------- */

uint160 constant DOPPLER_HOOK_MIGRATOR_FLAGS = uint160(
    Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
);

struct MineDopplerHookMigratorParams {
    address deployer;
    address sender;
}

function mineDopplerHookMigrator(MineDopplerHookMigratorParams memory params) view returns (bytes32, address) {
    bytes32 baseSalt =
        bytes32(uint256(uint160(msg.sender)) << 96) | (keccak256(abi.encode(type(DopplerHookMigrator).name)) >> 168);

    for (uint96 seed; seed < type(uint96).max; seed++) {
        bytes32 salt = bytes32(uint256(baseSalt) + seed);
        bytes32 guardedSalt = efficientHash({ a: bytes32(uint256(uint160(msg.sender))), b: salt });

        address migrator = computeCreate3Address(guardedSalt, params.deployer);
        if (
            uint160(migrator) & Hooks.ALL_HOOK_MASK == DOPPLER_HOOK_MIGRATOR_FLAGS && migrator.code.length == 0
                && migrator != 0x8bBbE586F9A902c15A759FC134A99a2d28bc20c4
                && migrator != 0xF848fEa3329185529B50228BCb36f3B5A60960C4
        ) {
            return (salt, migrator);
        }
    }

    revert("AirlockMiner: could not find salt");
}

/* ----------------------------------------------------------------------------------- */
/*                                DopplerHookInitializer                               */
/* ----------------------------------------------------------------------------------- */

uint160 constant DOPPLER_HOOK_INITIALIZER_FLAGS = uint160(
    Hooks.BEFORE_INITIALIZE_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG
        | Hooks.AFTER_SWAP_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
);

struct MineDopplerHookInitializerParams {
    address deployer;
    address sender;
}

function mineDopplerHookInitializer(MineDopplerHookInitializerParams memory params) view returns (bytes32, address) {
    bytes32 baseSalt =
        bytes32(uint256(uint160(msg.sender)) << 96) | (keccak256(abi.encode(type(DopplerHookInitializer).name)) >> 168);

    for (uint96 seed; seed < type(uint96).max; seed++) {
        bytes32 salt = bytes32(uint256(baseSalt) + seed);
        bytes32 guardedSalt = efficientHash({ a: bytes32(uint256(uint160(msg.sender))), b: salt });

        address initializer = computeCreate3Address(guardedSalt, params.deployer);
        if (
            uint160(initializer) & Hooks.ALL_HOOK_MASK == DOPPLER_HOOK_INITIALIZER_FLAGS && initializer.code.length == 0
        ) {
            return (salt, initializer);
        }
    }

    revert("AirlockMiner: could not find salt");
}

function computeGuardedSalt(bytes32 salt, address sender) pure returns (bytes32) {
    return efficientHash({ a: bytes32(uint256(uint160(sender))), b: salt });
}

function efficientHash(bytes32 a, bytes32 b) pure returns (bytes32 hash) {
    assembly ("memory-safe") {
        mstore(0x00, a)
        mstore(0x20, b)
        hash := keccak256(0x00, 0x40)
    }
}

function computeCreate3Address(bytes32 guardedSalt, address deployer) pure returns (address computedAddress) {
    assembly ("memory-safe") {
        let ptr := mload(0x40)
        mstore(0x00, deployer)
        mstore8(0x0b, 0xff)
        mstore(0x20, guardedSalt)
        mstore(0x40, hex"21c35dbe1b344a2488cf3321d6ce542f8e9f305544ff09e4993a62319a497c1f")
        mstore(0x14, keccak256(0x0b, 0x55))
        mstore(0x40, ptr)
        mstore(0x00, 0xd694)
        mstore8(0x34, 0x01)
        computedAddress := keccak256(0x1e, 0x17)
    }
}

/* -------------------------------------------------------------------- */
/*                                Doppler                               */
/* -------------------------------------------------------------------- */

uint160 constant DOPPLER_HOOK_FLAGS = uint160(
    Hooks.BEFORE_INITIALIZE_FLAG | Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
        | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.BEFORE_DONATE_FLAG
);

uint256 constant V4_SALT_LIMIT = 2_000_000;

struct MineV4Params {
    address airlock;
    address poolManager;
    uint256 initialSupply;
    uint256 numTokensToSell;
    address numeraire;
    ITokenFactory tokenFactory;
    bytes tokenFactoryData;
    UniswapV4Initializer poolInitializer;
    bytes poolInitializerData;
}

function _v4InitCodeHash(MineV4Params memory params) pure returns (bytes32, bool) {
    (
        uint256 minimumProceeds,
        uint256 maximumProceeds,
        uint256 startingTime,
        uint256 endingTime,
        int24 startingTick,
        int24 endingTick,
        uint256 epochLength,
        int24 gamma,
        bool isToken0,
        uint256 numPDSlugs,
        uint24 lpFee,
    ) = abi.decode(
        params.poolInitializerData,
        (uint256, uint256, uint256, uint256, int24, int24, uint256, int24, bool, uint256, uint24, int24)
    );

    bytes32 dopplerInitHash = keccak256(
        abi.encodePacked(
            type(Doppler).creationCode,
            abi.encode(
                params.poolManager,
                params.numTokensToSell,
                minimumProceeds,
                maximumProceeds,
                startingTime,
                endingTime,
                startingTick,
                endingTick,
                epochLength,
                gamma,
                isToken0,
                numPDSlugs,
                params.poolInitializer,
                lpFee
            )
        )
    );
    return (dopplerInitHash, isToken0);
}

function mineV4(MineV4Params memory params) view returns (bytes32, address, address) {
    (bytes32 dopplerInitHash, bool isToken0) = _v4InitCodeHash(params);

    address deployer = address(params.poolInitializer.deployer());
    DopplerERC20V1Factory tokenFactory = DopplerERC20V1Factory(address(params.tokenFactory));

    for (uint256 salt; salt < V4_SALT_LIMIT; ++salt) {
        address hook = computeCreate2Address(bytes32(salt), dopplerInitHash, deployer);
        address asset = predictDopplerERC20V1Address(tokenFactory, bytes32(salt));

        if (
            uint160(hook) & Hooks.ALL_HOOK_MASK == DOPPLER_HOOK_FLAGS && hook.code.length == 0
                && ((isToken0 && asset < params.numeraire) || (!isToken0 && asset > params.numeraire))
        ) {
            return (bytes32(salt), hook, asset);
        }
    }

    revert("AirlockMiner: could not find salt");
}

/// @notice Mines deployment-scenario salts outside the EVM. Requires Bun, viem and Forge's --ffi flag.
function mineV4Ffi(MineV4Params memory params, Vm vm) returns (bytes32, address, address) {
    (bytes32 hookInitHash, bool isToken0) = _v4InitCodeHash(params);
    address deployer = address(params.poolInitializer.deployer());
    address factory = address(params.tokenFactory);
    bytes32 tokenInitHash = LibClone.initCodeHash(DopplerERC20V1Factory(factory).IMPLEMENTATION());
    string[] memory command = new string[](4);
    command[0] = "bun";
    command[1] = "run";
    command[2] = string.concat(vm.projectRoot(), "/scripts/mine-v4-salt.ts");

    for (uint256 startSalt; startSalt < V4_SALT_LIMIT;) {
        command[3] = vm.toString(
            abi.encode(
                deployer,
                hookInitHash,
                factory,
                tokenInitHash,
                params.numeraire,
                isToken0,
                DOPPLER_HOOK_FLAGS,
                startSalt
            )
        );
        bytes32 salt = abi.decode(vm.ffi(command), (bytes32));
        require(uint256(salt) >= startSalt && uint256(salt) < V4_SALT_LIMIT, "AirlockMiner: invalid FFI salt");
        address hook = computeCreate2Address(salt, hookInitHash, deployer);
        address asset = computeCreate2Address(salt, tokenInitHash, factory);
        require(uint160(hook) & Hooks.ALL_HOOK_MASK == DOPPLER_HOOK_FLAGS, "AirlockMiner: invalid FFI hook");
        require(
            (isToken0 && asset < params.numeraire) || (!isToken0 && asset > params.numeraire),
            "AirlockMiner: invalid FFI token ordering"
        );
        if (hook.code.length == 0) return (salt, hook, asset);
        startSalt = uint256(salt) + 1;
    }
    revert("AirlockMiner: could not find salt");
}

function computeCreate2Address(bytes32 salt, bytes32 initCodeHash, address deployer) pure returns (address) {
    return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), deployer, salt, initCodeHash)))));
}
