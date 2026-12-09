"""Per-feature verification of the board path from pixels to the eight features.

The frame sequence is rebuilt as in tools/board_sweep_det.py: every second
source frame is resized to the display window, and the integer features are
compared with the values recorded by the board.  The display geometry is
evaluated for both candidates (full 1920x1080 surface and 1280x720 window).
"""
from __future__ import annotations

import argparse
import csv
import os
import sys
import time

import numpy as np
import cv2

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import rtl_feats_r24 as R

ROOT = r"E:/Develop/Xlinx/vqa_fpga"
VID = os.path.join(ROOT, "data/livevqc/videos")
BOARD = os.path.join(ROOT, "results/board_cr159_final.csv")
OUTDIR = os.path.join(ROOT, "results")
NF = 38                      # board_sweep_det.py:69  (`while len(frames) < 38`)
DW_FULL, DH_FULL = 1920, 1080
DW_WIN, DH_WIN = 1280, 720

QKEYS = [f"q{i}" for i in range(8)]
FEAT_LABEL = {0: ("q0", "mean of mean-luma (sum_y>>9)"),
              1: ("q1", "max of mean-luma"),
              2: ("q2", "mean of variance"),
              3: ("q3", "max of variance"),
              4: ("q4", "mean of Laplacian magnitude"),
              5: ("q5", "max of Laplacian magnitude"),
              6: ("q6", "mean of histogram concentration"),
              7: ("q7", "max of histogram concentration")}


# ---------------------------------------------------------------- board csv
def load_board(path=BOARD):
    rows = {}
    order = []
    with open(path) as f:
        for r in csv.DictReader(f):
            rows[r["name"]] = r
            order.append(r["name"])
    return rows, order


# ---------------------------------------------------------------- frames
def frames_of(name, w, h, nf=NF):
    """board_sweep_det.py:66-76 verbatim."""
    c = cv2.VideoCapture(os.path.join(VID, name))
    out, k = [], 0
    while len(out) < nf:
        ok, fr = c.read()
        if not ok:
            break
        if k % 2 == 0:
            out.append(cv2.resize(fr, (w, h)))
        k += 1
    c.release()
    return out


def composite_window(fr720, bg=(0, 0, 0)):
    """A 1280x720 window at the top-left of a 1920x1080 desktop."""
    out = np.empty((DH_FULL, DW_FULL, 3), np.uint8)
    out[:] = bg
    out[:DH_WIN, :DW_WIN] = fr720
    return out


def y8_of(bgr):
    return R.y8_from_bgr(bgr)


# ---------------------------------------------------------------- features
def frame_feature_dict(bgr, cellfn=R.cells_4x4):
    st = R.frame_stats(y8_of(bgr), cellfn)
    return {k: st[k] for k in R.FRAME_KEYS}


def clip_features(name, geom, cellfn, n_board, nf=NF, arm=False):
    """Returns (feats, published dict) for one clip under one geometry/model.

    `arm=True` replicates the vqa_clip arming tick by discarding the first
    presented frame.  In the real capture the arming tick is consumed by the
    red marker: the player holds red for 1 s, the marker fires after 5 red
    frames, so ~55 red frames follow before the first video frame.  Measured
    both ways (see `--arm`), keeping every frame is clearly the better match
    (median |rel err| 0.03 % vs 0.12 % on q0), so that is the default.
    """
    if geom == "full":
        frs = frames_of(name, DW_FULL, DH_FULL, nf)
    elif geom == "window":
        frs = [composite_window(f) for f in frames_of(name, DW_WIN, DH_WIN, nf)]
    else:
        raise SystemExit("bad geom " + geom)
    feats = [frame_feature_dict(f, cellfn) for f in frs]
    pub = R.clip_publish(feats, n=n_board, do_arm=arm)
    return feats, pub


# ---------------------------------------------------------------- stats
def rel(a, b):
    return 100.0 * (a - b) / b if b else float("nan")


def summarise(pairs):
    """pairs: list of (board_q, model_q) per clip, each a list of 8 ints."""
    out = []
    for i in range(8):
        b = np.array([p[0][i] for p in pairs], float)
        m = np.array([p[1][i] for p in pairs], float)
        d = m - b
        r = np.where(b > 0, 100.0 * d / np.maximum(b, 1), np.nan)
        out.append(dict(feature=QKEYS[i],
                        label=FEAT_LABEL[i][1],
                        max_abs=float(np.max(np.abs(d))),
                        rmse=float(np.sqrt(np.mean(d ** 2))),
                        mse=float(np.mean(d ** 2)),
                        med_rel=float(np.nanmedian(r)),
                        med_abs_rel=float(np.nanmedian(np.abs(r))),
                        p90_abs_rel=float(np.nanpercentile(np.abs(r), 90)),
                        max_abs_rel=float(np.nanmax(np.abs(r)))))
    return out


