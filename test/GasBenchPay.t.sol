// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {OloBase} from "./OloBase.sol";
import {OloOps} from "./OloOps.sol";
import {OloBook} from "../src/OloBook.sol";
import {IOloBook} from "../src/interfaces/IOloBook.sol";
import {IOloPayCallback} from "../src/interfaces/IOloPayCallback.sol";
import {IOloBookRelease} from "../src/interfaces/IOloBookRelease.sol";
import {MarketWord} from "../src/interfaces/MarketWord.sol";
import {MockERC20} from "./utils/MockERC20.sol";

/// A router's shape, for the benches: a wallet approves it, it calls the OLO EVM contract with WALLET | CALLBACK, and its
/// callback moves the wallet's tokens straight to the contract. No state of its own but the payer in flight.
contract BenchPayer is IOloPayCallback {
    IOloBook public immutable book;
    address private transient _from;

    constructor(IOloBook book_) {
        book = book_;
    }

    /// `take` or `takeAndPay` (`to` nonzero) paid from msg.sender's wallet by callback.
    function take(MarketWord k, bytes calldata list, uint256 params, address to) external {
        _from = msg.sender;
        if (to == address(0)) book.take(k, list, params);
        else book.takeAndPay(k, list, params, to);
        _from = address(0);
    }

    /// `place` with its escrow paid from msg.sender's wallet by callback.
    function place(MarketWord k, uint256 params) external {
        _from = msg.sender;
        book.place(k, params);
        _from = address(0);
    }

    function oloPayCallback(address token, uint256 amount) external {
        address from = _from;
        if (msg.sender != address(book) || from == address(0)) revert();
        MockERC20(token).transferFrom(from, address(book), amount);
    }
}

