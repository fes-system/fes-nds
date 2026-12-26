# Beacon

Light eight beacons in a row. Tap the gold pad on the lower screen, or
move the white corners with the D-pad and press A. Lift the pen or release
the button between hits. A miss moves the cursor without scoring. The upper
screen counts the hits. B restarts a round, including after a win.

The two programs use only their own code, graphics and sound effects.
ARM9 draws both BG0 tile maps, asks ARM7 for one input packet at each
VBlank, and uses the hardware divider to map raw touch ADC values to
pixels. ARM7 reads the keypad and touchscreen over SPI and returns a word
via the IPC FIFO. Each success triggers a short channel 14 noise burst
when ARM7 receives the next poll.

## Deterministic check

Number the lower pads left to right, 0 to 2 on the top row and 3 to 5 on
the bottom row. Their centers have X coordinates 64, 128 and 192 and Y
coordinates 64 and 128. Use raw ADC coordinates X = 256 + 14 × x and
Y = 256 + 18 × y. Winning pad order is 0, 5, 1, 3, 2, 4, 0, 1.

Start with no buttons and the pen up. Hold each row's input for one
complete raster frame. The score and target below are ARM9's committed
state at frame end. Scanout shows the previous commit because ARM9
updates the maps during VBlank.

| Frame | Input | Score | Target | Cursor |
| --- | --- | --- | --- | --- |
| 1 | Idle | 0 | 0 | 0 |
| 2 | Pen down at (64, 64) | 1 | 5 | 0 |
| 3 | Same pen held | 1 | 5 | 0 |
| 4 | Idle | 1 | 5 | 0 |
| 5 | Pen down at (192, 128) | 2 | 1 | 5 |
| 6 | Idle | 2 | 1 | 5 |
| 7 | B | 0 | 0 | 0 |
| 8 | Idle | 0 | 0 | 0 |
| 9 | A | 1 | 5 | 0 |
| 10 | Idle | 1 | 5 | 0 |

ARM9 publishes little-endian words in main RAM starting at 0x02010000
(backing offset 0x10000). Offsets 0, 4 and 8 hold score, target (255
after the win) and cursor. Offset 12 contains the last input packet.
Bits 31..20 and 19..8 hold Y and X. Bits 7..4 hold D-pad, bit 2 is
pen-down, and bits 1..0 are B and A. Offset 16 holds the commit counter,
written last. The first pen sample above gives 0x58048004.

In raw 15-bit panel color, frame 2 has 0x3985 at upper (40, 116),
0x7fff at lower (64, 64), and 0x4e29 at lower (192, 128). Frame 3
has 0x5bad, 0x4e29 and 0x7fff there. The noise pulse starts during
frame 3 and ends during frame 4.
