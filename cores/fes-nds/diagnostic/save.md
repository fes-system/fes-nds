# EEPROM save and restore

Run from the core directory with the ARM assembler and simulator dependencies installed.

```sh
make build/machine/Vnds_machine build/save.nds
python3 sim/save.py build/machine/Vnds_machine build/save.nds
```

The runner creates a private directory under the build tree. Two fresh simulator processes share one 64 KiB EEPROM file. Each runs for two frames with RAM stalls enabled and a 90-second timeout.

ARM9 fills 256 bytes of main RAM with the pattern `(0x53 + 37*i) & 255`. It grants ARM7 the slot and sends the buffer address by IPC FIFO. ARM7 reads the record at `0x7f80` through AUXSPI. If every byte is erased, it programs two 128-byte pages, checking WEL after each WREN and polling WIP to completion after each WRITE. It then reads the entire record back into a second RAM buffer. ARM9 checks every byte.

Both panels turn green on a successful first write and blue when an existing record matches. Red indicates a status or data error. A nonblank record is never repaired. The runner compares every pixel of the second frame on both boots, checks every byte of the file including the erased regions, and checks that the second boot left the file in place without rewriting it.

This exercises the CLI save path with the original guest and the simulated EEPROM timing. For a manual run, use a disposable save file because the guest writes erased pages.

## Flash detection and recovery

Use a disposable save file. The flash guest programs the last page if every
byte reads as erased.

```sh
make build/machine/Vnds_machine build/flash.nds
python3 -B sim/flash.py build/machine/Vnds_machine build/flash.nds
```

[ARM7](flash7.S) reads the three JEDEC identification bytes with command
`9Fh`. It enters deep power-down, checks that the status register no longer
responds, releases the chip and waits for it to wake. The capacity byte gives
the address of the last 256-byte page. A fast read uses three address bytes
and a dummy byte. Only a blank page gets a write enable and page program.
The guest checks the write-enable and busy flags and reads back the result.
It uses the EEPROM test's [ARM9 verifier](save9.S) unchanged.

[The test](../sim/flash.py) boots three times on a 512 KiB file. It checks
the entire file and expects both panels to be green on first programming,
blue on a second boot and red after deliberately changing the final byte.
Both nonblank boots must preserve the file, including the damaged byte.
A failed check on the red screen is a test failure just like a missing
green or blue screen.

The [backup controller](../rtl/nds_card_backup.sv) models the
[M45PE20](https://www.alliancememory.com/wp-content/uploads/M45PE20_rev_b.pdf#page=19),
[M45PE40](https://www.infinite-electronics.kr/datasheet/92-M45PE40-VMW6G.pdf#page=19)
and [M45PE80](https://tvsat.com.pl/PDF/M/m45pe80_st.pdf#page=18)
at 256 KiB, 512 KiB and 1 MiB respectively. It reports manufacturer
`20h`, memory type `40h` and capacity `12h`, `13h` or `14h`. It models
only the three standard bytes. It does not supply customer data. EEPROM
returns `FFh` throughout. The [DS flash commands](https://mgba-emu.github.io/gbatek/#ds-firmware-serial-flash-memory)
take effect at chip deselection. The model enters sleep immediately and
ignores ordinary commands until 1,006 enabled bus ticks after release
(about 30 µs). The [card bench](../sim/card.cpp) checks all six save
sizes, command interruption, disabled clocks, busy rejection and reset.

## Page writes and STOP

The serial chip buffers bytes until chip select rises. The destination
wraps inside the selected page, and the final byte for each location
wins. See [M95512 §6.6](https://www.st.com/resource/en/datasheet/m95512-w.pdf#page=18)
and [M45PE80 §§6.7–6.8](https://tvsat.com.pl/PDF/M/m45pe80_st.pdf#page=22).
Flash page program (`02h`) can only clear stored bits. It masks each incoming
byte against the original data, so a superseded byte cannot clear bits in
its replacement. Flash page write (`0Ah`) can also set bits.

The [card bench](../sim/card.cpp) sends one extra byte for every page
size and checks reset with chip select held. It also stalls the backing
store beyond the write timer while polling status. The [loader](../loader.md)
guards save export if STOP interrupts a released page.
