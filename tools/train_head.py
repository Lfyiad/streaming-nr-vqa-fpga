"""Reconstruct the deployed eight-feature head from recorded board features.

Inputs
------
results/board_ab426_final.csv   board-captured features of the 426 A/B clips
data/livevqc/meta_all.csv       subjective MOS of those clips

The fit is a ridge regression on standardised features with an unpenalised
intercept; the standardisation is folded into the weights, which are then
rounded to signed 16-bit at K = 18.  The output has the format of
rtl/vqa_head_params.vh (eleven slots, 32-bit bias).
"""
import csv
import json
import math
import os

import numpy as np
from sklearn.linear_model import Ridge
from sklearn.preprocessing import StandardScaler

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FEAT = os.path.join(ROOT, "results/board_ab426_final.csv")
META = os.path.join(ROOT, "data/livevqc/meta_all.csv")
OUT = os.path.join(ROOT, "results/head_rebuilt.json")

ALPHA = 1.0
N_FEATURES = 8
SLOTS = 11          # the head has eleven 16-bit weight slots; three are unused


def load():
    mos = {r["name"]: float(r["mos"]) for r in csv.DictReader(open(META))}
    rows = [r for r in csv.DictReader(open(FEAT)) if r["q0"] and r["name"] in mos]
    X = np.array([[float(r["q%d" % i]) for i in range(N_FEATURES)] for r in rows])
    y = np.array([mos[r["name"]] for r in rows])
    return X, y, [r["name"] for r in rows]


def train(X, y):
    scaler = StandardScaler().fit(X)
    model = Ridge(alpha=ALPHA).fit(scaler.transform(X), y)
    # fold the standardisation into the affine map so the hardware sees raw ints
    w = model.coef_ / scaler.scale_
    b = model.intercept_ - float(np.dot(model.coef_, scaler.mean_ / scaler.scale_))
    return w, b


def quantise(w, b):
    kmax = min(28, int(math.floor(math.log2(32767.0 / max(float(np.max(np.abs(w))), 1e-9)))))
    K = kmax
    while K > 0 and abs(b) * (1 << K) >= 2 ** 30:
        K -= 1
    wq = np.round(w * (1 << K)).astype(np.int64)
    bq = int(round(b * (1 << K)))
    return wq, bq, K


def main():
    X, y, names = load()
    w, b = train(X, y)
    wq, bq, K = quantise(w, b)
    packed = [int(v) for v in wq] + [0] * (SLOTS - N_FEATURES)

    # integer replay, exactly what rtl/vqa_head.v does
    acc = packed[:N_FEATURES] @ X.astype(np.int64).T + bq
    score = np.clip(acc >> K, 0, 100)

    print("clips used        : %d" % len(names))
    print("alpha             : %g" % ALPHA)
    print("K                 : %d" % K)
    print("B                 : %d (0x%08X)" % (bq, bq & 0xFFFFFFFF))
    for i, v in enumerate(packed[:N_FEATURES]):
        print("  W%d = %7d  (0x%04X)" % (i, v, v & 0xFFFF))
    print("score range       : %d - %d" % (score.min(), score.max()))

    ref = json.load(open(os.path.join(ROOT, "results/head_final.json")))
    same_W = [int(v) for v in ref["W"]] == packed
    same_B = int(ref["B"]) == bq
    same_K = int(ref["K"]) == K
    print("\nreproduces deployed head:  W %s   B %s   K %s"
          % ("MATCH" if same_W else "DIFF", "MATCH" if same_B else "DIFF",
             "MATCH" if same_K else "DIFF"))

    json.dump({"nf": N_FEATURES, "slots": SLOTS, "K": K, "B": bq,
               "W": packed, "alpha": ALPHA, "n_clips": len(names)},
              open(OUT, "w"), indent=1)
    print("written           : %s" % OUT)
    return same_W and same_B and same_K


if __name__ == "__main__":
    raise SystemExit(0 if main() else 1)