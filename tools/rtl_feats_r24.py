"""Bit-exact integer model of the deployed eight-feature path (r24, true 4x4).

The model follows rtl/vqa_hdmi_loop_top.v and its vqa_stats instance with
EXTERNAL_CELLS=1, fed by vqa_cell4x4: four-line block averaging with the row
accumulator reset at the end of every line.  The legacy in-line cell generator
of rtl/vqa_stats.v is not part of the 1080p deployment and is not modelled.
"""
from __future__ import annotations

import numpy as np

ACTIVE_W, ACTIVE_H = 1920, 1080        # MODE720 = 0 in the deployed bitstream
COLS, ROWS = ACTIVE_W // 4, ACTIVE_H // 4      # 480 x 270
N_CELLS = COLS * ROWS                          # 129600

_RECIP = None


# --------------------------------------------------------------------------
# reciprocal table
# --------------------------------------------------------------------------
def recip_table(path="recip.mem"):
    """recip[n] = floor(2^24/(n+1)), exactly as gen_recip produced it."""
    global _RECIP
    if _RECIP is None:
        _RECIP = np.array([int(x, 16) for x in open(path).read().split()],
                          dtype=np.int64)
    return _RECIP


# --------------------------------------------------------------------------
# pixel -> cell
# --------------------------------------------------------------------------
def y8_from_rgb(rgb):
    """77/150/29 integer luma, >>8 -- identical to vqa_hdmi_loop_top.v:201."""
    r = rgb[..., 0].astype(np.int32)
    g = rgb[..., 1].astype(np.int32)
    b = rgb[..., 2].astype(np.int32)
    return ((77 * r + 150 * g + 29 * b) >> 8).astype(np.uint8)


def y8_from_bgr(bgr):
    b = bgr[..., 0].astype(np.int32)
    g = bgr[..., 1].astype(np.int32)
    r = bgr[..., 2].astype(np.int32)
    return ((77 * r + 150 * g + 29 * b) >> 8).astype(np.uint8)


def cells_4x4(y8):
    """True 4x4 block average, floor(sum/16) -- vqa_cell4x4."""
    assert y8.shape == (ACTIVE_H, ACTIVE_W), y8.shape
    s = y8.reshape(ROWS, 4, COLS, 4).astype(np.int32).sum(axis=(1, 3))
    return (s >> 4).astype(np.uint8)


def cells_legacy_strip(y8):
    """The OLD generator inside vqa_stats.v (16 px of one line).  Kept only so
    the report can quantify what the r22 fix changed."""
    s = y8.astype(np.int32).ravel()
    return (s.reshape(-1, 16).sum(axis=1) >> 4).astype(np.uint8).reshape(ROWS, COLS)


def cells_round4x4(y8):
    """Counterfactual: 4x4 tiles but rounded instead of floored.  Not the RTL;
    used to show that the divide-by-16 truncation direction is not the source
    of the residual."""
    s = y8.reshape(ROWS, 4, COLS, 4).astype(np.int32).sum(axis=(1, 3))
    return np.minimum((s + 8) >> 4, 255).astype(np.uint8)


# --------------------------------------------------------------------------
# per-frame statistics
# --------------------------------------------------------------------------
def stats_from_cells(c):
    """vqa_stats accumulators for one frame of cells.

    sum_y, sum_y2  : acc_y / acc_y2
    sum_lap        : acc_l over centres x=1..COLS-2, y=1..ROWS-2
    sum_lap2       : acc_l2  (not used by the clip, kept for the xsim check)
    hist_sq        : acc_h2 = sum_k (2*hist_old+1) = sum(bin_count^2)
    """
    c = np.asarray(c, dtype=np.int32)
    sum_y = int(c.sum())
    sum_y2 = int((c.astype(np.int64) ** 2).sum())

    ctr = c[1:-1, 1:-1]
    hs = c[1:-1, :-2] + c[1:-1, 2:] - 2 * ctr
    vsm = c[:-2, 1:-1] + c[2:, 1:-1] - 2 * ctr
    lap = np.abs(hs) + np.abs(vsm)
    sum_lap = int(lap.sum())
    sum_lap2 = int((lap.astype(np.int64) ** 2).sum())

    hist = np.bincount(c.ravel() >> 2, minlength=64).astype(np.int64)
    hist_sq = int((hist * hist).sum())

    return dict(sum_y=sum_y, sum_y2=sum_y2, sum_lap=sum_lap,
                sum_lap2=sum_lap2, hist_sq=hist_sq, nsamp=int(c.size))


