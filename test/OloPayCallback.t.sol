// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {OloBase} from "./OloBase.sol";
import {OloOps} from "./OloOps.sol";
import {OloBook} from "../src/OloBook.sol";
import {IOloBook} from "../src/interfaces/IOloBook.sol";
import {MockERC20} from "./utils/MockERC20.sol";
import {IOloBookBase} from "../src/interfaces/IOloBookBase.sol";
import {IOloPayCallback} from "../src/interfaces/IOloPayCallback.sol";
import {MarketWord} from "../src/interfaces/MarketWord.sol";

/// A caller that pays by callback, for the tests: it calls the OLO EVM contract as itself (`exec`) and, when called
/// back, moves the amount asked from its owner's wallet (`transferFrom`, as a router or a broker does) or from its own
/// balance, give or take `delta`, in the token asked or another; it can revert, or call the contract back from inside
/// the callback. It records what each callback saw.
contract Payer is IOloPayCallback {
    error NotBook();
    error PayerRefused();

    IOloBook public immutable book;
    address public owner; // 0: pays from its own balance
    int256 public delta; // paid = amount + delta
    address public payIn; // 0: the token asked
    bool public refuse;
    bytes public reenter; // nonempty: called on the book inside the callback, its revert bubbled

    uint256 public calls;
    address public seenToken;
    uint256 public seenAmount;
    uint256 public seenOwnBase; // this payer's account of the base token inside the last callback
    uint256 public seenOrderWord; // the pool word at `watchPos` of `watchC` inside the last callback
    MarketWord public watchC;
    uint32 public watchPos;

    constructor(IOloBook book_) {
        book = book_;
    }

    function setOwner(address o) external {
        owner = o;
    }

    function setDelta(int256 d) external {
        delta = d;
    }

    function setPayIn(address t) external {
        payIn = t;
    }

    function setRefuse(bool r) external {
        refuse = r;
    }

    function setReenter(bytes calldata data) external {
        reenter = data;
    }

    function watch(MarketWord c, uint32 pos) external {
        watchC = c;
        watchPos = pos;
    }

    function approve(address token) external {
        MockERC20(token).approve(address(book), type(uint256).max);
    }

    function exec(bytes calldata data) external returns (bytes memory) {
        (bool ok, bytes memory ret) = address(book).call(data);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(ret, 32), mload(ret))
            }
        }
        return ret;
    }

    function oloPayCallback(address token, uint256 amount) external {
        if (msg.sender != address(book)) revert NotBook();
        if (refuse) revert PayerRefused();
        ++calls;
        seenToken = token;
        seenAmount = amount;
        seenOwnBase = book.balanceOf(book.tokenId(_base()), address(this));
        if (MarketWord.unwrap(watchC) != 0) seenOrderWord = book.orderWord(watchC, watchPos);
        if (reenter.length != 0) {
            (bool ok, bytes memory ret) = address(book).call(reenter);
            if (!ok) {
                assembly ("memory-safe") {
                    revert(add(ret, 32), mload(ret))
                }
            }
        }
        address t = payIn == address(0) ? token : payIn;
        uint256 paid = uint256(int256(amount) + delta);
        if (owner == address(0)) MockERC20(t).transfer(address(book), paid);
        else MockERC20(t).transferFrom(owner, address(book), paid);
    }

    address public baseToken;

    function setBase(address b) external {
        baseToken = b;
    }

    function _base() internal view returns (address) {
        return baseToken;
    }
}

