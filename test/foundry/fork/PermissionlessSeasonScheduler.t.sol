// SPDX-License-Identifier: MIT
pragma solidity 0.8.18;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "openzeppelin/contracts/token/ERC20/IERC20.sol";
import {PermissionlessSeasonScheduler, IScheduledMining} from "src/emissions/PermissionlessSeasonScheduler.sol";
import {AuthorizationFacet} from "src/facets/AuthorizationFacet.sol";
import {PausationFacet} from "src/facets/PausationFacet.sol";

interface IRolloverController {
    function totalMinted() external view returns (uint256);
    function mintedForSeason(uint256 seasonId) external view returns (uint256);
}

interface IRolloverVape {
    function setMinter(address minter) external;
}

/// Tests the new authorization boundary against the real post-season-41 diamond and token.
/// No mocked start/funding paths. Calendar vectors are independent UTC timestamps.
contract PermissionlessSeasonSchedulerTest is Test {
    address constant DIAMOND = 0xAe950fdd0CC79DDE64d3Fffd40fabec3f7ba368B;
    address constant OWNER = 0xCf00c1ac6D26d52054ec89bE6e093F2E270D61d9;
    address constant TOKEN = 0xEd3c7c59d2C525BcbCfBD77D0fd7360c482631C9;
    address constant CONTROLLER = 0x13f4BD34D54613f9a00eB6b844695ecC680836BC;
    uint256 constant DECEMBER = 1796083200;
    uint256 constant JANUARY = 1798761600;
    uint256 constant REWARD42 = 12663340934172882384089;
    PermissionlessSeasonScheduler scheduler;

    function setUp() public {
        vm.createSelectFork(vm.envString("AVALANCHE_RPC_URL"), 99169031);
        scheduler = new PermissionlessSeasonScheduler();
        vm.prank(OWNER);
        AuthorizationFacet(DIAMOND).authorize(address(scheduler));
    }

    function test_AnyoneStartsExactlySeason42AndFundingIsAtomic() public {
        uint256 balance = IERC20(TOKEN).balanceOf(DIAMOND);
        uint256 minted = IRolloverController(CONTROLLER).totalMinted();
        address caller = makeAddr("unprivileged-caller");
        assertFalse(AuthorizationFacet(DIAMOND).authorized(caller));
        vm.warp(DECEMBER + 1);
        vm.prank(caller);
        scheduler.startNextSeason();
        assertEq(IScheduledMining(DIAMOND).getCurrentSeasonId(), 42);
        assertEq(IScheduledMining(DIAMOND).getSeasonEndTimestamp(42), JANUARY);
        assertEq(IScheduledMining(DIAMOND).getRewardTokenToDistribute(42), REWARD42);
        assertEq(IERC20(TOKEN).balanceOf(DIAMOND) - balance, REWARD42);
        assertEq(IERC20(TOKEN).balanceOf(caller), 0);
        assertEq(IRolloverController(CONTROLLER).totalMinted() - minted, REWARD42);
        assertEq(scheduler.lastStartedSeason(), 42);
        assertEq(scheduler.lastReward(), REWARD42);
        assertEq(scheduler.lastEndTimestamp(), JANUARY);
        vm.expectRevert(abi.encodeWithSelector(PermissionlessSeasonScheduler.TooEarly.selector, JANUARY));
        scheduler.startNextSeason();
    }

    function test_EarlyAndBoundaryCallsCannotMint() public {
        vm.expectRevert(abi.encodeWithSelector(PermissionlessSeasonScheduler.TooEarly.selector, DECEMBER));
        scheduler.startNextSeason();
        vm.warp(DECEMBER);
        vm.expectRevert(abi.encodeWithSelector(PermissionlessSeasonScheduler.TooEarly.selector, DECEMBER));
        scheduler.startNextSeason();
        assertEq(scheduler.lastStartedSeason(), 41);
    }

    function testFuzz_LaunchWindowCannotChangeRewardOrEnd(uint32 delay) public {
        delay = uint32(bound(delay, 1, 2 days));
        vm.warp(DECEMBER + delay);
        scheduler.startNextSeason();
        assertEq(IScheduledMining(DIAMOND).getRewardTokenToDistribute(42), REWARD42);
        assertEq(IScheduledMining(DIAMOND).getSeasonEndTimestamp(42), JANUARY);
    }

    function test_MissedWindowCannotCatchUpEvenInLaterMonths() public {
        vm.warp(DECEMBER + 2 days + 1);
        vm.expectRevert(
            abi.encodeWithSelector(PermissionlessSeasonScheduler.LaunchWindowMissed.selector, DECEMBER + 2 days)
        );
        scheduler.startNextSeason();
        vm.warp(JANUARY + 1);
        vm.expectRevert(
            abi.encodeWithSelector(PermissionlessSeasonScheduler.LaunchWindowMissed.selector, DECEMBER + 2 days)
        );
        scheduler.startNextSeason();
        assertEq(IScheduledMining(DIAMOND).getCurrentSeasonId(), 41);
    }

    function test_CalendarAndDecayAcrossYearBoundaryAndLeapFebruary() public {
        // December 2026 through March 2028. Launch at the last permitted instant each month.
        for (uint256 season = 42; season <= 57; season++) {
            PermissionlessSeasonScheduler.Schedule memory next = scheduler.nextSeason();
            if (season == 42) {
                assertEq(next.endTimestamp, JANUARY);
                assertEq(next.reward, REWARD42);
            }
            if (season == 43) {
                assertEq(next.endTimestamp, 1801440000);
                assertEq(next.reward, 12611146441844502014766);
            }
            if (season == 44) {
                assertEq(next.endTimestamp, 1803859200);
                assertEq(next.reward, 12559167079555151530811);
            }
            if (season == 56) {
                assertEq(next.opensAt, 1832976000);
                assertEq(next.endTimestamp, 1835481600);
            }
            if (season == 57) assertEq(next.endTimestamp, 1838160000);
            vm.warp(next.closesAt);
            scheduler.startNextSeason();
            assertEq(scheduler.lastStartedSeason(), season);
        }
    }

    function test_RevocationAndPauseStopPublicLaunch() public {
        vm.warp(DECEMBER + 1);
        vm.prank(OWNER);
        AuthorizationFacet(DIAMOND).unAuthorize(address(scheduler));
        vm.expectRevert(PermissionlessSeasonScheduler.NotAuthorized.selector);
        scheduler.startNextSeason();
        vm.startPrank(OWNER);
        AuthorizationFacet(DIAMOND).authorize(address(scheduler));
        PausationFacet(DIAMOND).pause();
        vm.stopPrank();
        vm.expectRevert(PermissionlessSeasonScheduler.Paused.selector);
        scheduler.startNextSeason();
    }

    function test_FailedMintRollsBackSchedulerAndDiamond() public {
        vm.prank(OWNER);
        IRolloverVape(TOKEN).setMinter(address(0));
        vm.warp(DECEMBER + 1);
        vm.expectRevert(bytes4(keccak256("NotMinter()")));
        scheduler.startNextSeason();
        assertEq(scheduler.lastStartedSeason(), 41);
        assertEq(IScheduledMining(DIAMOND).getCurrentSeasonId(), 41);
        assertEq(IRolloverController(CONTROLLER).mintedForSeason(42), 0);
    }

    function test_UnexpectedDirectLaunchStopsScheduler() public {
        vm.warp(DECEMBER + 1);
        vm.prank(OWNER);
        IScheduledMining(DIAMOND).startNewSeasonFunded(REWARD42, JANUARY);
        vm.expectRevert(PermissionlessSeasonScheduler.UnexpectedSeasonState.selector);
        scheduler.startNextSeason();
        vm.expectRevert(PermissionlessSeasonScheduler.UnexpectedSeasonState.selector);
        new PermissionlessSeasonScheduler();
    }

    function test_WrongNetworkCannotDeploy() public {
        vm.chainId(1);
        vm.expectRevert(PermissionlessSeasonScheduler.WrongChain.selector);
        new PermissionlessSeasonScheduler();
    }

    function test_NoForwarderOrWithdrawalSurface() public {
        (bool forwarded,) = address(scheduler).call(abi.encodeWithSignature("execute(address,bytes)", DIAMOND, hex""));
        (bool changed,) = address(scheduler).call(abi.encodeWithSignature("setReward(uint256)", 1));
        (bool valueAccepted,) = address(scheduler).call{value: 1}("");
        assertFalse(forwarded || changed || valueAccepted);
    }
}
