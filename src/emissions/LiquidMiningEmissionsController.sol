// SPDX-License-Identifier: MIT
pragma solidity 0.8.18;

import { IEmissionsManager } from "../interfaces/IEmissionsManager.sol";

/// @notice Read-only view of the liquid mining diamond used by the controller.
/// @dev Same getters the old EmissionsManagerV2 used, plus the season end timestamp.
interface ILiquidMiningSeasonReader {
    function getCurrentSeasonId() external view returns (uint256);

    function getRewardTokenToDistribute(uint256 seasonId) external view returns (uint256);

    function getSeasonEndTimestamp(uint256 seasonId) external view returns (uint256);
}

/// @notice Minimal surface of the new VAPE token (VapeTokenRecovery).
interface IMintableToken {
    function mint(address account, uint256 amount) external;

    function balanceOf(address account) external view returns (uint256);
}

/// @title LiquidMiningEmissionsController
/// @notice Mints the per-season liquid mining reward to the liquid mining diamond, and nothing else.
/// @dev Immutable by design: no owner, no admin, no initializer, no proxy, no rescue. Replacing it means
///      deploying a new controller and pointing the token's minter and the diamond's emissions manager to it.
///      Every mint is bounded by a lifetime allocation (seeded with what the old manager already minted),
///      a per-season ceiling, one mint per strictly increasing season id, a minimum interval between mints
///      and a sane season end, so a compromised diamond key can mint at most MAX_PER_SEASON every MIN_INTERVAL.
contract LiquidMiningEmissionsController is IEmissionsManager {
    //////////////
    /// ERRORS ///
    //////////////

    error InvalidConfiguration();
    error NotDiamond();
    error SeasonTooLow(uint256 seasonId, uint256 minimumSeasonId);
    error InvalidAmount(uint256 amount);
    error AllocationExceeded(uint256 amount, uint256 remaining);
    error IntervalNotElapsed(uint256 nextMintTimestamp);
    error InvalidSeasonEnd(uint256 seasonEnd);
    error MintShortfall(uint256 expected, uint256 received);

    //////////////
    /// EVENTS ///
    //////////////

    event SeasonMinted(uint256 indexed seasonId, uint256 amount, uint256 seasonEnd, uint256 totalMinted);

    //////////////////
    /// IMMUTABLES ///
    //////////////////

    IMintableToken public immutable token;
    address public immutable diamond;
    /// @notice Lifetime liquid mining allocation, including what the old manager minted
    uint256 public immutable TOTAL_ALLOCATION;
    /// @notice Already minted to the diamond by the old manager (old VAPE, 39 mints)
    uint256 public immutable HISTORICAL_MINTED;
    /// @notice The first season this controller may fund
    uint256 public immutable FIRST_SEASON;
    /// @notice Hard ceiling for a single season's reward
    uint256 public immutable MAX_PER_SEASON;
    /// @notice Minimum time between two mints (not applied to the first mint)
    uint256 public immutable MIN_INTERVAL;
    /// @notice The funded season must end at least this far in the future at mint time
    uint256 public immutable MIN_SEASON_REMAINING;
    /// @notice The funded season must end at most this far in the future at mint time
    uint256 public immutable MAX_SEASON_REMAINING;

    ///////////////
    /// STORAGE ///
    ///////////////

    /// @notice Cumulative amount minted for liquid mining, starting at HISTORICAL_MINTED
    uint256 public totalMinted;
    /// @notice Last funded season id (FIRST_SEASON - 1 before the first mint)
    uint256 public lastSeason;
    uint256 public lastMintAmount;
    uint256 public lastMintTimestamp;
    /// @notice Amount minted for each season id by this controller
    mapping(uint256 => uint256) public mintedForSeason;

    constructor(
        address _token,
        address _diamond,
        uint256 _totalAllocation,
        uint256 _historicalMinted,
        uint256 _firstSeason,
        uint256 _maxPerSeason,
        uint256 _minInterval,
        uint256 _minSeasonRemaining,
        uint256 _maxSeasonRemaining
    ) {
        if (
            _token.code.length == 0 ||
            _diamond.code.length == 0 ||
            _token == _diamond ||
            _historicalMinted > _totalAllocation ||
            _firstSeason == 0 ||
            _maxPerSeason == 0 ||
            _maxPerSeason > _totalAllocation - _historicalMinted ||
            _minInterval == 0 ||
            _minSeasonRemaining == 0 ||
            _minSeasonRemaining > _maxSeasonRemaining
        ) {
            revert InvalidConfiguration();
        }
        token = IMintableToken(_token);
        diamond = _diamond;
        TOTAL_ALLOCATION = _totalAllocation;
        HISTORICAL_MINTED = _historicalMinted;
        FIRST_SEASON = _firstSeason;
        MAX_PER_SEASON = _maxPerSeason;
        MIN_INTERVAL = _minInterval;
        MIN_SEASON_REMAINING = _minSeasonRemaining;
        MAX_SEASON_REMAINING = _maxSeasonRemaining;

        totalMinted = _historicalMinted;
        lastSeason = _firstSeason - 1;
    }

    /// @notice Mint the current season's reward to the diamond
    /// @dev Called by DiamondManagerFacet.claimTokensForSeason(). Reads season id, amount and end from the diamond.
    function mintLiquidMining() external override {
        address _diamond = diamond;
        if (msg.sender != _diamond) revert NotDiamond();

        ILiquidMiningSeasonReader reader = ILiquidMiningSeasonReader(_diamond);
        uint256 seasonId = reader.getCurrentSeasonId();
        uint256 amount = reader.getRewardTokenToDistribute(seasonId);
        uint256 seasonEnd = reader.getSeasonEndTimestamp(seasonId);

        // One mint per season, strictly increasing ids, never below the first season.
        uint256 _lastSeason = lastSeason;
        if (seasonId <= _lastSeason) revert SeasonTooLow(seasonId, _lastSeason + 1);

        if (amount == 0 || amount > MAX_PER_SEASON) revert InvalidAmount(amount);

        uint256 _totalMinted = totalMinted;
        uint256 remaining = TOTAL_ALLOCATION - _totalMinted;
        if (amount > remaining) revert AllocationExceeded(amount, remaining);

        uint256 _lastMintTimestamp = lastMintTimestamp;
        if (_lastMintTimestamp != 0 && block.timestamp < _lastMintTimestamp + MIN_INTERVAL) {
            revert IntervalNotElapsed(_lastMintTimestamp + MIN_INTERVAL);
        }

        if (seasonEnd < block.timestamp + MIN_SEASON_REMAINING || seasonEnd > block.timestamp + MAX_SEASON_REMAINING) {
            revert InvalidSeasonEnd(seasonEnd);
        }

        // Effects before the interaction.
        _totalMinted += amount;
        totalMinted = _totalMinted;
        lastSeason = seasonId;
        lastMintAmount = amount;
        lastMintTimestamp = block.timestamp;
        mintedForSeason[seasonId] = amount;

        emit SeasonMinted(seasonId, amount, seasonEnd, _totalMinted);

        uint256 balanceBefore = token.balanceOf(_diamond);
        token.mint(_diamond, amount);
        uint256 received = token.balanceOf(_diamond) - balanceBefore;
        if (received != amount) revert MintShortfall(amount, received);
    }

    /// @notice Allocation still available under the lifetime cap
    function remainingAllocation() external view returns (uint256) {
        return TOTAL_ALLOCATION - totalMinted;
    }

    /// @notice Earliest timestamp of the next mint (0 before the first mint)
    function nextMintTimestamp() external view returns (uint256) {
        uint256 _last = lastMintTimestamp;
        return _last == 0 ? 0 : _last + MIN_INTERVAL;
    }
}
