// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {OloBase} from "./OloBase.sol";
import {OloOps} from "./OloOps.sol";

/// The multicall TAKE op against the entries it stands for, from the same state, over orders the seed draws: a TAKE op
/// against `take`, a TAKE op with REST against `takeThenRest`, and a stream of TAKE ops and maker ops against the same
/// calls made one by one. The op's walk is `take`'s, run in the extension and settled by the multicall's ledger; a
/// take's rule is also written out in `takeAndPay`, `takeThenRest`, `multicallTake` and `_takeRestOp`, and these hold
/// the copies to one behaviour: the same balances, pots, order words and logs, or the same revert.
/// The orders: six makers' pool orders, either side, at T - 5 .. T + 5 (decades 37 and 38, so a take's sum crosses a
/// decade), and one maker's batch slot of four sub-orders, each on its own side at T - 3 .. T + 3; amounts from 2 wei
/// to 6e20 base wei (q from 0 to 12). The list names them all, the pool segment or the batch one first, each entry's
/// tick the order's own or one off it either way (so some orders are skipped as worse than their entry).
contract OloTakeOpFuzzTest is OloBase {
    address slotMaker;

    function setUp() public {
        _deploy();
        vm.startPrank(taker);
        book.deposit(address(base), 1e26);
        book.deposit(address(quote), 1e26);
        vm.stopPrank();
    }

    /// The seed's `i`th draw.
    function _draw(uint256 seed, uint256 i) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(seed, i)));
    }

    /// An amount in base wei (a take's quote-mode amount too): a few wei, whole lots, about 1e12 (q 3) or about 5e20
    /// (q 12).
    function _amount(uint256 r) internal pure returns (uint256) {
        uint256 kind = r % 4;
        r >>= 8;
        if (kind == 0) return 2 + r % 5000;
        if (kind == 1) return LOT * (1 + r % 9);
        if (kind == 2) return 1e12 + r % 1e12;
        return 5e20 + r % 1e20;
    }

    /// Rests the orders (the pool's at positions 1000 .. 1005, the slot the maker's slot 0) and returns the list.
    function _rest(uint256 seed) internal returns (bytes memory list) {
        bytes memory entries;
        for (uint256 i; i < 6; ++i) {
            uint256 r = _draw(seed, i);
            uint256 tick = T - 5 + (r >> 8) % 11;
            address a = _maker();
            uint32 pos = _pos();
            vm.prank(a);
            book.place(OloOps.key(c), OloOps.placeW(r & 1 != 0, tick, _amount(r >> 16), pos, 0));
            entries = bytes.concat(entries, OloOps.poolEntry(pos, tick + (r >> 60) % 3 - 1));
        }
        slotMaker = _maker();
        uint256[4] memory orders;
        uint256[4] memory bounds;
        uint256 rs = _draw(seed, 100);
        for (uint256 i; i < 4; ++i) {
            uint256 r = _draw(seed, 101 + i);
            uint256 tick = T - 3 + (r >> 8) % 7;
            orders[i] = OloOps.sub(tick, _amount(r >> 16));
            bounds[i] = tick + (r >> 60) % 3 - 1;
        }
        vm.prank(slotMaker);
        _mb(c, OloOps.withSides(OloOps.batchW(OloOps.POST, false, 0, 0, 0, orders), uint8(rs & 0xf)));
        bytes memory groups = OloOps.slotGroup(slotMaker, 0, uint8(1 + (rs >> 8) % 15), bounds);
        list = (rs >> 16) & 1 == 0
            ? bytes.concat(OloOps.poolList(entries), OloOps.batchList(groups))
            : bytes.concat(OloOps.batchList(groups), OloOps.poolList(entries));
    }

    /// What a call leaves: whether it passed and what it returned (compared when it reverted: the revert's data), the
    /// taker's base and quote in its accounts and its wallet, the two pots, a hash of every position word in play
    /// (ten past the last handed out, where a probing rest may land) and of the slot's two words, and a hash of the
    /// OLO EVM contract's logs.
    struct Left {
        bool ok;
        bytes ret;
        uint256[6] bal;
        bytes32 words;
        bytes32 logs;
    }

    function _left(bool ok, bytes memory ret, Vm.Log[] memory logs) internal view returns (Left memory s) {
        s.ok = ok;
        s.ret = ret;
        s.bal = [
            book.balanceOf(baseId, taker),
            book.balanceOf(quoteId, taker),
            base.balanceOf(taker),
            quote.balanceOf(taker),
            book.balanceOf(baseId, address(0)),
            book.balanceOf(quoteId, address(0))
        ];
        bytes memory w;
        for (uint32 p = 1000; p < nextPos + 10; ++p) {
            w = bytes.concat(w, bytes32(book.orderWord(c, p)));
        }
        (uint256 word, uint256 set) = book.batchOf(c, slotMaker, 0);
        s.words = keccak256(bytes.concat(w, bytes32(word), bytes32(set)));
        bytes memory l;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(book)) {
                l = bytes.concat(l, keccak256(abi.encode(logs[i].topics, logs[i].data)));
            }
        }
        s.logs = keccak256(l);
    }

    /// Both passed and left the same, or both reverted with the same data.
    function _same(Left memory a, Left memory b) internal pure {
        assertEq(b.ok, a.ok, "one reverts, the other does not");
        if (!a.ok) {
            assertEq(b.ret, a.ret, "the revert's data");
            return;
        }
        for (uint256 i; i < 6; ++i) {
            assertEq(b.bal[i], a.bal[i], "a balance");
        }
        assertEq(b.words, a.words, "the order words");
        assertEq(b.logs, a.logs, "the logs");
    }

    /// The taker's settle, as a take's mode bits and as the multicall's SettleFlags: the accounts, the wallet, AUTO,
    /// and AUTO paid out to the wallet.
    function _settles(uint256 kind) internal pure returns (uint8 mode, uint8 flags) {
        if (kind == 1) return (0x01, 0x02);
        if (kind == 2) return (0x04, 0x04);
        if (kind == 3) return (0x05, 0x06);
        return (0, 0);
    }

    /// Half the seeds leave the taker's accounts a lot each: AUTO then pulls from the wallet, and a settle on the
    /// accounts is short (InsufficientBalance from both).
    function _drain(uint256 r) internal {
        if (r & 1 == 0) return;
        vm.startPrank(taker);
        book.withdraw(address(base), book.balanceOf(baseId, taker) - LOT);
        book.withdraw(address(quote), book.balanceOf(quoteId, taker) - LOT);
        vm.stopPrank();
    }

    // ------------------------------------------------------------ a TAKE op against `take`

    function testFuzz_a_take_op_is_take(uint256 seed) public {
        _takeBothWays(seed);
    }

    /// `take` and a multicall of the same take as one TAKE op: base or quote mode, fill-or-kill with any tolerance, each
    /// settle. Returns whether they passed and whether anything filled.
    function _takeBothWays(uint256 seed) internal returns (bool passed, bool filled) {
        bytes memory list = _rest(seed);
        uint256 r = _draw(seed, 200);
        _drain(r >> 200);
        bool buy = r & 1 != 0;
        uint8 opFlags = ((r >> 1) & 1 != 0 ? OloOps.QUOTE : 0) | ((r >> 2) & 1 != 0 ? OloOps.FOK : 0);
        (uint8 mode, uint8 settle) = _settles((r >> 3) % 4);
        uint256 amount = _amount(r >> 8);
        uint256 maxLeft = (r >> 5) & 1 != 0 ? 0 : (r >> 100) % (amount + 1);
        Vm.Log[] memory none;
        bytes32 before = _left(true, "", none).words;
        uint256 snap = vm.snapshotState();
        vm.recordLogs();
        vm.prank(taker);
        (bool ok, bytes memory ret) = address(book)
            .call(
                abi.encodeCall(
                    book.take, (OloOps.key(c), list, OloOps.tagW(c, OloOps.takeW(buy, amount, mode | opFlags, maxLeft)))
                )
            );
        Left memory a = _left(ok, ret, vm.getRecordedLogs());
        vm.revertToState(snap);
        vm.recordLogs();
        vm.prank(taker);
        (ok, ret) = address(book)
            .call(abi.encodeCall(book.multicall, (settle, _mc(OloOps.takeOp(0, buy, opFlags, amount, maxLeft, list)))));
        _same(a, _left(ok, ret, vm.getRecordedLogs()));
        return (a.ok, a.ok && a.words != before);
    }

    // ------------------------------------------------------------ REST against `takeThenRest`

    function testFuzz_a_take_op_with_rest_is_take_then_rest(uint256 seed) public {
        _restBothWays(seed);
    }

    /// `takeThenRest` and a multicall of one TAKE op with REST: any probes, a limit that is a maker's tick near T or
    /// none a maker may rest at (0 and 1), the rest's position a free one or one of the six orders' (which the probes
    /// may or may not clear). Returns whether they passed and whether anything filled or rested.
    function _restBothWays(uint256 seed) internal returns (bool passed, bool moved) {
        bytes memory list = _rest(seed);
        uint256 r = _draw(seed, 300);
        _drain(r >> 200);
        bool buy = r & 1 != 0;
        (uint8 mode, uint8 settle) = _settles((r >> 3) % 4);
        uint8 probes = uint8((r >> 8) % 8);
        uint256 amount = _amount(r >> 16);
        uint256 kind = (r >> 120) % 10;
        uint256 limit = kind == 0 ? 1 : kind == 1 ? 0 : T - 4 + (r >> 128) % 9;
        uint32 pos = (r >> 140) & 1 != 0 ? nextPos + uint32((r >> 150) % 3) : uint32(1000 + (r >> 144) % 6);
        Vm.Log[] memory none;
        bytes32 before = _left(true, "", none).words;
        uint256 snap = vm.snapshotState();
        vm.recordLogs();
        vm.prank(taker);
        (bool ok, bytes memory ret) = address(book)
            .call(
                abi.encodeCall(
                    book.takeThenRest,
                    (OloOps.key(c), list, OloOps.tagW(c, OloOps.restW(buy, amount, limit, mode | (probes << 4), pos)))
                )
            );
        Left memory a = _left(ok, ret, vm.getRecordedLogs());
        vm.revertToState(snap);
        vm.recordLogs();
        vm.prank(taker);
        (ok, ret) = address(book)
            .call(
                abi.encodeCall(
                    book.multicall, (settle, _mc(OloOps.takeRestOp(0, buy, probes, amount, limit, pos, list)))
                )
            );
        _same(a, _left(ok, ret, vm.getRecordedLogs()));
        return (a.ok, a.ok && a.words != before);
    }

    // ------------------------------------------------------------ a stream against its calls one by one

    /// A stream's calls: each as an entry's calldata, and the same as ops.
    bytes[] calls;
    bytes ops;

    function _add(bytes memory call_, bytes memory op) internal {
        calls.push(call_);
        ops = bytes.concat(ops, op);
    }

    /// Three orders of the taker's own, either side, which its takes may fill, and the list's segment naming them.
    function _own(uint256 seed) internal returns (uint32[3] memory mine, bytes memory segment) {
        for (uint256 i; i < 3; ++i) {
            uint256 r = _draw(seed, 400 + i);
            uint256 tick = T - 5 + (r >> 8) % 11;
            mine[i] = _pos();
            vm.prank(taker);
            book.place(OloOps.key(c), OloOps.placeW(r & 1 != 0, tick, _amount(r >> 16), mine[i], 0));
            segment = bytes.concat(segment, OloOps.poolEntry(mine[i], tick));
        }
        segment = OloOps.poolList(segment);
    }

    /// One to three takes over the list, in base or quote mode, the last one maybe a `takeThenRest`.
    function _addTakes(uint256 seed, bytes memory list) internal {
        uint256 takes = 1 + _draw(seed, 500) % 3;
        for (uint256 j; j < takes; ++j) {
            uint256 r = _draw(seed, 501 + j);
            bool buy = r & 1 != 0;
            uint256 amount = _amount(r >> 8);
            if (j == takes - 1 && (r >> 1) & 1 != 0) {
                uint256 limit = T - 4 + (r >> 128) % 9;
                uint32 pos = nextPos + 5;
                _add(
                    abi.encodeCall(
                        book.takeThenRest,
                        (OloOps.key(c), list, OloOps.tagW(c, OloOps.restW(buy, amount, limit, 0, pos)))
                    ),
                    OloOps.takeRestOp(0, buy, 0, amount, limit, pos, list)
                );
            } else {
                uint8 opFlags = (r >> 2) & 1 != 0 ? OloOps.QUOTE : 0;
                _add(
                    abi.encodeCall(
                        book.take, (OloOps.key(c), list, OloOps.tagW(c, OloOps.takeW(buy, amount, opFlags)))
                    ),
                    OloOps.takeOp(0, buy, opFlags, amount, 0, list)
                );
            }
        }
    }

    /// For each of the taker's orders nothing, a cancel, a claim or a modify; then a place, a deposit and a withdrawal.
    function _addMakerOps(uint256 seed, uint32[3] memory mine) internal {
        for (uint256 i; i < 3; ++i) {
            uint256 r = _draw(seed, 600 + i);
            uint256 kind = r % 4;
            if (kind == 0) continue;
            if (kind == 1) {
                _add(
                    abi.encodeCall(book.cancel, (OloOps.key(c), OloOps.tagW(c, OloOps.posW(mine[i], 0)))),
                    OloOps.cancel(0, mine[i])
                );
            } else if (kind == 2) {
                _add(
                    abi.encodeCall(book.claim, (OloOps.key(c), OloOps.tagW(c, OloOps.posW(mine[i], 0)))),
                    OloOps.claim(0, mine[i])
                );
            } else {
                uint256 tick = T - 5 + (r >> 8) % 11;
                uint256 amount = _amount(r >> 16);
                _add(
                    abi.encodeCall(
                        book.modify, (OloOps.key(c), OloOps.tagW(c, OloOps.modifyW(mine[i], tick, amount, 0)))
                    ),
                    OloOps.modify(0, mine[i], tick, amount)
                );
            }
        }
        uint256 rp = _draw(seed, 700);
        uint256 placeTick = T - 5 + (rp >> 8) % 11;
        uint256 placeAmount = _amount(rp >> 16);
        uint32 placePos = nextPos + 6;
        _add(
            abi.encodeCall(
                book.place, (OloOps.key(c), OloOps.placeW(rp & 1 != 0, placeTick, placeAmount, placePos, 0))
            ),
            OloOps.place(0, placeTick, rp & 1 != 0, placeAmount, placePos)
        );
        _add(abi.encodeCall(book.deposit, (address(base), 12_345)), OloOps.deposit(baseId, 12_345));
        _add(abi.encodeCall(book.withdraw, (address(quote), 6_789)), OloOps.withdraw(quoteId, 6_789));
    }

    function testFuzz_a_stream_settles_as_its_calls_one_by_one(uint256 seed) public {
        _streamBothWays(seed);
    }

    /// The takes and the maker's calls one by one, each settled on the accounts as it runs, and the same as one
    /// multicall, whose ledger nets them and settles once a token: the same accounts, pots and order words (the logs
    /// differ: a stream logs its maker ops as one Ops event). A single call may fail (nothing to claim, a modify that
    /// changes nothing, a sell below its fee, a rest's position busy): the seed then has no stream to compare, and the
    /// function returns false.
    function _streamBothWays(uint256 seed) internal returns (bool compared) {
        bytes memory list = _rest(seed);
        (uint32[3] memory mine, bytes memory segment) = _own(seed);
        _addTakes(seed, bytes.concat(segment, list));
        _addMakerOps(seed, mine);
        uint256 snap = vm.snapshotState();
        bool ok;
        bytes memory ret;
        for (uint256 i; i < calls.length; ++i) {
            vm.prank(taker);
            (ok, ret) = address(book).call(calls[i]);
            if (!ok) return false;
        }
        Vm.Log[] memory none;
        Left memory a = _left(true, "", none);
        vm.revertToState(snap);
        vm.prank(taker);
        (ok, ret) = address(book).call(abi.encodeCall(book.multicall, (0, _mc(ops))));
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(ret, 0x20), mload(ret))
            }
        }
        _same(a, _left(true, "", none));
        return true;
    }

    // ------------------------------------------------------------ the fuzzes compare something

    /// Thirty seeds of each: most takes pass and fill, most REST calls pass and fill or rest (the others revert alike:
    /// a limit no maker may rest at, a busy position, a short account), and most streams have every single call pass.
    function test_the_fuzzes_reach_fills_rests_and_streams() public {
        uint256[3] memory n;
        for (uint256 seed = 1; seed <= 30; ++seed) {
            uint256 snap = vm.snapshotState();
            (, bool moved) = _takeBothWays(seed);
            if (moved) ++n[0];
            vm.revertToState(snap);
            snap = vm.snapshotState();
            (, moved) = _restBothWays(seed);
            if (moved) ++n[1];
            vm.revertToState(snap);
            snap = vm.snapshotState();
            if (_streamBothWays(seed)) ++n[2];
            vm.revertToState(snap);
        }
        assertGt(n[0], 10, "takes that filled");
        assertGt(n[1], 10, "rests that filled or rested");
        assertGt(n[2], 10, "streams compared");
    }
}
