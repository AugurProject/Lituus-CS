// SPDX-License-Identifier: MIT
pragma solidity ^0.8.35;

import { Multiverse } from "src/Multiverse.sol";
import { LituusRep } from "src/LituusRep.sol";
import { ILituusRep } from "src/interfaces/ILituusRep.sol";
import { MultiverseFixtures } from "./Multiverse.fixtures.sol";
import { UniverseView } from "../utils/UniverseReader.sol";
import { Constants } from "zoltar/Constants.sol";
import { ZoltarQuestionData } from "zoltar/ZoltarQuestionData.sol";

/// @notice Minimal forking flow: trigger inside report(), lazy spawn, migration voting, resolution, and
///         the forking query's payouts in the children.
/// @dev Runs against MockZoltar (unique keccak child ids, per-child REP, credit-only migration
///      stubs). SupplyRestoration is a later phase and not tested here.
contract MultiverseForkTest is MultiverseFixtures {
    uint256 internal constant INVALID_OUTCOME = type(uint256).max;
    // The fork bond Zoltar takes on the fixture supply (5% of 1280 ether) and what it keeps of it (a fifth).
    uint256 internal constant FORK_BOND = 64 ether;
    uint256 internal constant FORK_BURN = FORK_BOND / 5;
    // On the fixture ladder the two capped outcomes are the only ones staked, so the losing side of the cap
    // is the other cap less what Zoltar burned: a winner's payout in its own child is its 32 plus 32 - 12.8.
    uint256 internal constant WINNER_PAYOUT = 32 ether + (32 ether - FORK_BURN);

    /// @dev Forks the genesis into two spawned children with the standard vote split: user migrates
    ///      128 ether to the OUTCOME_A child, challenger 160 ether to the OUTCOME_B child — child2
    ///      leads the running max, so child1's line goes non-canonical once the fork settles.
    function _forkGenesisWithTwoChildren() internal returns (uint256 forkQueryId, uint248 child1, uint248 child2) {
        (forkQueryId,) = _forkGenesis();
        vm.prank(bystander);
        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_A);
        vm.prank(bystander);
        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_B);
        child1 = _childId(GENESIS_UID, OUTCOME_A);
        child2 = _childId(GENESIS_UID, OUTCOME_B);
        vm.prank(user);
        multiverse.migrate(GENESIS_UID, OUTCOME_A, 128 ether);
        vm.prank(challenger);
        multiverse.migrate(GENESIS_UID, OUTCOME_B, 160 ether);
    }

    /// @dev Forks the genesis on a fresh default query and spawns the OUTCOME_A and OUTCOME_B children
    ///      without placing any migration vote, so the parent's counters stay at zero for the stake
    ///      claim tests to read.
    function _forkGenesisAndSpawn() internal returns (uint256 forkQueryId, uint248 child1, uint248 child2) {
        (forkQueryId,) = _forkGenesis();
        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_A);
        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_B);
        child1 = _childId(GENESIS_UID, OUTCOME_A);
        child2 = _childId(GENESIS_UID, OUTCOME_B);
    }

    /// @dev How much the mock has minted into `outcome`'s child from the parked balance of `universeId`.
    function _drawnIntoChild(uint248 universeId, uint256 outcome) internal view returns (uint256) {
        return _childMigrationRepAmount(address(multiverse), universeId, outcome);
    }

    /// @dev Moves the genesis rate above 1 with a burn, so a wei of wREP no longer makes a wei of REP and back.
    function _moveGenesisRateAboveOne() internal {
        _burnShares(genesisRep, user, 50 ether);
        assertGt(genesisRep.rate(), 1 ether);
    }

    /// @dev A default query charged `fee` instead of the fee the controller is set to, which it goes back to.
    function _createQueryWithFee(uint256 fee) internal returns (uint256 queryId) {
        uint256 feeBefore = feeCtl.fee();
        feeCtl.setFee(fee);
        queryId = _createDefaultQuery();
        feeCtl.setFee(feeBefore);
    }

    /* ============================================= FORK TRIGGER ============================================= */

    function test_Fork_TriggersAtSecondOutcomeAtCapInsideReport() public {
        // Read before the trigger: the fork burn lowers the supply the threshold and the cap derive from.
        uint256 forkThreshold = zoltar.getForkThresholdAttoRep(GENESIS_UID);
        uint256 capBefore = _capWrep();
        (uint256 queryId, uint256 triggerStake) = _forkGenesis();

        // The forking universe enters Migration with its split moment recorded in forkTime.
        UniverseView memory genesis = _universe(GENESIS_UID);
        assertEq(uint8(genesis.universeState), uint8(Multiverse.UniverseState.Migration));
        assertEq(genesis.forkTime, uint48(vm.getBlockTimestamp()));
        assertEq(genesis.forkQuery, queryId);
        assertTrue(genesis.isLituusFork);
        assertEq(genesis.favoriteChild, 0);
        // The electorate is a live outflow counter, not a trigger snapshot (post-fork wrappers can
        // still enter and migrate): zero until migration begins.
        assertEq(genesis.totalMigratedOut, 0);
        // The fork fired on the SECOND outcome reaching the per-outcome cap; the trigger stake is
        // recorded at its full amount, like any other rung. On the fixture grid the pre-trigger
        // A total is cap/2, so the trigger rung is exactly cap/2.
        ResolutionView memory r = _resolution(queryId);
        assertEq(r.noOfOutcomesAtCap, 2);
        assertEq(r.cap, capBefore);
        assertEq(multiverse.getOutcomeStakes(GENESIS_UID, queryId, OUTCOME_A).totalOutcomeStaked, r.cap);
        assertEq(multiverse.getOutcomeStakes(GENESIS_UID, queryId, OUTCOME_B).totalOutcomeStaked, r.cap);
        assertEq(r.totalStaked, 2 * r.cap);
        assertEq(triggerStake, r.cap / 2);
        // The forked vault is unwrap-paused PERMANENTLY: wrapped capital exits only through the
        // counted Lituus migration/claim lanes. Zoltar-side fork started in the same tx.
        assertTrue(genesisRep.unwrapPaused());
        assertEq(zoltar.getForkTime(GENESIS_UID), vm.getBlockTimestamp());
        // The forking query is linked to the Zoltar question the fork was submitted on.
        (,,,, uint256 zoltarQuestionId) = multiverse.queries(queryId);
        assertTrue(zoltarQuestionId != 0);
        (, uint256 zoltarForkQuestionId,,,) = zoltar.universes(GENESIS_UID);
        assertEq(zoltarQuestionId, zoltarForkQuestionId);
        // The forking universe itself still reads UNRESOLVED (it never resolves the query locally).
        assertEq(multiverse.getOutcome(GENESIS_UID, queryId), 0);

        // The whole pot left the vault: the contract's entire wREP holding (the forking query's fee + all
        // its stakes; rate is 1 here so assets == shares) is recorded as unmigratedSupply at face value.
        // Zoltar took the fork bond out of it and credited it back less its burn, the rest was parked
        // on top, so the migration balance is the pot net of the burn, and the burn sits on the forking
        // query's record for the payouts. Parent-side value is no longer withdrawable.
        assertEq(genesisRep.balanceOf(address(multiverse)), 0);
        assertEq(underlying.balanceOf(address(multiverse)), 0);
        assertEq(forkThreshold, FORK_BOND);
        assertEq(forkThreshold / zoltar.forkBurnDivisor(), FORK_BURN);
        assertEq(genesis.unmigratedSupply, r.totalStaked + DEFAULT_FEE);
        assertEq(
            zoltar.getMigrationRepBalanceAttoRep(address(multiverse), GENESIS_UID), genesis.unmigratedSupply - FORK_BURN
        );
        assertEq(r.forkBurn, FORK_BURN);
        // Zoltar can't burn genesis REP: the whole pot sits at its burn address, and the total supply is intact.
        assertEq(underlying.balanceOf(Constants.BURN_ADDRESS), r.totalStaked + DEFAULT_FEE);
        assertEq(underlying.totalSupply(), _genesisSupply());
        // The forking query's own fee stays in the frozen fee aggregate: each child takes it out of its copy at
        // spawn and pays its reporter the share earned.
        assertEq(genesis.totalQueryFees, DEFAULT_FEE);
    }

    function test_Fork_TwoCapsCoverTheBondWhenTheRateIsNotOne() public {
        // A resolve before the fork burns a fifth of its losing side: the rate is above 1 from here on and the
        // bond and its half no longer convert to whole numbers of shares.
        uint256 earlierQueryId = _createDefaultQuery();
        _report(user, earlierQueryId, OUTCOME_A);
        _report(challenger, earlierQueryId, OUTCOME_B);
        _warpPastAppealWindow(earlierQueryId);
        vm.prank(bystander);
        multiverse.resolve(GENESIS_UID, earlierQueryId);
        assertGt(genesisRep.rate(), LituusRep(address(genesisRep)).SCALE());
        uint256 forkThreshold = zoltar.getForkThresholdAttoRep(GENESIS_UID);
        uint256 bondShares = genesisRep.convertToSharesUp(forkThreshold);
        // Rounded down, two caps would fall a wei or two short of the bond and the fork could never fire.
        assertLt(2 * genesisRep.convertToShares(forkThreshold / 2), bondShares);

        (uint256 queryId,) = _forkGenesis();
        assertEq(uint8(_universeState(GENESIS_UID)), uint8(Multiverse.UniverseState.Migration));

        // The cap is rounded up, so the two outcomes at the cap hold the bond in shares and cover it in REP
        // with no fee on top.
        ResolutionView memory r = _resolution(queryId);
        assertEq(r.cap, genesisRep.convertToSharesUp((forkThreshold + 1) / 2));
        assertEq(r.totalStaked, 2 * r.cap);
        assertGe(r.totalStaked, bondShares);
        assertGe(genesisRep.convertToAssets(r.totalStaked), forkThreshold);

        // Zoltar got its bond out of the whole pot, kept its burn, and the rest is parked; nothing stays here.
        assertEq(underlying.balanceOf(address(multiverse)), 0);
        assertEq(genesisRep.balanceOf(address(multiverse)), 0);
        uint256 burn = forkThreshold / zoltar.forkBurnDivisor();
        assertEq(r.forkBurn, genesisRep.convertToSharesUp(burn));
        assertEq(
            zoltar.getMigrationRepBalanceAttoRep(address(multiverse), GENESIS_UID),
            _universe(GENESIS_UID).unmigratedSupply - burn
        );

        // The payout math holds at this rate too: both winners are paid in full from their child's copy. The
        // child vault starts at the parent's rate, so the payout comes back as the same number of child
        // shares, less the rounding of the two conversions.
        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_A);
        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_B);
        ILituusRep child1Rep = multiverse.repTokenOf(_childId(GENESIS_UID, OUTCOME_A));
        ILituusRep child2Rep = multiverse.repTokenOf(_childId(GENESIS_UID, OUTCOME_B));
        uint256 payoutShares = r.cap + (r.totalStaked - r.cap - r.forkBurn);
        uint256 payoutAssets = genesisRep.convertToAssets(payoutShares);
        vm.prank(user);
        multiverse.migrateStake(GENESIS_UID, queryId, OUTCOME_A, OUTCOME_A);
        vm.prank(challenger);
        multiverse.migrateStake(GENESIS_UID, queryId, OUTCOME_B, OUTCOME_B);
        assertEq(child1Rep.balanceOf(user), child1Rep.convertToShares(payoutAssets));
        assertEq(child2Rep.balanceOf(challenger), child2Rep.convertToShares(payoutAssets));
        assertApproxEqAbs(child1Rep.balanceOf(user), payoutShares, 1);
        uint256 parked = zoltar.getMigrationRepBalanceAttoRep(address(multiverse), GENESIS_UID);
        assertLe(_drawnIntoChild(GENESIS_UID, OUTCOME_A), parked);
        assertLe(_drawnIntoChild(GENESIS_UID, OUTCOME_B), parked);
    }

    function test_Fork_RevertsWhenZoltarUniverseAlreadyForking() public {
        // The Zoltar counterpart forked natively (fork-once per universe in Zoltar) but the fork
        // was not mirrored yet. The Lituus fork-trigger report — the one that would land the
        // second outcome on the cap — must revert cleanly instead of hitting Zoltar's own revert.
        (uint256 queryId,) = _createLadderToCap();
        _forkZoltarNatively(_createZoltarCategoricalQuestion(2));

        vm.prank(user);
        vm.expectRevert(Multiverse.ZoltarUniverseAlreadyForking.selector);
        multiverse.report(GENESIS_UID, queryId, OUTCOME_A);
    }

    /// @dev Anyone can create the fork question in Zoltar first, in the block of the report that forks: it is
    ///      built from the query's text, the block's time and fixed labels. Zoltar refuses to create a question
    ///      twice, so the fork uses the one that exists. Otherwise the report would revert, and a griefer who did
    ///      this on every attempt could keep the fork from firing until the appeal window closed.
    function test_Fork_FiresWhenItsZoltarQuestionWasCreatedFirst() public {
        (uint256 queryId,) = _createLadderToCap();
        ZoltarQuestionData.QuestionData memory data;
        data.title = DEFAULT_QUESTION;
        data.startTime = uint48(vm.getBlockTimestamp() - 1 days);
        data.endTime = data.startTime;
        string[] memory labels = new string[](2);
        labels[0] = "1";
        labels[1] = "2";
        vm.prank(bystander);
        uint256 questionId = zoltarQuestionData.createQuestion(data, labels);

        vm.prank(user);
        multiverse.report(GENESIS_UID, queryId, OUTCOME_A);

        assertEq(uint8(_universeState(GENESIS_UID)), uint8(Multiverse.UniverseState.Migration));
        (, uint256 zoltarForkQuestionId,,,) = zoltar.universes(GENESIS_UID);
        assertEq(zoltarForkQuestionId, questionId);
        (,,,, uint256 queryZoltarQuestionId) = multiverse.queries(queryId);
        assertEq(queryZoltarQuestionId, questionId);
    }

    function test_Fork_ParentIsLookupOnlyDuringMigration() public {
        (uint256 queryId,) = _forkGenesis();

        vm.prank(user);
        vm.expectRevert(Multiverse.InvalidUniverseState.selector);
        multiverse.createQuery(GENESIS_UID, DEFAULT_QUESTION, DEFAULT_NUMBER_OF_OUTCOMES);

        vm.prank(user);
        vm.expectRevert(Multiverse.InvalidUniverseState.selector);
        multiverse.report(GENESIS_UID, queryId, OUTCOME_A);

        vm.prank(user);
        vm.expectRevert(Multiverse.InvalidUniverseState.selector);
        multiverse.resolve(GENESIS_UID, queryId);

        // Outcome lookup stays available.
        assertEq(multiverse.getOutcome(GENESIS_UID, queryId), 0);
    }

    /* ============================================= LAZY SPAWN ============================================== */

    function test_Spawn_CreatesChildResolvedToItsOwnOutcome() public {
        (uint256 queryId,) = _forkGenesis();

        uint248 child1 = _childId(GENESIS_UID, OUTCOME_A);
        vm.expectEmit(true, true, true, true);
        emit Multiverse.QueryResolved(bystander, child1, queryId, OUTCOME_A);
        vm.prank(bystander);
        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_A);

        UniverseView memory child = _universe(child1);
        // Children spawn Active: fully functional immediately, no activation step.
        assertEq(uint8(child.universeState), uint8(Multiverse.UniverseState.Active));
        // The only pre-fork query was the forking one, whose fee is left out of the children's copy of the
        // aggregate — so this child receives no fee pot.
        assertEq(child.totalQueryFees, 0);
        assertEq(child.parent, GENESIS_UID);
        assertFalse(child.isCanonical);
        assertEq(child.forkQuery, 0);
        // A fresh child has not forked: its own forkTime stays 0.
        assertEq(child.forkTime, 0);
        // The child vault starts at the parent's rate, with unwrap open (only forked vaults pause).
        assertEq(child.repToken.rate(), genesisRep.rate());
        assertFalse(child.repToken.unwrapPaused());
        // Every child resolves the forking query to its own outcome; INVALID children included.
        assertEq(multiverse.getOutcome(child1, queryId), OUTCOME_A);

        vm.prank(bystander);
        multiverse.spawnChildUniverse(GENESIS_UID, INVALID_OUTCOME);
        assertEq(multiverse.getOutcome(_childId(GENESIS_UID, INVALID_OUTCOME), queryId), INVALID_OUTCOME);

        // Reporting the forking query in a child is rejected: it is already resolved there.
        vm.prank(user);
        vm.expectRevert(Multiverse.QueryAlreadyResolved.selector);
        multiverse.report(child1, queryId, OUTCOME_B);
    }

    /* ============================================ POT MIGRATION ============================================ */

    function test_PotMigration_FeeFundsInheritedQueryResolutionInChildren() public {
        // An open (non-forking) query exists when the genesis forks: its fee must follow the fork.
        uint256 openQueryId = _createDefaultQuery();
        assertEq(_universe(GENESIS_UID).totalQueryFees, DEFAULT_FEE);
        _forkGenesis();

        // EVERY spawned child receives the full fee pot (per-child Zoltar escrow duplication),
        // wrapped into its vault; the migration counters are untouched by it.
        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_A);
        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_B);
        uint248 child1 = _childId(GENESIS_UID, OUTCOME_A);
        uint248 child2 = _childId(GENESIS_UID, OUTCOME_B);
        assertEq(_universe(child1).totalQueryFees, DEFAULT_FEE);
        assertEq(_universe(child2).totalQueryFees, DEFAULT_FEE);
        assertEq(multiverse.repTokenOf(child1).totalAssets(), DEFAULT_FEE);
        assertEq(_universe(GENESIS_UID).totalMigratedIn, 0);
        assertEq(_universe(GENESIS_UID).totalMigratedOut, 0);

        // The inherited query resolves in a child WITHOUT insolvency: the resolver's fee share is
        // paid from the spawn-time funding.
        // No report lands, so after the reporting window it resolves INVALID with a resolver reward.
        vm.warp(vm.getBlockTimestamp() + multiverse.REPORTING_PERIOD() + multiverse.REPORTING_PERIOD());
        uint256 resolverBalanceBefore = multiverse.repTokenOf(child1).balanceOf(bystander);
        vm.prank(bystander);
        multiverse.resolve(child1, openQueryId);
        assertEq(multiverse.getOutcome(child1, openQueryId), INVALID_OUTCOME);
        assertEq(multiverse.repTokenOf(child1).balanceOf(bystander), resolverBalanceBefore + DEFAULT_FEE);
        // The consumed fee leaves the child's aggregate; the sibling's copy is independent.
        assertEq(_universe(child1).totalQueryFees, 0);
        assertEq(_universe(child2).totalQueryFees, DEFAULT_FEE);
    }

    function test_PotMigration_ParentClaimsBlockedAfterFork() public {
        // A query resolved BEFORE the fork with an unclaimed winning stake.
        uint256 resolvedQueryId = _createDefaultQuery();
        _report(user, resolvedQueryId, OUTCOME_A);
        _report(challenger, resolvedQueryId, OUTCOME_B);
        _warpPastAppealWindow(resolvedQueryId);
        vm.prank(bystander);
        multiverse.resolve(GENESIS_UID, resolvedQueryId);

        _forkGenesis();

        // The pot is moved: parent-side claims are gated off cleanly, the stake goes through
        // migrateStake into a child instead.
        vm.prank(challenger);
        vm.expectRevert(Multiverse.InvalidUniverseState.selector);
        multiverse.claim(GENESIS_UID, resolvedQueryId);
        uint256[] memory queryIds = new uint256[](1);
        queryIds[0] = resolvedQueryId;
        vm.prank(challenger);
        vm.expectRevert(Multiverse.InvalidUniverseState.selector);
        multiverse.claimMultiple(GENESIS_UID, queryIds);
    }

    function test_PotMigration_FeePotCarriesThroughNestedForks() public {
        // A genesis-era open query; the genesis forks; child1 spawns funded with its fee.
        uint256 openQueryId = _createDefaultQuery();
        (, uint248 child1,) = _forkGenesisWithTwoChildren();
        assertEq(_universe(child1).totalQueryFees, DEFAULT_FEE);

        // child1 gets a native query (paid in child1 wREP by the migrated user), then forks on it.
        ILituusRep child1Rep = multiverse.repTokenOf(child1);
        vm.prank(user);
        child1Rep.approve(address(multiverse), type(uint256).max);
        uint256 nestedQueryId = multiverse.queryCount();
        vm.prank(user);
        multiverse.createQuery(child1, DEFAULT_QUESTION, DEFAULT_NUMBER_OF_OUTCOMES);
        // The mock controller charges the flat default in the child too (the inherited demand history is the
        // fork statistics suite's subject); what matters here is that the fee joins child1's pot.
        (,, uint256 nestedFee,,) = multiverse.queries(nestedQueryId);
        assertEq(nestedFee, DEFAULT_FEE);
        assertEq(_universe(child1).totalQueryFees, DEFAULT_FEE + nestedFee);
        _escalateToFork(child1, nestedQueryId, user, user);

        // child1's frozen aggregate keeps the nested forking query's fee; the grandchild takes it out at spawn.
        // The genesis-era fee carries: the grandchild spawns funded with it, so the inherited query is resolvable
        // two fork levels below its origin.
        assertEq(_universe(child1).totalQueryFees, DEFAULT_FEE + nestedFee);
        vm.prank(bystander);
        multiverse.spawnChildUniverse(child1, OUTCOME_A);
        uint248 grandchild = _childId(child1, OUTCOME_A);
        assertEq(_universe(grandchild).totalQueryFees, DEFAULT_FEE);
        assertEq(multiverse.getOutcome(grandchild, openQueryId), 0); // still unresolved
    }

    /// @dev Resolves `queryId` in `universeId` once its window there has expired and the resolver's ramp is
    ///      full: unreported, it resolves INVALID. Returns what the resolver was paid and what was burned.
    function _resolveExpired(uint248 universeId, uint256 queryId) internal returns (uint256 paid, uint256 burned) {
        ILituusRep repToken = multiverse.repTokenOf(universeId);
        uint256 balanceBefore = repToken.balanceOf(bystander);
        uint256 supplyBefore = repToken.totalSupply();
        vm.prank(bystander);
        multiverse.resolve(universeId, queryId);
        assertEq(multiverse.getOutcome(universeId, queryId), INVALID_OUTCOME);
        paid = repToken.balanceOf(bystander) - balanceBefore;
        burned = supplyBefore - repToken.totalSupply();
    }

    function test_PotMigration_LeavesAOneWeiFeePotParked() public {
        // A fee pot of one wei makes no child share at a rate above 1: a vault mints nothing for it and would
        // revert, blocking every child of the fork for good, the pot being frozen in the forked parent. The
        // spawn draws only for whole child shares, so the wei stays parked. The frozen pot also holds the
        // forking query's fee, which the child takes out first.
        _moveGenesisRateAboveOne();
        uint256 openQueryId = _createQueryWithFee(1);
        _forkGenesis();
        assertEq(_universe(GENESIS_UID).totalQueryFees, 1 + DEFAULT_FEE);

        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_A);
        uint248 child1 = _childId(GENESIS_UID, OUTCOME_A);
        assertEq(_universe(child1).totalQueryFees, 0);
        // Nothing was drawn: the fee pot's wei stays parked, and the forking query's ladder ran in its creation
        // block, so its reporter earned no fee share.
        assertEq(_drawnIntoChild(GENESIS_UID, OUTCOME_A), 0);
        assertEq(multiverse.getOutcome(child1, openQueryId), 0); // still unresolved

        // The query still resolves in the child: its fee is consumed out of an empty pot, so nothing is paid and
        // nothing burned.
        vm.warp(vm.getBlockTimestamp() + 2 * REPORTING_PERIOD);
        (uint256 paid, uint256 burned) = _resolveExpired(child1, openQueryId);
        assertEq(paid, 0);
        assertEq(burned, 0);
    }

    function test_PotMigration_CopiesATwoWeiFeePot() public {
        // Two wei make a share at any rate (the child's vault opens at the parent's rate), so they are drawn.
        _moveGenesisRateAboveOne();
        uint256 openQueryId = _createQueryWithFee(2);
        _forkGenesis();
        assertEq(_universe(GENESIS_UID).totalQueryFees, 2 + DEFAULT_FEE);

        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_A);
        uint248 child1 = _childId(GENESIS_UID, OUTCOME_A);
        // At this rate two wei of wREP are two wei of REP, rounded down, and those make one child share.
        assertEq(_drawnIntoChild(GENESIS_UID, OUTCOME_A), 2);
        assertEq(_universe(child1).totalQueryFees, 1);

        // The child holds one wei for a two-wei fee: the resolver gets that wei.
        vm.warp(vm.getBlockTimestamp() + 2 * REPORTING_PERIOD);
        (uint256 paid,) = _resolveExpired(child1, openQueryId);
        assertEq(paid, 1);
        assertEq(_universe(child1).totalQueryFees, 0);
    }

    function test_PotMigration_CopiesAOneWeiFeePotAtARateOfOne() public {
        // At a rate of exactly 1 a single wei makes a child share, so the spawn copies it, as it pays a one-wei
        // forking tip there (see test_Spawn_PaysAOneWeiForkingTipAtARateOfOne): a part is left parked only when
        // it makes no share. The query resolves in the child and its resolver gets the wei.
        assertEq(genesisRep.rate(), 1 ether);
        uint256 openQueryId = _createQueryWithFee(1);
        _forkGenesis();
        assertEq(_universe(GENESIS_UID).totalQueryFees, 1 + DEFAULT_FEE);

        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_A);
        uint248 child1 = _childId(GENESIS_UID, OUTCOME_A);
        assertEq(_universe(child1).totalQueryFees, 1);
        assertEq(_drawnIntoChild(GENESIS_UID, OUTCOME_A), 1);

        vm.warp(vm.getBlockTimestamp() + 2 * REPORTING_PERIOD);
        (uint256 paid, uint256 burned) = _resolveExpired(child1, openQueryId);
        assertEq(paid, 1);
        assertEq(burned, 0);
        assertEq(_universe(child1).totalQueryFees, 0);
    }

    /* ============================================ FEE POOL CLAMP ============================================ */

    /// @dev Moves the genesis rate above 1, creates a query for each of `fees`, forks the genesis and spawns its
    ///      outcome-A child. At this rate the child's copy of the fee pool comes out a wei short of the fees.
    function _spawnAShortChild(uint256[] memory fees) internal returns (uint248 child, uint256[] memory queryIds) {
        _moveGenesisRateAboveOne();
        queryIds = new uint256[](fees.length);
        uint256 total;
        for (uint256 i = 0; i < fees.length; ++i) {
            queryIds[i] = _createQueryWithFee(fees[i]);
            total += fees[i];
        }
        _forkGenesis();
        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_A);
        child = _childId(GENESIS_UID, OUTCOME_A);
        assertEq(_universe(child).totalQueryFees, total - 1, "fixture: the copy must lose a wei");
    }

    /// @dev Three inherited queries in a child whose fee pool is a wei short. The first two resolved are paid
    ///      their whole fees; the last gets what the pool still holds, a wei less than its fee. The pool ends
    ///      empty. Without the clamp the last resolution would revert and the query could never resolve there.
    function test_FeePool_ShortChild_LastQueryGetsWhatIsLeft() public {
        uint256[] memory fees = new uint256[](3);
        fees[0] = 1 ether + 1;
        fees[1] = 0.3 ether + 7;
        fees[2] = 2 ether + 3;
        (uint248 child, uint256[] memory queryIds) = _spawnAShortChild(fees);

        vm.warp(vm.getBlockTimestamp() + 2 * REPORTING_PERIOD);
        (uint256 paid,) = _resolveExpired(child, queryIds[0]);
        assertEq(paid, fees[0]);
        (paid,) = _resolveExpired(child, queryIds[1]);
        assertEq(paid, fees[1]);
        assertEq(_universe(child).totalQueryFees, fees[2] - 1);
        (paid,) = _resolveExpired(child, queryIds[2]);
        assertEq(paid, fees[2] - 1);
        assertEq(_universe(child).totalQueryFees, 0);
        assertEq(multiverse.repTokenOf(child).balanceOf(address(multiverse)), 0);
    }

    /// @dev Half way up the resolver's ramp in a short child: the ramp is measured on the fee the pool could
    ///      give. The resolver gets half of it, the other half is burned and recorded as profit, and the two add
    ///      up to the pool.
    function test_FeePool_ShortChild_UnreportedRampOnTheConsumedFee() public {
        uint256[] memory fees = new uint256[](1);
        fees[0] = 1 ether + 1;
        (uint248 child, uint256[] memory queryIds) = _spawnAShortChild(fees);
        uint256 consumed = fees[0] - 1;

        // The query's clock in the child is the parent's fork time: the ramp runs from there plus a period.
        vm.warp(vm.getBlockTimestamp() + REPORTING_PERIOD + REPORTING_PERIOD / 2);
        (uint256 paid, uint256 burned) = _resolveExpired(child, queryIds[0]);
        assertEq(paid, consumed / 2);
        assertEq(burned, consumed - consumed / 2);
        assertEq(feeCtl.recordedProfit(child), burned);
        assertEq(_universe(child).totalQueryFees, 0);
    }

    /// @dev The stakes path in a short child: a sole report half way through the window earns half of the fee
    ///      the pool could give, the other half is burned, and the reporter gets the stake back with the share.
    function test_FeePool_ShortChild_ReportedRampOnTheConsumedFee() public {
        uint256[] memory fees = new uint256[](1);
        fees[0] = 1 ether + 1;
        (uint248 child, uint256[] memory queryIds) = _spawnAShortChild(fees);
        uint256 consumed = fees[0] - 1;
        ILituusRep childRep = multiverse.repTokenOf(child);
        _wrapFromZoltar(child, challenger, 100 ether);

        vm.warp(vm.getBlockTimestamp() + REPORTING_PERIOD / 2);
        uint256 balanceBefore = childRep.balanceOf(challenger);
        vm.prank(challenger);
        multiverse.report(child, queryIds[0], OUTCOME_B);
        vm.warp(vm.getBlockTimestamp() + APPEAL_PERIOD + 1);
        uint256 supplyBefore = childRep.totalSupply();
        vm.prank(bystander);
        multiverse.resolve(child, queryIds[0]);

        assertEq(multiverse.getOutcome(child, queryIds[0]), OUTCOME_B);
        assertEq(childRep.balanceOf(challenger) - balanceBefore, consumed / 2);
        assertEq(supplyBefore - childRep.totalSupply(), consumed - consumed / 2);
        assertEq(_universe(child).totalQueryFees, 0);
    }

    /// @dev A child whose fee pool is a wei short forks on its only open query, first reported at the end of the
    ///      window, so the reporter earned the whole fee. The forking query's fee stays in the child's frozen
    ///      pool and each grandchild takes out what that pool holds, a wei under the fee. Its reporter is paid
    ///      that, and the stake claims still find their REP parked: none draws past the parked balance. Taking
    ///      the full fee here would leave the parked balance a wei short at this rate, and a winner's stake claim
    ///      would revert for good.
    function test_FeePool_ShortChildForksOnItsOnlyQuery_StakeClaimsSucceed() public {
        // A rate and fee where the full fee overdrew the parked balance (found by a scan over rates, checked at
        // the end).
        _burnShares(genesisRep, user, 4.37 ether + 8);
        uint256 fee = 1 ether + 4;
        uint256 queryId = _createQueryWithFee(fee);
        _forkGenesis();
        uint256 genesisForkTime = vm.getBlockTimestamp();
        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_A);
        uint248 child = _childId(GENESIS_UID, OUTCOME_A);
        assertEq(_universe(child).totalQueryFees, fee - 1, "fixture: the copy must lose a wei");
        _wrapFromZoltar(child, user, 1000 ether);
        _wrapFromZoltar(child, challenger, 1000 ether);
        ILituusRep childRep = multiverse.repTokenOf(child);

        // The first reports land at the last second of the window restarted at the genesis fork.
        vm.warp(genesisForkTime + REPORTING_PERIOD);
        _escalateToFork(child, queryId, user, challenger);
        assertEq(_universe(child).totalQueryFees, fee - 1);
        uint256 parked = zoltar.getMigrationRepBalanceAttoRep(address(multiverse), child);

        uint256[2] memory outcomes = [OUTCOME_A, OUTCOME_B];
        address[2] memory reporters = [user, challenger];
        bool fullFeeOverdraws;
        for (uint256 i = 0; i < 2; ++i) {
            multiverse.spawnChildUniverse(child, outcomes[i]);
            uint248 grandchild = _childId(child, outcomes[i]);
            ILituusRep grandchildRep = multiverse.repTokenOf(grandchild);
            assertEq(_universe(grandchild).totalQueryFees, 0);
            uint256 feeShares = _asChildShares(childRep, fee - 1);
            assertEq(grandchildRep.balanceOf(reporters[i]), feeShares);
            assertLe(feeShares, fee - 1);
            vm.prank(reporters[i]);
            multiverse.migrateStake(child, queryId, outcomes[i], outcomes[i]);
            uint256 drawn = _drawnIntoChild(child, outcomes[i]);
            assertLe(drawn, parked);
            // The same draws with the reporter paid the full fee: the spawn drew the cost of its fee shares,
            // rounded up, and nothing else.
            uint256 spawnDraw = childRep.convertToAssetsUp(feeShares);
            uint256 fullFeeDraw = childRep.convertToAssetsUp(_asChildShares(childRep, fee));
            if (drawn - spawnDraw + fullFeeDraw > parked) fullFeeOverdraws = true;
        }
        assertTrue(fullFeeOverdraws, "fixture: the full fee must overdraw the parked balance at this rate");
    }

    /// @dev A spawn that copies the fee pool and the carried tips and pays the forking query's reporter draws from
    ///      the parked balance once, at a rate off 1: what the child's shares cost, rounded up. The fee amounts
    ///      make what a draw of their own would, and the vault mints the draw back exactly, so every part is booked
    ///      to the wei. The draw is never more than drawing each part on its own.
    function test_Spawn_DrawsOnce() public {
        _moveGenesisRateAboveOne();
        uint256 openFee = 1 ether + 1;
        uint256 openQueryId = _createQueryWithFee(openFee);
        vm.prank(bystander);
        multiverse.tip(GENESIS_UID, openQueryId, 0.3 ether + 7);
        uint256 forkQueryId = _createDefaultQuery();
        uint256 forkTip = 0.2 ether + 3;
        vm.prank(bystander);
        multiverse.tip(GENESIS_UID, forkQueryId, forkTip);
        // The first rung lands 18 hours in: the reporter earns a quarter of the fee.
        _escalateToFork(GENESIS_UID, forkQueryId, user, challenger, 18 hours);

        // What each part makes in the child, whose vault opens at the genesis rate.
        UniverseView memory genesis = _universe(GENESIS_UID);
        uint256 carried = genesis.carriedTips;
        uint256 forkCut = forkTip * carried / genesis.totalTips;
        uint256 childFees = _asChildShares(genesisRep, openFee);
        uint256 feeShares = _asChildShares(genesisRep, DEFAULT_FEE / 4);
        uint256 draw = genesisRep.convertToAssetsUp(childFees + carried + feeShares);
        // One split from the parked balance, of exactly that, and no other.
        uint256[] memory splitOutcomes = new uint256[](1);
        splitOutcomes[0] = OUTCOME_A;
        vm.expectCall(
            address(zoltar), abi.encodeCall(zoltar.splitMigrationRep, (GENESIS_UID, draw, splitOutcomes)), uint64(1)
        );
        vm.expectCall(address(zoltar), abi.encodeWithSelector(zoltar.splitMigrationRep.selector), uint64(1));
        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_A);

        uint248 child = _childId(GENESIS_UID, OUTCOME_A);
        ILituusRep childRep = multiverse.repTokenOf(child);
        assertEq(_universe(child).totalQueryFees, childFees);
        assertEq(_universe(child).totalTips, carried - forkCut);
        assertEq(childRep.balanceOf(user), forkCut + feeShares);
        assertLe(feeShares, DEFAULT_FEE / 4);
        assertEq(childRep.balanceOf(address(multiverse)), childFees + carried - forkCut);
        assertLe(
            draw,
            genesisRep.convertToAssets(openFee) + genesisRep.convertToAssetsUp(carried)
                + genesisRep.convertToAssets(DEFAULT_FEE / 4)
        );
    }

    function test_Spawn_SeedsTheChildFromTheParentWithTheController() public {
        _forkGenesis();
        uint48 parentForkTime = _universe(GENESIS_UID).forkTime;
        vm.warp(vm.getBlockTimestamp() + 2 days);

        uint248 child = _childId(GENESIS_UID, OUTCOME_A);
        vm.prank(bystander);
        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_A);

        // Seeded from its parent as of the fork trigger, not the spawn.
        assertEq(feeCtl.seededFrom(child), GENESIS_UID);
        assertEq(feeCtl.seededAt(child), parentForkTime);
        assertLt(parentForkTime, vm.getBlockTimestamp());
    }

    function test_Spawn_Reverts() public {
        // No such universe.
        uint248 unspawned = _childId(GENESIS_UID, OUTCOME_A);
        vm.expectRevert(Multiverse.InvalidUniverse.selector);
        multiverse.spawnChildUniverse(unspawned, OUTCOME_A);

        // Not forking yet.
        vm.expectRevert(Multiverse.InvalidUniverseState.selector);
        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_A);

        _forkGenesis();

        // Outcome outside the forking query's outcome set.
        vm.expectRevert(Multiverse.InvalidOutcome.selector);
        multiverse.spawnChildUniverse(GENESIS_UID, 0);
        vm.expectRevert(Multiverse.InvalidOutcome.selector);
        multiverse.spawnChildUniverse(GENESIS_UID, DEFAULT_NUMBER_OF_OUTCOMES + 1);

        // Spawning is idempotence-safe: the same outcome cannot be spawned twice.
        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_A);
        vm.expectRevert(Multiverse.InvalidUniverse.selector);
        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_A);

        // A Zoltar child deployed directly at the Zoltar level does not block the Lituus spawn:
        // Zoltar's deployChild reverts on an existing universe, so spawn deploys a Zoltar child
        // only when the child's Zoltar rep token is still zero.
        zoltar.deployChild(GENESIS_UID, OUTCOME_B);
        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_B);

        // The spawn window never closes: a child still spawns after the migration window has lapsed.
        vm.warp(vm.getBlockTimestamp() + multiverse.MIGRATION_DURATION());
        multiverse.spawnChildUniverse(GENESIS_UID, INVALID_OUTCOME);
        assertEq(uint8(_universeState(_childId(GENESIS_UID, INVALID_OUTCOME))), uint8(Multiverse.UniverseState.Active));
    }

    /* ============================================== MIGRATION ============================================== */

    function test_Migrate_CountsVotesWithRunningMax() public {
        _forkGenesis();
        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_A);
        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_B);
        uint248 child1 = _childId(GENESIS_UID, OUTCOME_A);
        uint248 child2 = _childId(GENESIS_UID, OUTCOME_B);

        // user votes 100 into child1: burn-based exit, counted in underlying assets.
        uint256 userSharesBefore = genesisRep.balanceOf(user);
        vm.prank(user);
        multiverse.migrate(GENESIS_UID, OUTCOME_A, 100 ether);
        assertEq(genesisRep.balanceOf(user), userSharesBefore - 100 ether);
        ILituusRep child1Rep = multiverse.repTokenOf(child1);
        assertEq(child1Rep.balanceOf(user), 100 ether); // rate parity: same share count

        assertEq(_universe(child1).totalMigratedIn, 100 ether);
        assertEq(_universe(GENESIS_UID).maxMigratedOut, 100 ether);
        assertEq(_universe(GENESIS_UID).favoriteChild, child1);

        // challenger outvotes into child2: the running max flips (strict >).
        vm.prank(challenger);
        multiverse.migrate(GENESIS_UID, OUTCOME_B, 150 ether);
        assertEq(_universe(GENESIS_UID).maxMigratedOut, 150 ether);
        assertEq(_universe(GENESIS_UID).favoriteChild, child2);

        // An equal amount does NOT flip the winner: first-to-reach holds it.
        vm.prank(user);
        multiverse.migrate(GENESIS_UID, OUTCOME_A, 50 ether);
        assertEq(_universe(GENESIS_UID).maxMigratedOut, 150 ether);
        assertEq(_universe(GENESIS_UID).favoriteChild, child2);

        // Adding to previously leading child does flip the winner: the running max is strict >.
        vm.prank(user);
        multiverse.migrate(GENESIS_UID, OUTCOME_A, 1 ether);
        assertEq(_universe(GENESIS_UID).maxMigratedOut, 151 ether);
        assertEq(_universe(GENESIS_UID).favoriteChild, child1);

        // The parent's outflow counter accumulates every migration: the live electorate measure
        // (the 2/3 denominator and the SR max supply, read at the end of migration).
        assertEq(_universe(GENESIS_UID).totalMigratedOut, 301 ether);
    }

    function test_Migrate_EmitsMigratedAndReturnsChildShares() public {
        // A burn before the fork moves the genesis rate above 1, so assets differ from shares.
        _burnShares(genesisRep, user, 50 ether);
        _forkGenesis();
        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_A);
        uint248 child1 = _childId(GENESIS_UID, OUTCOME_A);
        ILituusRep child1Rep = multiverse.repTokenOf(child1);

        // The child opens at the parent's rate; a burn in the child moves its rate above that, so child shares
        // differ from both.
        vm.prank(bystander);
        multiverse.migrate(GENESIS_UID, OUTCOME_A, 100 ether);
        _burnShares(child1Rep, bystander, 50 ether);

        uint256 shares = 100 ether;
        uint256 assets = genesisRep.convertToAssets(shares);
        uint256 expectedChildShares = child1Rep.convertToShares(assets);
        // assets, parent shares and child shares are all different
        assertGt(assets, shares);
        assertLt(expectedChildShares, shares);

        vm.expectEmit(true, true, true, true, address(multiverse));
        emit Multiverse.Migrated(user, GENESIS_UID, child1, assets);
        vm.prank(user);
        (uint248 childUniverseId, uint256 childShares) = multiverse.migrate(GENESIS_UID, OUTCOME_A, shares);

        // The return values name the child and what was credited to the caller there.
        assertEq(childUniverseId, child1);
        assertEq(childShares, expectedChildShares);
        assertEq(child1Rep.balanceOf(user), childShares);
    }

    function test_Migrate_Reverts() public {
        // Only forking universes accept migration.
        vm.prank(user);
        vm.expectRevert(Multiverse.InvalidUniverseState.selector);
        multiverse.migrate(GENESIS_UID, OUTCOME_A, 1 ether);

        _forkGenesis();

        // The target child must be spawned first (no auto-spawn in the minimal flow).
        vm.prank(user);
        vm.expectRevert(Multiverse.InvalidUniverse.selector);
        multiverse.migrate(GENESIS_UID, OUTCOME_A, 1 ether);

        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_A);
        // The forked vault is permanently unwrap-paused; migrate's exit lane is pause-exempt.
        vm.prank(user);
        vm.expectRevert(abi.encodeWithSignature("UnwrapIsPaused()"));
        multiverse.unwrap(GENESIS_UID, 1 ether, 0);
        vm.prank(user);
        multiverse.migrate(GENESIS_UID, OUTCOME_A, 1 ether);

        // The vote window closes 30 days after the fork, by clock — no state change needed.
        // The nested fork case is not tested here.
        vm.warp(vm.getBlockTimestamp() + multiverse.MIGRATION_DURATION());
        vm.prank(user);
        vm.expectRevert(Multiverse.MigrationWindowClosed.selector);
        multiverse.migrate(GENESIS_UID, OUTCOME_A, 1 ether);
    }

    function test_Migrate_RevertsOnAWeiThatMakesNoChildShare() public {
        // Pins a known edge: at a rate above 1 a single wei of wREP is worth less than one child share, so the
        // child vault's wrap rejects it and the caller keeps the wei. Nothing guards this: the amount is the
        // caller's own choice, and two wei already go through.
        _moveGenesisRateAboveOne();
        _forkGenesis();
        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_A);
        uint256 sharesBefore = genesisRep.balanceOf(bystander);

        vm.prank(bystander);
        vm.expectRevert(LituusRep.ZeroShares.selector);
        multiverse.migrate(GENESIS_UID, OUTCOME_A, 1);
        assertEq(genesisRep.balanceOf(bystander), sharesBefore);

        vm.prank(bystander);
        (, uint256 childShares) = multiverse.migrate(GENESIS_UID, OUTCOME_A, 2);
        assertEq(childShares, 1);
    }

    /* ============================================== RESOLUTION ============================================== */

    function test_AdvanceForkState_DesignatesWinnerAndRepointsCanonicalHeir() public {
        _forkGenesis();
        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_A);
        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_B);
        uint248 child2 = _childId(GENESIS_UID, OUTCOME_B);
        vm.prank(challenger);
        multiverse.migrate(GENESIS_UID, OUTCOME_B, 200 ether);

        // The vote must be over before resolution.
        vm.expectRevert(Multiverse.MigrationWindowNotClosed.selector);
        multiverse.advanceForkState(GENESIS_UID);

        vm.warp(vm.getBlockTimestamp() + multiverse.MIGRATION_DURATION());
        // For now advanceForkState always resolves the fork (the 2/3 check and the supply
        // restoration branch are not implemented yet).
        multiverse.advanceForkState(GENESIS_UID);

        // Parent archived, winner canonical, canonical timeline repointed. The parent vault stays
        // unwrap-paused forever: unmigrated wREP's way is the Lituus claim/migration lanes.
        assertEq(uint8(_universeState(GENESIS_UID)), uint8(Multiverse.UniverseState.PostFork));
        assertTrue(genesisRep.unwrapPaused());
        assertEq(multiverse.canonicalHeir(), child2);
        assertTrue(_universe(child2).isCanonical);

        // Children need no per-child resolution: they have been Active since spawn (whether the
        // parent's fork is settled is derivable from the parent's state).
        assertEq(uint8(_universeState(child2)), uint8(Multiverse.UniverseState.Active));
        assertEq(uint8(_universeState(_childId(GENESIS_UID, OUTCOME_A))), uint8(Multiverse.UniverseState.Active));
    }

    /* ============================================== END-TO-END ============================================== */

    /// @dev The minimal-flow gate: fork -> lazy spawn (children Active from birth) -> nested
    ///      fork -> migration voting -> root-first resolution -> canonical outcome lookup
    ///      through the heir.
    function test_EndToEnd_MinimalForkFlow() public {
        // Fork the genesis on a 3-outcome query (the fork fires inside the report that lands the
        // second outcome on the cap); two of four possible children spawn lazily and the votes
        // make child2 lead 400 to 320.
        (uint256 forkQueryId, uint248 child1, uint248 child2) = _forkGenesisWithTwoChildren();
        assertEq(uint8(_universeState(GENESIS_UID)), uint8(Multiverse.UniverseState.Migration));

        // Each child answers the forking query its own way.
        assertEq(multiverse.getOutcome(child1, forkQueryId), OUTCOME_A);
        assertEq(multiverse.getOutcome(child2, forkQueryId), OUTCOME_B);
        assertEq(_universe(GENESIS_UID).favoriteChild, child2);

        // A freshly spawned child is query-functional while its parent is still mid-Migration.
        ILituusRep child1Rep = multiverse.repTokenOf(child1);
        vm.prank(user);
        child1Rep.approve(address(multiverse), type(uint256).max);
        uint256 nestedQueryId = multiverse.queryCount();
        vm.prank(user);
        multiverse.createQuery(child1, DEFAULT_QUESTION, DEFAULT_NUMBER_OF_OUTCOMES);

        // ...and can even fork (a fork during a fork): child1 goes Active -> Migration.
        _escalateToFork(child1, nestedQueryId, user, user);
        assertEq(uint8(_universeState(child1)), uint8(Multiverse.UniverseState.Migration));

        // A grandchild spawns under the nested fork.
        vm.prank(bystander);
        multiverse.spawnChildUniverse(child1, OUTCOME_A);
        uint248 grandchild = _childId(child1, OUTCOME_A);
        assertEq(multiverse.getOutcome(grandchild, nestedQueryId), OUTCOME_A);

        // Root-first ordering: the nested fork cannot advance before the genesis fork resolves.
        vm.warp(vm.getBlockTimestamp() + multiverse.MIGRATION_DURATION());
        vm.expectRevert(Multiverse.ParentForkNotResolved.selector);
        multiverse.advanceForkState(child1);

        // Resolve the genesis fork (always resolves for now; the 2/3 / supply-restoration branch is
        // not implemented yet). The winner needs no per-child step: children are Active since spawn.
        multiverse.advanceForkState(GENESIS_UID);
        assertEq(multiverse.canonicalHeir(), child2);
        assertEq(uint8(_universeState(child2)), uint8(Multiverse.UniverseState.Active));
        // The canonical answer of the forking query is now the winner's outcome.
        assertEq(multiverse.getOutcome(GENESIS_UID, forkQueryId), OUTCOME_B);

        // Now the nested fork resolves (its own window is over; its parent is PostFork). child1 is
        // non-canonical, so the canonical timeline does not move. child1 forked, so its vault is
        // permanently paused — resolution does not reopen it.
        assertTrue(child1Rep.unwrapPaused());
        multiverse.advanceForkState(child1);
        assertTrue(child1Rep.unwrapPaused());
        assertEq(uint8(_universeState(child1)), uint8(Multiverse.UniverseState.PostFork));
        assertEq(uint8(_universeState(grandchild)), uint8(Multiverse.UniverseState.Active));
        assertEq(multiverse.canonicalHeir(), child2);
    }

    /// @dev Non-canonical outcome forwarding: a query pending when its universe forks is later
    ///      resolved in a descendant; a lookup keyed to the stale parent universe finds it through
    ///      the settled favoriteChild line. The canonical line never sees it.
    function test_GetOutcome_NonCanonicalWalksForwardAlongFavoriteChildLine() public {
        // Genesis forks; child1 loses the canonical vote to child2, so child1's line is
        // non-canonical.
        (, uint248 child1,) = _forkGenesisWithTwoChildren();
        // The bystander's extra vote funds the later nested-fork migration with child1 REP.
        vm.prank(bystander);
        multiverse.migrate(GENESIS_UID, OUTCOME_A, 20 ether);

        // A query is created in child1 and left pending while a second query forks child1.
        ILituusRep child1Rep = multiverse.repTokenOf(child1);
        vm.startPrank(user);
        child1Rep.approve(address(multiverse), type(uint256).max);
        uint256 pendingQueryId = multiverse.queryCount();
        multiverse.createQuery(child1, DEFAULT_QUESTION, DEFAULT_NUMBER_OF_OUTCOMES);
        uint256 nestedQueryId = multiverse.queryCount();
        multiverse.createQuery(child1, DEFAULT_QUESTION, DEFAULT_NUMBER_OF_OUTCOMES);
        vm.stopPrank();
        _escalateToFork(child1, nestedQueryId, user, user);

        // The grandchild spawns and receives child1's only migration vote.
        vm.prank(bystander);
        multiverse.spawnChildUniverse(child1, OUTCOME_A);
        uint248 grandchild = _childId(child1, OUTCOME_A);
        vm.prank(bystander);
        multiverse.migrate(child1, OUTCOME_A, 16 ether);

        // While child1's fork is still migrating, its favoriteChild is a running max and is not
        // followed: the leader's recorded answer stays invisible until the fork settles.
        assertEq(multiverse.getOutcome(grandchild, nestedQueryId), OUTCOME_A);
        assertEq(multiverse.getOutcome(child1, nestedQueryId), 0);

        // Both forks settle root-first; the grandchild is child1's settled favoriteChild.
        vm.warp(vm.getBlockTimestamp() + multiverse.MIGRATION_DURATION());
        multiverse.advanceForkState(GENESIS_UID);
        multiverse.advanceForkState(child1);
        assertEq(_universe(child1).favoriteChild, grandchild);

        // The forking query never resolves in child1 itself; a lookup keyed to the stale
        // non-canonical universe follows the settled favoriteChild line forward to the winner's
        // answer, recorded in the grandchild at spawn.
        assertEq(multiverse.getOutcome(child1, nestedQueryId), OUTCOME_A);
        // The pending query resolved nowhere: the full walk — forward to the end of the line,
        // then up the parent chain — comes back empty. From the grandchild the backward leg
        // stops at the query's origin universe (child1).
        assertEq(multiverse.getOutcome(child1, pendingQueryId), 0);
        assertEq(multiverse.getOutcome(grandchild, pendingQueryId), 0);
        // The canonical line never crosses into child1's branch: unresolved from the genesis.
        assertEq(multiverse.getOutcome(GENESIS_UID, nestedQueryId), 0);
    }

    /* ======================================= QUERY FLOW ACROSS FORKS ======================================== */

    function test_QueryFlow_ExpiredBeforeForkRestartsInChildren() public {
        // A query expires unreported (window lapses at t0 + 3d, nobody resolves it) before the genesis
        // forks: the fork reopens it. Each child gets a FULL window clocked from the fork, and a second
        // expiry's resolver ramp is anchored at the restarted deadline, not the original one.
        uint256 deadQueryId = _createDefaultQuery();
        vm.warp(vm.getBlockTimestamp() + multiverse.REPORTING_PERIOD() + 18 hours);
        (, uint248 child1, uint248 child2) = _forkGenesisWithTwoChildren();
        uint48 forkTime = uint48(vm.getBlockTimestamp());

        // Not resolvable: the restarted window is open and unreported.
        vm.prank(bystander);
        vm.expectRevert(Multiverse.QueryNotReadyToResolve.selector);
        multiverse.resolve(child1, deadQueryId);

        // Revived: the child accepts a first report, anchored at the fork.
        ILituusRep child1Rep = multiverse.repTokenOf(child1);
        vm.startPrank(user);
        child1Rep.approve(address(multiverse), type(uint256).max);
        multiverse.report(child1, deadQueryId, OUTCOME_A);
        vm.stopPrank();
        ResolutionView memory childRecord = _resolutionIn(child1, deadQueryId);
        assertEq(childRecord.stakeCount, 1);
        assertEq(childRecord.queryCreateTime, forkTime);

        // The sibling restarts independently: left unreported, it expires again on the restarted
        // window and resolves INVALID from its own fee copy. The resolver ramp runs from the
        // restarted deadline (forkTime + 3d): 18h in earns a quarter of the fee.
        vm.warp(uint256(forkTime) + multiverse.REPORTING_PERIOD() + 18 hours);
        vm.prank(bystander);
        multiverse.resolve(child2, deadQueryId);
        assertEq(multiverse.getOutcome(child2, deadQueryId), INVALID_OUTCOME);
        assertEq(_resolutionIn(child2, deadQueryId).queryCreateTime, forkTime);
        assertEq(multiverse.repTokenOf(child2).balanceOf(bystander), DEFAULT_FEE / 4);
        assertEq(_universe(child2).totalQueryFees, 0);
        // The child1 ladder is untouched by the sibling's resolution.
        assertEq(multiverse.getOutcome(child1, deadQueryId), 0);
        assertEq(_universe(child1).totalQueryFees, DEFAULT_FEE);
    }

    function test_QueryFlow_SettledLadderRestartsInChildren() public {
        // A ladder concludes (appeal lapses) but nobody resolves it before the fork: the fork reopens
        // it. Nothing is predetermined — each child starts a brand-new escalation from scratch and may
        // settle differently; the frozen genesis stakes wait for the claims lane.
        uint256 settledQueryId = _createDefaultQuery();
        _report(user, settledQueryId, OUTCOME_A);
        _report(challenger, settledQueryId, OUTCOME_B); // last outcome before the fork: B
        _warpPastAppealWindow(settledQueryId);
        (, uint248 child1, uint248 child2) = _forkGenesisWithTwoChildren();
        uint48 forkTime = uint48(vm.getBlockTimestamp());

        // Not resolvable to the old outcome: the restarted window is open and unreported.
        vm.prank(bystander);
        vm.expectRevert(Multiverse.QueryNotReadyToResolve.selector);
        multiverse.resolve(child1, settledQueryId);

        // A fresh ladder in each child, clocked from the fork, on a cap re-frozen from the child's
        // own supply.
        vm.startPrank(user);
        multiverse.repTokenOf(child1).approve(address(multiverse), type(uint256).max);
        multiverse.report(child1, settledQueryId, OUTCOME_A);
        vm.stopPrank();
        vm.startPrank(challenger);
        multiverse.repTokenOf(child2).approve(address(multiverse), type(uint256).max);
        multiverse.report(child2, settledQueryId, OUTCOME_B);
        vm.stopPrank();
        ResolutionView memory child1Record = _resolutionIn(child1, settledQueryId);
        assertEq(child1Record.stakeCount, 1);
        assertEq(child1Record.queryCreateTime, forkTime);
        assertEq(child1Record.lastReportedOutcome, OUTCOME_A);
        assertGt(child1Record.cap, 0);
        assertEq(_resolutionIn(child2, settledQueryId).stakeCount, 1);

        // Each restarted game resolves on its own terms: the siblings diverge.
        vm.warp(vm.getBlockTimestamp() + multiverse.APPEAL_PERIOD() + 1);
        vm.prank(bystander);
        multiverse.resolve(child1, settledQueryId);
        vm.prank(bystander);
        multiverse.resolve(child2, settledQueryId);
        assertEq(multiverse.getOutcome(child1, settledQueryId), OUTCOME_A);
        assertEq(multiverse.getOutcome(child2, settledQueryId), OUTCOME_B);

        // The frozen genesis record is untouched: outcome unset there, stakes intact for the future
        // claim-and-migrate lane.
        ResolutionView memory frozen = _resolution(settledQueryId);
        assertEq(frozen.outcome, 0);
        assertEq(frozen.stakeCount, 2);
        assertEq(frozen.totalStaked, 3 * DEFAULT_FEE);
    }

    function test_QueryFlow_SettledLadderRestartsAtEveryFork() public {
        // The concluded ladder's record sits at the GENESIS; child1 never touches it and forks again.
        // Every fork reopens the query: in the grandchild its clock is child1's fork, not the genesis'.
        uint256 settledQueryId = _createDefaultQuery();
        _report(user, settledQueryId, OUTCOME_A);
        _warpPastAppealWindow(settledQueryId);
        (, uint248 child1,) = _forkGenesisWithTwoChildren();

        ILituusRep child1Rep = multiverse.repTokenOf(child1);
        vm.prank(user);
        child1Rep.approve(address(multiverse), type(uint256).max);
        uint256 nestedQueryId = multiverse.queryCount();
        vm.prank(user);
        multiverse.createQuery(child1, DEFAULT_QUESTION, DEFAULT_NUMBER_OF_OUTCOMES);
        _escalateToFork(child1, nestedQueryId, user, user);
        uint48 child1ForkTime = uint48(vm.getBlockTimestamp());
        vm.prank(bystander);
        multiverse.spawnChildUniverse(child1, OUTCOME_A);
        uint248 grandchild = _childId(child1, OUTCOME_A);
        vm.prank(user);
        multiverse.migrate(child1, OUTCOME_A, 60 ether);
        // The settled query's fee copy carries into the grandchild (the nested forking query's own
        // fee is left out of the copy at the grandchild's spawn).
        assertEq(_universe(grandchild).totalQueryFees, DEFAULT_FEE);

        // Reopened two levels down: the old outcome is not resolvable, and the grandchild accepts a
        // fresh first report anchored at child1's fork.
        vm.prank(bystander);
        vm.expectRevert(Multiverse.QueryNotReadyToResolve.selector);
        multiverse.resolve(grandchild, settledQueryId);
        vm.startPrank(user);
        multiverse.repTokenOf(grandchild).approve(address(multiverse), type(uint256).max);
        multiverse.report(grandchild, settledQueryId, OUTCOME_B);
        vm.stopPrank();
        ResolutionView memory grandchildRecord = _resolutionIn(grandchild, settledQueryId);
        assertEq(grandchildRecord.stakeCount, 1);
        assertEq(grandchildRecord.queryCreateTime, child1ForkTime);
        assertEq(grandchildRecord.lastReportedOutcome, OUTCOME_B);
        // child1 itself never touched it: mid-chain the query still reads unresolved.
        assertEq(multiverse.getOutcome(child1, settledQueryId), 0);
    }

    function test_QueryFlow_OpenWindowRestartsFromForkTime() public {
        // The reporting window is 1 day in (still open) when the genesis forks: the child gets a
        // FULL window whose clock is the fork, not the remainder and not the child's spawn.
        uint256 openQueryId = _createDefaultQuery();
        vm.warp(vm.getBlockTimestamp() + multiverse.APPEAL_PERIOD());
        _forkGenesis();
        uint48 forkTime = uint48(vm.getBlockTimestamp());
        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_A);
        uint248 child1 = _childId(GENESIS_UID, OUTCOME_A);
        vm.prank(user);
        multiverse.migrate(GENESIS_UID, OUTCOME_A, 100 ether);

        // Exactly at forkTime + 3 days the window is still open (strict <, mirroring the live check).
        vm.warp(uint256(forkTime) + multiverse.REPORTING_PERIOD());
        ILituusRep child1Rep = multiverse.repTokenOf(child1);
        vm.startPrank(user);
        child1Rep.approve(address(multiverse), type(uint256).max);
        multiverse.report(child1, openQueryId, OUTCOME_A);
        vm.stopPrank();

        ResolutionView memory r = _resolutionIn(child1, openQueryId);
        assertEq(r.stakeCount, 1);
        assertEq(r.queryCreateTime, forkTime);
    }

    function test_QueryFlow_LateSpawnedChildReceivesExpiredQueries() public {
        // Two queries with open timers at the fork: one never reported, one with a voided ladder
        // (appeal window still open when the fork hits).
        uint256 unreportedId = _createDefaultQuery();
        uint256 voidedId = _createDefaultQuery();
        // The second query's fee is demand-adjusted upward, so track the aggregate, not 2 * DEFAULT_FEE.
        uint256 feePot = _universe(GENESIS_UID).totalQueryFees;
        _report(user, voidedId, OUTCOME_A);
        _forkGenesis();

        // The child spawns only after the restarted window (3 days from the FORK) already lapsed.
        vm.warp(vm.getBlockTimestamp() + multiverse.REPORTING_PERIOD() + 1);
        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_A);
        uint248 child1 = _childId(GENESIS_UID, OUTCOME_A);

        // Both arrive expired at birth — reporting reverts even in the just-spawned universe, and
        // the voided ladder does NOT revive or resolve to its old outcome: it dies INVALID too.
        vm.prank(user);
        vm.expectRevert(Multiverse.QueryExpired.selector);
        multiverse.report(child1, unreportedId, OUTCOME_A);
        vm.prank(user);
        vm.expectRevert(Multiverse.QueryExpired.selector);
        multiverse.report(child1, voidedId, OUTCOME_B);

        vm.warp(vm.getBlockTimestamp() + multiverse.REPORTING_PERIOD()); // mature the reward ramp
        vm.startPrank(bystander);
        multiverse.resolve(child1, unreportedId);
        multiverse.resolve(child1, voidedId);
        vm.stopPrank();
        assertEq(multiverse.getOutcome(child1, unreportedId), INVALID_OUTCOME);
        assertEq(multiverse.getOutcome(child1, voidedId), INVALID_OUTCOME);
        // Both fee copies funded the child (the forking query's own fee is left out of the copy).
        assertEq(multiverse.repTokenOf(child1).balanceOf(bystander), feePot);
        assertEq(_universe(child1).totalQueryFees, 0);

        // The voided stake is untouched in the frozen genesis record (refund lane = claims phase).
        ResolutionView memory frozen = _resolution(voidedId);
        assertEq(frozen.stakeCount, 1);
        assertGt(frozen.totalStaked, 0);
        assertEq(frozen.outcome, 0);
    }

    function test_QueryFlow_VoidedLadderRestartsFresh() public {
        // A two-stake ladder is mid-appeal when the fork hits: the game is voided and the child
        // starts a brand-new escalation from scratch.
        uint256 voidedId = _createDefaultQuery();
        _report(user, voidedId, OUTCOME_A);
        _report(challenger, voidedId, OUTCOME_B);
        (, uint248 child1,) = _forkGenesisWithTwoChildren();
        uint48 forkTime = uint48(vm.getBlockTimestamp());

        ILituusRep child1Rep = multiverse.repTokenOf(child1);
        vm.startPrank(user);
        child1Rep.approve(address(multiverse), type(uint256).max);
        multiverse.report(child1, voidedId, OUTCOME_B);
        vm.stopPrank();

        // A fresh ladder on the child's own cap grid, clocked from the fork.
        ResolutionView memory childRecord = _resolutionIn(child1, voidedId);
        assertEq(childRecord.stakeCount, 1);
        assertEq(childRecord.queryCreateTime, forkTime);
        assertEq(childRecord.lastReportedOutcome, OUTCOME_B);

        // The restarted game resolves on its own terms; the frozen genesis ladder is untouched.
        vm.warp(vm.getBlockTimestamp() + multiverse.APPEAL_PERIOD() + 1);
        vm.prank(bystander);
        multiverse.resolve(child1, voidedId);
        assertEq(multiverse.getOutcome(child1, voidedId), OUTCOME_B);
        ResolutionView memory frozen = _resolution(voidedId);
        assertEq(frozen.stakeCount, 2);
        assertEq(frozen.outcome, 0);
    }

    function test_QueryFlow_UntouchedMiddleGenerationRestartsQuery() public {
        // Two queries alive at the genesis fork: one never reported, one REPORTED with its appeal
        // window still open. Neither is touched in child1, which holds them for more than 3 days
        // before forking itself. The lapse in the untouched generation does not kill them: child1's
        // fork reopens both in the grandchild with a full window clocked from that fork.
        uint256 strandedId = _createDefaultQuery();
        uint256 reportedStrandedId = _createDefaultQuery();
        // The second query's fee is demand-adjusted upward, so track the aggregate.
        uint256 feePot = _universe(GENESIS_UID).totalQueryFees;
        _report(user, reportedStrandedId, OUTCOME_A);
        (, uint248 child1,) = _forkGenesisWithTwoChildren();

        vm.warp(vm.getBlockTimestamp() + multiverse.REPORTING_PERIOD() + 1);
        ILituusRep child1Rep = multiverse.repTokenOf(child1);
        vm.prank(user);
        child1Rep.approve(address(multiverse), type(uint256).max);
        uint256 nestedQueryId = multiverse.queryCount();
        vm.prank(user);
        multiverse.createQuery(child1, DEFAULT_QUESTION, DEFAULT_NUMBER_OF_OUTCOMES);
        _escalateToFork(child1, nestedQueryId, user, user);
        uint48 child1ForkTime = uint48(vm.getBlockTimestamp());
        vm.prank(bystander);
        multiverse.spawnChildUniverse(child1, OUTCOME_A);
        uint248 grandchild = _childId(child1, OUTCOME_A);
        vm.prank(user);
        multiverse.migrate(child1, OUTCOME_A, 60 ether);
        assertEq(_universe(grandchild).totalQueryFees, feePot);

        // Both are open in the grandchild, anchored at child1's fork — the never-reported one and the
        // one whose pre-fork ladder was voided alike.
        vm.startPrank(user);
        multiverse.repTokenOf(grandchild).approve(address(multiverse), type(uint256).max);
        multiverse.report(grandchild, strandedId, OUTCOME_A);
        multiverse.report(grandchild, reportedStrandedId, OUTCOME_B);
        vm.stopPrank();
        assertEq(_resolutionIn(grandchild, strandedId).queryCreateTime, child1ForkTime);
        assertEq(_resolutionIn(grandchild, strandedId).stakeCount, 1);
        assertEq(_resolutionIn(grandchild, reportedStrandedId).queryCreateTime, child1ForkTime);
        assertEq(_resolutionIn(grandchild, reportedStrandedId).stakeCount, 1);

        // The voided stake is untouched in the frozen genesis record (refund lane = claims phase).
        ResolutionView memory frozen = _resolution(reportedStrandedId);
        assertEq(frozen.stakeCount, 1);
        assertEq(frozen.outcome, 0);
    }

    function test_QueryFlow_AncestorResolvedQueryRejectedInChildren() public {
        // A query fully resolved in the genesis BEFORE the fork: children inherit the answer via the
        // ancestor walk and must reject every attempt to touch it again (the _findResolution guard
        // on the first touch of an inherited query).
        uint256 resolvedId = _createDefaultQuery();
        _report(user, resolvedId, OUTCOME_A);
        _warpPastAppealWindow(resolvedId);
        vm.prank(bystander);
        multiverse.resolve(GENESIS_UID, resolvedId);
        assertEq(multiverse.getOutcome(GENESIS_UID, resolvedId), OUTCOME_A);

        _forkGenesis();
        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_A);
        uint248 child1 = _childId(GENESIS_UID, OUTCOME_A);

        // The answer is inherited...
        assertEq(multiverse.getOutcome(child1, resolvedId), OUTCOME_A);
        // ...and the query is untouchable: report, resolve, and the stake quote all reject it.
        vm.prank(user);
        vm.expectRevert(Multiverse.QueryAlreadyResolved.selector);
        multiverse.report(child1, resolvedId, OUTCOME_B);
        vm.prank(user);
        vm.expectRevert(Multiverse.QueryAlreadyResolved.selector);
        multiverse.resolve(child1, resolvedId);
        vm.expectRevert(Multiverse.QueryAlreadyResolved.selector);
        multiverse.getNextRequiredStake(child1, resolvedId, OUTCOME_B);
    }

    function test_QueryFlow_SiblingBranchQueryNotInherited() public {
        // A query created in child1 after the fork does not exist for the sibling branch: child2
        // does not descend from child1, so the classification walk exhausts the ancestor chain
        // without finding a record and rejects the query as not inherited.
        (, uint248 child1, uint248 child2) = _forkGenesisWithTwoChildren();
        ILituusRep child1Rep = multiverse.repTokenOf(child1);
        vm.prank(user);
        child1Rep.approve(address(multiverse), type(uint256).max);
        uint256 child1QueryId = multiverse.queryCount();
        vm.prank(user);
        multiverse.createQuery(child1, DEFAULT_QUESTION, DEFAULT_NUMBER_OF_OUTCOMES);

        vm.prank(challenger);
        vm.expectRevert(Multiverse.QueryNotInherited.selector);
        multiverse.report(child2, child1QueryId, OUTCOME_A);
        vm.prank(challenger);
        vm.expectRevert(Multiverse.QueryNotInherited.selector);
        multiverse.resolve(child2, child1QueryId);
        vm.expectRevert(Multiverse.QueryNotInherited.selector);
        multiverse.getNextRequiredStake(child2, child1QueryId, OUTCOME_A);
    }

    function test_QueryFlow_RestartedQueryNotReadyToResolveWhileWindowOpen() public {
        // A query with an open window at the fork restarts in the child; while the restarted window
        // is still open and unreported.
        uint256 openQueryId = _createDefaultQuery();
        _forkGenesis();
        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_A);
        uint248 child1 = _childId(GENESIS_UID, OUTCOME_A);

        vm.prank(bystander);
        vm.expectRevert(Multiverse.QueryNotReadyToResolve.selector);
        multiverse.resolve(child1, openQueryId);
        // The failed attempt materialized nothing: the record is still not materialized in this child.
        assertEq(_resolutionIn(child1, openQueryId).queryCreateTime, 0);
    }

    /* ============================================= FORK PAYOUTS ============================================= */

    function test_MigrateStake_PaysWinnerInItsOutcomesChild() public {
        (uint256 forkQueryId, uint248 child1, uint248 child2) = _forkGenesisAndSpawn();
        ILituusRep child1Rep = multiverse.repTokenOf(child1);
        ILituusRep child2Rep = multiverse.repTokenOf(child2);

        // user staked A: a winner in the A child, paid its stake plus B's stakes less the fork burn, in
        // child1 wREP.
        vm.expectEmit(true, true, true, true);
        emit Multiverse.StakeMigrated(user, GENESIS_UID, child1, forkQueryId, WINNER_PAYOUT);
        vm.prank(user);
        multiverse.migrateStake(GENESIS_UID, forkQueryId, OUTCOME_A, OUTCOME_A);
        assertEq(child1Rep.balanceOf(user), WINNER_PAYOUT);
        // The parent record is settled for this (staker, outcome).
        assertEq(multiverse.getUserStake(GENESIS_UID, forkQueryId, user, OUTCOME_A), 0);

        // challenger staked B: the same record pays it in the B child, from that child's own copy of the pot.
        vm.prank(challenger);
        multiverse.migrateStake(GENESIS_UID, forkQueryId, OUTCOME_B, OUTCOME_B);
        assertEq(child2Rep.balanceOf(challenger), WINNER_PAYOUT);

        // Each child drew its payout independently, and neither exceeded the parked balance.
        uint256 parked = zoltar.getMigrationRepBalanceAttoRep(address(multiverse), GENESIS_UID);
        assertLe(_drawnIntoChild(GENESIS_UID, OUTCOME_A), parked);
        assertLe(_drawnIntoChild(GENESIS_UID, OUTCOME_B), parked);
    }

    function test_MigrateStake_RevertsForTheLosingOutcomeOfAChild() public {
        (uint256 forkQueryId,,) = _forkGenesisAndSpawn();

        // In the B child the query resolved to B: an A stake lost there and cannot be paid into it.
        vm.prank(user);
        vm.expectRevert(Multiverse.NotAWinningOutcome.selector);
        multiverse.migrateStake(GENESIS_UID, forkQueryId, OUTCOME_A, OUTCOME_B);
    }

    function test_MigrateStake_Reverts() public {
        uint256 openQueryId = _createDefaultQuery();
        uint256 forkQueryId = _createDefaultQuery();

        // Not forked: the parent's own claim() is the lane.
        vm.prank(user);
        vm.expectRevert(Multiverse.InvalidUniverseState.selector);
        multiverse.migrateStake(GENESIS_UID, forkQueryId, OUTCOME_A, OUTCOME_A);

        _escalateToFork(GENESIS_UID, forkQueryId, user, challenger);

        // The target child must be spawned first.
        vm.prank(user);
        vm.expectRevert(Multiverse.InvalidUniverse.selector);
        multiverse.migrateStake(GENESIS_UID, forkQueryId, OUTCOME_A, OUTCOME_A);

        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_A);

        // A query the caller never staked on has nothing to migrate.
        vm.prank(user);
        vm.expectRevert(Multiverse.NothingToClaim.selector);
        multiverse.migrateStake(GENESIS_UID, openQueryId, OUTCOME_A, OUTCOME_A);

        // No stake on that outcome.
        vm.prank(bystander);
        vm.expectRevert(Multiverse.NothingToClaim.selector);
        multiverse.migrateStake(GENESIS_UID, forkQueryId, OUTCOME_A, OUTCOME_A);

        // A second claim finds the stake zeroed.
        vm.prank(user);
        multiverse.migrateStake(GENESIS_UID, forkQueryId, OUTCOME_A, OUTCOME_A);
        vm.prank(user);
        vm.expectRevert(Multiverse.NothingToClaim.selector);
        multiverse.migrateStake(GENESIS_UID, forkQueryId, OUTCOME_A, OUTCOME_A);
    }

    function test_MigrateStake_RevertsAfterTheMigrationWindowCloses() public {
        (uint256 forkQueryId,,) = _forkGenesisAndSpawn();

        // The claim is a counted vote, so it closes with the migration window, like migrate().
        vm.warp(vm.getBlockTimestamp() + multiverse.MIGRATION_DURATION());
        vm.prank(user);
        vm.expectRevert(Multiverse.MigrationWindowClosed.selector);
        multiverse.migrateStake(GENESIS_UID, forkQueryId, OUTCOME_A, OUTCOME_A);

        // Once the fork is resolved the parent is no longer migrating at all.
        multiverse.advanceForkState(GENESIS_UID);
        vm.prank(user);
        vm.expectRevert(Multiverse.InvalidUniverseState.selector);
        multiverse.migrateStake(GENESIS_UID, forkQueryId, OUTCOME_A, OUTCOME_A);
    }

    function test_MigrateStake_StaysOpenWhileTheParentForkIsUnresolved() public {
        // Genesis forks; user migrates into child1, which then forks on its own query with user on both
        // sides of the ladder.
        (, uint248 child1,) = _forkGenesisWithTwoChildren();
        ILituusRep child1Rep = multiverse.repTokenOf(child1);
        vm.prank(user);
        child1Rep.approve(address(multiverse), type(uint256).max);
        uint256 nestedQueryId = multiverse.queryCount();
        vm.prank(user);
        multiverse.createQuery(child1, DEFAULT_QUESTION, DEFAULT_NUMBER_OF_OUTCOMES);
        _escalateToFork(child1, nestedQueryId, user, user);
        multiverse.spawnChildUniverse(child1, OUTCOME_A);
        multiverse.spawnChildUniverse(child1, OUTCOME_B);
        uint248 grandchildA = _childId(child1, OUTCOME_A);

        // 30 days later child1's own window has lapsed, but the genesis fork is not resolved yet, so
        // child1 keeps migrating and the claim still lands.
        vm.warp(vm.getBlockTimestamp() + multiverse.MIGRATION_DURATION());
        vm.prank(user);
        multiverse.migrateStake(child1, nestedQueryId, OUTCOME_A, OUTCOME_A);
        assertGt(multiverse.repTokenOf(grandchildA).balanceOf(user), 0);

        // Resolving the genesis fork closes child1's window: the B stake can no longer be claimed.
        multiverse.advanceForkState(GENESIS_UID);
        vm.prank(user);
        vm.expectRevert(Multiverse.MigrationWindowClosed.selector);
        multiverse.migrateStake(child1, nestedQueryId, OUTCOME_B, OUTCOME_B);
    }

    function test_MigrateStake_CountsThePrincipalAsAVote() public {
        (uint256 forkQueryId, uint248 child1,) = _forkGenesisAndSpawn();
        uint128 unmigratedBefore = _universe(GENESIS_UID).unmigratedSupply;

        vm.prank(user);
        multiverse.migrateStake(GENESIS_UID, forkQueryId, OUTCOME_A, OUTCOME_A);

        // The 32 ether principal moved from parked to counted; the 19.2 ether of winnings did not vote.
        UniverseView memory genesis = _universe(GENESIS_UID);
        assertEq(genesis.totalMigratedOut, 32 ether);
        assertEq(_universe(child1).totalMigratedIn, 32 ether);
        assertEq(genesis.maxMigratedOut, 32 ether);
        assertEq(genesis.favoriteChild, child1);
        assertEq(_universe(GENESIS_UID).unmigratedSupply, unmigratedBefore - 32 ether);
    }

    function test_MigrateStake_StakerOnBothSidesClaimsInBothChildren() public {
        // user A 1, challenger B 2, user A 3, challenger B 6, challenger A 12, user B 24 (B at the cap),
        // challenger A 16 (A at the cap, fork): user holds 4 on A and 24 on B, challenger 28 on A and 8 on B.
        uint256 queryId = _createDefaultQuery();
        address[7] memory reporters = [user, challenger, user, challenger, challenger, user, challenger];
        uint256[7] memory outcomes = [OUTCOME_A, OUTCOME_B, OUTCOME_A, OUTCOME_B, OUTCOME_A, OUTCOME_B, OUTCOME_A];
        for (uint256 i = 0; i < reporters.length; i++) {
            vm.prank(reporters[i]);
            multiverse.report(GENESIS_UID, queryId, outcomes[i]);
        }
        assertEq(uint8(_universeState(GENESIS_UID)), uint8(Multiverse.UniverseState.Migration));
        assertEq(multiverse.getUserStake(GENESIS_UID, queryId, user, OUTCOME_A), 4 ether);
        assertEq(multiverse.getUserStake(GENESIS_UID, queryId, user, OUTCOME_B), 24 ether);
        assertEq(multiverse.getUserStake(GENESIS_UID, queryId, challenger, OUTCOME_A), 28 ether);
        assertEq(multiverse.getUserStake(GENESIS_UID, queryId, challenger, OUTCOME_B), 8 ether);
        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_A);
        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_B);
        uint248 child1 = _childId(GENESIS_UID, OUTCOME_A);
        uint248 child2 = _childId(GENESIS_UID, OUTCOME_B);

        // Each side's winners share 32 + (32 - 12.8) pro rata, a return of 60%: in child A user holds 4/32 of
        // the winning stakes, in child B 24/32.
        vm.prank(user);
        multiverse.migrateStake(GENESIS_UID, queryId, OUTCOME_A, OUTCOME_A);
        assertEq(multiverse.repTokenOf(child1).balanceOf(user), 4 ether + 4 ether * 3 / 5);
        vm.prank(user);
        multiverse.migrateStake(GENESIS_UID, queryId, OUTCOME_B, OUTCOME_B);
        assertEq(multiverse.repTokenOf(child2).balanceOf(user), 24 ether + 24 ether * 3 / 5);
        // Nothing is left of either stake.
        assertEq(multiverse.getUserStake(GENESIS_UID, queryId, user, OUTCOME_A), 0);
        assertEq(multiverse.getUserStake(GENESIS_UID, queryId, user, OUTCOME_B), 0);
    }

    function test_MigrateStake_ThirdOutcomeWinsInItsOwnChildAtTheCappedReturn() public {
        // user A 1, challenger B 2, bystander C 6, user A 15, challenger B 30 (B at the cap), user A 16
        // (A at the cap, fork): C never reached the cap but holds bystander's 6. Total 70.
        uint256 queryId = _createDefaultQuery();
        address[6] memory reporters = [user, challenger, bystander, user, challenger, user];
        uint256[6] memory outcomes = [OUTCOME_A, OUTCOME_B, OUTCOME_C, OUTCOME_A, OUTCOME_B, OUTCOME_A];
        for (uint256 i = 0; i < reporters.length; i++) {
            vm.prank(reporters[i]);
            multiverse.report(GENESIS_UID, queryId, outcomes[i]);
        }
        assertEq(uint8(_universeState(GENESIS_UID)), uint8(Multiverse.UniverseState.Migration));
        assertEq(multiverse.getUserStake(GENESIS_UID, queryId, bystander, OUTCOME_C), 6 ether);

        // In the A child the C stake is a losing one.
        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_A);
        vm.prank(bystander);
        vm.expectRevert(Multiverse.NotAWinningOutcome.selector);
        multiverse.migrateStake(GENESIS_UID, queryId, OUTCOME_C, OUTCOME_A);

        // Anyone can spawn the C child; there the query resolved to C and both capped sides lost. Every
        // child pays the capped outcomes' return: (70 - 32 - 12.8) over 32, so 6 earns 4.725, not the 64 of
        // A and B.
        vm.prank(bystander);
        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_C);
        uint248 child3 = _childId(GENESIS_UID, OUTCOME_C);
        vm.prank(bystander);
        multiverse.migrateStake(GENESIS_UID, queryId, OUTCOME_C, OUTCOME_C);
        uint256 cappedReturn = 6 ether * (38 ether - FORK_BURN) / 32 ether;
        assertEq(multiverse.repTokenOf(child3).balanceOf(bystander), 6 ether + cappedReturn);
        assertEq(cappedReturn, 4.725 ether);
        // The rest of A and B stays parked: the C child drew only the payout.
        assertEq(_drawnIntoChild(GENESIS_UID, OUTCOME_C), 6 ether + cappedReturn);

        // The capped sides earn the same return on their 32: 32 + 25.2 each, in their own child, which is
        // exactly what the parked balance can pay once the burn is gone.
        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_B);
        vm.prank(challenger);
        multiverse.migrateStake(GENESIS_UID, queryId, OUTCOME_B, OUTCOME_B);
        assertEq(multiverse.repTokenOf(_childId(GENESIS_UID, OUTCOME_B)).balanceOf(challenger), 32 ether + 25.2 ether);
        assertLe(
            _drawnIntoChild(GENESIS_UID, OUTCOME_B),
            zoltar.getMigrationRepBalanceAttoRep(address(multiverse), GENESIS_UID)
        );
    }

    /* ========================================== FORK REPORTER REWARD ========================================= */

    function test_Spawn_PaysTheForkReporterReward() public {
        // The first reports land halfway through the reporting window, so each outcome's first reporter
        // earned half the fee.
        uint256 queryId = _createDefaultQuery();
        vm.warp(vm.getBlockTimestamp() + multiverse.REPORTING_PERIOD() / 2);
        _escalateToFork(GENESIS_UID, queryId, user, challenger);
        uint248 child1 = _childId(GENESIS_UID, OUTCOME_A);
        uint248 child2 = _childId(GENESIS_UID, OUTCOME_B);

        vm.expectEmit(true, true, true, true);
        emit Multiverse.ReporterRewardPaid(user, child1, queryId, DEFAULT_FEE / 2, 0);
        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_A);
        assertEq(multiverse.repTokenOf(child1).balanceOf(user), DEFAULT_FEE / 2);
        assertEq(multiverse.repTokenOf(child1).balanceOf(challenger), 0);

        // The B child pays its own first reporter from its own copy of the pot.
        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_B);
        assertEq(multiverse.repTokenOf(child2).balanceOf(challenger), DEFAULT_FEE / 2);
        assertEq(multiverse.repTokenOf(child2).balanceOf(user), 0);
        // The reward is the fee of the forking query: it is left out of the fee pot the children copy.
        assertEq(_universe(child1).totalQueryFees, 0);
        assertEq(_universe(child2).totalQueryFees, 0);
    }

    function test_Spawn_PaysNothingWithoutAFirstReporter() public {
        // The ladder starts in the same block as the query, so the fee ramp is zero for both sides.
        (uint256 queryId,) = _forkGenesis();
        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_A);
        uint248 child1 = _childId(GENESIS_UID, OUTCOME_A);
        assertEq(multiverse.repTokenOf(child1).balanceOf(user), 0);
        assertEq(multiverse.repTokenOf(child1).totalAssets(), 0);

        // Nobody staked INVALID: that child has no first reporter, the spawn still succeeds.
        multiverse.spawnChildUniverse(GENESIS_UID, INVALID_OUTCOME);
        uint248 childInvalid = _childId(GENESIS_UID, INVALID_OUTCOME);
        assertEq(multiverse.repTokenOf(childInvalid).totalAssets(), 0);
        assertEq(multiverse.getOutcome(childInvalid, queryId), INVALID_OUTCOME);
        assertEq(_drawnIntoChild(GENESIS_UID, INVALID_OUTCOME), 0);
    }

    /* ============================================ RETURN OF STAKES ============================================ */

    // A default ladder user A 1, challenger B 2, resolved: B wins, challenger is owed its 2 plus 80% of user's 1.
    uint256 internal constant RESOLVED_WINNER_PAYOUT = 2 ether + 1 ether * 4 / 5;

    /// @dev The child wREP a payout of `parentShares` turns into: assets at the parent's frozen rate, then
    ///      child shares at the child's rate, which starts at the parent's.
    function _childSharesFor(ILituusRep childRep, uint256 parentShares) internal view returns (uint256) {
        return childRep.convertToShares(genesisRep.convertToAssets(parentShares));
    }

    /// @dev A default query with user on A (1) and challenger on B (2), the appeal window still open.
    function _createTwoStakeQuery() internal returns (uint256 queryId) {
        queryId = _createDefaultQuery();
        _report(user, queryId, OUTCOME_A);
        _report(challenger, queryId, OUTCOME_B);
    }

    /// @dev The same ladder, resolved: B wins and challenger's RESOLVED_WINNER_PAYOUT waits to be claimed.
    function _createResolvedQuery() internal returns (uint256 queryId) {
        queryId = _createTwoStakeQuery();
        _warpPastAppealWindow(queryId);
        vm.prank(bystander);
        multiverse.resolve(GENESIS_UID, queryId);
        assertEq(_resolution(queryId).outcome, OUTCOME_B);
    }

    function test_MigrateStake_PaysAResolvedQuerysWinnerIntoTheChosenChild() public {
        uint256 resolvedQueryId = _createResolvedQuery();
        (, uint248 child1,) = _forkGenesisAndSpawn();
        ILituusRep child1Rep = multiverse.repTokenOf(child1);
        uint128 unmigratedBefore = _universe(GENESIS_UID).unmigratedSupply;

        // The winner picks the child: B won the query, the payout can still go into the A child.
        uint256 payoutAssets = genesisRep.convertToAssets(RESOLVED_WINNER_PAYOUT);
        vm.expectEmit(true, true, true, true);
        emit Multiverse.StakeMigrated(challenger, GENESIS_UID, child1, resolvedQueryId, payoutAssets);
        vm.prank(challenger);
        multiverse.migrateStake(GENESIS_UID, resolvedQueryId, OUTCOME_B, OUTCOME_A);
        assertEq(child1Rep.balanceOf(challenger), _childSharesFor(child1Rep, RESOLVED_WINNER_PAYOUT));
        assertEq(multiverse.getUserStake(GENESIS_UID, resolvedQueryId, challenger, OUTCOME_B), 0);

        // The whole payout votes: it is real value moving once, into one child.
        UniverseView memory genesis = _universe(GENESIS_UID);
        assertEq(genesis.totalMigratedOut, payoutAssets);
        assertEq(_universe(child1).totalMigratedIn, payoutAssets);
        assertEq(genesis.maxMigratedOut, payoutAssets);
        assertEq(genesis.favoriteChild, child1);
        assertEq(_universe(GENESIS_UID).unmigratedSupply, unmigratedBefore - payoutAssets);

        // Claimed once, and the losing side gets nothing in any child.
        vm.prank(challenger);
        vm.expectRevert(Multiverse.NothingToClaim.selector);
        multiverse.migrateStake(GENESIS_UID, resolvedQueryId, OUTCOME_B, OUTCOME_B);
        vm.prank(user);
        vm.expectRevert(Multiverse.NotAWinningOutcome.selector);
        multiverse.migrateStake(GENESIS_UID, resolvedQueryId, OUTCOME_A, OUTCOME_A);
        assertEq(multiverse.getUserStake(GENESIS_UID, resolvedQueryId, user, OUTCOME_A), 1 ether);
    }

    function test_MigrateStake_RefundsAnUnresolvedQuerysStakesIntoTheChosenChildren() public {
        // The ladder is mid-appeal when the genesis forks: nothing is decided, both sides get their stake
        // back, each into the child it picks. Nothing burned before the fork, so the rate is 1 throughout.
        uint256 openQueryId = _createTwoStakeQuery();
        (, uint248 child1, uint248 child2) = _forkGenesisAndSpawn();
        uint128 unmigratedBefore = _universe(GENESIS_UID).unmigratedSupply;

        vm.prank(user);
        multiverse.migrateStake(GENESIS_UID, openQueryId, OUTCOME_A, OUTCOME_B);
        vm.prank(challenger);
        multiverse.migrateStake(GENESIS_UID, openQueryId, OUTCOME_B, OUTCOME_A);
        assertEq(multiverse.repTokenOf(child2).balanceOf(user), 1 ether);
        assertEq(multiverse.repTokenOf(child1).balanceOf(challenger), 2 ether);
        assertEq(multiverse.getUserStake(GENESIS_UID, openQueryId, user, OUTCOME_A), 0);
        assertEq(multiverse.getUserStake(GENESIS_UID, openQueryId, challenger, OUTCOME_B), 0);

        // A refund votes with its amount, in the child it went to.
        UniverseView memory genesis = _universe(GENESIS_UID);
        assertEq(genesis.totalMigratedOut, 3 ether);
        assertEq(_universe(child1).totalMigratedIn, 2 ether);
        assertEq(_universe(child2).totalMigratedIn, 1 ether);
        assertEq(genesis.maxMigratedOut, 2 ether);
        assertEq(genesis.favoriteChild, child1);
        assertEq(_universe(GENESIS_UID).unmigratedSupply, unmigratedBefore - 3 ether);
        // The query's fee is not part of the refund: it was copied to each child at spawn for the restarted game.
        assertEq(_universe(child1).totalQueryFees, DEFAULT_FEE);
    }

    function test_MigrateStake_RefundsALapsedLadderNobodyResolved() public {
        // The appeal window ran out before the fork but resolve() was never called: no outcome, no winner.
        // B would have won; the fork wipes that, both sides come back as they were.
        uint256 lapsedQueryId = _createTwoStakeQuery();
        _warpPastAppealWindow(lapsedQueryId);
        (, uint248 child1, uint248 child2) = _forkGenesisAndSpawn();
        assertEq(_resolution(lapsedQueryId).outcome, 0);

        vm.prank(challenger);
        multiverse.migrateStake(GENESIS_UID, lapsedQueryId, OUTCOME_B, OUTCOME_B);
        vm.prank(user);
        multiverse.migrateStake(GENESIS_UID, lapsedQueryId, OUTCOME_A, OUTCOME_A);
        assertEq(multiverse.repTokenOf(child2).balanceOf(challenger), 2 ether);
        assertEq(multiverse.repTokenOf(child1).balanceOf(user), 1 ether);
    }

    function test_MigrateStake_HasNothingForAStakePaidAtResolution() public {
        // A single-stake query hands its reporter the stake back at resolution, so the record is already
        // settled when the fork comes.
        uint256 queryId = _createDefaultQuery();
        _report(user, queryId, OUTCOME_A);
        _warpPastAppealWindow(queryId);
        vm.prank(bystander);
        multiverse.resolve(GENESIS_UID, queryId);
        assertEq(multiverse.getUserStake(GENESIS_UID, queryId, user, OUTCOME_A), 0);
        _forkGenesisAndSpawn();

        vm.prank(user);
        vm.expectRevert(Multiverse.NothingToClaim.selector);
        multiverse.migrateStake(GENESIS_UID, queryId, OUTCOME_A, OUTCOME_A);
    }

    function test_MigrateStake_RefundsOnlyWhileTheMigrationWindowIsOpen() public {
        uint256 openQueryId = _createTwoStakeQuery();
        _forkGenesisAndSpawn();

        // A refund is a counted vote like every other lane out of the parent, so it closes with the window.
        vm.warp(vm.getBlockTimestamp() + multiverse.MIGRATION_DURATION());
        vm.prank(user);
        vm.expectRevert(Multiverse.MigrationWindowClosed.selector);
        multiverse.migrateStake(GENESIS_UID, openQueryId, OUTCOME_A, OUTCOME_A);

        multiverse.advanceForkState(GENESIS_UID);
        vm.prank(user);
        vm.expectRevert(Multiverse.InvalidUniverseState.selector);
        multiverse.migrateStake(GENESIS_UID, openQueryId, OUTCOME_A, OUTCOME_A);
        // The stake stays on the record of a universe that is closed for good.
        assertEq(multiverse.getUserStake(GENESIS_UID, openQueryId, user, OUTCOME_A), 1 ether);
    }

    function test_MigrateStake_SettlesEachRecordWhereTheStakeWasPlaced() public {
        // user stakes A on a query in the genesis. The genesis forks and the stake is refunded into child1.
        // The query restarts in child1, where user stakes A again; child1 forks and that stake is refunded
        // from child1's record into the grandchild. Each record settles its own stakes, once.
        uint256 queryId = _createDefaultQuery();
        _report(user, queryId, OUTCOME_A);
        (, uint248 child1,) = _forkGenesisWithTwoChildren();
        ILituusRep child1Rep = multiverse.repTokenOf(child1);

        vm.prank(user);
        multiverse.migrateStake(GENESIS_UID, queryId, OUTCOME_A, OUTCOME_A);
        assertEq(child1Rep.balanceOf(user), 128 ether + 1 ether);
        assertEq(multiverse.getUserStake(GENESIS_UID, queryId, user, OUTCOME_A), 0);

        vm.startPrank(user);
        child1Rep.approve(address(multiverse), type(uint256).max);
        multiverse.report(child1, queryId, OUTCOME_A);
        uint256 nestedQueryId = multiverse.queryCount();
        multiverse.createQuery(child1, DEFAULT_QUESTION, DEFAULT_NUMBER_OF_OUTCOMES);
        vm.stopPrank();
        uint256 child1Stake = multiverse.getUserStake(child1, queryId, user, OUTCOME_A);
        assertGt(child1Stake, 0);
        _escalateToFork(child1, nestedQueryId, user, user);
        multiverse.spawnChildUniverse(child1, OUTCOME_B);
        uint248 grandchild = _childId(child1, OUTCOME_B);

        // The child1 stake comes back from child1's record, into the grandchild of user's choice; child1
        // never burned anything, so the grandchild's rate is 1 and the refund is exact.
        vm.prank(user);
        multiverse.migrateStake(child1, queryId, OUTCOME_A, OUTCOME_B);
        assertEq(multiverse.repTokenOf(grandchild).balanceOf(user), child1Stake);
        assertEq(multiverse.getUserStake(child1, queryId, user, OUTCOME_A), 0);

        // The genesis record was settled long ago.
        vm.prank(user);
        vm.expectRevert(Multiverse.NothingToClaim.selector);
        multiverse.migrateStake(GENESIS_UID, queryId, OUTCOME_A, OUTCOME_A);
    }

    function test_MigrateStakes_SettlesSeveralQueriesIntoOneChildInOneTransfer() public {
        // challenger holds B on all three: the resolved query (owed 2.8), an open one and the forking one (the
        // cap). The resolution moved the rate off 1, so the later stakes sit on a slightly different grid and
        // are read off the records. Everything goes into the B child in one call.
        uint256 resolvedQueryId = _createResolvedQuery();
        uint256 openQueryId = _createTwoStakeQuery();
        (uint256 forkQueryId,, uint248 child2) = _forkGenesisAndSpawn();
        ILituusRep child2Rep = multiverse.repTokenOf(child2);
        ResolutionView memory fork = _resolution(forkQueryId);
        uint256 openStake = multiverse.getUserStake(GENESIS_UID, openQueryId, challenger, OUTCOME_B);
        uint128 unmigratedBefore = _universe(GENESIS_UID).unmigratedSupply;

        uint256[] memory queryIds = new uint256[](3);
        uint256[] memory outcomes = new uint256[](3);
        queryIds[0] = forkQueryId;
        queryIds[1] = resolvedQueryId;
        queryIds[2] = openQueryId;
        outcomes[0] = OUTCOME_B;
        outcomes[1] = OUTCOME_B;
        outcomes[2] = OUTCOME_B;

        // Each stake pays as it would alone: the capped return, the claim() payout, the refund. The vote is the
        // forking query's principal plus the other two payouts in full.
        uint256 forkAssets = genesisRep.convertToAssets(fork.cap + (fork.totalStaked - fork.cap - fork.forkBurn));
        uint256 resolvedAssets = genesisRep.convertToAssets(RESOLVED_WINNER_PAYOUT);
        uint256 refundAssets = genesisRep.convertToAssets(openStake);
        uint256 vote = genesisRep.convertToAssets(fork.cap) + resolvedAssets + refundAssets;

        vm.expectEmit(true, true, true, true);
        emit Multiverse.StakeMigrated(challenger, GENESIS_UID, child2, forkQueryId, forkAssets);
        vm.expectEmit(true, true, true, true);
        emit Multiverse.StakeMigrated(challenger, GENESIS_UID, child2, resolvedQueryId, resolvedAssets);
        vm.expectEmit(true, true, true, true);
        emit Multiverse.StakeMigrated(challenger, GENESIS_UID, child2, openQueryId, refundAssets);
        vm.prank(challenger);
        multiverse.migrateStakes(GENESIS_UID, queryIds, outcomes, OUTCOME_B);

        // One transfer of the total, converted once.
        assertEq(child2Rep.balanceOf(challenger), child2Rep.convertToShares(forkAssets + resolvedAssets + refundAssets));
        assertEq(multiverse.getUserStake(GENESIS_UID, forkQueryId, challenger, OUTCOME_B), 0);
        assertEq(multiverse.getUserStake(GENESIS_UID, resolvedQueryId, challenger, OUTCOME_B), 0);
        assertEq(multiverse.getUserStake(GENESIS_UID, openQueryId, challenger, OUTCOME_B), 0);

        UniverseView memory genesis = _universe(GENESIS_UID);
        assertEq(genesis.totalMigratedOut, vote);
        assertEq(_universe(child2).totalMigratedIn, vote);
        assertEq(genesis.maxMigratedOut, vote);
        assertEq(genesis.favoriteChild, child2);
        assertEq(_universe(GENESIS_UID).unmigratedSupply, unmigratedBefore - vote);
        assertLe(
            _drawnIntoChild(GENESIS_UID, OUTCOME_B),
            zoltar.getMigrationRepBalanceAttoRep(address(multiverse), GENESIS_UID)
        );
    }

    function test_MigrateStake_PaysAnInvalidStakeOnTheForkingQueryInTheInvalidChild() public {
        // The default ladder with INVALID in place of B: user A 1, challenger INVALID 2, ... challenger INVALID
        // 24 (INVALID at the cap), user A 16 (A at the cap, fork). Each side holds 32.
        uint256 queryId = _createDefaultQuery();
        for (uint256 i = 0; _universeState(GENESIS_UID) != Multiverse.UniverseState.Migration; i++) {
            vm.prank(i % 2 == 0 ? user : challenger);
            multiverse.report(GENESIS_UID, queryId, i % 2 == 0 ? OUTCOME_A : INVALID_OUTCOME);
        }
        assertEq(multiverse.getUserStake(GENESIS_UID, queryId, challenger, INVALID_OUTCOME), 32 ether);
        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_A);
        multiverse.spawnChildUniverse(GENESIS_UID, INVALID_OUTCOME);
        uint248 childInvalid = _childId(GENESIS_UID, INVALID_OUTCOME);

        // The INVALID stake loses in the A child and wins in its own, keyed by the sentinel as spawned.
        vm.prank(challenger);
        vm.expectRevert(Multiverse.NotAWinningOutcome.selector);
        multiverse.migrateStake(GENESIS_UID, queryId, INVALID_OUTCOME, OUTCOME_A);
        vm.expectEmit(true, true, true, true);
        emit Multiverse.StakeMigrated(challenger, GENESIS_UID, childInvalid, queryId, WINNER_PAYOUT);
        vm.prank(challenger);
        multiverse.migrateStake(GENESIS_UID, queryId, INVALID_OUTCOME, INVALID_OUTCOME);
        assertEq(multiverse.repTokenOf(childInvalid).balanceOf(challenger), WINNER_PAYOUT);
        assertEq(multiverse.getOutcome(childInvalid, queryId), INVALID_OUTCOME);
        assertEq(multiverse.getUserStake(GENESIS_UID, queryId, challenger, INVALID_OUTCOME), 0);

        // The principal votes for the INVALID child, like any other outcome's.
        assertEq(_universe(childInvalid).totalMigratedIn, 32 ether);

        // The A side is paid the same return in its own child.
        vm.prank(user);
        multiverse.migrateStake(GENESIS_UID, queryId, OUTCOME_A, OUTCOME_A);
        assertEq(multiverse.repTokenOf(_childId(GENESIS_UID, OUTCOME_A)).balanceOf(user), WINNER_PAYOUT);
    }

    function test_MigrateStake_EveryLaneIntoOneChildFitsTheParkedBalance() public {
        // The worst case for one child's draw: every lane paid from the parked balance goes into the A child.
        // challenger is owed 2.8 on the resolved query, the open ladder holds user A 1 and challenger B 2, and
        // the forking query's first reports land halfway through its reporting window, so the A child pays its
        // first reporter half the fee. The resolution moved the rate off 1, so amounts are read off the records.
        uint256 resolvedQueryId = _createResolvedQuery();
        uint256 openQueryId = _createTwoStakeQuery();
        uint256 forkQueryId = _createDefaultQuery();
        (,, uint256 forkFee,,) = multiverse.queries(forkQueryId);
        vm.warp(vm.getBlockTimestamp() + multiverse.REPORTING_PERIOD() / 2);
        _escalateToFork(GENESIS_UID, forkQueryId, user, challenger);
        assertTrue(genesisRep.rate() != 1 ether);

        // The spawn draws the open query's fee copy and the fork reporter reward.
        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_A);
        assertGt(_drawnIntoChild(GENESIS_UID, OUTCOME_A), 0);

        vm.prank(user);
        multiverse.migrateStake(GENESIS_UID, forkQueryId, OUTCOME_A, OUTCOME_A);
        vm.prank(user);
        multiverse.migrateStake(GENESIS_UID, openQueryId, OUTCOME_A, OUTCOME_A);
        vm.prank(challenger);
        multiverse.migrateStake(GENESIS_UID, resolvedQueryId, OUTCOME_B, OUTCOME_A);
        vm.prank(challenger);
        multiverse.migrateStake(GENESIS_UID, openQueryId, OUTCOME_B, OUTCOME_A);

        // Everything is out but the half of the forking query's fee the reporter ramp did not pay, which
        // stays parked for good, and the rounding of the per-stake conversions.
        uint256 parked = zoltar.getMigrationRepBalanceAttoRep(address(multiverse), GENESIS_UID);
        uint256 left = parked - _drawnIntoChild(GENESIS_UID, OUTCOME_A);
        assertGe(left, genesisRep.convertToAssets(forkFee - forkFee / 2));
        assertApproxEqAbs(left, genesisRep.convertToAssets(forkFee - forkFee / 2), 10);

        // A plain wREP migration brings its own REP into the parked balance and draws exactly that: it never
        // eats into what the stake lanes can draw.
        uint256 bystanderShares = genesisRep.balanceOf(bystander);
        vm.prank(bystander);
        multiverse.migrate(GENESIS_UID, OUTCOME_A, bystanderShares);
        assertEq(
            zoltar.getMigrationRepBalanceAttoRep(address(multiverse), GENESIS_UID)
                - _drawnIntoChild(GENESIS_UID, OUTCOME_A),
            left
        );
    }

    function test_MigrateStakes_MatchesSingleClaimsAtARateAboveOne() public {
        // challenger holds B on the resolved query, the open one and the forking one, at a rate above 1.
        uint256 resolvedQueryId = _createResolvedQuery();
        uint256 openQueryId = _createTwoStakeQuery();
        (uint256 forkQueryId,, uint248 child2) = _forkGenesisAndSpawn();
        assertGt(genesisRep.rate(), 1 ether);
        ILituusRep child2Rep = multiverse.repTokenOf(child2);

        uint256[] memory queryIds = new uint256[](3);
        uint256[] memory outcomes = new uint256[](3);
        queryIds[0] = forkQueryId;
        queryIds[1] = resolvedQueryId;
        queryIds[2] = openQueryId;
        outcomes[0] = OUTCOME_B;
        outcomes[1] = OUTCOME_B;
        outcomes[2] = OUTCOME_B;

        uint256 snapshot = vm.snapshotState();
        vm.startPrank(challenger);
        for (uint256 i = 0; i < queryIds.length; i++) {
            multiverse.migrateStake(GENESIS_UID, queryIds[i], outcomes[i], OUTCOME_B);
        }
        vm.stopPrank();
        uint256 singlesShares = child2Rep.balanceOf(challenger);
        uint128 singlesOut = _universe(GENESIS_UID).totalMigratedOut;
        uint128 singlesUnmigrated = _universe(GENESIS_UID).unmigratedSupply;
        uint256 singlesDrawn = _drawnIntoChild(GENESIS_UID, OUTCOME_B);

        vm.revertToState(snapshot);
        vm.prank(challenger);
        multiverse.migrateStakes(GENESIS_UID, queryIds, outcomes, OUTCOME_B);

        // Each stake converts to assets on its own either way: the same votes and the same draw.
        assertEq(_universe(GENESIS_UID).totalMigratedOut, singlesOut);
        assertEq(_universe(GENESIS_UID).unmigratedSupply, singlesUnmigrated);
        assertEq(_drawnIntoChild(GENESIS_UID, OUTCOME_B), singlesDrawn);
        // The batch converts the total to child shares once, so it keeps at most a wei per extra stake that
        // the single claims round away.
        uint256 batchShares = child2Rep.balanceOf(challenger);
        assertGe(batchShares, singlesShares);
        assertLe(batchShares, singlesShares + queryIds.length - 1);
    }

    function test_MigrateStake_AOneWeiStakeSettlesOnlyInABatch() public {
        // Pins a known edge: at a rate above 1 a stake of one wei pays out less than one child share, so the
        // child vault's wrap rejects the claim and the stake stays in place. Nothing guards this: skipping the
        // draw would settle the stake for nothing. A batch wraps its payouts as one sum, so there the stake
        // settles next to any other one.
        _moveGenesisRateAboveOne();
        // The first stake follows the fee: a fee of one wei makes a stake of one wei.
        uint256 dustQueryId = _createQueryWithFee(1);
        _report(bystander, dustQueryId, OUTCOME_A);
        assertEq(multiverse.getUserStake(GENESIS_UID, dustQueryId, bystander, OUTCOME_A), 1);
        uint256 openQueryId = _createDefaultQuery();
        _report(bystander, openQueryId, OUTCOME_A);
        uint256 openStake = multiverse.getUserStake(GENESIS_UID, openQueryId, bystander, OUTCOME_A);
        (, uint248 child1,) = _forkGenesisAndSpawn();
        ILituusRep child1Rep = multiverse.repTokenOf(child1);

        vm.prank(bystander);
        vm.expectRevert(LituusRep.ZeroShares.selector);
        multiverse.migrateStake(GENESIS_UID, dustQueryId, OUTCOME_A, OUTCOME_A);

        // Alone in a batch it fails the same way.
        uint256[] memory queryIds = new uint256[](1);
        uint256[] memory outcomes = new uint256[](1);
        queryIds[0] = dustQueryId;
        outcomes[0] = OUTCOME_A;
        vm.prank(bystander);
        vm.expectRevert(LituusRep.ZeroShares.selector);
        multiverse.migrateStakes(GENESIS_UID, queryIds, outcomes, OUTCOME_A);
        assertEq(multiverse.getUserStake(GENESIS_UID, dustQueryId, bystander, OUTCOME_A), 1);

        queryIds = new uint256[](2);
        outcomes = new uint256[](2);
        queryIds[0] = dustQueryId;
        queryIds[1] = openQueryId;
        outcomes[0] = OUTCOME_A;
        outcomes[1] = OUTCOME_A;
        vm.prank(bystander);
        multiverse.migrateStakes(GENESIS_UID, queryIds, outcomes, OUTCOME_A);
        assertEq(multiverse.getUserStake(GENESIS_UID, dustQueryId, bystander, OUTCOME_A), 0);
        assertEq(multiverse.getUserStake(GENESIS_UID, openQueryId, bystander, OUTCOME_A), 0);
        assertEq(
            child1Rep.balanceOf(bystander),
            child1Rep.convertToShares(genesisRep.convertToAssets(1) + genesisRep.convertToAssets(openStake))
        );
    }

    /// @dev Moves the genesis rate up in small steps until the per-outcome cap sits exactly one wei above the
    ///      32 steps a default ladder climbs in. Above a rate of 1 the cap is half the fork bond converted to
    ///      shares and rounded up, so it rarely lands on the ladder's steps; here it is steered a wei off them. A
    ///      step of 0.001 REP burned moves the rate by a unit or none, and each unit moves the cap by about 31
    ///      wei.
    function _moveRateUntilTheCapIsAWeiAboveTheLadder() internal returns (uint256 cap) {
        for (uint256 i = 0; i < 512; ++i) {
            uint256 snapshot = vm.snapshotState();
            _burnShares(genesisRep, user, 50 ether + i * 0.001 ether);
            cap = _capWrep();
            if (cap % 32 == 1) return cap;
            vm.revertToState(snapshot);
        }
        revert("fixture: no burn puts the cap a wei above the ladder");
    }

    /// @dev Reports `outcome` on a genesis query, checking the stake the ladder asks for.
    function _reportExpectingStake(address reporter, uint256 queryId, uint256 outcome, uint256 stake) internal {
        assertEq(multiverse.getNextRequiredStake(GENESIS_UID, queryId, outcome), stake);
        vm.prank(reporter);
        multiverse.report(GENESIS_UID, queryId, outcome);
    }

    function test_MigrateStake_AOneWeiTriggerStakeCannotBeClaimedAlone() public {
        // Pins a known edge, reached without any dust fee. The stake that fills an outcome to the cap is whatever
        // the outcome lacks. With the cap a wei above the ladder's steps, B climbs to a wei under the cap, A is
        // filled to the cap, and the wei B lacks triggers the fork. Placed by an account with no other stake on
        // B, that wei is a stake of its own, and its payout makes no child share: the claim reverts and the
        // stake stays in place.
        uint256 cap = _moveRateUntilTheCapIsAWeiAboveTheLadder();
        uint256 step = cap / 32;
        assertEq(cap, 32 * step + 1);
        uint256 queryId = _createDefaultQuery();

        _reportExpectingStake(user, queryId, OUTCOME_A, step);
        _reportExpectingStake(challenger, queryId, OUTCOME_B, 2 * step);
        _reportExpectingStake(user, queryId, OUTCOME_A, 3 * step);
        _reportExpectingStake(challenger, queryId, OUTCOME_B, 6 * step);
        _reportExpectingStake(user, queryId, OUTCOME_A, 12 * step);
        _reportExpectingStake(challenger, queryId, OUTCOME_B, 24 * step);
        _reportExpectingStake(user, queryId, OUTCOME_A, 16 * step + 1);
        assertEq(uint8(_universeState(GENESIS_UID)), uint8(Multiverse.UniverseState.Active));
        _reportExpectingStake(bystander, queryId, OUTCOME_B, 1);
        assertEq(uint8(_universeState(GENESIS_UID)), uint8(Multiverse.UniverseState.Migration));

        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_B);
        vm.prank(bystander);
        vm.expectRevert(LituusRep.ZeroShares.selector);
        multiverse.migrateStake(GENESIS_UID, queryId, OUTCOME_B, OUTCOME_B);
        assertEq(multiverse.getUserStake(GENESIS_UID, queryId, bystander, OUTCOME_B), 1);

        // The rest of B's side is claimed as usual.
        vm.prank(challenger);
        multiverse.migrateStake(GENESIS_UID, queryId, OUTCOME_B, OUTCOME_B);
        assertEq(multiverse.getUserStake(GENESIS_UID, queryId, challenger, OUTCOME_B), 0);
    }

    function test_MigrateStakes_Reverts() public {
        uint256 openQueryId = _createTwoStakeQuery();
        (uint256 forkQueryId,,) = _forkGenesisAndSpawn();

        uint256[] memory none = new uint256[](0);
        vm.prank(user);
        vm.expectRevert(Multiverse.InvalidClaimBatch.selector);
        multiverse.migrateStakes(GENESIS_UID, none, none, OUTCOME_A);

        uint256[] memory queryIds = new uint256[](2);
        queryIds[0] = openQueryId;
        queryIds[1] = forkQueryId;
        uint256[] memory oneOutcome = new uint256[](1);
        oneOutcome[0] = OUTCOME_A;
        vm.prank(user);
        vm.expectRevert(Multiverse.InvalidClaimBatch.selector);
        multiverse.migrateStakes(GENESIS_UID, queryIds, oneOutcome, OUTCOME_A);

        // The forking query only goes into its own outcome's child: one bad entry fails the whole batch.
        uint256[] memory outcomes = new uint256[](2);
        outcomes[0] = OUTCOME_A;
        outcomes[1] = OUTCOME_A;
        vm.prank(user);
        vm.expectRevert(Multiverse.NotAWinningOutcome.selector);
        multiverse.migrateStakes(GENESIS_UID, queryIds, outcomes, OUTCOME_B);
        assertEq(multiverse.getUserStake(GENESIS_UID, openQueryId, user, OUTCOME_A), 1 ether);
        assertEq(multiverse.getUserStake(GENESIS_UID, forkQueryId, user, OUTCOME_A), 32 ether);

        // A repeated entry finds the stake zeroed, and the revert leaves the first one in place too.
        queryIds[1] = openQueryId;
        vm.prank(user);
        vm.expectRevert(Multiverse.NothingToClaim.selector);
        multiverse.migrateStakes(GENESIS_UID, queryIds, outcomes, OUTCOME_A);
        assertEq(multiverse.getUserStake(GENESIS_UID, openQueryId, user, OUTCOME_A), 1 ether);
    }

    /* ============================================== LATE SPAWN ============================================== */

    function test_Spawn_AfterTheForkResolves() public {
        // The genesis fork settles with child2 as the winner; a third child spawns only afterwards.
        (uint256 forkQueryId,, uint248 child2) = _forkGenesisWithTwoChildren();
        vm.warp(vm.getBlockTimestamp() + multiverse.MIGRATION_DURATION());
        multiverse.advanceForkState(GENESIS_UID);
        assertEq(uint8(_universeState(GENESIS_UID)), uint8(Multiverse.UniverseState.PostFork));

        uint248 child3 = _childId(GENESIS_UID, OUTCOME_C);
        vm.expectEmit(true, true, true, true, address(multiverse));
        emit Multiverse.QueryResolved(bystander, child3, forkQueryId, OUTCOME_C);
        vm.expectEmit(true, true, true, true, address(multiverse));
        emit Multiverse.ChildUniverseSpawned(GENESIS_UID, child3, OUTCOME_C);
        vm.prank(bystander);
        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_C);

        // A full universe on the fork tree: Active, parented to the genesis, answering the forking query its
        // own way, at the parent's rate with unwrap open.
        UniverseView memory late = _universe(child3);
        ILituusRep child3Rep = late.repToken;
        assertEq(uint8(late.universeState), uint8(Multiverse.UniverseState.Active));
        assertEq(late.parent, GENESIS_UID);
        assertEq(late.forkTime, 0);
        assertEq(child3Rep.rate(), genesisRep.rate());
        assertFalse(child3Rep.unwrapPaused());
        assertEq(multiverse.getOutcome(child3, forkQueryId), OUTCOME_C);

        // The settled fork is untouched: the winner and the canonical timeline stay where they were, and the
        // late child is neither.
        assertFalse(late.isCanonical);
        assertEq(_universe(GENESIS_UID).favoriteChild, child2);
        assertEq(multiverse.canonicalHeir(), child2);
        assertEq(multiverse.getOutcome(GENESIS_UID, forkQueryId), OUTCOME_B);

        // No counted migration reaches it: the parent is no longer migrating at all.
        vm.prank(user);
        vm.expectRevert(Multiverse.InvalidUniverseState.selector);
        multiverse.migrate(GENESIS_UID, OUTCOME_C, 1 ether);
        vm.prank(user);
        vm.expectRevert(Multiverse.InvalidUniverseState.selector);
        multiverse.migrateStake(GENESIS_UID, forkQueryId, OUTCOME_C, OUTCOME_C);

        // Its electorate enters from the Zoltar level: child REP wraps in and the universe runs queries. None
        // of it is a vote.
        _wrapFromZoltar(child3, bystander, 10 ether);
        assertEq(child3Rep.balanceOf(bystander), 10 ether);
        uint256 queryId = multiverse.queryCount();
        vm.prank(bystander);
        multiverse.createQuery(child3, DEFAULT_QUESTION, DEFAULT_NUMBER_OF_OUTCOMES);
        assertEq(multiverse.queryCount(), queryId + 1);
        assertLt(child3Rep.balanceOf(bystander), 10 ether);
        assertEq(_universe(child3).totalMigratedIn, 0);
    }

    function test_Spawn_InTheExtendedWindowStillTakesVotes() public {
        // Genesis forks; user migrates into child1, which forks on its own query in the same block. Both 30-day
        // clocks lapse together, but child1's window stays open until the genesis fork resolves.
        (, uint248 child1,) = _forkGenesisWithTwoChildren();
        ILituusRep child1Rep = multiverse.repTokenOf(child1);
        vm.prank(user);
        child1Rep.approve(address(multiverse), type(uint256).max);
        uint256 nestedQueryId = multiverse.queryCount();
        vm.prank(user);
        multiverse.createQuery(child1, DEFAULT_QUESTION, DEFAULT_NUMBER_OF_OUTCOMES);
        _escalateToFork(child1, nestedQueryId, user, user);
        multiverse.spawnChildUniverse(child1, OUTCOME_A);

        // Past child1's clock, with the genesis still migrating: a sibling spawns late and the vote it takes makes
        // it the running leader.
        vm.warp(vm.getBlockTimestamp() + multiverse.MIGRATION_DURATION() + 1);
        vm.prank(bystander);
        multiverse.spawnChildUniverse(child1, OUTCOME_B);
        uint248 grandchildB = _childId(child1, OUTCOME_B);
        vm.prank(user);
        multiverse.migrate(child1, OUTCOME_B, 40 ether);
        assertEq(_universe(child1).favoriteChild, grandchildB);
        assertEq(_universe(child1).maxMigratedOut, 40 ether);

        // Resolving the genesis fork closes child1's window: no more votes, and child1's fork settles on the
        // late-spawned leader.
        multiverse.advanceForkState(GENESIS_UID);
        vm.prank(user);
        vm.expectRevert(Multiverse.MigrationWindowClosed.selector);
        multiverse.migrate(child1, OUTCOME_B, 1 ether);
        multiverse.advanceForkState(child1);
        assertEq(_universe(child1).favoriteChild, grandchildB);
        assertEq(multiverse.getOutcome(child1, nestedQueryId), OUTCOME_B);
    }

    function test_Spawn_LateChildForksOnItsOwn() public {
        (,, uint248 child2) = _forkGenesisWithTwoChildren();
        vm.warp(vm.getBlockTimestamp() + multiverse.MIGRATION_DURATION());
        multiverse.advanceForkState(GENESIS_UID);
        assertEq(uint8(_universeState(GENESIS_UID)), uint8(Multiverse.UniverseState.PostFork));
        vm.prank(bystander);
        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_C);
        uint248 child3 = _childId(GENESIS_UID, OUTCOME_C);
        ILituusRep child3Rep = multiverse.repTokenOf(child3);

        // Its electorate enters from the Zoltar level, and a query escalates to the fork: the bond is two caps
        // of the child's Zoltar supply, which the ladder holds.
        _wrapFromZoltar(child3, user, 200 ether);
        uint256 nestedQueryId = multiverse.queryCount();
        vm.prank(user);
        multiverse.createQuery(child3, DEFAULT_QUESTION, DEFAULT_NUMBER_OF_OUTCOMES);
        _escalateToFork(child3, nestedQueryId, user, user);
        assertEq(uint8(_universeState(child3)), uint8(Multiverse.UniverseState.Migration));
        assertTrue(child3Rep.unwrapPaused());

        // A plain nested fork from here: spawn, vote, and resolve by clock alone, since the parent is PostFork
        // and nothing extends the window.
        vm.prank(bystander);
        multiverse.spawnChildUniverse(child3, OUTCOME_A);
        uint248 grandchild = _childId(child3, OUTCOME_A);
        vm.prank(user);
        multiverse.migrate(child3, OUTCOME_A, 50 ether);
        vm.expectRevert(Multiverse.MigrationWindowNotClosed.selector);
        multiverse.advanceForkState(child3);
        vm.warp(vm.getBlockTimestamp() + multiverse.MIGRATION_DURATION());
        multiverse.advanceForkState(child3);
        assertEq(uint8(_universeState(child3)), uint8(Multiverse.UniverseState.PostFork));
        assertEq(_universe(child3).favoriteChild, grandchild);
        assertEq(multiverse.getOutcome(child3, nestedQueryId), OUTCOME_A);

        // A non-canonical line: the canonical timeline never moved.
        assertFalse(_universe(grandchild).isCanonical);
        assertEq(multiverse.canonicalHeir(), child2);
    }

    function test_Spawn_LateChildReceivesTheFeePotAndReporterReward() public {
        // An open query's fee is in the pot; the forking query's first reports land halfway through its reporting
        // window, so each outcome's first reporter earned half its fee.
        uint256 openQueryId = _createDefaultQuery();
        uint256 forkQueryId = _createDefaultQuery();
        (,, uint256 forkFee,,) = multiverse.queries(forkQueryId);
        vm.warp(vm.getBlockTimestamp() + multiverse.REPORTING_PERIOD() / 2);
        _escalateToFork(GENESIS_UID, forkQueryId, user, challenger);
        // The frozen aggregate holds both fees; each child copies it less the forking query's fee.
        assertEq(_universe(GENESIS_UID).totalQueryFees, DEFAULT_FEE + forkFee);
        uint256 feePot = DEFAULT_FEE;

        // Child A on time, child B only after the fork resolved.
        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_A);
        uint256 drawnIntoA = _drawnIntoChild(GENESIS_UID, OUTCOME_A);
        vm.warp(vm.getBlockTimestamp() + multiverse.MIGRATION_DURATION());
        multiverse.advanceForkState(GENESIS_UID);
        uint248 child2 = _childId(GENESIS_UID, OUTCOME_B);
        vm.expectEmit(true, true, true, true, address(multiverse));
        emit Multiverse.ReporterRewardPaid(challenger, child2, forkQueryId, forkFee / 2, 0);
        multiverse.spawnChildUniverse(GENESIS_UID, OUTCOME_B);

        // The late child is funded exactly like an on-time one — the fee pot copy and its first reporter's
        // reward — from the parked balance, whose per-child escrow leaves the sibling's draw untouched.
        ILituusRep child2Rep = multiverse.repTokenOf(child2);
        assertEq(_universe(child2).totalQueryFees, feePot);
        assertEq(child2Rep.balanceOf(challenger), forkFee / 2);
        assertEq(child2Rep.totalAssets(), feePot + forkFee / 2);
        assertEq(_drawnIntoChild(GENESIS_UID, OUTCOME_B), feePot + forkFee / 2);
        assertEq(_drawnIntoChild(GENESIS_UID, OUTCOME_A), drawnIntoA);
        assertLe(
            _drawnIntoChild(GENESIS_UID, OUTCOME_B),
            zoltar.getMigrationRepBalanceAttoRep(address(multiverse), GENESIS_UID)
        );

        // The inherited query arrived expired (its window restarted at the fork, 30 days ago): it resolves
        // INVALID and the fee copy pays the resolver in full.
        vm.prank(bystander);
        multiverse.resolve(child2, openQueryId);
        assertEq(multiverse.getOutcome(child2, openQueryId), INVALID_OUTCOME);
        assertEq(child2Rep.balanceOf(bystander), feePot);
        assertEq(_universe(child2).totalQueryFees, 0);
    }
}
