// SPDX-License-Identifier: MIT
pragma solidity ^0.8.35;

import { TickAuction } from "src/libraries/TickAuction.sol";

/// @notice Test harness over the auction library: the contract side of one auction, as small as it gets. It
///         takes the ETH, pays the refunds and keeps a tally of the tokens it owes instead of sending any.
///         Every token id is accepted.
contract TickAuctionHarness {
    using TickAuction for TickAuction.Auction;

    TickAuction.Auction internal auction;

    // Tokens the claims handed out, per token and bidder, per token, and in all.
    mapping(uint256 token => mapping(address bidder => uint256)) public tokensOf;
    mapping(uint256 token => uint256) public tokensOutOf;
    uint256 public tokensOut;
    // ETH the claims sent back.
    uint256 public refunded;
    // ETH the sale brought in and tokens it gave out, as settle returned them.
    uint256 public raised;
    uint256 public sold;

    function open(TickAuction.Config memory config) external {
        auction.open(config);
    }

    function bid(uint256 tick, uint256 token) external payable {
        auction.bid(msg.sender, tick, token, msg.value);
    }

    function settle() external returns (uint256, uint256) {
        (raised, sold) = auction.settle();
        return (raised, sold);
    }

    function claim(address bidder, uint256 tick, uint256 token) external returns (uint256 tokens, uint256 refund) {
        (tokens, refund) = auction.claim(bidder, tick, token);
        tokensOf[token][bidder] += tokens;
        tokensOutOf[token] += tokens;
        tokensOut += tokens;
        if (refund != 0) {
            refunded += refund;
            (bool ok,) = bidder.call{ value: refund }("");
            require(ok, "refund failed");
        }
    }
    /* ================================================== VIEWS ================================================== */

    function bought(uint256 token) external view returns (uint256) {
        return auction.bought(token);
    }

    function priceOf(uint256 tick) external view returns (uint256) {
        return auction.priceOf(tick);
    }

    function bidOf(address bidder, uint256 tick, uint256 token) external view returns (uint256) {
        return auction.bidOf(bidder, tick, token);
    }

    function header()
        external
        view
        returns (uint256 end, uint256 ticks, uint256 topTick, uint256 minBuy, uint256 onSale)
    {
        return (auction.end, auction.ticks, auction.topTick, auction.minBuy, auction.onSale);
    }

    function outcome() external view returns (TickAuction.Outcome) {
        return auction.outcome;
    }

    /// @dev What settle stored, with the ETH in wei.
    function clearing() external view returns (uint256 cut, uint256 above, uint256 onCut) {
        return (auction.cut, uint256(auction.above) * 1 gwei, uint256(auction.onCut) * 1 gwei);
    }

    /// @dev ETH on a tick and on its group, for all tokens and for `token`. Unpacked here, not by the library.
    function sums(uint256 tick, uint256 token)
        external
        view
        returns (uint256 tickEth, uint256 groupEth, uint256 tokenTickEth, uint256 tokenGroupEth)
    {
        uint256 group = tick >> 6;
        return (
            _unpack(auction.tickEth[tick / 4], tick),
            _unpack(auction.groupEth[group / 4], group),
            _unpack(auction.tokenTickEth[token][tick / 4], tick),
            _unpack(auction.tokenGroupEth[token][group / 4], group)
        );
    }

    /// @dev The storage words those sums sit in, as stored.
    function words(uint256 tick, uint256 token)
        external
        view
        returns (uint256 tickWord, uint256 groupWord, uint256 tokenTickWord, uint256 tokenGroupWord)
    {
        uint256 group = tick >> 6;
        return (
            auction.tickEth[tick / 4],
            auction.groupEth[group / 4],
            auction.tokenTickEth[token][tick / 4],
            auction.tokenGroupEth[token][group / 4]
        );
    }

    /// @dev The storage word that holds a bidder's bids for `token` on `tick` and its three neighbours.
    function bidWord(address bidder, uint256 tick, uint256 token) external view returns (uint256) {
        return auction.bids[bidder][token][tick / 4];
    }

    function _unpack(uint256 word, uint256 index) internal pure returns (uint256) {
        return uint256(uint64(word >> (64 * (index % 4)))) * 1 gwei;
    }
}
