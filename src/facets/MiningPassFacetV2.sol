// SPDX-License-Identifier: MIT
pragma solidity 0.8.18;

import { IERC20 } from "openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import { AppStorage, UserData, Season } from "../libraries/AppStorage.sol";
import { LPausable } from "../libraries/LPausable.sol";
import { LPercentages } from "../libraries/LPercentages.sol";

/// @title MiningPassFacetV2
/// @notice Facet in charge of purchasing and upgrading mining passes, with pause enforcement,
///         reentrancy guard, CEI ordering, and SafeERC20.
contract MiningPassFacetV2 {
    using SafeERC20 for IERC20;

    // Preserve exact error names/selectors from MiningPassFacet + slippage & deposit-cutoff guards
    error MiningPassFacet__InvalidTier();
    error MiningPassFacet__AlreadyPurchased();
    error MiningPassFacet__InsufficientBalance();
    error MiningPassFacet__SeasonEnded();
    error MiningPassFacet__InvalidFeeReceivers();
    error MiningPassFacet__ReentrantCall();
    error MiningPassFacet__DepositsClosed();
    error MiningPassFacet__FeeExceedsMax(uint256 actualFee, uint256 maxFee);

    event MiningPassPurchase(uint256 indexed seasonId, address indexed user, uint256 indexed tier, uint256 fee);

    AppStorage s;

    modifier nonReentrant() {
        if (s.reentrancyGuardStatus == 2) revert MiningPassFacet__ReentrantCall();
        s.reentrancyGuardStatus = 2;
        _;
        s.reentrancyGuardStatus = 1;
    }

    /// @notice Purchase or upgrade a mining pass for the current season
    /// @param _tier Target tier of mining pass to purchase
    function purchase(uint256 _tier) external nonReentrant {
        _purchase(_tier, type(uint256).max);
    }

    /// @notice Purchase or upgrade a mining pass only if the live fee is <= `_maxFee`
    /// @dev Preferred UI entry point: protects users with existing USDC allowances against fee increases
    ///      between quote and execution.
    function purchaseWithMaxFee(uint256 _tier, uint256 _maxFee) external nonReentrant {
        _purchase(_tier, _maxFee);
    }

    function _purchase(uint256 _tier, uint256 _maxFee) internal {
        LPausable.enforceIsUnpaused(s);

        uint256 feeForPassedTier = s.miningPassTierToFee[_tier];
        IERC20 _feeToken = IERC20(s.feeToken);
        uint256 _currentSeasonId = s.currentSeasonId;
        UserData storage _userData = s.usersData[_currentSeasonId][msg.sender];
        Season storage _currentSeason = s.seasons[_currentSeasonId];

        if (_tier == 0 || _tier <= _userData.miningPassTier || feeForPassedTier == 0) {
            revert MiningPassFacet__InvalidTier();
        }

        if (_currentSeason.endTimestamp <= block.timestamp) {
            revert MiningPassFacet__SeasonEnded();
        }

        // Prevent selling passes in the final <24h after DepositFacet closes new deposits
        if ((_currentSeason.endTimestamp - block.timestamp) / 1 days == 0) {
            revert MiningPassFacet__DepositsClosed();
        }

        uint256 _fee = getMiningPassFee(msg.sender, _tier);
        if (_fee > _maxFee) {
            revert MiningPassFacet__FeeExceedsMax(_fee, _maxFee);
        }

        if (_feeToken.balanceOf(msg.sender) < _fee) {
            revert MiningPassFacet__InsufficientBalance();
        }

        // Effects before external token transfer
        if (_fee > 0) {
            _applyMiningPassFee(_fee);
        }
        _userData.miningPassTier = _tier;

        if (_fee > 0) {
            _feeToken.safeTransferFrom(msg.sender, address(this), _fee);
        }

        emit MiningPassPurchase(_currentSeasonId, msg.sender, _tier, _fee);
    }

    /// @notice Fee for purchasing or upgrading to `_tier` for `_user`
    function getMiningPassFee(address _user, uint256 _tier) public view returns (uint256 _fee) {
        uint256 feeForPassedTier = s.miningPassTierToFee[_tier];
        uint256 _currentSeasonId = s.currentSeasonId;
        UserData storage _userData = s.usersData[_currentSeasonId][_user];
        Season storage _currentSeason = s.seasons[_currentSeasonId];

        if (_tier == 0 || _tier <= _userData.miningPassTier || feeForPassedTier == 0) {
            revert MiningPassFacet__InvalidTier();
        }

        _fee = feeForPassedTier - s.miningPassTierToFee[_userData.miningPassTier];

        if (_currentSeason.endTimestamp <= block.timestamp) {
            revert MiningPassFacet__SeasonEnded();
        }

        if (block.timestamp - _currentSeason.startTimestamp >= 14 days) {
            _fee = _fee / 2;
        } else if (block.timestamp - _currentSeason.startTimestamp >= 7 days) {
            _fee = _fee - _fee / 4;
        }
    }

    /// @notice Get user's mining pass tier and deposit limit
    function miningPassOf(address _user) external view returns (uint256 _tier, uint256 _depositLimit) {
        UserData memory _userData = s.usersData[s.currentSeasonId][_user];
        return (_userData.miningPassTier, s.miningPassTierToDepositLimit[_userData.miningPassTier]);
    }

    function _applyMiningPassFee(uint256 _fee) internal {
        address[] memory _receivers = s.miningPassFeeReceivers;
        uint256[] memory _shares = s.miningPassFeeReceiversShares;
        uint256 _length = _receivers.length;

        if (_length != _shares.length) {
            revert MiningPassFacet__InvalidFeeReceivers();
        }
        for (uint256 i; i < _length; ) {
            uint256 _share = LPercentages.percentage(_fee, _shares[i]);
            s.pendingWithdrawals[_receivers[i]][s.feeToken] += _share;
            unchecked {
                ++i;
            }
        }
    }
}
