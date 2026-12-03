// SPDX-License-Identifier: MIT
pragma solidity 0.8.18;

import { IERC20 } from "openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import { AppStorage, UserData, Season } from "../libraries/AppStorage.sol";
import { LPausable } from "../libraries/LPausable.sol";
import { LPercentages } from "../libraries/LPercentages.sol";

/// @title DepositFacetV3
/// @notice Deposits VPND into the current season with pause enforcement and atomic pass-upgrade + deposit.
/// @dev Preserves DepositFacetV2 selector (0xb6b55f25), events, error names/selectors, and guards:
///      - Enforces LPausable (s.paused) on deposit and purchaseAndDeposit.
///      - Rejects zero deposit amounts (DepositFacet__ZeroAmount).
///      - Rejects deposits that would orphan a previous season's pending unlock (DepositFacet__FundsInPrevSeason).
///      - Uses SafeERC20 for both VPND and USDC transfers and shared AppStorage reentrancy guard.
///      - Adds purchaseAndDeposit(uint256 _tier, uint256 _amount) to atomically upgrade a user's Mining Pass
///        (when _tier > currentTier) and deposit VPND in a single transaction.
contract DepositFacetV3 {
    using SafeERC20 for IERC20;

    // DepositFacet / DepositFacetV2 errors (preserved selectors)
    error DepositFacet__NotEnoughTokenBalance();
    error DepositFacet__ReentrancyGuard__ReentrantCall();
    error DepositFacet__SeasonEnded();
    error DepositFacet__FundsInPrevSeason();
    error DepositFacet__InvalidMiningPass();
    error DepositFacet__Less_Than_One_Day();
    error DepositFacet__ZeroAmount();

    // MiningPassFacet errors (preserved selectors + fee ceiling guard)
    error MiningPassFacet__InvalidTier();
    error MiningPassFacet__InsufficientBalance();
    error MiningPassFacet__SeasonEnded();
    error MiningPassFacet__InvalidFeeReceivers();
    error MiningPassFacet__FeeExceedsMax(uint256 actualFee, uint256 maxFee);

    /// @notice Same events as DepositFacet and MiningPassFacet so indexers keep working
    event Deposit(uint256 indexed seasonId, address indexed user, uint256 amount);
    event MiningPassPurchase(uint256 indexed seasonId, address indexed user, uint256 indexed tier, uint256 fee);

    AppStorage s;

    modifier nonReentrant() {
        if (s.reentrancyGuardStatus == 2) revert DepositFacet__ReentrancyGuard__ReentrantCall();
        s.reentrancyGuardStatus = 2;
        _;
        s.reentrancyGuardStatus = 1;
    }

    /// @notice Deposit VPND into the current season
    /// @param _amount Amount of VPND to deposit, must be greater than zero
    function deposit(uint256 _amount) external nonReentrant {
        LPausable.enforceIsUnpaused(s);
        _deposit(_amount);
    }

    /// @notice Atomically upgrade Mining Pass (if _tier > current tier) and deposit VPND in one transaction
    /// @param _tier Target Mining Pass tier (if <= current tier, pass purchase is skipped and deposit proceeds)
    /// @param _amount Amount of VPND to deposit, must be greater than zero
    function purchaseAndDeposit(uint256 _tier, uint256 _amount) external nonReentrant {
        _purchaseAndDeposit(_tier, _amount, type(uint256).max);
    }

    /// @notice Atomically upgrade Mining Pass (only if fee <= `_maxFee`) and deposit VPND in one transaction
    /// @dev Preferred UI entry point: protects users with existing USDC allowances against pass fee increases
    ///      between quote and execution.
    function purchaseAndDepositWithMaxFee(uint256 _tier, uint256 _amount, uint256 _maxFee) external nonReentrant {
        _purchaseAndDeposit(_tier, _amount, _maxFee);
    }

    function _purchaseAndDeposit(uint256 _tier, uint256 _amount, uint256 _maxFee) internal {
        LPausable.enforceIsUnpaused(s);
        if (_amount == 0) revert DepositFacet__ZeroAmount();

        uint256 _currentSeasonId = s.currentSeasonId;
        UserData storage _userData = s.usersData[_currentSeasonId][msg.sender];
        Season storage _currentSeason = s.seasons[_currentSeasonId];

        bool _upgraded;
        uint256 _passFee;
        IERC20 _feeToken = IERC20(s.feeToken);

        if (_tier > _userData.miningPassTier) {
            uint256 _feeForPassedTier = s.miningPassTierToFee[_tier];
            if (_feeForPassedTier == 0) {
                revert MiningPassFacet__InvalidTier();
            }
            if (_currentSeason.endTimestamp <= block.timestamp) {
                revert MiningPassFacet__SeasonEnded();
            }

            _passFee = _computeUpgradeFee(_feeForPassedTier, s.miningPassTierToFee[_userData.miningPassTier], _currentSeason.startTimestamp);
            if (_passFee > _maxFee) {
                revert MiningPassFacet__FeeExceedsMax(_passFee, _maxFee);
            }

            if (_feeToken.balanceOf(msg.sender) < _passFee) {
                revert MiningPassFacet__InsufficientBalance();
            }

            _upgraded = true;
        }

        IERC20 _depositToken = IERC20(s.depositToken);
        if (_amount > _depositToken.balanceOf(msg.sender)) {
            revert DepositFacet__NotEnoughTokenBalance();
        }

        uint256 _lastSeasonId = s.addressToLastSeasonId[msg.sender];
        if (_lastSeasonId != _currentSeasonId && s.usersData[_lastSeasonId][msg.sender].unlockAmount != 0) {
            revert DepositFacet__FundsInPrevSeason();
        }

        uint256 _effectiveTier = _upgraded ? _tier : _userData.miningPassTier;
        if (_userData.depositAmount + _amount > s.miningPassTierToDepositLimit[_effectiveTier]) {
            revert DepositFacet__InvalidMiningPass();
        }

        // Effects: pass upgrade (if needed) + deposit accounting before external token transfers
        if (_upgraded) {
            if (_passFee > 0) {
                _applyMiningPassFee(_passFee);
            }
            _userData.miningPassTier = _tier;
        }

        if (_userData.depositAmount == 0) {
            _userData.lastBoostClaimTimestamp = block.timestamp;
        }
        s.addressToLastSeasonId[msg.sender] = _currentSeasonId;

        _applyPoints(_amount, _currentSeasonId, _userData);

        // Interactions
        if (_upgraded) {
            if (_passFee > 0) {
                _feeToken.safeTransferFrom(msg.sender, address(this), _passFee);
            }
            emit MiningPassPurchase(_currentSeasonId, msg.sender, _tier, _passFee);
        }

        _depositToken.safeTransferFrom(msg.sender, address(this), _amount);
        emit Deposit(_currentSeasonId, msg.sender, _amount);
    }

    function _deposit(uint256 _amount) internal {
        if (_amount == 0) revert DepositFacet__ZeroAmount();

        IERC20 _depositToken = IERC20(s.depositToken);
        uint256 _currentSeasonId = s.currentSeasonId;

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

        if (_userDataForCurrentSeason.depositAmount == 0) {
            _userDataForCurrentSeason.lastBoostClaimTimestamp = block.timestamp;
        }
        s.addressToLastSeasonId[msg.sender] = _currentSeasonId;

        _applyPoints(_amount, _currentSeasonId, _userDataForCurrentSeason);

        _depositToken.safeTransferFrom(msg.sender, address(this), _amount);

        emit Deposit(_currentSeasonId, msg.sender, _amount);
    }

    function _computeUpgradeFee(
        uint256 _targetTierFee,
        uint256 _currentTierFee,
        uint256 _seasonStartTimestamp
    ) internal view returns (uint256 _fee) {
        _fee = _targetTierFee - _currentTierFee;
        if (block.timestamp - _seasonStartTimestamp >= 14 days) {
            _fee = _fee / 2;
        } else if (block.timestamp - _seasonStartTimestamp >= 7 days) {
            _fee = _fee - _fee / 4;
        }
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
