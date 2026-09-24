// SPDX-License-Identifier: MIT
pragma solidity 0.8.18;

import "forge-std/Test.sol";
import {IERC20} from "openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IDiamondCut} from "clouds/interfaces/IDiamondCut.sol";
import {IDiamondLoupe} from "clouds/interfaces/IDiamondLoupe.sol";
import {Season, UserData} from "src/libraries/AppStorage.sol";
import {DiamondManagerFacet} from "src/facets/DiamondManagerFacet.sol";
import {PrincipalReturnFacet} from "src/facets/PrincipalReturnFacet.sol";
import {Season39Depositors} from "./Season39Depositors.sol";

interface IMiningUser {
    function unlock(uint256) external;
    function withdrawUnlocked() external;
    function automatedClaim(uint256, address) external;
    function automatedClaimBatch(uint256, address[] memory) external;
}

/// @title ProdForkPrincipalReturnTest
/// @notice Fork test against the live Avalanche diamond after the Gate 1 ingress cut.
///         The reward token (old VAPE) is frozen, so ClaimFacet cannot return principal.
///         Verifies PrincipalReturnFacet returns every season-39 depositor's VPND exactly once,
///         leaves reward-estimation inputs untouched and removes the ClaimFacet routes.
contract ProdForkPrincipalReturnTest is Test {
    uint256 constant PINNED_BLOCK = 96079774; // 2026-09-24 ~21:28 UTC
    address constant DIAMOND = 0xAe950fdd0CC79DDE64d3Fffd40fabec3f7ba368B;
    address constant OWNER = 0xCf00c1ac6D26d52054ec89bE6e093F2E270D61d9;
    address constant KEEPER = 0xb246A2a842EadF307cF4d076A81367fb3E369963;
    address constant VPND = 0x83a283641C6B4DF383BCDDf807193284C84c5342;
    uint256 constant SEASON = 39;
    uint256 constant SEASON_END = 1790812800; // 2026-10-01 00:00 UTC
    uint256 constant SEASON_39_PRINCIPAL = 54131046741721796840023727;
    uint256 constant UNLOCK_FEE_RECEIVERS_SLOT = 9;

    bytes4 constant DEPOSIT = 0xb6b55f25;
    bytes4 constant PURCHASE = 0xefef39a1;
    bytes4 constant CLAIM_BOOST = 0x502d2967;

    DiamondManagerFacet manager = DiamondManagerFacet(DIAMOND);
    IDiamondLoupe loupe = IDiamondLoupe(DIAMOND);
    PrincipalReturnFacet principalReturn = PrincipalReturnFacet(DIAMOND);
    address facet;

    function setUp() public {
        vm.createSelectFork("avalanche", PINNED_BLOCK);

        // Approved Gate 1 ingress cut, applied first as on mainnet.
        bytes4[] memory ingress = new bytes4[](3);
        ingress[0] = DEPOSIT;
        ingress[1] = PURCHASE;
        ingress[2] = CLAIM_BOOST;
        IDiamondCut.FacetCut[] memory ingressCut = new IDiamondCut.FacetCut[](1);
        ingressCut[0] = IDiamondCut.FacetCut(address(0), IDiamondCut.FacetCutAction.Remove, ingress);
        vm.prank(OWNER);
        IDiamondCut(DIAMOND).diamondCut(ingressCut, address(0), "");

        facet = address(new PrincipalReturnFacet());
    }

    // ---------- helpers ----------

    function _recoveryCut() internal view returns (IDiamondCut.FacetCut[] memory cut) {
        bytes4[] memory add = new bytes4[](1);
        add[0] = PrincipalReturnFacet.returnPrincipal.selector;
        bytes4[] memory remove = new bytes4[](2);
        remove[0] = IMiningUser.automatedClaim.selector;
        remove[1] = IMiningUser.automatedClaimBatch.selector;

        cut = new IDiamondCut.FacetCut[](2);
        cut[0] = IDiamondCut.FacetCut(facet, IDiamondCut.FacetCutAction.Add, add);
        cut[1] = IDiamondCut.FacetCut(address(0), IDiamondCut.FacetCutAction.Remove, remove);
    }

    function _applyRecoveryCut() internal {
        vm.prank(OWNER);
        IDiamondCut(DIAMOND).diamondCut(_recoveryCut(), address(0), "");
    }

    function _returnable(address user) internal view returns (uint256) {
        UserData memory ud = manager.getUserDataForSeason(user, SEASON);
        return ud.hasWithdrawnOrRestaked ? 0 : ud.depositAmount + ud.unlockAmount;
    }

    function _pendingUnlockFees() internal view returns (uint256 total) {
        uint256 length = uint256(vm.load(DIAMOND, bytes32(UNLOCK_FEE_RECEIVERS_SLOT)));
        uint256 base = uint256(keccak256(abi.encode(UNLOCK_FEE_RECEIVERS_SLOT)));
        for (uint256 i; i < length; ++i) {
            address receiver = address(uint160(uint256(vm.load(DIAMOND, bytes32(base + i)))));
            total += manager.getPendingWithdrawals(receiver, VPND);
        }
    }

    /// Sum of per-user contract-formula rewards: rewardTokensToDistribute * userPoints / totalPoints.
    function _rewardEstimateHash(address[] memory users) internal view returns (bytes32 h, uint256 sum) {
        Season memory season = manager.getSeasonData(SEASON);
        for (uint256 i; i < users.length; ++i) {
            UserData memory ud = manager.getUserDataForSeason(users[i], SEASON);
            uint256 share = ((ud.depositPoints + ud.boostPoints) * 1e18) / season.totalPoints;
            uint256 reward = (season.rewardTokensToDistribute * share) / 1e18;
            sum += reward;
            h = keccak256(abi.encode(h, users[i], ud.depositPoints, ud.boostPoints, reward));
        }
        h = keccak256(abi.encode(h, season));
    }

    // ---------- cut ----------

    function test_RecoveryCut_OnlyAddsReturnAndRemovesClaims() public {
        IDiamondLoupe.Facet[] memory before = loupe.facets();
        _applyRecoveryCut();

        assertEq(loupe.facetAddress(PrincipalReturnFacet.returnPrincipal.selector), facet);
        assertEq(loupe.facetAddress(IMiningUser.automatedClaim.selector), address(0));
        assertEq(loupe.facetAddress(IMiningUser.automatedClaimBatch.selector), address(0));
        for (uint256 i; i < before.length; ++i) {
            for (uint256 j; j < before[i].functionSelectors.length; ++j) {
                bytes4 sel = before[i].functionSelectors[j];
                if (sel == IMiningUser.automatedClaim.selector || sel == IMiningUser.automatedClaimBatch.selector) continue;
                assertEq(loupe.facetAddress(sel), before[i].facetAddress, "unexpected route change");
            }
        }
    }

    // ---------- guards ----------

    function test_RevertsBeforeSeasonEnd() public {
        _applyRecoveryCut();
        vm.warp(SEASON_END);
        vm.prank(OWNER);
        vm.expectRevert(bytes4(keccak256("PrincipalReturnFacet__InProgressSeason()")));
        principalReturn.returnPrincipal(Season39Depositors.all());
    }

    function test_RejectsUnauthorized() public {
        _applyRecoveryCut();
        vm.warp(SEASON_END + 1);
        vm.prank(makeAddr("outsider"));
        vm.expectRevert(bytes4(keccak256("LAuthorizable__OnlyAuthorized()")));
        principalReturn.returnPrincipal(Season39Depositors.all());
    }

    // ---------- main path ----------

    function test_ReturnsExactPrincipalToEveryDepositorOnce() public {
        _applyRecoveryCut();
        vm.warp(SEASON_END + 1);
        address[] memory users = Season39Depositors.all();

        (bytes32 estimateBefore, uint256 rewardSum) = _rewardEstimateHash(users);
        uint256[] memory expected = new uint256[](users.length);
        uint256[] memory balBefore = new uint256[](users.length);
        uint256 total;
        for (uint256 i; i < users.length; ++i) {
            expected[i] = _returnable(users[i]);
            balBefore[i] = IERC20(VPND).balanceOf(users[i]);
            total += expected[i];
        }
        assertEq(total, SEASON_39_PRINCIPAL, "principal matches season total");
        uint256 diamondBefore = IERC20(VPND).balanceOf(DIAMOND);

        // Two batches, the second overlapping the first, to prove retries are harmless.
        address[] memory first = new address[](50);
        for (uint256 i; i < 50; ++i) first[i] = users[i];
        vm.prank(OWNER);
        principalReturn.returnPrincipal(first);
        vm.prank(KEEPER);
        uint256 gasBefore = gasleft();
        principalReturn.returnPrincipal(users);
        emit log_named_uint("gas for full-list call (38 new returns)", gasBefore - gasleft());

        for (uint256 i; i < users.length; ++i) {
            assertEq(IERC20(VPND).balanceOf(users[i]) - balBefore[i], expected[i], "exact principal");
            assertEq(_returnable(users[i]), 0);
        }
        assertEq(IERC20(VPND).balanceOf(DIAMOND), diamondBefore - total);
        assertGe(IERC20(VPND).balanceOf(DIAMOND), _pendingUnlockFees(), "fee receivers still covered");

        (bytes32 estimateAfter,) = _rewardEstimateHash(users);
        assertEq(estimateAfter, estimateBefore, "reward-estimation inputs untouched");
        emit log_named_decimal_uint("season 39 reward estimate sum (old VAPE)", rewardSum, 18);
        emit log_named_decimal_uint("VPND returned", total, 18);

        // Nothing is paid twice through any remaining or removed route.
        vm.prank(OWNER);
        principalReturn.returnPrincipal(users);
        assertEq(IERC20(VPND).balanceOf(DIAMOND), diamondBefore - total);
        vm.prank(users[0]);
        vm.expectRevert();
        IMiningUser(DIAMOND).withdrawUnlocked();
        vm.prank(OWNER);
        vm.expectRevert();
        IMiningUser(DIAMOND).automatedClaim(SEASON, users[0]);
    }

    /// Users who used unlock before the deadline get exactly what remains, never twice.
    function test_MixedUnlockHistories() public {
        address[] memory users = Season39Depositors.all();
        address partialPending = users[0]; // unlocks half, never withdraws
        address fullWithdrawn = users[1]; // unlocks all, withdraws
        address fullPending = users[2]; // unlocks all, never withdraws

        uint256 partialOriginal = manager.getUserDataForSeason(partialPending, SEASON).depositAmount;
        uint256 half = partialOriginal / 2;
        vm.prank(partialPending);
        IMiningUser(DIAMOND).unlock(half);
        uint256 fullA = manager.getUserDataForSeason(fullWithdrawn, SEASON).depositAmount;
        vm.prank(fullWithdrawn);
        IMiningUser(DIAMOND).unlock(fullA);
        uint256 fullB = manager.getUserDataForSeason(fullPending, SEASON).depositAmount;
        vm.prank(fullPending);
        IMiningUser(DIAMOND).unlock(fullB);

        vm.warp(manager.getUserDataForSeason(fullWithdrawn, SEASON).unlockTimestamp);
        uint256 withdrawnBal = IERC20(VPND).balanceOf(fullWithdrawn);
        vm.prank(fullWithdrawn);
        IMiningUser(DIAMOND).withdrawUnlocked();
        uint256 alreadyWithdrawn = IERC20(VPND).balanceOf(fullWithdrawn) - withdrawnBal;

        _applyRecoveryCut();
        vm.warp(SEASON_END + 1);

        UserData memory p = manager.getUserDataForSeason(partialPending, SEASON);
        UserData memory f = manager.getUserDataForSeason(fullPending, SEASON);
        address[3] memory who = [partialPending, fullWithdrawn, fullPending];
        uint256[3] memory expected = [p.depositAmount + p.unlockAmount, 0, f.unlockAmount];
        uint256[3] memory before;
        for (uint256 i; i < 3; ++i) before[i] = IERC20(VPND).balanceOf(who[i]);

        address[] memory batch = new address[](3);
        for (uint256 i; i < 3; ++i) batch[i] = who[i];
        vm.prank(OWNER);
        principalReturn.returnPrincipal(batch);

        for (uint256 i; i < 3; ++i) assertEq(IERC20(VPND).balanceOf(who[i]) - before[i], expected[i]);
        // Partial unlocker: untouched remainder plus the fee-net unlocked half.
        assertEq(p.depositAmount, partialOriginal - half);
        assertLt(p.unlockAmount, half);
        assertGt(alreadyWithdrawn, 0);
        // Pending unlocks were paid net of the unlock fee they already incurred.
        assertEq(expected[2], f.unlockAmount);
        assertLt(f.unlockAmount, fullB);
    }
}
