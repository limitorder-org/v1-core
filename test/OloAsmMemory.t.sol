// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {MockERC20} from "./utils/MockERC20.sol";
import {AsmHarness} from "./utils/AsmHarness.sol";
import {ReleaseHarness} from "./utils/ReleaseHarness.sol";
import {Brutalizer} from "./utils/Brutalizer.sol";
import {CallbackPayer} from "./utils/CallbackPayer.sol";
import {OloOps} from "./OloOps.sol";
import {OloBook} from "../src/OloBook.sol";
import {OloBookTakes} from "../src/base/OloBookTakes.sol";
import {IOloBookBase} from "../src/interfaces/IOloBookBase.sol";
import {PriceGrid} from "../src/libraries/PriceGrid.sol";
import {Market, MarketLib} from "../src/types/Market.sol";
import {MarketWord} from "../src/interfaces/MarketWord.sol";
import {
    AccountLib,
    BATCH_SUB_BASE,
    BATCH_SIDES,
    BATCH_USED,
    OloSlots,
    PoolLib,
    SUB_BITS,
    SUB_OPEN,
    SUB_Q
} from "../src/OloTypes.sol";

using MarketLib for MarketWord;

/// The OLO EVM contract's assembly, eleven of its twelve blocks, under what it must not care about (Brutalizer): the
/// scratch space and the free memory full of junk, the free memory pointer off its word boundary, narrow arguments with
/// dirty high bits. Each block runs twice on the same inputs, clean and armed, and the two runs must agree on
/// everything it produces; the frame must be intact after the armed one (`_checkMemory`: the free memory pointer, the
/// zero slot, a canary below the free memory). The slot hashes and `load`/`store` run in this frame; `_put` and
/// `_trim`, and the takes that write their event through them, run in AsmHarness: `take`, `takeAndPay` (the proceeds to
/// a wallet apart, TO) and both paid by CALLBACK through a payer (CallbackPayer); the extension's `_noAmountWords` runs
/// in ReleaseHarness. `_delegate`, the twelfth, is not covered: it never returns to Solidity.
contract OloAsmMemoryTest is Test, Brutalizer {
    AsmHarness h;
    CallbackPayer payer;
    MockERC20 base;
    MockERC20 quote;
    MarketWord c;

    /// takeAndPay's recipient: a wallet apart from the taker's.
    address constant TO = address(0xC0FFEE);

    /// A take's mode bits: WALLET, AUTO and CALLBACK (OloBookTakes' TAKE_WALLET, TAKE_AUTO, TAKE_CALLBACK).
    uint8 constant MODE_WALLET = 0x01;
    uint8 constant MODE_AUTO = 0x04;
    uint8 constant MODE_CALLBACK = 0x08;

    /// The orders' ticks: decades 38 to 48, P from 1 (LO) to below 1e11 quote wei per base wei.
    uint256 constant LO = 38 * 900_000;
    uint256 constant SPAN = 11 * 900_000;
    uint256 constant UNITS_MAX = (1 << 30) - 1;
    /// The orders' q: 0 to 9, so an order holds below 2^60 base wei.
    uint256 constant Q_MAX = 9;
    /// The taker's (this contract's) account balance of each token: room for any take of up to 2^64 base wei at
    /// those prices (below 2^101 quote wei) and for its proceeds. Its wallet and the harness hold as much of each.
    uint256 constant HELD = 1 << 126;

    function setUp() public {
        base = new MockERC20("Base", "B", 18);
        quote = new MockERC20("Quote", "Q", 18);
        h = new AsmHarness(address(base)); // any contract serves as the extension the harness never calls
        h.setToken(1, address(base));
        h.setToken(2, address(quote));
        h.setAccount(1, address(this), AccountLib.USED | HELD);
        h.setAccount(2, address(this), AccountLib.USED | HELD);
        c = _market(50, 1, 0);
        // the harness holds what a take pushes out to a wallet; this contract's wallet what a take pulls in (WALLET,
        // or the payer's callback for it), approved to both
        payer = new CallbackPayer(address(h));
        base.mint(address(h), HELD);
        quote.mint(address(h), HELD);
        base.mint(address(this), HELD);
        quote.mint(address(this), HELD);
        base.approve(address(h), type(uint256).max);
        quote.approve(address(h), type(uint256).max);
        base.approve(address(payer), type(uint256).max);
        quote.approve(address(payer), type(uint256).max);
    }

    /// A config word of market id 1 on tokens 1 (base) and 2 (quote).
    function _market(uint24 feePpm, uint16 spacing, uint96 minQuote) internal pure returns (MarketWord) {
        Market memory mk = Market({baseId: 1, quoteId: 2, feePpm: feePpm, spacing: spacing, minQuote: minQuote});
        // version 1 and the id 1, as a listing makes them
        return MarketWord.wrap(MarketWord.unwrap(mk.encode()) | (uint256(1) << 208) | (uint256(1) << 224));
    }

    function _rnd(uint256 seed, uint256 salt) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(seed, salt)));
    }

    /// A tick near `tick`: itself, or a few ticks either side.
    function _near(uint256 tick, uint256 r) internal pure returns (uint256) {
        return tick + r % 7 - 3;
    }

    // ============================================================ the slot hashes and the raw slot

    /// OloSlots' four hashes under junk in the scratch space they hash from, with a dirty maker, and with the
    /// position and the slot number above their fields (masked, as documented; `warmSlot` shifts pos's upper bits out).
    function testFuzz_slot_hashes_under_junk(uint256 cw, uint256 pos, address maker, uint256 slot, uint256 seed)
        public
    {
        MarketWord mw = MarketWord.wrap(cw);
        uint256 o = OloSlots.orderSlot(mw, pos);
        uint256 b = OloSlots.batchSlot(mw, maker, slot);
        uint256 s = OloSlots.listingSlot(mw);
        Armed memory armed = _arm(seed);
        uint256 o1 = OloSlots.orderSlot(mw, pos);
        uint256 o2 = OloSlots.orderSlot(mw, pos & 0xffffffff);
        uint256 b1 = OloSlots.batchSlot(mw, _dirtyAddress(maker, seed), slot);
        uint256 b2 = OloSlots.batchSlot(mw, maker, slot & 0xffff);
        uint256 s1 = OloSlots.listingSlot(mw);
        uint256 w1 = OloSlots.warmSlot(mw, pos);
        uint256 w2 = OloSlots.warmSlot(mw, pos & 0xffffffff);
        _checkMemory(armed);
        assertEq(o1, o, "orderSlot under junk");
        assertEq(o2, o, "orderSlot masks the position");
        assertEq(b1, b, "batchSlot with a dirty maker");
        assertEq(b2, b, "batchSlot masks the slot number");
        assertEq(s1, s, "listingSlot under junk");
        assertEq(w1, o, "warmSlot under junk, orderSlot's slot");
        assertEq(w2, o, "warmSlot keeps the position's low 32 bits");
    }

    /// OloSlots.store and load on a raw slot of this contract (above the test contract's own variables), under junk.
    function testFuzz_load_store_under_junk(uint256 slot, uint256 word, uint256 seed) public {
        slot |= 1 << 254;
        Armed memory armed = _arm(seed);
        OloSlots.store(slot, word);
        uint256 read = OloSlots.load(slot);
        _checkMemory(armed);
        assertEq(read, word);
    }

    // ============================================================ the calldata reader (OloBookTakes)

    /// `_word` reads calldata only, so there is no memory to arm: the bytes of its word within `b` are `b`'s from
    /// `start`, whatever calldata follows (`tail`). The contract reads from `start` only when the bytes it uses are
    /// within `b`.
    function testFuzz_word_reads_the_bytes_within(bytes calldata b, uint256 startSeed, bytes calldata tail)
        public
        view
    {
        vm.assume(b.length != 0);
        uint256 start = startSeed % b.length;
        bytes32 w = h.h_word(b, start, tail);
        for (uint256 k; k < 32 && start + k < b.length; ++k) {
            assertEq(w[k], b[start + k], "a byte within b");
        }
    }

    // ============================================================ the batch release's amount words (OloBookExt)

    /// `_noAmountWords` reads calldata only, and nothing of it: a pointer at the calldata's end, so both words read
    /// zero whatever the calldata holds and however long it is (`tail` in the encoding, `junk` past it), clean and
    /// under junk memory, the frame intact (the harness's `_checkMemory`). It is what a `uint256[2]` parameter of
    /// [0, 0] reads, so `_slotWalk` finds the same amount words through it as through `manageBatchSubs`'s.
    function testFuzz_noAmountWords_reads_zero(bytes calldata tail, bytes calldata junk, uint256 seed) public {
        ReleaseHarness r = new ReleaseHarness();
        for (uint256 brutal; brutal < 2; ++brutal) {
            bytes memory data = bytes.concat(abi.encodeCall(r.h_noAmountWords, (brutal == 1, seed, tail)), junk);
            (bool ok, bytes memory ret) = address(r).staticcall(data);
            assertTrue(ok, "the call");
            (uint256 word0, uint256 word1, uint256 at, uint256 size) =
                abi.decode(ret, (uint256, uint256, uint256, uint256));
            assertEq(size, data.length, "the calldata as sent");
            assertEq(at, size, "the pointer at the calldata's end");
            assertEq(word0, 0, "amount word 0");
            assertEq(word1, 0, "amount word 1");
        }
    }

    // ============================================================ the two byte writers (OloBookTakes)

    /// `_put` under junk and a misaligned free memory pointer: the 32 bytes at the offset are the word, every other
    /// byte and the length as before, the same from both runs.
    function testFuzz_put_under_junk(bytes memory before, uint256 offsetSeed, bytes32 word, uint256 seed) public view {
        if (before.length < 32) before = bytes.concat(before, new bytes(32));
        uint256 offset = offsetSeed % (before.length - 31);
        bytes memory clean = h.h_put(false, 0, before, offset, word);
        bytes memory armed = h.h_put(true, seed, before, offset, word);
        assertEq(armed, clean, "the same bytes from both runs");
        assertEq(armed.length, before.length, "the length");
        for (uint256 i; i < before.length; ++i) {
            if (i >= offset && i < offset + 32) assertEq(armed[i], word[i - offset], "the word's byte");
            else assertEq(armed[i], before[i], "a byte outside the word");
        }
    }

    /// `_trim` under junk: the length set, the bytes kept as they were, and the whole region as allocated (the
    /// length word and every byte, the trimmed ones included) untouched but for the length.
    function testFuzz_trim_under_junk(bytes memory before, uint256 lenSeed, uint256 seed) public view {
        uint256 length = lenSeed % (before.length + 1);
        (bytes memory armed, bytes32 regionBefore, bytes32 regionAfter) = h.h_trim(true, seed, before, length);
        assertEq(armed.length, length, "the length");
        for (uint256 i; i < length; ++i) {
            assertEq(armed[i], before[i], "a byte kept");
        }
        assertEq(regionAfter, regionBefore, "the region but for the length word");
    }

    // ============================================================ a take through them

    /// Up to six pool orders of either side at random ticks and sizes, a take over entries at or near their ticks.
    function _poolList(uint8 n, uint256 rnd) internal returns (bytes memory list, uint256[] memory slots) {
        bytes memory entries;
        slots = new uint256[](n);
        for (uint256 i; i < n; ++i) {
            uint256 r = _rnd(rnd, i);
            uint32 pos = uint32(1000 + i);
            uint256 tick = LO + r % SPAN;
            uint256 units = 1 + ((r >> 32) % UNITS_MAX);
            uint256 q = (r >> 72) % (Q_MAX + 1);
            bool isBid = (r >> 80) & 1 == 1;
            slots[i] = OloSlots.orderSlot(c, pos);
            h.setWord(slots[i], PoolLib.fresh(tick, q, units, isBid, address(uint160(0x1000 + i))));
            entries = bytes.concat(entries, OloOps.poolEntry(pos, _near(tick, r >> 100)));
        }
        list = OloOps.poolList(entries);
    }

    /// Up to three batch slots with four random sub-orders each, each on a random side (its side bit D_i), a take over
    /// groups naming random sub-orders at or near their ticks.
    function _batchList(uint8 k, uint256 rnd) internal returns (bytes memory list, uint256[] memory slots) {
        bytes memory groups;
        slots = new uint256[](k);
        for (uint256 j; j < k; ++j) {
            uint256 r = _rnd(rnd, 100 + j);
            address maker = address(uint160(0x2000 + j));
            uint256 word = BATCH_USED;
            uint256[4] memory ticks;
            for (uint256 i; i < 4; ++i) {
                uint256 ri = _rnd(r, i);
                uint256 tick = LO + ri % SPAN;
                uint256 open = (ri >> 32) % (UNITS_MAX + 1);
                uint256 q = (ri >> 72) % (Q_MAX + 1);
                word |= (tick | (q << SUB_Q) | (open << SUB_OPEN)) << (BATCH_SUB_BASE + i * SUB_BITS);
                word |= ((ri >> 120) & 1) << (BATCH_SIDES + i); // a live sub-order: a bid or an ask
                ticks[i] = _near(tick, ri >> 100);
            }
            slots[j] = OloSlots.batchSlot(c, maker, j);
            h.setWord(slots[j], word);
            groups = bytes.concat(groups, OloOps.slotGroup(maker, uint16(j), uint8(1 + ((r >> 8) % 15)), ticks));
        }
        list = OloOps.batchList(groups);
    }

    /// The mixed lists: `n` pool entries, then `k` batch groups.
    function _mixedList(uint8 n, uint8 k, uint256 rnd) internal returns (bytes memory list, uint256[] memory slots) {
        (bytes memory pool, uint256[] memory ps) = _poolList(n, rnd);
        (bytes memory batches, uint256[] memory bs) = _batchList(k, _rnd(rnd, 7));
        slots = new uint256[](n + k);
        for (uint256 i; i < n; ++i) {
            slots[i] = ps[i];
        }
        for (uint256 j; j < k; ++j) {
            slots[n + j] = bs[j];
        }
        list = bytes.concat(pool, batches);
    }

    /// How a take is sent: through `h_take`, or through `h_takeAndPay` with the proceeds to TO (`pay`); by this
    /// contract, or by the payer for this contract's wallet (`viaPayer`); with the params' mode byte `mode` (0 the
    /// accounts, WALLET, AUTO, WALLET | CALLBACK).
    struct How {
        bool pay;
        bool viaPayer;
        uint8 mode;
    }

    /// A plain take, as the take fuzzes send it: this contract's, settled on its accounts.
    function _plainTake() internal pure returns (How memory) {
        return How({pay: false, viaPayer: false, mode: 0});
    }

    /// takeAndPay by this contract, the proceeds to TO, paid from its account, its wallet or by AUTO (`settle` mod 3).
    function _takeAndPay(uint8 settle) internal pure returns (How memory) {
        uint8[3] memory modes = [0, MODE_WALLET, MODE_AUTO];
        return How({pay: true, viaPayer: false, mode: modes[settle % 3]});
    }

    /// A take by the payer paid by CALLBACK (WALLET | CALLBACK, the router's shape): takeAndPay to TO when `pay`, else
    /// take, the proceeds to the payer's wallet.
    function _callbackTake(bool pay) internal pure returns (How memory) {
        return How({pay: pay, viaPayer: true, mode: MODE_WALLET | MODE_CALLBACK});
    }

    // What a take leaves (`_after`): the words it wrote, then MONEY words of money at these offsets past them, base then
    // quote at each.
    uint256 constant ACCT_THIS = 0;
    uint256 constant ACCT_PAYER = 2;
    uint256 constant WALLET_THIS = 4;
    uint256 constant WALLET_PAYER = 6;
    uint256 constant WALLET_TO = 8;
    uint256 constant WALLET_HARNESS = 10;
    uint256 constant MONEY = 12;

    /// What a take leaves: the words it wrote; the accounts of this contract and of the payer; the wallets of this
    /// contract, the payer, TO and the harness.
    function _after(uint256[] memory slots) internal view returns (uint256[] memory state) {
        uint256 n = slots.length;
        state = new uint256[](n + MONEY);
        for (uint256 i; i < n; ++i) {
            state[i] = h.wordAt(slots[i]);
        }
        state[n + ACCT_THIS] = h.accountOf(1, address(this));
        state[n + ACCT_THIS + 1] = h.accountOf(2, address(this));
        state[n + ACCT_PAYER] = h.accountOf(1, address(payer));
        state[n + ACCT_PAYER + 1] = h.accountOf(2, address(payer));
        address[4] memory holders = [address(this), address(payer), TO, address(h)];
        for (uint256 j; j < 4; ++j) {
            state[n + WALLET_THIS + 2 * j] = base.balanceOf(holders[j]);
            state[n + WALLET_THIS + 2 * j + 1] = quote.balanceOf(holders[j]);
        }
    }

    /// The money a take moved, from what it left before (`s0`) and after (`s1`): the taker paid from its account, or
    /// with WALLET from this contract's wallet into the harness (pulled, or by the payer's callback); it received to
    /// TO's wallet (takeAndPay), with WALLET to its own wallet, else to its account; nothing else moved. (AUTO pays
    /// from the account: this contract's holds HELD, more than any take here.)
    function _checkMoney(
        How memory how,
        bool buyBase,
        uint256 baseAmount,
        uint256 quoteAmount,
        uint256[] memory s0,
        uint256[] memory s1,
        uint256 n
    ) internal pure {
        uint256[] memory e = new uint256[](MONEY);
        for (uint256 i; i < MONEY; ++i) {
            e[i] = s0[n + i];
        }
        // a buy pays quote (the second of each pair) and receives base, a sell the other way
        uint256 tin = buyBase ? 1 : 0;
        uint256 tout = 1 - tin;
        uint256 paid = buyBase ? quoteAmount : baseAmount;
        uint256 got = buyBase ? baseAmount : quoteAmount;
        uint256 acct = how.viaPayer ? ACCT_PAYER : ACCT_THIS;
        if (how.mode & MODE_WALLET != 0) {
            e[WALLET_THIS + tin] -= paid;
            e[WALLET_HARNESS + tin] += paid;
        } else {
            e[acct + tin] -= paid;
        }
        if (how.pay) {
            e[WALLET_TO + tout] += got;
            e[WALLET_HARNESS + tout] -= got;
        } else if (how.mode & MODE_WALLET != 0) {
            e[(how.viaPayer ? WALLET_PAYER : WALLET_THIS) + tout] += got;
            e[WALLET_HARNESS + tout] -= got;
        } else {
            e[acct + tout] += got;
        }
        for (uint256 i; i < MONEY; ++i) {
            assertEq(s1[n + i], e[i], "the money the take moved");
        }
    }

    /// `data` sent to the harness by the taker: this contract, or the payer for this contract's wallet.
    function _send(How memory how, bytes memory data) internal returns (bool, bytes memory) {
        if (how.viaPayer) return address(payer).call(abi.encodeCall(CallbackPayer.pay, (data)));
        return address(h).call(data);
    }

    /// One run of a take: the walk and the amounts, or the revert data; its logs; what it left (`_after`).
    struct Run {
        bool ok;
        OloBookTakes.Walk w;
        uint256 baseAmount;
        uint256 quoteAmount;
        bytes err;
        Vm.Log[] logs;
        uint256[] state;
    }

    /// One take through its wrapper (`h_take` or `h_takeAndPay`), kept from reverting the test: a refusal comes back
    /// as `ok` false with its revert data.
    function _run(How memory how, bool brutal, uint256 seed, uint256 params, bytes memory list, uint256[] memory slots)
        internal
        returns (Run memory r)
    {
        bytes memory data = how.pay
            ? abi.encodeCall(AsmHarness.h_takeAndPay, (brutal, seed, c, params, list, TO))
            : abi.encodeCall(AsmHarness.h_take, (brutal, seed, c, params, list));
        vm.recordLogs();
        bytes memory ret;
        (r.ok, ret) = _send(how, data);
        r.logs = vm.getRecordedLogs();
        if (r.ok) (r.w, r.baseAmount, r.quoteAmount) = abi.decode(ret, (OloBookTakes.Walk, uint256, uint256));
        else r.err = ret;
        r.state = _after(slots);
    }

    /// The entry itself, `takeAndPay` on the harness, from the state the clean run of its wrapper started from: the
    /// same amounts or refusal, logs and state as the wrapper's, so the wrapper's copy of the entry's steps is the
    /// entry's.
    function _entryAgrees(How memory how, uint256 params, bytes memory list, uint256[] memory slots, Run memory clean)
        internal
    {
        vm.recordLogs();
        (bool ok, bytes memory ret) = _send(how, abi.encodeCall(OloBook.takeAndPay, (c, list, params, TO)));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256[] memory state = _after(slots);
        assertEq(ok, clean.ok, "the entry: taken or refused alike");
        assertEq(
            ret, clean.ok ? abi.encode(clean.baseAmount, clean.quoteAmount) : clean.err, "the entry: amounts or refusal"
        );
        assertEq(logs.length, clean.logs.length, "the entry: the events");
        for (uint256 i; i < logs.length; ++i) {
            assertEq(logs[i].emitter, clean.logs[i].emitter, "the entry: an event's emitter");
            assertEq(logs[i].data, clean.logs[i].data, "the entry: an event's data");
            assertEq(logs[i].topics.length, clean.logs[i].topics.length, "the entry: an event's topics");
            for (uint256 t; t < logs[i].topics.length; ++t) {
                assertEq(logs[i].topics[t], clean.logs[i].topics[t], "the entry: a topic");
            }
        }
        for (uint256 i; i < state.length; ++i) {
            assertEq(state[i], clean.state[i], "the entry: a word, an account or a wallet after");
        }
    }

    /// A take twice over `list`, clean and armed, sent as `how` says: the walk, the fills, the amounts, the words
    /// written, the accounts and wallets, and the Take event, data and topics byte for byte, agree; the event decodes
    /// to the walk's fills; the money moved is what the amounts say, to TO through takeAndPay. A takeAndPay runs a
    /// third time through the entry itself (`_entryAgrees`). A take the clean run refuses, the armed run refuses alike,
    /// with the same revert data (a revert writes nothing). The one refusal these lists can meet is SellBelowFee, a
    /// sell whose quote does not pass its fee (`test_take_a_sell_below_its_fee_refused_alike_under_junk`); any other
    /// fails the test. `taken`: the take went through (false: refused, SellBelowFee).
    function _takeTwice(
        How memory how,
        bytes memory list,
        uint256[] memory slots,
        bool buyBase,
        uint256 amount,
        uint256 seed
    ) internal returns (bool taken) {
        uint256 params = OloOps.takeW(buyBase, amount, how.mode);
        uint256[] memory before = _after(slots);
        uint256 snap = vm.snapshotState();
        Run memory r1 = _run(how, false, 0, params, list, slots);
        if (how.pay) {
            vm.revertToState(snap);
            _entryAgrees(how, params, list, slots, r1);
        }
        vm.revertToState(snap);
        Run memory r2 = _run(how, true, seed, params, list, slots);
        assertEq(r2.ok, r1.ok, "taken or refused alike");
        if (!r1.ok) {
            assertEq(r2.err, r1.err, "the same refusal");
            assertEq(r1.err, abi.encodeWithSelector(IOloBookBase.SellBelowFee.selector), "a sell below its fee");
            assertFalse(buyBase, "SellBelowFee refuses a sell only");
            for (uint256 i; i < before.length; ++i) {
                assertEq(r1.state[i], before[i], "a refusal writes nothing and moves nothing");
                assertEq(r2.state[i], before[i], "a refusal writes nothing and moves nothing");
            }
            return false;
        }
        taken = true;
        OloBookTakes.Walk memory w1 = r1.w;
        OloBookTakes.Walk memory w2 = r2.w;
        assertEq(w2.remaining, w1.remaining, "remaining");
        assertEq(w2.sum, w1.sum, "sum");
        assertEq(w2.low, w1.low, "low");
        assertEq(w2.cap, w1.cap, "cap");
        assertEq(w2.count, w1.count, "count");
        assertEq(w2.mode, w1.mode, "mode");
        assertEq(w2.out, w1.out, "out");
        assertEq(w2.seg, w1.seg, "seg");
        assertEq(w2.fills, w1.fills, "the fills");
        // every field, those above and the ones a take only reads (c, buyBase, amount, maxLeft)
        assertEq(abi.encode(w2), abi.encode(w1), "the whole walk");
        assertEq(r2.quoteAmount, r1.quoteAmount, "quote");
        assertEq(r2.baseAmount, r1.baseAmount, "base");
        for (uint256 i; i < r1.state.length; ++i) {
            assertEq(r2.state[i], r1.state[i], "a word, an account or a wallet after");
        }
        _checkMoney(how, buyBase, r1.baseAmount, r1.quoteAmount, before, r1.state, slots.length);
        Vm.Log[] memory l1 = r1.logs;
        Vm.Log[] memory l2 = r2.logs;
        assertEq(l2.length, l1.length, "the events");
        if (l1.length == 0) {
            assertEq(w1.count, 0, "no event only when nothing filled");
            return true;
        }
        assertEq(l1.length, 1, "one event");
        assertEq(l2[0].data, l1[0].data, "the event's data, padding included");
        assertEq(l2[0].topics.length, l1[0].topics.length, "the topics");
        for (uint256 i; i < l1[0].topics.length; ++i) {
            assertEq(l2[0].topics[i], l1[0].topics[i], "a topic");
        }
        (uint256 packed, uint256 baseAmount, uint256 quoteAmount, uint256 fee, bytes memory fills) =
            abi.decode(l1[0].data, (uint256, uint256, uint256, uint256, bytes));
        assertEq(packed, (buyBase ? 1 : 0) | (w1.count << 8), "packed");
        assertEq(baseAmount, r1.baseAmount, "baseAmount");
        assertLe(fee, quoteAmount, "the fee within the quote");
        assertEq(fills, w1.fills, "the event's fills are the walk's");
        assertEq(l1[0].topics[0], IOloBookBase.Take.selector, "the topic");
        assertEq(l1[0].topics[1], bytes32((uint256(1) << 16) | 1), "the market key: id 1, version 1");
        address taker = how.viaPayer ? address(payer) : address(this);
        assertEq(l1[0].topics[2], bytes32(uint256(uint160(taker))), "the taker");
    }

    /// forge-config: default.fuzz.runs = 128
    function testFuzz_take_pool_under_junk(uint8 n, uint256 rnd, bool buyBase, uint256 amount, uint256 seed) public {
        n = uint8(bound(n, 1, 6));
        amount = bound(amount, 1, type(uint64).max);
        (bytes memory list, uint256[] memory slots) = _poolList(n, rnd);
        _takeTwice(_plainTake(), list, slots, buyBase, amount, seed);
    }

    /// forge-config: default.fuzz.runs = 128
    function testFuzz_take_batches_under_junk(uint8 k, uint256 rnd, bool buyBase, uint256 amount, uint256 seed) public {
        k = uint8(bound(k, 1, 3));
        amount = bound(amount, 1, type(uint64).max);
        (bytes memory list, uint256[] memory slots) = _batchList(k, rnd);
        _takeTwice(_plainTake(), list, slots, buyBase, amount, seed);
    }

    /// forge-config: default.fuzz.runs = 128
    function testFuzz_take_mixed_under_junk(uint8 n, uint8 k, uint256 rnd, bool buyBase, uint256 amount, uint256 seed)
        public
    {
        n = uint8(bound(n, 1, 4));
        k = uint8(bound(k, 1, 2));
        amount = bound(amount, 1, type(uint64).max);
        (bytes memory list, uint256[] memory slots) = _mixedList(n, k, rnd);
        _takeTwice(_plainTake(), list, slots, buyBase, amount, seed);
    }

    /// The pool takes through takeAndPay: the proceeds to TO, paid from the account, the wallet or by AUTO.
    /// forge-config: default.fuzz.runs = 128
    function testFuzz_takeAndPay_pool_under_junk(
        uint8 n,
        uint256 rnd,
        bool buyBase,
        uint256 amount,
        uint8 settle,
        uint256 seed
    ) public {
        n = uint8(bound(n, 1, 6));
        amount = bound(amount, 1, type(uint64).max);
        (bytes memory list, uint256[] memory slots) = _poolList(n, rnd);
        _takeTwice(_takeAndPay(settle), list, slots, buyBase, amount, seed);
    }

    /// The batch takes through takeAndPay, as the pool takes.
    /// forge-config: default.fuzz.runs = 128
    function testFuzz_takeAndPay_batches_under_junk(
        uint8 k,
        uint256 rnd,
        bool buyBase,
        uint256 amount,
        uint8 settle,
        uint256 seed
    ) public {
        k = uint8(bound(k, 1, 3));
        amount = bound(amount, 1, type(uint64).max);
        (bytes memory list, uint256[] memory slots) = _batchList(k, rnd);
        _takeTwice(_takeAndPay(settle), list, slots, buyBase, amount, seed);
    }

    /// The mixed takes through takeAndPay, as the pool takes.
    /// forge-config: default.fuzz.runs = 128
    function testFuzz_takeAndPay_mixed_under_junk(
        uint8 n,
        uint8 k,
        uint256 rnd,
        bool buyBase,
        uint256 amount,
        uint8 settle,
        uint256 seed
    ) public {
        n = uint8(bound(n, 1, 4));
        k = uint8(bound(k, 1, 2));
        amount = bound(amount, 1, type(uint64).max);
        (bytes memory list, uint256[] memory slots) = _mixedList(n, k, rnd);
        _takeTwice(_takeAndPay(settle), list, slots, buyBase, amount, seed);
    }

    /// The mixed takes paid by CALLBACK: the payer takes with WALLET | CALLBACK for this contract's wallet and its
    /// callback pays the harness from that wallet; through takeAndPay (`pay`) the proceeds go to TO, through take to
    /// the payer's wallet.
    /// forge-config: default.fuzz.runs = 128
    function testFuzz_take_callback_under_junk(
        uint8 n,
        uint8 k,
        uint256 rnd,
        bool buyBase,
        uint256 amount,
        bool pay,
        uint256 seed
    ) public {
        n = uint8(bound(n, 1, 4));
        k = uint8(bound(k, 1, 2));
        amount = bound(amount, 1, type(uint64).max);
        (bytes memory list, uint256[] memory slots) = _mixedList(n, k, rnd);
        _takeTwice(_callbackTake(pay), list, slots, buyBase, amount, seed);
    }

    /// A take the contract refuses is refused alike, clean and armed, by take, by takeAndPay and paid by CALLBACK. A
    /// sell of 1 base wei into a batch bid at P = 1 (LO, q 0, 5 base wei open): the quote floor(1) = 1 does not pass
    /// its fee ceil(1 x 50 / 1e6) = 1, so every run reverts SellBelowFee with the same data and writes nothing; each of
    /// the four must be refused (`_takeTwice` holds the refusal to SellBelowFee). The fuzzes above can draw such a
    /// take: a sell that fills 1 base wei at P below 2.
    function test_take_a_sell_below_its_fee_refused_alike_under_junk() public {
        address maker = address(uint160(0x2000));
        uint256 slot = OloSlots.batchSlot(c, maker, 0);
        h.setWord(slot, BATCH_USED | ((LO | (uint256(5) << SUB_OPEN)) << BATCH_SUB_BASE) | (uint256(1) << BATCH_SIDES));
        uint256[4] memory ticks;
        ticks[0] = LO;
        uint256[] memory slots = new uint256[](1);
        slots[0] = slot;
        bytes memory list = OloOps.batchList(OloOps.slotGroup(maker, 0, 0x1, ticks));
        assertFalse(_takeTwice(_plainTake(), list, slots, false, 1, 7), "take: refused");
        assertFalse(_takeTwice(_takeAndPay(0), list, slots, false, 1, 8), "takeAndPay: refused");
        assertFalse(_takeTwice(_callbackTake(true), list, slots, false, 1, 9), "takeAndPay by CALLBACK: refused");
        assertFalse(_takeTwice(_callbackTake(false), list, slots, false, 1, 10), "take by CALLBACK: refused");
    }

    /// The take's BadTakeList under junk: a position segment of partial entries, a group naming no sub-order.
    function test_take_bad_list_refused_under_junk() public {
        uint256 params = OloOps.takeW(true, 5e6, 0);
        bytes memory halfEntries = OloOps.poolList(new bytes(9));
        vm.expectRevert(IOloBookBase.BadTakeList.selector);
        h.h_take(true, 5, c, params, halfEntries);
        bytes memory noSub = OloOps.batchList(abi.encodePacked(address(0x2000), uint16(0), uint8(0)));
        vm.expectRevert(IOloBookBase.BadTakeList.selector);
        h.h_take(true, 6, c, params, noSub);
    }

    /// The Take event's ABI padding is zero whatever memory held past the free memory pointer before the take, and
    /// the data is the clean run's byte for byte. Regression: the fills were once built in assembly at the free
    /// memory pointer with nothing zeroed up front, and `_fillList` zeroed nothing after its last record, so the
    /// padding read whatever memory held (zero on chain only because nothing wrote there before the buffer was
    /// opened). Now `new bytes` zeroes the buffer and `emit` pads. Four fills of 9 bytes after a 4-byte header: 40
    /// bytes, padded to 64.
    function test_take_event_padding_under_junk() public {
        bytes memory entries;
        for (uint32 i; i < 4; ++i) {
            uint256 tick = 38_700_001 + i;
            h.setWord(OloSlots.orderSlot(c, 1000 + i), PoolLib.fresh(tick, 0, 5, false, address(uint160(0x1000 + i))));
            entries = bytes.concat(entries, OloOps.poolEntry(1000 + i, tick));
        }
        bytes memory list = OloOps.poolList(entries);
        uint256 params = OloOps.takeW(true, 20, 0);
        uint256 snap = vm.snapshotState();
        vm.recordLogs();
        h.h_take(false, 0, c, params, list);
        bytes memory clean = vm.getRecordedLogs()[0].data;
        vm.revertToState(snap);
        vm.recordLogs();
        h.h_take(true, 0x1234, c, params, list);
        bytes memory data = vm.getRecordedLogs()[0].data;
        (,,,, bytes memory fills) = abi.decode(data, (uint256, uint256, uint256, uint256, bytes));
        assertEq(fills.length, 40, "four records after the segment header");
        assertEq(data.length, 0xc0 + 64, "the fills padded to two words");
        for (uint256 i = 0xc0 + fills.length; i < data.length; ++i) {
            assertEq(uint8(data[i]), 0, "the event's ABI padding under junk past the free memory pointer");
        }
        assertEq(data, clean, "the data as from a clean frame");
    }
}
