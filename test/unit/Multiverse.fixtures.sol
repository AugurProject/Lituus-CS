// SPDX-License-Identifier: MIT
pragma solidity ^0.8.35;

import { Test } from "forge-std/Test.sol";

import { Multiverse } from "src/Multiverse.sol";
import { TokenDeployer } from "src/TokenDeployer.sol";
import { IPermit2 } from "src/interfaces/IPermit2.sol";
import { Permit2Deployer } from "../utils/Permit2Deployer.sol";
import { UniverseReader, UniverseView } from "../utils/UniverseReader.sol";
import { ILituusRep } from "src/interfaces/ILituusRep.sol";
import { IExternalGenesisReputationToken } from "zoltar/IExternalGenesisReputationToken.sol";
import { ZoltarQuestionData } from "zoltar/ZoltarQuestionData.sol";
import { IQueryFeeController } from "src/interfaces/IQueryFeeController.sol";
import { IQueryTokenizer } from "src/interfaces/IQueryTokenizer.sol";
import { MockERC20 } from "src/mock/MockERC20.sol";
import { MockGenesisRepToken } from "src/mock/MockGenesisRepToken.sol";
import { MockZoltar } from "src/mock/MockZoltar.sol";
import { MockZoltarQuestionData } from "src/mock/MockZoltarQuestionData.sol";
import { MockQueryFeeController } from "src/mock/MockQueryFeeController.sol";
import { QueryFeeControllerHarness } from "./QueryFeeController.harness.sol";

