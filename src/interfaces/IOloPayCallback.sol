// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity ^0.8.8;

/// @title What a caller that pays by callback answers
/// @notice An entry called with the CALLBACK settle flag (SettleFlags.CALLBACK; a take's and a takeThenRest's mode bit
/// 0x08) takes what it would pull from the caller's wallet by calling this function on the caller instead of
/// `transferFrom`: the caller moves `amount` of `token` to the OLO EVM contract, from its own balance or from an owner
/// who approved it, and the contract checks that its balance of the token grew by exactly `amount` (FeeOnTransfer
/// otherwise; more is refused too). The call is made under the OLO EVM contract's lock: the callback can call none of
/// its trading, funds, listing, warming or flash entries, nor the owner's setters (Locked). Its views stay callable,
/// and so does the ownership handover (`transferOwnership` by the owner, `acceptOwnership` by the pending owner), which
/// moves no funds and settles nothing, as inside any token transfer the contract makes. The OLO EVM contract calls back only the address that called the entry, during
/// that call, once per token pulled, after the entry's fills and orders are written and before anything is paid out:
/// a callback checks that msg.sender is the OLO EVM contract it trusts and that it has such a call in flight.
interface IOloPayCallback {
    /// @notice Called by the OLO EVM contract inside an entry called with CALLBACK, for each token it pulls
    /// @param token The token to move to the OLO EVM contract
    /// @param amount The amount, exactly
    function oloPayCallback(address token, uint256 amount) external;
}
