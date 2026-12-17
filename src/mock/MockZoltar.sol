// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import { Constants } from "zoltar/Constants.sol";
import { IERC20 } from "zoltar/IERC20.sol";
import { IZoltar } from "zoltar/IZoltar.sol";
import { SafeERC20Ops } from "zoltar/SafeERC20Ops.sol";
import { ReputationToken } from "zoltar/ReputationToken.sol";
import { IExternalGenesisReputationToken } from "zoltar/IExternalGenesisReputationToken.sol";
import { ZoltarQuestionData } from "zoltar/ZoltarQuestionData.sol";

import { MockZoltarRepToken } from "./MockZoltarRepToken.sol";

/// @notice Test double for Zoltar. It inherits Zoltar's own IZoltar, so a change to the interface upstream fails
///         to compile here. It implements what Lituus and its tests call, with Zoltar's names, storage layout,
///         rules and events. Every other function of the interface reverts with NotUsedByLituus.
///         It differs from Zoltar on purpose in these points:
///         - the genesis universe id is a constructor argument (Zoltar's is always 0);
///         - child REP tokens are MockZoltarRepToken, which anyone can mint, so tests can fund accounts;
///         - forkUniverse does not require the question to have ended;
///         - deployChild and splitMigrationRep do not reject a malformed outcome index: Lituus forks still key
///           INVALID as max-uint until the labels/mapping phase, and the Multiverse enforces Zoltar's rule for
///           mirrored forks itself;
///         - it reverts with custom errors, where Zoltar reverts with strings.
contract MockZoltar is IZoltar {
    using SafeERC20Ops for IERC20;

    // The fork threshold is the theoretical supply over this: 5% of it. Zoltar takes the divisor as a constructor
    // argument; 20 is the value in its default deployment config and on Sepolia.
    // The mock mirrors the interface's lowercase getter names, so keep the non-standard casing.
    // forge-lint: disable-next-line(screaming-snake-case-const)
    uint256 public constant override forkThresholdDivisor = 20;
    // Zoltar's minimum. The fork initiator's whole threshold is burned, and all but this fraction of it is
    // credited back to their migration balance: the net burn is threshold / forkBurnDivisor, 1% of the supply.
    // forge-lint: disable-next-line(screaming-snake-case-const)
    uint256 public constant override forkBurnDivisor = 5;

    // forge-lint: disable-next-line(screaming-snake-case-immutable)
    IExternalGenesisReputationToken public immutable override genesisReputationToken;
    // forge-lint: disable-next-line(screaming-snake-case-immutable)
    ZoltarQuestionData public immutable override zoltarQuestionData;

    // The genesis is registered at construction, children by deployChild. A zero reputationToken means the
    // universe does not exist, the same signal as Zoltar's.
    mapping(uint248 universeId => Universe) public override universes;
    // The genesis is snapshotted from the REP token at construction (genesis REP is never minted afterwards), a
    // child from its parent's snapshot below at deployChild. Every burn in a universe lowers it.
    mapping(uint248 universeId => uint256) private universeTheoreticalSupplies;
    // Set at forkUniverse: the universe's post-burn theoretical supply plus the initiator's migration credit.
    // Every child of the universe is deployed with it. The initiator's uncredited haircut is absent from every
    // child for good.
    mapping(uint248 universeId => uint256) private childUniverseTheoreticalSupplySnapshotsAttoRep;
    // Child REP tokens deployed so far, across the whole tree: the n-th deployChild gets repNumber n.
    uint256 public override childReputationTokenCount;

    struct AddressRepMigration {
        // Credited against REP burned in the forked universe: forkUniverse credits the initiator's threshold net
        // of the burn haircut, addRepToMigrationBalance credits 1:1. Never decremented.
        uint256 migrationRepBalanceAttoRep;
        // How much was split into each child so far. Each is capped by the balance above.
        mapping(uint248 childUniverseId => uint256) childMigrationRepAmountsAttoRep;
    }

    mapping(address migrator => mapping(uint248 universeId => AddressRepMigration)) private migrationRepBalances;

    error ChildAlreadyDeployed();
    error AlreadyForking();
    error InsufficientMigrationBalance();
    error UniverseNotForked();
    error QuestionDoesNotExist();
    error UniverseDoesNotExist();
    error InsufficientRepForFork();
    error ZeroGenesisSupply();
    error NotUsedByLituus();

    /// @dev The genesis REP supply must already exist: it is snapshotted here, like Zoltar reads REPv2's
    ///      theoretical supply once at construction.
    constructor(
        IExternalGenesisReputationToken genesisReputationToken_,
        ZoltarQuestionData zoltarQuestionData_,
        uint248 genesisUniverseId_
    ) {
        uint256 genesisSupply = genesisReputationToken_.getTotalTheoreticalSupply();
        if (genesisSupply == 0) revert ZeroGenesisSupply();
        genesisReputationToken = genesisReputationToken_;
        zoltarQuestionData = zoltarQuestionData_;
        ReputationToken genesisToken = ReputationToken(address(genesisReputationToken_));
        universes[genesisUniverseId_].reputationToken = genesisToken;
        universeTheoreticalSupplies[genesisUniverseId_] = genesisSupply;
        emit UniverseInitialized(genesisUniverseId_, 0, 0, 0, genesisToken, 0, genesisSupply);
    }

    /* ================================================== VIEWS ================================================== */
    /// @notice The universe's fork start time; zero means the universe has not forked.
    function getForkTime(uint248 universeId) external view override returns (uint256) {
        return universes[universeId].forkTime;
    }

    function forkQuestionMatches(uint248, uint256) external pure override returns (bool) {
        revert NotUsedByLituus();
    }

    /// @dev Address 0 = the universe is not deployed.
    function getRepToken(uint248 universeId) external view override returns (ReputationToken) {
        return universes[universeId].reputationToken;
    }

    /// @dev The theoretical supply over the divisor, rounded up, as in Zoltar.
    function getForkThresholdAttoRep(uint248 universeId) public view override returns (uint256) {
        uint256 theoreticalSupplyAttoRep = getUniverseTheoreticalSupplyAttoRep(universeId);
        return theoreticalSupplyAttoRep / forkThresholdDivisor
            + (theoreticalSupplyAttoRep % forkThresholdDivisor == 0 ? 0 : 1);
    }

    function getNonDecisionThresholdAttoRep(uint248) external pure override returns (uint256) {
        revert NotUsedByLituus();
    }

    /// @dev Zero for a universe that does not exist.
    function getUniverseTheoreticalSupplyAttoRep(uint248 universeId) public view override returns (uint256) {
        return universeTheoreticalSupplies[universeId];
    }

    function getChildUniverseId(uint248 universeId, uint256 outcomeIndex) public pure override returns (uint248) {
        return uint248(uint256(keccak256(abi.encode(universeId, outcomeIndex))));
    }

    function getDeployedChildUniverses(uint248, uint256, uint256)
        external
        pure
        override
        returns (uint256[] memory, uint248[] memory, Universe[] memory)
    {
        revert NotUsedByLituus();
    }

    function getChildMigrationRepAmountsAttoRep(
        address migrator,
        uint248 universeId,
        uint248[] calldata childUniverseIds
    ) external view override returns (uint256[] memory amountsAttoRep) {
        AddressRepMigration storage migration = migrationRepBalances[migrator][universeId];
        amountsAttoRep = new uint256[](childUniverseIds.length);
        for (uint256 i = 0; i < childUniverseIds.length; i++) {
            amountsAttoRep[i] = migration.childMigrationRepAmountsAttoRep[childUniverseIds[i]];
        }
    }

    function getMigrationRepBalanceAttoRep(address migrator, uint248 universeId)
        public
        view
        override
        returns (uint256 migrationRepBalanceAttoRep)
    {
        return migrationRepBalances[migrator][universeId].migrationRepBalanceAttoRep;
    }

    /* ================================================== FORK =================================================== */
    /// @notice Forks an unforked universe: the caller must hold the universe's fork threshold in its REP; the
    ///         whole threshold is burned from them and credited to their migration balance net of the burn
    ///         haircut (threshold / forkBurnDivisor).
    /// @dev Fork-once per universe: a second fork reverts instead of silently overwriting the in-progress one.
    ///      The question must exist (Zoltar also requires it to have ended; not modelled here). The universe's
    ///      theoretical supply drops by the full threshold, and the children's supply is snapshotted as that
    ///      plus the migration credit.
    function forkUniverse(uint248 universeId, uint256 questionId) external override {
        Universe storage universe = universes[universeId];
        if (universe.forkTime != 0) revert AlreadyForking();
        if (zoltarQuestionData.questionCreatedTimestamp(questionId) == 0) revert QuestionDoesNotExist();
        ReputationToken reputationToken = universe.reputationToken;
        if (address(reputationToken) == address(0)) revert UniverseDoesNotExist();
        uint256 forkThresholdAttoRep = getForkThresholdAttoRep(universeId);
        if (reputationToken.balanceOf(msg.sender) < forkThresholdAttoRep) revert InsufficientRepForFork();

        universe.forkTime = block.timestamp;
        universe.forkQuestionId = questionId;

        _burnRep(reputationToken, msg.sender, forkThresholdAttoRep);
        uint256 universeTheoreticalSupplyAttoRep = universeTheoreticalSupplies[universeId] - forkThresholdAttoRep;
        universeTheoreticalSupplies[universeId] = universeTheoreticalSupplyAttoRep;
        uint256 migrationRepBalanceAttoRep = forkThresholdAttoRep - forkThresholdAttoRep / forkBurnDivisor;
        childUniverseTheoreticalSupplySnapshotsAttoRep[universeId] =
            universeTheoreticalSupplyAttoRep + migrationRepBalanceAttoRep;
        migrationRepBalances[msg.sender][universeId].migrationRepBalanceAttoRep = migrationRepBalanceAttoRep;
        emit UniverseForked(
            msg.sender,
            universeId,
            questionId,
            block.timestamp,
            forkThresholdAttoRep,
            migrationRepBalanceAttoRep,
            universeTheoreticalSupplyAttoRep
        );
    }

    function burnRep(uint248, uint256) external pure override {
        revert NotUsedByLituus();
    }

    /// @dev Reverts if the child already exists: callers must check the child's rep token first. The child's
    ///      theoretical supply is the parent's fork-time snapshot.
    function deployChild(uint248 universeId, uint256 outcomeIndex) public override {
        Universe storage universe = universes[universeId];
        if (universe.forkTime == 0) revert UniverseNotForked();
        uint248 childUniverseId = getChildUniverseId(universeId, outcomeIndex);
        if (address(universes[childUniverseId].reputationToken) != address(0)) revert ChildAlreadyDeployed();

        uint256 repNumber = childReputationTokenCount + 1;
        childReputationTokenCount = repNumber;
        ReputationToken childReputationToken = ReputationToken(address(new MockZoltarRepToken(repNumber)));
        uint256 childUniverseTheoreticalSupplyAttoRep = childUniverseTheoreticalSupplySnapshotsAttoRep[universeId];
        universeTheoreticalSupplies[childUniverseId] = childUniverseTheoreticalSupplyAttoRep;
        universes[childUniverseId] = Universe({
            forkTime: 0,
            forkQuestionId: universe.forkQuestionId,
            forkingOutcomeIndex: outcomeIndex,
            reputationToken: childReputationToken,
            parentUniverseId: universeId
        });
        emit DeployChild(
            msg.sender,
            universeId,
            outcomeIndex,
            childUniverseId,
            childReputationToken,
            childUniverseTheoreticalSupplyAttoRep
        );
        emit ChildReputationTokenInitialized(childUniverseId, childReputationToken, repNumber);
    }

    /* ================================================ MIGRATION ================================================ */
    /// @dev Burns the caller's REP in a forked universe and credits it 1:1 to their migration balance. The
    ///      universe's theoretical supply drops by the amount.
    function addRepToMigrationBalance(uint248 universeId, uint256 amountAttoRep) public override {
        Universe storage universe = universes[universeId];
        if (universe.forkTime == 0) revert UniverseNotForked();
        _burnRep(universe.reputationToken, msg.sender, amountAttoRep);
        uint256 universeTheoreticalSupplyAttoRep = universeTheoreticalSupplies[universeId] - amountAttoRep;
        universeTheoreticalSupplies[universeId] = universeTheoreticalSupplyAttoRep;
        AddressRepMigration storage migration = migrationRepBalances[msg.sender][universeId];
        uint256 migrationRepBalanceAttoRep = migration.migrationRepBalanceAttoRep + amountAttoRep;
        migration.migrationRepBalanceAttoRep = migrationRepBalanceAttoRep;
        emit MigrationRepAdded(
            msg.sender, universeId, amountAttoRep, migrationRepBalanceAttoRep, universeTheoreticalSupplyAttoRep
        );
    }

    /// @dev Mints `amountAttoRep` of each listed child's REP to the caller against their migration balance. What
    ///      was split into a child so far may not exceed the balance, but the balance is never decremented:
    ///      duplication across mutually exclusive child worlds is the design. A child that is not deployed yet is
    ///      deployed here, as in Zoltar.
    function splitMigrationRep(uint248 universeId, uint256 amountAttoRep, uint256[] memory outcomeIndexes)
        public
        override
    {
        if (universes[universeId].forkTime == 0) revert UniverseNotForked();
        AddressRepMigration storage migration = migrationRepBalances[msg.sender][universeId];
        for (uint256 i = 0; i < outcomeIndexes.length; i++) {
            uint256 outcomeIndex = outcomeIndexes[i];
            uint248 childUniverseId = getChildUniverseId(universeId, outcomeIndex);
            if (address(universes[childUniverseId].reputationToken) == address(0)) {
                deployChild(universeId, outcomeIndex);
            }
            uint256 childMigrationRepAmountAttoRep =
                migration.childMigrationRepAmountsAttoRep[childUniverseId] + amountAttoRep;
            if (childMigrationRepAmountAttoRep > migration.migrationRepBalanceAttoRep) {
                revert InsufficientMigrationBalance();
            }
            migration.childMigrationRepAmountsAttoRep[childUniverseId] = childMigrationRepAmountAttoRep;
            universes[childUniverseId].reputationToken.mint(msg.sender, amountAttoRep);
            emit MigrationRepSplit(
                msg.sender,
                msg.sender,
                universeId,
                outcomeIndex,
                childUniverseId,
                amountAttoRep,
                childMigrationRepAmountAttoRep
            );
        }
    }

    function prepareAndSplitMigrationRep(uint248, uint256, uint256[] memory, uint256) external pure override {
        revert NotUsedByLituus();
    }

    /* ================================================ INTERNALS ================================================ */
    /// @dev The genesis token is REPv2, which Zoltar can't burn: it moves the REP to a burn address with
    ///      transferFrom, so `account` must have approved this contract. A child token is burned directly.
    function _burnRep(ReputationToken reputationToken, address account, uint256 amountAttoRep) private {
        if (address(reputationToken) == address(genesisReputationToken)) {
            IERC20(address(reputationToken)).safeTransferFrom(account, Constants.BURN_ADDRESS, amountAttoRep);
        } else {
            reputationToken.burn(account, amountAttoRep);
        }
    }
}