/// The CALLBACK settle flag (pulls paid by the caller's IOloPayCallback, not transferFrom), the take's AUTO, and
/// takeAndPay (a take whose output goes to a named wallet): on every entry that pulls, against what the same call
/// moves without them, and the callback's guards (an exact payment, the lock, a caller with code).
contract OloPayCallbackTest is OloBase {
    Payer payer;
    address owner = address(0x0A11CE);
    address to = address(0xC0FFEE);
    uint8 constant WALLET = 0x02; // settle flags
    uint8 constant AUTO = 0x04;
    uint8 constant CALLBACK = 0x08;
    uint8 constant T_WALLET = 0x01; // take mode bits
    uint8 constant T_QUOTE = 0x02;
    uint8 constant T_AUTO = 0x04;
    uint8 constant T_CALLBACK = 0x08;
    uint8 constant T_FOK = 0x80;

    function setUp() public {
        _deploy();
        payer = new Payer(book);
        payer.setBase(address(base));
        payer.setOwner(owner);
        base.mint(owner, 1e30);
        quote.mint(owner, 1e30);
        vm.startPrank(owner);
        base.approve(address(payer), type(uint256).max);
        quote.approve(address(payer), type(uint256).max);
        vm.stopPrank();
    }

    function _list(address a) internal view returns (bytes memory) {
        return OloOps.poolList(_poolEntry(a));
    }

    function _exec(bytes memory data) internal returns (bytes memory) {
        return payer.exec(data);
    }

    // ------------------------------------------------------------------ makers

    /// A bid placed with WALLET | CALLBACK: its escrow (the quote rounded up) paid by one callback from the owner's
    /// wallet, nothing from the payer's account or wallet, the order resting as a plain place rests it.
    function test_place_wallet_callback() public {
        uint32 pos = _pos();
        uint256 escrow = _qu(5 * LOT, T);
        uint256 ownerBefore = quote.balanceOf(owner);
        uint256 bookBefore = quote.balanceOf(address(book));
        _exec(abi.encodeCall(book.place, (OloOps.key(c), OloOps.placeW(true, T, 5 * LOT, pos, WALLET | CALLBACK))));
        assertEq(payer.calls(), 1, "one callback");
        assertEq(payer.seenToken(), address(quote), "the quote token");
        assertEq(payer.seenAmount(), escrow, "the escrow, rounded up");
        assertEq(ownerBefore - quote.balanceOf(owner), escrow, "from the owner's wallet");
        assertEq(quote.balanceOf(address(book)) - bookBefore, escrow, "into the book");
        assertEq(_bal(address(payer), quote), 0, "the account untouched");
        (, uint256 open,,, address o) = book.orderOf(c, pos);
        assertEq(open, 5 * LOT, "rests");
        assertEq(o, address(payer), "the payer's order");
    }

    /// AUTO | CALLBACK: the account first, the shortfall by callback.
    function test_place_auto_callback() public {
        // the payer's account holds 1e6 quote: deposited from its own balance
        quote.mint(address(payer), 1e6);
        payer.approve(address(quote));
        _exec(abi.encodeCall(book.deposit, (address(quote), 1e6)));
        uint256 escrow = _qu(5 * LOT, T);
        _exec(abi.encodeCall(book.place, (OloOps.key(c), OloOps.placeW(true, T, 5 * LOT, _pos(), AUTO | CALLBACK))));
        assertEq(payer.calls(), 1, "one callback");
        assertEq(payer.seenAmount(), escrow - 1e6, "the shortfall");
        assertEq(_bal(address(payer), quote), 0, "the account spent first");
    }

    /// AUTO | CALLBACK with an account that covers the escrow: no callback.
    function test_place_auto_callback_covered() public {
        quote.mint(address(payer), 1e12);
        payer.approve(address(quote));
        _exec(abi.encodeCall(book.deposit, (address(quote), 1e12)));
        _exec(abi.encodeCall(book.place, (OloOps.key(c), OloOps.placeW(true, T, 5 * LOT, _pos(), AUTO | CALLBACK))));
        assertEq(payer.calls(), 0, "no callback");
        assertEq(_bal(address(payer), quote), 1e12 - _qu(5 * LOT, T), "from the account");
    }

    /// CALLBACK alone pulls nothing: the escrow comes from the account, as with no flags.
    function test_callback_alone_is_the_account() public {
        quote.mint(address(payer), 1e12);
        payer.approve(address(quote));
        _exec(abi.encodeCall(book.deposit, (address(quote), 1e12)));
        _exec(abi.encodeCall(book.place, (OloOps.key(c), OloOps.placeW(true, T, 5 * LOT, _pos(), CALLBACK))));
        assertEq(payer.calls(), 0, "no callback");
        assertEq(_bal(address(payer), quote), 1e12 - _qu(5 * LOT, T), "from the account");
        // and with an empty account it is the account's InsufficientBalance, not a pull
        vm.expectRevert(IOloBookBase.InsufficientBalance.selector);
        _exec(abi.encodeCall(book.place, (OloOps.key(c), OloOps.placeW(true, T, 1e30, _pos(), CALLBACK))));
    }

    /// A modify that grows a bid pulls the difference by callback.
    function test_modify_callback() public {
        uint32 pos = _pos();
        _exec(abi.encodeCall(book.place, (OloOps.key(c), OloOps.placeW(true, T, 5 * LOT, pos, WALLET | CALLBACK))));
        uint256 more = _qu(8 * LOT, T) - _qu(5 * LOT, T);
        _exec(
            abi.encodeCall(
                book.modify, (OloOps.key(c), OloOps.tagW(c, OloOps.modifyW(pos, T, 8 * LOT, WALLET | CALLBACK)))
            )
        );
        assertEq(payer.calls(), 2, "two callbacks");
        assertEq(payer.seenAmount(), more, "the difference");
    }

    /// A batch post of a bid and an ask with WALLET | CALLBACK: one callback per token, quote first.
    function test_batch_post_callback() public {
        uint256[4] memory o = [OloOps.sub(T, 2 * LOT), OloOps.sub(T + 2, 3 * LOT), 0, 0];
        uint256[3] memory w = OloOps.batchW(OloOps.POST, false, 0, WALLET | CALLBACK, 0, o);
        w = OloOps.withSides(w, 0x01); // order 0 a bid, order 1 an ask
        uint256 ownerQ = quote.balanceOf(owner);
        uint256 ownerB = base.balanceOf(owner);
        _exec(OloOps.batchCalldata(book.manageBatchSubs.selector, c, w));
        assertEq(payer.calls(), 2, "two callbacks");
        assertEq(payer.seenToken(), address(base), "the base last");
        assertEq(ownerQ - quote.balanceOf(owner), _qu(2 * LOT, T), "the bid's quote");
        assertEq(ownerB - base.balanceOf(owner), 3 * LOT, "the ask's base");
    }

    /// A multicall with WALLET | CALLBACK: a DEPOSIT and two PLACEs, one net pull per token by callback.
    function test_multicall_callback() public {
        uint32 p1 = _pos();
        uint32 p2 = _pos();
        bytes memory data = bytes.concat(
            OloOps.header(c),
            OloOps.place(0, T, true, 2 * LOT, p1),
            OloOps.place(0, T + 2, false, 3 * LOT, p2),
            OloOps.deposit(baseId, 7)
        );
        uint256 ownerQ = quote.balanceOf(owner);
        uint256 ownerB = base.balanceOf(owner);
        _exec(abi.encodeCall(book.multicall, (WALLET | CALLBACK, data)));
        assertEq(payer.calls(), 2, "one callback per token");
        assertEq(ownerQ - quote.balanceOf(owner), _qu(2 * LOT, T), "the bid's quote");
        assertEq(ownerB - base.balanceOf(owner), 3 * LOT + 7, "the ask's base and the deposit");
        assertEq(_bal(address(payer), base), 7, "the deposit credited");
    }

    /// A multicall with CALLBACK alone: a DEPOSIT moves its amount from the wallet whatever the flags, so it is paid
    /// by callback; a PLACE in the same stream is funded from the account, as with no flags.
    function test_multicall_callback_alone_deposit() public {
        quote.mint(address(payer), 1e12);
        payer.approve(address(quote));
        _exec(abi.encodeCall(book.deposit, (address(quote), 1e12)));
        bytes memory data =
            bytes.concat(OloOps.header(c), OloOps.place(0, T, true, 2 * LOT, _pos()), OloOps.deposit(baseId, 7));
        uint256 ownerQ = quote.balanceOf(owner);
        uint256 ownerB = base.balanceOf(owner);
        _exec(abi.encodeCall(book.multicall, (CALLBACK, data)));
        assertEq(payer.calls(), 1, "one callback: the deposit's");
        assertEq(payer.seenToken(), address(base), "the base");
        assertEq(payer.seenAmount(), 7, "the deposit's amount");
        assertEq(ownerB - base.balanceOf(owner), 7, "the deposit from the owner's wallet");
        assertEq(_bal(address(payer), base), 7, "the deposit credited");
        assertEq(quote.balanceOf(owner), ownerQ, "the owner's quote untouched");
        assertEq(_bal(address(payer), quote), 1e12 - _qu(2 * LOT, T), "the bid's escrow from the account");
    }

    // ------------------------------------------------------------------ takers

    /// A take with WALLET | CALLBACK: the quote paid by callback, the base pushed to the caller's wallet; the same
    /// amounts as a plain wallet take of the same fills.
    function test_take_wallet_callback() public {
        address mk = _plain(T, false, 5 * LOT);
        uint256 params = OloOps.tagW(c, OloOps.takeW(true, 2 * LOT, T_WALLET));
        uint256 s = vm.snapshotState();
        vm.prank(taker);
        (uint256 b0, uint256 q0) = book.take(OloOps.key(c), _list(mk), params);
        vm.revertToState(s);
        payer.watch(c, posOf[mk]);
        bytes memory ret = _exec(
            abi.encodeCall(
                book.take,
                (OloOps.key(c), _list(mk), OloOps.tagW(c, OloOps.takeW(true, 2 * LOT, T_WALLET | T_CALLBACK)))
            )
        );
        (uint256 b1, uint256 q1) = abi.decode(ret, (uint256, uint256));
        assertEq(b1, b0, "the same base");
        assertEq(q1, q0, "the same quote");
        assertEq(payer.seenAmount(), q0, "the quote with the fee, by callback");
        assertEq(base.balanceOf(address(payer)), b0, "the base to the caller's wallet");
        // the fills are written before the callback: the order's open units already fell
        (, uint256 open,,,) = book.orderOf(c, posOf[mk]);
        assertEq(payer.seenOrderWord(), book.orderWord(c, posOf[mk]), "the order as it ends, seen in the callback");
        assertEq(open, 3 * LOT, "filled");
    }

    /// A take with AUTO, by a wallet: the account first, the rest from the wallet (transferFrom), the output to the
    /// account; with AUTO | WALLET the output to the wallet.
    function test_take_auto() public {
        address mk = _plain(T, false, 5 * LOT);
        address x = address(0x7171);
        quote.mint(x, 1e30);
        vm.startPrank(x);
        quote.approve(address(book), type(uint256).max);
        book.deposit(address(quote), 1e6);
        vm.stopPrank();
        uint256 s = vm.snapshotState();
        uint256 wal = quote.balanceOf(x);
        vm.prank(x);
        (uint256 b, uint256 q) =
            book.take(OloOps.key(c), _list(mk), OloOps.tagW(c, OloOps.takeW(true, 2 * LOT, T_AUTO)));
        assertEq(_bal(x, quote), 0, "the account spent first");
        assertEq(wal - quote.balanceOf(x), q - 1e6, "the rest from the wallet");
        assertEq(_bal(x, base), b, "the base to the account");
        vm.revertToState(s);
        vm.prank(x);
        (b, q) = book.take(OloOps.key(c), _list(mk), OloOps.tagW(c, OloOps.takeW(true, 2 * LOT, T_AUTO | T_WALLET)));
        assertEq(_bal(x, quote), 0, "the account spent first");
        assertEq(base.balanceOf(x), b, "the base to the wallet");
        assertEq(_bal(x, base), 0, "none to the account");
        // AUTO covered by the account: nothing pulled
        vm.revertToState(s);
        vm.prank(x);
        book.deposit(address(quote), 1e12);
        wal = quote.balanceOf(x);
        vm.prank(x);
        book.take(OloOps.key(c), _list(mk), OloOps.tagW(c, OloOps.takeW(true, 2 * LOT, T_AUTO)));
        assertEq(quote.balanceOf(x), wal, "nothing pulled");
    }

    /// AUTO | CALLBACK on a take: the account first, the shortfall by callback.
    function test_take_auto_callback() public {
        address mk = _plain(T, false, 5 * LOT);
        quote.mint(address(payer), 1e6);
        payer.approve(address(quote));
        _exec(abi.encodeCall(book.deposit, (address(quote), 1e6)));
        bytes memory ret = _exec(
            abi.encodeCall(
                book.take, (OloOps.key(c), _list(mk), OloOps.tagW(c, OloOps.takeW(true, 2 * LOT, T_AUTO | T_CALLBACK)))
            )
        );
        (uint256 b, uint256 q) = abi.decode(ret, (uint256, uint256));
        assertEq(payer.seenAmount(), q - 1e6, "the shortfall");
        assertEq(_bal(address(payer), quote), 0, "the account spent first");
        assertEq(_bal(address(payer), base), b, "the base to the account");
        assertEq(payer.seenOwnBase(), 0, "not credited yet when the callback runs");
    }

    /// A takeThenRest with WALLET | CALLBACK: the fills and the rest's escrow in one callback; with nothing filled,
    /// the escrow alone.
    function test_take_then_rest_callback() public {
        address mk = _plain(T, false, 2 * LOT);
        uint32 rp = _pos();
        uint256 params = OloOps.tagW(c, OloOps.restW(true, 5 * LOT, T - 2, T_WALLET | T_CALLBACK, rp));
        bytes memory ret = _exec(abi.encodeCall(book.takeThenRest, (OloOps.key(c), _list(mk), params)));
        (, uint256 q, uint256 rested,) = abi.decode(ret, (uint256, uint256, uint256, uint256));
        assertEq(rested, 3 * LOT, "the rest");
        assertEq(payer.calls(), 1, "one callback");
        assertEq(payer.seenAmount(), q + _qu(3 * LOT, T - 2), "the fills and the rest's escrow");
        // nothing to fill: the escrow alone
        params = OloOps.tagW(c, OloOps.restW(true, 4 * LOT, T - 2, T_WALLET | T_CALLBACK, _pos()));
        _exec(abi.encodeCall(book.takeThenRest, (OloOps.key(c), "", params)));
        assertEq(payer.calls(), 2, "two callbacks");
        assertEq(payer.seenAmount(), _qu(4 * LOT, T - 2), "the escrow alone");
    }

    // ------------------------------------------------------------------ takeAndPay

    /// takeAndPay from the account: the same fills, amounts and Take as `take`, the taker's account debited, the
    /// output pushed to `to`, nothing credited to the taker.
    function test_take_and_pay_from_the_account() public {
        address mk = _plain(T, false, 5 * LOT);
        vm.prank(taker);
        book.deposit(address(quote), 1e12);
        uint256 params = OloOps.tagW(c, OloOps.takeW(true, 2 * LOT, 0));
        uint256 s = vm.snapshotState();
        vm.prank(taker);
        (uint256 b0, uint256 q0) = book.take(OloOps.key(c), _list(mk), params);
        vm.revertToState(s);
        uint256 baseAcct = _bal(taker, base);
        vm.prank(taker);
        (uint256 b1, uint256 q1) = book.takeAndPay(OloOps.key(c), _list(mk), params, to);
        assertEq(b1, b0, "the same base");
        assertEq(q1, q0, "the same quote");
        assertEq(base.balanceOf(to), b0, "the base to `to`");
        assertEq(_bal(taker, base), baseAcct, "nothing credited to the taker");
        assertEq(_bal(taker, quote), 1e12 - q0, "the quote from the taker's account");
        _solvent();
    }

    /// takeAndPay with WALLET | CALLBACK, a sell: the base paid by callback from the owner's wallet, the quote pushed
    /// to `to`; the payer's account and wallet move nothing.
    function test_take_and_pay_callback_sell() public {
        address mk = _plain(T, true, 5 * LOT);
        uint256 ownerB = base.balanceOf(owner);
        bytes memory ret = _exec(
            abi.encodeCall(
                book.takeAndPay,
                (OloOps.key(c), _list(mk), OloOps.tagW(c, OloOps.takeW(false, 2 * LOT, T_WALLET | T_CALLBACK)), to)
            )
        );
        (uint256 b, uint256 q) = abi.decode(ret, (uint256, uint256));
        assertEq(b, 2 * LOT, "sold");
        assertEq(ownerB - base.balanceOf(owner), b, "from the owner's wallet");
        assertEq(quote.balanceOf(to), q, "the quote to `to`");
        assertEq(quote.balanceOf(address(payer)) + base.balanceOf(address(payer)), 0, "the payer's wallet empty");
        assertEq(_bal(address(payer), quote) + _bal(address(payer), base), 0, "the payer's account empty");
    }

    /// takeAndPay by a wallet with WALLET: transferFrom in, the output to `to`; quote mode and fill-or-kill as take's.
    function test_take_and_pay_wallet_quote_fok() public {
        address mk = _plain(T, false, 5 * LOT);
        uint256 budget = _qu(2 * LOT, T) * 2;
        uint256 params = OloOps.tagW(c, OloOps.fokW(true, budget, T_WALLET | T_QUOTE, budget));
        uint256 s = vm.snapshotState();
        vm.prank(taker);
        (uint256 b0, uint256 q0) = book.take(OloOps.key(c), _list(mk), params);
        vm.revertToState(s);
        uint256 wal = quote.balanceOf(taker);
        vm.prank(taker);
        (uint256 b1, uint256 q1) = book.takeAndPay(OloOps.key(c), _list(mk), params, to);
        assertEq(b1, b0, "the same base");
        assertEq(q1, q0, "the same quote");
        assertEq(wal - quote.balanceOf(taker), q0, "from the wallet");
        assertEq(base.balanceOf(to), b0, "to `to`");
        // strict fill-or-kill past what the list holds reverts as take's
        vm.prank(taker);
        vm.expectRevert(IOloBookBase.FokNotFilled.selector);
        book.takeAndPay(OloOps.key(c), _list(mk), OloOps.tagW(c, OloOps.fokW(true, 9 * LOT, T_WALLET, 0)), to);
    }

    /// takeAndPay that fills nothing pays nothing and logs no Take; `to` the book is BadAddress.
    function test_take_and_pay_edges() public {
        address mk = _plain(T, false, 5 * LOT);
        vm.prank(taker);
        (uint256 b, uint256 q) =
            book.takeAndPay(OloOps.key(c), "", OloOps.tagW(c, OloOps.takeW(true, 2 * LOT, T_WALLET)), to);
        assertEq(b + q, 0, "nothing");
        assertEq(base.balanceOf(to), 0, "nothing paid");
        vm.prank(taker);
        vm.expectRevert(IOloBookBase.BadAddress.selector);
        book.takeAndPay(OloOps.key(c), _list(mk), OloOps.tagW(c, OloOps.takeW(true, LOT, T_WALLET)), address(book));
        // takeThenRest's probes are no take's
        vm.prank(taker);
        vm.expectRevert(IOloBookBase.BadFlags.selector);
        book.takeAndPay(OloOps.key(c), _list(mk), OloOps.tagW(c, OloOps.takeW(true, LOT, 0x10)), to);
    }

    /// takeAndPay to 0: the proceeds credited to the caller's account whatever WALLET says, the payment as the mode
    /// bits say. A wallet's WALLET take that keeps its proceeds in the book, and a payer's first leg of a route (its
    /// input by callback, its output in its account for the next leg).
    function test_take_and_pay_to_the_account() public {
        address mk = _plain(T, false, 5 * LOT);
        uint256 s = vm.snapshotState();
        uint256 wal = quote.balanceOf(taker);
        uint256 baseWal = base.balanceOf(taker);
        uint256 baseAcct = _bal(taker, base);
        vm.prank(taker);
        (uint256 b, uint256 q) =
            book.takeAndPay(OloOps.key(c), _list(mk), OloOps.tagW(c, OloOps.takeW(true, 2 * LOT, T_WALLET)), address(0));
        assertEq(wal - quote.balanceOf(taker), q, "paid from the wallet");
        assertEq(_bal(taker, base) - baseAcct, b, "the base to the account");
        assertEq(base.balanceOf(taker), baseWal, "none to the wallet");
        vm.revertToState(s);
        bytes memory ret = _exec(
            abi.encodeCall(
                book.takeAndPay,
                (
                    OloOps.key(c),
                    _list(mk),
                    OloOps.tagW(c, OloOps.takeW(true, 2 * LOT, T_WALLET | T_CALLBACK)),
                    address(0)
                )
            )
        );
        (b, q) = abi.decode(ret, (uint256, uint256));
        assertEq(payer.seenAmount(), q, "paid by callback");
        assertEq(_bal(address(payer), base), b, "the base in the payer's account");
        assertEq(base.balanceOf(address(payer)), 0, "none in its wallet");
    }

    // ------------------------------------------------------------------ the callback's guards

    function _callbackTake() internal returns (address mk) {
        mk = _plain(T, false, 5 * LOT);
    }

    function _takeCall(address mk) internal view returns (bytes memory) {
        return abi.encodeCall(
            book.take, (OloOps.key(c), _list(mk), OloOps.tagW(c, OloOps.takeW(true, 2 * LOT, T_WALLET | T_CALLBACK)))
        );
    }

    /// A payment of anything but the amount reverts FeeOnTransfer: a wei short, a wei over, another token.
    function test_callback_must_pay_exactly() public {
        address mk = _callbackTake();
        payer.setDelta(-1);
        vm.expectRevert(IOloBookBase.FeeOnTransfer.selector);
        _exec(_takeCall(mk));
        payer.setDelta(1);
        vm.expectRevert(IOloBookBase.FeeOnTransfer.selector);
        _exec(_takeCall(mk));
        payer.setDelta(0);
        payer.setPayIn(address(base));
        vm.expectRevert(IOloBookBase.FeeOnTransfer.selector);
        _exec(_takeCall(mk));
        payer.setPayIn(address(0));
        _exec(_takeCall(mk));
    }

    /// The callback's revert is the call's; a callback cannot enter the contract (Locked).
    function test_callback_reverts_and_lock() public {
        address mk = _callbackTake();
        payer.setRefuse(true);
        vm.expectRevert(Payer.PayerRefused.selector);
        _exec(_takeCall(mk));
        payer.setRefuse(false);
        payer.setReenter(abi.encodeCall(book.deposit, (address(quote), 1)));
        vm.expectRevert(IOloBookBase.Locked.selector);
        _exec(_takeCall(mk));
        payer.setReenter(abi.encodeCall(book.takeAndPay, (OloOps.key(c), _list(mk), 0, to)));
        vm.expectRevert(IOloBookBase.Locked.selector);
        _exec(_takeCall(mk));
        payer.setReenter("");
        _exec(_takeCall(mk));
    }

    /// A caller without code has nothing to call back: BadAddress at the first pull; nothing pulled, nothing asked.
    function test_callback_needs_code() public {
        address mk = _callbackTake();
        vm.prank(taker);
        vm.expectRevert(IOloBookBase.BadAddress.selector);
        book.take(OloOps.key(c), _list(mk), OloOps.tagW(c, OloOps.takeW(true, 2 * LOT, T_WALLET | T_CALLBACK)));
        vm.prank(taker);
        vm.expectRevert(IOloBookBase.BadAddress.selector);
        book.place(OloOps.key(c), OloOps.placeW(true, T, LOT, _pos(), WALLET | CALLBACK));
    }

    /// Only the caller is called back, and only by its own entry: a payer whose callback is called by anyone else
    /// refuses (its own guard), and the contract never calls back an address other than msg.sender.
    function test_callback_is_the_callers() public {
        vm.expectRevert(Payer.NotBook.selector);
        payer.oloPayCallback(address(quote), 1);
        address mk = _callbackTake();
        Payer other = new Payer(book);
        _exec(_takeCall(mk));
        assertEq(payer.calls(), 1, "the caller called back");
        assertEq(other.calls(), 0, "nobody else");
    }
}
