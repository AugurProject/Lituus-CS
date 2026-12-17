// SPDX-License-Identifier: MIT
pragma solidity ^0.8.35;

import { Multiverse } from "src/Multiverse.sol";
import { ILituusRep } from "src/interfaces/ILituusRep.sol";
import { QueryTokenizerFixtures } from "./QueryTokenizer.fixtures.sol";
import { UniverseView } from "../utils/UniverseReader.sol";
import { Constants } from "zoltar/Constants.sol";

// Zoltar's bond is 5% of the supply, rounded up, and the per-outcome cap is half the bond, rounded up, so the
// forking query's two caps always cover the bond. The tests use three supplies:
//
//   Supply               Bond           Cap            Two caps against the bond
//   1280 ether + 1 wei   64 ether + 1   32 ether + 1   1 wei over (rounded down, the caps would be 1 wei short)
//   1280 ether           64 ether       32 ether       equal
//   1280 ether + 21 wei  64 ether + 2   32 ether + 1   equal
//
// The odd bond is the default and runs every test: it is the supply that catches a cap rounded the wrong way.
// The tests named OnARoundBond and OnAnEvenBond run set-up again on their own supply first, and check the amounts
// that depend on the bond. The extra wei stay unwrapped in the test contract, so every wrapped balance is the same
// on each supply.
contract MultiverseForkThresholdTest is QueryTokenizerFixtures {
    uint256 internal constant INVALID_OUTCOME = type(uint256).max;
    // Under the fork's tip cap (0.1% of the wrapped supply, 1.2 ether here or a little less after the rate burn),
    // so the children carry it whole.
    uint256 internal constant TIP = 0.8 ether;
    // Burned from the bystander's wREP to move the genesis rate above 1: 1200 / 1150 REP per wREP, not a round rate.
    uint256 internal constant RATE_BURN = 50 ether;
    // Far above the fee cap: half the fork threshold.
    uint256 internal constant FEE_ABOVE_THE_CAP = 1000 ether;

    // The wei added to the fixture's 1280 ether, and the cap they give. The default is the odd bond.
    uint256 internal extraSupplyWei = 1;
    uint256 internal fixtureCap = 32 ether + 1;

    function _genesisSupply() internal view override returns (uint256) {
        return super._genesisSupply() + extraSupplyWei;
    }

    function _fixtureCap() internal view override returns (uint256) {
        return fixtureCap;
    }

    /// @dev Deploys everything again on another supply, with every actor funded as before.
    function _setUpAgainOnSupply(uint256 extraWei, uint256 cap) internal {
        extraSupplyWei = extraWei;
        fixtureCap = cap;
        setUp();
    }

    function _moveRateAboveOne() internal {
        _burnShares(genesisRep, bystander, RATE_BURN);
        assertGt(genesisRep.rate(), 1 ether);
    }

    /// @dev Zoltar's bond and the per-outcome cap, read before a fork, with the property the cap is built for:
    ///      two caps unwrap to at least the bond, at the rate the cap is frozen at.
    function _bondAndCap() internal view returns (uint256 forkThreshold, uint256 cap) {
        forkThreshold = zoltar.getForkThresholdAttoRep(GENESIS_UID);
        cap = _capWrep();
        assertGe(genesisRep.convertToAssets(2 * cap), forkThreshold, "two caps must cover the bond");
    }

    /// @dev The fork fired on `queryId`, whose two outcomes at `cap` were the pot together with `otherShares` of
    ///      fees and tips. Zoltar took the bond out of the whole pot and kept a fifth of it, the rest is parked,
    ///      and the burn is on the forking query's record for the payouts.
    function _assertForked(uint256 queryId, uint256 forkThreshold, uint256 cap, uint256 otherShares) internal view {
        assertEq(uint8(_universeState(GENESIS_UID)), uint8(Multiverse.UniverseState.Migration));
        ResolutionView memory r = _resolution(queryId);
        assertEq(r.noOfOutcomesAtCap, 2);
        assertEq(r.cap, cap);
        assertEq(r.totalStaked, 2 * cap);

        uint256 potAssets = genesisRep.convertToAssets(r.totalStaked + otherShares);
        uint256 burn = forkThreshold / zoltar.forkBurnDivisor();
        assertEq(genesisRep.balanceOf(address(multiverse)), 0);
        assertEq(underlying.balanceOf(address(multiverse)), 0);
        // Genesis REP is not burned: Zoltar moved the whole pot to its burn address.
        assertEq(underlying.balanceOf(Constants.BURN_ADDRESS), potAssets);
        assertEq(_universe(GENESIS_UID).unmigratedSupply, potAssets);
        assertEq(zoltar.getMigrationRepBalanceAttoRep(address(multiverse), GENESIS_UID), potAssets - burn);
        assertEq(r.forkBurn, genesisRep.convertToSharesUp(burn));
    }

    /// @dev Forks next to an open ladder, spawns every child and claims every stake: both capped sides of the
    ///      forking query in their own children, and the open ladder's stake as a refund into a third child.
    ///      Everything lands in one block, so no reporter reward is paid at a spawn and a claimant's child
    ///      balance is the payout alone. Returns a capped side's payout and the open stake, in genesis shares.
    function _forkAndClaimEveryStake() internal returns (uint256 payoutShares, uint256 openStake) {
        uint256 openQueryId = _createDefaultQuery();
        openStake = multiverse.getNextRequiredStake(GENESIS_UID, openQueryId, OUTCOME_A);
        _report(bystander, openQueryId, OUTCOME_A);
        _bondAndCap();
        (uint256 queryId,) = _forkGenesis();
        ResolutionView memory r = _resolution(queryId);
        uint256 parked = zoltar.getMigrationRepBalanceAttoRep(address(multiverse), GENESIS_UID);

        uint256[4] memory outcomes = [OUTCOME_A, OUTCOME_B, OUTCOME_C, INVALID_OUTCOME];
        for (uint256 i = 0; i < outcomes.length; i++) {
            multiverse.spawnChildUniverse(GENESIS_UID, outcomes[i]);
        }
        ILituusRep childA = multiverse.repTokenOf(_childId(GENESIS_UID, OUTCOME_A));
        ILituusRep childB = multiverse.repTokenOf(_childId(GENESIS_UID, OUTCOME_B));
        ILituusRep childC = multiverse.repTokenOf(_childId(GENESIS_UID, OUTCOME_C));

        // A capped side gets its cap back, and the other cap less what Zoltar burned of the bond.
        payoutShares = uint256(r.totalStaked) - r.forkBurn;
        uint256 payoutAssets = genesisRep.convertToAssets(payoutShares);
        vm.prank(user);
        multiverse.migrateStake(GENESIS_UID, queryId, OUTCOME_A, OUTCOME_A);
        vm.prank(challenger);
        multiverse.migrateStake(GENESIS_UID, queryId, OUTCOME_B, OUTCOME_B);
        vm.prank(bystander);
        multiverse.migrateStake(GENESIS_UID, openQueryId, OUTCOME_A, OUTCOME_C);

        assertEq(childA.balanceOf(user), childA.convertToShares(payoutAssets));
        assertEq(childB.balanceOf(challenger), childB.convertToShares(payoutAssets));
        assertEq(childC.balanceOf(bystander), _asChildShares(genesisRep, openStake));
        assertEq(multiverse.getUserStake(GENESIS_UID, queryId, user, OUTCOME_A), 0);
        assertEq(multiverse.getUserStake(GENESIS_UID, queryId, challenger, OUTCOME_B), 0);
        assertEq(multiverse.getUserStake(GENESIS_UID, openQueryId, bystander, OUTCOME_A), 0);

        // Every child was paid from its own copy of the parked balance, and none drew more than all of it.
        for (uint256 i = 0; i < outcomes.length; i++) {
            assertLe(_childMigrationRepAmount(address(multiverse), GENESIS_UID, outcomes[i]), parked);
        }
    }

    /// @dev The smallest pot a fork can meet in the genesis: the forking query alone in the universe, with a fee
    ///      of one wei. The two caps cover the bond by themselves. The wei of fee is not needed for it: it is
    ///      only the least a query can cost.
    function _forkOnTheSmallestPot() internal {
        feeCtl.setFee(1);
        (uint256 forkThreshold, uint256 cap) = _bondAndCap();
        uint256 queryId = _createDefaultQuery();
        assertEq(genesisRep.balanceOf(address(multiverse)), 1);

        _escalateToFork(GENESIS_UID, queryId, user, challenger);
        _assertForked(queryId, forkThreshold, cap, 1);
    }

    /* =============================================== THE FORK =============================================== */

    function test_Fork_Fires() public {
        (uint256 forkThreshold, uint256 cap) = _bondAndCap();
        assertEq(forkThreshold, 64 ether + 1); // 64 ether + 0.05 wei, rounded up
        assertEq(cap, 32 ether + 1); // 32 ether + 0.5 wei, rounded up

        (uint256 queryId,) = _forkGenesis();
        _assertForked(queryId, forkThreshold, cap, DEFAULT_FEE);
        // Zoltar's burn is a fifth of the bond, rounded down: the bond's rounding wei don't reach it.
        assertEq(_resolution(queryId).forkBurn, 12.8 ether);
        // Parked: the two caps and the 1-ether fee, less the burn. 64 + 1 - 12.8 ether, and a wei more per cap.
        assertEq(zoltar.getMigrationRepBalanceAttoRep(address(multiverse), GENESIS_UID), 52.2 ether + 2);
    }

    function test_Fork_Fires_AtARateAboveOne() public {
        _moveRateAboveOne();
        (uint256 forkThreshold, uint256 cap) = _bondAndCap();
        assertEq(forkThreshold, 64 ether + 1);

        (uint256 queryId,) = _forkGenesis();
        _assertForked(queryId, forkThreshold, cap, DEFAULT_FEE);
    }

    /* ============================================= STAKE CLAIMS ============================================= */

    function test_MigrateStake_PaysEveryStakeInItsChild() public {
        (uint256 payoutShares, uint256 openStake) = _forkAndClaimEveryStake();
        // The cap back and the other cap less Zoltar's 12.8-ether burn: 64 - 12.8 ether, and a wei more per cap.
        // The open stake is refunded whole.
        uint256 payout = 51.2 ether + 2;
        assertEq(payoutShares, payout);
        assertEq(multiverse.repTokenOf(_childId(GENESIS_UID, OUTCOME_A)).balanceOf(user), payout);
        assertEq(multiverse.repTokenOf(_childId(GENESIS_UID, OUTCOME_B)).balanceOf(challenger), payout);
        assertEq(openStake, DEFAULT_FEE);
        assertEq(multiverse.repTokenOf(_childId(GENESIS_UID, OUTCOME_C)).balanceOf(bystander), DEFAULT_FEE);
    }

    function test_MigrateStake_PaysEveryStakeInItsChild_AtARateAboveOne() public {
        _moveRateAboveOne();
        _forkAndClaimEveryStake();
    }

    /* ========================================= FEE POOL AND TIPS ========================================== */

    /// @dev Forks next to an open query that carries a tip, and spawns the child of OUTCOME_A.
    function _forkWithAnOpenTippedQuery() internal returns (uint256 openQueryId, uint248 child) {
        openQueryId = _createDefaultQuery();
        vm.prank(bystander);
        multiverse.tip(GENESIS_UID, openQueryId, TIP);
        (uint256 forkThreshold, uint256 cap) = _bondAndCap();
        (uint256 queryId,) = _forkGenesis();
        // The pot: the two caps, both queries' fees and the tip.
        _assertForked(queryId, forkThreshold, cap, 2 * DEFAULT_FEE + TIP);

        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_A);
        child = _childId(GENESIS_UID, OUTCOME_A);
    }

    function test_Spawn_CopiesTheFeePoolAndTheTips() public {
        (uint256 openQueryId, uint248 child) = _forkWithAnOpenTippedQuery();

        // The frozen genesis keeps both fees and the tip. The child copies the open query's fee and the tip,
        // exactly as on a round supply: neither depends on the bond.
        UniverseView memory genesis = _universe(GENESIS_UID);
        assertEq(genesis.totalQueryFees, 2 * DEFAULT_FEE);
        assertEq(genesis.totalTips, TIP);
        assertEq(genesis.carriedTips, TIP);
        assertEq(_universe(child).totalQueryFees, DEFAULT_FEE);
        assertEq(_universe(child).totalTips, TIP);
        assertEq(multiverse.getTips(child, openQueryId), TIP);
        assertEq(multiverse.repTokenOf(child).balanceOf(address(multiverse)), DEFAULT_FEE + TIP);
    }

    function test_Spawn_CopiesTheFeePoolAndTheTips_AtARateAboveOne() public {
        _moveRateAboveOne();
        (uint256 openQueryId, uint248 child) = _forkWithAnOpenTippedQuery();

        // Each part is what the child's vault mints for it at the genesis rate, a wei less at most.
        uint256 childFees = _asChildShares(genesisRep, DEFAULT_FEE);
        uint256 carried = _asChildShares(genesisRep, TIP);
        assertApproxEqAbs(childFees, DEFAULT_FEE, 1);
        assertApproxEqAbs(carried, TIP, 1);
        assertEq(_universe(GENESIS_UID).carriedTips, carried);
        assertEq(_universe(child).totalQueryFees, childFees);
        assertEq(_universe(child).totalTips, carried);
        assertEq(multiverse.getTips(child, openQueryId), carried);
        assertEq(multiverse.repTokenOf(child).balanceOf(address(multiverse)), childFees + carried);
    }

    /* ============================================= THE FEE CAP ============================================= */

    /// @dev The fee cap is half the fork threshold rounded down, and the per-outcome cap is the same half rounded
    ///      up: the fee cap is never above it. The first stake is bounded on its own, to a quarter of the cap,
    ///      and the ladder ends in a fork.
    function _assertReportableUpToTheFork(uint256 queryId) internal {
        assertLe(_queryFeeCapWrep(), _capWrep());
        assertEq(multiverse.getNextRequiredStake(GENESIS_UID, queryId, OUTCOME_A), _capWrep() / 4);
        _escalateToFork(GENESIS_UID, queryId, user, challenger);
        assertEq(uint8(_universeState(GENESIS_UID)), uint8(Multiverse.UniverseState.Migration));
        assertEq(_resolution(queryId).totalStaked, 2 * _resolution(queryId).cap);
    }

    function test_CreateQuery_AtTheFeeCap_IsReportedUpToTheFork() public {
        feeCtl.setFee(FEE_ABOVE_THE_CAP);
        uint256 feeCap = _queryFeeCapWrep();
        assertEq(feeCap, 32 ether); // 32 ether + 0.5 wei, rounded down

        uint256 queryId = _createDefaultQuery();
        (,, uint256 fee,,) = multiverse.queries(queryId);
        assertEq(fee, feeCap);
        _assertReportableUpToTheFork(queryId);
    }

    function test_CreateQuery_AtTheFeeCap_IsReportedUpToTheFork_AtARateAboveOne() public {
        _moveRateAboveOne();
        feeCtl.setFee(FEE_ABOVE_THE_CAP);
        uint256 feeCap = _queryFeeCapWrep();

        uint256 queryId = _createDefaultQuery();
        (,, uint256 fee,,) = multiverse.queries(queryId);
        assertEq(fee, feeCap);
        _assertReportableUpToTheFork(queryId);
    }

    function test_Redeem_ATokenMintedAtTheCappedPrice_IsReportedUpToTheFork() public {
        feeCtl.setFee(FEE_ABOVE_THE_CAP);
        uint256 cost = _mintTokens(user, 1);
        assertEq(cost, _queryFeeCapWrep());
        assertEq(cost, 32 ether);

        // The redemption pays the pool average, the capped price, as the query's fee: the cap is not applied
        // again on this path.
        (uint256 price, uint256 queryId) = _redeemToken(user);
        assertEq(price, cost);
        _assertReportableUpToTheFork(queryId);
    }

    function test_Redeem_ATokenMintedAtTheCappedPrice_IsReportedUpToTheFork_AtARateAboveOne() public {
        _moveRateAboveOne();
        feeCtl.setFee(FEE_ABOVE_THE_CAP);
        uint256 cost = _mintTokens(user, 1);
        assertEq(cost, _queryFeeCapWrep());

        (uint256 price, uint256 queryId) = _redeemToken(user);
        assertEq(price, cost);
        _assertReportableUpToTheFork(queryId);
    }

    /* ========================================== THE SMALLEST POT ========================================== */

    function test_Fork_SmallestPot_TwoCapsAndAFeeOfOneWei() public {
        _forkOnTheSmallestPot();
        assertEq(_universe(GENESIS_UID).unmigratedSupply, 64 ether + 3); // two caps and the wei of fee
    }

    function test_Fork_SmallestPot_TwoCapsAndAFeeOfOneWei_AtARateAboveOne() public {
        _moveRateAboveOne();
        _forkOnTheSmallestPot();
    }

    /// @dev A pot of two caps and nothing else: a child whose fee pool is empty forks on a query it inherited.
    ///      The genesis is at a rate above 1 and its open query paid a fee of one wei, which makes no share in
    ///      the child's vault, so the child copies no fee for it. When that query forks the child, only its two
    ///      capped sides are in the pot, and they have to cover the child's bond by themselves. With a cap
    ///      rounded down they would be short of it, and the fork could never fire.
    function test_Fork_ChildWithAnEmptyFeePool_ForksOnTwoCapsAlone() public {
        _moveRateAboveOne();
        feeCtl.setFee(1);
        uint256 inheritedId = _createDefaultQuery();
        feeCtl.setFee(DEFAULT_FEE);
        _forkGenesis();
        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_A);
        uint248 child = _childId(GENESIS_UID, OUTCOME_A);
        ILituusRep childRep = multiverse.repTokenOf(child);
        assertEq(_universe(child).totalQueryFees, 0);
        assertEq(_universe(child).totalTips, 0);
        assertEq(childRep.balanceOf(address(multiverse)), 0);

        _wrapFromZoltar(child, user, 100 ether);
        _wrapFromZoltar(child, challenger, 100 ether);
        assertGt(childRep.rate(), 1 ether);
        uint256 childBond = zoltar.getForkThresholdAttoRep(child);
        uint256 childCap = childRep.convertToSharesUp((childBond + 1) / 2);
        assertGe(childRep.convertToAssets(2 * childCap), childBond, "two caps must cover the bond");
        // Rounded down, the two caps would not.
        assertLt(childRep.convertToAssets(2 * childRep.convertToShares(childBond / 2)), childBond);

        _escalateToFork(child, inheritedId, user, challenger);
        assertEq(uint8(_universeState(child)), uint8(Multiverse.UniverseState.Migration));
        ResolutionView memory r = _resolutionIn(child, inheritedId);
        assertEq(r.cap, childCap);
        assertEq(r.totalStaked, 2 * childCap);

        // The whole pot left the child's vault: Zoltar kept its burn of the bond, the rest is parked.
        uint256 potAssets = childRep.convertToAssets(r.totalStaked);
        uint256 burn = childBond / zoltar.forkBurnDivisor();
        assertEq(childRep.balanceOf(address(multiverse)), 0);
        assertEq(_universe(child).unmigratedSupply, potAssets);
        assertEq(zoltar.getMigrationRepBalanceAttoRep(address(multiverse), child), potAssets - burn);
        assertEq(r.forkBurn, childRep.convertToSharesUp(burn));
    }

    /* ============================================ THE ROUND BOND ============================================ */
    // 1280 ether: 5% is exactly 64 ether, and the two caps are exactly the bond.

    function test_Fork_Fires_OnARoundBond() public {
        _setUpAgainOnSupply({ extraWei: 0, cap: 32 ether });
        (uint256 forkThreshold, uint256 cap) = _bondAndCap();
        assertEq(forkThreshold, 64 ether); // 5% of 1280 ether
        assertEq(cap, 32 ether); // half of 64 ether
        assertEq(_queryFeeCapWrep(), 32 ether); // half of 64 ether

        (uint256 queryId,) = _forkGenesis();
        _assertForked(queryId, forkThreshold, cap, DEFAULT_FEE);
        assertEq(_resolution(queryId).forkBurn, 12.8 ether); // a fifth of 64 ether
        // Parked: the two caps and the 1-ether fee, less the burn. 64 + 1 - 12.8 ether.
        assertEq(zoltar.getMigrationRepBalanceAttoRep(address(multiverse), GENESIS_UID), 52.2 ether);
    }

    function test_MigrateStake_PaysEveryStakeInItsChild_OnARoundBond() public {
        _setUpAgainOnSupply({ extraWei: 0, cap: 32 ether });
        (uint256 payoutShares,) = _forkAndClaimEveryStake();
        assertEq(payoutShares, 51.2 ether); // the two caps less the burn: 64 - 12.8 ether
    }

    function test_Fork_SmallestPot_TwoCapsAndAFeeOfOneWei_OnARoundBond() public {
        _setUpAgainOnSupply({ extraWei: 0, cap: 32 ether });
        _forkOnTheSmallestPot();
        assertEq(_universe(GENESIS_UID).unmigratedSupply, 64 ether + 1); // two caps and the wei of fee
    }

    function test_Fork_SmallestPot_TwoCapsAndAFeeOfOneWei_OnARoundBond_AtARateAboveOne() public {
        _setUpAgainOnSupply({ extraWei: 0, cap: 32 ether });
        _moveRateAboveOne();
        _forkOnTheSmallestPot();
    }

    /* ============================================ THE EVEN BOND ============================================= */
    // 1280 ether + 21 wei: 5% is 64 ether + 1.05 wei, rounded up to an even bond of 64 ether + 2 wei. The cap is
    // half of it, and the two caps are exactly the bond.

    function test_Fork_Fires_OnAnEvenBond() public {
        _setUpAgainOnSupply({ extraWei: 21, cap: 32 ether + 1 });
        (uint256 forkThreshold, uint256 cap) = _bondAndCap();
        assertEq(forkThreshold, 64 ether + 2); // 64 ether + 1.05 wei, rounded up
        assertEq(cap, 32 ether + 1); // half of the bond
        assertEq(_queryFeeCapWrep(), 32 ether + 1); // half of the bond

        (uint256 queryId,) = _forkGenesis();
        _assertForked(queryId, forkThreshold, cap, DEFAULT_FEE);
        assertEq(_resolution(queryId).forkBurn, 12.8 ether); // a fifth of the bond, rounded down
        // Parked: the two caps and the 1-ether fee, less the burn. 64 + 1 - 12.8 ether, and a wei more per cap.
        assertEq(zoltar.getMigrationRepBalanceAttoRep(address(multiverse), GENESIS_UID), 52.2 ether + 2);
    }

    function test_MigrateStake_PaysEveryStakeInItsChild_OnAnEvenBond() public {
        _setUpAgainOnSupply({ extraWei: 21, cap: 32 ether + 1 });
        (uint256 payoutShares,) = _forkAndClaimEveryStake();
        assertEq(payoutShares, 51.2 ether + 2); // the two caps less the burn: 64 - 12.8 ether, a wei more per cap
    }

    function test_Fork_SmallestPot_TwoCapsAndAFeeOfOneWei_OnAnEvenBond() public {
        _setUpAgainOnSupply({ extraWei: 21, cap: 32 ether + 1 });
        _forkOnTheSmallestPot();
        assertEq(_universe(GENESIS_UID).unmigratedSupply, 64 ether + 3); // two caps and the wei of fee
    }

    function test_Fork_SmallestPot_TwoCapsAndAFeeOfOneWei_OnAnEvenBond_AtARateAboveOne() public {
        _setUpAgainOnSupply({ extraWei: 21, cap: 32 ether + 1 });
        _moveRateAboveOne();
        _forkOnTheSmallestPot();
    }
}
