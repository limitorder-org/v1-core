// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {OloBase} from "./OloBase.sol";
import {OloOps} from "./OloOps.sol";
import {FailingToken} from "./utils/HostileTokens.sol";
import {IOloBookBase} from "../src/interfaces/IOloBookBase.sol";
import {IOloBookRelease} from "../src/interfaces/IOloBookRelease.sol";
import {MarketWord} from "../src/interfaces/MarketWord.sol";

/// `settlePositionToAddress`: a claim or a cancel whose release is transferred to a named wallet. Against the same
/// order's claim or cancel with WALLET by its maker on the same state: the recipient gets exactly what the maker's
/// wallet would, the maker's wallet and accounts do not move, the order's word, the return and the contract's events
/// are the same, and the return is the proceeds Claimed carries, for a cancel as for a claim. Then its guards (the
/// recipient, the params' zero bits, the order's owner), a push that fails (the only one, or the second of two), the
/// fallback that forwards it (every other call still reverts as before), and a call on the extension's own address.
contract OloSettlePositionToAddressTest is OloBase {
    address internal constant TO = address(0x7E1EA5E);
    uint256 internal constant CANCEL = 1 << 40;

    address ask; // an ask of 2 LOT at T, 1 LOT of it filled
    address bid; // a bid of 2 LOT at T - 1, 1 LOT of it filled

    function setUp() public {
        _deploy();
        vm.startPrank(taker);
        book.deposit(address(base), 1e24);
        book.deposit(address(quote), 1e24);
        vm.stopPrank();
        ask = _plain(T, false, 2 * LOT);
        bid = _plain(T - 1, true, 2 * LOT);
        vm.startPrank(taker);
        book.take(OloOps.key(c), OloOps.poolList(_poolEntry(ask)), OloOps.tagW(c, OloOps.takeW(true, LOT, 0)));
        book.take(OloOps.key(c), OloOps.poolList(_poolEntry(bid)), OloOps.tagW(c, OloOps.takeW(false, LOT, 0)));
        vm.stopPrank();
    }

    function _params(address maker, bool cancel) internal view returns (uint256) {
        return OloOps.tagW(c, OloOps.posW(posOf[maker], 0)) | (cancel ? CANCEL : 0);
    }

    function _release(address maker, uint256 params, address to) internal returns (uint256) {
        vm.prank(maker);
        return IOloBookRelease(address(book)).settlePositionToAddress(OloOps.key(c), params, to);
    }

    /// The contract's own logs in `logs`, as (topics, data) hashes.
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

    /// The proceeds of the contract's Claimed log among `logs`, 0 when it logged none.
    function _claimedProceeds(Vm.Log[] memory logs) internal view returns (uint256 proceeds) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(book) && logs[i].topics[0] == IOloBookBase.Claimed.selector) {
                (, proceeds) = abi.decode(logs[i].data, (uint256, uint256));
            }
        }
    }

    struct Seen {
        uint256 ret;
        uint256 baseOut; // to the wallet paid: the maker's (WALLET) or TO
        uint256 quoteOut;
        uint256 makerBase; // the maker's wallet
        uint256 makerQuote;
        uint256 acctBase; // the maker's accounts
        uint256 acctQuote;
        uint256 word;
        bytes32[] logs;
    }

    function _balances(address maker, address paid) internal view returns (Seen memory s) {
        s.baseOut = base.balanceOf(paid);
        s.quoteOut = quote.balanceOf(paid);
        s.makerBase = base.balanceOf(maker);
        s.makerQuote = quote.balanceOf(maker);
        s.acctBase = book.balanceOf(baseId, maker);
        s.acctQuote = book.balanceOf(quoteId, maker);
    }

    /// `maker`'s claim or cancel with WALLET, then the same release paid to TO, on the same state.
    function _same(address maker, bool cancel) internal {
        uint32 pos = posOf[maker];
        uint256 snap = vm.snapshotState();
        // the maker's own call, paid to its wallet
        Seen memory w0 = _balances(maker, maker);
        vm.recordLogs();
        vm.prank(maker);
        uint256 r;
        if (cancel) book.cancel(OloOps.key(c), OloOps.tagW(c, OloOps.posW(pos, 0x02)));
        else r = book.claim(OloOps.key(c), OloOps.tagW(c, OloOps.posW(pos, 0x02)));
        Seen memory w = _balances(maker, maker);
        Vm.Log[] memory wLogs = vm.getRecordedLogs();
        w.logs = _bookLogs(wLogs);
        uint256 claimed = _claimedProceeds(wLogs);
        w.word = book.orderWord(c, pos);
        vm.revertToState(snap);
        // the release, paid to TO
        Seen memory p0 = _balances(maker, TO);
        vm.recordLogs();
        uint256 ret = _release(maker, _params(maker, cancel), TO);
        Seen memory p = _balances(maker, TO);
        p.logs = _bookLogs(vm.getRecordedLogs());
        p.word = book.orderWord(c, pos);
        assertGt(w.baseOut + w.quoteOut, w0.baseOut + w0.quoteOut, "the wallet call paid something");
        assertEq(p.baseOut - p0.baseOut, w.baseOut - w0.baseOut, "TO gets the base the maker's wallet would");
        assertEq(p.quoteOut - p0.quoteOut, w.quoteOut - w0.quoteOut, "TO gets the quote the maker's wallet would");
        assertEq(p.makerBase, p0.makerBase, "the maker's wallet holds still");
        assertEq(p.makerQuote, p0.makerQuote, "the maker's wallet holds still");
        assertEq(p.acctBase, w0.acctBase, "the maker's base account as the wallet call leaves it");
        assertEq(p.acctQuote, w0.acctQuote, "the maker's quote account as the wallet call leaves it");
        assertEq(w.acctBase, w0.acctBase);
        assertEq(w.acctQuote, w0.acctQuote);
        assertEq(p.word, w.word, "the order's word");
        // the return is the fills' proceeds, the amount Claimed carries: a cancel's as a claim's (the refund and the
        // maker's part of the fee are not in it)
        assertGt(claimed, 0, "the order has fills");
        assertEq(ret, claimed, "the proceeds Claimed carries");
        if (!cancel) assertEq(ret, r, "claim's proceeds");
        assertEq(p.logs.length, w.logs.length, "the contract's events");
        for (uint256 i; i < p.logs.length; ++i) {
            assertEq(p.logs[i], w.logs[i], "the contract's events");
        }
        vm.revertToState(snap);
    }

    function test_claim_ask_as_wallet_claim() public {
        _same(ask, false);
    }

    function test_claim_bid_as_wallet_claim() public {
        _same(bid, false);
    }

    /// A part-filled cancel releases both tokens: the open amount refunded and the fills' proceeds.
    function test_cancel_ask_as_wallet_cancel() public {
        _same(ask, true);
    }

    function test_cancel_bid_as_wallet_cancel() public {
        _same(bid, true);
    }

    /// An unfilled order's cancel refunds it whole to TO.
    function test_cancel_unfilled() public {
        address a = _plain(T + 5, false, LOT);
        uint256 b0 = base.balanceOf(TO);
        assertEq(_release(a, _params(a, true), TO), 0, "no fills, no proceeds: the refund is not in the return");
        assertEq(base.balanceOf(TO) - b0, LOT);
        vm.prank(a);
        vm.expectRevert(IOloBookBase.NoOrder.selector);
        book.cancel(OloOps.key(c), OloOps.tagW(c, OloOps.posW(posOf[a], 0)));
    }

    // ------------------------------------------------------------------ guards

    function test_recipient_zero_or_the_contract() public {
        uint256 p = _params(ask, false);
        vm.prank(ask);
        vm.expectRevert(IOloBookBase.BadAddress.selector);
        IOloBookRelease(address(book)).settlePositionToAddress(OloOps.key(c), p, address(0));
        vm.prank(ask);
        vm.expectRevert(IOloBookBase.BadAddress.selector);
        IOloBookRelease(address(book)).settlePositionToAddress(OloOps.key(c), p, address(book));
    }

    /// Every bit between the position and the tag but cancel (40) and the batch bit (205) must be zero: the flags
    /// byte (32-39) and 41-204. With the batch bit the params are a batch slot's (OloSettlePositionToAddressBatch):
    /// the ask's position read as one names no release.
    function test_zero_bits() public {
        uint256 p = _params(ask, false);
        for (uint256 b = 32; b < 205; ++b) {
            if (b == 40) continue;
            vm.prank(ask);
            vm.expectRevert(IOloBookBase.BadFlags.selector);
            IOloBookRelease(address(book)).settlePositionToAddress(OloOps.key(c), p | (1 << b), TO);
        }
        vm.prank(ask);
        vm.expectRevert();
        IOloBookRelease(address(book)).settlePositionToAddress(OloOps.key(c), p | (1 << 205), TO);
        // and the order is untouched: its release still pays
        assertGt(_release(ask, p, TO), 0);
    }

    function test_only_the_owner() public {
        vm.prank(bid);
        vm.expectRevert(IOloBookBase.NotOrderOwner.selector);
        IOloBookRelease(address(book)).settlePositionToAddress(OloOps.key(c), _params(ask, true), bid);
    }

    function test_no_order_and_nothing_to_claim() public {
        address a = _plain(T + 5, false, LOT);
        vm.prank(a);
        vm.expectRevert(IOloBookBase.NothingToClaim.selector);
        IOloBookRelease(address(book)).settlePositionToAddress(OloOps.key(c), _params(a, false), TO);
        _release(a, _params(a, true), TO);
        vm.prank(a);
        vm.expectRevert(IOloBookBase.NoOrder.selector);
        IOloBookRelease(address(book)).settlePositionToAddress(OloOps.key(c), _params(a, true), TO);
    }

    /// A token whose transfer to the recipient fails (false, or a revert with no data): the release reverts whole, the
    /// order and the accounts untouched, and the maker's own cancel into its account still works.
    function test_push_that_fails() public {
        FailingToken f = new FailingToken();
        MarketWord cf = book.configOf(book.listMarketQuote(address(f), address(quote), 50, 6, 1, 0));
        address mk = _maker();
        f.mint(mk, 10 * LOT);
        vm.startPrank(mk);
        f.approve(address(book), type(uint256).max);
        book.deposit(address(f), 10 * LOT);
        book.place(OloOps.key(cf), OloOps.placeW(false, T, LOT, 77, 0));
        vm.stopPrank();
        uint256 p = OloOps.tagW(cf, OloOps.posW(77, 0)) | CANCEL;
        for (uint8 how = 1; how <= 2; ++how) {
            f.fail(how);
            vm.prank(mk);
            vm.expectRevert();
            IOloBookRelease(address(book)).settlePositionToAddress(OloOps.key(cf), p, TO);
        }
        assertEq(f.balanceOf(TO), 0);
        vm.prank(mk);
        book.cancel(OloOps.key(cf), OloOps.tagW(cf, OloOps.posW(77, 0)));
        assertEq(book.balanceOf(book.tokenId(address(f)), mk), 10 * LOT);
    }

    /// What a release touches: `to`'s two tokens, the maker's two accounts, the quote's fee pot, the order's word.
    struct Held {
        uint256 toQuote;
        uint256 toBase;
        uint256 acctQuote;
        uint256 acctBase;
        uint256 potQuote;
        uint256 word;
    }

    function _held(MarketWord cf, FailingToken f, address mk) internal view returns (Held memory h) {
        uint256 fId = book.tokenId(address(f));
        h.toQuote = quote.balanceOf(TO);
        h.toBase = f.balanceOf(TO);
        h.acctQuote = book.balanceOf(quoteId, mk);
        h.acctBase = book.balanceOf(fId, mk);
        h.potQuote = book.balanceOf(quoteId, address(0));
        h.word = book.orderWord(cf, 77);
    }

    function _sameHeld(Held memory a, Held memory b, string memory what) internal pure {
        assertEq(a.toQuote, b.toQuote, string.concat(what, ": to's quote"));
        assertEq(a.toBase, b.toBase, string.concat(what, ": to's base"));
        assertEq(a.acctQuote, b.acctQuote, string.concat(what, ": the maker's quote account"));
        assertEq(a.acctBase, b.acctBase, string.concat(what, ": the maker's base account"));
        assertEq(a.potQuote, b.potQuote, string.concat(what, ": the quote's fee pot"));
        assertEq(a.word, b.word, string.concat(what, ": the order's word"));
    }

    /// A part-filled ask's cancel pays two tokens, the quote's proceeds first, then the base's refund. When the second
    /// push fails, the first is undone with it: `to` holds no quote, and the maker's accounts, the fee pot and the
    /// order's word are as before. Once the token transfers again, the same release pays the same amounts. The market
    /// is at a maker share of 5,000 bps, so the release writes the fee pot (at the fixture's 10,000 it would not): the
    /// fill's fee is split, the maker's half paid to `to` with the proceeds and the protocol's half to the pot.
    function test_second_push_that_fails() public {
        FailingToken f = new FailingToken();
        uint32 fm = book.listMarketQuote(address(f), address(quote), 50, 6, 1, 0);
        book.setMarketMakerShare(fm, 5_000);
        MarketWord cf = book.configOf(fm);
        address mk = _maker();
        f.mint(mk, 10 * LOT);
        vm.startPrank(mk);
        f.approve(address(book), type(uint256).max);
        book.deposit(address(f), 10 * LOT);
        book.place(OloOps.key(cf), OloOps.placeW(false, T, 2 * LOT, 77, 0));
        vm.stopPrank();
        vm.prank(taker);
        book.take(OloOps.key(cf), OloOps.poolList(OloOps.poolEntry(77, T)), OloOps.tagW(cf, OloOps.takeW(true, LOT, 0)));
        uint256 p = OloOps.tagW(cf, OloOps.posW(77, 0)) | CANCEL;
        Held memory before = _held(cf, f, mk);
        // the release when both tokens transfer
        uint256 snap = vm.snapshotState();
        vm.recordLogs();
        vm.prank(mk);
        uint256 ret = IOloBookRelease(address(book)).settlePositionToAddress(OloOps.key(cf), p, TO);
        uint256 claimed = _claimedProceeds(vm.getRecordedLogs());
        Held memory paid = _held(cf, f, mk);
        assertGt(ret, 0, "the order has fills");
        assertEq(ret, claimed, "the return is the proceeds Claimed carries");
        // the fill's fee, 50 ppm of its quote (the market's fee), split at 5,000 bps: `to` gets the proceeds and the
        // maker's half, which the return leaves out, and the pot the protocol's half
        uint256 fee = ret * 50 / 1_000_000;
        assertGt(fee / 2, 0, "a fee the pot gets part of");
        assertEq(
            paid.toQuote - before.toQuote, ret + fee / 2, "the quote: the proceeds and the maker's half of the fee"
        );
        assertEq(paid.potQuote - before.potQuote, fee - fee / 2, "the pot: the protocol's half of the fee");
        assertEq(paid.toBase - before.toBase, LOT, "the base's refund, the open amount");
        assertNotEq(paid.word, before.word, "the order's word written");
        vm.revertToState(snap);
        // the base's push fails, after the quote's went through: the whole release reverts
        for (uint8 how = 1; how <= 2; ++how) {
            f.fail(how);
            vm.prank(mk);
            vm.expectRevert();
            IOloBookRelease(address(book)).settlePositionToAddress(OloOps.key(cf), p, TO);
            _sameHeld(_held(cf, f, mk), before, "after the failed release");
        }
        // the token transfers again: the same release pays the same amounts
        f.fail(0);
        vm.prank(mk);
        assertEq(IOloBookRelease(address(book)).settlePositionToAddress(OloOps.key(cf), p, TO), ret);
        _sameHeld(_held(cf, f, mk), paid, "the release once the token transfers");
    }

    // ------------------------------------------------------------------ the fallback

    /// The fallback forwards every selector the OLO EVM contract lacks to the extension: one the extension lacks too, a
    /// call shorter than a selector, an empty one, and one carrying the native currency revert with no data, as they
    /// did without a fallback.
    function test_fallback_reverts_what_neither_contract_takes() public {
        bytes[4] memory calls = [
            abi.encodeWithSelector(bytes4(0xdeadbeef), 1, 2, 3),
            bytes(hex"ffff91"),
            bytes(""),
            abi.encodePacked(bytes4(0xffff91dc))
        ];
        for (uint256 i; i < calls.length; ++i) {
            (bool ok, bytes memory ret) = address(book).call(calls[i]);
            assertFalse(ok);
            assertEq(ret.length, 0, "no data");
        }
        vm.deal(ask, 1 ether);
        vm.prank(ask);
        (bool ok2, bytes memory ret2) = address(book).call{value: 1}(
            abi.encodeCall(IOloBookRelease.settlePositionToAddress, (OloOps.key(c), _params(ask, false), TO))
        );
        assertFalse(ok2, "not payable");
        assertEq(ret2.length, 0);
        vm.prank(ask);
        (ok2,) = address(book).call{value: 1}("");
        assertFalse(ok2, "no receive");
    }

    /// On the extension's own address it runs on the extension's storage, which holds no order.
    function test_on_the_extension_itself() public {
        address ext = book.ext();
        vm.prank(ask);
        vm.expectRevert(IOloBookBase.NoOrder.selector);
        IOloBookRelease(ext).settlePositionToAddress(OloOps.key(c), _params(ask, false), TO);
    }
}
