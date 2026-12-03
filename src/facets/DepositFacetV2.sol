// SPDX-License-Identifier: MIT
pragma solidity 0.8.18;

import { IERC20 } from "openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import { AppStorage, UserData, Season } from "../libraries/AppStorage.sol";

/// @title DepositFacetV2
/// @notice Deposits VPND into the current season. Same selector and accounting as DepositFacet, with two fixes:
///         1. `deposit(0)` is rejected. It re-pointed `addressToLastSeasonId` without depositing anything.
///         2. A deposit that would re-point `addressToLastSeasonId` away from a season where the caller still has
///            an unwithdrawn `unlockAmount` is rejected with the (previously declared but unused)
///            `DepositFacet__FundsInPrevSeason`. `withdrawUnlocked` only reads the last season, so such a deposit
///            (of any size) orphaned the pending unlock. The user withdraws or claims it first.
///         The VPND transfer uses SafeERC20; VPND returns true or reverts, so this does not change semantics.
contract DepositFacetV2 {
    using SafeERC20 for IERC20;

    // Same names (and therefore selectors) as DepositFacet so existing error decoding keeps working.
    error DepositFacet__NotEnoughTokenBalance();
    error DepositFacet__ReentrancyGuard__ReentrantCall();
    error DepositFacet__SeasonEnded();
    error DepositFacet__FundsInPrevSeason();
    error DepositFacet__InvalidMiningPass();
    error DepositFacet__Less_Than_One_Day();
    error DepositFacet__ZeroAmount();

    /// @notice Same event as DepositFacet
    event Deposit(uint256 indexed seasonId, address indexed user, uint256 amount);

    AppStorage s;

    modifier nonReentrant() {
        if (s.reentrancyGuardStatus == 2) revert DepositFacet__ReentrancyGuard__ReentrantCall();
        s.reentrancyGuardStatus = 2;
        _;
        s.reentrancyGuardStatus = 1;
    }

    /// @notice Deposit token to the contract
    /// @param _amount Amount of token to deposit, must be greater than zero
    function deposit(uint256 _amount) external nonReentrant {
        if (_amount == 0) revert DepositFacet__ZeroAmount();

        IERC20 _depositToken = IERC20(s.depositToken);
        uint256 _currentSeasonId = s.currentSeasonId;
        // checks
        if (_amount > _depositToken.balanceOf(msg.sender)) {
            revert DepositFacet__NotEnoughTokenBalance();
        }

        uint256 _lastSeasonId = s.addressToLastSeasonId[msg.sender];
        if (_lastSeasonId != _currentSeasonId && s.usersData[_lastSeasonId][msg.sender].unlockAmount != 0) {
            revert DepositFacet__FundsInPrevSeason();
        }

        UserData storage _userDataForCurrentSeason = s.usersData[_currentSeasonId][msg.sender];

        if (
            _userDataForCurrentSeason.depositAmount + _amount >
            s.miningPassTierToDepositLimit[_userDataForCurrentSeason.miningPassTier]
        ) {
            revert DepositFacet__InvalidMiningPass();
        }

        // effects
        if (_userDataForCurrentSeason.depositAmount == 0) {
            _userDataForCurrentSeason.lastBoostClaimTimestamp = block.timestamp; //BoostFacet#_calculatePoints over/underflow fix
        }
        s.addressToLastSeasonId[msg.sender] = _currentSeasonId;

        _applyPoints(_amount, _currentSeasonId, _userDataForCurrentSeason);

        // interactions
        _depositToken.safeTransferFrom(msg.sender, address(this), _amount);

        emit Deposit(_currentSeasonId, msg.sender, _amount);
    }

    /// @notice Apply points
    /// @param _amount Amount of token to apply points
    function _applyPoints(uint256 _amount, uint256 _seasonId, UserData storage _userData) internal {
        Season storage _season = s.seasons[_seasonId];
        if (block.timestamp > _season.endTimestamp) {
            revert DepositFacet__SeasonEnded();
        }
        uint256 _daysUntilSeasonEnd = (_season.endTimestamp - block.timestamp) / 1 days;
        if (_daysUntilSeasonEnd == 0) {
            revert DepositFacet__Less_Than_One_Day();
        }
        _userData.depositAmount += _amount;
        _userData.depositPoints += _amount * _daysUntilSeasonEnd;
        _season.totalDepositAmount += _amount;
        _season.totalPoints += _amount * _daysUntilSeasonEnd;
    }
}
