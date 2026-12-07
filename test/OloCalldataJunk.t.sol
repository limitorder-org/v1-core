// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {OloBase} from "./OloBase.sol";
import {OloOps} from "./OloOps.sol";
import {CallbackPayer} from "./utils/CallbackPayer.sol";
import {OloBook} from "../src/OloBook.sol";
import {IOloBookBase} from "../src/interfaces/IOloBookBase.sol";

/// The take list is read a word at a time: `OloBookTakes._word` reads 32 bytes from a cursor, on past a segment's or
/// the list's end when fewer are left, and each caller uses only the bytes it checked are within its segment. Here
/// every take, takeThenRest and takeAndPay runs twice from the same state: once with the list ABI-encoded as usual,
/// once with random junk in the list's padding and after the calldata's end, which a read past the list's end meets.
/// The outcome, the return data, every log and the balances must be the same: nothing the OLO EVM contract does may
/// depend on a byte outside the list. The lists are random: pool and batch segments in random order, random masks,
/// base and quote mode, buys and sells, orders of q 0 and q > 0; a takeAndPay's payment from the account, the wallet,
/// AUTO, or by CALLBACK through a payer that sends the junked calldata as is (CallbackPayer).
contract OloCalldataJunkTest is OloBase {
    address[3] asks;
    address[3] bids;
    address slotMaker;
    CallbackPayer payer;
    /// takeAndPay's recipient: a wallet apart from the taker's, holding nothing before.
    address to = address(0xC0FFEE);

    function setUp() public {
        _deploy();
        payer = new CallbackPayer(address(book));
        vm.startPrank(taker);
        book.deposit(address(base), 1e24);
        book.deposit(address(quote), 1e24);
        base.approve(address(payer), type(uint256).max);
        quote.approve(address(payer), type(uint256).max);
        vm.stopPrank();
        // pool orders of q 0 and q > 0 on both sides, and a maker with an ask slot (0) and a bid slot (1)
        asks[0] = _plain(T + 1, false, 5 * LOT);
        asks[1] = _plain(T + 2, false, 3_000_000_000_007);
        asks[2] = _plain(T + 4, false, 2_147_483_651);
        bids[0] = _plain(T - 1, true, 5 * LOT);
        bids[1] = _plain(T - 2, true, 3_000_000_000_007);
        bids[2] = _plain(T - 4, true, 2_147_483_651);
        slotMaker = _maker();
        uint256[4] memory o;
        o[0] = OloOps.sub(T + 1, 4 * LOT);
        o[1] = OloOps.sub(T + 2, 2_000_000_123);
        o[2] = OloOps.sub(T + 3, 7_000_000_000_000_005);
        o[3] = OloOps.sub(T + 5, LOT);
        vm.prank(slotMaker);
        _mb(c, OloOps.batchW(OloOps.POST, false, 0, 0, 0, o));
        o[0] = OloOps.sub(T - 1, 4 * LOT);
        o[1] = OloOps.sub(T - 2, 2_000_000_123);
        o[2] = OloOps.sub(T - 3, 7_000_000_000_000_005);
        o[3] = OloOps.sub(T - 5, LOT);
        vm.prank(slotMaker);
        _mb(c, OloOps.batchW(OloOps.POST, true, 1, 0, 0, o));
    }

    /// A random list for a buy (asks) or a sell (bids): up to three segments, pool or batch, in random order; a pool
    /// segment names 1 to 3 of the pool orders, a batch segment the maker's slot with a random mask.
    function _list(uint256 seed, bool buy) internal view returns (bytes memory list) {
        uint256 bound = buy ? T + 6 : T - 6;
        uint256 nSeg = 1 + seed % 3;
        seed /= 3;
        for (uint256 s; s < nSeg; ++s) {
            if (seed & 1 == 0) {
                bytes memory entries;
                uint256 n = 1 + (seed >> 1) % 3;
                for (uint256 k; k < n; ++k) {
                    address a = buy ? asks[((seed >> 3) + k) % 3] : bids[((seed >> 3) + k) % 3];
                    entries = bytes.concat(entries, _poolEntry(a));
                }
                list = bytes.concat(list, OloOps.poolList(entries));
            } else {
                uint8 mask = uint8(1 + (seed >> 1) % 15);
                list = bytes.concat(list, OloOps.batchList(OloOps.slotGroupAt(slotMaker, buy ? 0 : 1, mask, bound)));
            }
            seed >>= 8;
        }
    }

    /// The calldata with junk over the list's padding (the ABI pads it with zeros to a whole word) and `tail` after it.
    /// The list's bytes start at `listAt`: after the selector, the head's words and the list's length word.
    function _junked(bytes memory data, uint256 listAt, uint256 listLength, bytes memory junk, bytes memory tail)
        internal
        pure
        returns (bytes memory out)
    {
        uint256 padFrom = listAt + listLength;
        assertLe(padFrom, data.length, "the list within the calldata");
        assertLt(data.length - padFrom, 32, "the list's padding ends the calldata");
        out = bytes.concat(data, tail);
        for (uint256 i = padFrom; i < data.length; ++i) {
            assertEq(uint8(data[i]), 0, "a byte of the list's padding");
            out[i] = junk.length == 0 ? bytes1(0xff) : junk[i % junk.length];
        }
    }

    // The list's first byte in the calldata: selector 4 | the head (take and takeThenRest: K | the list's offset |
    // params; takeAndPay: K | the list's offset | params | to) | the list's length word.
    uint256 constant TAKE_LIST_AT = 4 + 3 * 32 + 32;
    uint256 constant TAKE_AND_PAY_LIST_AT = 4 + 4 * 32 + 32;

    struct Run {
        bool ok;
        bytes ret;
        Vm.Log[] logs;
        uint256 takerBase;
        uint256 takerQuote;
        uint256 takerWalletBase;
        uint256 takerWalletQuote;
        uint256 toBase;
        uint256 toQuote;
        uint256 slotAsk;
        uint256 slotBid;
    }

    /// `data` sent by the taker, or (`viaPayer`) by the payer for the taker's wallet, as is.
    function _run(bool viaPayer, bytes memory data) internal returns (Run memory r) {
        vm.recordLogs();
        vm.prank(taker);
        if (viaPayer) (r.ok, r.ret) = address(payer).call(abi.encodeCall(CallbackPayer.pay, (data)));
        else (r.ok, r.ret) = address(book).call(data);
        r.logs = vm.getRecordedLogs();
        _read(r);
    }

    /// The balances and slot words a run leaves, into `r`.
    function _read(Run memory r) internal view {
        r.takerBase = _bal(taker, base);
        r.takerQuote = _bal(taker, quote);
        r.takerWalletBase = base.balanceOf(taker);
        r.takerWalletQuote = quote.balanceOf(taker);
        r.toBase = base.balanceOf(to);
        r.toQuote = quote.balanceOf(to);
        (r.slotAsk,) = book.batchOf(c, slotMaker, 0);
        (r.slotBid,) = book.batchOf(c, slotMaker, 1);
    }

    function _same(Run memory a, Run memory b) internal pure {
        assertEq(a.ok, b.ok, "the same outcome");
        assertEq(a.ret, b.ret, "the same return or revert data");
        assertEq(a.logs.length, b.logs.length, "the same number of logs");
        for (uint256 i; i < a.logs.length; ++i) {
            assertEq(a.logs[i].emitter, b.logs[i].emitter, "a log's emitter");
            assertEq(a.logs[i].topics.length, b.logs[i].topics.length, "a log's topics");
            for (uint256 t; t < a.logs[i].topics.length; ++t) {
                assertEq(a.logs[i].topics[t], b.logs[i].topics[t], "a log's topic");
            }
            assertEq(a.logs[i].data, b.logs[i].data, "a log's data");
        }
        assertEq(a.takerBase, b.takerBase, "the taker's base");
        assertEq(a.takerQuote, b.takerQuote, "the taker's quote");
        assertEq(a.takerWalletBase, b.takerWalletBase, "the taker's wallet base");
        assertEq(a.takerWalletQuote, b.takerWalletQuote, "the taker's wallet quote");
        assertEq(a.toBase, b.toBase, "the recipient's base");
        assertEq(a.toQuote, b.toQuote, "the recipient's quote");
        assertEq(a.slotAsk, b.slotAsk, "the ask slot");
        assertEq(a.slotBid, b.slotBid, "the bid slot");
    }

    /// A random take or takeThenRest, with and without junk outside its list: everything the same.
    function testFuzz_junk_outside_the_list_changes_nothing(uint256 seed, bytes memory junk, bytes memory tail) public {
        vm.assume(tail.length <= 96);
        bool buy = seed & 1 == 0;
        bool quoteMode = (seed >> 1) & 1 == 1;
        bool andRest = (seed >> 2) & 3 == 0;
        bytes memory list = _list(seed >> 8, buy);
        uint256 amount = 1 + (seed >> 128) % (quoteMode ? 2e16 : 1e16);
        bytes memory data;
        if (andRest) {
            uint256 limit = buy ? T + 6 : T - 6;
            data = abi.encodeCall(
                OloBook.takeThenRest, (OloOps.key(c), list, OloOps.tagW(c, OloOps.restW(buy, amount, limit, 0, 777)))
            );
        } else {
            data = abi.encodeCall(
                OloBook.take, (OloOps.key(c), list, OloOps.tagW(c, OloOps.takeW(buy, amount, quoteMode ? 0x02 : 0)))
            );
        }
        uint256 snap = vm.snapshotState();
        Run memory clean = _run(false, data);
        vm.revertToState(snap);
        Run memory dirty = _run(false, _junked(data, TAKE_LIST_AT, list.length, junk, tail));
        _same(clean, dirty);
    }

    /// A random takeAndPay, with and without junk outside its list: everything the same; a refusal is SellBelowFee, and
    /// a take that went through moved exactly its amounts, from the taker to `to` (`_checkPaid`). The taker pays from
    /// its account, its wallet (WALLET), by AUTO, or by CALLBACK (WALLET | CALLBACK) through the payer, which sends the
    /// calldata, junk and all, to the OLO EVM contract as is.
    function testFuzz_junk_outside_the_takeAndPay_list_changes_nothing(
        uint256 seed,
        bytes memory junk,
        bytes memory tail
    ) public {
        vm.assume(tail.length <= 96);
        bool buy = seed & 1 == 0;
        bool quoteMode = (seed >> 1) & 1 == 1;
        uint8[4] memory settles = [0, 0x01, 0x04, 0x09];
        uint8 settle = settles[(seed >> 2) & 3];
        bool viaPayer = settle & 0x08 != 0;
        bytes memory list = _list(seed >> 8, buy);
        uint256 amount = 1 + (seed >> 128) % (quoteMode ? 2e16 : 1e16);
        uint256 params = OloOps.tagW(c, OloOps.takeW(buy, amount, (quoteMode ? 0x02 : 0) | settle));
        bytes memory data = abi.encodeCall(OloBook.takeAndPay, (OloOps.key(c), list, params, to));
        Run memory pre;
        _read(pre);
        uint256 snap = vm.snapshotState();
        Run memory clean = _run(viaPayer, data);
        vm.revertToState(snap);
        Run memory dirty = _run(viaPayer, _junked(data, TAKE_AND_PAY_LIST_AT, list.length, junk, tail));
        _same(clean, dirty);
        if (!clean.ok) {
            // the one refusal these lists can meet: a sell whose quote does not pass its fee
            assertEq(clean.ret, abi.encodeWithSelector(IOloBookBase.SellBelowFee.selector), "a sell below its fee");
            assertFalse(buy, "SellBelowFee refuses a sell only");
            return;
        }
        (uint256 baseAmount, uint256 quoteAmount) = abi.decode(clean.ret, (uint256, uint256));
        _checkPaid(pre, clean, buy, settle, baseAmount, quoteAmount);
    }

    /// What a takeAndPay that went through moved for the taker and `to`: the token paid (quote on a buy, base on a
    /// sell) out of the taker's wallet with WALLET (pulled, or by the payer's callback), else out of its account (AUTO
    /// too: the account holds more than any take here); the other token into `to`'s wallet; nothing else of theirs.
    function _checkPaid(
        Run memory pre,
        Run memory post,
        bool buy,
        uint8 settle,
        uint256 baseAmount,
        uint256 quoteAmount
    ) internal pure {
        bool wallet = settle & 0x01 != 0;
        uint256 paid = buy ? quoteAmount : baseAmount;
        uint256 walletBase = pre.takerWalletBase;
        uint256 walletQuote = pre.takerWalletQuote;
        uint256 accountBase = pre.takerBase;
        uint256 accountQuote = pre.takerQuote;
        if (buy && wallet) walletQuote -= paid;
        else if (buy) accountQuote -= paid;
        else if (wallet) walletBase -= paid;
        else accountBase -= paid;
        assertEq(post.takerWalletBase, walletBase, "the taker's wallet base after");
        assertEq(post.takerWalletQuote, walletQuote, "the taker's wallet quote after");
        assertEq(post.takerBase, accountBase, "the taker's base after");
        assertEq(post.takerQuote, accountQuote, "the taker's quote after");
        assertEq(post.toBase, pre.toBase + (buy ? baseAmount : 0), "the base at `to`");
        assertEq(post.toQuote, pre.toQuote + (buy ? 0 : quoteAmount), "the quote at `to`");
    }

    /// One takeAndPay of 1 LOT from `order` paid by CALLBACK through the payer (WALLET | CALLBACK), clean and with junk
    /// outside its list: it must go through, the same both ways, at exactly `quoteAmount`, the taker's wallet paying
    /// and `to` receiving exactly that (`_checkPaid`).
    function _callbackTakeAndPay(bool buy, address order, uint256 quoteAmount) internal {
        bytes memory list = OloOps.poolList(_poolEntry(order));
        uint256 params = OloOps.tagW(c, OloOps.takeW(buy, LOT, 0x09));
        bytes memory data = abi.encodeCall(OloBook.takeAndPay, (OloOps.key(c), list, params, to));
        Run memory pre;
        _read(pre);
        uint256 snap = vm.snapshotState();
        Run memory clean = _run(true, data);
        vm.revertToState(snap);
        Run memory dirty = _run(true, _junked(data, TAKE_AND_PAY_LIST_AT, list.length, hex"a5c3", hex"deadbeef"));
        _same(clean, dirty);
        assertTrue(clean.ok, "a callback-paid takeAndPay goes through");
        assertEq(clean.ret, abi.encode(LOT, quoteAmount), "its amounts: 1 LOT and the quote with its fee");
        _checkPaid(pre, clean, buy, 0x09, LOT, quoteAmount);
    }

    /// A takeAndPay paid by CALLBACK that must go through, a buy and a sell of 1 LOT, with junk outside the list as
    /// without: the taker's wallet pays the quote with its fee (a buy at T + 1) or the LOT (a sell at T - 1) by the
    /// payer's callback, and `to` receives the LOT or the quote less its fee. The fee is ceil(quote x 50 / 1e6) on the
    /// exact quote of one LOT near T (`_lq`).
    function test_junk_outside_a_callback_paid_takeAndPay_list_changes_nothing() public {
        uint256 buyQuote = _lq(T + 1);
        uint256 sellQuote = _lq(T - 1);
        _callbackTakeAndPay(true, asks[0], buyQuote + (buyQuote * 50 + 999_999) / 1e6);
        _callbackTakeAndPay(false, bids[0], sellQuote - (sellQuote * 50 + 999_999) / 1e6);
    }
}