/// @notice Protocol deployment fixture: mocks + Multiverse wired at START_TIME, no actor funding.
/// @dev The bottom fixture layer. It deploys the protocol and nothing else — actor balances are the
///      responsibility of the layers (or suites) above, so a suite's economics can never drift
///      because an unrelated suite changed the shared funding. The one economic input it needs is
///      the genesis REP supply (`_genesisSupply`), minted to this contract as a pool BEFORE the
///      Zoltar mock is deployed: like real Zoltar, the mock snapshots the genesis supply once at
///      construction, and genesis REP is never minted afterwards — actors are funded from the pool.
///      Suites that exercise the fee math return `_deployProductionFeeController()` from
///      `_deployFeeController` instead of rewriting the deployment.
abstract contract MultiverseDeployFixture is Test {
    // Nonzero on purpose: Lituus universe ids mirror Zoltar universe ids, and a nonzero genesis
    // catches any code path that wrongly assumes the genesis universe lives at id 0.
    uint248 internal constant GENESIS_UID = 42;
    uint128 internal constant DEFAULT_FEE = 1 ether;
    // The fee at the down-curve floor for the 1 REP default base: an empty previous window over any nonzero
    // sixty -> recent 0, ratio 0, shortage 1e18, (1e18)^6 re-floored stays 1e18 -> modifier = 1e36 / (1e18 +
    // 100e18) = 1e18 / 101 floored. The modifier is SCALE-scaled, so at a 1e18 base the fee in wei equals it,
    // and at a k REP base it is k times it.
    // Equals DEFAULT_FEE * QueryFeeMirror.floorModifier(multiverse) / SCALE,
    // pinned as a literal so the floor can be asserted without the mirror.
    uint256 internal constant FLOOR_FEE = 9_900_990_099_009_900;
    uint128 internal constant USER_REP_BALANCE = 400 ether;
    uint8 internal constant DEFAULT_NUMBER_OF_OUTCOMES = 3;
    // Readable outcomes for escalation ping-pong (all valid for the default query).
    uint256 internal constant OUTCOME_A = 1;
    uint256 internal constant OUTCOME_B = 2;
    uint256 internal constant OUTCOME_C = 3;
    string internal constant DEFAULT_QUESTION = "John Doe's pet?[CAT,DOG,SHARK]";
    // Fixed timestamp so queryCreateTime / forkTime assertions are deterministic.
    uint256 internal constant START_TIME = 1_000_000;
    // The Multiverse's time periods (constructor immutables): the fork-migration window, the
    // first-report window (also the fee-ramp and the profit-bucket width), and the appeal window.
    uint256 internal constant MIGRATION_DURATION = 30 days;
    uint256 internal constant REPORTING_PERIOD = 3 days;
    uint256 internal constant APPEAL_PERIOD = 1 days;

    MockERC20 internal underlying;
    MockZoltarQuestionData internal zoltarQuestionData;
    // The native Zoltar questions created so far, which numbers their titles (see _createZoltarQuestion).
    uint256 internal nativeZoltarQuestionCount;
    MockZoltar internal zoltar;
    // Set by the default _deployFeeController; suites overriding the hook leave it unset.
    MockQueryFeeController internal feeCtl;
    // Deploys the wREP vaults for the Multiverse (and the tokenizer's query tokens). Bound to the Multiverse's
    // address before the Multiverse exists, so it is created right before the Multiverse, by _newTokenDeployer.
    TokenDeployer internal tokenDeployer;
    // The production fee controller, through its test harness; set by _deployProductionFeeController, unset
    // for the suites on the mock.
    QueryFeeControllerHarness internal controller;
    // The real Permit2, deployed from its creation code.
    IPermit2 internal permit2;
    Multiverse internal multiverse;
    // Where the Multiverse is about to land, computed before the contracts that take its address are deployed
    // (the production fee controller and the tokenizer); the deploy asserts it.
    address internal predictedMultiverse;
    ILituusRep internal genesisRep;

    address internal user = makeAddr("user");
    address internal bystander = makeAddr("bystander");
    address internal challenger = makeAddr("challenger");
    // Stub address for the query tokenizer: the Multiverse requires it nonzero, but these suites do
    // not test the tokenizer. The only call it ever gets is donateRep, in a fork that caps its tips
    // (answered in setUp).
    IQueryTokenizer internal queryTokenizerStub = IQueryTokenizer(makeAddr("queryTokenizer"));

    /// @dev The genesis universe's fork threshold in wREP shares, derived independently of the
    ///      Multiverse's own conversion (straight through Zoltar + the vault).
    function _forkThresholdWrep() internal view returns (uint256) {
        return genesisRep.convertToShares(zoltar.getForkThresholdAttoRep(GENESIS_UID));
    }

    /// @dev The genesis universe's query fee cap: half the wREP fork threshold.
    function _queryFeeCapWrep() internal view returns (uint256) {
        return _forkThresholdWrep() / 2;
    }

    /// @dev The genesis universe's per-outcome stake cap in wREP shares: half of Zoltar's fork bond, rounded up,
    ///      in shares rounded up. Derived independently of the Multiverse's own expression (straight through
    ///      Zoltar + the vault).
    function _capWrep() internal view returns (uint256) {
        return genesisRep.convertToSharesUp((zoltar.getForkThresholdAttoRep(GENESIS_UID) + 1) / 2);
    }

    /// @dev The per-outcome cap the funded fixtures are sized for: the default fee sits on its grid. A suite
    ///      on another supply overrides it.
    function _fixtureCap() internal view virtual returns (uint256) {
        return 32 * DEFAULT_FEE;
    }

    /// @dev The scalar fields of a query's resolution record in the genesis universe, as a struct. The
    ///      per-outcome and per-staker mappings are read through getOutcomeStakes / getUserStake.
    struct ResolutionView {
        uint48 queryCreateTime;
        uint48 lastStakeTime;
        uint16 stakeCount;
        uint96 totalStaked;
        uint8 noOfOutcomesAtCap;
        uint96 cap;
        uint96 forkBurn;
        uint256 outcome;
        uint256 lastReportedOutcome;
        uint128 tips;
    }

    function _resolution(uint256 queryId) internal view returns (ResolutionView memory r) {
        return _resolutionIn(GENESIS_UID, queryId);
    }

    /// @dev The scalar resolution record of a query in an arbitrary universe.
    function _resolutionIn(uint248 universeId, uint256 queryId) internal view returns (ResolutionView memory r) {
        (
            r.queryCreateTime,
            r.lastStakeTime,
            r.stakeCount,
            r.totalStaked,
            r.noOfOutcomesAtCap,
            r.cap,
            r.forkBurn,
            r.outcome,
            r.lastReportedOutcome,
            r.tips
        ) = multiverse.queryResolutions(universeId, queryId);
    }

    /// @dev The genesis universe's uncapped demand-inclusive query fee, read off the production
    ///      mint-pricing bundle.
    function _previewUncappedFee() internal view returns (uint256 fee) {
        (fee,,) = multiverse.getMintPricing(GENESIS_UID);
    }

    /// @dev The genesis REP supply the layer pins; every REP an actor ever holds comes out of it.
    function _genesisSupply() internal view virtual returns (uint256);

    /// @dev Deploys the protocol at START_TIME with the genesis supply pooled here. Funds no actor.
    function setUp() public virtual {
        vm.warp(START_TIME);

        underlying = new MockGenesisRepToken("Underlying", "U");
        underlying.mint(address(this), _genesisSupply());
        zoltarQuestionData = new MockZoltarQuestionData();
        zoltar = new MockZoltar(
            IExternalGenesisReputationToken(address(underlying)),
            ZoltarQuestionData(address(zoltarQuestionData)),
            GENESIS_UID
        );
        // The fee controller, Permit2, the token deployer and whatever a suite adds come first, all CREATEs of
        // this contract, so the Multiverse lands at a known nonce. Nothing in between may call another contract:
        // in isolated test mode (`forge test --isolate`) every call is its own transaction and bumps this
        // contract's nonce, which the assert below would catch.
        predictedMultiverse =
            vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 3 + _deploysBeforeMultiverse());
        IQueryFeeController feeController = _deployFeeController();
        permit2 = Permit2Deployer.deploy();
        multiverse = _deployMultiverse(feeController);
        assertEq(address(multiverse), predictedMultiverse, "fixture deploy order changed");

        genesisRep = _universe(GENESIS_UID).repToken;

        // A fork that caps the tips its children carry offers the excess to the tokenizer's pool. The stub stands
        // for a tokenizer with no query tokens: it has code and refuses, so the excess stays parked. Suites that
        // wire the real tokenizer never reach the stub.
        vm.etch(address(queryTokenizerStub), hex"00");
        vm.mockCall(
            address(queryTokenizerStub), abi.encodeWithSelector(IQueryTokenizer.donateRep.selector), abi.encode(false)
        );
    }

    /// @dev Contracts a suite creates between Permit2 and the token deployer in its `_deployMultiverse` (the
    ///      tokenizer fixtures create the tokenizer there). Counted into the Multiverse's predicted address.
    function _deploysBeforeMultiverse() internal pure virtual returns (uint256) {
        return 0;
    }

    /// @dev Fee controller hook: the mock with a settable flat fee by default. Suites that need the
    ///      production controller override this to return `_deployProductionFeeController()`.
    function _deployFeeController() internal virtual returns (IQueryFeeController) {
        feeCtl = new MockQueryFeeController(DEFAULT_FEE);
        return IQueryFeeController(address(feeCtl));
    }

    /// @dev The production controller, bound to the Multiverse's predicted address, through a harness that adds
    ///      bucket reads and a base fee setter. The genesis base fee is pinned to DEFAULT_FEE, so the fee
    ///      expectations read the same as with the flat mock.
    function _deployProductionFeeController() internal returns (IQueryFeeController) {
        controller = new QueryFeeControllerHarness(GENESIS_UID, predictedMultiverse, DEFAULT_FEE);
        return IQueryFeeController(address(controller));
    }

    /// @dev A token deployer bound to the contract this test creates next, which has to be the Multiverse: the
    ///      production flow computes the Multiverse's CREATE2 address ahead, here the next CREATE address does.
    function _newTokenDeployer() internal returns (TokenDeployer) {
        return new TokenDeployer(vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1));
    }

    /// @dev Multiverse deploy hook: the production contract by default. Suites that deploy more around it (the
    ///      tokenizer ones) override this. Every override creates the token deployer right before the
    ///      Multiverse (see _newTokenDeployer).
    function _deployMultiverse(IQueryFeeController feeController) internal virtual returns (Multiverse) {
        tokenDeployer = _newTokenDeployer();
        return new Multiverse(
            zoltar,
            GENESIS_UID,
            feeController,
            queryTokenizerStub,
            tokenDeployer,
            permit2,
            MIGRATION_DURATION,
            REPORTING_PERIOD,
            APPEAL_PERIOD
        );
    }

    /// @dev Creates an already-ended categorical Zoltar question with `numberOfLabels` placeholder labels.
    function _createZoltarCategoricalQuestion(uint8 numberOfLabels) internal returns (uint256 questionId) {
        string[] memory labels = new string[](numberOfLabels);
        for (uint256 i = 0; i < numberOfLabels; i++) {
            labels[i] = vm.toString(i + 1);
        }
        return _createZoltarQuestion(labels);
    }

    /// @dev Creates an already-ended label-less Zoltar question: the mock's scalar placeholder, whose answers
    ///      are opaque numbers (no encoding is asserted anywhere — the scalar format may still change).
    function _createZoltarScalarQuestion() internal returns (uint256 questionId) {
        return _createZoltarQuestion(new string[](0));
    }

    /// @dev Zoltar keys a question by the hash of its data and refuses to create it twice, so the title is
    ///      numbered: two calls in one block create two questions.
    function _createZoltarQuestion(string[] memory labels) internal returns (uint256 questionId) {
        ZoltarQuestionData.QuestionData memory data;
        data.title = string.concat("Native Zoltar question ", vm.toString(++nativeZoltarQuestionCount));
        data.startTime = uint48(vm.getBlockTimestamp() - 2 days);
        data.endTime = uint48(vm.getBlockTimestamp() - 1 days);
        return zoltarQuestionData.createQuestion(data, labels);
    }

    /// @dev Forks the genesis natively, at the Zoltar level and outside Lituus, on `questionId`.
    ///      Zoltar moves the bond out of this contract's genesis REP with transferFrom, so it is approved first.
    function _forkZoltarNatively(uint256 questionId) internal {
        underlying.approve(address(zoltar), type(uint256).max);
        zoltar.forkUniverse(GENESIS_UID, questionId);
    }

    /// @dev The REP `migrator` has split from `universeId` into its `outcome` child. Zoltar keeps it per child
    ///      universe id and answers for a list of children; this asks for the one.
    function _childMigrationRepAmount(address migrator, uint248 universeId, uint256 outcome)
        internal
        view
        returns (uint256)
    {
        uint248[] memory childIds = new uint248[](1);
        childIds[0] = zoltar.getChildUniverseId(universeId, outcome);
        return zoltar.getChildMigrationRepAmountsAttoRep(migrator, universeId, childIds)[0];
    }

    /// @dev Funding tool (not invoked here): hand out underlying from the genesis pool, wrap into REP,
    ///      approve the multiverse.
    function _fundWithRep(address account, uint256 amount) internal {
        underlying.transfer(account, amount);
        vm.startPrank(account);
        underlying.approve(address(genesisRep), type(uint256).max);
        genesisRep.approve(address(multiverse), type(uint256).max);
        multiverse.wrap(GENESIS_UID, amount, 0);
        vm.stopPrank();
    }

    /// @dev Funding tool for a child universe: hand `account` `amount` of the child's Zoltar REP (a migration at
    ///      the Zoltar level, outside Lituus), wrap it into the child's Lituus vault, approve the multiverse.
    function _wrapFromZoltar(uint248 universeId, address account, uint256 amount) internal {
        MockERC20 zoltarRep = MockERC20(address(zoltar.getRepToken(universeId)));
        ILituusRep repToken = multiverse.repTokenOf(universeId);
        zoltarRep.mint(account, amount);
        vm.startPrank(account);
        zoltarRep.approve(address(repToken), type(uint256).max);
        multiverse.wrap(universeId, amount, 0);
        repToken.approve(address(multiverse), type(uint256).max);
        vm.stopPrank();
    }

    /// @dev The claim payout the contract owes `staker` on a resolved query, from the per-outcome totals.
    ///      NOTE: this re-derives the contract's own payout formula, so it can never catch a bug
    ///      in that formula — it exists for dynamic-fee and fuzz cases where a literal cannot be
    ///      pinned. Tests in the literal-convention suites must assert hand-computed literals.
    ///      Lives on the deploy layer so the unit and fuzz suites share one definition.
    function _expectedPayout(uint256 queryId, address staker) internal view returns (uint256) {
        ResolutionView memory r = _resolution(queryId);
        uint256 amount = multiverse.getUserStake(GENESIS_UID, queryId, staker, r.outcome);
        uint256 winnerStaked = multiverse.getOutcomeStakes(GENESIS_UID, queryId, r.outcome).totalOutcomeStaked;
        uint256 totalLoserStakes = uint256(r.totalStaked) - winnerStaked;
        uint256 totalDistributable = totalLoserStakes - totalLoserStakes / multiverse.BURN_DIVIDER();
        return amount + amount * totalDistributable / winnerStaked;
    }

    /// @dev Warps to window `window` with `elapsed` seconds of it gone by (windows are anchored at the controller's
    ///      GENESIS_TIMESTAMP, its deploy time).
    function _warpToWindow(uint256 window, uint256 elapsed) internal {
        vm.warp(controller.GENESIS_TIMESTAMP() + window * controller.THREE_DAYS() + elapsed);
    }

    /* ============================================ FORK HELPERS ============================================ */

    /// @dev A universe's record with its fields by name (see UniverseView).
    function _universe(uint248 universeId) internal view returns (UniverseView memory) {
        return UniverseReader.read(multiverse, universeId);
    }

    /// @dev What `shares` of a forked universe's vault `parentRep` make in a child's vault, which opens at the
    ///      parent's rate: shares to REP and back, both rounded down, as a spawn draws them
    ///      (see ForkLib._asChildShares).
    function _asChildShares(ILituusRep parentRep, uint256 shares) internal view returns (uint256) {
        return parentRep.convertToShares(parentRep.convertToAssets(shares));
    }

    function _universeState(uint248 universeId) internal view returns (Multiverse.UniverseState) {
        return _universe(universeId).universeState;
    }

    /// @dev Moves a vault's rate up the way a resolution does: `from` hands the shares to the Multiverse, which
    ///      burns them.
    function _burnShares(ILituusRep repToken, address from, uint256 shares) internal {
        vm.prank(from);
        repToken.transfer(address(multiverse), shares);
        vm.prank(address(multiverse));
        repToken.burnShares(shares);
    }

    function _childId(uint248 parentId, uint256 outcome) internal view returns (uint248) {
        return zoltar.getChildUniverseId(parentId, outcome);
    }

    /// @dev Escalates a query in `universeId` until the fork fires (the second outcome reaches the
    ///      per-outcome cap inside report()), alternating OUTCOME_A/OUTCOME_B from
    ///      `reporterA`/`reporterB`, all in one block. Returns the trigger stake (the stake that landed the
    ///      second outcome on the cap, recorded in full like any other).
    function _escalateToFork(uint248 universeId, uint256 queryId, address reporterA, address reporterB)
        internal
        returns (uint256 triggerStake)
    {
        return _escalateToFork(universeId, queryId, reporterA, reporterB, 0);
    }

    /// @dev Same ladder, with `pace` seconds between the rungs (keep it inside APPEAL_PERIOD so every rung is
    ///      an appeal). Lets the fork fire windows after the query's creation.
    function _escalateToFork(uint248 universeId, uint256 queryId, address reporterA, address reporterB, uint256 pace)
        internal
        returns (uint256 triggerStake)
    {
        uint256 i = 0;
        while (true) {
            vm.warp(vm.getBlockTimestamp() + pace);
            uint256 outcome = i % 2 == 0 ? OUTCOME_A : OUTCOME_B;
            triggerStake = multiverse.getNextRequiredStake(universeId, queryId, outcome);
            vm.prank(i % 2 == 0 ? reporterA : reporterB);
            multiverse.report(universeId, queryId, outcome);
            if (_universeState(universeId) == Multiverse.UniverseState.Migration) return triggerStake;
            i++;
        }
    }
}

