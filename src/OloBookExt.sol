// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Limitorder Technology Pte. Ltd. Patent pending.
pragma solidity 0.8.38;

import {OloBookBase} from "./base/OloBookBase.sol";
import {IOloBookExt} from "./interfaces/IOloBookExt.sol";
import {IOloBookRelease} from "./interfaces/IOloBookRelease.sol";
import {IOloFlashCallback} from "./interfaces/IOloFlashCallback.sol";
import {AccountLib, BatchLib, OloSlots, PoolLib, PoolWord, SET_USED, TICK_FIELD} from "./OloTypes.sol";
import {OloMath} from "./libraries/OloMath.sol";
import {PriceGrid} from "./libraries/PriceGrid.sol";
import {SafeTransfer} from "./libraries/SafeTransfer.sol";
import {
    C_FEE_PPM,
    C_FEE_PPM_FIELD,
    C_KEY_MASK,
    C_MAKER_BPS,
    C_MAKER_BPS_FIELD,
    C_MARKET_ID,
    C_PROPRIETARY_FLAG,
    C_VERSION,
    Market,
    MarketLib
} from "./types/Market.sol";
import {MarketWord} from "./interfaces/MarketWord.sol";

using MarketLib for MarketWord;

/// @title OloBookExt
/// @notice Delegatecall extension of OloBook holding the cold entries (listing, admin, pre-warming, flash and a
/// release paid to an address) and a multicall TAKE op's walk (`multicallTake`). It is meant to run in the OLO EVM
/// contract's storage only. Called directly it acts on its own storage, which the contract never reads: its owner is
/// zero, so the admin entries revert; listMarketQuote and warmPool write its own slots, harmlessly;
/// collectFees(address(0)) sends any native coin forced into it to its fee recipient, which is zero; flash finds no
/// token in its own registry (unless one was listed there) and would call back from its own address, which a callback
/// that checks the OLO EVM contract's refuses; settlePositionToAddress finds no order; and multicallTake is Locked, as
/// its own lock never reads LOCK_TAKE_OP.
contract OloBookExt is IOloBookExt, IOloBookRelease, OloBookBase {
    // ------------------------------------------------------------------- admin
    // Every entry that writes checks the reentrancy lock, so none runs inside another call's token transfer.

    /// @inheritdoc IOloBookExt
    function listMarketQuote(
        address base,
        address quote,
        uint24 feePpm,
        uint8 sigFigs,
        uint96 minQuote,
        uint16 positionsToWarm
    ) external payable returns (uint32 marketId) {
        return _list(base, quote, feePpm, sigFigs, minQuote, positionsToWarm, 0);
    }

    /// @inheritdoc IOloBookExt
    function listMarketQuoteProprietary(
        address base,
        address quote,
        uint24 feePpm,
        uint8 sigFigs,
        uint96 minQuote,
        uint16 positionsToWarm,
        address policy
    ) external payable returns (uint32 marketId) {
        if (!canListProprietaryMarkets[msg.sender]) revert NotProprietaryLister();
        if (policy.code.length == 0) revert BadPolicy();
        marketId = _list(base, quote, feePpm, sigFigs, minQuote, positionsToWarm, C_PROPRIETARY_FLAG);
        // the market's policy, for good: no entry changes it (a lister upgrades its rules behind its own address)
        proprietaryMarketPolicy[marketId] = policy;
        emit ProprietaryMarketListed(marketId, msg.sender, policy);
    }

    /// @inheritdoc IOloBookExt
    function setProprietaryListingAllowed(address lister, bool allowed) external onlyOwner {
        _checkUnlocked();
        canListProprietaryMarkets[lister] = allowed;
        emit ProprietaryListerSet(lister, allowed);
    }

    /// @notice Lists a market, open (`proprietary` 0) or proprietary (`proprietary` C_PROPRIETARY_FLAG, its key bit):
    /// the checks and the writes of `listMarketQuote`, the bit in the parameters, so a proprietary market and an open
    /// one of the same parameters are two listings, each listed once.
    function _list(
        address base,
        address quote,
        uint24 feePpm,
        uint8 sigFigs,
        uint96 minQuote,
        uint16 positionsToWarm,
        uint256 proprietary
    ) internal returns (uint32 marketId) {
        _checkUnlocked();
        if (msg.value != listingFee) revert BadListingFee();
        if (sigFigs < PriceGrid.MIN_SIG_FIGS || sigFigs > PriceGrid.MAX_SIG_FIGS) revert BadMarketConfig();
        if (feePpm > MarketLib.MAX_FEE_PPM) revert BadMarketConfig();
        // the pair's defaults, one read: its fee floor (else the global one) and the maker share the market starts
        // with (else the global one)
        uint256 pair = _pairWord(base, quote);
        (uint256 floorPpm,) = _pairFeeFloor(pair);
        if (feePpm < floorPpm) revert FeeTooLow();
        (uint256 makerBps,) = _pairMakerBps(pair);
        MarketWord params = Market({
            baseId: uint32(_registerToken(base)),
            quoteId: uint32(_registerToken(quote)),
            feePpm: feePpm,
            spacing: PriceGrid.spacingOf(sigFigs),
            minQuote: minQuote
        }).encode();
        params = MarketWord.wrap(MarketWord.unwrap(params) | proprietary);
        // a token against itself is refused, by the ids in C
        if (params.baseId() == params.quoteId()) revert BadMarketConfig();
        // one listing per set of parameters: their listing word, keyed by the parameters alone, is written once (a
        // later fee or share change of the market neither frees them nor takes others)
        uint256 listingSlot = OloSlots.listingSlot(params);
        if (OloSlots.load(listingSlot) != 0) revert MarketExists();
        marketId = ++marketCount;
        OloSlots.store(listingSlot, marketId);
        // C: the parameters, the maker share, version 1 and the id
        MarketWord c = MarketWord.wrap(
            MarketWord.unwrap(params) | (makerBps << C_MAKER_BPS) | (1 << C_VERSION)
                | (uint256(marketId) << C_MARKET_ID)
        );
        OloSlots.store(_marketSlot(marketId), MarketWord.unwrap(c));
        emit MarketListed(marketId, base, quote, MarketWord.unwrap(c));
        if (positionsToWarm != 0) _warmPool(c, 0, positionsToWarm);
    }

    /// @inheritdoc IOloBookExt
    function setMarketMakerShare(uint256 marketId, uint48 makerBps) external onlyOwner {
        _checkUnlocked();
        if (makerBps > BPS) revert MakerShareTooHigh();
        MarketWord c = _marketOf(marketId);
        if (c.makerBps() == makerBps) revert NoChange();
        // in place, a new version: the share's field rewritten, the id, the key and the fee kept
        _setVersion(marketId, (MarketWord.unwrap(c) & ~C_MAKER_BPS_FIELD) | (uint256(makerBps) << C_MAKER_BPS), 0);
    }

    /// @inheritdoc IOloBookExt
    function setMarketFee(uint256 marketId, uint24 feePpm, uint64 positionsToWarm) external onlyOwner {
        _checkUnlocked();
        if (feePpm > MarketLib.MAX_FEE_PPM) revert BadMarketConfig();
        MarketWord c = _marketOf(marketId);
        if (c.feePpm() == feePpm) revert NoChange();
        // at most 1% from the market's fee, up or down
        _checkFeeStep(c.feePpm(), feePpm);
        // in place, a new version: the fee's field rewritten, the id, the key and the maker share kept
        _setVersion(
            marketId, (MarketWord.unwrap(c) & ~C_FEE_PPM_FIELD) | (uint256(feePpm) << C_FEE_PPM), positionsToWarm
        );
    }

    /// @inheritdoc IOloBookExt
    function setGlobalFeeFloor(uint32 feePpm) external onlyOwner {
        _checkUnlocked();
        uint256 fromPpm = globalFeeFloor;
        // the bound, at most 1,000,000 (BadMarketConfig), and the write: the rule the constructor's floor meets too
        _setGlobalFeeFloor(feePpm);
        // and a step of at most 1% from the floor it replaced, up or down (the constructor's floor takes no step)
        _checkFeeStep(fromPpm, feePpm);
    }

    /// @inheritdoc IOloBookExt
    function setGlobalMakerShare(uint24 makerBps) external onlyOwner {
        _checkUnlocked();
        if (makerBps > BPS) revert MakerShareTooHigh();
        globalMakerBps = uint16(makerBps);
        emit GlobalMakerShareSet(uint16(makerBps));
    }

    /// @inheritdoc IOloBookExt
    function setPairFeeFloor(address tokenA, address tokenB, uint32 feePpm, bool pairSet) external onlyOwner {
        _checkUnlocked();
        if (feePpm > MarketLib.MAX_FEE_PPM || tokenA == tokenB) revert BadMarketConfig();
        // a lift names no floor
        if (!pairSet && feePpm != 0) revert BadMarketConfig();
        (address token0, address token1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        uint256 pair = _pairDefaults[token0][token1];
        // the floor a listing of the pair meets moves at most 1%, up or down: before, the pair's own floor when set,
        // else the global one; after, the floor set, or for a lift the global one (a first set and a lift included)
        (uint256 fromPpm,) = _pairFeeFloor(pair);
        _checkFeeStep(fromPpm, pairSet ? feePpm : globalFeeFloor);
        // the floor's field and SET bit rewritten, the maker share's kept
        uint256 rest = pair & ~(PAIR_FLOOR_SET | PAIR_FLOOR_MASK);
        if (pairSet) {
            _pairDefaults[token0][token1] = rest | PAIR_FLOOR_SET | feePpm;
            emit PairFeeFloorSet(token0, token1, uint24(feePpm));
        } else {
            _pairDefaults[token0][token1] = rest;
            emit PairFeeFloorLifted(token0, token1);
        }
    }

    /// @inheritdoc IOloBookExt
    function setPairMakerShare(address tokenA, address tokenB, uint40 makerBps, bool pairSet) external onlyOwner {
        _checkUnlocked();
        if (tokenA == tokenB) revert BadMarketConfig();
        if (makerBps > BPS) revert MakerShareTooHigh();
        // a lift names no share
        if (!pairSet && makerBps != 0) revert BadMarketConfig();
        (address token0, address token1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        // the share's field and SET bit rewritten, the fee floor's kept
        uint256 rest = _pairDefaults[token0][token1] & ~(PAIR_SHARE_SET | PAIR_SHARE_FIELD);
        if (pairSet) {
            _pairDefaults[token0][token1] = rest | PAIR_SHARE_SET | (uint256(makerBps) << PAIR_SHARE_SHIFT);
            emit PairMakerShareSet(token0, token1, uint16(makerBps));
        } else {
            _pairDefaults[token0][token1] = rest;
            emit PairMakerShareLifted(token0, token1);
        }
    }

    /// @inheritdoc IOloBookExt
    function setCurrentListingFee(uint80 fee) external onlyOwner {
        _checkUnlocked();
        listingFee = fee;
        emit ListingFeeSet(fee);
    }

    /// @inheritdoc IOloBookExt
    function setFeeRecipient(address newFeeRecipient) external onlyOwner {
        _checkUnlocked();
        _setFeeRecipient(newFeeRecipient);
    }

    /// @inheritdoc IOloBookExt
    function collectFees(address token) external lock returns (uint256 amount) {
        if (token == address(0)) {
            // the native currency: the listing fees (and anything forced in, which only this moves out)
            amount = address(this).balance;
            if (amount != 0) SafeTransfer.transferNative(feeRecipient, amount);
        } else {
            uint256 id = tokenId[token];
            if (id == 0) revert UnknownToken();
            uint256 pot = OloSlots.potKey(id);
            amount = AccountLib.amountOf(_accounts[pot]);
            _accounts[pot] = AccountLib.USED;
            _push(token, feeRecipient, amount);
        }
        emit FeesCollected(token, feeRecipient, amount);
    }

    // ------------------------------------------------------------------- flash

    /// @inheritdoc IOloBookExt
    function flash(address token, uint256 amount, bytes calldata data) external {
        // not inside another call's token transfer; the lock stays open, so the callback may call any entry
        _checkUnlocked();
        uint256 id = tokenId[token];
        if (id == 0) revert UnknownToken();
        if (amount == 0) revert ZeroSize();
        // an account's bound, checked before the credit's add as a deposit checks it
        if (amount > AccountLib.AMOUNT_MASK) revert AmountOverflow();
        // a caller to call back: an address without code (a plain account) has none, and is told so
        if (msg.sender.code.length == 0) revert BadAddress();
        // one flash at a time, so that `_flashToken` names the token of every flash open
        if (_flashToken != address(0)) revert FlashLocked();
        _credit(id, amount);
        // the caller's work, on its accounts, with the token kept in until it returns (`_push`); a callback's revert
        // is the flash's
        _flashToken = token;
        IOloFlashCallback(msg.sender).oloFlashCallback(token, amount, data);
        _flashToken = address(0);
        // the repayment: the account holds the amount again, or the whole call reverts (InsufficientBalance)
        _debit(id, amount);
        emit Flash(msg.sender, token, amount);
    }

    // ------------------------------------------------------- multicall TAKE op

    /// @notice A multicall TAKE op's walk, for OloBook's `multicall` alone (it marks `_locked` LOCK_TAKE_OP around
    /// the delegatecall; any other caller is Locked): `take`'s walk over `list` in version `c`, fill-or-kill and the Take
    /// event as `take`'s, settled by nothing here: the taker's flows are returned, signed, for the multicall's ledger.
    /// The walk runs here so that OloBook's own take keeps one shape (a second caller of the walk in OloBook cost every
    /// take about 110 gas, measured 2026-11-23). An op with REST is `_takeRestOp`'s.
    function multicallTake() external returns (int256 quoteFlow, int256 baseFlow) {
        if (_locked != LOCK_TAKE_OP) revert Locked();
        // the calldata OloBook builds: the selector, C, then the op's bytes as the multicall holds them (op 29 | list)
        MarketWord c = MarketWord.wrap(uint256(bytes32(msg.data[4:])));
        uint256 opWord = uint256(bytes32(msg.data[36:]));
        bytes calldata list = msg.data[65:];
        if (c.isProprietary()) _admit(c.marketId(), false);
        uint256 flags = uint8(opWord >> OP_TAKE_FLAGS_AT);
        if (flags & OP_TAKE_REST != 0) return _takeRestOp(c, opWord, flags, list);
        uint256 mode = flags & 0xfe;
        if (mode & ~uint256(TAKE_QUOTE | TAKE_FOK) != 0) revert BadFlags();
        uint256 amount = uint112(opWord >> OP_TAKE_AMOUNT_AT);
        Walk memory walk;
        walk.remaining = mode & TAKE_QUOTE != 0 ? type(uint256).max : amount;
        walk.c = c;
        walk.buyBase = flags & 1 != 0;
        walk.amount = amount;
        walk.maxLeft = uint80(opWord >> OP_TAKE_MAX_LEFT_AT);
        walk.mode = mode;
        _takeFills(walk, list);
        (uint256 baseAmount, uint256 quoteAmount) = _finishTake(walk, 0);
        // both below 2^235 (OloBookTakes' note 3)
        if (walk.buyBase) return (-int256(quoteAmount), int256(baseAmount));
        return (int256(quoteAmount), -int256(baseAmount));
    }

    /// @notice A TAKE op with REST (OloBookTakes' layout): `takeThenRest`'s fills and rest, settled by nothing here:
    /// the fills' flows and the rest's escrow (the token the take pays, as there) are returned, signed, for the
    /// multicall's ledger. The fills are in version `c`; the rest in the market's current version, the caller
    /// admitted again as a maker. Logs the Take event, then the rest's Placed, as `takeThenRest` does. Of maxLeft's
    /// bytes it reads the limit (17-20) and the position (21-24): the last two (25-26) are not read, and nothing
    /// checks them.
    function _takeRestOp(MarketWord c, uint256 opWord, uint256 flags, bytes calldata list)
        internal
        returns (int256 quoteFlow, int256 baseFlow)
    {
        if (flags & ~uint256(1 | OP_TAKE_REST | TAKE_PROBES) != 0) revert BadFlags();
        uint256 amount = uint112(opWord >> OP_TAKE_AMOUNT_AT);
        Walk memory walk;
        walk.remaining = amount;
        walk.c = c;
        walk.buyBase = flags & 1 != 0;
        walk.amount = amount;
        _takeFills(walk, list);
        // a limit past 26 bits is no tick: refused whatever is left (below them `_restsAt` values any tick safely, and
        // a remainder checks the limit is a maker's below)
        uint256 tick = uint32(opWord >> OP_REST_TICK_AT);
        if (tick > TICK_FIELD) revert TickOutOfRange();
        (uint256 q, uint256 units, uint256 stored, bool rests) = _restsAt(c, tick, walk.remaining);
        if (walk.remaining != 0 && !c.makerTick(tick)) revert TickOutOfRange();
        uint256 escrow;
        uint256 landed;
        uint256 placed;
        MarketWord cur;
        if (rests) {
            if (c.isProprietary()) _admit(c.marketId(), true);
            cur = _current(MarketWord.wrap(MarketWord.unwrap(c) & C_KEY_MASK));
            (landed,, escrow, placed) = _placeOp(
                cur,
                walk.buyBase,
                tick,
                q,
                units,
                stored,
                uint32(opWord >> OP_REST_POS_AT),
                uint8(flags & TAKE_PROBES),
                _acctKeys(cur)
            );
        }
        // escrow 0: the rest's escrow joins the flows returned, never `_finishTake`'s own debit or pull
        (uint256 baseAmount, uint256 quoteAmount) = _finishTake(walk, 0);
        if (rests) emit Placed(msg.sender, _eventWord(cur.marketKey(), placed, stored, landed));
        // all below 2^235 (OloBookTakes' note 3), the escrow too
        if (walk.buyBase) return (-int256(quoteAmount + escrow), int256(baseAmount));
        return (int256(quoteAmount), -int256(baseAmount + escrow));
    }

    /// @notice A take's settlement, as OloBookTakes' does it, except under a multicall TAKE op (`_locked`
    /// LOCK_TAKE_OP, which `multicallTake` requires): the multicall books the taker's side in its ledger, so nothing
    /// settles here. OloBook's own takes never run this override: it is the extension's.
    function _settleTake(uint256 settle, uint256 keyIn, uint256 amountIn, uint256 keyOut, uint256 amountOut)
        internal
        override
    {
        if (_locked == LOCK_TAKE_OP) return;
        super._settleTake(settle, keyIn, amountIn, keyOut, amountOut);
    }

    // ------------------------------------------------------------- pre-warming
    // Anyone may pay for this; a market's creator or the protocol typically does. It writes position words that are
    // still zero so the first order there rewrites a nonzero word (2.9k) instead of a fresh one (20k). Batch slots
    // and accounts are each owner's own: a public warming of them would serve nobody in particular.

    /// @inheritdoc IOloBookExt
    function warmPool(uint32 marketId, uint32 from, uint256 n) external {
        _checkUnlocked();
        if (n == 0 || n > 512) revert BadWarmRange();
        _warmPool(_market(marketId), from, n);
    }

    // ------------------------------------------------------------ the ext's own
    // Run by the entries above only, so the OLO EVM contract's bytecode never holds them.

    /// @notice The token's id, registering it on first sight (a listing's tokens; the registry holds up to 2^32 - 1).
    /// A token has code: address(0) and any other address without code are refused, since every deposit of one would
    /// revert and its market be dead. Nothing else about a token is checked: an address with
    /// code that is no token lists (a wallet that delegates to code, EIP-7702, among them), a dead market too.
    function _registerToken(address token) internal returns (uint256 id) {
        id = tokenId[token];
        if (id == 0) {
            if (token.code.length == 0) revert BadMarketConfig();
            id = ++tokenCount;
            if (id > MarketLib.MAX_TOKEN_ID) revert TokenRegistryFull();
            tokenId[token] = id;
            tokenAddr[id] = token;
        }
    }

    /// @notice The current C of market `marketId`, one listed (UnknownMarket otherwise).
    function _marketOf(uint256 marketId) internal view returns (MarketWord) {
        if (marketId == 0 || marketId > marketCount) revert UnknownMarket();
        return _market(uint32(marketId)); // a listed id, below 2^32
    }

    /// @notice Makes `changed` (the market's current C with a field of its tag rewritten) the market's next version:
    /// its version one more (TooManyVersions past MarketLib.MAX_VERSION; a value set back to an earlier one is a new
    /// version too, never the old one again), stored as the market's current C, and logged; then `positionsToWarm`
    /// pool positions of the new version warmed from 0. Orders resting in the versions before keep their C: they fill
    /// at their fee, settle at their share, and cancel and claim, but no entry rests a new order there.
    function _setVersion(uint256 marketId, uint256 changed, uint256 positionsToWarm) internal {
        MarketWord c = MarketWord.wrap(changed);
        if (c.version() == MarketLib.MAX_VERSION) revert TooManyVersions();
        unchecked {
            // the version below its maximum: one more stays in its 16 bits
            c = MarketWord.wrap(changed + (1 << C_VERSION));
        }
        OloSlots.store(_marketSlot(uint32(marketId)), MarketWord.unwrap(c)); // checked by `_marketOf`
        emit MarketConfigSet(uint32(marketId), c.version(), MarketWord.unwrap(c));
        if (positionsToWarm != 0) _warmPool(c, 0, positionsToWarm);
    }

    /// @notice Refuses an owner's call that moves a fee by more than 1% of the quote, MarketLib.MAX_FEE_STEP_PPM, up or
    /// down (FeeStepTooLarge): `fromPpm` the fee or floor in force, `toPpm` the one the call asks for.
    function _checkFeeStep(uint256 fromPpm, uint256 toPpm) internal pure {
        uint256 step = toPpm > fromPpm ? toPpm - fromPpm : fromPpm - toPpm;
        if (step > MarketLib.MAX_FEE_STEP_PPM) revert FeeStepTooLarge();
    }

    /// @notice Writes USED into the pool positions `from` .. `from + n - 1` that are still untouched (a position number
    /// is 32 bits: past 2^32 - 1 the range goes on from 0), so the first order in each rewrites a nonzero word (2.9k)
    /// instead of a fresh one (20k). Anyone may pay.
    function _warmPool(MarketWord c, uint32 from, uint256 n) internal {
        if (!c.isSet()) revert UnknownMarket();
        uint256 end = from + n;
        for (uint256 pos = from; pos < end; ++pos) {
            uint256 slot = OloSlots.warmSlot(c, pos);
            if (OloSlots.load(slot) == 0) OloSlots.store(slot, PoolLib.USED);
        }
        emit PoolWarmed(uint48(c.marketKey()), from, n);
    }

    // ------------------------------------------------------------------ release to a recipient

    /// @dev `settlePositionToAddress`'s params bits that must be zero: the flags byte (32-39) and 41-205, every bit
    /// between pos and the tag but cancel (40). A literal: a constant defined by an expression can change the
    /// contract's code (`test_zero_bits` holds it to its layout, bit by bit). Any set is BadFlags but the batch bit
    /// (205), which makes the params a batch slot's: an order's path tests no bit more than before it.
    uint256 internal constant RELEASE_ZERO_BITS = 0x3ffffffffffffffffffffffffffffffffffffffffeff00000000;

    /// @dev `settlePositionToAddress`'s cancel bit.
    uint256 internal constant RELEASE_CANCEL = 0x10000000000;

    /// @dev `settlePositionToAddress`'s batch bit (205): the params name a batch slot as `manageBatchSubs`'s do.
    uint256 internal constant RELEASE_BATCH = 0x2000000000000000000000000000000000000000000000000000;

    /// @dev A batch release's params bits that must be zero: the flags byte (20-27) and 32-204, the ticks, the sides
    /// and the unread bits, which a cancel and a claim leave alone. A literal, as RELEASE_ZERO_BITS
    /// (`test_batch_zero_bits` holds it, bit by bit).
    uint256 internal constant RELEASE_BATCH_ZERO_BITS = 0x1fffffffffffffffffffffffffffffffffffffffffff0ff00000;

    /// @inheritdoc IOloBookRelease
    /// @dev Under delegatecall from the OLO EVM contract (its fallback), on its storage: `claim`'s and `cancel`'s ops,
    /// or with the batch bit `manageBatchSubs`'s cancel and claim (`_releaseBatch`, from the zero bits' branch), then
    /// a push of each token released. A release only credits, so it settles by pushes alone, and none of the account helpers runs (calling
    /// them from here moved them out of line in this contract's flash and listing, 50 to 60 gas each, measured).
    /// Called on the extension's own address, it finds no order (its storage holds none).
    function settlePositionToAddress(MarketWord k, uint256 params, address to)
        external
        lock
        returns (uint256 proceeds)
    {
        // a wallet: not 0 (a release kept in the account is `claim`'s and `cancel`'s), not this contract (a transfer
        // to itself would strand the amount: `withdrawTo`'s rule)
        if (to == address(0) || to == address(this)) revert BadAddress();
        if (params & RELEASE_ZERO_BITS != 0) {
            // a batch slot's params (bit 205), or BadFlags
            if (params & RELEASE_BATCH == 0) revert BadFlags();
            _releaseBatch(k.withTag(params), params, to);
            return 0;
        }
        // the version the order rests in: the key and the tag the params carry
        MarketWord c = k.withTag(params);
        uint32 pos = uint32(params);
        PoolWord word;
        uint256 filled;
        int256 quoteFlow;
        int256 baseFlow;
        uint256 market = c.marketKey();
        uint256 slot = OloSlots.orderSlot(c, pos);
        if (params & RELEASE_CANCEL != 0) {
            uint256 open;
            (word, open, filled, proceeds, quoteFlow, baseFlow) = _cancelOp(c, slot);
            if (filled != 0) {
                emit Claimed(msg.sender, _eventWord(market, PoolWord.unwrap(word), filled, pos), proceeds);
            }
            emit Cancelled(msg.sender, _eventWord(market, PoolWord.unwrap(word), open, pos));
        } else {
            (word, filled, proceeds, quoteFlow, baseFlow) = _claimOp(c, slot);
            emit Claimed(msg.sender, _eventWord(market, PoolWord.unwrap(word), filled, pos), proceeds);
        }
        // a release credits each token (an order's proceeds and refund), never debits
        uint256 keys = _acctKeys(c);
        if (quoteFlow > 0) _push(tokenAddr[_quoteKey(keys)], to, uint256(quoteFlow));
        if (baseFlow > 0) _push(tokenAddr[_baseKey(keys)], to, uint256(baseFlow));
    }

    /// @dev A batch release: `manageBatchSubs`'s cancel or claim of the caller's slot in version `c`, with
    /// `_manageBatch`'s checks and masks for the two kinds, its walk and flows (`_slotWalk`, `_batchFlows`, the
    /// same functions), its two words and its event; the flows pushed to `to` as an order's are, not settled on the
    /// accounts. A cancel and a claim rest no order, so the walk reads neither the params' ticks and sides nor the
    /// amount words (`_noAmountWords`) and notes nothing bad (`sums.bad` is set for a rested order only). Its own
    /// pushes and an early return, measured against one push tail shared with an order's path: that cost an order's
    /// claim and cancel +116 and +117 (via-IR's stack layout), this +20 and -20.
    function _releaseBatch(MarketWord c, uint256 params, address to) internal {
        uint256 kind = params & BP_KIND_MASK;
        if (kind != BATCH_CANCEL && kind != BATCH_CLAIM) revert BadBatch();
        uint256 mask = (params >> BP_MASK) & SUBS_MASK;
        // a claim reads no mask: one set is refused, as every bit a cancel and a claim leave alone
        if (params & RELEASE_BATCH_ZERO_BITS != 0 || (kind == BATCH_CLAIM && mask != 0)) revert BadFlags();
        uint256 slotNo = uint16(params >> BP_SLOT);
        uint256 slot = OloSlots.batchSlot(c, msg.sender, slotNo);
        uint256 setSlot;
        unchecked {
            setSlot = slot + 1; // a hash: never the last slot
        }
        uint256 word = OloSlots.load(slot);
        uint256 set = OloSlots.load(setSlot);
        SlotSums memory sums;
        sums.next = word;
        sums.set = set | SET_USED;
        SlotMasks memory masks;
        uint256 acted; // for the event: the sub-orders settled (cancel), paid (claim)
        if (kind == BATCH_CLAIM) {
            acted = BatchLib.filledMask(word, set);
            if (acted == 0) revert NothingToClaim();
            masks.claim = acted;
        } else {
            if (mask == 0) revert BadBatch();
            acted = mask & BatchLib.liveMask(word);
            if (acted == 0) revert NoOrder();
            masks.settle = acted;
        }
        _slotWalk(sums, c, params, _noAmountWords(), word, set, masks);
        OloSlots.store(slot, sums.next);
        if (sums.set != set) OloSlots.store(setSlot, sums.set);
        emit BatchUpdated(msg.sender, _batchEventWord(c.marketKey(), kind, acted, slotNo), sums.next, sums.set);
        (int256 quoteFlow, int256 baseFlow) = _batchFlows(c, sums);
        // a release credits each token (the sub-orders' proceeds and refunds), never debits
        uint256 keys = _acctKeys(c);
        if (quoteFlow > 0) _push(tokenAddr[_quoteKey(keys)], to, uint256(quoteFlow));
        if (baseFlow > 0) _push(tokenAddr[_baseKey(keys)], to, uint256(baseFlow));
    }

    /// @dev The amount words `_slotWalk` takes, for a batch release, which rests no order and so never reads them:
    /// Solidity makes a calldata array only from a parameter, and this entry has none. Two words at the calldata's
    /// end stand for them: every word read from there is zero (as `OloBookTakes._word`'s reads past the calldata are).
    function _noAmountWords() internal pure returns (uint256[2] calldata words) {
        assembly ("memory-safe") {
            words := calldatasize()
        }
    }
}
