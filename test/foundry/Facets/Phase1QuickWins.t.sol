// SPDX-License-Identifier: MIT
pragma solidity 0.8.18;

import "forge-std/Test.sol";
import { IDiamondCut } from "clouds/interfaces/IDiamondCut.sol";
import { DiamondTest, LiquidMiningDiamond } from "../utils/DiamondTest.sol";
import { DiamondCutFacet } from "src/facets/DiamondCutFacet.sol";
import { DiamondManagerFacet } from "src/facets/DiamondManagerFacet.sol";
import { AuthorizationFacet } from "src/facets/AuthorizationFacet.sol";
import { PausationFacet } from "src/facets/PausationFacet.sol";
import { WithdrawFacet } from "src/facets/WithdrawFacet.sol";
import { UnlockFacet } from "src/facets/UnlockFacet.sol";
import { DepositFacetV3 } from "src/facets/DepositFacetV3.sol";
import { MiningPassFacetV2 } from "src/facets/MiningPassFacetV2.sol";
import { BoostFacetV3 } from "src/facets/BoostFacetV3.sol";
import { UnlockFacetV2 } from "src/facets/UnlockFacetV2.sol";
import { FeeCollectorFacetV2 } from "src/facets/FeeCollectorFacetV2.sol";
import { SeasonClaimFacet } from "src/facets/SeasonClaimFacet.sol";
import { SeasonStartFacet } from "src/facets/SeasonStartFacet.sol";
import { LiquidMiningEmissionsController } from "src/emissions/LiquidMiningEmissionsController.sol";
import { DiamondInit } from "src/upgradeInitializers/DiamondInit.sol";
import { LPausable__PausedFeature } from "src/libraries/LPausable.sol";
import { LAuthorizable__OnlyAuthorized } from "src/libraries/LAuthorizable.sol";

