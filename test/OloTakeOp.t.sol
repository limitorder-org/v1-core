// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {OloBase} from "./OloBase.sol";
import {OloOps} from "./OloOps.sol";
import {IOloBookBase} from "../src/interfaces/IOloBookBase.sol";
import {C_FEE_PPM_FIELD, MarketLib} from "../src/types/Market.sol";
import {MarketWord} from "../src/interfaces/MarketWord.sol";
import {ReentrantToken} from "./utils/HostileTokens.sol";

using MarketLib for MarketWord;

/// A policy that admits a caller only when its own call back into the OLO EVM contract fails: it sends `payload`, a
/// TAKE op's walk through `multicallTake`, while the OLO EVM contract asks it from inside one (its lock then reads
/// LOCK_TAKE_OP, the one value that entry accepts). The OLO EVM contract asks a policy by a static call, so the walk's
/// first write fails it: a caller admitted is the proof the call back did nothing.
contract ReenteringPolicy {
    address immutable book;
    bytes payload;

    constructor(address book_) {
        book = book_;
    }

    function set(bytes memory payload_) external {
        payload = payload_;
    }

    function admitted(uint32, address, bool) external returns (bool) {
        // a bounded call: a write in a static call burns all the gas it was given
        (bool ok,) = book.call{gas: 2_000_000}(payload);
        return !ok;
    }
}

