// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {OloBase} from "./OloBase.sol";
import {OloOps} from "./OloOps.sol";
import {MarketLib} from "../src/types/Market.sol";
import {MarketWord} from "../src/interfaces/MarketWord.sol";

using MarketLib for MarketWord;

/// The multicall TAKE op (run with --isolate): each row a multicall of TAKE ops, against what the same costs without
/// them, GasBenchOlo's rows of the same fixture (`take_internal_buy2`, `take_wallet_buy2`, `take_internal_sell2`,
/// `take_wallet_buy17_4orders`, `take_and_rest`), two transactions here, or GasBenchFlash's `flash_cross`. Every row
/// is frame gas (21,000 and calldata included); `_receipt` rows end `_receipt`. GasBenchOlo's fixture: one past round,
/// 3 makers x 5 lots at T+1 (asks) and T-1 (bids).
contract GasBenchTakeOp is OloBase {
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

    function _row(string memory k) internal view {
        _log(k, _gas());
        _log(string.concat(k, "_receipt"), _receipt());
    }

    function _bal(address a) internal view returns (uint256, uint256) {
        return (book.balanceOf(baseId, a), book.balanceOf(quoteId, a));
    }

    // ------------------------------------------------------------ one take: a multicall of one TAKE

    function test_mc_take_internal_buy2() public {
        (uint256 b0, uint256 q0) = _bal(taker);
        vm.prank(taker);
        book.multicall(0, _mc(OloOps.takeOp(0, true, 0, 2 * LOT, 0, OloOps.poolList(_poolEntry(asks[0])))));
        _row("mc_take_internal_buy2");
        (uint256 b1, uint256 q1) = _bal(taker);
        assertEq(b1 - b0, 2 * LOT);
        assertEq(q0 - q1, 2 * _lq(T + 1) + (2 * _lq(T + 1) * c.feePpm() + 999_999) / 1_000_000);
    }

    function test_mc_take_wallet_buy2() public {
        uint256 w0 = base.balanceOf(taker);
        vm.prank(taker);
        book.multicall(0x02, _mc(OloOps.takeOp(0, true, 0, 2 * LOT, 0, OloOps.poolList(_poolEntry(asks[0])))));
        _row("mc_take_wallet_buy2");
        assertEq(base.balanceOf(taker) - w0, 2 * LOT);
    }

    function test_mc_take_internal_sell2() public {
        vm.prank(taker);
        book.multicall(0, _mc(OloOps.takeOp(0, false, 0, 2 * LOT, 0, OloOps.poolList(_poolEntry(bids[0])))));
        _row("mc_take_internal_sell2");
    }

    function _entries17() internal returns (bytes memory) {
        address d = _plain(T + 2, false, 5 * LOT);
        return bytes.concat(_poolEntry(asks[0]), _poolEntry(asks[1]), _poolEntry(asks[2]), _poolEntry(d));
    }

    function test_mc_take_wallet_buy17_4orders() public {
        bytes memory entries = _entries17();
        vm.prank(taker);
        book.multicall(0x02, _mc(OloOps.takeOp(0, true, 0, 17 * LOT, 0, OloOps.poolList(entries))));
        _row("mc_take_wallet_buy17_4orders");
    }

    // ------------------------------------------------------------ a take and a place

    /// Buy 7 against a 5-lot ask, then rest a bid of 2: two transactions, as GasBenchOlo's `take_then_place`.
    function test_take_then_place_two_txs() public {
        vm.prank(taker);
        book.take(OloOps.key(c), OloOps.poolList(_poolEntry(asks[0])), OloOps.tagW(c, OloOps.takeW(true, 7 * LOT, 0)));
        uint256 g = _gas();
        vm.prank(taker);
        book.place(OloOps.key(c), OloOps.placeW(true, T + 1, 2 * LOT, _pos(), 0));
        _log("take_then_place_two_txs", g + _gas());
    }

    /// GasBenchOlo's `take_and_rest` (buy 7 against a 5-lot ask, rest 2 at T+1) as a multicall of one TAKE with REST.
    function test_mc_take_rest() public {
        vm.prank(taker);
        book.multicall(
            0, _mc(OloOps.takeRestOp(0, true, 0, 7 * LOT, T + 1, _pos(), OloOps.poolList(_poolEntry(asks[0]))))
        );
        _row("mc_take_rest");
    }

    function test_mc_take_then_place() public {
        bytes memory ops = bytes.concat(
            OloOps.takeOp(0, true, 0, 7 * LOT, 0, OloOps.poolList(_poolEntry(asks[0]))),
            OloOps.place(0, T + 1, true, 2 * LOT, _pos())
        );
        vm.prank(taker);
        book.multicall(0, _mc(ops));
        _row("mc_take_then_place");
    }

    // ------------------------------------------------------------ a cross: buy the ask at T, sell to the bid at T+1000

    uint256 constant BUY_COST = 1_000_050;
    uint256 constant PROFIT = 9_899;

    function _cross() internal returns (address a, address b) {
        a = _plain(T, false, LOT);
        b = _plain(T + 1000, true, LOT);
    }

    /// An EOA with no capital: its accounts of both tokens written (USED, balance 0), 1 wei of each in its wallet.
    function _arb() internal returns (address arb) {
        arb = address(0xA4B1);
        base.mint(arb, 1);
        quote.mint(arb, 1);
        vm.startPrank(arb);
        base.approve(address(book), type(uint256).max);
        quote.approve(address(book), type(uint256).max);
        book.deposit(address(base), 1);
        book.withdraw(address(base), 1);
        book.deposit(address(quote), 1);
        book.withdraw(address(quote), 1);
        vm.stopPrank();
    }

    function _crossOps(address a, address b) internal view returns (bytes memory) {
        return bytes.concat(
            OloOps.takeOp(0, true, 0, LOT, 0, OloOps.poolList(_poolEntry(a))),
            OloOps.takeOp(0, false, 0, LOT, 0, OloOps.poolList(_poolEntry(b)))
        );
    }

    /// For reference: a funded taker's two takes, two transactions.
    function test_cross_two_txs() public {
        (address a, address b) = _cross();
        vm.prank(taker);
        book.take(OloOps.key(c), OloOps.poolList(_poolEntry(a)), OloOps.tagW(c, OloOps.takeW(true, LOT, 0)));
        uint256 g = _gas();
        uint256 r = _receipt();
        vm.prank(taker);
        book.take(OloOps.key(c), OloOps.poolList(_poolEntry(b)), OloOps.tagW(c, OloOps.takeW(false, LOT, 0)));
        _log("cross_two_txs", g + _gas());
        _log("cross_two_txs_receipt", r + _receipt());
    }

    /// No capital, the profit credited to the account.
    function test_mc_cross_account() public {
        (address a, address b) = _cross();
        address arb = _arb();
        vm.prank(arb);
        book.multicall(0, _mc(_crossOps(a, b)));
        _row("mc_cross_account");
        assertEq(book.balanceOf(quoteId, arb), PROFIT);
        assertEq(book.balanceOf(baseId, arb), 0);
    }

    /// No capital, the profit pushed to the wallet; nothing pulled.
    function test_mc_cross_wallet() public {
        (address a, address b) = _cross();
        address arb = _arb();
        vm.prank(arb);
        book.multicall(0x02, _mc(_crossOps(a, b)));
        _row("mc_cross_wallet");
        assertEq(quote.balanceOf(arb), 1 + PROFIT);
        assertEq(base.balanceOf(arb), 1);
    }
}
