// SPDX-License-Identifier: MIT
pragma solidity ^0.8.35;

import { CommonBase } from "forge-std/Base.sol";
import { StdUtils } from "forge-std/StdUtils.sol";
import { StdCheats } from "forge-std/StdCheats.sol";

import { TickAuctionHarness } from "../../unit/TickAuction.harness.sol";

/// @notice Handler for stateful fuzzing of one auction on the full ladder: bids from a few actors for a few
///         tokens, the settle, and claims in any order and by anyone.
/// @dev    The invariant runner picks random functions from this contract. Every action guards its own
///         preconditions and no-ops instead of reverting, so the suite can run with `fail_on_revert = true`.
///         A run is 15 calls by default, so an action works in batches: a handful of bids, the settle with
///         the clock moved to the end, or a handful of claims.
///         Time is tracked in `ghostNow` and only moved via `vm.warp`: with via-ir the optimizer may cache
///         `block.timestamp`, so it is never read back after a warp.
contract TickAuctionHandler is CommonBase, StdCheats, StdUtils {
    uint256 internal constant ONE = 1e18;
    uint256 internal constant GWEI = 1 gwei;
    // Bids or claims in one call.
    uint256 internal constant MAX_BATCH = 10;
    // Per-call time advance ahead of a batch of bids. The clock stays short of the end: only the settle
    // crosses it.
    uint256 internal constant MAX_BID_DELAY = 1 hours;
    // How long after the end the settle can come.
    uint256 internal constant MAX_SETTLE_DELAY = 3 days;
    // With fewer bids than this the settle mostly waits, so that a short run is not spent on an empty sale.
    uint256 internal constant MIN_BIDS_TO_SETTLE = 3;
    uint256 public constant TOKENS = 4;
    // The bids sit in this window of the ladder, with a stray one anywhere now and then. A poor book sits in a
    // window of the same width at the bottom of the ladder instead.
    uint256 public constant WINDOW_LOW = 2000;
    uint256 public constant WINDOW_WIDTH = 24;

    struct Position {
        address bidder;
        uint256 tick;
        uint256 token;
        bool closed;
    }

    TickAuctionHarness public immutable HARNESS;
    uint256 public immutable END;
    uint256 public immutable TICKS;
    uint256 public immutable ON_SALE;
    // ETH that buys the whole amount in the middle of the window. Bids are a share of it.
    uint256 public immutable COVER;

    // Bidders and claimers the handler pranks as.
    address[] internal actors;
    // One entry per bidder, tick and token that holds a bid.
    Position[] internal positions;
    mapping(bytes32 key => uint256 indexPlusOne) internal positionOf;

    // Ghost variables, observable from invariants.
    uint256 public ghostNow;
    uint256 public ghostBidsPlaced;
    uint256 public ghostClaimsPerformed;
    uint256 public ghostTotalIn;
    uint256 public ghostOpenPositions;
    bool public ghostSettled;
    // One book in four is poor: its bids are close to the smallest the auction takes, so the ETH does not buy
    // the amount even at the lowest tick. Decided by the first batch of bids.
    bool public ghostPoor;
    // The tick and token of the last bid, and what the book holds on them.
    uint256 public ghostLastTick;
    uint256 public ghostLastToken;
    mapping(uint256 tick => uint256) public ghostTickEth;
    mapping(uint256 group => uint256) public ghostGroupEth;
    mapping(uint256 token => mapping(uint256 tick => uint256)) public ghostTokenTickEth;
    mapping(uint256 token => mapping(uint256 group => uint256)) public ghostTokenGroupEth;
    // ETH each bidder still has on a tick for a token.
    mapping(bytes32 key => uint256) public ghostOpenBid;
    // What each token bought, read right after the settle.
    mapping(uint256 token => uint256) public ghostBought;
    // Set when a bid or a claim left a neighbour in the same storage word with the wrong amount.
    bool public ghostNeighbourTouched;
    // Set when the sums a bid went into did not hold what was bid there.
    bool public ghostSumsWrong;

    constructor(TickAuctionHarness harness_, address[] memory actors_, uint256 start) {
        HARNESS = harness_;
        actors = actors_;
        ghostNow = start;
        (uint256 end, uint256 ticks,,, uint256 onSale) = harness_.header();
        END = end;
        TICKS = ticks;
        ON_SALE = onSale;
        COVER = onSale * harness_.priceOf(WINDOW_LOW + WINDOW_WIDTH / 2) / ONE;
    }

    function positionCount() external view returns (uint256) {
        return positions.length;
    }

    /// @notice Place a batch of bids as random actors, for random tokens, on random ticks. No-ops once the
    ///         auction is settled.
    /// @dev    Time moves a little ahead of every batch while the end is more than MAX_BID_DELAY away.
    function bid(uint256 countSeed, uint256 delaySeed, uint256 bookSeed) external {
        if (ghostSettled) return;
        if (positions.length == 0) ghostPoor = bookSeed % 4 == 0;
        if (ghostNow + MAX_BID_DELAY < END) {
            ghostNow += bound(delaySeed, 1, MAX_BID_DELAY);
            vm.warp(ghostNow);
        }

        uint256 count = bound(countSeed, 1, MAX_BATCH);
        for (uint256 i = 0; i < count; ++i) {
            _placeRandomBid(uint256(keccak256(abi.encode(bookSeed, i))));
        }
    }

    /// @notice Move the clock to the end, or up to MAX_SETTLE_DELAY past it, and settle. No-ops once settled,
    ///         and seven times in eight while the book holds fewer than MIN_BIDS_TO_SETTLE bids.
    function settle(uint256 delaySeed, uint256 earlySeed) external {
        if (ghostSettled) return;
        if (positions.length < MIN_BIDS_TO_SETTLE && earlySeed % 8 != 0) return;

        ghostNow = END + bound(delaySeed, 0, MAX_SETTLE_DELAY);
        vm.warp(ghostNow);
        HARNESS.settle();

        ghostSettled = true;
        for (uint256 token = 0; token < TOKENS; ++token) {
            ghostBought[token] = HARNESS.bought(token);
        }
    }

    /// @notice Close a batch of the open bids as a random actor, who need not be the bidder. One time in four
    ///         the batch is every open bid. No-ops before the settle and once every bid is closed.
    function claim(uint256 countSeed, uint256 positionSeed, uint256 actorSeed) external {
        if (!ghostSettled) return;
        uint256 count = countSeed % 4 == 0 ? positions.length : bound(countSeed, 1, MAX_BATCH);
        address caller = actors[bound(actorSeed, 0, actors.length - 1)];

        for (uint256 i = 0; i < count && ghostOpenPositions != 0; ++i) {
            _closeRandomBid(uint256(keccak256(abi.encode(positionSeed, i))), caller);
        }
    }

    /// @dev Places one bid from a bidder, for a token, on a tick and of a size picked by `roll`.
    function _placeRandomBid(uint256 roll) internal {
        address bidder = actors[roll % actors.length];
        uint256 token = (roll >> 8) % TOKENS;
        uint256 tick = (roll >> 24) % WINDOW_WIDTH;
        if (!ghostPoor) tick = (roll >> 16) % 16 == 0 ? (roll >> 24) % TICKS : WINDOW_LOW + tick;
        // The smallest bid buys a millionth of the amount at its own tick, in whole gwei. In a poor book every
        // bid is a few times that. Otherwise the sizes spread from there up to a quarter of what covers the
        // sale, so some books settle inside the window and some below it.
        uint256 minimum = (ON_SALE / 1_000_000 * HARNESS.priceOf(tick) + ONE - 1) / ONE;
        minimum = (minimum + GWEI - 1) / GWEI * GWEI;
        uint256 eth;
        if (ghostPoor) {
            eth = minimum * (1 + (roll >> 40) % 3);
        } else {
            eth = minimum << ((roll >> 40) % 20);
            uint256 most = COVER / 4 / GWEI * GWEI;
            if (most < minimum) most = minimum;
            if (eth > most) eth = most;
        }

        vm.deal(bidder, eth);
        vm.prank(bidder);
        HARNESS.bid{ value: eth }(tick, token);

        ++ghostBidsPlaced;
        ghostTotalIn += eth;
        ghostTickEth[tick] += eth;
        ghostGroupEth[tick >> 6] += eth;
        ghostTokenTickEth[token][tick] += eth;
        ghostTokenGroupEth[token][tick >> 6] += eth;
        ghostLastTick = tick;
        ghostLastToken = token;
        bytes32 key = _key(bidder, tick, token);
        ghostOpenBid[key] += eth;
        if (positionOf[key] == 0) {
            positions.push(Position(bidder, tick, token, false));
            positionOf[key] = positions.length;
            ++ghostOpenPositions;
        }
        _checkSums(tick, token);
        _checkWord(bidder, tick, token);
    }

    /// @dev Closes the open bid `roll` lands on, or the next open one after it, called by `caller`.
    function _closeRandomBid(uint256 roll, address caller) internal {
        uint256 count = positions.length;
        uint256 index = roll % count;
        while (positions[index].closed) index = (index + 1) % count;
        Position storage position = positions[index];

        vm.prank(caller);
        HARNESS.claim(position.bidder, position.tick, position.token);

        ++ghostClaimsPerformed;
        position.closed = true;
        --ghostOpenPositions;
        ghostOpenBid[_key(position.bidder, position.tick, position.token)] = 0;
        _checkWord(position.bidder, position.tick, position.token);
    }

    function _key(address bidder, uint256 tick, uint256 token) internal pure returns (bytes32) {
        return keccak256(abi.encode(bidder, tick, token));
    }

    /// @dev The four sums a bid on `tick` for `token` goes into hold what was bid there.
    function _checkSums(uint256 tick, uint256 token) internal {
        (uint256 tickEth, uint256 groupEth, uint256 tokenTickEth, uint256 tokenGroupEth) = HARNESS.sums(tick, token);
        bool same = tickEth == ghostTickEth[tick] && groupEth == ghostGroupEth[tick >> 6]
            && tokenTickEth == ghostTokenTickEth[token][tick] && tokenGroupEth == ghostTokenGroupEth[token][tick >> 6];
        if (!same) ghostSumsWrong = true;
    }

    /// @dev The four ticks that share a storage word with `tick` still hold what the bidder has open on them.
    function _checkWord(address bidder, uint256 tick, uint256 token) internal {
        uint256 first = tick - tick % 4;
        for (uint256 t = first; t < first + 4; ++t) {
            if (HARNESS.bidOf(bidder, t, token) != ghostOpenBid[_key(bidder, t, token)]) ghostNeighbourTouched = true;
        }
    }
}
