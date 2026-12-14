// SPDX-License-Identifier: MIT
pragma solidity 0.8.18;

import { IERC20 } from "openzeppelin/contracts/token/ERC20/IERC20.sol";

import { AppStorage, Season } from "../libraries/AppStorage.sol";
import { LAuthorizable } from "../libraries/LAuthorizable.sol";
import { IEmissionsManager } from "../interfaces/IEmissionsManager.sol";

/// @notice The emissions manager must say which token it mints (LiquidMiningEmissionsController.token()).
interface IEmissionsManagerToken {
    function token() external view returns (address);
}

/// @title SeasonStartFacet
/// @notice Starts a new season and funds it in the same transaction.
/// @dev Replaces DiamondManagerFacet.startNewSeason / startNewSeasonWithDuration / startNewSeasonWithEndTimestamp /
///      claimTokensForSeason, which must be unrouted in the same cut. With separate start and fund transactions a
///      failed or omitted mint left a season whose `rewardTokenBalance` was credited on paper only, and its claims
///      spent other seasons' pooled reward tokens. Here the season exists only if the diamond's reward-token balance
///      rose by exactly the season amount; otherwise the whole call reverts and no season is written.
contract SeasonStartFacet {
    error SeasonStartFacet__SeasonNotFinished();
    error SeasonStartFacet__NotConfigured();
    error SeasonStartFacet__RewardTokenMismatch(address rewardToken, address managerToken);
    error SeasonStartFacet__FundingMismatch(uint256 expected, uint256 received);
    error SeasonStartFacet__ReentrantCall();

    /// @notice Same events as DiamondManagerFacet so indexers keep working
    event SeasonStarted(uint256 indexed seasonId, uint256 rewardTokenToDistribute);
    event VapeClaimedForSeason(uint256 indexed seasonId);

    AppStorage s;

    modifier nonReentrant() {
        if (s.reentrancyGuardStatus == 2) revert SeasonStartFacet__ReentrantCall();
        s.reentrancyGuardStatus = 2;
        _;
        s.reentrancyGuardStatus = 1;
    }

    /// @notice Start the next season ending at `_endTimestamp` and mint its `_rewardTokenToDistribute` to the diamond
    /// @dev Authorized only. Amount and end bounds are enforced by the emissions manager (the controller).
    ///      The diamond's reward token must be the token the manager mints, so a missed setRewardToken or a stale
    ///      manager pointer fails here with a clear error (the exact balance check below would also catch it).
    function startNewSeasonFunded(uint256 _rewardTokenToDistribute, uint256 _endTimestamp) external nonReentrant {
        LAuthorizable.enforceIsAuthorized(s, msg.sender);

        uint256 _currentSeason = s.currentSeasonId;
        if (_currentSeason != 0 && s.seasons[_currentSeason].endTimestamp >= block.timestamp) {
            revert SeasonStartFacet__SeasonNotFinished();
        }

        address _manager = s.emissionsManager;
        address _rewardToken = s.rewardToken;
        if (_manager == address(0) || _rewardToken == address(0)) revert SeasonStartFacet__NotConfigured();
        address _managerToken = IEmissionsManagerToken(_manager).token();
        if (_managerToken != _rewardToken) revert SeasonStartFacet__RewardTokenMismatch(_rewardToken, _managerToken);

        // Written exactly like DiamondManagerFacet.startNewSeasonWithEndTimestamp.
        uint256 _newSeasonId = _currentSeason + 1;
        s.currentSeasonId = _newSeasonId;
        Season storage season = s.seasons[_newSeasonId];
        season.id = _newSeasonId;
        season.startTimestamp = block.timestamp;
        season.endTimestamp = _endTimestamp;
        season.rewardTokensToDistribute = _rewardTokenToDistribute;
        season.rewardTokenBalance = _rewardTokenToDistribute;
        emit SeasonStarted(_newSeasonId, _rewardTokenToDistribute);

        // The manager reads the season written above (id, amount, end) and mints to the diamond.
        IERC20 rewardToken = IERC20(_rewardToken);
        uint256 balanceBefore = rewardToken.balanceOf(address(this));
        IEmissionsManager(_manager).mintLiquidMining();
        uint256 balanceAfter = rewardToken.balanceOf(address(this));
        if (balanceAfter < balanceBefore || balanceAfter - balanceBefore != _rewardTokenToDistribute) {
            revert SeasonStartFacet__FundingMismatch(
                _rewardTokenToDistribute,
                balanceAfter < balanceBefore ? 0 : balanceAfter - balanceBefore
            );
        }
        emit VapeClaimedForSeason(_newSeasonId);
    }
}