# ---------------------------------------------------------------- selection
def pick_clips(rows, order, k):
    """2x2 quadrant on (brightness, detail), evenly spread inside each."""
    cand = [n for n in order if n in rows]
    q0 = {n: int(rows[n]["q0"]) for n in cand}
    q6 = {n: int(rows[n]["q6"]) for n in cand}
    m0 = float(np.median([q0[n] for n in cand]))
    m6 = float(np.median([q6[n] for n in cand]))
    groups = {}

    def take(pred):
        sub = [n for n in cand if pred(n)]
        sub.sort(key=lambda n: q0[n])
        if len(sub) <= k:
            return sub
        idx = np.linspace(0, len(sub) - 1, k).round().astype(int)
        return [sub[i] for i in idx]

    groups["bright/detailed"] = take(lambda n: q0[n] >= m0 and q6[n] >= m6)
    groups["bright/flat"] = take(lambda n: q0[n] >= m0 and q6[n] < m6)
    groups["dark/detailed"] = take(lambda n: q0[n] < m0 and q6[n] >= m6)
    groups["dark/flat"] = take(lambda n: q0[n] < m0 and q6[n] < m6)
    sel = []
    for g, names in groups.items():
        for n in names:
            sel.append((g, n))
    return sel, m0, m6


# ---------------------------------------------------------------- main
def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--clips", type=int, default=20)
    ap.add_argument("--per-group", type=int, default=5)
    ap.add_argument("--names", default="")
    ap.add_argument("--all", action="store_true",
                    help="use every clip in the board csv that published (n>=20)")
    ap.add_argument("--geom", default="full", choices=["full", "window"])
    ap.add_argument("--tag", default="20")
    ap.add_argument("--ablations", action="store_true", default=True)
    ap.add_argument("--no-ablations", dest="ablations", action="store_false")
    ap.add_argument("--arm", type=int, default=0,
                    help="1 = discard the first presented frame (arming tick)")
    ap.add_argument("--sens", action="store_true", default=True)
    ap.add_argument("--no-sens", dest="sens", action="store_false")
    args = ap.parse_args()

    rows, order = load_board()
    if args.names:
        sel = [("manual", n.strip()) for n in open(args.names) if n.strip()]
    elif args.all:
        sel = [("all", n) for n in order if rows[n].get("n", "") != ""
               and int(rows[n]["n"]) >= 20]
        print("all clips:", len(sel), flush=True)
    else:
        sel, m0, m6 = pick_clips(rows, order, args.per_group)
        print("selection: median q0=%.0f  median q6=%.0f" % (m0, m6), flush=True)
    sel = sel[: args.clips] if args.clips > 0 else sel
    print("clips:", len(sel), flush=True)

    qkeys = ["name", "group", "n_board", "n_frames", "n_model", "skipped",
             "score_board", "score_model", "dscore"]
    for p in ("board", "model"):
        qkeys += [f"{p}_q{i}" for i in range(8)]
    qkeys += [f"rel{i}" for i in range(8)]
    qkeys += [f"abs{i}" for i in range(8)]

    out_csv = os.path.join(OUTDIR, f"e2e_verify_{args.tag}.csv")
    perframe_csv = os.path.join(OUTDIR, f"e2e_perframe_{args.tag}.csv")
    pf = open(perframe_csv, "w", newline="")
    pfw = csv.writer(pf)
    pfw.writerow(["name", "frame_idx", "src_frame", "f_mean_x", "f_var",
                  "f_lap", "f_hsq"])

    recs = []
    t0 = time.time()
    with open(out_csv, "w", newline="") as f:
        w = csv.writer(f)
        w.writerow(qkeys)
        for gi, (grp, nm) in enumerate(sel):
            b = rows[nm]
            nb = int(b["n"])
            qb = [int(b[f"q{i}"]) for i in range(8)]
            feats, pub = clip_features(nm, args.geom, R.cells_4x4, nb,
                                       arm=bool(args.arm))
            qm = [pub[f"q{i}"] for i in range(8)]
            for k, ft in enumerate(feats):
                pfw.writerow([nm, k, 2 * k, ft["f_mean_x"], ft["f_var"],
                              ft["f_lap"], ft["f_hsq"]])
            pf.flush()
            sb, sm = R.head_score(qb), R.head_score(qm)
            row = [nm, grp, nb, len(feats), pub["n"], pub["skipped"], sb, sm, sm - sb]
            row += qb + qm
            row += [round(rel(qm[i], qb[i]), 3) for i in range(8)]
            row += [qm[i] - qb[i] for i in range(8)]
            w.writerow(row)
            f.flush()
            recs.append(dict(name=nm, group=grp, n=nb, qb=qb, qm=qm,
                             sb=sb, sm=sm))
            print("  %-11s %-16s n=%3d  d=%s  score %d/%d  (%.1fs)"
                  % (nm, grp, nb,
                     " ".join("%+6d" % (qm[i] - qb[i]) for i in range(8)),
                     sb, sm, time.time() - t0), flush=True)
    pf.close()

    # ---------------- summary -------------------------------------------
    pairs = [(r["qb"], r["qm"]) for r in recs]
    summ = summarise(pairs)

    print("\n=== per-feature error over %d clips (geom=%s) ===" % (len(recs), args.geom))
    print("%-4s %-38s %9s %10s %9s %9s %9s"
          % ("q", "meaning", "max|err|", "RMSE", "med rel%", "med|rel|%", "p90|rel|%"))
    for s in summ:
        print("%-4s %-38s %9.1f %10.2f %+9.2f %9.2f %9.2f"
              % (s["feature"], s["label"], s["max_abs"], s["rmse"],
                 s["med_rel"], s["med_abs_rel"], s["p90_abs_rel"]))
    print("  (absolute error in the board's own feature units; 1 unit of q0/q1 "
          "= 1/253 luma LSB)")

    d = np.array([r["sm"] - r["sb"] for r in recs])
    print("\n=== score difference (board head vs replayed head) ===")
    print("  mean %+0.2f  std %.2f  min %d  max %d  max|d| %d  |d|<=1: %d/%d  |d|<=2: %d/%d"
          % (d.mean(), d.std(), d.min(), d.max(), np.abs(d).max(),
             int((np.abs(d) <= 1).sum()), len(d),
             int((np.abs(d) <= 2).sum()), len(d)))
    print("  diffs:", d.tolist())

    # per group
    print("\n=== signed relative error by content group (median over clips) ===")
    for g in ("bright/detailed", "bright/flat", "dark/detailed", "dark/flat", "manual"):
        sub = [r for r in recs if r["group"] == g]
        if not sub:
            continue
        line = []
        for i in range(8):
            v = [rel(r["qm"][i], r["qb"][i]) for r in sub]
            line.append("%+6.1f" % float(np.median(v)))
        print("  %-16s n=%2d  %s" % (g, len(sub), " ".join(line)))

    # ---------------- ablations -----------------------------------------
    if args.ablations:
        sub = [r["name"] for r in recs[:: max(1, len(recs) // 6)][:6]]
        print("\n=== ablations (%d clips) ===" % len(sub))
        print("%-26s %s" % ("variant", " ".join("%7s" % k for k in QKEYS)))
        variants = [
            ("4x4 + full1920 (model)", "full", R.cells_4x4),
            ("legacy strip16 cells", "full", R.cells_legacy_strip),
            ("1280x720 window in 1080p", "window", R.cells_4x4),
            ("round instead of floor", "full", R.cells_round4x4),
        ]
        for label, geom, cellfn in variants:
            acc = [[] for _ in range(8)]
            for nm in sub:
                nb = int(rows[nm]["n"])
                qb = [int(rows[nm][f"q{i}"]) for i in range(8)]
                _, pub = clip_features(nm, geom, cellfn, nb, arm=bool(args.arm))
                for i in range(8):
                    acc[i].append(rel(pub[f"q{i}"], qb[i]))
            print("%-26s %s" % (label, " ".join("%+7.1f" % float(np.median(v))
                                                for v in acc)))
        # cell rounding instead of floor: one clip is enough to size the effect
        print("\n  (signed median relative error in %% vs board, positive = model high)")

    # ---------------- LSB sensitivity on the two extreme clips ----------
    if args.sens and recs:
        print("\n=== +-1 luma LSB sensitivity (why near-black clips dominate the"
              " relative error) ===")
        print("  changes are %% of each feature when the pixel luma is shifted by"
              " one codeword, same frames")
        ex = sorted(recs, key=lambda r: int(rows[r["name"]]["q0"]))
        for r in (ex[0], ex[-1]):
            nm = r["name"]
            frs = frames_of(nm, DW_FULL, DH_FULL)
            y8s = [y8_of(f) for f in frs]
            base = R.clip_publish([{k: R.frame_stats(y)[k] for k in R.FRAME_KEYS}
                                   for y in y8s])
            y0 = y8s[0]
            line = []
            for d in (+1, -1):
                fs = []
                for y in y8s:
                    yy = np.clip(y.astype(np.int16) + d, 0, 255).astype(np.uint8)
                    fs.append({k: R.frame_stats(yy)[k] for k in R.FRAME_KEYS})
                a = R.clip_publish(fs)
                line.append("%+5s LSB: " % ("%+d" % d) + " ".join(
                    "%+7.1f" % rel(a[f"q{i}"], base[f"q{i}"]) for i in range(8)))
            print("  %-11s q0=%5d  frac(y8==0)=%.3f" %
                  (nm, r["qb"][0], float((y0 == 0).mean())))
            for l in line:
                print("      " + l)

    print("\nwrote", out_csv)
    print("wrote", perframe_csv)


if __name__ == "__main__":
    main()