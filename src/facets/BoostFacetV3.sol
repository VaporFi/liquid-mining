// SPDX-License-Identifier: MIT
pragma solidity 0.8.18;

import { IERC20 } from "openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import { AppStorage, UserData, Season } from "../libraries/AppStorage.sol";
import { LPausable } from "../libraries/LPausable.sol";
import { LPercentages } from "../libraries/LPercentages.sol";
import { LStratosphere } from "../libraries/LStratosphere.sol";

/// @title BoostFacetV3
/// @notice Same as BoostFacetV2 (selector, event, storage, math, zero-point paid boost guard),
///         adding LPausable enforcement, shared reentrancy guard, and SafeERC20 for USDC fee collection.
contract BoostFacetV3 {
    using SafeERC20 for IERC20;

    error BoostFacet__InvalidBoostLevel();
    error BoostFacet__BoostAlreadyClaimed();
    error BoostFacet__UserNotParticipated();
    error BoostFacet__InvalidFeeReceivers();
    error BoostFacet__PaidBoostWithoutPoints();
    error BoostFacet__ReentrantCall();

    event ClaimBoost(
        uint256 indexed seasonId,
        address indexed user,
        uint256 boostLevel,
        uint256 _boostPoints,
        uint256 boostFee,
        uint256 tier
    );

    AppStorage s;

    modifier nonReentrant() {
        if (s.reentrancyGuardStatus == 2) revert BoostFacet__ReentrantCall();
        s.reentrancyGuardStatus = 2;
        _;
        s.reentrancyGuardStatus = 1;
    }

    /// @notice Claim daily boost points
    function claimBoost(uint256 _boostLevel) external nonReentrant {
        LPausable.enforceIsUnpaused(s);

        uint256 _seasonId = s.currentSeasonId;
        UserData storage _userData = s.usersData[_seasonId][msg.sender];
        if (_userData.depositAmount == 0) {
            revert BoostFacet__UserNotParticipated();
        }
        if (_userData.lastBoostClaimTimestamp != 0 && block.timestamp - _userData.lastBoostClaimTimestamp < 1 days) {
            revert BoostFacet__BoostAlreadyClaimed();
        }
        (bool isStratosphereMember, uint256 stratosphereTier) = LStratosphere.getDetails(s, msg.sender);
        uint256 _boostFee = _calculateBoostFee(isStratosphereMember, _boostLevel);

        _userData.lastBoostClaimTimestamp = block.timestamp;
        uint256 _boostPercent = _calculateBoostPercent(isStratosphereMember, stratosphereTier, _boostLevel);
        uint256 _boostPointsAmount = _calculatePoints(_userData, _boostPercent, _seasonId);
        if (_boostFee > 0 && _boostPointsAmount == 0) {
            revert BoostFacet__PaidBoostWithoutPoints();
        }
        _userData.boostPoints += _boostPointsAmount;
        _userData.lastBoostClaimAmount = _boostPointsAmount;
        if (_boostFee > 0) {
            _applyBoostFee(_boostFee);
            IERC20(s.feeToken).safeTransferFrom(msg.sender, address(this), _boostFee);
        }
        emit ClaimBoost(_seasonId, msg.sender, _boostLevel, _boostPointsAmount, _boostFee, stratosphereTier);
    }

    function _calculatePoints(
        UserData storage _userData,
        uint256 _boostPercent,
        uint256 _seasonId
    ) internal returns (uint256) {
        if (_boostPercent == 0) {
            return 0;
        }

        Season storage _season = s.seasons[_seasonId];
        uint256 _daysUntilSeasonEnd = (_season.endTimestamp - block.timestamp) / 1 days;

        if (_daysUntilSeasonEnd == 0) {
            return 0;
        }

        uint256 _pointsObtainedTillNow = (_userData.depositPoints + _userData.boostPoints) -
            (_userData.depositAmount * _daysUntilSeasonEnd);

        if (_pointsObtainedTillNow == 0) {
            return 0;
        }
        uint256 points = LPercentages.percentage(_pointsObtainedTillNow, _boostPercent);
        _season.totalPoints += points;
        return points;
    }

    function _applyBoostFee(uint256 _fee) internal {
        address[] storage _receivers = s.boostFeeReceivers;
        uint256[] storage _shares = s.boostFeeReceiversShares;
        uint256 _length = _receivers.length;

        if (_length != _shares.length) {
            revert BoostFacet__InvalidFeeReceivers();
        }
        for (uint256 i; i < _length; ) {
            uint256 _share = LPercentages.percentage(_fee, _shares[i]);
            s.pendingWithdrawals[_receivers[i]][s.feeToken] += _share;
            unchecked {
                ++i;
            }
        }
    }

    function _calculateBoostPercent(
        bool _isStratosphereMember,
        uint256 _tier,
        uint256 _boostLevel
    ) internal view returns (uint256 _boostPercent) {
        if (_isStratosphereMember) {
            _boostPercent = s.boostPercentFromTierToLevel[_tier][_boostLevel];
        } else {
            _boostPercent = s.boostForNonStratMembers;
        }
    }

    function _calculateBoostFee(
        bool _isStratosphereMember,
        uint256 _boostLevel
    ) internal view returns (uint256 _boostFee) {
        if (_isStratosphereMember) {
            _boostFee = s.boostLevelToFee[_boostLevel];
        } else if (!_isStratosphereMember && _boostLevel > 0) {
            revert BoostFacet__InvalidBoostLevel();
        }
    }
}
