// SPDX-License-Identifier: MIT
pragma solidity ^0.8.35;

import { Test, console } from "forge-std/Test.sol";

import { TickAuction } from "src/libraries/TickAuction.sol";
import { TickAuctionHarness } from "../unit/TickAuction.harness.sol";
import { TickAuctionHandler } from "./handlers/TickAuctionHandler.sol";

/// @notice Stateful fuzzing of one auction: bids, the settle, and claims.
///         Random sequences of handler calls must never violate the invariants below.
/// @dev The ladder is the full one: 4096 ticks, 128 to a doubling, from 1e-7 ETH a token up, a million
///      tokens on sale. The handler deals every bidder the ETH of each bid, so no account is funded here.
contract TickAuctionInvariantTest is Test {
    uint256 internal constant START = 1_800_000_000;
    uint256 internal constant ON_SALE = 1_000_000 ether;
    uint256 internal constant ACTOR_COUNT = 5;

    TickAuctionHarness internal harness;
    TickAuctionHandler internal handler;

    function setUp() public {
        vm.warp(START);
        harness = new TickAuctionHarness();
        harness.open(
            TickAuction.Config({
                onSale: ON_SALE,
                end: START + 7 days,
                ticks: 4096,
                ticksPerDoubling: 128,
                priceUnit: uint256(1e11) / 128,
                minBidDivisor: 1_000_000
            })
        );

        address[] memory actors = new address[](ACTOR_COUNT);
        for (uint256 i = 0; i < ACTOR_COUNT; ++i) {
            actors[i] = makeAddr(string.concat("actor", vm.toString(i)));
        }
        handler = new TickAuctionHandler(harness, actors, START);

        // Direct the fuzzer at the handler only, keeps inputs bounded.
        targetContract(address(handler));
    }

    /* =============================================== INVARIANTS ================================================ */

    /// @dev The ETH the auction holds is every bid taken minus every refund paid.
    function invariant_EthHeldMatchesBidsLessRefunds() public view {
        assertEq(address(harness).balance, handler.ghostTotalIn() - harness.refunded());
    }

    /// @dev Nothing goes back before the settle. After it, the ETH still held covers what the sale raised,
    ///      and once every bid is closed what is left over is a wei per bid at most.
    function invariant_EthHeldCoversWhatWasRaised() public view {
        if (!handler.ghostSettled()) {
            assertEq(harness.refunded(), 0);
            return;
        }
        uint256 raised = harness.raised();
        assertGe(address(harness).balance, raised);
        if (handler.ghostOpenPositions() == 0) {
            assertLe(address(harness).balance - raised, handler.positionCount());
        }
    }

    /// @dev No tokens go out before the settle. After it, a token's claims stay within what the token
    ///      bought, what the tokens bought stays within what was sold, and only a short sale sells less
    ///      than the amount. The claims do not move what a token bought.
    function invariant_TokensOutStayWithinSoldAndBought() public view {
        if (!handler.ghostSettled()) {
            assertEq(harness.tokensOut(), 0);
            return;
        }
        uint256 boughtInAll;
        for (uint256 token = 0; token < handler.TOKENS(); ++token) {
            uint256 bought = harness.bought(token);
            assertEq(bought, handler.ghostBought(token));
            assertLe(harness.tokensOutOf(token), bought);
            boughtInAll += bought;
        }
        uint256 sold = harness.sold();
        if (harness.outcome() == TickAuction.Outcome.Short) assertLt(sold, ON_SALE);
        else if (handler.positionCount() != 0) assertEq(sold, ON_SALE);
        assertLe(boughtInAll, sold);
        assertLe(harness.tokensOut(), boughtInAll);
    }

    /// @dev The packed sums hold what was bid. The handler checks the four sums of every bid as it lands;
    ///      those of the last bid are read once more here, after the claims too.
    function invariant_SumsMatchGhosts() public view {
        assertFalse(handler.ghostSumsWrong());
        uint256 tick = handler.ghostLastTick();
        uint256 token = handler.ghostLastToken();
        (uint256 tickEth, uint256 groupEth, uint256 tokenTickEth, uint256 tokenGroupEth) = harness.sums(tick, token);
        assertEq(tickEth, handler.ghostTickEth(tick));
        assertEq(groupEth, handler.ghostGroupEth(tick >> 6));
        assertEq(tokenTickEth, handler.ghostTokenTickEth(token, tick));
        assertEq(tokenGroupEth, handler.ghostTokenGroupEth(token, tick >> 6));
    }

    /// @dev A bid or a claim on one tick leaves the bidder's other ticks in the same storage word as they were.
    function invariant_NeighboursInAWordAreNotTouched() public view {
        assertFalse(handler.ghostNeighbourTouched());
    }

    /* ============================================== CALL SUMMARY =============================================== */

    /// @dev Diagnostic-only, prints handler call counts and how the sale ended. Run with `-vv`.
    function invariant_CallSummary() public view {
        console.log("bidsPlaced     :", handler.ghostBidsPlaced());
        console.log("positions      :", handler.positionCount());
        console.log("claims         :", handler.ghostClaimsPerformed());
        console.log("totalIn        :", handler.ghostTotalIn());
        console.log("outcome        :", uint256(harness.outcome()));
        console.log("raised         :", harness.raised());
        console.log("sold           :", harness.sold());
    }
}