/// Gas of the CALLBACK settle flag, of AUTO on a take, of takeAndPay and of settlePositionToAddress (run with
/// --isolate): each row one transaction, frame gas, and `rc_` the capped refund deducted. A warm OLO EVM contract as
/// GasBenchOlo's (one past round, so the fee pot is a written word); the wallet `w` holds both tokens, approved to the
/// OLO EVM contract and to the payer, its accounts written words; the recipient `to` an account already. Each row takes
/// 1 LOT from an ask at T, or places a bid of 1 LOT at T.
contract GasBenchPay is OloBase {
    BenchPayer payer;
    address w = address(0x5A11E);
    address to = address(0xC0FFEE);
    address mk;

    function setUp() public {
        _deploy();
        vm.startPrank(taker);
        book.deposit(address(base), 1e24);
        book.deposit(address(quote), 1e24);
        vm.stopPrank();
        address x = _plain(T + 1, false, 1 * LOT);
        vm.prank(taker);
        book.take(OloOps.key(c), OloOps.poolList(_poolEntry(x)), OloOps.tagW(c, OloOps.takeW(true, 1 * LOT, 0)));
        vm.prank(x);
        book.claim(OloOps.key(c), OloOps.tagW(c, OloOps.posW(posOf[x], 0)));
        payer = new BenchPayer(book);
        base.mint(w, 1e30);
        quote.mint(w, 1e30);
        base.mint(to, 1);
        quote.mint(to, 1);
        vm.startPrank(w);
        base.approve(address(book), type(uint256).max);
        quote.approve(address(book), type(uint256).max);
        base.approve(address(payer), type(uint256).max);
        quote.approve(address(payer), type(uint256).max);
        book.deposit(address(base), 1);
        book.deposit(address(quote), 1e12);
        vm.stopPrank();
        mk = _plain(T, false, 5 * LOT);
        book.warmPool(m, 9000, 4);
    }

    function _row(string memory k) internal {
        _log(k, _gas());
        _log(string.concat("rc_", k), _receipt());
    }

    function _list() internal view returns (bytes memory) {
        return OloOps.poolList(_poolEntry(mk));
    }

    function _p(uint8 mode) internal view returns (uint256) {
        return OloOps.tagW(c, OloOps.takeW(true, 1 * LOT, mode));
    }

    /// The take rows: a wallet's own take (account, WALLET, AUTO), its takeAndPay, and the payer's.
    function test_gas_pay_takes() public {
        uint256 s = vm.snapshotState();
        vm.prank(w);
        book.take(OloOps.key(c), _list(), _p(0));
        _row("pay_take_account");
        vm.revertToState(s);
        vm.prank(w);
        book.take(OloOps.key(c), _list(), _p(0x01));
        _row("pay_take_wallet");
        vm.revertToState(s);
        vm.prank(w);
        book.take(OloOps.key(c), _list(), _p(0x04));
        _row("pay_take_auto_covered");
        vm.revertToState(s);
        vm.prank(w);
        book.takeAndPay(OloOps.key(c), _list(), _p(0), to);
        _row("pay_take_and_pay_account");
        vm.revertToState(s);
        vm.prank(w);
        book.takeAndPay(OloOps.key(c), _list(), _p(0x01), to);
        _row("pay_take_and_pay_wallet");
        vm.revertToState(s);
        vm.prank(w);
        payer.take(OloOps.key(c), _list(), _p(0x09), to);
        _row("pay_payer_take_and_pay_callback");
        vm.revertToState(s);
    }

    /// The release rows: the wallet's own claim and cancel paid to its wallet (WALLET), and the same releases paid to
    /// `to` by settlePositionToAddress. Its ask of 2 LOT at T + 1 in a warm position, 1 LOT of it filled.
    function test_gas_pay_releases() public {
        vm.prank(w);
        book.place(OloOps.key(c), OloOps.placeW(false, T + 1, 2 * LOT, 9002, 0x02));
        vm.prank(taker);
        book.take(OloOps.key(c), OloOps.poolList(OloOps.poolEntry(9002, T + 1)), _p(0));
        uint256 claimW = OloOps.tagW(c, OloOps.posW(9002, 0));
        uint256 s = vm.snapshotState();
        vm.prank(w);
        book.claim(OloOps.key(c), claimW | (0x02 << 32));
        _row("pay_claim_wallet");
        vm.revertToState(s);
        vm.prank(w);
        IOloBookRelease(address(book)).settlePositionToAddress(OloOps.key(c), claimW, to);
        _row("pay_settle_claim_to");
        vm.revertToState(s);
        vm.prank(w);
        book.cancel(OloOps.key(c), claimW | (0x02 << 32));
        _row("pay_cancel_wallet");
        vm.revertToState(s);
        vm.prank(w);
        IOloBookRelease(address(book)).settlePositionToAddress(OloOps.key(c), claimW | (1 << 40), to);
        _row("pay_settle_cancel_to");
        vm.revertToState(s);
    }

    /// The batch release rows: the wallet's own batch claim and cancel paid to its wallet (`manageBatchSubs` with
    /// WALLET), and the same releases paid to `to` by settlePositionToAddress with the batch bit. Its slot 5 holds an
    /// ask of 2 LOT at T + 1, 1 LOT of it filled.
    function test_gas_pay_batch_releases() public {
        uint256[4] memory orders;
        orders[0] = OloOps.sub(T + 1, 2 * LOT);
        uint256[3] memory post = OloOps.batchW(OloOps.POST, false, 5, 0x02, 0, orders);
        vm.prank(w);
        book.manageBatchSubs(OloOps.key(c), post[0], [post[1], post[2]]);
        vm.prank(taker);
        book.take(OloOps.key(c), OloOps.batchList(OloOps.slotGroup(w, 5, 0x1, [T + 1, 0, 0, 0])), _p(0));
        uint256 claimW = OloOps.tagW(c, OloOps.maskW(OloOps.CLAIM, 5, 0, 0)[0]);
        uint256 cancelW = OloOps.tagW(c, OloOps.maskW(OloOps.CANCEL, 5, 0, 0x1)[0]);
        uint256 s = vm.snapshotState();
        vm.prank(w);
        book.manageBatchSubs(OloOps.key(c), claimW | (0x02 << 20), [uint256(0), 0]);
        _row("pay_batch_claim_wallet");
        vm.revertToState(s);
        vm.prank(w);
        IOloBookRelease(address(book)).settlePositionToAddress(OloOps.key(c), claimW | (1 << 205), to);
        _row("pay_settle_batch_claim_to");
        vm.revertToState(s);
        vm.prank(w);
        book.manageBatchSubs(OloOps.key(c), cancelW | (0x02 << 20), [uint256(0), 0]);
        _row("pay_batch_cancel_wallet");
        vm.revertToState(s);
        vm.prank(w);
        IOloBookRelease(address(book)).settlePositionToAddress(OloOps.key(c), cancelW | (1 << 205), to);
        _row("pay_settle_batch_cancel_to");
        vm.revertToState(s);
    }

    /// The place rows: a wallet's bid from its wallet, and the payer's by callback.
    function test_gas_pay_places() public {
        uint256 s = vm.snapshotState();
        vm.prank(w);
        book.place(OloOps.key(c), OloOps.placeW(true, T - 1, 1 * LOT, 9000, 0x02));
        _row("pay_place_wallet");
        vm.revertToState(s);
        vm.prank(w);
        payer.place(OloOps.key(c), OloOps.placeW(true, T - 1, 1 * LOT, 9001, 0x0a));
        _row("pay_payer_place_callback");
        vm.revertToState(s);
    }
}
