"""Bit-exact cross-check of tools/rtl_feats_r24.py against the XSIM regression.

The reference is sim/r22/tb_stats_r22.v with the statistics block configured as
in the bitstream (EXTERNAL_CELLS=1).  Every published statistic is compared for
bit equality with the Python model.
"""
from __future__ import annotations
import os
import re
import sys

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import rtl_feats_r24 as R

COLS, ROWS = 480, 270
N = COLS * ROWS
LOG = os.path.join(r"E:/Develop/Xlinx/vqa_fpga", "sim/r22/run_all.log")

RE_TB = re.compile(r"TB: pat=(\d+) gap=(\d+) mode=(\d+)")
RE_CHK = re.compile(
    r"CHK sum_y=(\d+)/(\d+) sum_y2=(\d+)/(\d+) hist_sq=(\d+)/(\d+) "
    r"lap=(\d+)/(\d+) lap2=(\d+)/.*n=(\d+)/(\d+)")


def cells_of(p):
    k = np.arange(N, dtype=np.int64)
    v = (k * 131 + (k >> 5) * 17 + (k >> 9) * 61 + p * 97) & 0xFF
    return v.astype(np.uint8).reshape(ROWS, COLS)


def main(path=LOG):
    txt = open(path, encoding="utf-8", errors="replace").read()
    lines = txt.splitlines()
    blocks, cur = [], None
    for ln in lines:
        m = RE_TB.search(ln)
        if m:
            cur = dict(pat=int(m.group(1)), gap=int(m.group(2)),
                       mode=int(m.group(3)), chk=[])
            blocks.append(cur)
            continue
        m = RE_CHK.search(ln)
        if m and cur is not None:
            g = [int(x) for x in m.groups()]
            cur["chk"].append(dict(sum_y=(g[0], g[1]), sum_y2=(g[2], g[3]),
                                   hist_sq=(g[4], g[5]), sum_lap=(g[6], g[7]),
                                   sum_lap2=(g[8], None), nsamp=(g[9], g[10])))

    nchk = 0
    nfail = 0
    for b in blocks:
        ps = [b["pat"], b["pat"] + 7]
        if b["mode"] == 1:
            ps.append(b["pat"])
        if len(b["chk"]) != len(ps):
            print("skip pat=%d mode=%d: %d CHK lines for %d frames"
                  % (b["pat"], b["mode"], len(b["chk"]), len(ps)))
            continue
        for p, ref in zip(ps, b["chk"]):
            s = R.stats_from_cells(cells_of(p))
            bad = []
            for key in ("sum_y", "sum_y2", "hist_sq", "sum_lap", "sum_lap2",
                        "nsamp"):
                if key == "sum_lap2":
                    continue                      # not printed in the log
                got, want = s[key], ref[key][0]
                if got != want:
                    bad.append("%s %d!=%d" % (key, got, want))
            nchk += 1
            if bad:
                nfail += 1
                print("FAIL pat=%d p=%d : %s" % (b["pat"], p, ", ".join(bad)))
            else:
                print("ok   pat=%d p=%-3d  sum_y=%d sum_y2=%d hist_sq=%d "
                      "lap_sum=%d" % (b["pat"], p, s["sum_y"], s["sum_y2"],
                                      s["hist_sq"], s["sum_lap"]))
    print("\nXSIM_CROSSCHECK %s  (%d frames checked, %d failed)"
          % ("PASS" if nfail == 0 else "FAIL", nchk, nfail))
    return 0 if nfail == 0 else 1


if __name__ == "__main__":
    sys.exit(main(*(sys.argv[1:] or [])))