# Streaming spatial-statistics NR-VQA engine — reproduction package

Code, constraints and measurement data for the manuscript

> **A Streaming Spatial-Statistics Engine for Low-Cost No-Reference Video
> Quality Scoring**
> Zhe Li and Peng Zhao, School of Electronic and Information Engineering,
> Liaoning Technical University, Huludao 125105, China.

The design computes four frame-level spatial statistics of an HDMI video
stream, reduces each frame to its clip mean and maximum (eight clip-level
inputs), and maps them to a mean opinion score estimate with a fixed-point
linear head. The implementation stores no complete frame: line storage is
limited to three cell rows, the histogram and the reciprocal table.

## Repository layout

| Path | Content |
|---|---|
| `rtl/` | Final RTL: `vqa_hdmi_loop_top.v` (top), `vqa_stats.v`, `vqa_clip.v`, `vqa_head.v`, `vqa_head_params.vh`, `recip.mem`, the remaining top-level modules and the HDMI/clock IP sources under `ip/`, `hdmi_in/` and `hdmi_out/` |
| `vivado/build_hdmi_loop.tcl` | Non-project build script; derives the repository root from its own location |
| `constr/vqa_hdmi_loop.xdc` | Pin and clock constraints of the final build |
| `tools/` | Python reconstruction and verification tools |
| `data/` | Clip identifiers and subjective MOS of the three evaluation sets |
| `results/` | Board-captured eight features, clip scores and deployed head constants |

## Environment

* FPGA: Xilinx Artix-7 XC7A35T-2FGG484 on a low-cost development board with an
  HDMI receiver and transmitter.
* Synthesis: Vivado 2026.1. The routed report of the final build is quoted in
  the paper (5,161 LUT, of which 1,410 LUTRAM; 5,087 FF; one RAMB18E1;
  7 DSP; 148.5 MHz).
* Host: Python 3.11 with `numpy`, `scikit-learn`, `opencv-python` and `pygame`
  (the last one only for `tools/board_sweep_det.py`).
* Display: a 1920x1080 output driven at 60 Hz; the player surface covers the
  full frame (no letterboxing and no desktop background inside the active area).

## Reproduction path 1 — features to score

The recorded features in `results/board_*_final.csv` reproduce every board
score with the constants in `results/head_final.json`:

```python
import csv, json
head = json.load(open("results/head_final.json"))
W, B, K = head["W"], head["B"], head["K"]

def score(q):
    acc = B + sum(w * qi for w, qi in zip(W, q))
    return max(0, min(100, acc >> K))

for name in ("board_cr159_final", "board_konvid300_final"):
    rows = list(csv.DictReader(open(f"results/{name}.csv")))
    ok = [score([int(r[f"q{i}"]) for i in range(8)]) == int(float(r["mos_board"]))
          for r in rows]
    print(name, len(rows), sum(ok))
```

Expected result: 159/159 for the C–R set and 300/300 for the 300-row
KoNViD-1k table, which corresponds to 299 distinct clips because row
`5993312864.mp4` repeats the preceding clip (see Limitations). The A/B table
`board_ab426_final.csv` is the training capture; its `mos_board` column was
produced while the head was being fitted and is not a replay target.

## Reproduction path 2 — video to features to score

1. Obtain the original videos from LIVE-VQC and KoNViD-1k; the evaluated
   identifiers and their MOS are in `data/`.
2. Recompute the integer features with the bit-exact model:

   ```python
   import cv2, rtl_feats_r24 as R

   cap = cv2.VideoCapture("C001.mp4")
   frames, i = [], 0
   while len(frames) < 38:
       ok, bgr = cap.read()
       if not ok:
           break
       if i % 2 == 0:                       # every second source frame
           frames.append(cv2.resize(bgr, (1920, 1080)))
       i += 1
   feats = [R.frame_feats(cv2.cvtColor(f, cv2.COLOR_BGR2RGB)) for f in frames]
   out = R.clip_publish(feats)               # (n+1) reciprocal, 20-frame gate
   print(out["n"], [out[f"q{i}"] for i in range(8)])
   ```

3. Verify the model against the recorded board values for a clip, using the
   board playback protocol implemented in `tools/board_sweep_det.py`: the first
   2.5 s of the clip, every second source frame (up to 38 frames), about 15
   frames per second on a 60 Hz link, each repetition accumulated, clip
   boundaries marked by full-red frames, and a score published at the closing
   marker once at least 20 frames have been accepted.

   ```
   python tools/e2e_feature_verify.py --names C001 --geom full
   ```

4. Optional bit-exact regression against the XSIM testbench:

   ```
   python tools/check_model_vs_xsim.py
   ```