contract Phase1QuickWinsTest is DiamondTest {
    event Unlocked(uint256 indexed seasonId, address indexed user, uint256 amount, uint256 unlockFee);
    event WithdrawUnlockedVPND(uint256 indexed seasonId, address indexed to, uint256 amount);

    LiquidMiningDiamond internal diamond;
    DiamondCutFacet internal cutFacet;
    DiamondManagerFacet internal manager;
    AuthorizationFacet internal authFacet;
    PausationFacet internal pauseFacet;
    WithdrawFacet internal withdrawFacet;
    DepositFacetV3 internal depositFacet;
    MiningPassFacetV2 internal miningPassFacet;
    BoostFacetV3 internal boostFacet;
    UnlockFacetV2 internal unlockFacet;
    FeeCollectorFacetV2 internal feeCollector;
    SeasonClaimFacet internal claimFacet;

    address internal owner = makeAddr("diamondOwner");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal boostRec1 = makeAddr("boostRec1");
    address internal passOnlyRec = makeAddr("passOnlyRec");
    address internal retiredRec = makeAddr("retiredRec");
    address internal unlockRec1 = makeAddr("unlockRec1");
    address internal unlockRec2 = makeAddr("unlockRec2");

    function setUp() public {
        vm.startPrank(owner);
        diamond = createDiamond();

        cutFacet = DiamondCutFacet(address(diamond));
        manager = DiamondManagerFacet(address(diamond));
        authFacet = AuthorizationFacet(address(diamond));
        pauseFacet = PausationFacet(address(diamond));
        withdrawFacet = WithdrawFacet(address(diamond));

        // Authorize owner for fee collection
        authFacet.authorize(owner);

        // Deploy Phase 1 facets and apply explicit upgrade cut
        DepositFacetV3 depositImpl = new DepositFacetV3();
        MiningPassFacetV2 miningPassImpl = new MiningPassFacetV2();
        BoostFacetV3 boostImpl = new BoostFacetV3();
        UnlockFacetV2 unlockImpl = new UnlockFacetV2();
        FeeCollectorFacetV2 feeCollectorImpl = new FeeCollectorFacetV2();
        SeasonClaimFacet claimImpl = new SeasonClaimFacet();

        IDiamondCut.FacetCut[] memory cuts = new IDiamondCut.FacetCut[](10);

        bytes4[] memory depRep = new bytes4[](1);
        depRep[0] = DepositFacetV3.deposit.selector;
        cuts[0] = IDiamondCut.FacetCut(address(depositImpl), IDiamondCut.FacetCutAction.Replace, depRep);

        bytes4[] memory depAdd = new bytes4[](2);
        depAdd[0] = DepositFacetV3.purchaseAndDeposit.selector;
        depAdd[1] = DepositFacetV3.purchaseAndDepositWithMaxFee.selector;
        cuts[1] = IDiamondCut.FacetCut(address(depositImpl), IDiamondCut.FacetCutAction.Add, depAdd);

        bytes4[] memory mpRep = new bytes4[](2);
        mpRep[0] = MiningPassFacetV2.purchase.selector;
        mpRep[1] = MiningPassFacetV2.miningPassOf.selector;
        cuts[2] = IDiamondCut.FacetCut(address(miningPassImpl), IDiamondCut.FacetCutAction.Replace, mpRep);

        bytes4[] memory mpAdd = new bytes4[](2);
        mpAdd[0] = MiningPassFacetV2.getMiningPassFee.selector;
        mpAdd[1] = MiningPassFacetV2.purchaseWithMaxFee.selector;
        cuts[3] = IDiamondCut.FacetCut(address(miningPassImpl), IDiamondCut.FacetCutAction.Add, mpAdd);

        bytes4[] memory bstRep = new bytes4[](1);
        bstRep[0] = BoostFacetV3.claimBoost.selector;
        cuts[4] = IDiamondCut.FacetCut(address(boostImpl), IDiamondCut.FacetCutAction.Replace, bstRep);

        bytes4[] memory unlRep = new bytes4[](1);
        unlRep[0] = UnlockFacetV2.unlock.selector;
        cuts[5] = IDiamondCut.FacetCut(address(unlockImpl), IDiamondCut.FacetCutAction.Replace, unlRep);

        bytes4[] memory unlAdd = new bytes4[](3);
        unlAdd[0] = unlockImpl.COOLDOWN_PERIOD.selector;
        unlAdd[1] = UnlockFacetV2.getUnlockFee.selector;
        unlAdd[2] = UnlockFacetV2.unlockWithMaxFee.selector;
        cuts[6] = IDiamondCut.FacetCut(address(unlockImpl), IDiamondCut.FacetCutAction.Add, unlAdd);

        bytes4[] memory feeRep = new bytes4[](2);
        feeRep[0] = FeeCollectorFacetV2.collectBoostFees.selector;
        feeRep[1] = FeeCollectorFacetV2.collectUnlockFees.selector;
        cuts[7] = IDiamondCut.FacetCut(address(feeCollectorImpl), IDiamondCut.FacetCutAction.Replace, feeRep);

        bytes4[] memory feeAdd = new bytes4[](2);
        feeAdd[0] = FeeCollectorFacetV2.collectMiningPassFees.selector;
        feeAdd[1] = FeeCollectorFacetV2.collectPendingFees.selector;
        cuts[8] = IDiamondCut.FacetCut(address(feeCollectorImpl), IDiamondCut.FacetCutAction.Add, feeAdd);

        bytes4[] memory clmAdd = new bytes4[](4);
        clmAdd[0] = SeasonClaimFacet.claim.selector;
        clmAdd[1] = SeasonClaimFacet.claimBatch.selector;
        clmAdd[2] = SeasonClaimFacet.claimPrincipal.selector;
        clmAdd[3] = SeasonClaimFacet.getClaimable.selector;
        cuts[9] = IDiamondCut.FacetCut(address(claimImpl), IDiamondCut.FacetCutAction.Add, clmAdd);

        cutFacet.diamondCut(cuts, address(0), "");

        depositFacet = DepositFacetV3(address(diamond));
        miningPassFacet = MiningPassFacetV2(address(diamond));
        boostFacet = BoostFacetV3(address(diamond));
        unlockFacet = UnlockFacetV2(address(diamond));
        feeCollector = FeeCollectorFacetV2(address(diamond));
        claimFacet = SeasonClaimFacet(address(diamond));

        // Configure season 40 (so SeasonClaimFacet works), 5% instant exit fee, and distinct fee receivers
        manager.setCurrentSeasonId(39);
        rewardToken.mint(address(diamond), 10_000e18);
        manager.startNewSeason(10_000e18); // starts season 40, 25 days duration

        address[] memory boostRecs = new address[](1);
        uint256[] memory boostShares = new uint256[](1);
        boostRecs[0] = boostRec1;
        boostShares[0] = 10_000;
        manager.setBoostFeeReceivers(boostRecs, boostShares);

        address[] memory passRecs = new address[](2);
        uint256[] memory passShares = new uint256[](2);
        passRecs[0] = passOnlyRec;
        passRecs[1] = retiredRec;
        passShares[0] = 7_000;
        passShares[1] = 3_000;
        vm.stopPrank();

        _ensureManagerSelectors();

        vm.startPrank(owner);
        manager.setUnlockFee(500); // 5%
        manager.setMiningPassFeeReceivers(passRecs, passShares);

        address[] memory uRecs = new address[](2);
        uint256[] memory uShares = new uint256[](2);
        uRecs[0] = unlockRec1;
        uRecs[1] = unlockRec2;
        uShares[0] = 8_000;
        uShares[1] = 2_000;
        manager.setUnlockFeeReceivers(uRecs, uShares);

        vm.stopPrank();
    }

    function _ensureManagerSelectors() internal {
        vm.startPrank(owner);
        DiamondManagerFacet freshMgr = new DiamondManagerFacet();
        bytes4[] memory extra = new bytes4[](2);
        extra[0] = DiamondManagerFacet.setMiningPassFeeReceivers.selector;
        extra[1] = DiamondManagerFacet.setUnlockFee.selector;
        IDiamondCut.FacetCut[] memory c = new IDiamondCut.FacetCut[](1);
        c[0] = IDiamondCut.FacetCut(address(freshMgr), IDiamondCut.FacetCutAction.Add, extra);
        cutFacet.diamondCut(c, address(0), "");
        vm.stopPrank();
    }

    // -------------------------------------------------------------------------
    // purchaseAndDeposit tests
    // -------------------------------------------------------------------------

    function test_PurchaseAndDeposit_UpgradesPassAndDepositsAtomically() public {
        uint256 amount = 20_000e18; // exceeds Tier 0 (5k) and Tier 1 (10k), fits Tier 2 (25k)
        uint256 expectedFee = miningPassFacet.getMiningPassFee(alice, 2); // 1 USDC (1_000_000)

        depositToken.mint(alice, amount);
        feeToken.mint(alice, expectedFee);

        vm.startPrank(alice);
        depositToken.approve(address(diamond), amount);
        feeToken.approve(address(diamond), expectedFee);

        depositFacet.purchaseAndDeposit(2, amount);
        vm.stopPrank();

        (uint256 tier, uint256 limit) = miningPassFacet.miningPassOf(alice);
        assertEq(tier, 2);
        assertEq(limit, 25_000e18);
        assertEq(manager.getDepositAmountOfUser(alice, 40), amount);
        assertEq(depositToken.balanceOf(alice), 0);
        assertEq(feeToken.balanceOf(alice), 0);
        assertEq(manager.getPendingWithdrawals(passOnlyRec, address(feeToken)), (expectedFee * 7_000) / 10_000);
        assertEq(manager.getPendingWithdrawals(retiredRec, address(feeToken)), (expectedFee * 3_000) / 10_000);
    }

    function test_PurchaseAndDeposit_UpgradeDeltaAndDecayDiscount() public {
        // First buy Tier 1 + deposit 10_000 VPND on day 0
        depositToken.mint(alice, 50_000e18);
        feeToken.mint(alice, 10e6);

        vm.startPrank(alice);
        depositToken.approve(address(diamond), 50_000e18);
        feeToken.approve(address(diamond), 10e6);

        depositFacet.purchaseAndDeposit(1, 10_000e18); // Tier 1 costs 0.5 USDC
        assertEq(feeToken.balanceOf(alice), 9.5e6);

        // Warp 8 days -> 25% discount applies to upgrade delta
        vm.warp(block.timestamp + 8 days);
        // Upgrade Tier 1 (0.5) -> Tier 3 (2.0): raw delta = 1.5 USDC, 25% off = 1.125 USDC
        uint256 expectedDeltaFee = miningPassFacet.getMiningPassFee(alice, 3);
        assertEq(expectedDeltaFee, 1_125_000);

        depositFacet.purchaseAndDeposit(3, 40_000e18); // total 50k <= 60k Tier 3 limit
        vm.stopPrank();

        (uint256 tier, ) = miningPassFacet.miningPassOf(alice);
        assertEq(tier, 3);
        assertEq(manager.getDepositAmountOfUser(alice, 40), 50_000e18);
        assertEq(feeToken.balanceOf(alice), 9.5e6 - expectedDeltaFee);
    }

    function test_PurchaseAndDeposit_SkipsPassWhenAlreadyOwned() public {
        depositToken.mint(alice, 8_000e18);
        feeToken.mint(alice, 1e6);

        vm.startPrank(alice);
        depositToken.approve(address(diamond), 8_000e18);
        feeToken.approve(address(diamond), 1e6);

        miningPassFacet.purchase(1); // 0.5 USDC
        uint256 usdcAfterPass = feeToken.balanceOf(alice);

        // Passing tier 1 (or tier 0) skips pass purchase and deposits directly
        depositFacet.purchaseAndDeposit(1, 4_000e18);
        depositFacet.purchaseAndDeposit(0, 4_000e18);
        vm.stopPrank();

        assertEq(feeToken.balanceOf(alice), usdcAfterPass);
        assertEq(manager.getDepositAmountOfUser(alice, 40), 8_000e18);
    }

    function test_PurchaseAndDeposit_RevertsAtomicallyOnInsufficientCapOrZero() public {
        depositToken.mint(alice, 30_000e18);
        feeToken.mint(alice, 5e6);

        vm.startPrank(alice);
        depositToken.approve(address(diamond), 30_000e18);
        feeToken.approve(address(diamond), 5e6);

        // Zero amount reverts without charging pass
        vm.expectRevert(DepositFacetV3.DepositFacet__ZeroAmount.selector);
        depositFacet.purchaseAndDeposit(2, 0);
        assertEq(feeToken.balanceOf(alice), 5e6);

        // Amount exceeds Tier 2 limit (25k) -> reverts atomically, no pass charged
        vm.expectRevert(DepositFacetV3.DepositFacet__InvalidMiningPass.selector);
        depositFacet.purchaseAndDeposit(2, 30_000e18);
        assertEq(feeToken.balanceOf(alice), 5e6);
        (uint256 tier, ) = miningPassFacet.miningPassOf(alice);
        assertEq(tier, 0);

        // Invalid tier 11 -> reverts
        vm.expectRevert(DepositFacetV3.MiningPassFacet__InvalidTier.selector);
        depositFacet.purchaseAndDeposit(11, 1_000e18);
        vm.stopPrank();
    }

    function test_PurchaseAndDeposit_RevertsInLastDayAtomically() public {
        depositToken.mint(alice, 10_000e18);
        feeToken.mint(alice, 5e6);

        vm.warp(manager.getSeasonEndTimestamp(40) - 12 hours);

        vm.startPrank(alice);
        depositToken.approve(address(diamond), 10_000e18);
        feeToken.approve(address(diamond), 5e6);

        vm.expectRevert(DepositFacetV3.DepositFacet__Less_Than_One_Day.selector);
        depositFacet.purchaseAndDeposit(1, 10_000e18);
        vm.stopPrank();

        // No USDC charged, tier unchanged
        assertEq(feeToken.balanceOf(alice), 5e6);
        (uint256 tier, ) = miningPassFacet.miningPassOf(alice);
        assertEq(tier, 0);

        // Standalone pass purchase ALSO reverts in the final <24h after deposits close
        vm.startPrank(alice);
        vm.expectRevert(MiningPassFacetV2.MiningPassFacet__DepositsClosed.selector);
        miningPassFacet.purchase(1);

        vm.expectRevert(MiningPassFacetV2.MiningPassFacet__DepositsClosed.selector);
        miningPassFacet.purchaseWithMaxFee(1, 5e6);
        vm.stopPrank();
    }

    function test_PassPurchaseWithMaxFee_ProtectsExistingAllowance() public {
        uint256 tier2Fee = miningPassFacet.getMiningPassFee(alice, 2); // 1 USDC
        feeToken.mint(alice, 10e6);
        depositToken.mint(alice, 20_000e18);

        // Alice has a large pre-existing USDC allowance (10 USDC)
        vm.startPrank(alice);
        feeToken.approve(address(diamond), 10e6);
        depositToken.approve(address(diamond), 20_000e18);

        // Standalone purchaseWithMaxFee reverts if actual fee exceeds quoted maxFee
        vm.expectRevert(abi.encodeWithSelector(MiningPassFacetV2.MiningPassFacet__FeeExceedsMax.selector, tier2Fee, tier2Fee - 1));
        miningPassFacet.purchaseWithMaxFee(2, tier2Fee - 1);

        // Combined purchaseAndDepositWithMaxFee reverts if actual fee exceeds quoted maxFee
        vm.expectRevert(abi.encodeWithSelector(DepositFacetV3.MiningPassFacet__FeeExceedsMax.selector, tier2Fee, tier2Fee - 1));
        depositFacet.purchaseAndDepositWithMaxFee(2, 20_000e18, tier2Fee - 1);

        // Succeeds when actual fee <= maxFee
        depositFacet.purchaseAndDepositWithMaxFee(2, 20_000e18, tier2Fee);
        vm.stopPrank();

        (uint256 tier, ) = miningPassFacet.miningPassOf(alice);
        assertEq(tier, 2);
        assertEq(feeToken.balanceOf(alice), 10e6 - tier2Fee);
        assertEq(manager.getDepositAmountOfUser(alice, 40), 20_000e18);
    }

    function _deployFreshReleaseDiamond() internal returns (address freshAddr) {
        DiamondCutFacet freshCut = new DiamondCutFacet();
        LiquidMiningDiamond freshDiamond = new LiquidMiningDiamond(owner, address(freshCut));
        freshAddr = address(freshDiamond);
        DiamondInit freshInit = new DiamondInit();

        IDiamondCut.FacetCut[] memory freshCuts = new IDiamondCut.FacetCut[](7);
        {
            bytes4[] memory aSel = new bytes4[](1);
            aSel[0] = AuthorizationFacet.authorize.selector;
            freshCuts[0] = IDiamondCut.FacetCut(address(new AuthorizationFacet()), IDiamondCut.FacetCutAction.Add, aSel);

            bytes4[] memory mSel = new bytes4[](6);
            mSel[0] = DiamondManagerFacet.setEmissionsManager.selector;
            mSel[1] = DiamondManagerFacet.getCurrentSeasonId.selector;
            mSel[2] = DiamondManagerFacet.getRewardTokenToDistribute.selector;
            mSel[3] = DiamondManagerFacet.getSeasonEndTimestamp.selector;
            mSel[4] = DiamondManagerFacet.getDepositAmountOfUser.selector;
            mSel[5] = DiamondManagerFacet.getUserClaimedRewards.selector;
            freshCuts[1] = IDiamondCut.FacetCut(address(new DiamondManagerFacet()), IDiamondCut.FacetCutAction.Add, mSel);

            bytes4[] memory dSel = new bytes4[](2);
            dSel[0] = DepositFacetV3.deposit.selector;
            dSel[1] = DepositFacetV3.purchaseAndDepositWithMaxFee.selector;
            freshCuts[2] = IDiamondCut.FacetCut(address(new DepositFacetV3()), IDiamondCut.FacetCutAction.Add, dSel);
        }
        {
            bytes4[] memory mpSel = new bytes4[](2);
            mpSel[0] = MiningPassFacetV2.getMiningPassFee.selector;
            mpSel[1] = MiningPassFacetV2.miningPassOf.selector;
            freshCuts[3] = IDiamondCut.FacetCut(address(new MiningPassFacetV2()), IDiamondCut.FacetCutAction.Add, mpSel);

            UnlockFacetV2 freshUnl = new UnlockFacetV2();
            bytes4[] memory uSel = new bytes4[](2);
            uSel[0] = UnlockFacetV2.getUnlockFee.selector;
            uSel[1] = freshUnl.COOLDOWN_PERIOD.selector;
            freshCuts[4] = IDiamondCut.FacetCut(address(freshUnl), IDiamondCut.FacetCutAction.Add, uSel);

            bytes4[] memory sSel = new bytes4[](1);
            sSel[0] = SeasonStartFacet.startNewSeasonFunded.selector;
            freshCuts[5] = IDiamondCut.FacetCut(address(new SeasonStartFacet()), IDiamondCut.FacetCutAction.Add, sSel);

            bytes4[] memory cSel = new bytes4[](2);
            cSel[0] = SeasonClaimFacet.claim.selector;
            cSel[1] = SeasonClaimFacet.getClaimable.selector;
            freshCuts[6] = IDiamondCut.FacetCut(address(new SeasonClaimFacet()), IDiamondCut.FacetCutAction.Add, cSel);
        }

        DiamondInit.Args memory args = DiamondInit.Args({
            unlockFee: 500,
            depositToken: address(depositToken),
            feeToken: address(feeToken),
            rewardToken: address(rewardToken),
            stratosphere: address(stratosphereMock),
            xVAPE: passOnlyRec,
            passport: retiredRec,
            replenishmentPool: unlockRec1,
            labsMultisig: unlockRec2,
            burnWallet: address(0xdead)
        });

        DiamondCutFacet(freshAddr).diamondCut(
            freshCuts,
            address(freshInit),
            abi.encodeWithSelector(DiamondInit.initWithSeason.selector, args, 39)
        );
    }

    function test_FreshDeploy_InitWithSeason39_StartsSeason40AndSettlesCleanly() public {
        vm.startPrank(owner);
        address freshDiamond = _deployFreshReleaseDiamond();

        assertEq(DiamondManagerFacet(freshDiamond).getCurrentSeasonId(), 39);
        assertEq(UnlockFacetV2(freshDiamond).getUnlockFee(), 500);
        assertEq(UnlockFacetV2(freshDiamond).COOLDOWN_PERIOD(), 0);

        LiquidMiningEmissionsController controller = new LiquidMiningEmissionsController(
            address(rewardToken),
            freshDiamond,
            1_680_000e18,
            541_432e18,
            40,
            15_000e18,
            20 days,
            7 days,
            40 days
        );
        AuthorizationFacet(freshDiamond).authorize(owner);
        DiamondManagerFacet(freshDiamond).setEmissionsManager(address(controller));

        // First funded season is Season 40 -> claimable by SeasonClaimFacet!
        SeasonStartFacet(freshDiamond).startNewSeasonFunded(10_000e18, block.timestamp + 30 days);
        assertEq(DiamondManagerFacet(freshDiamond).getCurrentSeasonId(), 40);
        vm.stopPrank();

        // Alice deposits with pass upgrade in Season 40, then settles cleanly after season ends
        uint256 fee = MiningPassFacetV2(freshDiamond).getMiningPassFee(alice, 2);
        depositToken.mint(alice, 20_000e18);
        feeToken.mint(alice, fee);
        vm.startPrank(alice);
        depositToken.approve(freshDiamond, 20_000e18);
        feeToken.approve(freshDiamond, fee);
        DepositFacetV3(freshDiamond).purchaseAndDepositWithMaxFee(2, 20_000e18, fee);
        vm.stopPrank();

        vm.warp(DiamondManagerFacet(freshDiamond).getSeasonEndTimestamp(40) + 1);
        (bool claimable, uint256 rewardDue, uint256 principalDue, ) = SeasonClaimFacet(freshDiamond).getClaimable(40, alice);
        assertTrue(claimable);
        assertEq(rewardDue, 10_000e18);
        assertEq(principalDue, 20_000e18);

        SeasonClaimFacet(freshDiamond).claim(40, alice);
        assertEq(rewardToken.balanceOf(alice), 10_000e18);
        assertEq(depositToken.balanceOf(alice), 20_000e18);
    }

    // -------------------------------------------------------------------------
    // Instant Exit (UnlockFacetV2) tests
    // -------------------------------------------------------------------------

    function test_InstantExit_TransfersImmediatelyAndPreservesEarnedPoints() public {
        assertEq(unlockFacet.COOLDOWN_PERIOD(), 0);
        assertEq(unlockFacet.getUnlockFee(), 500);

        depositToken.mint(alice, 4_000e18);
        vm.startPrank(alice);
        depositToken.approve(address(diamond), 4_000e18);
        depositFacet.deposit(4_000e18); // 25 days left -> 100_000e18 points

        // Warp 10 days (15 days remaining)
        vm.warp(block.timestamp + 10 days);

        // Partial instant exit of 1_000 VPND: 5% fee = 50 VPND, immediate payout = 950 VPND
        // Must emit BOTH Unlocked(gross, fee) and WithdrawUnlockedVPND(netPayout) so Ponder tracks net withdrawals.
        vm.expectEmit(true, true, false, true, address(diamond));
        emit Unlocked(40, alice, 1_000e18, 50e18);
        vm.expectEmit(true, true, false, true, address(diamond));
        emit WithdrawUnlockedVPND(40, alice, 950e18);
        unlockFacet.unlock(1_000e18);
        assertEq(depositToken.balanceOf(alice), 950e18);
        assertEq(manager.getDepositAmountOfUser(alice, 40), 3_000e18);
        assertEq(manager.getDepositPointsOfUser(alice, 40), 100_000e18 - 1_000e18 * 15);
        assertEq(manager.getUnlockAmountOfUser(alice, 40), 0);
        assertEq(manager.getUnlockTimestampOfUser(alice, 40), 0);
        assertEq(manager.getPendingWithdrawals(unlockRec1, address(depositToken)), 40e18);
        assertEq(manager.getPendingWithdrawals(unlockRec2, address(depositToken)), 10e18);

        // Warp another 5 days (10 days remaining) and exit the remaining 3_000 VPND
        vm.warp(block.timestamp + 5 days);
        unlockFacet.unlock(3_000e18);
        vm.stopPrank();

        assertEq(depositToken.balanceOf(alice), 950e18 + 2_850e18);
        assertEq(manager.getDepositAmountOfUser(alice, 40), 0);
        // Earned points = 1_000*10 + 3_000*15 = 55_000 VPND-days
        assertEq(manager.getDepositPointsOfUser(alice, 40), 55_000e18);

        // After season ends, Alice claims her earned VAPE reward with 0 extra VPND principal paid
        vm.warp(manager.getSeasonEndTimestamp(40) + 1);
        (bool claimable, uint256 rewardDue, uint256 principalDue, uint8 reason) = claimFacet.getClaimable(40, alice);
        assertTrue(claimable);
        assertEq(reason, 0);
        assertEq(principalDue, 0);
        assertEq(rewardDue, 10_000e18); // sole depositor

        uint256 vpndBeforeClaim = depositToken.balanceOf(alice);
        claimFacet.claim(40, alice);
        assertEq(rewardToken.balanceOf(alice), 10_000e18);
        assertEq(depositToken.balanceOf(alice), vpndBeforeClaim);
    }

    function test_InstantExit_WorksInFinalDayAndRejectsPostSeasonAndZero() public {
        depositToken.mint(alice, 2_000e18);
        vm.startPrank(alice);
        depositToken.approve(address(diamond), 2_000e18);
        depositFacet.deposit(2_000e18);

        vm.expectRevert(UnlockFacetV2.UnlockFacet__InvalidAmount.selector);
        unlockFacet.unlock(0);

        // Works even in the final 12 hours (previously blocked by 72h cooldown)
        vm.warp(manager.getSeasonEndTimestamp(40) - 12 hours);
        unlockFacet.unlock(1_000e18);
        assertEq(depositToken.balanceOf(alice), 950e18);

        // Reverts once season ends (users claim free principal instead)
        vm.warp(manager.getSeasonEndTimestamp(40));
        vm.expectRevert(UnlockFacetV2.UnlockFacet__InvalidUnlock.selector);
        unlockFacet.unlock(1_000e18);
        vm.stopPrank();
    }

    function test_InstantExit_UnlockWithMaxFee_EnforcesQuotedRate() public {
        depositToken.mint(alice, 2_000e18);
        vm.startPrank(alice);
        depositToken.approve(address(diamond), 2_000e18);
        depositFacet.deposit(2_000e18);

        // Reverts if actual fee (500 bps) exceeds user's quoted max (400 bps)
        vm.expectRevert(abi.encodeWithSelector(UnlockFacetV2.UnlockFacet__FeeExceedsMax.selector, 500, 400));
        unlockFacet.unlockWithMaxFee(1_000e18, 400);

        // Succeeds when actual fee (500 bps) <= maxFeeBps (500 bps) and emits both indexer events
        vm.expectEmit(true, true, false, true, address(diamond));
        emit Unlocked(40, alice, 1_000e18, 50e18);
        vm.expectEmit(true, true, false, true, address(diamond));
        emit WithdrawUnlockedVPND(40, alice, 950e18);
        unlockFacet.unlockWithMaxFee(1_000e18, 500);
        assertEq(depositToken.balanceOf(alice), 950e18);
        vm.stopPrank();
    }

    function test_InstantExit_AdjacentDayBucketAndBoostThenFullExit() public {
        // Bob stays in for the full season so reward shares are split cleanly
        depositToken.mint(bob, 2_000e18);
        vm.startPrank(bob);
        depositToken.approve(address(diamond), 2_000e18);
        depositFacet.deposit(2_000e18);
        vm.stopPrank();

        // Alice deposits 10 seconds before a day-bucket boundary (24 full days left -> 24 * 1_000 points)
        uint256 seasonEnd = manager.getSeasonEndTimestamp(40);
        vm.warp(seasonEnd - 24 days - 10);
        depositToken.mint(alice, 1_000e18);
        vm.startPrank(alice);
        depositToken.approve(address(diamond), 1_000e18);
        depositFacet.deposit(1_000e18);

        // Cross into the adjacent bucket (23 full days left) and wait 24h so Alice can claim a boost
        vm.warp(block.timestamp + 1 days + 1);
        boostFacet.claimBoost(0);
        (uint256 depPtsBeforeExit, uint256 boostPtsBeforeExit) = manager.getUserPoints(alice, 40);
        assertGt(boostPtsBeforeExit, 0);

        // Full instant exit recovers 950 VPND immediately and retains elapsed day points + boost points without underflow
        unlockFacet.unlockWithMaxFee(1_000e18, 500);
        vm.stopPrank();

        assertEq(depositToken.balanceOf(alice), 950e18);
        assertEq(manager.getDepositAmountOfUser(alice, 40), 0);
        (uint256 depPtsAfterExit, uint256 boostPtsAfterExit) = manager.getUserPoints(alice, 40);
        assertGt(depPtsAfterExit, 0);
        assertLt(depPtsAfterExit, depPtsBeforeExit);
        assertEq(boostPtsAfterExit, boostPtsBeforeExit);

        // After season ends, Alice claims VAPE reward with 0 extra VPND principal paid
        vm.warp(seasonEnd + 1);
        (bool claimable, uint256 rewardDue, uint256 principalDue, ) = claimFacet.getClaimable(40, alice);
        assertTrue(claimable);
        assertGt(rewardDue, 0);
        assertEq(principalDue, 0);

        uint256 vpndBeforeClaim = depositToken.balanceOf(alice);
        claimFacet.claim(40, alice);
        assertEq(rewardToken.balanceOf(alice), rewardDue);
        assertEq(depositToken.balanceOf(alice), vpndBeforeClaim);
    }

    function test_InstantExit_RejectsAlreadySettledUsers() public {
        depositToken.mint(alice, 2_000e18);
        vm.startPrank(alice);
        depositToken.approve(address(diamond), 2_000e18);
        depositFacet.deposit(2_000e18);
        vm.stopPrank();

        // Season ends and Alice settles via claim
        vm.warp(manager.getSeasonEndTimestamp(40) + 1);
        claimFacet.claim(40, alice);
        assertTrue(manager.getWithdrawRestakeStatus(alice, 40));

        // Even if season end were hypothetically extended, UnlockFacetV2 blocks settled user
        vm.prank(owner);
        manager.setSeasonEndTimestamp(40, block.timestamp + 10 days);

        vm.prank(alice);
        vm.expectRevert(UnlockFacetV2.UnlockFacet__AlreadySettled.selector);
        unlockFacet.unlock(1_000e18);
    }

    function test_InstantExit_PreservesHistoricalWithdrawUnlocked() public {
        // Simulate a historical pending unlock by temporarily routing old UnlockFacet before Phase 1 cut
        UnlockFacet legacyUnlock = new UnlockFacet();
        bytes4[] memory sel = new bytes4[](1);
        sel[0] = UnlockFacet.unlock.selector;
        IDiamondCut.FacetCut[] memory swapToLegacy = new IDiamondCut.FacetCut[](1);
        swapToLegacy[0] = IDiamondCut.FacetCut(address(legacyUnlock), IDiamondCut.FacetCutAction.Replace, sel);
        vm.prank(owner);
        cutFacet.diamondCut(swapToLegacy, address(0), "");

        depositToken.mint(alice, 2_000e18);
        vm.startPrank(alice);
        depositToken.approve(address(diamond), 2_000e18);
        depositFacet.deposit(2_000e18);
        UnlockFacet(address(diamond)).unlock(1_000e18); // creates pending unlockAmount = 950e18, 72h timer
        vm.stopPrank();

        // Upgrade back to UnlockFacetV2
        UnlockFacetV2 v2 = new UnlockFacetV2();
        IDiamondCut.FacetCut[] memory swapToV2 = new IDiamondCut.FacetCut[](1);
        swapToV2[0] = IDiamondCut.FacetCut(address(v2), IDiamondCut.FacetCutAction.Replace, sel);
        vm.prank(owner);
        cutFacet.diamondCut(swapToV2, address(0), "");

        // Alice can instant-exit her remaining 1_000 VPND right now AND still withdraw her legacy pending unlock once matured
        vm.startPrank(alice);
        unlockFacet.unlock(1_000e18);
        assertEq(depositToken.balanceOf(alice), 950e18);
        assertEq(manager.getUnlockAmountOfUser(alice, 40), 950e18);

        vm.warp(block.timestamp + 3 days + 1);
        withdrawFacet.withdrawUnlocked();
        vm.stopPrank();

        assertEq(depositToken.balanceOf(alice), 1_900e18);
        assertEq(manager.getUnlockAmountOfUser(alice, 40), 0);
    }

    // -------------------------------------------------------------------------
    // LPausable enforcement tests
    // -------------------------------------------------------------------------

    function test_PauseBlocksDepositPassBoost_AllowsUnlockAndClaim() public {
        depositToken.mint(alice, 10_000e18);
        feeToken.mint(alice, 5e6);

        vm.startPrank(alice);
        depositToken.approve(address(diamond), 10_000e18);
        feeToken.approve(address(diamond), 5e6);
        depositFacet.deposit(2_000e18);
        vm.stopPrank();

        vm.warp(block.timestamp + 2 days);

        // Owner pauses the diamond
        vm.prank(owner);
        pauseFacet.pause();
        assertTrue(pauseFacet.paused());

        // Deposit, purchaseAndDeposit, purchase, and claimBoost all revert with LPausable__PausedFeature
        vm.startPrank(alice);
        vm.expectRevert(LPausable__PausedFeature.selector);
        depositFacet.deposit(1_000e18);

        vm.expectRevert(LPausable__PausedFeature.selector);
        depositFacet.purchaseAndDeposit(1, 1_000e18);

        vm.expectRevert(LPausable__PausedFeature.selector);
        miningPassFacet.purchase(1);

        vm.expectRevert(LPausable__PausedFeature.selector);
        boostFacet.claimBoost(0);

        // Instant exit STILL works while paused! (Alice had 8_000e18 undeposited + 950e18 net payout = 8_950e18)
        unlockFacet.unlock(1_000e18);
        assertEq(depositToken.balanceOf(alice), 8_950e18);
        vm.stopPrank();

        // Claims STILL work while paused!
        vm.warp(manager.getSeasonEndTimestamp(40) + 1);
        claimFacet.claim(40, alice);
        assertEq(rewardToken.balanceOf(alice), 10_000e18);
        assertEq(depositToken.balanceOf(alice), 9_950e18); // 8_000 undeposited + 950 instant + 1_000 remaining principal
    }

    // -------------------------------------------------------------------------
    // FeeCollectorFacetV2 tests
    // -------------------------------------------------------------------------

    function test_FeeCollector_CollectsPassOnlyAndRetiredReceivers() public {
        // Alice buys Tier 2 pass (1 USDC): 70% to passOnlyRec, 30% to retiredRec (neither is in boostFeeReceivers!)
        feeToken.mint(alice, 1e6);
        vm.startPrank(alice);
        feeToken.approve(address(diamond), 1e6);
        miningPassFacet.purchase(2);
        vm.stopPrank();

        assertEq(manager.getPendingWithdrawals(passOnlyRec, address(feeToken)), 700_000);
        assertEq(manager.getPendingWithdrawals(retiredRec, address(feeToken)), 300_000);

        // Owner rotates miningPassFeeReceivers away from retiredRec so retiredRec is no longer in ANY list
        address[] memory newPassRecs = new address[](1);
        uint256[] memory newPassShares = new uint256[](1);
        newPassRecs[0] = passOnlyRec;
        newPassShares[0] = 10_000;
        vm.prank(owner);
        manager.setMiningPassFeeReceivers(newPassRecs, newPassShares);

        // Unauthorized caller cannot collect
        vm.prank(bob);
        vm.expectRevert(LAuthorizable__OnlyAuthorized.selector);
        feeCollector.collectPendingFees(retiredRec, address(feeToken));

        // collectMiningPassFees pays passOnlyRec
        vm.prank(owner);
        feeCollector.collectMiningPassFees();
        assertEq(feeToken.balanceOf(passOnlyRec), 700_000);
        assertEq(manager.getPendingWithdrawals(passOnlyRec, address(feeToken)), 0);

        // collectPendingFees rescues retiredRec's accrued fees strictly to retiredRec
        vm.prank(owner);
        feeCollector.collectPendingFees(retiredRec, address(feeToken));
        assertEq(feeToken.balanceOf(retiredRec), 300_000);
        assertEq(manager.getPendingWithdrawals(retiredRec, address(feeToken)), 0);

        // Reverts on zero balance
        vm.prank(owner);
        vm.expectRevert(FeeCollectorFacetV2.FeeCollectorFacet__ZeroPendingFees.selector);
        feeCollector.collectPendingFees(retiredRec, address(feeToken));
    }
}
