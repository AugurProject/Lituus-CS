// SPDX-License-Identifier: MIT
pragma solidity ^0.8.35;

import { Test } from "forge-std/Test.sol";

import { TickAuction } from "src/libraries/TickAuction.sol";
import { TickAuctionHarness } from "../unit/TickAuction.harness.sol";

/// @notice Random books of bids, settled by the library and by a plain recomputation that walks every tick in
///         wei and knows nothing of groups or packed words: the clearing, what each token bought and what each
///         bid gets back have to match to the wei. Then the totals: the tokens handed out stay within what was
///         sold and within what each token bought, and the ETH left behind covers what was raised.
contract TickAuctionFuzzTest is Test {
    uint256 internal constant START = 1_800_000_000;
    uint256 internal constant END = START + 7 days;
    uint256 internal constant ONE = 1e18;
    uint256 internal constant GWEI = 1 gwei;
    uint256 internal constant BIDDERS = 5;
    uint256 internal constant TOKENS = 4;
    uint256 internal constant MAX_BIDS = 48;

    struct Position {
        address bidder;
        uint256 tick;
        uint256 token;
        uint256 paid;
    }

    struct Clearing {
        TickAuction.Outcome outcome;
        uint256 cut;
        // ETH above the clearing tick, or all of it in a short sale.
        uint256 above;
        // For a cut: the ETH on the clearing tick, and how much of it is spent.
        uint256 onCut;
        uint256 spentOnCut;
        // priceNumerator ETH wei buy priceDenominator token wei.
        uint256 priceNumerator;
        uint256 priceDenominator;
        uint256 raised;
        uint256 sold;
    }

    TickAuctionHarness internal harness;
    TickAuction.Config internal config;

    // The book as the test keeps it, in wei: per tick, per group, per token and tick, and one entry per bidder,
    // tick and token.
    uint256[] internal tickEth;
    uint256[] internal groupEth;
    mapping(uint256 token => uint256[]) internal tokenTickEth;
    Position[] internal positions;
    mapping(bytes32 key => uint256 indexPlusOne) internal positionOf;
    uint256 internal totalIn;

    function setUp() public {
        vm.warp(START);
        harness = new TickAuctionHarness();
    }

    /* =============================================== PROPERTIES ================================================ */

    /// @dev Small ladders of every shape, bids all over them. One book in four has prices so low that a single gwei
    ///      buys the whole amount many times over.
    function testFuzz_Settle_RandomBookMatchesAPlainRecomputation(uint256 seed) public {
        uint256 perDoubling = 1 << _draw(seed, "per", 7);
        bool tiny = _draw(seed, "tiny", 4) == 0;
        config = TickAuction.Config({
            onSale: bound(_word(seed, "onSale"), 1e18, 1e24),
            end: END,
            ticks: 1 + _draw(seed, "ticks", perDoubling * 20 < 300 ? perDoubling * 20 : 300),
            ticksPerDoubling: perDoubling,
            priceUnit: tiny ? bound(_word(seed, "unit"), 1, 1e9) : bound(_word(seed, "unit"), 1e9, 1e13),
            minBidDivisor: _draw(seed, "min", 2) == 0 ? 0 : 1_000_000
        });
        _run(seed, 0, config.ticks, _draw(seed, "ref", config.ticks));
    }

    /// @dev The ladder meant for production: 4096 ticks, 128 to a doubling, from 1e-7 ETH a token up. The bids sit in a
    ///      window of the ladder, as they would around a market price, with a stray one anywhere now and then. Half the
    ///      windows are a few ticks wide, so that bids meet on the clearing tick. One book in four is poor: its bids
    ///      are as small as they can be and sit low, so the ETH often does not cover even the lowest tick.
    function testFuzz_Settle_FullLadderMatchesAPlainRecomputation(uint256 seed) public {
        config = TickAuction.Config({
            onSale: bound(_word(seed, "onSale"), 1e21, 1e26),
            end: END,
            ticks: 4096,
            ticksPerDoubling: 128,
            priceUnit: uint256(1e11) / 128,
            minBidDivisor: 1_000_000
        });
        uint256 width = 1 + _draw(seed, "width", 200);
        if (_draw(seed, "narrow", 2) == 0) width = 1 + width % 8;
        uint256 low = _draw(seed, "low", 4096 - width);
        if (_draw(seed, "poor", 4) == 0) {
            _run(seed, low % 1024, width, 0);
        } else {
            _run(seed, low, width, low + _draw(seed, "ref", width));
        }
    }

    function testFuzz_PriceOf_RisesWithEveryTick(uint256 seed) public {
        uint256 perDoubling = 1 << _draw(seed, "per", 8);
        config = TickAuction.Config({
            onSale: 1e24,
            end: END,
            ticks: 1 + _draw(seed, "ticks", perDoubling * 30 < 4096 ? perDoubling * 30 : 4096),
            ticksPerDoubling: perDoubling,
            priceUnit: bound(_word(seed, "unit"), 1, 1e9),
            minBidDivisor: 0
        });
        harness.open(config);
        uint256 last = harness.priceOf(0);
        assertEq(last, config.priceUnit * perDoubling);
        for (uint256 tick = 1; tick < config.ticks; ++tick) {
            uint256 price = harness.priceOf(tick);
            assertEq(price, _price(tick));
            assertGt(price, last);
            last = price;
        }
    }

    /// @dev A bid is taken exactly when it buys the minimum at the price of its own tick.
    function testFuzz_Bid_TheMinimumIsExact(uint256 tick, uint256 gweis) public {
        config = TickAuction.Config({
            onSale: 1e24,
            end: END,
            ticks: 4096,
            ticksPerDoubling: 128,
            priceUnit: uint256(1e11) / 128,
            minBidDivisor: 1_000_000
        });
        harness.open(config);
        tick = bound(tick, 0, 4095);
        // A millionth of the amount is one token.
        uint256 minimum = _price(tick);
        uint256 eth = bound(gweis, 0, 3 * minimum / GWEI + 1) * GWEI;
        vm.deal(address(this), eth);
        if (eth == 0 || eth < minimum) {
            vm.expectRevert(TickAuction.BidTooSmall.selector);
            harness.bid{ value: eth }(tick, 1);
        } else {
            harness.bid{ value: eth }(tick, 1);
            assertEq(harness.bidOf(address(this), tick, 1), eth);
        }
    }

    function testFuzz_Bid_OnlyWholeGwei(uint256 tick, uint256 eth) public {
        config = TickAuction.Config({
            onSale: 1e24, end: END, ticks: 4096, ticksPerDoubling: 128, priceUnit: uint256(1e11) / 128, minBidDivisor: 0
        });
        harness.open(config);
        eth = bound(eth, 0, 1e24);
        // Half the amounts are whole gwei.
        if (tick % 2 == 0) eth -= eth % GWEI;
        tick = bound(tick, 0, 4095);
        vm.deal(address(this), eth);
        if (eth % GWEI != 0) {
            vm.expectRevert(TickAuction.BadAmount.selector);
            harness.bid{ value: eth }(tick, 1);
        } else if (eth == 0) {
            vm.expectRevert(TickAuction.BidTooSmall.selector);
            harness.bid{ value: eth }(tick, 1);
        } else {
            harness.bid{ value: eth }(tick, 1);
            assertEq(harness.bidOf(address(this), tick, 1), eth);
            (uint256 onTick, uint256 onGroup,,) = harness.sums(tick, 1);
            assertEq(onTick, eth);
            assertEq(onGroup, eth);
        }
    }

    /* ================================================= THE RUN ================================================= */

    /// @param low Lowest tick of the window the bids sit in.
    /// @param width Ticks in the window.
    /// @param coverTick The bids are sized around the ETH that buys the whole amount at this tick.
    function _run(uint256 seed, uint256 low, uint256 width, uint256 coverTick) internal returns (TickAuction.Outcome) {
        harness.open(config);
        tickEth = new uint256[](config.ticks);
        groupEth = new uint256[]((config.ticks + 63) / 64);
        for (uint256 token = 0; token < TOKENS; ++token) {
            tokenTickEth[token] = new uint256[](config.ticks);
        }

        _placeBids(seed, low, width, coverTick);
        _checkSums();

        vm.warp(END);
        (uint256 raised, uint256 sold) = harness.settle();
        Clearing memory expected = _clear();
        assertEq(raised, expected.raised, "raised as returned");
        assertEq(sold, expected.sold, "sold as returned");
        _checkClearing(expected);

        uint256[] memory bought = new uint256[](TOKENS);
        uint256 boughtInAll;
        for (uint256 token = 0; token < TOKENS; ++token) {
            bought[token] = _bought(expected, token);
            boughtInAll += bought[token];
            assertEq(harness.bought(token), bought[token], "bought");
        }

        (uint256 kept, uint256 onCut) = _claimAll(seed, expected);

        // Closing the bids changes nothing in what a token bought.
        for (uint256 token = 0; token < TOKENS; ++token) {
            assertEq(harness.bought(token), bought[token], "bought after the claims");
            assertLe(harness.tokensOutOf(token), bought[token], "claims of a token above what it bought");
        }
        _checkTotals(expected, kept, onCut, boughtInAll);
        return expected.outcome;
    }

    function _placeBids(uint256 seed, uint256 low, uint256 width, uint256 coverTick) internal {
        uint256 count = _draw(seed, "bids", MAX_BIDS + 1);
        // Bids are sized around a share of the ETH that buys the whole amount at `coverTick`, so that books
        // come out short, about right and far too rich.
        uint256 cover = config.onSale * _price(coverTick) / ONE + 1;
        uint256 scale = 1 + _draw(seed, "scale", 3 * (count + 1));

        for (uint256 i = 0; i < count; ++i) {
            uint256 word = _bidWord(seed, i);
            address bidder = vm.addr(1 + (word % BIDDERS));
            uint256 token = (word >> 8) % TOKENS;
            // One bid in sixteen lands anywhere on the ladder.
            uint256 tick = (word >> 16) % 16 == 0 ? (word >> 24) % config.ticks : low + (word >> 24) % width;
            uint256 eth = _wholeGwei(bound(word >> 128, 1, 2 * cover / scale + 1));
            uint256 minimum = _minimum(tick);
            if (eth < minimum) eth = minimum;
            if (groupEth[tick >> 6] + eth > TickAuction.MAX_GWEI * GWEI) continue;

            vm.deal(bidder, eth);
            vm.prank(bidder);
            harness.bid{ value: eth }(tick, token);

            tickEth[tick] += eth;
            groupEth[tick >> 6] += eth;
            tokenTickEth[token][tick] += eth;
            totalIn += eth;
            bytes32 key = keccak256(abi.encode(bidder, tick, token));
            if (positionOf[key] == 0) {
                positions.push(Position(bidder, tick, token, eth));
                positionOf[key] = positions.length;
            } else {
                positions[positionOf[key] - 1].paid += eth;
            }
        }
        assertEq(address(harness).balance, totalIn, "ETH taken");
    }

    /// @dev The sums the library keeps, against the book, on every tick that holds a bid.
    function _checkSums() internal view {
        uint256 top;
        for (uint256 i = 0; i < positions.length; ++i) {
            Position memory p = positions[i];
            if (p.tick + 1 > top) top = p.tick + 1;
            assertEq(harness.bidOf(p.bidder, p.tick, p.token), p.paid, "bid");

            uint256 groupStart = (p.tick >> 6) << 6;
            uint256 groupEnd = groupStart + 64 < config.ticks ? groupStart + 64 : config.ticks;
            uint256 tokenGroupEth;
            for (uint256 tick = groupStart; tick < groupEnd; ++tick) {
                tokenGroupEth += tokenTickEth[p.token][tick];
            }
            (uint256 gotTick, uint256 gotGroup, uint256 gotTokenTick, uint256 gotTokenGroup) =
                harness.sums(p.tick, p.token);
            assertEq(gotTick, tickEth[p.tick], "tick sum");
            assertEq(gotGroup, groupEth[p.tick >> 6], "group sum");
            assertEq(gotTokenTick, tokenTickEth[p.token][p.tick], "token tick sum");
            assertEq(gotTokenGroup, tokenGroupEth, "token group sum");
        }
        (,, uint256 topTick,,) = harness.header();
        assertEq(topTick, top, "top tick");
    }

    function _checkClearing(Clearing memory expected) internal view {
        assertEq(uint256(harness.outcome()), uint256(expected.outcome), "outcome");
        assertEq(harness.raised(), expected.raised, "raised");
        (uint256 cut, uint256 above, uint256 onCut) = harness.clearing();
        assertEq(cut, expected.cut, "clearing tick");
        assertEq(above, expected.above, "ETH above the clearing tick");
        assertEq(onCut, expected.onCut, "ETH on the clearing tick");
    }

    /// @dev Closes every bid, in an order of its own and by a stranger, and holds each against the recomputation.
    /// @return kept ETH the bids left behind
    /// @return onCut bids on the clearing tick of a sale that cut there
    function _claimAll(uint256 seed, Clearing memory expected) internal returns (uint256 kept, uint256 onCut) {
        uint256 count = positions.length;
        uint256 offset = count == 0 ? 0 : _draw(seed, "offset", count);
        for (uint256 i = 0; i < count; ++i) {
            Position memory p = positions[(i + offset) % count];
            (uint256 spent, uint256 stays) = _split(expected, p.tick, p.paid);
            uint256 tokens = spent == 0 ? 0 : spent * expected.priceDenominator / expected.priceNumerator;
            if (expected.outcome == TickAuction.Outcome.Cut && p.tick == expected.cut) ++onCut;

            uint256 balanceBefore = p.bidder.balance;
            vm.prank(address(0xBEEF));
            (uint256 gotTokens, uint256 refund) = harness.claim(p.bidder, p.tick, p.token);
            assertEq(gotTokens, tokens, "tokens of a bid");
            assertEq(refund, p.paid - stays, "refund of a bid");
            assertEq(p.bidder.balance - balanceBefore, refund, "ETH back");
            assertEq(harness.bidOf(p.bidder, p.tick, p.token), 0, "bid left open");
            kept += stays;
        }
    }

    function _checkTotals(Clearing memory expected, uint256 kept, uint256 onCut, uint256 boughtInAll) internal view {
        // ETH: what is left is what the bids kept in, it covers what was raised, and the surplus is a wei per
        // bid on the clearing tick at most.
        assertEq(address(harness).balance, kept, "ETH left");
        assertEq(harness.refunded(), totalIn - kept, "ETH sent back");
        assertGe(kept, expected.raised, "ETH left below what was raised");
        assertLe(kept - expected.raised, onCut, "more than a wei kept per bid on the clearing tick");

        // Tokens: never more than was sold, and that never more than the amount. A sale that clears on the
        // ladder sells everything, a short one less. What the tokens bought adds up to what was sold, short of
        // what the roundings lose: a wei of ETH per token on the clearing tick and one for the whole amount,
        // each worth 1 / price in tokens, and a token wei per token.
        assertLe(harness.tokensOut(), boughtInAll, "claims above what the tokens bought");
        assertLe(boughtInAll, expected.sold, "the tokens bought more than was sold");
        if (expected.outcome == TickAuction.Outcome.Empty) {
            assertEq(expected.sold, 0, "sold without a bid");
        } else if (expected.outcome == TickAuction.Outcome.Short) {
            assertLt(expected.sold, config.onSale, "a short sale sold everything");
            assertLt(expected.sold - boughtInAll, TOKENS, "left unsold");
        } else {
            assertEq(expected.sold, config.onSale, "a sale on the ladder left tokens unsold");
            uint256 tokensPerWei = expected.priceDenominator / expected.priceNumerator + 1;
            assertLe(config.onSale - boughtInAll, (TOKENS + 1) * tokensPerWei + TOKENS, "left unsold");
        }
    }

    /* ========================================= THE PLAIN RECOMPUTATION ========================================= */

    /// @dev Walks every tick from the top with a running total. The first tick whose total buys the whole amount at its
    ///      own price is the clearing tick, and every tick below it has to pass the same test.
    function _clear() internal view returns (Clearing memory c) {
        if (totalIn == 0) {
            c.outcome = TickAuction.Outcome.Empty;
            return c;
        }
        uint256 onSale = config.onSale;
        uint256 total;
        bool found;
        for (uint256 tick = config.ticks; tick != 0;) {
            --tick;
            total += tickEth[tick];
            bool passes = total * ONE >= onSale * _price(tick);
            if (passes && !found) {
                found = true;
                c.cut = tick;
                c.above = total - tickEth[tick];
            }
            if (found) assertTrue(passes, "a tick below the clearing tick does not pass");
        }

        if (!found) {
            // Not even the lowest tick is covered: every bid is filled at its price.
            c.outcome = TickAuction.Outcome.Short;
            c.above = totalIn;
            c.priceNumerator = _price(0);
            c.priceDenominator = ONE;
            c.raised = totalIn;
            c.sold = totalIn * ONE / _price(0);
            return c;
        }
        c.sold = onSale;
        uint256 need = onSale * _price(c.cut) / ONE;
        if (c.above >= need) {
            c.outcome = TickAuction.Outcome.Between;
            c.priceNumerator = c.above;
            c.priceDenominator = onSale;
            c.raised = c.above;
        } else {
            c.outcome = TickAuction.Outcome.Cut;
            c.priceNumerator = _price(c.cut);
            c.priceDenominator = ONE;
            c.onCut = tickEth[c.cut];
            c.spentOnCut = need - c.above;
            c.raised = need;
        }
    }

    /// @dev What a bid of `paid` on `tick` spends on tokens, and what it leaves in the auction.
    function _split(Clearing memory c, uint256 tick, uint256 paid)
        internal
        pure
        returns (uint256 spent, uint256 stays)
    {
        if (c.outcome == TickAuction.Outcome.Short) return (paid, paid);
        if (tick > c.cut) return (paid, paid);
        if (tick < c.cut || c.outcome == TickAuction.Outcome.Between) return (0, 0);
        spent = paid * c.spentOnCut / c.onCut;
        stays = paid * c.spentOnCut % c.onCut == 0 ? spent : spent + 1;
    }

    /// @dev Tokens the bids for `token` bought: its ETH above the clearing tick and its share on it, at the price.
    function _bought(Clearing memory c, uint256 token) internal view returns (uint256) {
        if (c.outcome == TickAuction.Outcome.Empty) return 0;
        uint256 spent;
        for (uint256 tick = 0; tick < config.ticks; ++tick) {
            uint256 eth = tokenTickEth[token][tick];
            if (eth == 0) continue;
            if (c.outcome == TickAuction.Outcome.Short || tick > c.cut) {
                spent += eth;
            } else if (c.outcome == TickAuction.Outcome.Cut && tick == c.cut) {
                spent += eth * c.spentOnCut / c.onCut;
            }
        }
        return spent * c.priceDenominator / c.priceNumerator;
    }

    function _price(uint256 tick) internal view returns (uint256) {
        uint256 perDoubling = config.ticksPerDoubling;
        return config.priceUnit * ((perDoubling + tick % perDoubling) * 2 ** (tick / perDoubling));
    }

    /// @dev Smallest bid the auction takes on `tick`.
    function _minimum(uint256 tick) internal view returns (uint256) {
        if (config.minBidDivisor == 0) return GWEI;
        uint256 minBuy = config.onSale / config.minBidDivisor;
        uint256 minimum = _wholeGwei((minBuy * _price(tick) + ONE - 1) / ONE);
        return minimum == 0 ? GWEI : minimum;
    }

    /// @dev `eth` rounded up to whole gwei.
    function _wholeGwei(uint256 eth) internal pure returns (uint256) {
        return (eth + GWEI - 1) / GWEI * GWEI;
    }
    /* =============================================== RANDOMNESS ================================================ */

    function _word(uint256 seed, bytes32 salt) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(seed, salt)));
    }

    function _bidWord(uint256 seed, uint256 index) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(seed, "bid", index)));
    }

    /// @dev A number below `range`.
    function _draw(uint256 seed, bytes32 salt, uint256 range) internal pure returns (uint256) {
        return _word(seed, salt) % range;
    }
}
