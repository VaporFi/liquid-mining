// SPDX-License-Identifier: MIT
pragma solidity 0.8.18;

import { IERC20 } from "openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import { AppStorage, UserData, Season } from "../libraries/AppStorage.sol";

/// @title SeasonClaimFacet
/// @notice Permissionless claim of an ended season's VAPE reward and VPND principal, paid only to the user.
/// @dev Replaces ClaimFacet.automatedClaim/automatedClaimBatch (authorized-only, ignored hasWithdrawnOrRestaked,
///      unchecked transfers, and `continue` before `i++` in the batch). Reward math is identical to ClaimFacet
///      (two floors: share = points * 1e18 / totalPoints, reward = rewardTokensToDistribute * share / 1e18).
///      Only seasons >= FIRST_CLAIMABLE_SEASON are claimable, so season 39 (old VAPE, principal returned by
///      PrincipalReturnFacet) and older accounting stay unreachable.
///
///      Principal and reward are independent entitlements, tracked with the existing fields (no new storage):
///      - principal due: !hasWithdrawnOrRestaked && depositAmount + unlockAmount > 0
///      - reward due:    amountClaimed == 0 && reward > 0
///      `claimPrincipal` pays only the principal, so VPND can leave even if the reward token cannot be transferred
///      (for example a Lossless freeze of the diamond); the reward stays claimable through `claim`.
contract SeasonClaimFacet {
    using SafeERC20 for IERC20;

    /// @dev First season funded in the new VAPE
    uint256 internal constant FIRST_CLAIMABLE_SEASON = 40;

    error SeasonClaimFacet__InvalidSeason();
    error SeasonClaimFacet__InProgressSeason();
    error SeasonClaimFacet__NotEligible(uint8 reason);
    error SeasonClaimFacet__ReentrantCall();

    /// @dev Reasons returned by getClaimable and carried by NotEligible
    uint8 internal constant ELIGIBLE = 0;
    uint8 internal constant NOTHING_DUE = 1; // never had points or principal in this season
    uint8 internal constant ALREADY_SETTLED = 2; // everything that was due has been paid
    uint8 internal constant SEASON_NOT_CLAIMABLE = 3; // getClaimable only

    /// @notice Same signature as ClaimFacet's event so indexers keep working.
    ///         Carries the amounts actually paid in the emitting call.
    event Claim(uint256 indexed seasonId, address indexed user, uint256 rewardsAmount, uint256 depositAmount);

    AppStorage s;

    modifier nonReentrant() {
        if (s.reentrancyGuardStatus == 2) revert SeasonClaimFacet__ReentrantCall();
        s.reentrancyGuardStatus = 2;
        _;
        s.reentrancyGuardStatus = 1;
    }

    //////////////////////
    /// EXTERNAL LOGIC ///
    //////////////////////

    /// @notice Pay `user` whatever is still due for an ended season (reward and/or principal). Anyone may call;
    ///         funds only go to `user`. Reverts if nothing is due.
    function claim(uint256 seasonId, address user) external nonReentrant {
        Season storage season = _claimableSeason(seasonId);
        UserData storage userData = s.usersData[seasonId][user];
        (uint256 reward, uint256 principal) = _due(userData, season);
        if (reward == 0 && principal == 0) revert SeasonClaimFacet__NotEligible(_notDueReason(userData));
        _pay(seasonId, user, season, userData, reward, principal, IERC20(s.rewardToken), IERC20(s.depositToken));
    }

    /// @notice Batch version of claim. Users with nothing due are skipped, not reverted.
    /// @dev Reverts as a whole only if the season itself is not claimable or a transfer fails.
    function claimBatch(uint256 seasonId, address[] calldata users) external nonReentrant {
        Season storage season = _claimableSeason(seasonId);
        IERC20 rewardToken = IERC20(s.rewardToken);
        IERC20 depositToken = IERC20(s.depositToken);
        uint256 length = users.length;
        for (uint256 i; i < length; ) {
            address user = users[i];
            UserData storage userData = s.usersData[seasonId][user];
            (uint256 reward, uint256 principal) = _due(userData, season);
            if (reward != 0 || principal != 0) {
                _pay(seasonId, user, season, userData, reward, principal, rewardToken, depositToken);
            }
            unchecked {
                ++i;
            }
        }
    }

    /// @notice Pay `user` only its principal (deposit token) for an ended season; the reward stays claimable.
    ///         Anyone may call; funds only go to `user`. Reverts if no principal is due.
    function claimPrincipal(uint256 seasonId, address user) external nonReentrant {
        Season storage season = _claimableSeason(seasonId);
        UserData storage userData = s.usersData[seasonId][user];
        (, uint256 principal) = _due(userData, season);
        if (principal == 0) {
            revert SeasonClaimFacet__NotEligible(userData.hasWithdrawnOrRestaked ? ALREADY_SETTLED : NOTHING_DUE);
        }
        _pay(seasonId, user, season, userData, 0, principal, IERC20(address(0)), IERC20(s.depositToken));
    }

    /// @notice What is still due to `user` for `seasonId`
    /// @return claimable True if `claim` would pay something now
    /// @return reward Reward token still due (an estimate while the season is running)
    /// @return principal Deposit token still due (depositAmount + unlockAmount, if not yet paid)
    /// @return reason 0 something due, 1 nothing ever due, 2 everything paid, 3 season not claimable (yet)
    function getClaimable(
        uint256 seasonId,
        address user
    ) external view returns (bool claimable, uint256 reward, uint256 principal, uint8 reason) {
        Season storage season = s.seasons[seasonId];
        UserData storage userData = s.usersData[seasonId][user];
        (reward, principal) = _due(userData, season);
        if (reward == 0 && principal == 0) {
            reason = _notDueReason(userData);
        } else if (!_isClaimableSeason(seasonId, season)) {
            reason = SEASON_NOT_CLAIMABLE;
        }
        claimable = reason == ELIGIBLE;
    }

    //////////////////////
    /// INTERNAL LOGIC ///
    //////////////////////

    function _isClaimableSeason(uint256 seasonId, Season storage season) internal view returns (bool) {
        return
            seasonId >= FIRST_CLAIMABLE_SEASON &&
            seasonId <= s.currentSeasonId &&
            season.endTimestamp != 0 &&
            season.endTimestamp < block.timestamp;
    }

    function _claimableSeason(uint256 seasonId) internal view returns (Season storage season) {
        if (seasonId < FIRST_CLAIMABLE_SEASON || seasonId > s.currentSeasonId) {
            revert SeasonClaimFacet__InvalidSeason();
        }
        season = s.seasons[seasonId];
        uint256 endTimestamp = season.endTimestamp;
        if (endTimestamp == 0) revert SeasonClaimFacet__InvalidSeason();
        // Same boundary as ClaimFacet: claimable strictly after the end timestamp.
        if (endTimestamp >= block.timestamp) revert SeasonClaimFacet__InProgressSeason();
    }

    /// @dev Amounts still due. The reward is 0 once paid (amountClaimed != 0) or if it rounds to 0.
    function _due(
        UserData storage userData,
        Season storage season
    ) internal view returns (uint256 reward, uint256 principal) {
        if (userData.amountClaimed == 0) {
            uint256 points = userData.depositPoints + userData.boostPoints;
            if (points != 0) {
                uint256 userShare = (points * 1e18) / season.totalPoints;
                reward = (season.rewardTokensToDistribute * userShare) / 1e18;
            }
        }
        if (!userData.hasWithdrawnOrRestaked) {
            principal = userData.depositAmount + userData.unlockAmount;
        }
    }

    function _notDueReason(UserData storage userData) internal view returns (uint8) {
        bool participated = userData.hasWithdrawnOrRestaked ||
            userData.amountClaimed != 0 ||
            userData.depositPoints != 0 ||
            userData.boostPoints != 0;
        return participated ? ALREADY_SETTLED : NOTHING_DUE;
    }

    /// @dev Effects (flags and season accounting) before any transfer; transfers only to `user`.
    ///      A reward payment always settles the principal side too (claim pays both together); a principal-only
    ///      payment leaves amountClaimed at 0 so the reward stays due.
    function _pay(
        uint256 seasonId,
        address user,
        Season storage season,
        UserData storage userData,
        uint256 reward,
        uint256 principal,
        IERC20 rewardToken,
        IERC20 depositToken
    ) internal {
        if (reward != 0) {
            userData.amountClaimed = reward;
            season.rewardTokenBalance -= reward; // checked: a season can never pay out more than it was given
            season.totalClaimAmount += reward;
        }
        if (principal != 0 || reward != 0) {
            // claim settles the user; claimPrincipal (reward == 0 here) only reaches this with principal != 0
            userData.hasWithdrawnOrRestaked = true;
            userData.unlockAmount = 0;
            userData.unlockTimestamp = 0;
        }

        if (reward != 0) rewardToken.safeTransfer(user, reward);
        if (principal != 0) depositToken.safeTransfer(user, principal);

        emit Claim(seasonId, user, reward, principal);
    }
}