/// The multicall TAKE op: its order in the stream and its logs, its flags, a take paid by what the stream's later ops
/// release, its REST shape against `takeThenRest` itself, the entries that run it in the extension, and the fallback
/// that reaches them. GasBenchOlo's fixture: one past round, 3 makers x 5 lots at T+1 (asks) and T-1 (bids).
contract OloTakeOpTest is OloBase {
    address[3] asks;
    address[3] bids;

    function setUp() public {
        _deploy();
        vm.startPrank(taker);
        book.deposit(address(base), 1e24);
        book.deposit(address(quote), 1e24);
        vm.stopPrank();
        address w = _plain(T + 1, false, 1 * LOT);
        vm.prank(taker);
        book.take(OloOps.key(c), OloOps.poolList(_poolEntry(w)), OloOps.tagW(c, OloOps.takeW(true, 1 * LOT, 0)));
        vm.prank(w);
        book.claim(OloOps.key(c), OloOps.tagW(c, OloOps.posW(posOf[w], 0)));
        for (uint256 i; i < 3; ++i) {
            asks[i] = _plain(T + 1, false, 5 * LOT);
            bids[i] = _plain(T - 1, true, 5 * LOT);
        }
    }

    function _buy(address a, uint256 lots) internal view returns (bytes memory) {
        return OloOps.takeOp(0, true, 0, lots * LOT, 0, OloOps.poolList(_poolEntry(a)));
    }

    /// What `lots` lots at T+1 cost a buyer, the fee rounded up.
    function _cost(uint256 lots) internal view returns (uint256) {
        uint256 q = lots * _lq(T + 1);
        return q + (q * c.feePpm() + 999_999) / 1_000_000;
    }

    /// `who`'s multicall of `data` under `settle`, and its Ops logs and Take count.
    function _record(address who, uint8 settle, bytes memory data)
        internal
        returns (bytes[] memory ops, uint256 takes)
    {
        vm.recordLogs();
        vm.prank(who);
        book.multicall(settle, data);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 n;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(book)) continue;
            if (logs[i].topics[0] == IOloBookBase.Ops.selector) ++n;
            if (logs[i].topics[0] == IOloBookBase.Take.selector) ++takes;
        }
        ops = new bytes[](n);
        n = 0;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(book) && logs[i].topics[0] == IOloBookBase.Ops.selector) {
                ops[n++] = abi.decode(logs[i].data, (bytes));
            }
        }
    }

    function _expectRevert(address who, uint8 settle, bytes memory data, bytes4 selector) internal {
        vm.prank(who);
        vm.expectRevert(selector);
        book.multicall(settle, data);
    }

    // ------------------------------------------------------------ the TAKE ops lead the stream, and their logs

    function test_take_ops_alone_log_no_ops() public {
        (bytes[] memory ops, uint256 takes) = _record(taker, 0, _mc(bytes.concat(_buy(asks[0], 2), _buy(asks[1], 1))));
        assertEq(ops.length, 0);
        assertEq(takes, 2);
    }

    function test_a_stream_of_no_ops_still_logs_its_header() public {
        (bytes[] memory ops,) = _record(taker, 0, _mc(""));
        assertEq(ops.length, 1);
        assertEq(ops[0], OloOps.header(c));
    }

    function test_takes_then_place_log_the_stream_whole_after_the_takes() public {
        bytes memory takes = bytes.concat(_buy(asks[0], 2), _buy(asks[1], 1));
        bytes memory place = OloOps.place(0, T + 3, false, 2 * LOT, _pos());
        (bytes[] memory ops, uint256 n) = _record(taker, 0, _mc(bytes.concat(takes, place)));
        assertEq(n, 2);
        assertEq(ops.length, 1);
        assertEq(ops[0], _mc(bytes.concat(takes, place)));
    }

    /// A probing PLACE after the TAKE ops is logged where it landed: its pos is found past the TAKE ops' bytes.
    function test_a_probing_place_after_the_takes_logs_where_it_landed() public {
        address w = _plain(T + 2, false, 1 * LOT);
        uint32 p = posOf[w];
        assertEq(_pos(), p + 1); // p + 1 stays free
        bytes memory takes = bytes.concat(_buy(asks[0], 2), _buy(asks[1], 1));
        bytes memory dep = abi.encodePacked(uint8(5), uint32(baseId), uint128(1));
        bytes memory sent = OloOps.placeProbe(0, T + 3, false, 2 * LOT, p, 1);
        bytes memory landed = OloOps.placeProbe(0, T + 3, false, 2 * LOT, p + 1, 1);
        (bytes[] memory ops,) = _record(taker, 0, _mc(bytes.concat(takes, sent, dep)));
        assertEq(ops[0], _mc(bytes.concat(takes, landed, dep)));
    }

    function test_a_take_that_fills_nothing_keeps_the_lead() public {
        bytes memory none = OloOps.takeOp(0, true, 0, 2 * LOT, 0, OloOps.poolList(OloOps.poolEntry(_pos(), T + 1)));
        bytes memory place = OloOps.place(0, T + 3, false, 2 * LOT, _pos());
        (bytes[] memory ops, uint256 n) = _record(taker, 0, _mc(bytes.concat(none, _buy(asks[0], 2), place)));
        assertEq(n, 1);
        assertEq(ops[0], _mc(bytes.concat(none, _buy(asks[0], 2), place)));
    }

    function test_a_take_after_any_other_op_is_badop() public {
        bytes memory take = _buy(asks[0], 2);
        bytes4 bad = IOloBookBase.BadOp.selector;
        _expectRevert(taker, 0, _mc(bytes.concat(OloOps.place(0, T + 3, false, 2 * LOT, _pos()), take)), bad);
        _expectRevert(taker, 0, _mc(bytes.concat(abi.encodePacked(uint8(5), uint32(baseId), uint128(1)), take)), bad);
        _expectRevert(
            taker, 0, _mc(bytes.concat(take, abi.encodePacked(uint8(6), uint32(baseId), uint128(1)), take)), bad
        );
    }

    function test_a_take_op_out_of_its_bounds_is_badop() public {
        bytes memory take = _buy(asks[0], 2);
        // its list longer than the stream
        bytes memory cut = new bytes(take.length - 1);
        for (uint256 i; i < cut.length; ++i) {
            cut[i] = take[i];
        }
        _expectRevert(taker, 0, _mc(cut), IOloBookBase.BadOp.selector);
        // a market the header does not have
        bytes memory other = OloOps.takeOp(1, true, 0, 2 * LOT, 0, OloOps.poolList(_poolEntry(asks[0])));
        _expectRevert(taker, 0, _mc(other), IOloBookBase.BadOp.selector);
    }

    // ------------------------------------------------------------ flags

    function test_a_take_op_refuses_other_flags() public {
        bytes memory list = OloOps.poolList(_poolEntry(asks[0]));
        bytes4 bad = IOloBookBase.BadFlags.selector;
        // probes without REST, bit 3, and REST with quote mode or fill-or-kill
        _expectRevert(taker, 0, _mc(OloOps.takeOp(0, true, 0x10, 2 * LOT, 0, list)), bad);
        _expectRevert(taker, 0, _mc(OloOps.takeOp(0, true, 0x08, 2 * LOT, 0, list)), bad);
        bytes memory rest = OloOps.takeRestOp(0, true, 0, 7 * LOT, T, _pos(), list);
        rest[2] = bytes1(uint8(rest[2]) | 0x02);
        _expectRevert(taker, 0, _mc(rest), bad);
        rest[2] = bytes1((uint8(rest[2]) & ~uint8(0x02)) | 0x80);
        _expectRevert(taker, 0, _mc(rest), bad);
    }

    /// The op's flags are not `take`'s mode byte: a mode copied as it is reads otherwise, with no error of its own.
    /// WALLET (0x01) is the op's side bit, so a sell becomes a buy, which skips the bids its list names and fills
    /// nothing. AUTO (0x04) is REST, its limit and position read from maxLeft's bytes (0 here): a sell that fills its
    /// whole amount passes, as a take on the accounts, and one with anything left is TickOutOfRange.
    function test_a_take_s_mode_byte_is_not_the_op_s_flags() public {
        bytes memory list = OloOps.poolList(_poolEntry(bids[0]));
        uint256 held = book.balanceOf(baseId, taker);
        (, uint256 takes) = _record(taker, 0, _mc(OloOps.takeOp(0, false, 0x01, 2 * LOT, 0, list)));
        assertEq(takes, 0, "a buy over bids: nothing filled");
        assertEq(book.balanceOf(baseId, taker), held);
        (, takes) = _record(taker, 0, _mc(OloOps.takeOp(0, false, 0x04, 2 * LOT, 0, list)));
        assertEq(takes, 1, "filled whole: a take");
        assertEq(held - book.balanceOf(baseId, taker), 2 * LOT);
        _expectRevert(
            taker, 0, _mc(OloOps.takeOp(0, false, 0x04, 6 * LOT, 0, list)), IOloBookBase.TickOutOfRange.selector
        );
    }

    function test_quote_mode_and_fill_or_kill() public {
        // quote mode: spend 1,000,000 quote wei at most
        uint256 q0 = book.balanceOf(quoteId, taker);
        vm.prank(taker);
        book.multicall(0, _mc(OloOps.takeOp(0, true, 0x02, 1_000_000, 0, OloOps.poolList(_poolEntry(asks[0])))));
        assertLe(q0 - book.balanceOf(quoteId, taker), 1_000_000);
        // fill-or-kill: 6 lots against a 5-lot ask, none left allowed
        _expectRevert(
            taker,
            0,
            _mc(OloOps.takeOp(0, true, 0x80, 6 * LOT, 0, OloOps.poolList(_poolEntry(asks[1])))),
            IOloBookBase.FokNotFilled.selector
        );
    }

    // ------------------------------------------------------------ a TAKE op against `take` itself

    /// What a take leaves: the taker's base and quote in its accounts and its wallet, the two pots, a hash of every
    /// position word the fixture has (in version `v` and the fixture's C) and of slots 0-2 of `slotMakers`, and the OLO
    /// EVM contract's logs.
    struct Left {
        uint256[6] bal;
        bytes32 words;
        bytes32[] logs;
    }

    address[] slotMakers;

    function _left(MarketWord v, Vm.Log[] memory logs) internal view returns (Left memory s) {
        s.bal = [
            book.balanceOf(baseId, taker),
            book.balanceOf(quoteId, taker),
            base.balanceOf(taker),
            quote.balanceOf(taker),
            book.balanceOf(baseId, address(0)),
            book.balanceOf(quoteId, address(0))
        ];
        bytes memory w;
        for (uint32 p = 1000; p < nextPos; ++p) {
            w = bytes.concat(w, abi.encode(book.orderWord(v, p), book.orderWord(c, p)));
        }
        for (uint256 i; i < slotMakers.length; ++i) {
            for (uint16 j; j < 3; ++j) {
                (uint256 word, uint256 set) = book.batchOf(v, slotMakers[i], j);
                w = bytes.concat(w, abi.encode(word, set));
            }
        }
        s.words = keccak256(w);
        uint256 n;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(book)) ++n;
        }
        s.logs = new bytes32[](n);
        n = 0;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(book)) s.logs[n++] = keccak256(abi.encode(logs[i].topics, logs[i].data));
        }
    }

    /// `take` and a multicall of the same take as one TAKE op, from the same state: `take`'s mode bits QUOTE and FOK
    /// are the op's flags, its settle bits the multicall's (WALLET 0x01 there, 0x02 here; AUTO 0x04 both); the version
    /// is the params' tag there and the header word here (`keyHeader`: the market's key K, which names the current
    /// version). The same balances, pots, position and slot words and logs, a stream of TAKE ops alone logging no Ops.
    function _sameAsTake(
        MarketWord v,
        bool keyHeader,
        bool buyBase,
        uint8 mode,
        uint256 amount,
        uint256 maxLeft,
        bytes memory list
    ) internal {
        uint256 snap = vm.snapshotState();
        vm.recordLogs();
        vm.prank(taker);
        book.take(OloOps.key(v), list, OloOps.tagW(v, OloOps.takeW(buyBase, amount, mode, maxLeft)));
        Left memory a = _left(v, vm.getRecordedLogs());
        vm.revertToState(snap);
        uint8 settle = (mode & OloOps.WALLET != 0 ? 0x02 : 0) | (mode & 0x04);
        bytes memory header = abi.encodePacked(uint8(1), MarketWord.unwrap(keyHeader ? OloOps.key(v) : v));
        bytes memory op = OloOps.takeOp(0, buyBase, mode & (OloOps.QUOTE | OloOps.FOK), amount, maxLeft, list);
        vm.recordLogs();
        vm.prank(taker);
        book.multicall(settle, bytes.concat(header, op));
        Left memory b = _left(v, vm.getRecordedLogs());
        for (uint256 i; i < 6; ++i) {
            assertEq(b.bal[i], a.bal[i], "a balance");
        }
        assertEq(b.words, a.words, "the position and slot words");
        assertEq(b.logs.length, a.logs.length, "log count");
        for (uint256 i; i < a.logs.length; ++i) {
            assertEq(b.logs[i], a.logs[i], "a log");
        }
    }

    function _two(address x, address y) internal view returns (bytes memory) {
        return OloOps.poolList(bytes.concat(_poolEntry(x), _poolEntry(y)));
    }

    function test_take_op_as_take_buy_over_two_orders() public {
        _sameAsTake(c, false, true, 0, 7 * LOT, 0, _two(asks[0], asks[1]));
    }

    function test_take_op_as_take_sell_by_wallet() public {
        _sameAsTake(c, true, false, OloOps.WALLET, 6 * LOT, 0, _two(bids[0], bids[1]));
    }

    function test_take_op_as_take_quote_mode_buy_and_sell() public {
        _sameAsTake(c, false, true, OloOps.QUOTE, 3_500_000, 0, _two(asks[0], asks[1]));
        _sameAsTake(c, true, false, OloOps.QUOTE, 3_500_000, 0, _two(bids[0], bids[1]));
    }

    function test_take_op_as_take_fill_or_kill_met() public {
        _sameAsTake(c, false, true, OloOps.FOK, 5 * LOT, 0, OloOps.poolList(_poolEntry(asks[0])));
        _sameAsTake(c, false, false, OloOps.FOK | OloOps.QUOTE, 2_000_000, 10_000, _two(bids[0], bids[1]));
    }

    /// AUTO with the account short: the account pays what it holds and the wallet the rest.
    function test_take_op_as_take_auto_with_a_short_account() public {
        uint256 held = book.balanceOf(quoteId, taker);
        vm.prank(taker);
        book.withdraw(address(quote), held - 1_000_000);
        _sameAsTake(c, false, true, 0x04, 3 * LOT, 0, _two(asks[0], asks[1]));
    }

    function test_take_op_as_take_nothing_filled() public {
        _sameAsTake(c, false, true, 0, 2 * LOT, 0, OloOps.poolList(OloOps.poolEntry(_pos(), T + 1)));
    }

    /// Pool orders and a maker's batch slot in one list: 5 lots from the pool, then 4 of the slot's three asks.
    function test_take_op_as_take_pool_and_batch_slot() public {
        address z = _maker();
        slotMakers.push(z);
        vm.prank(z);
        _mb(c, OloOps.postW(false, 0, T + 1, 2 * LOT, 3));
        bytes memory list =
            bytes.concat(OloOps.poolList(_poolEntry(asks[0])), OloOps.batchList(OloOps.slotGroupAt(z, 0, 0x7, T + 3)));
        _sameAsTake(c, false, true, 0, 9 * LOT, 0, list);
    }

    /// An older version's orders after a share change: `take` names them by the params' tag, the TAKE op by a header
    /// word that is that version's C.
    function test_take_op_as_take_in_an_older_version() public {
        MarketWord old = c;
        book.setMarketMakerShare(m, 7_000);
        assertTrue(MarketWord.unwrap(book.configOf(m)) != MarketWord.unwrap(old));
        _sameAsTake(old, false, true, 0, 7 * LOT, 0, _two(asks[0], asks[1]));
    }

    // ------------------------------------------------------------ a take paid by the stream's later ops

    address r;

    /// A maker whose 5-lot ask at T+1 filled and is unclaimed (5,000,300 quote), its quote account emptied.
    function _retail() internal {
        r = _plain(T + 1, false, 5 * LOT);
        uint256 q = book.balanceOf(quoteId, r);
        vm.prank(r);
        book.withdraw(address(quote), q);
        vm.prank(taker);
        book.take(OloOps.key(c), OloOps.poolList(_poolEntry(r)), OloOps.tagW(c, OloOps.takeW(true, 5 * LOT, 0)));
        assertEq(book.balanceOf(quoteId, r), 0);
    }

    /// `_retail`, then nothing anywhere: both accounts withdrawn and both wallets emptied.
    function _broke() internal {
        _retail();
        uint256 b = book.balanceOf(baseId, r);
        vm.startPrank(r);
        if (b != 0) book.withdraw(address(base), b);
        base.transfer(address(0xdead), base.balanceOf(r));
        quote.transfer(address(0xdead), quote.balanceOf(r));
        vm.stopPrank();
        assertEq(book.balanceOf(baseId, r) + book.balanceOf(quoteId, r) + base.balanceOf(r) + quote.balanceOf(r), 0);
    }

    function _buyTwo() internal view returns (bytes memory) {
        return
            OloOps.takeOp(
                0, true, 0, 2 * LOT, 0, OloOps.poolList(bytes.concat(_poolEntry(asks[0]), _poolEntry(asks[1])))
            );
    }

    function test_a_take_alone_is_short() public {
        _retail();
        _expectRevert(r, 0, _mc(_buyTwo()), IOloBookBase.InsufficientBalance.selector);
    }

    function test_a_claim_before_the_take_is_badop() public {
        _retail();
        _expectRevert(r, 0, _mc(bytes.concat(OloOps.claim(0, posOf[r]), _buyTwo())), IOloBookBase.BadOp.selector);
    }

    /// The take's cost and the claim's proceeds net in the ledger before anything settles: nothing anywhere pays it,
    /// whichever way the stream settles, and a take worth more than the claim reverts.
    function test_a_claim_after_the_take_pays_for_it_from_nothing() public {
        uint8[3] memory settles = [0, 0x02, 0x04];
        for (uint256 i; i < 3; ++i) {
            uint256 snap = vm.snapshotState();
            _broke();
            vm.prank(r);
            book.multicall(settles[i], _mc(bytes.concat(_buyTwo(), OloOps.claim(0, posOf[r]))));
            assertEq(book.balanceOf(quoteId, r) + quote.balanceOf(r), 5_000_300 - _cost(2));
            assertEq(book.balanceOf(baseId, r) + base.balanceOf(r), 2 * LOT);
            // WALLET pays it all to the wallet; the account and AUTO keep it in the account
            assertEq(quote.balanceOf(r), settles[i] == 0x02 ? 5_000_300 - _cost(2) : 0);
            vm.revertToState(snap);
        }
        for (uint256 i; i < 3; ++i) {
            uint256 snap = vm.snapshotState();
            _broke();
            bytes memory six = OloOps.takeOp(
                0, true, 0, 6 * LOT, 0, OloOps.poolList(bytes.concat(_poolEntry(asks[0]), _poolEntry(asks[1])))
            );
            vm.prank(r);
            if (settles[i] == 0) vm.expectRevert(IOloBookBase.InsufficientBalance.selector);
            else vm.expectRevert();
            book.multicall(settles[i], _mc(bytes.concat(six, OloOps.claim(0, posOf[r]))));
            vm.revertToState(snap);
        }
    }

    // ------------------------------------------------------------ REST: takeThenRest in the stream

    struct Seen {
        uint256 b;
        uint256 q;
        uint256 word;
        bytes32[] logs;
    }

    function _seen(uint32 pos, Vm.Log[] memory logs) internal view returns (Seen memory s) {
        s.b = book.balanceOf(baseId, taker) + base.balanceOf(taker);
        s.q = book.balanceOf(quoteId, taker) + quote.balanceOf(taker);
        s.word = book.orderWord(c, pos);
        uint256 n;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(book) && logs[i].topics[0] != IOloBookBase.Ops.selector) ++n;
        }
        s.logs = new bytes32[](n);
        n = 0;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(book) && logs[i].topics[0] != IOloBookBase.Ops.selector) {
                s.logs[n++] = keccak256(abi.encode(logs[i].topics, logs[i].data));
            }
        }
    }

    /// `takeThenRest` and a multicall of one TAKE with REST from the same state: the same balances, the same rest and
    /// the same logs (a stream of TAKE ops alone logs no Ops).
    function _same(bool buyBase, uint256 amount, uint256 tick, bytes memory list, uint8 settle) internal {
        uint32 pos = _pos();
        _sameAt(buyBase, amount, tick, list, settle, pos, 0, pos);
    }

    /// The same with the rest's position and probes given: `landed` is where the rest is to be found (`pos`, or the
    /// first free position after it that the probes reach).
    function _sameAt(
        bool buyBase,
        uint256 amount,
        uint256 tick,
        bytes memory list,
        uint8 settle,
        uint32 pos,
        uint8 probes,
        uint32 landed
    ) internal {
        uint8 mode = (settle == 0x02 ? 0x01 : 0) | (probes << 4);
        uint256 snap = vm.snapshotState();
        vm.recordLogs();
        vm.prank(taker);
        book.takeThenRest(OloOps.key(c), list, OloOps.tagW(c, OloOps.restW(buyBase, amount, tick, mode, pos)));
        Seen memory a = _seen(landed, vm.getRecordedLogs());
        vm.revertToState(snap);
        vm.recordLogs();
        vm.prank(taker);
        book.multicall(settle, _mc(OloOps.takeRestOp(0, buyBase, probes, amount, tick, pos, list)));
        Seen memory b = _seen(landed, vm.getRecordedLogs());
        assertEq(b.b, a.b, "base");
        assertEq(b.q, a.q, "quote");
        assertEq(b.word, a.word, "the rest's word");
        assertEq(b.logs.length, a.logs.length, "log count");
        for (uint256 i; i < a.logs.length; ++i) {
            assertEq(b.logs[i], a.logs[i], "a log");
        }
    }

    function test_rest_as_take_then_rest_buy_partly_filled() public {
        _same(true, 7 * LOT, T, OloOps.poolList(_poolEntry(asks[0])), 0);
    }

    function test_rest_as_take_then_rest_buy_by_wallet() public {
        _same(true, 7 * LOT, T, OloOps.poolList(_poolEntry(asks[0])), 0x02);
    }

    function test_rest_as_take_then_rest_sell_partly_filled() public {
        _same(false, 7 * LOT, T, OloOps.poolList(_poolEntry(bids[0])), 0);
    }

    function test_rest_as_take_then_rest_all_filled() public {
        _same(true, 3 * LOT, T, OloOps.poolList(_poolEntry(asks[0])), 0);
    }

    /// Nothing fills and the whole amount rests: a sell's flows are its base escrow alone, quote 0, which the stream
    /// books all the same.
    function test_rest_as_take_then_rest_sell_nothing_filled() public {
        _same(false, 3 * LOT, T + 2, OloOps.poolList(OloOps.poolEntry(_pos(), T - 1)), 0);
    }

    function test_rest_as_take_then_rest_buy_nothing_filled() public {
        _same(true, 3 * LOT, T - 2, OloOps.poolList(OloOps.poolEntry(_pos(), T + 1)), 0);
    }

    function test_rest_refuses_a_limit_off_the_grid_or_past_26_bits() public {
        bytes memory list = OloOps.poolList(_poolEntry(asks[0]));
        bytes4 bad = IOloBookBase.TickOutOfRange.selector;
        // a remainder and a limit no maker may rest at
        _expectRevert(taker, 0, _mc(OloOps.takeRestOp(0, true, 0, 7 * LOT, 1, _pos(), list)), bad);
        // nothing left, and a limit past 26 bits all the same
        _expectRevert(taker, 0, _mc(OloOps.takeRestOp(0, true, 0, 3 * LOT, T | (1 << 26), _pos(), list)), bad);
        _expectRevert(taker, 0, _mc(OloOps.takeRestOp(0, true, 0, 3 * LOT, type(uint32).max, _pos(), list)), bad);
    }

    /// The stream the Ops event among `logs` carries.
    function _sent(Vm.Log[] memory logs) internal view returns (bytes memory stream) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(book) && logs[i].topics[0] == IOloBookBase.Ops.selector) {
                stream = abi.decode(logs[i].data, (bytes));
            }
        }
    }

    /// A REST's bytes 25-26, the last two of maxLeft's ten, are not read: nothing checks
    /// them, and an op with 0xBEEF there runs as the same op with zeros there. A buy of 7 lots over an ask of 5 at
    /// T + 1, the rest at T, through the wallet, and a DEPOSIT of 1 after it so that the stream logs its Ops event:
    /// the taker pays and receives the same wei, the rest's word is the same and so is every other event; the Ops
    /// event, the stream as sent, carries the two bytes, so it differs in them and nowhere else.
    function test_rest_does_not_read_its_bytes_25_26() public {
        uint32 pos = _pos();
        bytes memory zeros = OloOps.takeRestOp(0, true, 0, 7 * LOT, T, pos, OloOps.poolList(_poolEntry(asks[0])));
        bytes memory junk = bytes.concat(zeros);
        junk[25] = 0xBE;
        junk[26] = 0xEF;
        bytes memory deposit = OloOps.deposit(quoteId, 1);
        uint256 base0 = book.balanceOf(baseId, taker) + base.balanceOf(taker);
        uint256 quote0 = book.balanceOf(quoteId, taker) + quote.balanceOf(taker);
        uint256 snap = vm.snapshotState();
        vm.recordLogs();
        vm.prank(taker);
        book.multicall(0x02, _mc(bytes.concat(zeros, deposit)));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        Seen memory a = _seen(pos, logs);
        assertEq(_sent(logs), _mc(bytes.concat(zeros, deposit)), "the stream as sent");
        // what the op did: 5 lots bought at T + 1 with their fee (5,000,050 and 251), 2 lots resting as a bid at T
        assertEq(a.b - base0, 5 * LOT, "5 lots bought");
        assertEq(quote0 - a.q, _cost(5) + 2 * _lq(T), "the fills with their fee, and the rest's escrow");
        assertEq(quote0 - a.q, 7_000_301);
        assertTrue(a.word != 0, "the rest");
        vm.revertToState(snap);
        vm.recordLogs();
        vm.prank(taker);
        book.multicall(0x02, _mc(bytes.concat(junk, deposit)));
        logs = vm.getRecordedLogs();
        Seen memory b = _seen(pos, logs);
        assertEq(_sent(logs), _mc(bytes.concat(junk, deposit)), "the stream as sent, the two bytes with it");
        assertEq(b.b, a.b, "base");
        assertEq(b.q, a.q, "quote");
        assertEq(b.word, a.word, "the rest's word");
        assertEq(b.logs.length, a.logs.length, "log count");
        for (uint256 i; i < a.logs.length; ++i) {
            assertEq(b.logs[i], a.logs[i], "a log");
        }
    }

    /// The REST's probes, as `takeThenRest`'s. The position named is an order's, and so are the three after it (the
    /// fixture's asks and bids): three probes find every one busy and the call reverts SlotBusy, fills included; four
    /// reach the free one after them, where the rest lands, logged there.
    function test_rest_probes_past_busy_positions_as_take_then_rest() public {
        uint32 busy = posOf[asks[1]];
        uint32 free = busy + 4;
        assertEq(free, nextPos, "the three positions after it are orders too");
        bytes memory list = OloOps.poolList(_poolEntry(asks[0]));
        vm.prank(taker);
        vm.expectRevert(IOloBookBase.SlotBusy.selector);
        book.takeThenRest(OloOps.key(c), list, OloOps.tagW(c, OloOps.restW(true, 7 * LOT, T, 3 << 4, busy)));
        _expectRevert(
            taker, 0, _mc(OloOps.takeRestOp(0, true, 3, 7 * LOT, T, busy, list)), IOloBookBase.SlotBusy.selector
        );
        _sameAt(true, 7 * LOT, T, list, 0, busy, 4, free);
        (, uint256 open,, bool isBid, address owner) = book.orderOf(c, free);
        assertEq(open, 2 * LOT);
        assertTrue(isBid);
        assertEq(owner, taker);
    }

    /// A REST under a header word that is an older version's C: the fills are that version's, and what is left rests
    /// in the market's current version, never in the one named (an older version's orders fill, cancel and claim, and
    /// rest no new one).
    function test_rest_under_an_older_version_rests_in_the_current_one() public {
        MarketWord old = c;
        book.setMarketMakerShare(m, 7_000);
        MarketWord cur = book.configOf(m);
        assertTrue(MarketWord.unwrap(cur) != MarketWord.unwrap(old));
        uint32 pos = _pos();
        bytes memory rest = OloOps.takeRestOp(0, true, 0, 7 * LOT, T, pos, OloOps.poolList(_poolEntry(asks[0])));
        vm.prank(taker);
        book.multicall(0, bytes.concat(OloOps.header(old), rest));
        (, uint256 open, uint256 filled,,) = book.orderOf(old, posOf[asks[0]]);
        assertEq(filled, 5 * LOT, "the older version's ask filled");
        assertEq(open, 0);
        address owner;
        (, open,,, owner) = book.orderOf(cur, pos);
        assertEq(open, 2 * LOT, "the rest, in the current version");
        assertEq(owner, taker);
        assertEq(book.orderWord(old, pos), 0, "nothing rests in the older version");
    }

    /// The header word is the caller's, and an order rests only in a version the registry holds. Under a C no version
    /// has (the current C with its fee cleared) a REST fills nothing, as a take there does, and its whole amount
    /// rests in the market's current version, at that version's fee; under a word whose key is no market's, a rest is
    /// UnknownMarket.
    function test_rest_under_a_word_no_version_has() public {
        MarketWord forged = MarketWord.wrap(MarketWord.unwrap(c) & ~C_FEE_PPM_FIELD);
        uint32 pos = _pos();
        bytes memory rest = OloOps.takeRestOp(0, true, 0, 3 * LOT, T, pos, OloOps.poolList(_poolEntry(asks[0])));
        vm.prank(taker);
        book.multicall(0, bytes.concat(OloOps.header(forged), rest));
        (, uint256 open,,, address owner) = book.orderOf(c, pos);
        assertEq(open, 3 * LOT, "the whole amount, in the current version");
        assertEq(owner, taker);
        assertEq(book.orderWord(forged, pos), 0, "nothing in a version no one made");
        (, open,,,) = book.orderOf(c, posOf[asks[0]]);
        assertEq(open, 5 * LOT, "the ask untouched");
        _expectRevert(taker, 0, bytes.concat(OloOps.header(_wrongC()), rest), IOloBookBase.UnknownMarket.selector);
    }

    /// A maker with nothing anywhere: [REST, CLAIM] buys the one lot an ask holds and rests 2 lots as a bid at T, the
    /// fill and the escrow paid by the claim, as a claim and a takeThenRest in two transactions leave it.
    function test_rest_paid_by_a_claim_from_nothing() public {
        _broke();
        address s = _plain(T + 1, false, 1 * LOT);
        uint32 pos = _pos();
        bytes memory list = OloOps.poolList(_poolEntry(s));
        uint256 snap = vm.snapshotState();
        vm.prank(r);
        book.claim(OloOps.key(c), OloOps.tagW(c, OloOps.posW(posOf[r], 0)));
        vm.prank(r);
        book.takeThenRest(OloOps.key(c), list, OloOps.tagW(c, OloOps.restW(true, 3 * LOT, T, 0, pos)));
        uint256 left = book.balanceOf(quoteId, r);
        vm.revertToState(snap);
        vm.prank(r);
        book.multicall(
            0, _mc(bytes.concat(OloOps.takeRestOp(0, true, 0, 3 * LOT, T, pos, list), OloOps.claim(0, posOf[r])))
        );
        assertEq(book.balanceOf(quoteId, r), left);
        assertEq(book.balanceOf(baseId, r), 1 * LOT);
        (, uint256 open,, bool isBid, address owner) = book.orderOf(c, pos);
        assertEq(open, 2 * LOT);
        assertTrue(isBid);
        assertEq(owner, r);
    }

    // ------------------------------------------------------------ the extension's entries and the fallback

    function test_multicall_take_refuses_every_caller_but_the_multicall() public {
        bytes memory call =
            abi.encodePacked(bytes4(keccak256("multicallTake()")), MarketWord.unwrap(c), _buy(asks[0], 2));
        // through the OLO EVM contract's fallback, its lock clear
        vm.prank(taker);
        (bool ok, bytes memory ret) = address(book).call(call);
        assertFalse(ok);
        assertEq(bytes4(ret), IOloBookBase.Locked.selector);
        // the extension itself, on its own storage
        (ok, ret) = book.ext().call(call);
        assertFalse(ok);
        assertEq(bytes4(ret), IOloBookBase.Locked.selector);
    }

    /// The lock reads LOCK_TAKE_OP for the span of a TAKE op's walk alone: back in the multicall it is 1 again, so a
    /// token called while the stream settles finds `multicallTake` Locked, as it finds every entry. The walk settles
    /// nothing, and run from there nothing would book what it fills: the second maker's ask, which the token's call
    /// names, would read filled, paid by nobody. The stream buys the first ask through the wallet, so the base it
    /// bought is pushed, and the token calls back from inside that transfer.
    function test_multicall_take_is_locked_while_the_stream_settles() public {
        ReentrantToken rt = new ReentrantToken();
        MarketWord c2 = book.configOf(book.listMarketQuote(address(rt), address(quote), 50, 6, 1, 0));
        address[2] memory sellers = [address(0xA11CE), address(0xB0B)];
        for (uint256 i; i < 2; ++i) {
            rt.mint(sellers[i], 5 * LOT);
            vm.startPrank(sellers[i]);
            rt.approve(address(book), type(uint256).max);
            book.deposit(address(rt), 5 * LOT);
            book.place(OloOps.key(c2), OloOps.placeW(false, T, 5 * LOT, uint32(1 + i), 0));
            vm.stopPrank();
        }
        bytes memory second = OloOps.takeOp(0, true, 0, 5 * LOT, 0, OloOps.poolList(OloOps.poolEntry(2, T)));
        rt.arm(address(book), abi.encodePacked(bytes4(keccak256("multicallTake()")), MarketWord.unwrap(c2), second));
        bytes memory first = OloOps.takeOp(0, true, 0, 5 * LOT, 0, OloOps.poolList(OloOps.poolEntry(1, T)));
        vm.prank(taker);
        book.multicall(0x02, bytes.concat(OloOps.header(c2), first));
        assertEq(rt.attempts(), 1, "the token called back");
        assertFalse(rt.lastOk(), "multicallTake ran inside the settlement");
        assertEq(bytes4(rt.lastRevert()), IOloBookBase.Locked.selector);
        assertEq(rt.balanceOf(taker), 5 * LOT, "the stream's own take settled");
        (, uint256 open, uint256 filled,,) = book.orderOf(c2, 2);
        assertEq(open, 5 * LOT, "the second ask untouched");
        assertEq(filled, 0);
    }

    /// A policy asked from inside a TAKE op calls `multicallTake` back while the lock reads LOCK_TAKE_OP, to take 3
    /// lots of the open market's ask unpaid (no policy there, so the walk runs): the static call refuses the walk's
    /// first write, the policy admits the taker, and the TAKE op fills its 1 lot in the proprietary market and nothing
    /// else moves.
    function test_a_call_back_from_inside_a_take_op_moves_nothing() public {
        ReenteringPolicy policy = new ReenteringPolicy(address(book));
        address lister = address(0x1157);
        book.setProprietaryListingAllowed(lister, true);
        vm.prank(lister);
        uint32 pm = book.listMarketQuoteProprietary(address(base), address(quote), 50, 6, 1, 0, address(policy));
        MarketWord pc = book.configOf(pm);
        address a = _maker();
        uint32 pos = _pos();
        vm.prank(a);
        book.place(OloOps.key(pc), OloOps.placeW(false, T + 1, 5 * LOT, pos, 0));
        policy.set(abi.encodePacked(bytes4(keccak256("multicallTake()")), MarketWord.unwrap(c), _buy(asks[0], 3)));
        bytes memory list = OloOps.poolList(OloOps.poolEntry(pos, T + 1));
        vm.prank(taker);
        book.multicall(0, bytes.concat(OloOps.header(pc), OloOps.takeOp(0, true, 0, 1 * LOT, 0, list)));
        (, uint256 open, uint256 filled,,) = book.orderOf(pc, pos);
        assertEq(filled, 1 * LOT);
        assertEq(open, 4 * LOT);
        (, open, filled,,) = book.orderOf(c, posOf[asks[0]]);
        assertEq(filled, 0, "the open market's ask untouched");
        assertEq(open, 5 * LOT);
        assertEq(book.balanceOf(baseId, address(policy)) + base.balanceOf(address(policy)), 0);
    }

    function _call(uint256 value, bytes memory data) internal returns (bool ok) {
        vm.deal(address(this), value);
        (ok,) = address(book).call{value: value}(data);
    }

    function test_the_fallback_forwards_and_refuses_the_native_currency() public {
        bytes memory warm = abi.encodeWithSignature("warmPool(uint32,uint32,uint256)", m, uint32(100), uint256(1));
        assertFalse(_call(1, ""), "a plain transfer");
        assertFalse(_call(0, abi.encodeWithSignature("noSuchEntry()")), "a selector neither contract has");
        assertFalse(_call(1, warm), "value on a forwarded entry");
        assertTrue(_call(0, warm), "the same entry without");
    }

    /// The fallback forwards every selector OloBook does not define, so each external function of the extension is
    /// an entry of the OLO EVM contract, one added later too: the set is held here, read from the two artifacts.
    /// Fourteen are reached by the fallback. The extension's others are OloBook's own as well (the two listings, by
    /// their payable stubs, and the getters and ownership entries both inherit, which never reach the extension), each
    /// under one signature in both, so no entry of OloBook's hides another function of the extension behind its
    /// selector.
    function test_the_fallback_forwards_these_entries_and_no_other() public {
        string[14] memory forwarded = [
            "collectFees(address)",
            "flash(address,uint256,bytes)",
            "multicallTake()",
            "setCurrentListingFee(uint80)",
            "setFeeRecipient(address)",
            "setGlobalFeeFloor(uint32)",
            "setGlobalMakerShare(uint24)",
            "setMarketFee(uint256,uint24,uint64)",
            "setMarketMakerShare(uint256,uint48)",
            "setPairFeeFloor(address,address,uint32,bool)",
            "setPairMakerShare(address,address,uint40,bool)",
            "setProprietaryListingAllowed(address,bool)",
            "settlePositionToAddress(uint256,uint256,address)",
            "warmPool(uint32,uint32,uint256)"
        ];
        bool hirun = vm.exists(BOOK) && vm.exists(EXT);
        string[] memory own =
            vm.parseJsonKeys(vm.readFile(hirun ? BOOK : "out/OloBook.sol/OloBook.json"), ".methodIdentifiers");
        string[] memory ext =
            vm.parseJsonKeys(vm.readFile(hirun ? EXT : "out/OloBookExt.sol/OloBookExt.json"), ".methodIdentifiers");
        uint256 reached;
        for (uint256 i; i < ext.length; ++i) {
            bytes4 selector = bytes4(keccak256(bytes(ext[i])));
            bool ownToo;
            for (uint256 j; j < own.length; ++j) {
                if (bytes4(keccak256(bytes(own[j]))) != selector) continue;
                assertEq(own[j], ext[i], "OloBook answers an extension selector under another signature");
                ownToo = true;
            }
            if (ownToo) continue;
            bool listed;
            for (uint256 k; k < forwarded.length; ++k) {
                if (keccak256(bytes(forwarded[k])) == keccak256(bytes(ext[i]))) listed = true;
            }
            assertTrue(listed, string.concat("the fallback reaches an entry not listed here: ", ext[i]));
            ++reached;
        }
        assertEq(reached, forwarded.length, "an entry listed here is no longer reached by the fallback");
    }
}
