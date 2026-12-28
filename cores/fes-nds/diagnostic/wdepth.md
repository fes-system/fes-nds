# Z and W depth crossover

Run from `cores/fes-nds` after `make machine`. The same check runs in
`make diagnostic`.

```sh
python3 sim/wdepth.py build/machine/Vnds_machine build/wdepth.nds
```

[ARM9](wdepth9.S) draws the same scene twice per strip. The left half
submits red first and the right half submits green first. ARM7 waits for IPC.
The projection maps each point to `32 × (x, y, -z, 1+z)`. The flat red quad
has W = 64. Green runs from W = 32 to 128. Its reciprocal W varies linearly
across the viewport and equals 1/64 at two thirds of the width. The two
depth modes disagree because projected Z decreases as W increases.

SWAP_BUFFERS bit 1 selects the following list. The first swap sets it,
and the next one clears it. Capturing the raw 3D output into successive
32 KiB slots of LCDC bank A preserves each visible frame.

| Visible frame | Mode | Bank A rows | Expected pixels per 128-pixel half |
| --- | --- | --- | --- |
| 2 | Z | 0–63 | 85 red, 43 green |
| 3 | W | 64–127 | 85 green, 43 red |
| 4 | Z | 128–191 | 85 red, 43 green |

The fourth swap sends an empty list. Frame 5 captures the opaque blue
rear plane in bank B. ARM9 checks both pixels around each crossing in
both halves of every captured row, including bank B. It also checks
GX status, list counts before and after each swap and capture completion.

Frame 6 shows all three strips on the top panel. A solid green lower
panel records successful guest checks. The host checks both panels and
requires eight triangles at peak in frames 1–4, zero in frames 5–6 and
no late rows, rejections, CPU faults or unmapped accesses.
