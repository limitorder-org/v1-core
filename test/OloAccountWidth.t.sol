// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {OloBase} from "./OloBase.sol";
import {OloOps} from "./OloOps.sol";
import {MockERC20} from "./utils/MockERC20.sol";
import {SafeTransfer} from "../src/libraries/SafeTransfer.sol";
import {AccountLib} from "../src/OloTypes.sol";
import {MarketWord} from "../src/interfaces/MarketWord.sol";

/// Owner accounts of 255 bits, as the fee pot's (2026-11-22). Until then an owner's account held 2^128 - 1, and a
/// settle whose proceeds passed it reverted AmountOverflow on the account and could only be paid through the wallet.
/// With the quote token paused that path reverts too, and a cancel pays the fills and refunds the open escrow in one
/// settle, so the base escrow, a token that still moves, was held with the quote; an older version's batch slot had no
/// way out (a batch modify or replace there is MarketFrozen, and no batch operation nets in a multicall). The case: a
/// 24-decimal quote, WETH at 10^15 tokens (P = 10^21 quote wei a base wei, tick 53,100,000), a 2 WETH
/// ask filled for 1 WETH (10^39 quote wei, 2.94 times 2^128 - 1), a fee change, the quote paused. Here the cancel
/// settles on the accounts, the WETH withdraws at once, and the quote waits in the account for the token to move.
contract OloAccountWidthTest is OloBase {
    uint256 internal constant TICK = 53_100_000; // decade 59, mantissa 100,000: P = 10^21
    uint256 internal constant WETH = 1e18;
    uint256 internal constant PROCEEDS = 1e39; // 1 WETH at P
    uint256 internal constant FEE = 1e36; // 1,000 ppm of it
    uint256 internal constant OLD_CAP = (1 << 128) - 1; // an owner's account before 2026-11-22
    uint16 internal constant SLOT = 0;

    MockERC20 internal weth;
    MockERC20 internal q; // 24 decimals
    uint32 internal m2;
    MarketWord internal v1; // the version the maker's orders rest in
    address internal maker = address(0xA5C);
    address internal buyer = address(0xB0B);

    function setUp() public {
        _deploy();
        weth = new MockERC20("Wrapped Ether", "WETH", 18);
        q = new MockERC20("Q", "Q", 24);
        // the report's market: 1,000 ppm, a maker share of 0 (the whole fee to the pot)
        book.setGlobalMakerShare(0);
        m2 = book.listMarketQuote(address(weth), address(q), 1000, 6, 1, 0);
        v1 = book.configOf(m2);
        weth.mint(maker, 2 * WETH);
        vm.startPrank(maker);
        weth.approve(address(book), type(uint256).max);
        q.approve(address(book), type(uint256).max);
        book.deposit(address(weth), 2 * WETH);
        vm.stopPrank();
        q.mint(buyer, PROCEEDS + FEE);
        vm.prank(buyer);
        q.approve(address(book), type(uint256).max);
    }

    /// The buyer takes 1 WETH from `list` through its wallet, paying 10^39 + 10^36 quote wei.
    function _buyOne(bytes memory list) internal {
        vm.prank(buyer);
        (uint256 baseAmount, uint256 quoteAmount) =
            book.take(OloOps.key(v1), list, OloOps.tagW(v1, OloOps.takeW(true, WETH, 0x01)));
        assertEq(baseAmount, WETH);
        assertEq(quoteAmount, PROCEEDS + FEE);
    }

    /// The owner moves the fee (version 2), and the quote token is paused.
    function _feeMoveThenPause() internal {
        book.setMarketFee(m2, 1100, 0);
        assertTrue(MarketWord.unwrap(book.configOf(m2)) != MarketWord.unwrap(v1), "v1 is an older version now");
        _pause();
    }

    /// The quote token stops moving out of anyone's hands (a mock, which a state snapshot does not hold).
    function _pause() internal {
        vm.mockCallRevert(address(q), abi.encodeWithSelector(MockERC20.transfer.selector), bytes("paused"));
        vm.mockCallRevert(address(q), abi.encodeWithSelector(MockERC20.transferFrom.selector), bytes("paused"));
    }

    /// The maker's accounts after a cancel of the filled half: its WETH refunded, its proceeds past the old cap, the
    /// fee in the pot, and the contract holding exactly what the accounts hold; then the WETH withdraws while the quote
    /// is paused, and the quote once the token moves again.
    function _afterCancel() internal {
        assertEq(_bal(maker, weth), WETH, "the open WETH refunded to the account");
        assertEq(_bal(maker, q), PROCEEDS, "the proceeds credited whole");
        assertGt(_bal(maker, q), OLD_CAP, "past an owner account's old cap");
        assertEq(_pot(q), FEE, "the fee in the pot");
        assertEq(q.balanceOf(address(book)), _bal(maker, q) + _pot(q), "held = the accounts");
        vm.startPrank(maker);
        book.withdraw(address(weth), WETH);
        assertEq(weth.balanceOf(maker), WETH, "the WETH leaves while the quote is paused");
        vm.expectRevert(SafeTransfer.TransferFailed.selector);
        book.withdraw(address(q), PROCEEDS);
        vm.clearMockedCalls();
        book.withdraw(address(q), PROCEEDS);
        vm.stopPrank();
        assertEq(q.balanceOf(maker), PROCEEDS, "the quote withdraws once the token moves");
    }

    /// The report's case, a batch slot of the older version: the cancel through the wallet still reverts on the paused
    /// quote, and the cancel on the accounts, which reverted AmountOverflow with an owner's account of 128 bits, settles.
    function test_an_old_batch_cancel_past_2_128_frees_the_base_while_the_quote_is_paused() public {
        uint256[4] memory orders;
        orders[0] = OloOps.sub(TICK, 2 * WETH);
        uint256[3] memory w = OloOps.batchW(OloOps.POST, false, SLOT, 0, 0, orders);
        vm.prank(maker);
        book.manageBatchSubs(OloOps.key(v1), w[0], [w[1], w[2]]);
        _buyOne(OloOps.batchList(OloOps.slotGroup(maker, SLOT, 0x1, [TICK, 0, 0, 0])));
        _feeMoveThenPause();
        // through the wallet: the quote's push reverts, the WETH refund with it
        vm.prank(maker);
        vm.expectRevert(SafeTransfer.TransferFailed.selector);
        book.manageBatchSubs(
            OloOps.key(v1), OloOps.tagW(v1, OloOps.maskW(OloOps.CANCEL, SLOT, 0x02, 0x1)[0]), [uint256(0), 0]
        );
        // on the accounts: settles
        vm.prank(maker);
        book.manageBatchSubs(
            OloOps.key(v1), OloOps.tagW(v1, OloOps.maskW(OloOps.CANCEL, SLOT, 0, 0x1)[0]), [uint256(0), 0]
        );
        (uint256 word,) = book.batchOf(v1, maker, SLOT);
        assertEq(word & ~uint256(2), 0, "the slot holds nothing but USED");
        _afterCancel();
    }

    /// A pool order of the older version, cancelled on the accounts by `cancel` and by a multicall CANCEL (the ledger's
    /// settle): both credit the proceeds past 2^128 - 1.
    function test_an_old_pool_cancel_past_2_128_settles_on_the_accounts() public {
        uint32 pos = 77;
        vm.prank(maker);
        book.place(OloOps.key(v1), OloOps.placeW(false, TICK, 2 * WETH, pos, 0));
        _buyOne(OloOps.poolList(OloOps.poolEntry(pos, TICK)));
        _feeMoveThenPause();
        uint256 snap = vm.snapshotState();
        vm.prank(maker);
        book.cancel(OloOps.key(v1), OloOps.tagW(v1, OloOps.posW(pos, 0)));
        _afterCancel();
        vm.revertToState(snap);
        _pause();
        vm.prank(maker);
        book.multicall(0, bytes.concat(OloOps.header(v1), OloOps.cancel(0, pos)));
        _afterCancel();
    }

    /// A taker's proceeds past 2^128 - 1 credited to its account, and a deposit past it: a maker deposits 10^39 quote
    /// wei and bids 1 WETH with it, and a seller's 10^39 - 10^36 lands in its account.
    function test_a_deposit_and_a_take_past_2_128_land_in_the_accounts() public {
        q.mint(maker, PROCEEDS);
        vm.startPrank(maker);
        book.deposit(address(q), PROCEEDS);
        assertGt(_bal(maker, q), OLD_CAP, "a deposit past the old cap");
        book.place(OloOps.key(v1), OloOps.placeW(true, TICK, WETH, 5, 0));
        vm.stopPrank();
        address seller = address(0x5E11);
        weth.mint(seller, WETH);
        vm.startPrank(seller);
        weth.approve(address(book), type(uint256).max);
        book.deposit(address(weth), WETH);
        (, uint256 quoteAmount) = book.take(
            OloOps.key(v1), OloOps.poolList(OloOps.poolEntry(5, TICK)), OloOps.tagW(v1, OloOps.takeW(false, WETH, 0))
        );
        vm.stopPrank();
        assertEq(quoteAmount, PROCEEDS - FEE);
        assertEq(_bal(seller, q), PROCEEDS - FEE, "the seller's proceeds credited whole");
        assertGt(_bal(seller, q), OLD_CAP);
        assertEq(q.balanceOf(address(book)), _bal(seller, q) + FEE, "held = the account and the fee held for the maker");
        assertEq(AccountLib.AMOUNT_MASK, (1 << 255) - 1, "an account holds 2^255 - 1");
    }

    /// The mirror, the base paused: a batch bid of an older version owes its maker the base
    /// it bought and a quote credit past 2^128 - 1, its open escrow refunded and its share of the fee. At P = 10^21, a
    /// fee of 1% and a maker share of 100%: a bid of 80 tokens escrows 8e40 quote wei from the wallet, half fills (a
    /// rebate of 4e38, past the old cap alone), the fee moves, the base token is paused. The cancel through the wallet
    /// reverts on the base's push; on the accounts it settles (it reverted AmountOverflow with 128-bit accounts), and
    /// the healthy quote, 4e40 + 4e38, withdraws while the base waits in the account.
    function test_an_old_batch_bid_past_2_128_frees_the_quote_while_the_base_is_paused() public {
        MockERC20 b = new MockERC20("B", "B", 18);
        MockERC20 qq = new MockERC20("QQ", "QQ", 24);
        book.setGlobalMakerShare(10_000);
        uint32 id = book.listMarketQuote(address(b), address(qq), 10_000, 6, 1, 0);
        MarketWord c1 = book.configOf(id);
        qq.mint(maker, 8e40);
        vm.prank(maker);
        qq.approve(address(book), type(uint256).max);
        b.mint(buyer, 4e19);
        vm.prank(buyer);
        b.approve(address(book), type(uint256).max);
        uint256[4] memory orders;
        orders[0] = OloOps.sub(TICK, 8e19); // 80 tokens at P = 10^21: 8e40 quote wei
        uint256[3] memory w = OloOps.withSides(OloOps.batchW(OloOps.POST, true, SLOT, 0x02, 0, orders), 0x1);
        vm.prank(maker);
        book.manageBatchSubs(OloOps.key(c1), w[0], [w[1], w[2]]);
        assertEq(qq.balanceOf(maker), 0, "escrowed from the wallet");
        vm.prank(buyer); // here a seller of half the bid
        book.take(
            OloOps.key(c1),
            OloOps.batchList(OloOps.slotGroup(maker, SLOT, 0x1, [TICK, 0, 0, 0])),
            OloOps.tagW(c1, OloOps.takeW(false, 4e19, 0x01))
        );
        book.setMarketFee(id, 10_100, 0); // c1 an older version
        vm.mockCallRevert(address(b), abi.encodeWithSelector(MockERC20.transfer.selector), bytes("paused"));
        vm.prank(maker);
        vm.expectRevert(SafeTransfer.TransferFailed.selector);
        book.manageBatchSubs(
            OloOps.key(c1), OloOps.tagW(c1, OloOps.maskW(OloOps.CANCEL, SLOT, 0x02, 0x1)[0]), [uint256(0), 0]
        );
        vm.prank(maker);
        book.manageBatchSubs(
            OloOps.key(c1), OloOps.tagW(c1, OloOps.maskW(OloOps.CANCEL, SLOT, 0, 0x1)[0]), [uint256(0), 0]
        );
        assertEq(_bal(maker, qq), 4e40 + 4e38, "the open quote refunded and the rebate, in the account");
        assertGt(4e38, OLD_CAP, "the rebate alone past the old cap");
        assertEq(_bal(maker, b), 4e19, "the base bought, in the account");
        vm.prank(maker);
        book.withdraw(address(qq), 4e40 + 4e38);
        assertEq(qq.balanceOf(maker), 4e40 + 4e38, "the healthy quote leaves while the base is paused");
        vm.prank(maker);
        vm.expectRevert(SafeTransfer.TransferFailed.selector);
        book.withdraw(address(b), 4e19);
    }
}
