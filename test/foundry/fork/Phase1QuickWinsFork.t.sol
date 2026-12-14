// SPDX-License-Identifier: MIT
pragma solidity 0.8.18;

import "forge-std/Test.sol";
import { IERC20 } from "openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IDiamondCut } from "clouds/interfaces/IDiamondCut.sol";
import { IDiamondLoupe } from "clouds/interfaces/IDiamondLoupe.sol";

import { DepositFacetV3 } from "src/facets/DepositFacetV3.sol";
import { MiningPassFacetV2 } from "src/facets/MiningPassFacetV2.sol";
import { BoostFacetV3 } from "src/facets/BoostFacetV3.sol";
import { UnlockFacetV2 } from "src/facets/UnlockFacetV2.sol";
import { FeeCollectorFacetV2 } from "src/facets/FeeCollectorFacetV2.sol";
import { DiamondManagerFacet } from "src/facets/DiamondManagerFacet.sol";
import { PausationFacet } from "src/facets/PausationFacet.sol";
import { SeasonClaimFacet } from "src/facets/SeasonClaimFacet.sol";
import { WithdrawFacet } from "src/facets/WithdrawFacet.sol";
import { LPausable__PausedFeature } from "src/libraries/LPausable.sol";

/// @notice Fork tests against the live Avalanche Liquid Mining Diamond (Season 42+).
/// @dev Run with:
///      AVALANCHE_RPC_URL=https://avalanche-c-chain-rpc.publicnode.com \
///      forge test --match-path test/foundry/fork/Phase1QuickWinsFork.t.sol -vv
contract Phase1QuickWinsForkTest is Test {
    event Unlocked(uint256 indexed seasonId, address indexed user, uint256 amount, uint256 unlockFee);
    event WithdrawUnlockedVPND(uint256 indexed seasonId, address indexed to, uint256 amount);

    uint256 internal constant DEFAULT_FORK_BLOCK = 102076358;

    address internal constant DIAMOND = 0xAe950fdd0CC79DDE64d3Fffd40fabec3f7ba368B;
    address internal constant OWNER = 0xCf00c1ac6D26d52054ec89bE6e093F2E270D61d9;
    address internal constant VPND = 0x83a283641C6B4DF383BCDDf807193284C84c5342;
    address internal constant USDC = 0xB97EF9Ef8734C71904D8002F8b6Bc66Dd9c48a6E;
    address internal constant NEW_VAPE = 0xEd3c7c59d2C525BcbCfBD77D0fd7360c482631C9;

    // Protected live facet addresses (must remain unchanged)
    address internal constant LIVE_SEASON_START_FACET = 0x2AFdb8E86eD460eaCF81b36C0CD7974158b60a7E;
    address internal constant LIVE_SEASON_CLAIM_FACET = 0x89Be1278165AF8609532b07368172B7886321Ada;
    address internal constant LIVE_WITHDRAW_FACET = 0x242fA236ecf6a3dc24482BC14aDeE44AC50C91C1;

    // Newly retired selector
    bytes4 internal constant SEL_SET_PENDING_WITHDRAWALS = 0x04da60a5;

    DepositFacetV3 internal depositImpl;
    MiningPassFacetV2 internal miningPassImpl;
    BoostFacetV3 internal boostImpl;
    UnlockFacetV2 internal unlockImpl;
    FeeCollectorFacetV2 internal feeCollectorImpl;

    // Pre-cut storage snapshots to prove AppStorage is completely untouched
    uint256 internal preCutSeasonId;
    uint256 internal preCutSeasonEnd;
    uint256 internal preCutSeasonTotalDeposits;
    uint256 internal preCutSeasonTotalPoints;
    bytes32 internal preCutSlot21DepositToken;
    bytes32 internal preCutSlot22RewardToken;
    bytes32 internal preCutSlot23FeeToken;
    bytes32 internal preCutSlot26EmissionsManager;
    uint256 internal preCutSelectorCount;

    function setUp() public {
        string memory rpc = vm.envOr("AVALANCHE_RPC_URL", string("https://avalanche-mainnet.gateway.tenderly.co"));
        uint256 forkBlock = vm.envOr("FORK_BLOCK", DEFAULT_FORK_BLOCK);
        vm.createSelectFork(rpc, forkBlock);

        // Snapshot pre-cut live state
        DiamondManagerFacet mgr = DiamondManagerFacet(DIAMOND);
        preCutSeasonId = mgr.getCurrentSeasonId();
        preCutSeasonEnd = mgr.getSeasonEndTimestamp(preCutSeasonId);
        preCutSeasonTotalDeposits = mgr.getTotalDepositAmountOfSeason(preCutSeasonId);
        preCutSeasonTotalPoints = mgr.getTotalPointsOfSeason(preCutSeasonId);
        preCutSlot21DepositToken = vm.load(DIAMOND, bytes32(uint256(21)));
        preCutSlot22RewardToken = vm.load(DIAMOND, bytes32(uint256(22)));
        preCutSlot23FeeToken = vm.load(DIAMOND, bytes32(uint256(23)));
        preCutSlot26EmissionsManager = vm.load(DIAMOND, bytes32(uint256(26)));
        preCutSelectorCount = _countSelectors();

        // Deploy Phase 1 facets and apply the exact cut as OWNER
        vm.startPrank(OWNER);
        depositImpl = new DepositFacetV3();
        miningPassImpl = new MiningPassFacetV2();
        boostImpl = new BoostFacetV3();
        unlockImpl = new UnlockFacetV2();
        feeCollectorImpl = new FeeCollectorFacetV2();

        IDiamondCut.FacetCut[] memory cuts = new IDiamondCut.FacetCut[](10);

        bytes4[] memory depRep = new bytes4[](1);
        depRep[0] = DepositFacetV3.deposit.selector;
        cuts[0] = IDiamondCut.FacetCut(address(depositImpl), IDiamondCut.FacetCutAction.Replace, depRep);

        bytes4[] memory mpRep = new bytes4[](3);
        mpRep[0] = MiningPassFacetV2.purchase.selector;
        mpRep[1] = MiningPassFacetV2.getMiningPassFee.selector;
        mpRep[2] = MiningPassFacetV2.miningPassOf.selector;
        cuts[1] = IDiamondCut.FacetCut(address(miningPassImpl), IDiamondCut.FacetCutAction.Replace, mpRep);

        bytes4[] memory bstRep = new bytes4[](1);
        bstRep[0] = BoostFacetV3.claimBoost.selector;
        cuts[2] = IDiamondCut.FacetCut(address(boostImpl), IDiamondCut.FacetCutAction.Replace, bstRep);

        bytes4[] memory unlRep = new bytes4[](2);
        unlRep[0] = UnlockFacetV2.unlock.selector;
        unlRep[1] = unlockImpl.COOLDOWN_PERIOD.selector;
        cuts[3] = IDiamondCut.FacetCut(address(unlockImpl), IDiamondCut.FacetCutAction.Replace, unlRep);

        bytes4[] memory feeRep = new bytes4[](2);
        feeRep[0] = FeeCollectorFacetV2.collectBoostFees.selector;
        feeRep[1] = FeeCollectorFacetV2.collectUnlockFees.selector;
        cuts[4] = IDiamondCut.FacetCut(address(feeCollectorImpl), IDiamondCut.FacetCutAction.Replace, feeRep);

        bytes4[] memory depAdd = new bytes4[](2);
        depAdd[0] = DepositFacetV3.purchaseAndDeposit.selector;
        depAdd[1] = DepositFacetV3.purchaseAndDepositWithMaxFee.selector;
        cuts[5] = IDiamondCut.FacetCut(address(depositImpl), IDiamondCut.FacetCutAction.Add, depAdd);

        bytes4[] memory mpAdd = new bytes4[](1);
        mpAdd[0] = MiningPassFacetV2.purchaseWithMaxFee.selector;
        cuts[6] = IDiamondCut.FacetCut(address(miningPassImpl), IDiamondCut.FacetCutAction.Add, mpAdd);

        bytes4[] memory unlAdd = new bytes4[](2);
        unlAdd[0] = UnlockFacetV2.getUnlockFee.selector;
        unlAdd[1] = UnlockFacetV2.unlockWithMaxFee.selector;
        cuts[7] = IDiamondCut.FacetCut(address(unlockImpl), IDiamondCut.FacetCutAction.Add, unlAdd);

        bytes4[] memory feeAdd = new bytes4[](2);
        feeAdd[0] = FeeCollectorFacetV2.collectMiningPassFees.selector;
        feeAdd[1] = FeeCollectorFacetV2.collectPendingFees.selector;
        cuts[8] = IDiamondCut.FacetCut(address(feeCollectorImpl), IDiamondCut.FacetCutAction.Add, feeAdd);

        bytes4[] memory rem = new bytes4[](1);
        rem[0] = SEL_SET_PENDING_WITHDRAWALS;
        cuts[9] = IDiamondCut.FacetCut(address(0), IDiamondCut.FacetCutAction.Remove, rem);

        // Set 5% unlock fee BEFORE activating UnlockFacetV2 (zero 10% Instant Exit transition window)
        mgr.setUnlockFee(500);
        IDiamondCut(DIAMOND).diamondCut(cuts, address(0), "");
        vm.stopPrank();
    }

    function test_Fork_StorageLayoutAndSelectorInvariants() public {
        DiamondManagerFacet mgr = DiamondManagerFacet(DIAMOND);
        IDiamondLoupe loupe = IDiamondLoupe(DIAMOND);

        // AppStorage slots completely untouched
        assertEq(mgr.getCurrentSeasonId(), preCutSeasonId);
        assertGe(preCutSeasonId, 42);
        assertEq(mgr.getSeasonEndTimestamp(preCutSeasonId), preCutSeasonEnd);
        assertEq(mgr.getTotalDepositAmountOfSeason(preCutSeasonId), preCutSeasonTotalDeposits);
        assertEq(mgr.getTotalPointsOfSeason(preCutSeasonId), preCutSeasonTotalPoints);
        assertEq(vm.load(DIAMOND, bytes32(uint256(21))), preCutSlot21DepositToken);
        assertEq(vm.load(DIAMOND, bytes32(uint256(22))), preCutSlot22RewardToken);
        assertEq(vm.load(DIAMOND, bytes32(uint256(23))), preCutSlot23FeeToken);
        assertEq(vm.load(DIAMOND, bytes32(uint256(26))), preCutSlot26EmissionsManager);

        // Selector count: 83 - 1 + 7 = 89
        assertEq(preCutSelectorCount, 83);
        assertEq(_countSelectors(), 89);

        // Protected live facets unchanged (preserves PermissionlessSeasonScheduler!)
        assertEq(loupe.facetAddress(0x0a2aeabc), LIVE_SEASON_START_FACET);
        assertEq(loupe.facetAddress(SeasonClaimFacet.claim.selector), LIVE_SEASON_CLAIM_FACET);
        assertEq(loupe.facetAddress(WithdrawFacet.withdrawUnlocked.selector), LIVE_WITHDRAW_FACET);

        // All 11 retired selectors return address(0)
        bytes4[11] memory retired = [
            bytes4(0xdf409589), // startNewSeason
            bytes4(0x36a4a844), // startNewSeasonWithDuration
            bytes4(0x560cf6f5), // startNewSeasonWithEndTimestamp
            bytes4(0xbc67f25f), // claimTokensForSeason
            bytes4(0x275b629e), // setSeasonEndTimestamp
            bytes4(0x4784f6bc), // setCurrentSeasonId
            bytes4(0x5c1624ab), // changeBoostPoints
            bytes4(0x7d74bef8), // returnPrincipal
            bytes4(0x16890b2a), // automatedClaim
            bytes4(0x59dff494), // automatedClaimBatch
            SEL_SET_PENDING_WITHDRAWALS
        ];
        for (uint256 i; i < retired.length; i++) {
            assertEq(loupe.facetAddress(retired[i]), address(0));
        }

        // Instant exit config
        assertEq(UnlockFacetV2(DIAMOND).COOLDOWN_PERIOD(), 0);
        assertEq(UnlockFacetV2(DIAMOND).getUnlockFee(), 500);
    }

    function test_Fork_SetPendingWithdrawalsUnrouted() public {
        vm.prank(OWNER);
        (bool ok, ) = DIAMOND.call(abi.encodeWithSelector(SEL_SET_PENDING_WITHDRAWALS, OWNER, VPND, 1e18));
        assertFalse(ok);
    }

    function test_Fork_PurchaseAndDeposit_And_InstantExit_LiveSeason() public {
        address user = makeAddr("forkUser");
        uint256 depositAmt = 20_000e18; // requires Tier 2 (25k cap)
        uint256 expectedPassFee = MiningPassFacetV2(DIAMOND).getMiningPassFee(user, 2);
        assertGt(expectedPassFee, 0);

        deal(VPND, user, depositAmt);
        deal(USDC, user, expectedPassFee);

        vm.startPrank(user);
        IERC20(VPND).approve(DIAMOND, depositAmt);
        IERC20(USDC).approve(DIAMOND, expectedPassFee);

        // Slippage-protected 1-click Buy Tier 2 Pass & Lock 20k VPND
        vm.expectRevert(abi.encodeWithSelector(DepositFacetV3.MiningPassFacet__FeeExceedsMax.selector, expectedPassFee, expectedPassFee - 1));
        DepositFacetV3(DIAMOND).purchaseAndDepositWithMaxFee(2, depositAmt, expectedPassFee - 1);

        DepositFacetV3(DIAMOND).purchaseAndDepositWithMaxFee(2, depositAmt, expectedPassFee);

        (uint256 tier, uint256 limit) = MiningPassFacetV2(DIAMOND).miningPassOf(user);
        assertEq(tier, 2);
        assertEq(limit, 25_000e18);
        assertEq(DiamondManagerFacet(DIAMOND).getDepositAmountOfUser(user, preCutSeasonId), depositAmt);
        assertEq(IERC20(VPND).balanceOf(user), 0);
        assertEq(IERC20(USDC).balanceOf(user), 0);

        // Slippage-protected Instant Exit reverts if maxFeeBps < live fee (500 bps)
        vm.expectRevert(abi.encodeWithSelector(UnlockFacetV2.UnlockFacet__FeeExceedsMax.selector, 500, 400));
        UnlockFacetV2(DIAMOND).unlockWithMaxFee(10_000e18, 400);

        // Instant Exit 10,000 VPND at 5% fee -> 9,500 VPND immediately in wallet + emits Unlocked & WithdrawUnlockedVPND
        vm.expectEmit(true, true, false, true, DIAMOND);
        emit Unlocked(preCutSeasonId, user, 10_000e18, 500e18);
        vm.expectEmit(true, true, false, true, DIAMOND);
        emit WithdrawUnlockedVPND(preCutSeasonId, user, 9_500e18);
        UnlockFacetV2(DIAMOND).unlockWithMaxFee(10_000e18, 500);
        assertEq(IERC20(VPND).balanceOf(user), 9_500e18);
        assertEq(DiamondManagerFacet(DIAMOND).getDepositAmountOfUser(user, preCutSeasonId), 10_000e18);
        vm.stopPrank();

        // Pause blocks deposit/pass/boost, keeps Instant Exit & Claim open
        vm.prank(OWNER);
        PausationFacet(DIAMOND).pause();

        deal(VPND, user, 1_000e18);
        vm.startPrank(user);
        IERC20(VPND).approve(DIAMOND, 1_000e18);

        vm.expectRevert(LPausable__PausedFeature.selector);
        DepositFacetV3(DIAMOND).deposit(1_000e18);

        vm.expectRevert(LPausable__PausedFeature.selector);
        DepositFacetV3(DIAMOND).purchaseAndDeposit(3, 1_000e18);

        vm.expectRevert(LPausable__PausedFeature.selector);
        MiningPassFacetV2(DIAMOND).purchase(3);

        vm.expectRevert(LPausable__PausedFeature.selector);
        BoostFacetV3(DIAMOND).claimBoost(0);

        // Instant exit of remaining 5,000 VPND succeeds while paused!
        uint256 vpndBeforeSecondExit = IERC20(VPND).balanceOf(user);
        UnlockFacetV2(DIAMOND).unlock(5_000e18);
        assertEq(IERC20(VPND).balanceOf(user) - vpndBeforeSecondExit, 4_750e18);
        vm.stopPrank();

        // Collect accrued fees via FeeCollectorFacetV2 (including pending fees by receiver+token)
        vm.startPrank(OWNER);
        FeeCollectorFacetV2(DIAMOND).collectMiningPassFees();
        FeeCollectorFacetV2(DIAMOND).collectUnlockFees();
        vm.stopPrank();

        // Claim after season ends works even while paused
        vm.warp(preCutSeasonEnd + 1);
        uint256 vpndBeforeClaim = IERC20(VPND).balanceOf(user);
        uint256 vapeBeforeClaim = IERC20(NEW_VAPE).balanceOf(user);
        SeasonClaimFacet(DIAMOND).claim(preCutSeasonId, user);
        assertEq(IERC20(VPND).balanceOf(user) - vpndBeforeClaim, 5_000e18);
        assertGt(IERC20(NEW_VAPE).balanceOf(user), vapeBeforeClaim);
    }

    function test_Fork_FeeCollector_RescuesPassOnlyAndRetiredReceiver() public {
        address passOnly = makeAddr("forkPassOnlyReceiver");
        address[] memory recs = new address[](1);
        uint256[] memory shares = new uint256[](1);
        recs[0] = passOnly;
        shares[0] = 10_000;

        vm.prank(OWNER);
        DiamondManagerFacet(DIAMOND).setMiningPassFeeReceivers(recs, shares);

        address buyer = makeAddr("forkPassBuyer");
        uint256 fee = MiningPassFacetV2(DIAMOND).getMiningPassFee(buyer, 1);
        deal(USDC, buyer, fee);
        vm.startPrank(buyer);
        IERC20(USDC).approve(DIAMOND, fee);
        MiningPassFacetV2(DIAMOND).purchase(1);
        vm.stopPrank();

        assertEq(DiamondManagerFacet(DIAMOND).getPendingWithdrawals(passOnly, USDC), fee);

        // Rotate mining pass receivers away so `passOnly` is now retired from every receiver list
        address other = makeAddr("forkOtherReceiver");
        recs[0] = other;
        vm.prank(OWNER);
        DiamondManagerFacet(DIAMOND).setMiningPassFeeReceivers(recs, shares);

        // collectPendingFees rescues the retired receiver's accrued USDC directly to `passOnly`
        vm.prank(OWNER);
        FeeCollectorFacetV2(DIAMOND).collectPendingFees(passOnly, USDC);
        assertEq(IERC20(USDC).balanceOf(passOnly), fee);
        assertEq(DiamondManagerFacet(DIAMOND).getPendingWithdrawals(passOnly, USDC), 0);
    }

    function _countSelectors() internal view returns (uint256 total) {
        IDiamondLoupe.Facet[] memory fs = IDiamondLoupe(DIAMOND).facets();
        for (uint256 i; i < fs.length; i++) {
            total += fs[i].functionSelectors.length;
        }
    }
}
