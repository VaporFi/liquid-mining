// SPDX-License-Identifier: MIT
pragma solidity 0.8.18;

import {LDateTime} from "../libraries/LDateTime.sol";
import {ReentrancyGuard} from "openzeppelin/contracts/security/ReentrancyGuard.sol";

interface IScheduledMining {
    function getCurrentSeasonId() external view returns (uint256);
    function getSeasonEndTimestamp(uint256 seasonId) external view returns (uint256);
    function getRewardTokenToDistribute(uint256 seasonId) external view returns (uint256);
    function authorized(address account) external view returns (bool);
    function paused() external view returns (bool);
    function facetAddress(bytes4 selector) external view returns (address);
    function startNewSeasonFunded(uint256 reward, uint256 endTimestamp) external;
}

interface IScheduledEmissions {
    function lastSeason() external view returns (uint256);
    function mintedForSeason(uint256 seasonId) external view returns (uint256);
}

/// @notice Permissionless monthly rollover for VaporFi on Avalanche, beginning with season 42.
/// @dev The diamond owner authorizes this contract once. Callers cannot supply parameters,
///      forward arbitrary calls, withdraw tokens, change the schedule, or upgrade this contract.
///      The diamond remains owner-upgradeable. An unexpected direct launch or start-facet change
///      stops this scheduler; recovery requires an explicit owner operation, never catch-up mints.
contract PermissionlessSeasonScheduler is ReentrancyGuard {
    address public constant DIAMOND = 0xAe950fdd0CC79DDE64d3Fffd40fabec3f7ba368B;
    address public constant CONTROLLER = 0x13f4BD34D54613f9a00eB6b844695ecC680836BC;
    address public constant START_FACET = 0x2AFdb8E86eD460eaCF81b36C0CD7974158b60a7E;
    uint256 public constant LAUNCH_WINDOW = 2 days;
    uint256 public constant RETENTION_NUMERATOR = 99_587_830;
    uint256 public constant RETENTION_DENOMINATOR = 100_000_000;

    // Anchor to the allocation actually minted for season 41, not a floating-point recomputation.
    uint256 public lastStartedSeason = 41;
    uint256 public lastReward = 12715751446911618000000;
    uint256 public lastEndTimestamp = 1796083200; // 2026-12-01 00:00 UTC

    struct Schedule {
        uint256 seasonId;
        uint256 reward;
        uint256 opensAt; // strictly after this timestamp, matching the diamond's season-end rule
        uint256 closesAt; // inclusive
        uint256 endTimestamp;
    }

    error WrongChain();
    error UnexpectedSeasonState();
    error StartFacetChanged();
    error NotAuthorized();
    error Paused();
    error TooEarly(uint256 opensAt);
    error LaunchWindowMissed(uint256 closesAt);
    error RewardExhausted();

    event SeasonScheduled(uint256 indexed seasonId, uint256 reward, uint256 endTimestamp, address indexed caller);

    constructor() {
        if (block.chainid != 43114) revert WrongChain();
        _checkState();
    }

    /// @notice Exact next launch parameters. Reverts on unexpected external state.
    function nextSeason() public view returns (Schedule memory schedule) {
        _checkState();
        LDateTime._DateTime memory date = LDateTime.parseTimestamp(lastEndTimestamp);
        // lastEndTimestamp is anchored to a month boundary and only advanced by this contract.
        uint256 end = LDateTime.toTimestamp(
            date.month == 12 ? date.year + 1 : date.year, date.month == 12 ? 1 : date.month + 1, 1
        );
        uint256 reward = (lastReward * RETENTION_NUMERATOR) / RETENTION_DENOMINATOR;
        if (reward == 0) revert RewardExhausted();
        schedule = Schedule(lastStartedSeason + 1, reward, lastEndTimestamp, lastEndTimestamp + LAUNCH_WINDOW, end);
    }

    /// @notice Anyone can trigger the one predetermined season during its launch window.
    function startNextSeason() external nonReentrant {
        Schedule memory schedule = nextSeason();
        if (block.timestamp <= schedule.opensAt) revert TooEarly(schedule.opensAt);
        if (block.timestamp > schedule.closesAt) revert LaunchWindowMissed(schedule.closesAt);
        IScheduledMining mining = IScheduledMining(DIAMOND);
        if (!mining.authorized(address(this))) revert NotAuthorized();
        if (mining.paused()) revert Paused();

        lastStartedSeason = schedule.seasonId;
        lastReward = schedule.reward;
        lastEndTimestamp = schedule.endTimestamp;
        // The existing facet and emissions controller enforce exact funding, mint interval,
        // allocation ceiling, and remaining duration. A failure rolls back our state too.
        mining.startNewSeasonFunded(schedule.reward, schedule.endTimestamp);
        _checkState();
        emit SeasonScheduled(schedule.seasonId, schedule.reward, schedule.endTimestamp, msg.sender);
    }

    function _checkState() private view {
        IScheduledMining mining = IScheduledMining(DIAMOND);
        IScheduledEmissions emissions = IScheduledEmissions(CONTROLLER);
        if (mining.facetAddress(IScheduledMining.startNewSeasonFunded.selector) != START_FACET) {
            revert StartFacetChanged();
        }
        if (
            mining.getCurrentSeasonId() != lastStartedSeason
                || mining.getSeasonEndTimestamp(lastStartedSeason) != lastEndTimestamp
                || mining.getRewardTokenToDistribute(lastStartedSeason) != lastReward
                || emissions.lastSeason() != lastStartedSeason
                || emissions.mintedForSeason(lastStartedSeason) != lastReward
        ) revert UnexpectedSeasonState();
    }
}