/// @notice Funded functional fixture: the deploy layer plus the three standard actors funded, and
///         the behavioral step helpers used by the functional suites.
/// @dev Amounts here serve the functional suites (createQuery/report/resolve), which only need
///      actors with enough REP; suites with economic assumptions (stress, spikes) must NOT inherit
///      this layer — they extend MultiverseDeployFixture and pin their own economy.
abstract contract MultiverseFixtures is MultiverseDeployFixture {
    /// @dev 1280 ether: the three actors' balances plus an 80 ether remainder in the pool. Zoltar's fork bond is
    ///      5% of it, 64 ether, so the per-outcome cap (half the bond) is 32 ether = 2^5 * DEFAULT_FEE: the default
    ///      fee then sits exactly on the cap grid, the first stake equals the fee, and every ladder amount in these
    ///      suites is a whole multiple of it.
    function _genesisSupply() internal view virtual override returns (uint256) {
        return 3 * USER_REP_BALANCE + 80 ether;
    }

    function setUp() public virtual override {
        super.setUp();

        _fundWithRep(user, USER_REP_BALANCE);
        _fundWithRep(bystander, USER_REP_BALANCE);
        _fundWithRep(challenger, USER_REP_BALANCE);
        assertEq(_capWrep(), _fixtureCap(), "fixture supply must put the default fee on the cap grid");
    }

    /// @dev Query creation fixture: `user` creates a default query in the genesis universe.
    /// @return queryId The id of the created query.
    function _createDefaultQuery() internal returns (uint256 queryId) {
        queryId = multiverse.queryCount();
        uint256 userBalanceBefore = genesisRep.balanceOf(user);
        uint256 multiverseBalanceBefore = genesisRep.balanceOf(address(multiverse));
        uint256 queryCountBefore = multiverse.queryCount();

        vm.prank(user);
        multiverse.createQuery(GENESIS_UID, DEFAULT_QUESTION, DEFAULT_NUMBER_OF_OUTCOMES);

        assertEq(multiverse.queryCount(), queryCountBefore + 1);
        assertGt(genesisRep.balanceOf(address(multiverse)), multiverseBalanceBefore);
        assertLt(genesisRep.balanceOf(user), userBalanceBefore);
    }

    /// @dev Report fixture: `reporter` reports `outcome` on `queryId` in the genesis universe,
    ///      asserting the stake recording (the reporter's, the outcome's and the query's totals grow by
    ///      the required stake, the head fields move to this report, a first stake on the outcome records
    ///      its reporter) and the REP movement (reporter pays exactly the required stake, the multiverse
    ///      receives it).
    function _report(address reporter, uint256 queryId, uint256 outcome) internal {
        uint256 requiredStake = multiverse.getNextRequiredStake(GENESIS_UID, queryId, outcome);
        uint256 reporterBalanceBefore = genesisRep.balanceOf(reporter);
        uint256 multiverseBalanceBefore = genesisRep.balanceOf(address(multiverse));
        ResolutionView memory resolutionBefore = _resolution(queryId);
        uint256 userStakeBefore = multiverse.getUserStake(GENESIS_UID, queryId, reporter, outcome);
        uint256 outcomeStakedBefore = multiverse.getOutcomeStakes(GENESIS_UID, queryId, outcome).totalOutcomeStaked;

        vm.prank(reporter);
        multiverse.report(GENESIS_UID, queryId, outcome);

        ResolutionView memory resolutionAfter = _resolution(queryId);
        assertEq(resolutionAfter.stakeCount, resolutionBefore.stakeCount + 1);
        assertEq(resolutionAfter.lastReportedOutcome, outcome);
        assertEq(resolutionAfter.lastStakeTime, uint48(vm.getBlockTimestamp()));
        assertEq(resolutionAfter.totalStaked, resolutionBefore.totalStaked + requiredStake);
        Multiverse.OutcomeStakes memory outcomeStakes = multiverse.getOutcomeStakes(GENESIS_UID, queryId, outcome);
        assertEq(outcomeStakes.totalOutcomeStaked, outcomeStakedBefore + requiredStake);
        if (outcomeStakedBefore == 0) {
            assertEq(outcomeStakes.firstReporter, reporter);
            assertEq(outcomeStakes.firstReportTime, uint48(vm.getBlockTimestamp()));
        }
        assertEq(multiverse.getUserStake(GENESIS_UID, queryId, reporter, outcome), userStakeBefore + requiredStake);
        assertEq(genesisRep.balanceOf(reporter), reporterBalanceBefore - requiredStake);
        assertEq(genesisRep.balanceOf(address(multiverse)), multiverseBalanceBefore + requiredStake);
    }

    /// @dev Reported query fixture: `user` creates a default query and places the first report on it.
    /// @return queryId The id of the created and reported query.
    function _createReportedQuery(uint256 outcome) internal returns (uint256 queryId) {
        queryId = _createDefaultQuery();
        _report(user, queryId, outcome);
    }

    /// @dev Warps to one second past the query's 3-day reporting window — the earliest moment an
    ///      unreported query becomes resolvable (as INVALID).
    function _warpPastReportingWindow(uint256 queryId) internal {
        vm.warp(uint256(_resolution(queryId).queryCreateTime) + multiverse.REPORTING_PERIOD() + 1);
    }

    /// @dev Warps to one second past the last stake's 1-day appeal window — the earliest moment a
    ///      reported query becomes resolvable.
    function _warpPastAppealWindow(uint256 queryId) internal {
        vm.warp(uint256(_resolution(queryId).lastStakeTime) + multiverse.APPEAL_PERIOD() + 1);
    }

    /// @dev Expired query fixture: `user` creates a default query that is never reported, then time
    ///      passes the reporting window, so it is resolvable as INVALID.
    /// @return queryId The id of the created and expired query.
    function _createExpiredQuery() internal returns (uint256 queryId) {
        queryId = _createDefaultQuery();
        _warpPastReportingWindow(queryId);
    }

    /// @dev Resolvable reported query fixture: `user` creates a default query, places the first
    ///      report on it, and time passes the appeal window, so it is resolvable to `outcome`.
    /// @return queryId The id of the created, reported, and resolvable query.
    function _createResolvableReportedQuery(uint256 outcome) internal returns (uint256 queryId) {
        queryId = _createReportedQuery(outcome);
        _warpPastAppealWindow(queryId);
    }

    /// @dev Resolve fixture: `resolver` resolves `queryId` in the genesis universe, asserting the
    ///      resolution record left UNRESOLVED and that getOutcome agrees with it.
    /// @return outcome The outcome the query resolved to.
    function _resolve(address resolver, uint256 queryId) internal returns (uint256 outcome) {
        vm.prank(resolver);
        multiverse.resolve(GENESIS_UID, queryId);

        outcome = _resolution(queryId).outcome;
        assertTrue(outcome != multiverse.UNRESOLVED());
        assertEq(multiverse.getOutcome(GENESIS_UID, queryId), outcome);
    }

    /// @dev Escalation ladder fixture: each reporter in turn reports their outcome on `queryId`,
    ///      12 hours after the previous step — within the first-report window and every appeal window.
    function _escalateChain(uint256 queryId, address[] memory reporters, uint256[] memory outcomes) internal {
        assertEq(reporters.length, outcomes.length, "escalateChain: length mismatch");
        for (uint256 i = 0; i < reporters.length; i++) {
            vm.warp(vm.getBlockTimestamp() + 12 hours);
            _report(reporters[i], queryId, outcomes[i]);

            assertEq(_resolution(queryId).stakeCount, i + 1);
        }
    }

    /// @dev Reported ladder fixture: the canonical multi-stake escalation — user→A, challenger→B,
    ///      bystander→A — past its appeal window, so it is ready to resolve to OUTCOME_A with two
    ///      winning stakes (user fee, bystander 3*fee: A totals 4*fee) and one losing stake
    ///      (challenger 2*fee); `user` is the first winning reporter, so resolve() will push-pay them
    ///      the reporter reward. The first report lands 18 hours in, so the reward ramp is exactly
    ///      a quarter of the fee (18h / REPORTING_PERIOD) and reward-derived literals stay clean.
    /// @return queryId The id of the reported, resolvable query.
    function _createReportedLadder() internal returns (uint256 queryId) {
        queryId = _createDefaultQuery();

        vm.warp(vm.getBlockTimestamp() + 18 hours);
        _report(user, queryId, OUTCOME_A);
        vm.warp(vm.getBlockTimestamp() + 12 hours);
        _report(challenger, queryId, OUTCOME_B);
        vm.warp(vm.getBlockTimestamp() + 12 hours);
        _report(bystander, queryId, OUTCOME_A);

        _warpPastAppealWindow(queryId);
    }

    /// @dev Resolved ladder fixture: the canonical reported ladder (see _createReportedLadder),
    ///      resolved to OUTCOME_A.
    /// @return queryId The id of the resolved query.
    function _createResolvedLadder() internal returns (uint256 queryId) {
        queryId = _createReportedLadder();
        assertEq(_resolve(user, queryId), OUTCOME_A);
    }

    /// @dev Ladder-to-cap fixture: the default query escalated in its creation block, alternating A and B
    ///      across the three actors, until OUTCOME_B reaches the per-outcome cap. With the fixture supply
    ///      (cap = 32*fee) the stakes are fee, 2, 3, 6, 12, 24 (A totals 16*fee, B totals 32*fee = cap), so
    ///      one outcome sits at the cap and the next report on A must place exactly cap - 16*fee = 16*fee,
    ///      which brings A to the cap as well.
    /// @return queryId The id of the reported query.
    /// @return cap The per-outcome cap frozen at the query's first report.
    function _createLadderToCap() internal returns (uint256 queryId, uint256 cap) {
        queryId = _createDefaultQuery();
        cap = _capWrep();

        _report(user, queryId, OUTCOME_A); // fee
        _report(challenger, queryId, OUTCOME_B); // 2 fee
        _report(bystander, queryId, OUTCOME_A); // 3 fee, A = 4
        _report(user, queryId, OUTCOME_B); // 6 fee, B = 8
        _report(challenger, queryId, OUTCOME_A); // 12 fee, A = 16
        _report(bystander, queryId, OUTCOME_B); // 24 fee, B = 32 = cap

        ResolutionView memory r = _resolution(queryId);
        assertEq(r.cap, cap);
        assertEq(r.noOfOutcomesAtCap, 1);
        assertEq(multiverse.getOutcomeStakes(GENESIS_UID, queryId, OUTCOME_B).totalOutcomeStaked, cap);
    }

    /// @dev Claim fixture: `claimant` claims their stake on the winning outcome of the resolved `queryId`,
    ///      asserting the exact payout (stake plus its pro-rata share of the distributable losing stakes,
    ///      from the per-outcome totals), the StakeClaimed event, the REP movement, and that the stake is
    ///      zeroed (the settled flag).
    /// @return payout The amount the claim paid out.
    function _claim(address claimant, uint256 queryId) internal returns (uint256 payout) {
        uint256 expectedPayout = _expectedPayout(queryId, claimant);

        uint256 claimantBalanceBefore = genesisRep.balanceOf(claimant);
        uint256 multiverseBalanceBefore = genesisRep.balanceOf(address(multiverse));

        vm.expectEmit(true, true, true, true, address(multiverse));
        emit Multiverse.StakeClaimed(claimant, GENESIS_UID, queryId, expectedPayout);
        vm.prank(claimant);
        multiverse.claim(GENESIS_UID, queryId);

        assertEq(genesisRep.balanceOf(claimant), claimantBalanceBefore + expectedPayout);
        assertEq(genesisRep.balanceOf(address(multiverse)), multiverseBalanceBefore - expectedPayout);
        assertEq(multiverse.getUserStake(GENESIS_UID, queryId, claimant, _resolution(queryId).outcome), 0);

        return expectedPayout;
    }

    /// @dev Forks the genesis universe on a fresh default query and returns (queryId, triggerStake).
    ///      On the fixture grid (cap = 32*fee) the ladder is 1, 2, 3, 6, 12, 24 (B at the cap),
    ///      then the 16*fee rung on A triggers.
    function _forkGenesis() internal returns (uint256 queryId, uint256 triggerStake) {
        queryId = _createDefaultQuery();
        triggerStake = _escalateToFork(GENESIS_UID, queryId, user, challenger);
    }
}
