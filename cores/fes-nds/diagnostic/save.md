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
