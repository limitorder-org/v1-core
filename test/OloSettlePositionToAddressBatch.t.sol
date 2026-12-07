// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {OloBase} from "./OloBase.sol";
import {OloOps} from "./OloOps.sol";
import {IOloBookBase} from "../src/interfaces/IOloBookBase.sol";
import {IOloBookRelease} from "../src/interfaces/IOloBookRelease.sol";
import {BatchLib} from "../src/OloTypes.sol";

/// `settlePositionToAddress` with the batch bit (205): a batch cancel or claim whose release is transferred to a named
/// wallet. Against the same slot's `manageBatchSubs` with WALLET by its maker on the same state: the recipient gets
/// exactly what the maker's wallet would, the maker's wallet and accounts do not move, the slot's two words and the
/// contract's events are the same. Then its guards (the batch params' zero bits one at a time, which hold
/// RELEASE_BATCH_ZERO_BITS to its layout), the batch bit itself, and a call on the extension's own address.
contract OloSettlePositionToAddressBatchTest is OloBase {
    address internal constant TO = address(0x7E1EA5E);
    uint16 internal constant SLOT = 7;
    uint256 internal constant BATCH = 1 << 205;

    address maker; // slot 7: sub-order 0 an ask of 2 LOT at T, sub-order 1 a bid of 2 LOT at T - 1; 1 LOT of each filled

    function setUp() public {
        _deploy();
        vm.startPrank(taker);
        book.deposit(address(base), 1e24);
        book.deposit(address(quote), 1e24);
        vm.stopPrank();
        maker = _maker();
        uint256[4] memory orders;
        orders[0] = OloOps.sub(T, 2 * LOT);
        orders[1] = OloOps.sub(T - 1, 2 * LOT);
        uint256[3] memory w = OloOps.withSides(OloOps.batchW(OloOps.POST, false, SLOT, 0, 0, orders), 0x2);
        vm.prank(maker);
        book.manageBatchSubs(OloOps.key(c), w[0], [w[1], w[2]]);
        vm.startPrank(taker);
        book.take(
            OloOps.key(c),
            OloOps.batchList(OloOps.slotGroup(maker, SLOT, 0x1, [uint256(T), 0, 0, 0])),
            OloOps.tagW(c, OloOps.takeW(true, LOT, 0))
        );
        book.take(
            OloOps.key(c),
            OloOps.batchList(OloOps.slotGroup(maker, SLOT, 0x2, [uint256(0), T - 1, 0, 0])),
            OloOps.tagW(c, OloOps.takeW(false, LOT, 0))
        );
        vm.stopPrank();
    }

    /// `manageBatchSubs`'s params of `kind` on SLOT, without the batch bit.
    function _params(uint8 kind, uint8 flags, uint8 mask) internal view returns (uint256) {
        return OloOps.tagW(c, OloOps.maskW(kind, SLOT, flags, mask)[0]);
    }

    /// The release of `params` with the batch bit, paid to `to`: it returns no proceeds.
    function _release(address who, uint256 params, address to) internal {
        vm.prank(who);
        uint256 proceeds = IOloBookRelease(address(book)).settlePositionToAddress(OloOps.key(c), params | BATCH, to);
        assertEq(proceeds, 0, "a batch release returns no proceeds");
    }

    function _bookLogs(Vm.Log[] memory logs) internal view returns (bytes32[] memory h) {
        uint256 n;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(book)) ++n;
        }
        h = new bytes32[](n);
        n = 0;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(book)) h[n++] = keccak256(abi.encode(logs[i].topics, logs[i].data));
        }
    }

    struct Seen {
        uint256 baseOut;
        uint256 quoteOut;
        uint256 makerBase;
        uint256 makerQuote;
        uint256 acctBase;
        uint256 acctQuote;
        uint256 word;
        uint256 set;
        bytes32[] logs;
    }

    function _balances(address paid) internal view returns (Seen memory s) {
        s.baseOut = base.balanceOf(paid);
        s.quoteOut = quote.balanceOf(paid);
        s.makerBase = base.balanceOf(maker);
        s.makerQuote = quote.balanceOf(maker);
        s.acctBase = book.balanceOf(baseId, maker);
        s.acctQuote = book.balanceOf(quoteId, maker);
    }

    /// The maker's `manageBatchSubs` of `kind` with WALLET, then the same release paid to TO, on the same state.
    function _same(uint8 kind, uint8 mask) internal {
        uint256 snap = vm.snapshotState();
        Seen memory w0 = _balances(maker);
        vm.recordLogs();
        vm.prank(maker);
        book.manageBatchSubs(OloOps.key(c), _params(kind, 0x02, mask), [uint256(0), 0]);
        Seen memory w = _balances(maker);
        w.logs = _bookLogs(vm.getRecordedLogs());
        (w.word, w.set) = book.batchOf(c, maker, SLOT);
        vm.revertToState(snap);
        Seen memory p0 = _balances(TO);
        vm.recordLogs();
        _release(maker, _params(kind, 0, kind == OloOps.CLAIM ? 0 : mask), TO);
        Seen memory p = _balances(TO);
        p.logs = _bookLogs(vm.getRecordedLogs());
        (p.word, p.set) = book.batchOf(c, maker, SLOT);
        assertGt(w.baseOut + w.quoteOut, w0.baseOut + w0.quoteOut, "the wallet call paid something");
        assertEq(p.baseOut - p0.baseOut, w.baseOut - w0.baseOut, "TO gets the base the maker's wallet would");
        assertEq(p.quoteOut - p0.quoteOut, w.quoteOut - w0.quoteOut, "TO gets the quote the maker's wallet would");
        assertEq(p.makerBase, p0.makerBase, "the maker's wallet holds still");
        assertEq(p.makerQuote, p0.makerQuote, "the maker's wallet holds still");
        assertEq(p.acctBase, w0.acctBase, "the maker's base account untouched");
        assertEq(p.acctQuote, w0.acctQuote, "the maker's quote account untouched");
        assertEq(w.acctBase, w0.acctBase);
        assertEq(w.acctQuote, w0.acctQuote);
        assertEq(p.word, w.word, "the slot's main word");
        assertEq(p.set, w.set, "the slot's settlement word");
        assertEq(p.logs.length, w.logs.length, "the contract's events");
        for (uint256 i; i < p.logs.length; ++i) {
            assertEq(p.logs[i], w.logs[i], "the contract's events");
        }
        vm.revertToState(snap);
    }

    function test_claim_as_wallet_claim() public {
        _same(OloOps.CLAIM, 0);
    }

    function test_cancel_both_as_wallet_cancel() public {
        _same(OloOps.CANCEL, 0x3);
    }

    function test_cancel_ask_alone_as_wallet_cancel() public {
        _same(OloOps.CANCEL, 0x1);
    }

    function test_cancel_bid_alone_as_wallet_cancel() public {
        _same(OloOps.CANCEL, 0x2);
    }

    /// A claim, then a cancel of what is left, each paid to TO: the slot ends empty and the maker's accounts never move.
    function test_claim_then_cancel() public {
        uint256 acctBase = book.balanceOf(baseId, maker);
        uint256 acctQuote = book.balanceOf(quoteId, maker);
        _release(maker, _params(OloOps.CLAIM, 0, 0), TO);
        _release(maker, _params(OloOps.CANCEL, 0, 0x3), TO);
        (uint256 word,) = book.batchOf(c, maker, SLOT);
        assertEq(BatchLib.liveMask(word), 0, "every sub-order emptied");
        assertEq(book.balanceOf(baseId, maker), acctBase);
        assertEq(book.balanceOf(quoteId, maker), acctQuote);
        assertGt(base.balanceOf(TO), 0);
        assertGt(quote.balanceOf(TO), 0);
    }

    function test_guards() public {
        bytes4 badAddress = IOloBookBase.BadAddress.selector;
        uint256 cancel = _params(OloOps.CANCEL, 0, 0x3);
        vm.expectRevert(badAddress);
        _release(maker, cancel, address(0));
        vm.expectRevert(badAddress);
        _release(maker, cancel, address(book));
        // a post, a replace and a modify are no release
        for (uint8 kind; kind <= 2; ++kind) {
            vm.expectRevert(IOloBookBase.BadBatch.selector);
            _release(maker, _params(kind, 0, 0x1), TO);
        }
        vm.expectRevert(IOloBookBase.BadBatch.selector);
        _release(maker, _params(5, 0, 0x1), TO);
        // a claim's mask, which it does not read
        vm.expectRevert(IOloBookBase.BadFlags.selector);
        _release(maker, _params(OloOps.CLAIM, 0, 0x1), TO);
        // a cancel naming no sub-order
        vm.expectRevert(IOloBookBase.BadBatch.selector);
        _release(maker, _params(OloOps.CANCEL, 0, 0), TO);
        // another caller's slot of the same number holds nothing: the slot is the caller's
        vm.expectRevert(IOloBookBase.NoOrder.selector);
        _release(taker, cancel, TO);
        vm.expectRevert(IOloBookBase.NothingToClaim.selector);
        _release(taker, _params(OloOps.CLAIM, 0, 0), TO);
    }

    /// Every bit a cancel and a claim leave alone must be zero: the flags byte (20-27: the payout is `to`) and 32-204
    /// (the ticks, the sides, the unread bits), one at a time, for both kinds. The slot is untouched: both still pay.
    function test_batch_zero_bits() public {
        uint256 cancel = _params(OloOps.CANCEL, 0, 0x3);
        uint256 claim = _params(OloOps.CLAIM, 0, 0);
        for (uint256 b = 20; b < 205; ++b) {
            if (b >= 28 && b < 32) continue; // the mask
            vm.expectRevert(IOloBookBase.BadFlags.selector);
            _release(maker, cancel | (1 << b), TO);
            vm.expectRevert(IOloBookBase.BadFlags.selector);
            _release(maker, claim | (1 << b), TO);
        }
        _release(maker, claim, TO);
        _release(maker, cancel, TO);
        assertGt(base.balanceOf(TO), 0);
        assertGt(quote.balanceOf(TO), 0);
    }

    /// Without the batch bit the same params are a position's: here one that holds no order, so the slot is not
    /// touched.
    function test_the_batch_bit_selects_the_slot() public {
        uint256 cancel = _params(OloOps.CANCEL, 0, 0x3);
        vm.prank(maker);
        vm.expectRevert(IOloBookBase.NoOrder.selector);
        IOloBookRelease(address(book)).settlePositionToAddress(OloOps.key(c), cancel | (1 << 40), TO);
        (uint256 word0, uint256 set0) = book.batchOf(c, maker, SLOT);
        _release(maker, cancel, TO);
        (uint256 word1, uint256 set1) = book.batchOf(c, maker, SLOT);
        assertTrue(word1 != word0 || set1 != set0, "the slot released");
    }

    /// The fallback forwards it; called on the extension's own address it finds no slot.
    function test_on_the_extension_itself() public {
        address ext = book.ext();
        vm.prank(maker);
        vm.expectRevert(IOloBookBase.NoOrder.selector);
        IOloBookRelease(ext).settlePositionToAddress(OloOps.key(c), _params(OloOps.CANCEL, 0, 0x3) | BATCH, TO);
    }
}
