// SPDX-License-Identifier: MIT
pragma solidity 0.8.18;

import { IERC20 } from "openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import { AppStorage, UserData, Season } from "../libraries/AppStorage.sol";
import { LPercentages } from "../libraries/LPercentages.sol";

/// @title UnlockFacetV2
/// @notice Instant Exit for active Liquid Mining positions (0h wait, configurable s.unlockFee in bps).
/// @dev Replaces UnlockFacet's 72h cooldown with immediate VPND payout via SafeERC20:
///      - Intentionally NOT gated by s.paused so users can always exit their principal.
///      - Preserves WithdrawFacet.withdrawUnlocked for any historical pending unlocks (never mutates unlockAmount/unlockTimestamp).
///      - Rejects already-settled users (hasWithdrawnOrRestaked) as defence-in-depth.
///      - Rejects zero amounts and post-season calls (after season end, users should claim principal free via SeasonClaimFacet).
///      - Exposes getUnlockFee() so frontends read the live configured fee dynamically.
contract UnlockFacetV2 {
    using SafeERC20 for IERC20;

    // Preserved error names/selectors + defence-in-depth & slippage errors
    error UnlockFacet__InvalidAmount();
    error UnlockFacet__AlreadyUnlocked();
    error UnlockFacet__InvalidFeeReceivers();
    error UnlockFacet__InvalidUnlock();
    error UnlockFacet__AlreadySettled();
    error UnlockFacet__ReentrantCall();
    error UnlockFacet__FeeExceedsMax(uint256 actualFeeBps, uint256 maxFeeBps);

    /// @notice Preserved event signatures for indexers (Ponder tracks gross unlocks on Unlocked and net payouts on WithdrawUnlockedVPND)
    event Unlocked(uint256 indexed seasonId, address indexed user, uint256 amount, uint256 unlockFee);
    event WithdrawUnlockedVPND(uint256 indexed seasonId, address indexed to, uint256 amount);

    AppStorage s;

    /// @notice Instant Exit has a 0-second cooldown
    uint256 public constant COOLDOWN_PERIOD = 0;

    modifier nonReentrant() {
        if (s.reentrancyGuardStatus == 2) revert UnlockFacet__ReentrantCall();
        s.reentrancyGuardStatus = 2;
        _;
        s.reentrancyGuardStatus = 1;
    }

    /// @notice Immediately unlock `_amount` VPND from the current season, minus the configured `s.unlockFee`
    /// @param _amount Amount of locked VPND to unlock (must be > 0 and <= user's current depositAmount)
    function unlock(uint256 _amount) external nonReentrant {
        _unlock(_amount, type(uint256).max);
    }

    /// @notice Immediately unlock `_amount` VPND only if the configured `s.unlockFee` is <= `_maxFeeBps`
    /// @dev Preferred UI entry point: reverts cleanly on pre-cut diamonds (unrouted selector) and protects users
    ///      against fee changes between quote and execution.
    /// @param _amount Amount of locked VPND to unlock
    /// @param _maxFeeBps Maximum acceptable exit fee in basis points (10_000 = 100%)
    function unlockWithMaxFee(uint256 _amount, uint256 _maxFeeBps) external nonReentrant {
        _unlock(_amount, _maxFeeBps);
    }

    function _unlock(uint256 _amount, uint256 _maxFeeBps) internal {
        uint256 _currentSeasonId = s.currentSeasonId;
        UserData storage _userData = s.usersData[_currentSeasonId][msg.sender];
        Season storage _currentSeason = s.seasons[_currentSeasonId];
        uint256 _seasonEndTimestamp = _currentSeason.endTimestamp;

        if (_userData.hasWithdrawnOrRestaked) {
            revert UnlockFacet__AlreadySettled();
        }
        if (_amount == 0 || _userData.depositAmount < _amount) {
            revert UnlockFacet__InvalidAmount();
        }
        if (block.timestamp >= _seasonEndTimestamp) {
            revert UnlockFacet__InvalidUnlock();
        }

        uint256 _unlockFeeBps = s.unlockFee;
        if (_unlockFeeBps > _maxFeeBps) {
            revert UnlockFacet__FeeExceedsMax(_unlockFeeBps, _maxFeeBps);
        }

        // Effects: deduct remaining-day points, reduce depositAmount, credit unlock fee shares
        _deductPoints(_amount, _seasonEndTimestamp, _userData, _currentSeason);

        uint256 _fee = LPercentages.percentage(_amount, _unlockFeeBps);
        if (_fee > 0) {
            _applyUnlockFee(_fee);
        }

        uint256 _payout = _amount - _fee;

        // Interaction: transfer net VPND immediately to msg.sender
        if (_payout > 0) {
            IERC20(s.depositToken).safeTransfer(msg.sender, _payout);
        }

        emit Unlocked(_currentSeasonId, msg.sender, _amount, _fee);
        if (_payout > 0) {
            emit WithdrawUnlockedVPND(_currentSeasonId, msg.sender, _payout);
        }
    }

    /// @notice Current instant-exit fee in basis points (10_000 = 100%, e.g. 500 = 5%)
    function getUnlockFee() external view returns (uint256) {
        return s.unlockFee;
    }

    function _deductPoints(
        uint256 _amount,
        uint256 _seasonEndTimestamp,
        UserData storage _userData,
        Season storage _season
    ) internal {
        uint256 _daysUntilSeasonEnd = (_seasonEndTimestamp - block.timestamp) / 1 days;
        uint256 _pointsToDeduct = _amount * _daysUntilSeasonEnd;
        _userData.depositAmount -= _amount;
        _userData.depositPoints -= _pointsToDeduct;
        _season.totalDepositAmount -= _amount;
        _season.totalPoints -= _pointsToDeduct;
    }

    function _applyUnlockFee(uint256 _fee) internal {
        address[] memory _receivers = s.unlockFeeReceivers;
        uint256[] memory _shares = s.unlockFeeReceiversShares;
        uint256 _length = _receivers.length;

        if (_length != _shares.length) {
            revert UnlockFacet__InvalidFeeReceivers();
        }
        for (uint256 i; i < _length; ) {
            uint256 _share = LPercentages.percentage(_fee, _shares[i]);
            s.pendingWithdrawals[_receivers[i]][s.depositToken] += _share;
            unchecked {
                ++i;
            }
        }
    }
}
