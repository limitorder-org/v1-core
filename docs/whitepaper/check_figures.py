#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Limitorder Technology Pte. Ltd.
"""Recompute every derived number in the OLO whitepaper and check it against the printed value.

The whitepaper (Sections 2, 4 and 5, and Appendix B) prints two kinds of numbers:

  * measured gas, read here from the output of the gas benches:
        FOUNDRY_PROFILE=hirun forge build src
        forge test --isolate --match-contract GasBench -vv > gasbench.log
  * derived numbers (the worked trades, the level-book bounds, the ratios, the
    per-order figures), recomputed here from the measured gas and the EVM's
    public cost schedule.

Usage:
    python3 docs/whitepaper/check_figures.py gasbench.log [sizes.txt]

sizes.txt, optional, is the output of `FOUNDRY_PROFILE=hirun forge build src --sizes`;
with it the code sizes of Appendix B are checked too.

Exits 0 when every check passes, 1 otherwise. Standard library only.
"""

import re
import sys
from decimal import Decimal, ROUND_HALF_UP

# ---------------------------------------------------------------------------
# EVM cost schedule (Cancun) used by Section 5.3 [EIP-2929, EIP-3529, Yellow Paper]
# ---------------------------------------------------------------------------
G_INT = 21_000   # intrinsic gas of a transaction
S0 = 22_100      # a storage word written from empty (SSTORE 20,000 + cold access 2,100)
S1 = 5_000       # a storage word rewritten (SSTORE 2,900 + cold access 2,100)
REFUND_CAP = Decimal(4) / Decimal(5)   # EIP-3529: receipt gas >= 4/5 of frame gas
EIP170_LIMIT = 24_576                  # bytes of runtime code
TX_GAS_CAP = 2 ** 24                   # EIP-7825

# ---------------------------------------------------------------------------
# Measured gas: the bench label each printed figure is read from
# ---------------------------------------------------------------------------
LABELS = {
    "place_reused":   "mv_place_again",           # single placement, reused position
    "place_new":      "place_new_level",          # single placement, empty word
    "cancel":         "cancel_tail",              # cancel of a single order
    "post4_fresh":    "mv_batch4_post_fresh",     # four-order post, empty slot
    "post4_used":     "mv_batch4_post_reused",    # four-order post, used slot
    "replace4_up1":   "mv_batch4_replace_up1",    # replace a four-order slot, each up one tick (receipt)
    "take20":         "take_batches_N20_from_5",  # take 20 orders on 20 levels, five slots
    "twosided_mixed": "ts_2p2_mixed",             # two bids and two asks in one call
    "twosided_calls": "ts_2p2_calls",             # the same as one call a side
}

# The measured figures as printed in the paper (Sections 4.1-4.3 and the table of 5.3)
PRINTED_MEASURED = {
    "place_reused": 37_040,
    "place_new": 54_140,
    "cancel": 34_301,
    "post4_fresh": 82_268,
    "post4_used": 45_268,
    "replace4_up1": 41_699,
    "take20": 91_111,
    "twosided_mixed": 48_202,
    "twosided_calls": 83_647,
}


def rnd(x, places):
    """Round half up to `places` decimals, as the paper prints."""
    q = Decimal(1).scaleb(-places)
    return Decimal(str(x)).quantize(q, rounding=ROUND_HALF_UP)


def read_gas(path):
    gas = {}
    pat = re.compile(r"^\s*GAS\s+(\S+)\s+(\d+)\s*$")
    with open(path, encoding="utf-8", errors="replace") as f:
        for line in f:
            m = pat.match(line)
            if m:
                gas.setdefault(m.group(1), int(m.group(2)))
    return gas


def read_sizes(path):
    sizes = {}
    pat = re.compile(r"^\|\s*(\w+)\s*\|\s*([\d,]+)\s*\|")
    with open(path, encoding="utf-8", errors="replace") as f:
        for line in f:
            m = pat.match(line)
            if m:
                sizes[m.group(1)] = int(m.group(2).replace(",", ""))
    return sizes


