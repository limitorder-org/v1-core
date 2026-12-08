#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Limitorder Technology Pte. Ltd.
"""Recompute every derived number of the companion article "OLO Book: cost model and gas measurements"
and check it against the printed value.

Inputs are the outputs of the gas benches, any number of them:
    forge test --isolate --match-contract GasBench -vv > gasbench.log
    EIP7702=true forge test --isolate --evm-version prague --match-contract GasBench7702 -vv > gasbench7702.log

Usage:
    python3 docs/whitepaper/check_companion.py gasbench.log [gasbench7702.log] [--sizes sizes.txt]

A check whose bench rows are in none of the logs is reported as SKIP; any FAIL exits 1. Standard library only.
"""

import math
import re
import sys
from decimal import Decimal, ROUND_HALF_UP

G_INT, S0, S1, R = 21_000, 22_100, 5_000, 2_100
CAP = 2 ** 24


def rnd(x, places=0):
    q = Decimal(1).scaleb(-places)
    return Decimal(str(x)).quantize(q, rounding=ROUND_HALF_UP)


def fit(xs, ys):
    n = len(xs); mx = sum(xs) / n; my = sum(ys) / n
    b = sum((x - mx) * (y - my) for x, y in zip(xs, ys)) / sum((x - mx) ** 2 for x in xs)
    return my - b * mx, b


def lstsq3(rows, ys):
    A = [[sum(r[i] * r[j] for r in rows) for j in range(3)] for i in range(3)]
    v = [sum(r[i] * y for r, y in zip(rows, ys)) for i in range(3)]
    for i in range(3):
        p = A[i][i]; A[i] = [x / p for x in A[i]]; v[i] /= p
        for k in range(3):
            if k != i:
                f = A[k][i]; A[k] = [x - f * y for x, y in zip(A[k], A[i])]; v[k] -= f * v[i]
    return v


class Checks:
    def __init__(self, gas):
        self.g, self.rows = gas, []

    def need(self, *labels):
        return all(l in self.g for l in labels)

    def eq(self, where, what, computed, printed):
        self.rows.append(("PASS" if computed == printed else "FAIL", where, what, computed, printed))

    def skip(self, where, what):
        self.rows.append(("SKIP", where, what, "", ""))

    def report(self):
        w = max(len(r[2]) for r in self.rows)
        for st, where, what, c, p in self.rows:
            show = lambda v: format(v, "f") if isinstance(v, Decimal) else str(v)
            print(f"{st}  {where:<9} {what:<{w}}  computed {show(c):>12}  printed {show(p)}")
        n = {s: sum(1 for r in self.rows if r[0] == s) for s in ("PASS", "FAIL", "SKIP")}
        print(f"\n{n['PASS']} pass, {n['FAIL']} fail, {n['SKIP']} skipped")
        return n["FAIL"] == 0