def frame_stats(y8, cellfn=cells_4x4):
    c = cellfn(y8)
    s = stats_from_cells(c)
    sum_y = s["sum_y"]
    sum_y2 = s["sum_y2"]
    sum_lap = s["sum_lap"]
    hist_sq = s["hist_sq"]

    # ---- top level, MODE720 = 0 -----------------------------------------
    f_mean = (sum_y * 2072) >> 20
    f_mean = 65535 if f_mean > 65535 else f_mean

    r_sy2 = sum_y2 >> 1
    r_mean_l = (sum_y >> 9) & 0xFFFF        # f_mean_x, a 16-bit register
    r_m2 = r_mean_l * r_mean_l
    f_var = 0 if r_sy2 <= r_m2 else min((r_sy2 - r_m2) >> 16, 65535)

    f_lap = (sum_lap * 2072) >> 24
    f_lap = 65535 if f_lap > 65535 else f_lap

    f_hsq = (hist_sq >> 20) & 0xFFFF

    return dict(sum_y=sum_y, sum_y2=sum_y2, sum_lap=sum_lap, hist_sq=hist_sq,
                f_mean=int(f_mean), f_mean_x=int(r_mean_l), f_var=int(f_var),
                f_lap=int(f_lap), f_hsq=int(f_hsq))


FRAME_KEYS = ("f_mean_x", "f_var", "f_lap", "f_hsq")


def frame_feats(rgb, cellfn=cells_4x4):
    st = frame_stats(y8_from_rgb(rgb), cellfn)
    return {k: st[k] for k in FRAME_KEYS}


def is_red_frame(rgb):
    """vqa_hdmi_loop_top.v:473/478 -- >72% of the active pixels red."""
    r = rgb[..., 0].astype(np.int16)
    g = rgb[..., 1].astype(np.int16)
    b = rgb[..., 2].astype(np.int16)
    red = ((r > 240) & (g < 24) & (b < 24)).sum()
    return bool(red * 100 > ACTIVE_W * ACTIVE_H * 72)


def skip_of(f):
    return (f["f_mean_x"] > 56320)


# --------------------------------------------------------------------------
# clip aggregation
# --------------------------------------------------------------------------
def clip_publish(feats, n=None, do_arm=True, recip_path="recip.mem"):
    """vqa_clip with the real tick sequence replaced by the list of frames.

    `feats` are the per-frame dicts in the order the video frames were
    presented.  The first tick of a clip only arms it (active<=1, n<=0); the
    next accepted frame is candidate 1; later frames accumulate unless skip.

    `n` may be overridden with the board-reported count so that the
    (n+1) reciprocal bias is identical on both sides of the comparison.
    """
    rc = recip_table(recip_path)
    n_acc = 0
    s = {k: 0 for k in FRAME_KEYS}
    mx = {k: 0 for k in FRAME_KEYS}
    skipped = 0
    for i, f in enumerate(feats):
        if do_arm and i == 0:
            continue                       # arming tick, nothing accumulated
        if n_acc == 0:
            if (not skip_of(f)) and f["f_var"] > 50 and f["f_mean_x"] < 56320:
                n_acc = 1
                for k in FRAME_KEYS:
                    s[k] = f[k]
                    mx[k] = f[k]
            else:
                skipped += 1
            continue
        if skip_of(f):
            skipped += 1
            continue
        n_acc += 1
        for k in FRAME_KEYS:
            s[k] += f[k]
            if f[k] > mx[k]:
                mx[k] = f[k]

    nn = n_acc if n is None else int(n)
    out = dict(n=n_acc, n_used=nn, skipped=skipped)
    if n_acc < 20:
        out.update({f"q{i}": 0 for i in range(8)})
        out["published"] = False
        return out
    r = int(rc[min(nn, 2047)])
    # the board's sums cover its own n frames; rescale the model sums to it
    scale = nn / n_acc
    for k, qm, qx in (("f_mean_x", "q0", "q1"), ("f_var", "q2", "q3"),
                      ("f_lap", "q4", "q5"), ("f_hsq", "q6", "q7")):
        sm = int(round(s[k] * scale))
        out[qm] = (sm * r >> 24) & 0xFFFF
        out[qx] = mx[k]
    out["published"] = True
    return out


# --------------------------------------------------------------------------
# head (rtl/vqa_head.v + rtl/vqa_head_params.vh)
# --------------------------------------------------------------------------
HEAD_W = np.array([0x0112, 0xff47, 0x03d0, 0xfd79, 0x676b, 0xb6b8, 0xffeb,
                   0xfe47, 0x0000, 0x0000, 0x0000], dtype=np.int64)
HEAD_W = np.where(HEAD_W >= 0x8000, HEAD_W - 0x10000, HEAD_W)
HEAD_B = 0x00cc1bc1
HEAD_K = 18


def head_score(q, w=None, b=HEAD_B, k=HEAD_K):
    """Exact integer replay: clamp((B + sum Wi*qi) >> K, 0, 100)."""
    w = HEAD_W if w is None else w
    acc = int(b) + int(sum(int(wi) * int(qi) for wi, qi in zip(w, q)))
    s = acc >> k
    return 0 if s <= 0 else (100 if s >= 100 else s)


def head_total(q, w=None, b=HEAD_B):
    w = HEAD_W if w is None else w
    return int(b) + int(sum(int(wi) * int(qi) for wi, qi in zip(w, q)))