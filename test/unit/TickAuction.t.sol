// SPDX-License-Identifier: MIT
pragma solidity ^0.8.35;

import { Test } from "forge-std/Test.sol";

import { TickAuction } from "src/libraries/TickAuction.sol";
import { TickAuctionHarness } from "./TickAuction.harness.sol";

/// @notice The auction library through a minimal contract around it: opening, bidding, how the sums are packed,
///         the three ways a sale can clear, what each token bought, and what every bid gets back.
/// @dev Two ladders. The small one has two ticks to a doubling at 0.5 ETH a notch, so ticks 0 to 7 cost
///      1, 1.5, 2, 3, 4, 6, 8 and 12 ETH a token and the numbers can be followed by hand. The wide one has
///      256 ticks in four groups, 64 to a doubling at 1 gwei a notch: tick 0 costs 64 gwei a token, tick 64
///      128 gwei, tick 128 256 gwei, tick 192 512 gwei.
contract TickAuctionTest is Test {
    uint256 internal constant START = 1_800_000_000;
    uint256 internal constant END = START + 7 days;
    uint256 internal constant TOKEN = 1 ether;
    uint256 internal constant A = 1;
    uint256 internal constant B = 2;

    TickAuctionHarness internal harness;

    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal carol = makeAddr("carol");
    address internal dave = makeAddr("dave");
    address internal erin = makeAddr("erin");

    function setUp() public {
        vm.warp(START);
        harness = new TickAuctionHarness();
        vm.deal(alice, 1000 ether);
        vm.deal(bob, 1000 ether);
        vm.deal(carol, 1000 ether);
        vm.deal(dave, 1000 ether);
        vm.deal(erin, 1000 ether);
    }
    /* ================================================= HELPERS ================================================= */

    function _small() internal pure returns (TickAuction.Config memory) {
        return TickAuction.Config({
            onSale: 100 * TOKEN, end: END, ticks: 8, ticksPerDoubling: 2, priceUnit: 0.5 ether, minBidDivisor: 1_000_000
        });
    }

    function _wide() internal pure returns (TickAuction.Config memory) {
        return TickAuction.Config({
            onSale: 1_000_000 * TOKEN,
            end: END,
            ticks: 256,
            ticksPerDoubling: 64,
            priceUnit: 1 gwei,
            minBidDivisor: 1_000_000
        });
    }

    function _bid(address bidder, uint256 eth, uint256 tick, uint256 token) internal {
        vm.prank(bidder);
        harness.bid{ value: eth }(tick, token);
    }

    function _settle() internal returns (uint256 raised) {
        vm.warp(END);
        (raised,) = harness.settle();
    }

    function _assertClaim(address bidder, uint256 tick, uint256 token, uint256 tokens, uint256 refund) internal {
        uint256 balanceBefore = bidder.balance;
        (uint256 gotTokens, uint256 gotRefund) = harness.claim(bidder, tick, token);
        assertEq(gotTokens, tokens, "tokens");
        assertEq(gotRefund, refund, "refund");
        assertEq(bidder.balance - balanceBefore, refund, "ETH back");
    }

    /// @param above ETH bid above the clearing tick, or all of it in a short sale.
    /// @param onCut ETH bid on the clearing tick of a sale that cut there.
    function _assertClearing(TickAuction.Outcome outcome, uint256 cut, uint256 above, uint256 onCut) internal view {
        assertEq(uint256(harness.outcome()), uint256(outcome), "outcome");
        (uint256 gotCut, uint256 gotAbove, uint256 gotOnCut) = harness.clearing();
        assertEq(gotCut, cut, "clearing tick");
        assertEq(gotAbove, above, "ETH above the clearing tick");
        assertEq(gotOnCut, onCut, "ETH on the clearing tick");
        // A sale that clears on the ladder sells the whole amount.
        if (outcome == TickAuction.Outcome.Between || outcome == TickAuction.Outcome.Cut) {
            (,,,, uint256 onSale) = harness.header();
            assertEq(harness.sold(), onSale, "sold");
        }
    }
    /* ================================================== OPEN =================================================== */

    function test_Open_StoresTheConfig() public {
        harness.open(_small());
        (uint256 end, uint256 ticks, uint256 topTick, uint256 minBuy, uint256 onSale) = harness.header();
        assertEq(end, END);
        assertEq(ticks, 8);
        assertEq(topTick, 0);
        assertEq(minBuy, 100 * TOKEN / 1_000_000);
        assertEq(onSale, 100 * TOKEN);
        assertEq(uint256(harness.outcome()), uint256(TickAuction.Outcome.Open));
    }

    function test_Open_NoMinimumWithoutADivisor() public {
        TickAuction.Config memory config = _small();
        config.minBidDivisor = 0;
        harness.open(config);
        (,,, uint256 minBuy,) = harness.header();
        assertEq(minBuy, 0);
        _bid(alice, 1 gwei, 7, A);
    }

    function test_RevertWhen_Open_Twice() public {
        harness.open(_small());
        vm.expectRevert(TickAuction.AlreadyOpen.selector);
        harness.open(_small());
    }

    function test_RevertWhen_Open_TheEndIsNotAhead() public {
        TickAuction.Config memory config = _small();
        config.end = START;
        vm.expectRevert(TickAuction.BadConfig.selector);
        harness.open(config);

        config.end = uint256(type(uint48).max) + 1;
        vm.expectRevert(TickAuction.BadConfig.selector);
        harness.open(config);
    }

    function test_RevertWhen_Open_TheAmountIsZeroOrTooLarge() public {
        TickAuction.Config memory config = _small();
        config.onSale = 0;
        vm.expectRevert(TickAuction.BadConfig.selector);
        harness.open(config);

        config.onSale = uint256(type(uint96).max) + 1;
        vm.expectRevert(TickAuction.BadConfig.selector);
        harness.open(config);
    }

    function test_RevertWhen_Open_TheLadderHasNoTicksOrTooMany() public {
        TickAuction.Config memory config = _wide();
        config.ticks = 0;
        vm.expectRevert(TickAuction.BadConfig.selector);
        harness.open(config);

        config.ticks = TickAuction.MAX_TICKS + 1;
        vm.expectRevert(TickAuction.BadConfig.selector);
        harness.open(config);

        config.ticks = TickAuction.MAX_TICKS;
        harness.open(config);
    }

    function test_RevertWhen_Open_TicksPerDoublingIsNotAPowerOfTwo() public {
        TickAuction.Config memory config = _wide();
        config.ticksPerDoubling = 0;
        vm.expectRevert(TickAuction.BadConfig.selector);
        harness.open(config);

        config.ticksPerDoubling = 48;
        vm.expectRevert(TickAuction.BadConfig.selector);
        harness.open(config);

        config.ticksPerDoubling = 2 * TickAuction.MAX_TICKS;
        vm.expectRevert(TickAuction.BadConfig.selector);
        harness.open(config);
    }

    function test_RevertWhen_Open_ThePriceUnitIsZeroOrTooLarge() public {
        TickAuction.Config memory config = _small();
        config.priceUnit = 0;
        vm.expectRevert(TickAuction.BadConfig.selector);
        harness.open(config);

        config.priceUnit = uint256(type(uint64).max) + 1;
        vm.expectRevert(TickAuction.BadConfig.selector);
        harness.open(config);
    }

    function test_RevertWhen_Open_TheTopPriceDoesNotFit() public {
        // More than a hundred doublings.
        TickAuction.Config memory config = _wide();
        config.ticks = 4096;
        config.ticksPerDoubling = 32;
        vm.expectRevert(TickAuction.BadConfig.selector);
        harness.open(config);

        // 63 doublings of a price that starts near 2^71.
        config.ticksPerDoubling = 64;
        config.priceUnit = type(uint64).max;
        vm.expectRevert(TickAuction.BadConfig.selector);
        harness.open(config);
    }

    function test_RevertWhen_Open_TheAmountIsWorthLessThanAWeiAtTheLowestTick() public {
        // A million token wei at 64 gwei a token.
        TickAuction.Config memory config = _wide();
        config.onSale = 1_000_000;
        vm.expectRevert(TickAuction.BadConfig.selector);
        harness.open(config);

        // Exactly a wei is enough: one token wei at 1 ETH a token.
        config = _small();
        config.onSale = 1;
        config.minBidDivisor = 0;
        harness.open(config);
    }
    /* ================================================= LADDER ================================================== */

    function test_PriceOf_TheSmallLadder() public {
        harness.open(_small());
        uint256[8] memory prices = [uint256(1 ether), 1.5 ether, 2 ether, 3 ether, 4 ether, 6 ether, 8 ether, 12 ether];
        for (uint256 tick = 0; tick < 8; ++tick) {
            assertEq(harness.priceOf(tick), prices[tick]);
        }
    }

    function test_PriceOf_DoublesEveryTicksPerDoublingInEqualSteps() public {
        harness.open(_wide());
        assertEq(harness.priceOf(0), 64 gwei);
        assertEq(harness.priceOf(63), 127 gwei);
        assertEq(harness.priceOf(64), 128 gwei);
        assertEq(harness.priceOf(128), 256 gwei);
        assertEq(harness.priceOf(192), 512 gwei);
        assertEq(harness.priceOf(255), 1016 gwei);
        for (uint256 tick = 0; tick + 64 < 256; ++tick) {
            assertEq(harness.priceOf(tick + 64), 2 * harness.priceOf(tick));
        }
        // Inside a doubling the step is one notch, shifted with it.
        for (uint256 tick = 0; tick < 255; ++tick) {
            assertEq(harness.priceOf(tick + 1) - harness.priceOf(tick), 1 gwei << (tick / 64));
        }
    }

    function test_RevertWhen_PriceOf_TheTickIsOffTheLadder() public {
        harness.open(_small());
        vm.expectRevert(TickAuction.BadTick.selector);
        harness.priceOf(8);
    }
    /* =================================================== BID =================================================== */

    function test_Bid_BooksTheEthOnTheTickTheGroupAndTheToken() public {
        harness.open(_wide());
        _bid(alice, 3 ether, 70, A);
        _bid(bob, 2 ether, 70, B);
        _bid(carol, 5 ether, 100, A);
        _bid(dave, 7 ether, 130, A);

        (uint256 tickEth, uint256 groupEth, uint256 tokenTickEth, uint256 tokenGroupEth) = harness.sums(70, A);
        assertEq(tickEth, 5 ether);
        assertEq(groupEth, 10 ether);
        assertEq(tokenTickEth, 3 ether);
        assertEq(tokenGroupEth, 8 ether);

        (tickEth, groupEth, tokenTickEth, tokenGroupEth) = harness.sums(70, B);
        assertEq(tokenTickEth, 2 ether);
        assertEq(tokenGroupEth, 2 ether);

        (tickEth, groupEth, tokenTickEth, tokenGroupEth) = harness.sums(130, A);
        assertEq(tickEth, 7 ether);
        assertEq(groupEth, 7 ether);
        assertEq(tokenTickEth, 7 ether);
        assertEq(tokenGroupEth, 7 ether);

        assertEq(harness.bidOf(alice, 70, A), 3 ether);
        assertEq(harness.bidOf(alice, 70, B), 0);
        assertEq(address(harness).balance, 17 ether);
    }

    function test_Bid_AFurtherBidOnTheSameTickAndTokenAddsUp() public {
        harness.open(_small());
        _bid(alice, 1 ether, 3, A);
        _bid(alice, 2 ether, 3, A);
        _bid(alice, 4 ether, 3, B);
        assertEq(harness.bidOf(alice, 3, A), 3 ether);
        assertEq(harness.bidOf(alice, 3, B), 4 ether);
        (uint256 tickEth,,,) = harness.sums(3, A);
        assertEq(tickEth, 7 ether);
    }

    function test_Bid_RaisesTheTopTick() public {
        harness.open(_wide());
        // The lowest tick counts too, and so does the tick right above the highest one in use.
        _bid(alice, 1 ether, 0, A);
        (,, uint256 topTick,,) = harness.header();
        assertEq(topTick, 1);
        _bid(alice, 1 ether, 1, A);
        (,, topTick,,) = harness.header();
        assertEq(topTick, 2);
        _bid(alice, 1 ether, 70, A);
        (,, topTick,,) = harness.header();
        assertEq(topTick, 71);
        _bid(alice, 1 ether, 10, A);
        (,, topTick,,) = harness.header();
        assertEq(topTick, 71);
        _bid(alice, 1 ether, 255, A);
        (,, topTick,,) = harness.header();
        assertEq(topTick, 256);
    }

    function test_RevertWhen_Bid_AtTheEnd() public {
        harness.open(_small());
        vm.warp(END - 1);
        _bid(alice, 1 ether, 3, A);
        vm.warp(END);
        vm.prank(alice);
        vm.expectRevert(TickAuction.Closed.selector);
        harness.bid{ value: 1 ether }(3, A);
    }

    function test_RevertWhen_Bid_BeforeTheAuctionIsOpen() public {
        vm.prank(alice);
        vm.expectRevert(TickAuction.Closed.selector);
        harness.bid{ value: 1 ether }(3, A);
    }

    function test_RevertWhen_Bid_TheTickIsOffTheLadder() public {
        harness.open(_small());
        vm.prank(alice);
        vm.expectRevert(TickAuction.BadTick.selector);
        harness.bid{ value: 1 ether }(8, A);
    }

    function test_RevertWhen_Bid_WithoutEth() public {
        TickAuction.Config memory config = _small();
        config.minBidDivisor = 0;
        harness.open(config);
        vm.prank(alice);
        vm.expectRevert(TickAuction.BidTooSmall.selector);
        harness.bid{ value: 0 }(3, A);
    }

    function test_RevertWhen_Bid_BelowTheMinimum() public {
        harness.open(_small());
        // A millionth of the 100 tokens at 3 ETH a token.
        uint256 minimum = 0.0003 ether;
        vm.prank(alice);
        vm.expectRevert(TickAuction.BidTooSmall.selector);
        harness.bid{ value: minimum - 1 gwei }(3, A);

        _bid(alice, minimum, 3, A);
        // The same ETH is too little one tick up, and more than enough one tick down.
        vm.prank(alice);
        vm.expectRevert(TickAuction.BidTooSmall.selector);
        harness.bid{ value: minimum }(4, A);
        _bid(alice, minimum, 2, A);
    }

    function test_RevertWhen_Bid_NotWholeGwei() public {
        TickAuction.Config memory config = _small();
        config.minBidDivisor = 0;
        harness.open(config);
        vm.prank(alice);
        vm.expectRevert(TickAuction.BadAmount.selector);
        harness.bid{ value: 1 ether + 1 }(3, A);
        vm.prank(alice);
        vm.expectRevert(TickAuction.BadAmount.selector);
        harness.bid{ value: 1 gwei - 1 }(3, A);
        _bid(alice, 1 gwei, 3, A);
    }

    /// @dev A group of 64 ticks holds 2^64 - 1 gwei at most. Its neighbours in the same word are not touched.
    function test_RevertWhen_Bid_TheGroupWouldHoldTooMuch() public {
        harness.open(_wide());
        uint256 most = TickAuction.MAX_GWEI * 1 gwei;
        vm.deal(alice, 2 * most + 1 ether);

        vm.prank(alice);
        vm.expectRevert(TickAuction.GroupFull.selector);
        harness.bid{ value: most + 1 gwei }(70, A);

        _bid(alice, most, 70, A);
        vm.prank(bob);
        vm.expectRevert(TickAuction.GroupFull.selector);
        harness.bid{ value: 1000 gwei }(70, B);
        // Another tick of the same group is full too, the next group is not.
        vm.prank(bob);
        vm.expectRevert(TickAuction.GroupFull.selector);
        harness.bid{ value: 1 ether }(100, B);
        _bid(bob, 1 ether, 130, B);
        _bid(bob, 2 ether, 10, B);

        (uint256 tickWord, uint256 groupWord,,) = harness.words(70, A);
        assertEq(tickWord, TickAuction.MAX_GWEI << 128, "ticks 68 to 71");
        assertEq(groupWord, 2e9 | (TickAuction.MAX_GWEI << 64) | (1e9 << 128), "groups 0 to 3");
        (uint256 tickEth, uint256 groupEth,,) = harness.sums(70, A);
        assertEq(tickEth, most);
        assertEq(groupEth, most);
    }

    /* ================================================= PACKING ================================================= */

    /// @dev Ticks 8 to 11 sit in one word, 64 bits each, in gwei. Tick 12 starts the next one.
    function test_Bid_FourTicksShareAWord() public {
        harness.open(_wide());
        _bid(alice, 1 ether, 8, A);
        _bid(bob, 2 ether, 9, A);
        _bid(carol, 3 ether, 10, B);
        _bid(dave, 4 ether, 11, A);
        _bid(erin, 5 ether, 12, A);

        (uint256 tickWord, uint256 groupWord, uint256 tokenTickWord, uint256 tokenGroupWord) = harness.words(8, A);
        assertEq(tickWord, 1e9 | (2e9 << 64) | (3e9 << 128) | (4e9 << 192), "ticks 8 to 11");
        assertEq(tokenTickWord, 1e9 | (2e9 << 64) | (4e9 << 192), "ticks 8 to 11 of A");
        // All five bids are in group 0, the first sum of its word.
        assertEq(groupWord, 15e9, "groups 0 to 3");
        assertEq(tokenGroupWord, 12e9, "groups 0 to 3 of A");
        (tickWord,,,) = harness.words(12, A);
        assertEq(tickWord, 5e9, "ticks 12 to 15");
    }

    /// @dev Groups 0 to 3 share a word the same way: ticks 0 to 255.
    function test_Bid_FourGroupsShareAWord() public {
        harness.open(_wide());
        _bid(alice, 1 ether, 5, A);
        _bid(alice, 2 ether, 64, A);
        _bid(alice, 3 ether, 191, B);
        _bid(alice, 4 ether, 192, A);

        (, uint256 groupWord,, uint256 tokenGroupWord) = harness.words(0, A);
        assertEq(groupWord, 1e9 | (2e9 << 64) | (3e9 << 128) | (4e9 << 192));
        assertEq(tokenGroupWord, 1e9 | (2e9 << 64) | (4e9 << 192));
        (,, uint256 tokenTickEth, uint256 tokenGroupEth) = harness.sums(191, B);
        assertEq(tokenTickEth, 3 ether);
        assertEq(tokenGroupEth, 3 ether);
    }

    /// @dev A bidder's bids for one token on neighbouring ticks share a word too. A claim clears its own tick only.
    function test_Claim_ClearsOnlyItsOwnTickInASharedWord() public {
        harness.open(_wide());
        _bid(alice, 0.04 ether, 100, A);
        _bid(alice, 0.05 ether, 101, A);
        _bid(alice, 0.06 ether, 102, A);
        _bid(alice, 0.07 ether, 103, A);
        // In gwei: 0.04 ETH is 4e7.
        assertEq(harness.bidWord(alice, 100, A), 4e7 | (5e7 << 64) | (6e7 << 128) | (7e7 << 192));
        _settle();

        harness.claim(alice, 101, A);
        assertEq(harness.bidWord(alice, 100, A), 4e7 | (6e7 << 128) | (7e7 << 192));
        assertEq(harness.bidOf(alice, 100, A), 0.04 ether);
        assertEq(harness.bidOf(alice, 101, A), 0);
        assertEq(harness.bidOf(alice, 102, A), 0.06 ether);
        vm.expectRevert(TickAuction.NothingToClaim.selector);
        harness.claim(alice, 101, A);

        harness.claim(alice, 103, A);
        harness.claim(alice, 100, A);
        harness.claim(alice, 102, A);
        assertEq(harness.bidWord(alice, 100, A), 0);
    }
    /* ================================================= SETTLE ================================================== */

    function test_RevertWhen_Settle_BeforeTheEnd() public {
        harness.open(_small());
        _bid(alice, 150 ether, 3, A);
        vm.warp(END - 1);
        vm.expectRevert(TickAuction.TooEarly.selector);
        harness.settle();
    }

    function test_RevertWhen_Settle_BeforeTheAuctionIsOpen() public {
        vm.expectRevert(TickAuction.TooEarly.selector);
        harness.settle();

        // It opens and runs as usual afterwards.
        harness.open(_small());
        _bid(alice, 150 ether, 3, A);
        assertEq(_settle(), 150 ether);
    }

    function test_RevertWhen_Settle_Twice() public {
        harness.open(_small());
        _bid(alice, 150 ether, 3, A);
        _settle();
        vm.expectRevert(TickAuction.AlreadySettled.selector);
        harness.settle();
    }

    function test_Settle_WithoutBids() public {
        harness.open(_small());
        assertEq(_settle(), 0);
        assertEq(uint256(harness.outcome()), uint256(TickAuction.Outcome.Empty));
        assertEq(harness.raised(), 0);
        assertEq(harness.sold(), 0);
        assertEq(harness.bought(A), 0);

        vm.expectRevert(TickAuction.AlreadySettled.selector);
        harness.settle();
        vm.expectRevert(TickAuction.NothingToClaim.selector);
        harness.claim(alice, 3, A);
    }

    /// @dev 100 tokens. 150 ETH at up to 3, 100 ETH at up to 2, 50 ETH at up to 1. At a price of 3 the 150 ETH that
    ///      accept it buy only 50 tokens, at 2 the 250 ETH would buy 125: the price is 2. The first bid gets 75, the
    ///      bids at 2 share the other 25.
    function test_Settle_CutOnATick() public {
        harness.open(_small());
        _bid(alice, 150 ether, 3, A);
        _bid(bob, 60 ether, 2, A);
        _bid(bob, 40 ether, 2, B);
        _bid(carol, 50 ether, 0, B);

        assertEq(_settle(), 200 ether);
        assertEq(harness.raised(), 200 ether);
        _assertClearing(TickAuction.Outcome.Cut, 2, 150 ether, 100 ether);

        _assertClaim(alice, 3, A, 75 * TOKEN, 0);
        _assertClaim(bob, 2, A, 15 * TOKEN, 30 ether);
        _assertClaim(bob, 2, B, 10 * TOKEN, 20 ether);
        _assertClaim(carol, 0, B, 0, 50 ether);

        assertEq(harness.bought(A), 90 * TOKEN);
        assertEq(harness.bought(B), 10 * TOKEN);
        assertEq(harness.tokensOut(), 100 * TOKEN);
        assertEq(address(harness).balance, 200 ether);
    }

    /// @dev 250 ETH at up to 3 and 100 ETH at up to 2. The 250 ETH buy all 100 tokens before the price gets down to 2:
    ///      it stops at 2.5, and the bid at 2 gets nothing.
    function test_Settle_BetweenTwoTicks() public {
        harness.open(_small());
        _bid(alice, 250 ether, 3, A);
        _bid(bob, 100 ether, 2, B);

        assertEq(_settle(), 250 ether);
        _assertClearing(TickAuction.Outcome.Between, 2, 250 ether, 0);

        _assertClaim(alice, 3, A, 100 * TOKEN, 0);
        _assertClaim(bob, 2, B, 0, 100 ether);
        assertEq(harness.bought(A), 100 * TOKEN);
        assertEq(harness.bought(B), 0);
        assertEq(address(harness).balance, 250 ether);
    }

    /// @dev 20 ETH at up to 2 and 60 ETH at up to 1, the lowest price. Even there the 80 ETH buy only 80 tokens: both
    ///      bids are filled at 1 and the other 20 tokens stay unsold.
    function test_Settle_TheEthNeverCoversTheAmount() public {
        harness.open(_small());
        _bid(alice, 20 ether, 2, A);
        _bid(bob, 60 ether, 0, B);

        assertEq(_settle(), 80 ether);
        _assertClearing(TickAuction.Outcome.Short, 0, 80 ether, 0);
        assertEq(harness.sold(), 80 * TOKEN);

        _assertClaim(alice, 2, A, 20 * TOKEN, 0);
        _assertClaim(bob, 0, B, 60 * TOKEN, 0);
        assertEq(harness.bought(A), 20 * TOKEN);
        assertEq(harness.bought(B), 60 * TOKEN);
        assertEq(address(harness).balance, 80 ether);
    }

    /// @dev A lone bid of 3 ETH at up to 3. Nobody else comes, so the price goes down to the lowest tick and stops
    ///      there: 3 tokens at 1, not the whole amount for 3 ETH.
    function test_Settle_ALoneSmallBidBuysOnlyWhatItsEthBuysAtTheLowestTick() public {
        harness.open(_small());
        _bid(alice, 3 ether, 3, A);

        assertEq(_settle(), 3 ether);
        _assertClearing(TickAuction.Outcome.Short, 0, 3 ether, 0);
        assertEq(harness.sold(), 3 * TOKEN);
        _assertClaim(alice, 3, A, 3 * TOKEN, 0);
        assertEq(harness.bought(A), 3 * TOKEN);
    }

    /// @dev 100 ETH on the lowest tick buy the 100 tokens there to the wei, and everything is sold. A gwei less and the
    ///      sale is short by what that gwei buys.
    function test_Settle_TheLowestTickCoveredToTheWeiSellsEverything() public {
        harness.open(_small());
        _bid(alice, 100 ether, 0, A);

        assertEq(_settle(), 100 ether);
        _assertClearing(TickAuction.Outcome.Cut, 0, 0, 100 ether);
        _assertClaim(alice, 0, A, 100 * TOKEN, 0);
    }

    function test_Settle_AGweiShortOfTheLowestTickIsAShortSale() public {
        harness.open(_small());
        _bid(alice, 100 ether - 1 gwei, 0, A);

        assertEq(_settle(), 100 ether - 1 gwei);
        _assertClearing(TickAuction.Outcome.Short, 0, 100 ether - 1 gwei, 0);
        assertEq(harness.sold(), 100 * TOKEN - 1 gwei);
        _assertClaim(alice, 0, A, 100 * TOKEN - 1 gwei, 0);
    }

    /// @dev A lowest price of 6 gwei a token, which the bids do not divide by. Every bid is rounded down on its own, a
    ///      token once for all its bids, the sale once for all the ETH.
    function test_Settle_AShortSaleRoundsDown() public {
        TickAuction.Config memory config = _small();
        config.priceUnit = 3 gwei;
        config.minBidDivisor = 0;
        harness.open(config);
        assertEq(harness.priceOf(0), 6 gwei);
        _bid(alice, 7 gwei, 0, A);
        _bid(bob, 11 gwei, 3, A);
        _bid(carol, 5 gwei, 1, B);

        assertEq(_settle(), 23 gwei);
        _assertClearing(TickAuction.Outcome.Short, 0, 23 gwei, 0);
        // 23 / 6 of a token.
        assertEq(harness.sold(), 3_833_333_333_333_333_333);

        _assertClaim(alice, 0, A, 1_166_666_666_666_666_666, 0);
        _assertClaim(bob, 3, A, 1_833_333_333_333_333_333, 0);
        _assertClaim(carol, 1, B, 833_333_333_333_333_333, 0);
        // 18 / 6 for A, one token wei more than its two bids got.
        assertEq(harness.bought(A), 3 * TOKEN);
        assertEq(harness.bought(B), 833_333_333_333_333_333);
        assertEq(address(harness).balance, 23 gwei);
    }

    function test_Settle_AnExactCoverFillsTheClearingTickCompletely() public {
        harness.open(_small());
        _bid(alice, 150 ether, 3, A);
        _bid(bob, 50 ether, 2, B);

        assertEq(_settle(), 200 ether);
        _assertClearing(TickAuction.Outcome.Cut, 2, 150 ether, 50 ether);
        _assertClaim(alice, 3, A, 75 * TOKEN, 0);
        _assertClaim(bob, 2, B, 25 * TOKEN, 0);
    }

    /// @dev One bid with more ETH than the amount costs at its own tick pays that price and gets the rest back.
    function test_Settle_ALoneBidThatOverpaysClearsAtItsOwnTick() public {
        harness.open(_small());
        _bid(alice, 400 ether, 3, A);

        assertEq(_settle(), 300 ether);
        _assertClearing(TickAuction.Outcome.Cut, 3, 0, 400 ether);
        _assertClaim(alice, 3, A, 100 * TOKEN, 100 ether);
    }

    /// @dev One bid with less: the price comes down to where its ETH buys everything, here exactly tick 1.
    function test_Settle_ALoneBidBuysEverythingWithAllItsEth() public {
        harness.open(_small());
        _bid(alice, 150 ether, 3, A);

        assertEq(_settle(), 150 ether);
        _assertClearing(TickAuction.Outcome.Between, 1, 150 ether, 0);
        _assertClaim(alice, 3, A, 100 * TOKEN, 0);
    }

    /// @dev A million tokens on the wide ladder. Bids in all four groups, the clearing tick is the lowest of group 1:
    ///      0.128 ETH buy everything at 128 gwei, the two bids above bring 0.064 and the bid on the tick is half
    ///      filled.
    function test_Settle_TheClearingTickIsTheLowestOfItsGroup() public {
        harness.open(_wide());
        _bid(alice, 0.032 ether, 200, A);
        _bid(bob, 0.032 ether, 130, B);
        _bid(carol, 0.128 ether, 64, A);
        _bid(dave, 1 ether, 10, B);

        assertEq(_settle(), 0.128 ether);
        _assertClearing(TickAuction.Outcome.Cut, 64, 0.064 ether, 0.128 ether);

        _assertClaim(alice, 200, A, 250_000 * TOKEN, 0);
        _assertClaim(bob, 130, B, 250_000 * TOKEN, 0);
        _assertClaim(carol, 64, A, 500_000 * TOKEN, 0.064 ether);
        _assertClaim(dave, 10, B, 0, 1 ether);
        assertEq(harness.bought(A), 750_000 * TOKEN);
        assertEq(harness.bought(B), 250_000 * TOKEN);
    }

    /// @dev The ETH of group 1 and above buys the amount at the group's lowest tick to the wei. The group still passes,
    ///      and its lowest tick is filled completely.
    function test_Settle_AnExactCoverOnTheLowestTickOfAGroup() public {
        harness.open(_wide());
        _bid(alice, 0.064 ether, 200, A);
        _bid(bob, 0.064 ether, 64, B);

        assertEq(_settle(), 0.128 ether);
        _assertClearing(TickAuction.Outcome.Cut, 64, 0.064 ether, 0.064 ether);
        _assertClaim(alice, 200, A, 500_000 * TOKEN, 0);
        _assertClaim(bob, 64, B, 500_000 * TOKEN, 0);
    }

    function test_Settle_TheClearingTickIsTheHighestOfItsGroup() public {
        harness.open(_wide());
        _bid(alice, 0.127 ether, 200, A);
        _bid(bob, 0.254 ether, 127, B);

        assertEq(_settle(), 0.254 ether);
        _assertClearing(TickAuction.Outcome.Cut, 127, 0.127 ether, 0.254 ether);
        _assertClaim(alice, 200, A, 500_000 * TOKEN, 0);
        _assertClaim(bob, 127, B, 500_000 * TOKEN, 0.127 ether);
    }

    /// @dev The bid in the top group alone buys everything two groups down, on a tick nobody bid on: 0.3 ETH for a
    ///      million tokens is 300 gwei a token, the price of tick 139.
    function test_Settle_BetweenTicksAcrossGroups() public {
        harness.open(_wide());
        _bid(alice, 0.3 ether, 200, A);
        _bid(bob, 0.1 ether, 64, B);

        assertEq(harness.priceOf(139), 300 gwei);
        assertEq(_settle(), 0.3 ether);
        _assertClearing(TickAuction.Outcome.Between, 139, 0.3 ether, 0);
        _assertClaim(alice, 200, A, 1_000_000 * TOKEN, 0);
        _assertClaim(bob, 64, B, 0, 0.1 ether);
        assertEq(harness.bought(A), 1_000_000 * TOKEN);
        assertEq(harness.bought(B), 0);
    }

    function test_Settle_TheEthNeverCoversAcrossGroups() public {
        harness.open(_wide());
        _bid(alice, 0.01 ether, 200, A);
        _bid(bob, 0.02 ether, 5, B);

        assertEq(_settle(), 0.03 ether);
        _assertClearing(TickAuction.Outcome.Short, 0, 0.03 ether, 0);
        // At 64 gwei a token, the lowest price, 0.03 ETH buy 468,750 of the million.
        assertEq(harness.sold(), 468_750 * TOKEN);
        _assertClaim(alice, 200, A, 156_250 * TOKEN, 0);
        _assertClaim(bob, 5, B, 312_500 * TOKEN, 0);
        assertEq(harness.bought(A), 156_250 * TOKEN);
        assertEq(harness.bought(B), 312_500 * TOKEN);
    }
    /* ================================================= BOUGHT ================================================== */

    function test_RevertWhen_Bought_BeforeSettle() public {
        harness.open(_small());
        _bid(alice, 150 ether, 3, A);
        vm.expectRevert(TickAuction.NotSettled.selector);
        harness.bought(A);
    }

    function test_Bought_ATokenWithoutWinningBidsBoughtNothing() public {
        harness.open(_small());
        _bid(alice, 250 ether, 3, A);
        _bid(bob, 100 ether, 0, B);
        _settle();

        assertEq(harness.bought(B), 0);
        assertEq(harness.bought(3), 0);
    }

    /// @dev Bids for one token spread over three groups, with the clearing tick in the middle of the lowest one.
    function test_Bought_AddsTheTicksOfTheClearingGroupAndTheGroupsAbove() public {
        harness.open(_wide());
        // Token A above the clearing tick: two ticks in its group and one in each group above.
        _bid(alice, 0.004 ether, 200, A);
        _bid(alice, 0.006 ether, 140, A);
        _bid(alice, 0.01 ether, 100, A);
        _bid(alice, 0.02 ether, 81, A);
        // Token B: a bid above, and the bid on the clearing tick. Tick 80 costs 160 gwei a token.
        _bid(bob, 0.04 ether, 90, B);
        _bid(bob, 0.16 ether, 80, B);
        // Below the clearing tick, for both.
        _bid(carol, 1 ether, 70, A);
        _bid(carol, 1 ether, 3, B);

        // 0.16 ETH buy the million at tick 80. Above it sit 0.08 ETH, so the tick is half filled.
        assertEq(_settle(), 0.16 ether);
        _assertClearing(TickAuction.Outcome.Cut, 80, 0.08 ether, 0.16 ether);
        assertEq(harness.bought(A), 250_000 * TOKEN);
        assertEq(harness.bought(B), 750_000 * TOKEN);
    }

    /// @dev The clearing tick is the last of its word and of its group: nothing of the group is above it.
    function test_Bought_TheClearingTickEndsItsGroup() public {
        harness.open(_wide());
        _bid(alice, 0.127 ether, 200, A);
        _bid(bob, 0.127 ether, 127, B);
        _bid(carol, 0.127 ether, 127, A);

        assertEq(_settle(), 0.254 ether);
        _assertClearing(TickAuction.Outcome.Cut, 127, 0.127 ether, 0.254 ether);
        assertEq(harness.bought(A), 750_000 * TOKEN);
        assertEq(harness.bought(B), 250_000 * TOKEN);
    }

    /// @dev What a token bought comes from the sums, so closing bids does not change it.
    function test_Bought_StaysTheSameThroughTheClaims() public {
        harness.open(_small());
        _bid(alice, 150 ether, 3, A);
        _bid(bob, 60 ether, 2, A);
        _bid(carol, 40 ether, 2, B);
        _settle();

        assertEq(harness.bought(A), 90 * TOKEN);
        harness.claim(alice, 3, A);
        harness.claim(bob, 2, A);
        harness.claim(carol, 2, B);
        assertEq(harness.bought(A), 90 * TOKEN);
        assertEq(harness.bought(B), 10 * TOKEN);
    }
    /* ================================================== CLAIM ================================================== */

    function test_RevertWhen_Claim_BeforeSettle() public {
        harness.open(_small());
        _bid(alice, 150 ether, 3, A);
        vm.warp(END);
        vm.expectRevert(TickAuction.NotSettled.selector);
        harness.claim(alice, 3, A);
    }

    function test_RevertWhen_Claim_ThereIsNoSuchBidOrItIsClosed() public {
        harness.open(_small());
        _bid(alice, 150 ether, 3, A);
        _bid(bob, 100 ether, 2, B);
        _settle();

        vm.expectRevert(TickAuction.NothingToClaim.selector);
        harness.claim(alice, 3, B);
        vm.expectRevert(TickAuction.NothingToClaim.selector);
        harness.claim(alice, 2, A);
        vm.expectRevert(TickAuction.NothingToClaim.selector);
        harness.claim(carol, 3, A);

        harness.claim(alice, 3, A);
        assertEq(harness.bidOf(alice, 3, A), 0);
        vm.expectRevert(TickAuction.NothingToClaim.selector);
        harness.claim(alice, 3, A);
    }

    function test_Claim_AnyoneCanCloseABidAndTheBidderGetsEverything() public {
        harness.open(_small());
        _bid(alice, 150 ether, 3, A);
        _bid(bob, 100 ether, 2, B);
        _settle();

        uint256 bobBefore = bob.balance;
        uint256 erinBefore = erin.balance;
        vm.prank(erin);
        (uint256 tokens, uint256 refund) = harness.claim(bob, 2, B);
        assertEq(tokens, 25 * TOKEN);
        assertEq(refund, 50 ether);
        assertEq(bob.balance - bobBefore, 50 ether);
        assertEq(erin.balance, erinBefore);
        assertEq(harness.tokensOf(B, bob), 25 * TOKEN);
        assertEq(harness.tokensOf(B, erin), 0);
    }

    /// @dev Four bids of awkward sizes on the clearing tick, where 50 of their 131 ETH are spent. Every share is
    ///      rounded down for the tokens and up for the ETH that stays.
    function test_Claim_RoundsTheTokensDownAndTheEthThatStaysUp() public {
        harness.open(_small());
        _bid(alice, 150 ether, 3, A);
        _bid(bob, 7 ether, 2, A);
        _bid(carol, 11 ether, 2, B);
        _bid(dave, 13 ether, 2, A);
        _bid(erin, 100 ether, 2, B);

        assertEq(_settle(), 200 ether);
        _assertClearing(TickAuction.Outcome.Cut, 2, 150 ether, 131 ether);

        uint256 kept = 150 ether;
        uint256 tokens = 75 * TOKEN;
        harness.claim(alice, 3, A);
        address[4] memory bidders = [bob, carol, dave, erin];
        uint256[4] memory paid = [uint256(7 ether), 11 ether, 13 ether, 100 ether];
        uint256[4] memory token = [A, B, A, B];
        for (uint256 i = 0; i < 4; ++i) {
            uint256 spent = paid[i] * 50 / 131;
            (uint256 gotTokens, uint256 refund) = harness.claim(bidders[i], 2, token[i]);
            assertEq(gotTokens, spent / 2, "tokens rounded down");
            assertEq(refund, paid[i] - spent - 1, "refund rounded down");
            kept += paid[i] - refund;
            tokens += gotTokens;
        }

        // The ETH left covers what was raised, with a wei to spare per bid on the clearing tick at most.
        assertEq(address(harness).balance, kept);
        assertGe(kept, 200 ether);
        assertLe(kept - 200 ether, 4);
        // The tokens handed out stay within the amount, and within what each token bought.
        assertLe(tokens, 100 * TOKEN);
        assertLe(harness.tokensOutOf(A), harness.bought(A));
        assertLe(harness.tokensOutOf(B), harness.bought(B));
        assertLe(harness.bought(A) + harness.bought(B), 100 * TOKEN);
        assertGe(harness.bought(A) + harness.bought(B), 100 * TOKEN - 2);
    }
}
