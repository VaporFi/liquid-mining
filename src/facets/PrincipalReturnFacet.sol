// SPDX-License-Identifier: MIT
pragma solidity 0.8.18;

import { IERC20 } from "openzeppelin/contracts/token/ERC20/IERC20.sol";

import { AppStorage, UserData } from "../libraries/AppStorage.sol";
import { LAuthorizable } from "../libraries/LAuthorizable.sol";

error PrincipalReturnFacet__InProgressSeason();
error PrincipalReturnFacet__TransferFailed(address user);

/// @title PrincipalReturnFacet
/// @notice Returns deposited VPND for the ended current season without paying VAPE rewards
/// @dev The reward token is frozen, so ClaimFacet can no longer return principal. Points and
///      season totals are left untouched so season rewards can be computed later off-chain.
///      Remove ClaimFacet selectors in the same cut: automatedClaim ignores hasWithdrawnOrRestaked.
contract PrincipalReturnFacet {
    AppStorage s;

    //////////////
    /// EVENTS ///
    //////////////

    event PrincipalReturned(uint256 indexed seasonId, address indexed user, uint256 amount);

    //////////////////////
    /// EXTERNAL LOGIC ///
    //////////////////////

    /// @notice Return deposited and unlocked VPND to users of the ended current season
    /// @dev Users with nothing to return, or already returned, are skipped so batches can be retried
    /// @param _users The users to return principal to
    function returnPrincipal(address[] calldata _users) external {
        LAuthorizable.enforceIsAuthorized(s, msg.sender);

        uint256 _seasonId = s.currentSeasonId;
        if (s.seasons[_seasonId].endTimestamp >= block.timestamp) {
            revert PrincipalReturnFacet__InProgressSeason();
        }

        IERC20 _depositToken = IERC20(s.depositToken);
        uint256 _length = _users.length;
        for (uint256 i; i < _length; ) {
            address _user = _users[i];
            UserData storage _userData = s.usersData[_seasonId][_user];
            uint256 _amount = _userData.depositAmount + _userData.unlockAmount;

            if (_amount != 0 && !_userData.hasWithdrawnOrRestaked) {
                _userData.hasWithdrawnOrRestaked = true;
                _userData.unlockAmount = 0;
                _userData.unlockTimestamp = 0;

                if (!_depositToken.transfer(_user, _amount)) revert PrincipalReturnFacet__TransferFailed(_user);

                emit PrincipalReturned(_seasonId, _user, _amount);
            }

            unchecked {
                i++;
            }
        }
    }
}
