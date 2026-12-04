// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import { Script } from "forge-std/Script.sol";

interface IMainnetScript {
    function setUp() external;
    function run() external;
}

abstract contract AllMainnetsScript is Script {
    function _runAllMainnets(string memory artifactPrefix) internal {
        string[7] memory suffixes = [string("Ethereum"), "Bsc", "Monad", "Robinhood", "Arc", "Base", "Arbitrum"];

        for (uint256 i; i < suffixes.length; ++i) {
            // Wrapper creation is local, outside the wrapper's broadcast sections.
            IMainnetScript wrapper = IMainnetScript(deployCode(string.concat(artifactPrefix, suffixes[i])));
            vm.makePersistent(address(wrapper));
            wrapper.setUp();
            wrapper.run();
            vm.revokePersistent(address(wrapper));
        }
    }
}
