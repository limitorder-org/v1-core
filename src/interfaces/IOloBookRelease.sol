// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity ^0.8.8;

import {MarketWord} from "./MarketWord.sol";

/// @title A release paid to a recipient
/// @notice `settlePositionToAddress` claims or cancels the caller's order as `claim` and `cancel` do, or with the
/// batch bit the caller's batch slot as `manageBatchSubs`'s claim and cancel do, and transfers what is released (the
/// fills' proceeds, and for a cancel the open amounts refunded) to `to` instead of the caller. A contract that is a
/// book account for a wallet pays that wallet straight from the book: a broker's clone, its owner. Only the order's or
/// the slot's owner releases it, to where it names, and it pays what the owner's own `claim`, `cancel` or
/// `manageBatchSubs` with WALLET would pay its wallet, by the same rules: the release never passes through the owner's
/// account.
/// @dev The OLO EVM contract runs it in OloBookExt, forwarded from its fallback (selector 0xffff91db), and does not
/// list it in IOloBook: an entry of its own there would decode `to`, and that decoding moved the address check out of
/// line for every entry that takes an address (about 30 gas each, measured). The fallback is reached only once every
/// selector has missed, so no other entry pays for it. The name gives a selector above every other entry of
/// OloBookExt, whose dispatcher compares selectors in ascending order: an earlier one (0xfe6ce6c2) cost the entries
/// sorted after it 22 gas each (setPairFeeFloor, measured).
interface IOloBookRelease {
    /// @notice Claims (bit 40 of `params` clear) or cancels (bit 40 set) the caller's order, in the version its tag
    /// names, as `claim` and `cancel` do; or, with the batch bit (205) set, claims or cancels the caller's batch slot
    /// as `manageBatchSubs` does; and transfers the release to `to`. Always under the lock. The events are `claim`'s,
    /// `cancel`'s and `manageBatchSubs`'s (Claimed, Cancelled, BatchUpdated); the payout is the token's Transfer to
    /// `to`.
    /// @param k The market's key K, as `claim`'s and `manageBatchSubs`'s
    /// @param params An order: pos 0-31 | 0 at 32-39 (the flags byte: the payout is `to`) | cancel 40 | 0 at 41-204 |
    /// 0 at 205 | the order's version's tag 206-255; any of bits 32-39 or 41-204 set is BadFlags. A batch slot:
    /// `manageBatchSubs`'s params with kind 3 (cancel) or 4 (claim), else BadBatch: kind 0-3 | slot 4-19 | 0 at 20-27
    /// (the flags byte) | mask 28-31 (a cancel's sub-orders, not 0, else BadBatch; 0 for a claim) | 0 at 32-204 (the
    /// ticks, the sides and the unread bits) | 1 at 205 | the slot's version's tag 206-255; any of bits 20-27 or 32-204
    /// set, or a claim's mask, is BadFlags. A cancel and a claim read no amount words, so the call carries none
    /// @param to The wallet paid: not 0 (a release kept in the account is `claim`'s, `cancel`'s and
    /// `manageBatchSubs`'s) and not the contract itself (BadAddress)
    /// @return proceeds An order's fills' proceeds (quote for an ask, base for a bid), without the fee share, as
    /// `claim`'s; 0 for a batch slot (`manageBatchSubs` returns none: BatchUpdated has the slot's words)
    function settlePositionToAddress(MarketWord k, uint256 params, address to) external returns (uint256 proceeds);
}
