// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

/// @notice Single-price auction of one amount of tokens against ETH, on a ladder of price ticks.
///         A bid puts in ETH, names the highest price it accepts as a tick, and picks the token it buys by id.
///         All winners pay the same price: bids above the clearing tick spend all their ETH, bids on it share
///         what is left pro rata, bids below get their ETH back. The lowest tick is the lowest price: if the
///         ETH does not buy the whole amount even there, every bid is filled at that price and the rest of
///         the amount stays unsold.
/// @dev    The library only keeps the books. The contract using it holds the ETH, decides which token ids it
///         accepts, pays the refunds and hands out the tokens.
///         ETH is summed per tick and per group of 64 ticks, for all tokens and per token, in gwei, four sums
///         to a storage word. Settle reads at most 16 + 16 words, however many tokens were bid for.
library TickAuction {
    /// @dev A group is 2^GROUP_SHIFT ticks.
    uint256 internal constant GROUP_SHIFT = 6;
    /// @dev 64 groups.
    uint256 internal constant MAX_TICKS = 4096;
    /// @dev Token wei in one token. Prices are ETH wei for this many.
    uint256 internal constant ONE = 1e18;
    /// @dev Bids are whole multiples of this.
    uint256 internal constant GWEI = 1 gwei;
    /// @dev Most gwei a group of ticks can hold: a sum is 64 bits wide.
    uint256 internal constant MAX_GWEI = type(uint64).max;

    enum Outcome {
        Open, // not settled yet
        Empty, // settled without a bid
        Short, // the ETH does not buy the amount even at the lowest tick: every bid is filled there
        Between, // the bids above the clearing tick buy everything, the tick itself gets nothing
        Cut // the bids on the clearing tick are filled in part
    }

    struct Config {
        // Tokens for sale, in wei. Below 2^96.
        uint256 onSale;
        // Bids are taken before this time, settle from it on.
        uint256 end;
        // Number of ticks, up to MAX_TICKS.
        uint256 ticks;
        // Ticks in which the price doubles, a power of two. 128 gives steps of 0.4% to 0.8%.
        uint256 ticksPerDoubling;
        // ETH wei per token that one notch of the ladder is worth. The lowest tick costs ticksPerDoubling of them.
        uint256 priceUnit;
        // A bid has to buy at least onSale / minBidDivisor at the price of its own tick. Zero for no minimum.
        uint256 minBidDivisor;
    }

    struct Auction {
        // First slot: all a bid reads.
        uint48 end;
        uint16 ticks;
        // Highest tick that holds a bid, plus one.
        uint16 topTick;
        uint8 doublingShift;
        uint64 priceUnit;
        uint96 minBuy;
        // Second slot: the amount, and what settle found.
        uint96 onSale;
        Outcome outcome;
        // Clearing tick, for Between and Cut.
        uint16 cut;
        // Gwei bid above the clearing tick. For Short, all of it.
        uint72 above;
        // Gwei bid on the clearing tick, for Cut.
        uint64 onCut;
        // Gwei per tick and per group, four to a word, for all tokens together and per token.
        mapping(uint256 word => uint256) tickEth;
        mapping(uint256 word => uint256) groupEth;
        mapping(uint256 token => mapping(uint256 word => uint256)) tokenTickEth;
        mapping(uint256 token => mapping(uint256 word => uint256)) tokenGroupEth;
        // Gwei of one bidder for one token, per tick, four ticks to a word.
        mapping(address bidder => mapping(uint256 token => mapping(uint256 word => uint256))) bids;
    }

    error BadConfig();
    error AlreadyOpen();
    error Closed();
    error TooEarly();
    error BadTick();
    error BadAmount();
    error BidTooSmall();
    error GroupFull();
    error AlreadySettled();
    error NotSettled();
    error NothingToClaim();

    /* ================================================== SETUP ================================================== */

    /// @notice Opens the auction. Once per Auction.
    function open(Auction storage auction, Config memory config) internal {
        if (auction.end != 0) revert AlreadyOpen();
        if (config.end <= block.timestamp || config.end > type(uint48).max) revert BadConfig();
        if (config.onSale == 0 || config.onSale > type(uint96).max) revert BadConfig();
        if (config.ticks == 0 || config.ticks > MAX_TICKS) revert BadConfig();
        uint256 perDoubling = config.ticksPerDoubling;
        if (perDoubling == 0 || perDoubling > MAX_TICKS || perDoubling & (perDoubling - 1) != 0) revert BadConfig();
        if (config.priceUnit == 0 || config.priceUnit > type(uint64).max) revert BadConfig();

        uint256 doublingShift;
        while (1 << doublingShift < perDoubling) ++doublingShift;
        // The highest price has to fit 128 bits.
        uint256 doublings = (config.ticks - 1) >> doublingShift;
        if (doublings > 100) revert BadConfig();
        if ((config.priceUnit * (2 * perDoubling)) << doublings > type(uint128).max) revert BadConfig();
        // The amount has to be worth a wei at the lowest tick, or a clearing price could come out as zero.
        if (config.onSale * (config.priceUnit * perDoubling) < ONE) revert BadConfig();

        // Every value was checked against its type above.
        // forge-lint: disable-start(unsafe-typecast)
        auction.end = uint48(config.end);
        auction.ticks = uint16(config.ticks);
        auction.doublingShift = uint8(doublingShift);
        auction.priceUnit = uint64(config.priceUnit);
        auction.minBuy = config.minBidDivisor == 0 ? 0 : uint96(config.onSale / config.minBidDivisor);
        auction.onSale = uint96(config.onSale);
        // forge-lint: disable-end(unsafe-typecast)
    }

    /// @notice Price of a tick, in ETH wei per token.
    /// @dev The price doubles every 2^doublingShift ticks and rises in equal steps in between.
    function priceOf(Auction storage auction, uint256 tick) internal view returns (uint256) {
        if (tick >= auction.ticks) revert BadTick();
        return _priceOf(auction.priceUnit, auction.doublingShift, tick);
    }

    /// @notice ETH a bidder has on a tick for a token, until it is claimed.
    function bidOf(Auction storage auction, address bidder, uint256 tick, uint256 token)
        internal
        view
        returns (uint256)
    {
        return _sum(auction.bids[bidder][token][tick >> 2], tick) * GWEI;
    }

    /* =================================================== BID =================================================== */

    /// @notice Books `eth` of `bidder` for `token`, at up to the price of `tick`. A further bid of the same
    ///         bidder on the same tick and token adds to it. Bids cannot be taken back.
    /// @dev The caller holds the ETH. `eth` has to be whole gwei. `token` is not checked here.
    function bid(Auction storage auction, address bidder, uint256 tick, uint256 token, uint256 eth) internal {
        if (block.timestamp >= auction.end) revert Closed();
        if (tick >= auction.ticks) revert BadTick();
        uint256 top = auction.topTick;
        // Nothing below overflows: once the amount fits 64 bits the ETH is below 2^94, and a price fits 128.
        unchecked {
            if (eth % GWEI != 0) revert BadAmount();
            uint256 amount = eth / GWEI;
            if (amount > MAX_GWEI) revert GroupFull();
            uint256 price = _priceOf(auction.priceUnit, auction.doublingShift, tick);
            if (eth == 0 || eth * ONE < uint256(auction.minBuy) * price) revert BidTooSmall();

            uint256 tickWord = tick >> 2;
            uint256 tickShift = (tick & 3) << 6;
            uint256 groupWord = tick >> (GROUP_SHIFT + 2);
            uint256 groupShift = ((tick >> GROUP_SHIFT) & 3) << 6;
            uint256 groups = auction.groupEth[groupWord];
            if (((groups >> groupShift) & MAX_GWEI) + amount > MAX_GWEI) revert GroupFull();
            // The group's sum still fits its 64 bits, and every other sum written here is a part of it.
            auction.groupEth[groupWord] = groups + (amount << groupShift);
            auction.tickEth[tickWord] += amount << tickShift;
            auction.tokenTickEth[token][tickWord] += amount << tickShift;
            auction.tokenGroupEth[token][groupWord] += amount << groupShift;
            auction.bids[bidder][token][tickWord] += amount << tickShift;
            // forge-lint: disable-next-line(unsafe-typecast)
            if (tick >= top) auction.topTick = uint16(tick + 1);
        }
    }

    /* ================================================= SETTLE ================================================== */

    /// @notice Finds the clearing price. Once, from the end time on.
    /// @dev The clearing tick is the highest one where the ETH bid at that tick or above buys the whole
    ///      amount at the tick's price. That holds for every tick below it too, so the search goes down the
    ///      group sums until a group passes the test at its lowest tick, and then down that group's ticks.
    /// @return raised The ETH the sale brought in. The rest of the ETH taken goes back to the bidders.
    /// @return sold The tokens the sale gave out: the whole amount, or what the ETH buys at the lowest tick
    ///         when that is less.
    function settle(Auction storage auction) internal returns (uint256 raised, uint256 sold) {
        uint256 end = auction.end;
        // An auction that was never opened has no end time.
        if (end == 0 || block.timestamp < end) revert TooEarly();
        if (auction.outcome != Outcome.Open) revert AlreadySettled();

        uint256 top = auction.topTick;
        if (top == 0) {
            auction.outcome = Outcome.Empty;
            return (0, 0);
        }

        uint256 onSale = auction.onSale;
        uint256 priceUnit = auction.priceUnit;
        uint256 doublingShift = auction.doublingShift;
        // Until a group passes, the ETH does not buy the amount even at the lowest tick.
        Outcome outcome = Outcome.Short;
        uint256 cut;
        uint256 above;
        uint256 onCut;
        // Nothing here overflows: 64 groups hold less than 2^70 gwei, and the amount times a price fits 224 bits.
        unchecked {
            // ETH wei that buy the amount at one notch of the ladder, times ONE.
            uint256 rate = onSale * priceUnit;
            uint256 group;
            bool found;
            (group, above,, found) =
                _search(auction.groupEth, ((top - 1) >> GROUP_SHIFT) + 1, 0, GROUP_SHIFT, rate, doublingShift);
            raised = above * GWEI;
            if (!found) {
                // Every bid is filled at the lowest tick's price, and the rest of the amount is not sold.
                sold = raised * ONE / _priceOf(priceUnit, doublingShift, 0);
            } else {
                sold = onSale;
                uint256 stop = (group + 1) << GROUP_SHIFT;
                uint256 here;
                (cut, above, here,) = _search(auction.tickEth, stop < top ? stop : top, above, 0, rate, doublingShift);
                // ETH that buys the whole amount at the clearing tick's price. At least a wei, see open.
                uint256 need = onSale * _priceOf(priceUnit, doublingShift, cut) / ONE;
                raised = above * GWEI;
                if (raised >= need) {
                    // The price lands between this tick and the next one up, where the ETH above buys exactly
                    // the amount.
                    outcome = Outcome.Between;
                } else {
                    outcome = Outcome.Cut;
                    onCut = here;
                    raised = need;
                }
            }
        }
        // forge-lint: disable-start(unsafe-typecast)
        auction.outcome = outcome;
        auction.cut = uint16(cut);
        auction.above = uint72(above);
        auction.onCut = uint64(onCut);
        // forge-lint: disable-end(unsafe-typecast)
    }

    /* ================================================= BOUGHT ================================================== */

    /// @notice Tokens sold to the bids for `token`.
    /// @dev Never less than what the claims for that token add up to: here the rounding is done once for
    ///      the token, in the claims once per bid. Reads the token's ticks of the clearing tick's group and a
    ///      sum for every group above, 16 + 16 words at most.
    function bought(Auction storage auction, uint256 token) internal view returns (uint256) {
        Outcome outcome = auction.outcome;
        if (outcome == Outcome.Open) revert NotSettled();
        if (outcome == Outcome.Empty) return 0;

        uint256 top = auction.topTick;
        uint256 cut = auction.cut;
        // Gwei the token's bids spend in full: on the ticks above the clearing tick in its group, and in the
        // groups above. For Short, in all groups.
        uint256 full;
        uint256 group;
        if (outcome != Outcome.Short) {
            group = (cut >> GROUP_SHIFT) + 1;
            uint256 stop = group << GROUP_SHIFT;
            full = _add(auction.tokenTickEth[token], cut + 1, stop < top ? stop : top);
        }
        full += _add(auction.tokenGroupEth[token], group, ((top - 1) >> GROUP_SHIFT) + 1);

        // Same ETH over the same price as in claim.
        uint256 onSale = auction.onSale;
        uint256 above = auction.above;
        // The gwei cancel out.
        if (outcome == Outcome.Between) return full * onSale / above;
        // For Short the clearing tick is the lowest one.
        uint256 price = _priceOf(auction.priceUnit, auction.doublingShift, cut);
        if (outcome == Outcome.Short) return full * (GWEI * ONE) / price;
        uint256 share = _sum(auction.tokenTickEth[token][cut >> 2], cut);
        // The share on the clearing tick is rounded first, the tokens it buys after: both down.
        // forge-lint: disable-next-line(divide-before-multiply)
        return (full * GWEI + share * _spentOnCut(onSale, above, price) / auction.onCut) * ONE / price;
    }

    /* ================================================== CLAIM ================================================== */

    /// @notice Closes one bid and tells what it gets: the tokens it bought and the ETH it did not spend.
    ///         Paying them out is up to the caller, to the bidder whoever asked.
    /// @return tokens What the bid bought, in token wei.
    /// @return refund ETH that goes back to the bidder.
    function claim(Auction storage auction, address bidder, uint256 tick, uint256 token)
        internal
        returns (uint256 tokens, uint256 refund)
    {
        Outcome outcome = auction.outcome;
        if (outcome == Outcome.Open) revert NotSettled();
        uint256 cut = auction.cut;
        uint256 onSale = auction.onSale;
        uint256 above = auction.above;
        uint256 onCut = auction.onCut;

        mapping(uint256 word => uint256) storage words = auction.bids[bidder][token];
        uint256 word = words[tick >> 2];
        uint256 shift = (tick & 3) << 6;
        uint256 paid = (word >> shift) & MAX_GWEI;
        if (paid == 0) revert NothingToClaim();
        words[tick >> 2] = word & ~(MAX_GWEI << shift);

        if (outcome == Outcome.Between && tick > cut) {
            // All of it is spent, at what the winners paid together for the whole amount. The gwei cancel out.
            tokens = paid * onSale / above;
        } else if (outcome == Outcome.Short || (outcome == Outcome.Cut && tick >= cut)) {
            // For Short the clearing tick is the lowest one, and every bid spends all of its ETH.
            uint256 price = _priceOf(auction.priceUnit, auction.doublingShift, cut);
            uint256 spent = paid * GWEI;
            if (outcome == Outcome.Cut && tick == cut) {
                // The share is rounded down for the tokens and up for the ETH that stays, so what the claims
                // leave behind never adds up to less than what settle returned.
                uint256 scaled = paid * _spentOnCut(onSale, above, price);
                spent = scaled / onCut;
                refund = paid * GWEI - (scaled % onCut == 0 ? spent : spent + 1);
            }
            // forge-lint: disable-next-line(divide-before-multiply)
            tokens = spent * ONE / price;
        } else {
            refund = paid * GWEI;
        }
    }

    /* ================================================ INTERNAL ================================================= */

    /// @dev Price of a tick on the ladder, in notches.
    function _notches(uint256 doublingShift, uint256 tick) private pure returns (uint256) {
        unchecked {
            uint256 perDoubling = 1 << doublingShift;
            return (perDoubling + (tick & (perDoubling - 1))) << (tick >> doublingShift);
        }
    }

    /// @dev For a tick on the ladder. Fits 128 bits, see open.
    function _priceOf(uint256 priceUnit, uint256 doublingShift, uint256 tick) private pure returns (uint256) {
        unchecked {
            return priceUnit * _notches(doublingShift, tick);
        }
    }

    /// @dev Goes down the sums below index `end` for the first one that, added to `above`, buys the amount at
    ///      the price of its lowest tick. A word of four that fails the test with its total at its own lowest
    ///      tick holds no such sum and is skipped whole.
    /// @param shift Ticks to a sum, as a shift: GROUP_SHIFT for groups, zero for ticks.
    /// @return index The sum that passed.
    /// @return aboveIt Gwei above that sum, or all of it if none passed.
    /// @return here Gwei of that sum.
    function _search(
        mapping(uint256 word => uint256) storage words,
        uint256 end,
        uint256 above,
        uint256 shift,
        uint256 rate,
        uint256 doublingShift
    ) private view returns (uint256 index, uint256 aboveIt, uint256 here, bool found) {
        unchecked {
            while (end != 0) {
                uint256 first = (end - 1) & ~uint256(3);
                uint256 word = words[first >> 2];
                uint256 total = _total(word);
                if ((above + total) * (GWEI * ONE) >= rate * _notches(doublingShift, first << shift)) {
                    // One of the four passes, the lowest at the latest.
                    while (true) {
                        --end;
                        here = _sum(word, end);
                        if ((above + here) * (GWEI * ONE) >= rate * _notches(doublingShift, end << shift)) {
                            return (end, above, here, true);
                        }
                        above += here;
                    }
                }
                above += total;
                end = first;
            }
            return (0, above, 0, false);
        }
    }

    /// @dev The four sums of a word, added up.
    function _total(uint256 word) private pure returns (uint256) {
        unchecked {
            return (word & MAX_GWEI) + ((word >> 64) & MAX_GWEI) + ((word >> 128) & MAX_GWEI) + (word >> 192);
        }
    }

    /// @dev The sum at `index` in its word of four.
    function _sum(uint256 word, uint256 index) private pure returns (uint256) {
        return (word >> ((index & 3) << 6)) & MAX_GWEI;
    }

    /// @dev Adds up the sums `from` to `to - 1`, a word at a time. The last word is taken whole: both callers
    ///      stop at the top of the book, where nothing is booked from `to` on. All sums stay below 2^70 together.
    function _add(mapping(uint256 word => uint256) storage words, uint256 from, uint256 to)
        private
        view
        returns (uint256 total)
    {
        unchecked {
            while (from < to) {
                // The shift drops the sums below `from`.
                total += _total(words[from >> 2] >> ((from & 3) << 6));
                from = (from | 3) + 1;
            }
        }
    }

    /// @dev For Cut: ETH wei that all the bids on the clearing tick spend together.
    function _spentOnCut(uint256 onSale, uint256 above, uint256 price) private pure returns (uint256) {
        return onSale * price / ONE - above * GWEI;
    }
}