def main(argv):
    if len(argv) < 2:
        print(__doc__); return 2
    sizes_path, logs = None, []
    it = iter(argv[1:])
    for a in it:
        if a == "--sizes":
            sizes_path = next(it)
        else:
            logs.append(a)
    gas = {}
    for path in logs:
        for line in open(path, encoding="utf-8", errors="replace"):
            m = re.match(r"^\s*GAS\s+(\S+)\s+(\d+)\s*$", line)
            if m:
                gas.setdefault(m.group(1), int(m.group(2)))
    c = Checks(gas)
    g = gas.get

    # ---- 2.2 the placement model
    if c.need("place_new_level", "place_reused_slot"):
        c.eq("2.2", "residual, never-written position", g("place_new_level") - (G_INT + S0 + S1 + R), 3_940)
        c.eq("2.2", "residual, reused position", g("place_reused_slot") - (G_INT + 2 * S1 + R), 3_940)
        c.eq("2.2", "never-written less reused = s0 - s1", g("place_new_level") - g("place_reused_slot"), 17_100)

    # ---- 3.2 the bounds
    for what, val, printed in [("place, existing level, empty", G_INT + S0 + 2 * S1, 53_100),
                               ("place, existing level, recycled", G_INT + 3 * S1, 36_000),
                               ("place, new level, empty", G_INT + 2 * S0 + 2 * S1, 75_200),
                               ("place, new level, recycled", G_INT + S0 + 3 * S1, 58_100),
                               ("cancel, unlinked", G_INT + 5 * S1, 46_000),
                               ("move to a new level (receipt)", int(rnd(Decimal(G_INT + S0 + 3 * S1) * 4 / 5)), 46_480),
                               ("move to an existing level (receipt)", int(rnd(Decimal(G_INT + 3 * S1) * 4 / 5)), 28_800),
                               ("post 4, existing levels", G_INT + (2 * 4 + 1) * S1, 66_000),
                               ("post 4, new levels", G_INT + 4 * (2 * S0 + S1) + S1, 222_800),
                               ("replace 4 (receipt)", int(rnd(Decimal(G_INT + (2 * 4 + 2) * S1 + (S0 - S1)) * 4 / 5)), 70_480),
                               ("cancel 4 (receipt)", int(rnd(Decimal(G_INT + (2 * 4 + 1) * S1) * 4 / 5)), 52_800),
                               ("take over 20 levels", G_INT + 20 * S1, 121_000),
                               ("4 x 75,200", 4 * (G_INT + 2 * S0 + 2 * S1), 300_800)]:
        c.eq("3.2", what, val, printed)
    c.eq("3.2", "four-order bound / four placements", rnd(Decimal(222_800) / 300_800, 2), Decimal("0.74"))
    c.eq("3.2", "adjacent ticks: one index write", G_INT + 8 * S0 + 2 * S1, 207_800)
    if c.need("mv_batch4_post_fresh"):
        c.eq("3.2", "post of four against 207,800", rnd(Decimal(g("mv_batch4_post_fresh")) / 207_800, 2), Decimal("0.40"))
    c.eq("3.2", "207,800 / four placements", rnd(Decimal(207_800) / 300_800, 2), Decimal("0.69"))
    c.eq("3.1", "bitmap tree, 3 s1", 3 * S1, 15_000)
    c.eq("3.1", "segment tree, 24 s1", 24 * S1, 120_000)
    c.eq("3.1", "log256 2^24 / log2 2^24", (math.ceil(24 / 8), 24), (3, 24))
    c.eq("2.2", "calldata of a full slot (39 bytes) / an order", (39 * 16, 39 * 16 // 4), (624, 156))

    # ---- 4.2 the fourteen-row table
    table = [("1", "place_new_level", 53_100, 54_140, "1.02"), ("2", "place_reused_slot", 36_000, 37_040, "1.03"),
             ("3", "place_new_level", 75_200, 54_140, "0.72"), ("4", "place_reused_slot", 58_100, 37_040, "0.64"),
             ("5", "cancel_tail", 36_000, 34_301, "0.95"), ("6", "cancel_tail", 46_000, 34_301, "0.75"),
             ("7", "mv_move_mid", 46_480, 32_385, "0.70"), ("8", "mv_move_mid", 28_800, 32_385, "1.12"),
             ("9", "mv_batch4_post_reused", 66_000, 45_268, "0.69"), ("10", "mv_batch4_post_fresh", 222_800, 82_268, "0.37"),
             ("11", "mv_batch4_replace_up1", 70_480, 41_699, "0.59"), ("12", "mv_batch4_cancel_all", 52_800, 40_161, "0.76"),
             ("13", "take_internal_buy_N20", 121_000, 160_319, "1.32"), ("14", "take_batches_N20_from_5", 121_000, 91_111, "0.75")]
    for row, lab, bound, printed, ratio in table:
        if c.need(lab):
            c.eq("Table 2", f"row {row} measured ({lab})", g(lab), printed)
            c.eq("Table 2", f"row {row} ratio", rnd(Decimal(g(lab)) / bound, 2), Decimal(ratio))
        else:
            c.skip("Table 2", f"row {row}")
    if c.need("mv_move_mid"):
        c.eq("4.2", "move against the unscaled 36,000", rnd(Decimal(g("mv_move_mid")) / 36_000, 2), Decimal("0.90"))
    if c.need("place_new_level", "place_reused_slot", "cancel_tail"):
        c.eq("4.2", "lifecycle, empty word", (g("place_new_level") + g("cancel_tail"), rnd(Decimal(g("place_new_level") + g("cancel_tail")) / 89_100, 2)), (88_441, Decimal("0.99")))
        c.eq("4.2", "lifecycle, recycled word", (g("place_reused_slot") + g("cancel_tail"), rnd(Decimal(g("place_reused_slot") + g("cancel_tail")) / 72_000, 2)), (71_341, Decimal("0.99")))
    if c.need("mv_batch4_post_reused", "mv_batch4_post_fresh", "place_reused_slot", "place_new_level"):
        c.eq("4.2", "post of four, used, an order / ratio", (Decimal(g("mv_batch4_post_reused")) / 4, rnd(Decimal(g("mv_batch4_post_reused")) / 4 / g("place_reused_slot"), 2)), (Decimal("11317"), Decimal("0.31")))
        c.eq("4.2", "post of four, fresh, an order / ratio", (Decimal(g("mv_batch4_post_fresh")) / 4, rnd(Decimal(g("mv_batch4_post_fresh")) / 4 / g("place_new_level"), 2)), (Decimal("20567"), Decimal("0.38")))
    if c.need("ts_2p2_mixed", "ts_2p2_calls"):
        c.eq("4.2", "requote 2 + 2: one slot / two calls", (g("ts_2p2_mixed"), g("ts_2p2_calls"), rnd(Decimal(g("ts_2p2_mixed")) / g("ts_2p2_calls"), 2)), (48_202, 83_647, Decimal("0.58")))

    # ---- 5 batch fits
    fits = [("post_fresh", 77_815, "1111.5", 7), ("post_reused", 40_815, "1111.5", 7), ("replace_up1", 35_450, "1560.5", 7),
            ("bids_replace_down1", 40_803, "2130.5", 7), ("modify_all_up1", 35_320, "1647", 8), ("cancel_all", 38_365, "449", 0),
            ("claim_filled", 38_622, "1048", 0)]
    fitted = {}
    for k, g_p, b_p, e_p in fits:
        labs = [f"mv_batch{m}_{k}" for m in (1, 2, 3, 4)]
        if not c.need(*labs):
            c.skip("Table 4", k); continue
        ys = [g(l) for l in labs]
        gg, bb = fit([1, 2, 3], ys[:3]); err = ys[3] - (gg + 4 * bb)
        fitted[k] = (gg, bb)
        c.eq("Table 4", f"{k}: g, beta, error at m = 4", (rnd(gg), rnd(bb, 1), rnd(err)), (Decimal(g_p), Decimal(b_p).quantize(Decimal("0.1")), Decimal(e_p)))
    if "post_fresh" in fitted and "post_reused" in fitted and c.need("place_new_level", "place_reused_slot"):
        (gf, bf), (gu, bu) = fitted["post_fresh"], fitted["post_reused"]
        c.eq("5", "m-dagger against G1: fresh, used", (rnd(gf / (g("place_new_level") - bf), 2), rnd(gu / (g("place_reused_slot") - bu), 2)), (Decimal("1.47"), Decimal("1.14")))
        c.eq("5", "m-dagger against s0, s1", (rnd(gf / (S0 - bf), 2), rnd(gu / (S1 - bu), 1)), (Decimal("3.71"), Decimal("10.5")))
    if c.need("mv_batch4_modify_1", "mv_batch4_cancel_1"):
        c.eq("5", "one order of four: modify, cancel", (g("mv_batch4_modify_1"), g("mv_batch4_cancel_1")), (37_041, 38_886))
    if c.need("batch_requote_two_sided_8_7702", "batch_requote_two_sided_24_7702", "batch_requote_two_sided_48_7702"):
        a7, b7 = fit([2, 6], [g("batch_requote_two_sided_8_7702"), g("batch_requote_two_sided_24_7702")])
        pred = a7 + 12 * b7
        c.eq("5", "EIP-7702 line: fixed, a slot, an order", (rnd(a7), rnd(b7, 1), rnd(b7 / 4)), (Decimal(30_956), Decimal("21986.5"), Decimal(5_497)))
        c.eq("5", "EIP-7702 out of sample, 12 slots", (g("batch_requote_two_sided_48_7702"), rnd(pred), rnd(g("batch_requote_two_sided_48_7702") - pred)), (294_824, Decimal(294_794), Decimal(30)))
    else:
        c.skip("5", "EIP-7702 rows (run GasBench7702 with EIP7702=true)")
    lad = {k: [f"mv_ladder{n}_{k}" for n in (10, 20, 40)] for k in ("place_reused", "up1")}
    if all(c.need(*v) for v in lad.values()):
        a_r, b_r = fit([10, 20, 40], [g(l) for l in lad["place_reused"]])
        a_u, b_u = fit([10, 20, 40], [g(l) for l in lad["up1"]])
        c.eq("5", "ladder: post reused, move up (fixed, an order)", (rnd(a_r), rnd(b_r), rnd(a_u), rnd(b_u)), (Decimal(35_578), Decimal(7_638), Decimal(29_860), Decimal(7_353)))
        if c.need("mv_batch4_post_reused"):
            c.eq("5", "used slots a call each beat by a ladder from n", rnd(a_r / (g("mv_batch4_post_reused") / 4 - b_r)), Decimal(10))

    # ---- 6 take cost lines
    pn = [1, 3, 5, 10, 20, 40, 80, 100]
    if c.need(*[f"take_internal_buy_N{n}" for n in pn]):
        py = [g(f"take_internal_buy_N{n}") for n in pn]
        ap, bp = fit(pn, py)
        dev = max((abs(y - (ap + bp * n)), n) for n, y in zip(pn, py))
        c.eq("Table 5", "single orders: a_p, b_p", (rnd(ap), rnd(bp, 1)), (Decimal(39_869), Decimal("6022.5")))
        c.eq("Table 5", "single orders: largest deviation", (rnd(dev[0]), dev[1]), (Decimal(115), 3))
        on = [1, 2, 3, 4]; oy = [g(f"take_batches_N{n}_one_batch") for n in on]
        a1, b1 = fit(on, oy); d1 = max((abs(y - (a1 + b1 * n)), n) for n, y in zip(on, oy))
        c.eq("Table 5", "one slot: line, largest deviation", (rnd(a1), rnd(b1), rnd(d1[0]), d1[1]), (Decimal(46_229), Decimal(978), Decimal(61), 2))
        pts = [(n, 1, g(f"take_batches_N{n}_one_batch")) for n in on] + \
              [(N, B, g(f"take_batches_N{N}_from_{B}")) for N, B in [(5, 5), (8, 2), (20, 5), (24, 6), (40, 10), (96, 24)]]
        a_s, b_s, cc = lstsq3([[1, N, B - 1] for N, B, _ in pts], [y for *_, y in pts])
        devs = sorted(((abs(y - (a_s + b_s * N + cc * (B - 1))), N, B) for N, B, y in pts), reverse=True)
        c.eq("Table 5", "slots: a_s, b_s, c", (rnd(a_s), rnd(b_s), rnd(cc)), (Decimal(46_545), Decimal(873), Decimal(6_753)))
        c.eq("Table 5", "slots: two largest deviations", [(int(rnd(d)), N, B) for d, N, B in devs[:2]], [(260, 1, 1), (174, 8, 2)])
        c.eq("6", "b_p / s1, (b_s + c/4) / s1", (rnd(bp / S1, 2), rnd((b_s + cc / 4) / S1, 2)), (Decimal("1.20"), Decimal("0.51")))
        c.eq("6", "c / (b_p - b_s)", rnd(cc / (bp - b_s), 2), Decimal("1.31"))
        c.eq("6", "cap from the lines: single, slots", (int((CAP - ap) // bp), int(rnd((CAP - a_s) / (b_s + cc / 4)))), (2_779, 6_531))
        tp60, ts60 = ap + bp * 60, a_s + b_s * 60 + cc * 14
        c.eq("6", "60 on 20 levels from the lines: single, ratio", (rnd(tp60), rnd(Decimal(tp60) / 121_000, 2)), (Decimal(401_220), Decimal("3.32")))
        c.eq("6", "60 on 20 levels from the lines: slots, ratio", (rnd(ts60), rnd(Decimal(ts60) / 121_000, 2)), (Decimal(193_484), Decimal("1.60")))
    c.eq("6", "bytes: 2,779 entries, 6,531 orders in slots", (2_779 * 8, int(rnd(Decimal(6_531) / 4 * 39, -2))), (22_232, 63_700))
    c.eq("6", "room in 128 KiB: entries, orders in slots", (int(rnd(Decimal(131_072) / 8, -3)), int(rnd(Decimal(131_072) / Decimal("9.75"), -2))), (16_000, 13_400))
    c.eq("6", "EIP-7623 floor of a full slot", (39 * 4, 39 * 4 * 10), (156, 1_560))
    if c.need("take_empty_list", "take_batches_pulled_4", "take_batches_pulled_4_list_bytes", "take_batches_pulled_4_list_calldata"):
        c.eq("6", "empty list, pulled slot, difference", (g("take_empty_list"), g("take_batches_pulled_4"), g("take_batches_pulled_4") - g("take_empty_list")), (23_485, 29_466, 5_981))
        c.eq("6", "pulled slot list: bytes, calldata gas", (g("take_batches_pulled_4_list_bytes"), g("take_batches_pulled_4_list_calldata")), (42, 432))
    c.eq("2.1", "2^24", CAP, 16_777_216)

    if sizes_path:
        sizes = {}
        for line in open(sizes_path, encoding="utf-8", errors="replace"):
            m = re.match(r"^\|\s*(\w+)\s*\|\s*([\d,]+)\s*\|", line)
            if m:
                sizes[m.group(1)] = int(m.group(2).replace(",", ""))
        c.eq("4.1", "OloBook, OloBookExt bytes", (sizes.get("OloBook"), sizes.get("OloBookExt")), (24_140, 23_231))

    return 0 if c.report() else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
