// SPDX-License-Identifier: MIT
pragma solidity 0.8.18;

import { IERC20 } from "openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import { AppStorage } from "../libraries/AppStorage.sol";
import { LAuthorizable } from "../libraries/LAuthorizable.sol";

/// @title FeeCollectorFacetV2
/// @notice Collects accrued fees without stranding mining-pass-only or retired fee receivers.
/// @dev Replaces collectBoostFees / collectUnlockFees with SafeERC20 + nonReentrant + zero-amount skip,
///      adds collectMiningPassFees() for s.miningPassFeeReceivers, and adds collectPendingFees(receiver, token)
///      so any receiver with a recorded pendingWithdrawals balance can always be paid out strictly to `receiver`.
contract FeeCollectorFacetV2 {
    using SafeERC20 for IERC20;

    error FeeCollectorFacet__InvalidAddress();
    error FeeCollectorFacet__ZeroPendingFees();
    error FeeCollectorFacet__ReentrantCall();

    event FeesCollected(address indexed receiver, address indexed token, uint256 amount);

    AppStorage s;

    modifier nonReentrant() {
        if (s.reentrancyGuardStatus == 2) revert FeeCollectorFacet__ReentrantCall();
        s.reentrancyGuardStatus = 2;
        _;
        s.reentrancyGuardStatus = 1;
    }

    /// @notice Transfer accrued feeToken balances to the configured boost fee receivers
    function collectBoostFees() external nonReentrant {
        LAuthorizable.enforceIsAuthorized(s, msg.sender);
        _collectForReceivers(s.boostFeeReceivers, s.feeToken);
    }

    /// @notice Transfer accrued feeToken balances to the configured mining pass fee receivers
    function collectMiningPassFees() external nonReentrant {
        LAuthorizable.enforceIsAuthorized(s, msg.sender);
        _collectForReceivers(s.miningPassFeeReceivers, s.feeToken);
    }

    /// @notice Transfer accrued depositToken balances to the configured unlock fee receivers
    function collectUnlockFees() external nonReentrant {
        LAuthorizable.enforceIsAuthorized(s, msg.sender);
        _collectForReceivers(s.unlockFeeReceivers, s.depositToken);
    }

    /// @notice Collect accrued pending fees for any specific (receiver, token) pair.
    /// @dev Prevents fees accrued to mining-pass-only or retired receivers from ever being stranded
    ///      after a receiver-list configuration change. Payment is fixed strictly to `_receiver`.
    function collectPendingFees(address _receiver, address _token) external nonReentrant {
        LAuthorizable.enforceIsAuthorized(s, msg.sender);
        if (_receiver == address(0) || _token == address(0)) {
            revert FeeCollectorFacet__InvalidAddress();
        }

        uint256 amount = s.pendingWithdrawals[_receiver][_token];
        if (amount == 0) {
            revert FeeCollectorFacet__ZeroPendingFees();
        }

        s.pendingWithdrawals[_receiver][_token] = 0;
        IERC20(_token).safeTransfer(_receiver, amount);
        emit FeesCollected(_receiver, _token, amount);
    }

    function _collectForReceivers(address[] memory _receivers, address _token) internal {
        uint256 _length = _receivers.length;
        IERC20 token = IERC20(_token);

        for (uint256 i; i < _length; ) {
            address receiver = _receivers[i];
            uint256 amount = s.pendingWithdrawals[receiver][_token];
            if (amount > 0) {
                s.pendingWithdrawals[receiver][_token] = 0;
                token.safeTransfer(receiver, amount);
                emit FeesCollected(receiver, _token, amount);
            }
            unchecked {
                ++i;
            }
        }
    }
}
