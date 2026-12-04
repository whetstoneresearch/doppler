// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import { IGovernor } from "@openzeppelin/governance/IGovernor.sol";
import { TimelockController } from "@openzeppelin/governance/TimelockController.sol";
import { Test } from "forge-std/Test.sol";
import { LibClone } from "solady/utils/LibClone.sol";
import { Governance, ProposalPeriodNotStarted } from "src/governance/Governance.sol";
import { GovernanceFactory } from "src/governance/GovernanceFactory.sol";
import { DopplerERC20V1, VestingSchedule } from "src/tokens/DopplerERC20V1.sol";

contract GovernanceTarget {
    uint256 public value;

    function setValue(uint256 value_) external {
        value = value_;
    }
}

contract GovernanceFactoryTest is Test {
    uint256 internal constant INITIAL_SUPPLY = 1e26;
    uint256 internal constant VESTED_VOTER_ALLOCATION = 1e25;
    uint48 internal constant VOTING_DELAY = 1;
    uint32 internal constant VOTING_PERIOD = 5;
    uint256 internal constant PROPOSAL_THRESHOLD = VESTED_VOTER_ALLOCATION / 2;

    address internal voter = makeAddr("voter");
    address internal liquidRecipient = makeAddr("liquidRecipient");

    DopplerERC20V1 internal token;
    GovernanceFactory internal factory;
    Governance internal governance;
    TimelockController internal timelock;
    GovernanceTarget internal target;

    function setUp() public {
        DopplerERC20V1 implementation = new DopplerERC20V1();
        token = DopplerERC20V1(LibClone.clone(address(implementation)));

        VestingSchedule[] memory schedules = new VestingSchedule[](1);
        schedules[0] = VestingSchedule({ cliff: 0, duration: 1 days });
        address[] memory beneficiaries = new address[](1);
        beneficiaries[0] = voter;
        uint256[] memory scheduleIds = new uint256[](1);
        scheduleIds[0] = 0;
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = VESTED_VOTER_ALLOCATION;

        token.initialize(
            "Governance Token",
            "GOV",
            INITIAL_SUPPLY,
            liquidRecipient,
            address(this),
            schedules,
            beneficiaries,
            scheduleIds,
            amounts,
            "ipfs://governance-token",
            0,
            0,
            address(0),
            new address[](0)
        );

        vm.prank(voter);
        token.delegate(voter);

        factory = new GovernanceFactory(address(this));
        (address governance_, address timelock_) =
            factory.create(address(token), abi.encode("Doppler", VOTING_DELAY, VOTING_PERIOD, PROPOSAL_THRESHOLD));
        governance = Governance(payable(governance_));
        timelock = TimelockController(payable(timelock_));
        target = new GovernanceTarget();
    }

    function test_create_ConfiguresGovernanceAndTimelock() public view {
        assertEq(governance.name(), "Doppler Governance");
        assertEq(address(governance.token()), address(token));
        assertEq(token.clock(), uint48(block.timestamp));
        assertEq(token.CLOCK_MODE(), "mode=timestamp");
        assertEq(governance.clock(), uint48(block.timestamp));
        assertEq(governance.CLOCK_MODE(), "mode=timestamp");
        assertEq(governance.votingDelay(), VOTING_DELAY);
        assertEq(governance.votingPeriod(), VOTING_PERIOD);
        assertEq(governance.proposalThreshold(), PROPOSAL_THRESHOLD);
        assertEq(timelock.getMinDelay(), 1 days);
        assertTrue(timelock.hasRole(timelock.PROPOSER_ROLE(), address(governance)));
        assertTrue(timelock.hasRole(timelock.CANCELLER_ROLE(), address(governance)));
        assertTrue(timelock.hasRole(timelock.EXECUTOR_ROLE(), address(0)));
        assertFalse(timelock.hasRole(timelock.DEFAULT_ADMIN_ROLE(), address(factory)));
    }

    function test_quorum_UsesDopplerPastTotalSupplyWrapper() public {
        uint256 supplyTimepoint = token.clock();
        vm.warp(supplyTimepoint + 1);

        assertEq(token.getPastTotalSupply(supplyTimepoint), INITIAL_SUPPLY);
        assertEq(token.getPastVotesTotalSupply(supplyTimepoint), INITIAL_SUPPLY);
        assertEq(governance.quorum(supplyTimepoint), INITIAL_SUPPLY * 8 / 100);
    }

    function test_propose_RevertsBeforeProposalPeriodStarts() public {
        (address[] memory targets, uint256[] memory values, bytes[] memory calldatas) = _proposalCall(42);
        vm.warp(token.clock() + 1);

        vm.prank(voter);
        vm.expectRevert(ProposalPeriodNotStarted.selector);
        governance.propose(targets, values, calldatas, "Set value");
    }

    function test_governanceLifecycle_VestedVotesProposeVoteQueueAndExecute() public {
        uint256 newValue = 42;
        string memory description = "Set value";
        (address[] memory targets, uint256[] memory values, bytes[] memory calldatas) = _proposalCall(newValue);

        vm.warp(governance.proposalPeriodStart());
        vm.prank(voter);
        uint256 proposalId = governance.propose(targets, values, calldatas, description);
        assertEq(uint256(governance.state(proposalId)), uint256(IGovernor.ProposalState.Pending));

        uint256 snapshot = governance.proposalSnapshot(proposalId);
        vm.warp(snapshot + 1);
        assertEq(uint256(governance.state(proposalId)), uint256(IGovernor.ProposalState.Active));

        token.releaseFor(voter, 0, 0);
        assertEq(token.getVotes(voter), VESTED_VOTER_ALLOCATION, "Claim should preserve current votes");

        vm.prank(voter);
        uint256 weight = governance.castVote(proposalId, 1);
        assertEq(weight, VESTED_VOTER_ALLOCATION, "Governor should read vested voting power at the snapshot");

        (, uint256 forVotes,) = governance.proposalVotes(proposalId);
        assertEq(forVotes, VESTED_VOTER_ALLOCATION);

        vm.warp(governance.proposalDeadline(proposalId) + 1);
        assertEq(uint256(governance.state(proposalId)), uint256(IGovernor.ProposalState.Succeeded));

        bytes32 descriptionHash = keccak256(bytes(description));
        governance.queue(targets, values, calldatas, descriptionHash);
        assertEq(uint256(governance.state(proposalId)), uint256(IGovernor.ProposalState.Queued));

        vm.warp(block.timestamp + timelock.getMinDelay());
        governance.execute(targets, values, calldatas, descriptionHash);

        assertEq(uint256(governance.state(proposalId)), uint256(IGovernor.ProposalState.Executed));
        assertEq(target.value(), newValue);
    }

    function test_clock_DoesNotAdvanceWithBlockNumber() public {
        uint48 timepoint = token.clock();
        vm.roll(block.number + 100);

        assertEq(token.clock(), timepoint);
        assertEq(governance.clock(), timepoint);

        vm.warp(timepoint + 1);
        assertEq(token.clock(), timepoint + 1);
        assertEq(governance.clock(), timepoint + 1);
    }

    function _proposalCall(uint256 value_)
        internal
        view
        returns (address[] memory targets, uint256[] memory values, bytes[] memory calldatas)
    {
        targets = new address[](1);
        targets[0] = address(target);
        values = new uint256[](1);
        calldatas = new bytes[](1);
        calldatas[0] = abi.encodeCall(GovernanceTarget.setValue, (value_));
    }
}
