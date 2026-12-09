"""Board capture of one clip per run, with an optional display-side gain.

VQA_GAIN (integer, q8) scales the video frame before display.  The red clip
boundary marker keeps full-scale values, because the board clip reset keys on
the red frame (r > 240, g < 24, b < 24).  With VQA_GAIN unset the capture is
byte-identical to the historical behaviour.
"""
from __future__ import annotations
import csv, json, os, subprocess, sys, time, functools
import numpy as np
import pygame, ctypes

ROOT = r"E:/Develop/Xlinx/vqa_fpga"
PS = r"E:/Develop/Xlinx/tdc_project/tools/read_serial.ps1"
LIST = os.environ.get("VQA_LIST", os.path.join(ROOT, "results/hw_test_list.txt"))
OUT = os.environ.get("VQA_OUT", os.path.join(ROOT, "results/board_sweep_mscn.csv"))
CAP_PREFIX = os.environ.get("VQA_CAP_PREFIX", "sweep")
MODEL = json.load(open(os.path.join(ROOT, "results/e2e_model.json")))
W, B, K = MODEL["wq"], MODEL["bq"], MODEL["K"]

# ---------------------------------------------------------------- gain setup
GAIN_ENV = os.environ.get("VQA_GAIN", "")
if GAIN_ENV == "":
    GAIN_Q8 = 256
    GAIN_REQ = 1.0
else:
    GAIN_REQ = float(GAIN_ENV)
    if not 0.5 <= GAIN_REQ <= 1.5:
        sys.exit("VQA_GAIN out of range: %r" % GAIN_ENV)
    GAIN_Q8 = int(round(GAIN_REQ * 256))
GAIN_EFF = GAIN_Q8 / 256.0
GAIN_ON = GAIN_Q8 != 256


def apply_gain(bgr):
    """Row-vectorised integer multiply: (p*q8 + 128) >> 8, saturating at 255."""
    if not GAIN_ON:
        return bgr
    x = bgr.astype(np.uint16) * GAIN_Q8
    x = (x + 128) >> 8
    return np.minimum(x, 255).astype(np.uint8)


def parse_last_clip(path):
    d = open(path, "rb").read()
    i = 0
    best = None
    while i < len(d) - 30:
        if d[i] == 0xA5 and d[i + 1] == 0x5E and \
           functools.reduce(lambda a, b: a ^ b, d[i:i + 30], 0) == d[i + 30]:
            f = d[i:i + 31]
            n = ((f[26] & 0x1F) << 8) | f[27]
            if n >= 60:
                q = [int.from_bytes(f[2 + 2 * k:4 + 2 * k], "big") for k in range(11)]
                score = int.from_bytes(f[24:26], "big") / 256.0
                best = (q, n, score)
            i += 31
        else:
            i += 1
    return best


def mos(q):
    acc = B + sum(wi * qi for wi, qi in zip(W, q))
    return max(0, min(100, acc >> K))


def main():
    names = [l.strip() for l in open(LIST) if l.strip()]
    if len(sys.argv) > 1:
        names = names[:int(sys.argv[1])]
    ctypes.windll.kernel32.SetThreadExecutionState(0x80000003)
    DW = int(os.environ.get("VQA_DISP_W", "1280"))
    DH = int(os.environ.get("VQA_DISP_H", "720"))
    DX = int(os.environ.get("VQA_DISP_X", "5120"))
    os.environ["SDL_VIDEO_WINDOW_POS"] = "%d,0" % DX
    meta = {"list": LIST, "out": OUT, "n_clips": len(names),
            "gain_env": GAIN_ENV or "(unset)", "gain_q8": GAIN_Q8,
            "gain_requested": GAIN_REQ, "gain_effective": GAIN_EFF,
            "gain_on": GAIN_ON, "disp_w": DW, "disp_h": DH, "disp_x": DX,
            "capture_prefix": CAP_PREFIX, "started": time.strftime("%Y-%m-%dT%H:%M:%S"),
            "head": "rtl/vqa_head_params.vh", "serial": "COM9"}
    json.dump(meta, open(OUT + ".meta.json", "w"), indent=1)
    print("CONFIG %s" % json.dumps(meta), flush=True)
    pygame.init()
    screen = pygame.display.set_mode((DW, DH), pygame.NOFRAME)
    pygame.display.set_caption("sweep")
    u = ctypes.windll.user32
    h = u.FindWindowW(None, "sweep")
    if h:
        u.SetWindowPos(h, 0, DX, 0, DW, DH, 0x0040)
    rows = []
    for idx, nm in enumerate(names):
        cap = os.path.join(ROOT, f"results/{CAP_PREFIX}_{idx}.bin")
        p = subprocess.Popen(["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass",
                              "-File", PS, "-Com", "COM9", "-Baud", "1000000",
                              "-Seconds", "8", "-Out", cap])
        time.sleep(0.8)
        screen.fill((255, 0, 0)); pygame.display.flip(); time.sleep(1.0)
        v = pygame.image.frombuffer(
            np.zeros((1, 1, 3), dtype=np.uint8).tobytes(), (1, 1), "RGB")
        import cv2
        c = cv2.VideoCapture(os.path.join(os.environ.get("VQA_VIDEO_DIR", os.path.join(ROOT, "data/livevqc/videos")), nm))
        frames = []
        fcount = 0
        while len(frames) < 38:
            ok, fr = c.read()
            if not ok:
                break
            if fcount % 2 == 0:
                fr = apply_gain(fr)              # <-- acquisition-scale emulation
                frames.append(cv2.resize(fr, (DW, DH)))
            fcount += 1
        c.release()
        clk = pygame.time.Clock()
        t_end = time.time() + 2.5
        fi = 0
        while time.time() < t_end and frames:
            fr = frames[fi % len(frames)]; fi += 1
            simg = pygame.image.frombuffer(cv2.cvtColor(fr, cv2.COLOR_BGR2RGB).tobytes(),
                                           (DW, DH), "RGB")
            screen.blit(simg, (0, 0)); pygame.display.flip()
            for e in pygame.event.get():
                pass
            clk.tick(15)
        screen.fill((255, 0, 0)); pygame.display.flip(); time.sleep(1.0)
        screen.fill((0, 0, 0)); pygame.display.flip()
        p.wait()
        r = parse_last_clip(cap)
        if r:
            rows.append([nm, r[2], r[1], *r[0], GAIN_EFF])
        else:
            rows.append([nm, "", "", *[""] * 11, GAIN_EFF])
        # flush every clip so an interrupted run keeps everything captured
        with open(OUT, "w", newline="") as f:
            w = csv.writer(f)
            w.writerow(["name", "mos_board", "n"] + [f"q{i}" for i in range(11)] + ["gain"])
            w.writerows(rows)
        if idx % 5 == 0:
            print("progress", idx, nm, rows[-1][:3], "gain", GAIN_EFF,
                  time.strftime("%H:%M:%S"), flush=True)
    with open(OUT, "w", newline="") as f:
        w = csv.writer(f)
        w.writerow(["name", "mos_board", "n"] + [f"q{i}" for i in range(11)] + ["gain"])
        w.writerows(rows)
    pygame.quit()
    meta["finished"] = time.strftime("%Y-%m-%dT%H:%M:%S")
    json.dump(meta, open(OUT + ".meta.json", "w"), indent=1)
    print("SWEEP_DONE", len(rows))


if __name__ == "__main__":
    main()