class Checker:
    def __init__(self):
        self.rows = []

    def eq(self, where, what, computed, printed):
        ok = computed == printed
        self.rows.append((ok, where, what, computed, printed))

    def ratio(self, where, what, num, den, printed, places=2):
        self.eq(where, what, rnd(Decimal(num) / Decimal(den), places), Decimal(printed))

    @staticmethod
    def show(v):
        if isinstance(v, tuple):
            return " to ".join(Checker.show(x) for x in v)
        if isinstance(v, Decimal):
            return format(v, "f")
        return str(v)

    def report(self):
        w = max(len(r[2]) for r in self.rows)
        for ok, where, what, computed, printed in self.rows:
            flag = "PASS" if ok else "FAIL"
            print(f"{flag}  {where:<10} {what:<{w}}  computed {self.show(computed):>17}  printed {self.show(printed)}")
        fails = sum(1 for r in self.rows if not r[0])
        print(f"\n{len(self.rows) - fails} of {len(self.rows)} checks pass")
        return fails == 0


def main(argv):
    if len(argv) < 2:
        print(__doc__)
        return 2
    gas = read_gas(argv[1])
    missing = [lab for lab in LABELS.values() if lab not in gas]
    if missing:
        print("missing bench labels in the log: " + ", ".join(missing))
        print("run: forge test --isolate --match-contract GasBench -vv")
        return 1
    g = {k: gas[lab] for k, lab in LABELS.items()}
    c = Checker()

    # --- Measured gas against the printed figures -------------------------------
    for k, v in PRINTED_MEASURED.items():
        c.eq("measured", f"{k} ({LABELS[k]})", g[k], v)

    # --- Section 2.1: loss-versus-rebalancing, sigma^2 V / 8 ----------------------
    c.eq("2.1", "LVR at 80% volatility, % of pool value a year", rnd(Decimal("0.8") ** 2 / 8 * 100, 0), Decimal(8))

    # --- Section 4.1: batch slots --------------------------------------------------
    c.eq("4.1", "four-order post, gas an order (about, to 100)", rnd(Decimal(g["post4_used"]) / 4, -2), Decimal(11_300))

    # --- Section 4.3: storage reuse ------------------------------------------------
    c.eq("4.3", "reused vs empty placement saves s0 - s1", g["place_new"] - g["place_reused"], S0 - S1)

    # --- Section 5.1: constant-product pool against a resting ask ------------------
    x, y = Decimal(1_000), Decimal(2_000_000)     # ETH, USDC
    p0 = y / x
    K = 2 * y
    dy = K / 100                                  # a trade worth 1% of the pool
    dx = x * dy / (y + dy)                        # base bought with dy
    avg = dy / dx
    after = (y + dy) / (x - dx)
    c.eq("5.1", "1% trade: average premium over spot, % (about)", rnd((avg / p0 - 1) * 100, 0), Decimal(2))
    c.eq("5.1", "1% trade: average premium = 2*dy/K, %", rnd(2 * dy / K * 100, 0), Decimal(2))
    c.eq("5.1", "1% trade: price moved, % (about)", rnd((after / p0 - 1) * 100, 0), Decimal(4))
    cost_pool = y * 10 / (x - 10)                 # quote paid for 10 ETH
    c.eq("5.1", "10 ETH from the pool, USDC", rnd(cost_pool, 0), Decimal(20_202))
    c.eq("5.1", "pool premium over spot, %", rnd((cost_pool / (p0 * 10) - 1) * 100, 2), Decimal("1.01"))
    pa = Decimal(2_002)
    c.eq("5.1", "10 ETH from an ask at 2,002, USDC", 10 * pa, Decimal(20_020))
    c.eq("5.1", "ask size the same spend buys, ETH", rnd(rnd(cost_pool, 0) / pa, 2), Decimal("10.09"))
    saving = rnd(cost_pool, 0) - 10 * pa
    c.eq("5.1", "saving, USDC", saving, Decimal(182))
    c.eq("5.1", "saving, % of the pool cost", rnd(saving / rnd(cost_pool, 0) * 100, 1), Decimal("0.9"))

    # --- Section 5.2: the three asks -------------------------------------------------
    asks = [("o1", 5, 2_001), ("o2", 3, 2_001), ("o3", 4, 2_002)]

    def fill(order, q):
        cost, left = 0, q
        for _, a, p in order:
            n = min(a, left)
            cost += n * p
            left -= n
        return cost, q - left

    canon, _ = fill(asks, 10)
    o3_first, _ = fill([asks[2], asks[0], asks[1]], 10)
    stale_cost, stale_filled = fill(asks[1:], 10)
    c.eq("5.2", "canonical list, USDC", canon, 20_012)
    c.eq("5.2", "o3 first, USDC", o3_first, 20_014)
    c.eq("5.2", "o3 first costs p(t3) - p(t1) per unit moved", o3_first - canon, 2 * (2_002 - 2_001))
    c.eq("5.2", "stale list (o1 cancelled) fills, ETH", stale_filled, 7)

    # --- Section 5.3: the least a sorted level book can pay ---------------------------
    place_join = G_INT + S0 + 2 * S1              # order word new; level and account rewritten
    place_new = G_INT + 2 * S0 + 2 * S1           # order and level new; account and index rewritten
    place_join_recycled = G_INT + 3 * S1          # the order word recycled
    place_new_recycled = place_new - (S0 - S1)
    cancel_tomb = G_INT + 3 * S1
    cancel_unlink = G_INT + 5 * S1
    post4_new = G_INT + 8 * S0 + 5 * S1           # 4 order + 4 level words new; 4 index words and the account rewritten
    replace4_frame = G_INT + S0 + 9 * S1          # 4 order words, 4 level words, 1 index word rewritten; 1 level new
    replace4_receipt = rnd(Decimal(replace4_frame) * REFUND_CAP, 0)
    take20 = G_INT + 20 * S1
    c.eq("5.3", "G*place,join = G_int + s0 + 2 s1", place_join, 53_100)
    c.eq("5.3", "G*place,new = G_int + 2 s0 + 2 s1", place_new, 75_200)
    c.eq("5.3", "place, existing level, recycled word", place_join_recycled, 36_000)
    c.eq("5.3", "place, new level, recycled word", place_new_recycled, 58_100)
    c.eq("5.3", "cancel, tombstone (three words)", cancel_tomb, 36_000)
    c.eq("5.3", "cancel, unlinking (five words)", cancel_unlink, 46_000)
    c.eq("5.3", "post four orders on four new levels", post4_new, 222_800)
    c.eq("5.3", "replace a four-order slot (receipt, x 4/5)", replace4_receipt, Decimal(70_480))
    c.eq("5.3", "take 20 orders on 20 levels = G_int + 20 s1", take20, 121_000)
    c.eq("5.3", "four single placements, 4 x 75,200", 4 * place_new, 300_800)

    # Ratios of the table
    c.ratio("5.3 table", "place, existing level, recycled", g["place_reused"], place_join_recycled, "1.03")
    c.ratio("5.3 table", "place, new level, empty", g["place_new"], place_new, "0.72")
    c.ratio("5.3 table", "place, new level, recycled", g["place_reused"], place_new_recycled, "0.64")
    c.ratio("5.3 table", "cancel, tombstone", g["cancel"], cancel_tomb, "0.95")
    c.ratio("5.3 table", "cancel, unlinking", g["cancel"], cancel_unlink, "0.75")
    c.ratio("5.3 table", "post four orders, empty words", g["post4_fresh"], post4_new, "0.37")
    c.ratio("5.3 table", "replace a four-order slot (receipt)", g["replace4_up1"], replace4_receipt, "0.59")
    c.ratio("5.3 table", "take 20 orders, five slots", g["take20"], take20, "0.75")
    c.ratio("5.3", "level book's four-order bound vs 4 placements", post4_new, 4 * place_new, "0.74")

    # Ranges quoted in the text (Abstract, Table 1, 5.3, Section 7)
    r = lambda n, d: rnd(Decimal(n) / Decimal(d), 2)
    parity = [r(g["cancel"], cancel_tomb), r(g["place_reused"], place_join_recycled)]
    creating = [r(g["place_reused"], place_new_recycled), r(g["place_new"], place_new)]
    batches = [r(g["post4_fresh"], post4_new), r(g["replace4_up1"], replace4_receipt), r(g["take20"], take20)]
    c.eq("5.3", "parity range", (min(parity), max(parity)), (Decimal("0.95"), Decimal("1.03")))
    c.eq("5.3", "level or index word created, range", (min(creating), max(creating)), (Decimal("0.64"), Decimal("0.72")))
    c.eq("Abstract", "ladders and batch takes, range", (min(batches), max(batches)), (Decimal("0.37"), Decimal("0.75")))

    # --- Section 8: the transaction gas cap -------------------------------------------
    c.eq("8", "2^24", TX_GAS_CAP, 16_777_216)

    # --- Appendix B: code sizes -------------------------------------------------------
    if len(argv) > 2:
        sizes = read_sizes(argv[2])
        c.eq("App. B", "OloBook runtime bytes", sizes.get("OloBook"), 24_140)
        c.eq("App. B", "OloBook margin under EIP-170", EIP170_LIMIT - sizes.get("OloBook", 0), 436)
        c.eq("App. B", "OloBookExt runtime bytes", sizes.get("OloBookExt"), 23_231)

    return 0 if c.report() else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
