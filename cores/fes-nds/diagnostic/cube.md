# Cube

Link the `.text` sections of `cube9.S` at `0x02000000` and `arm7.S`
at `0x03800000`. Pass their raw binaries to `image.py` in that order.
The normal direct-entry bootstrap suffices. ARM7 waits for IPC.

ARM9 loads a fixed pitch and multiplies by a new yaw matrix each frame.
It sends six solid quads through the packed geometry FIFO with both
orientations enabled. The Z test hides the rear faces. A full turn takes
128 frames. The lower screen shows the angle and controls. Press **A**
to pause or resume. While paused, press **Left** or **Right** to step.

## Machine regression

Start from reset with no keys held. Count frames from 1. Require zero
unmapped accesses and CPU faults. Check the following little-endian words
at guest address `0x02010000` (main RAM offset `0x10000`) at each frame
boundary. Offsets are in bytes.

| Offset | Sample | Expected value |
| ---: | --- | --- |
| 0 | Completed swaps | Frame number |
| 4 | GXSTAT after sending the vertices | Busy, nonempty, below half full |
| 8 | GXSTAT after draining | `0x06000000` |
| 12 | RAM_COUNT before swap | `0x00180006` (24 vertices, six polygons) |
| 16 | GXSTAT waiting for VBlank | `0x0e000000` |
| 20 | GXSTAT after swap | `0x06000000` |
| 24 | RAM_COUNT after swap | `0` |
| 28 | DISP3DCNT after swap | `0` (no late scanline or overflow) |
| 32 | Newly submitted yaw index | `(frame + 9) & 127` |
| 36 | Paused | `0` |

For the first GXSTAT sample `s`, check `(s & 0xfe00ffff) == 0x0a000000`
and `1 <= ((s >> 16) & 511) < 128`. The queue depth depends on RAM waits.

The first frame initializes the screens. Each VBlank swap affects the
next visible frame. Count **upper** screen pixels in native RGB555 before
scaling. The four counts must cover all 49,152 pixels. The last column
counts changed pixel positions since the preceding complete cube image.

| Frame | Visible yaw | Navy `1c82` | Coral `295e` | Gold `335f` | Teal `6345` | Changed |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 2 | 10 | 33791 | 3995 | 4226 | 7140 | |
| 3 | 11 | 33521 | 4446 | 4259 | 6926 | 835 |
| 4 | 12 | 33609 | 4675 | 4238 | 6630 | 614 |
| 5 | 13 | 33424 | 5015 | 4253 | 6460 | 669 |

On the lower screen the white meter cell starts at `y = 112` and
`x = 32 + 8 * floor(3 * visible_yaw / 16)`. Its left edge moves from
40 to 48 between frames 2 and 3. These pixel counts describe this RTL's
fixed-point projection and rasterization. They are simulation regression
values without a hardware comparison.

To check input edges after the five frames above, run frames 6 through 12
with **A**, **A**, **Right**, **Right**, **Left**, **A**, then no keys.
Expect submitted indices `14, 14, 15, 15, 14, 15, 16` and a pause flag of
one on frames 6 through 10. Holding a button generates only one press.