5. The deployed head is reconstructed from the recorded features with

   ```
   python tools/train_head.py
   ```

## Rebuilding the bitstream

Vivado 2026.1 (or a compatible later release) and a Xilinx Artix-7
XC7A35T-2FGG484 target are required. From the repository root:

```
vivado -mode batch -source vivado/build_hdmi_loop.tcl -tclargs <report_dir> 1
```

`-tclargs` must be the last option. The first argument is the report directory
and the second is the `USE_MSCN_SCORE` generic, which must be `1` to reproduce
the published numbers. That generic routes the clip-level slots `q8` and `q9`
into head inputs 8 and 9; both weights are zero in `rtl/vqa_head_params.vh`, so
the score is identical either way, but tying those inputs off (`0`) synthesises
to 5,125 LUT and 5,023 FF instead of the reported 5,161 and 5,087.

`rtl/vqa_clip.v` loads its reciprocal table with a relative path:

```
initial $readmemh("recip.mem", recip_mem);
```

Vivado resolves that path against the process working directory, so the script
changes to `rtl/` immediately before synthesis. `-include_dirs` does not cover
`$readmemh`.

Verified on the published sources with Vivado 2026.1: 5,161 LUT (of which
1,410 LUTRAM), 5,087 FF, one RAMB18E1, 7 DSP, zero failing setup/hold
endpoints, and 21 minimum-period violations on the HDMI RX 5x clock (worst
margin about -0.246 ns), which is a property of the device and the recovered
clock rather than a configuration error.

A rebuilt bitstream is not expected to be bit-identical: Vivado version, device
speed grade and placement seed change routing, so LUT counts and timing move by
small amounts. The reproducible claim is that the same design can be rebuilt
and measured, not that the bitstream matches byte for byte.

## Evaluation sets

| Set | Clips | File |
|---|---:|---|
| LIVE-VQC A/B (training) | 426 | `data/livevqc_ab426_ids.csv` |
| LIVE-VQC C–R (content-disjoint test) | 159 | `data/livevqc_cr159_ids.csv` |
| KoNViD-1k (frozen weights) | 300 sampled, 299 published | `data/konvid300_ids.csv` |

The KoNViD-1k subset is a uniform random sample of the 1,200 videos; the 300
identifiers are listed, and `board_published = no` marks the clip that produced
no board score.

## Key numbers (identical to the manuscript)

| Quantity | Value |
|---|---|
| LIVE-VQC C–R, 159 clips | SRCC 0.6050, 95% CI [0.481, 0.706], MAE 10.46 MOS points |
| KoNViD-1k, 299 clips, frozen head | SRCC 0.4754, 95% CI [0.379, 0.562]; PLCC 0.4905 and RMSE 0.5618 after a four-parameter logistic fit on the same 299 clips |
| Eight-feature ablation | full model CV/test SRCC 0.5601 / 0.6030; removing `q4` gives 0.5457, `q4` and `q5` give 0.5735 |
| Resources (routed) | 5,161 LUT (1,410 LUTRAM), 5,087 FF, one RAMB18E1 (0.5 tile), 7 DSP |
| Timing | WNS +0.394 ns, WHS +0.056 ns, zero failing setup/hold endpoints |
| HDMI RX 5x clock | 21 minimum-period violations, worst margin −0.246 ns |

## Limitations

* One KoNViD-1k clip of the 300 sampled (`5993312864`) produced no board
  score; the row in `results/board_konvid300_final.csv` repeats the preceding
  clip and is excluded from the 299-clip analysis.
* The HDMI RX 5x clock keeps 21 minimum-period violations (worst margin
  −0.246 ns). Setup and hold checks pass with zero failing endpoints.
* Power consumption of the board was not measured.
* Only the first 2.5 s of each clip is played to the board, while the
  subjective MOS refers to the complete clip.
* The reported resources include 36 LUT and 64 FF that serve two clip-level
  slots whose deployed weights are zero (`W8 = W9 = 0`). They are kept in the
  published build for bit-stream correspondence with the measured board; the
  reconstructed sources with `USE_MSCN_SCORE=0` synthesise to 5,125 LUT and
  5,023 FF with an identical score.

## License

Code (`rtl/`, `constr/`, `tools/`) is released under the MIT License; the data
tables and measurement results (`data/`, `results/`) are released under
Creative Commons Attribution 4.0 (CC BY 4.0). See `LICENSE`.

## Citation

```bibtex
@article{li2025streaming,
  author  = {Li, Zhe and Zhao, Peng},
  title   = {A Streaming Spatial-Statistics Engine for Low-Cost No-Reference
             Video Quality Scoring},
  journal = {Multimedia Tools and Applications},
  year    = {2025},
  note    = {Manuscript submitted for publication}
}
```