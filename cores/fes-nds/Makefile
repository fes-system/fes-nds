# SPDX-License-Identifier: GPL-3.0-or-later
VERILATOR ?= verilator
CROSS ?= arm-none-eabi-
JOBS ?= 4
YOSYS ?= yosys
SIM := sim
RTL := $(addprefix rtl/,nds_lcd.sv nds_ipc.sv nds_video.sv nds_io.sv)
VFLAGS := -Wall --top-module nds_io

.PHONY: test lint diagnostic synth
test: lint build/test/Vnds_io
	build/test/Vnds_io

lint:
	$(VERILATOR) --lint-only $(VFLAGS) $(RTL)

build/OWNER:
	mkdir -p build
	printf 'owner: fes-nds / local simulation\npurpose: Verilator and ARM test builds\nwhen: after simulation\n' > $@

build/test/Vnds_io: $(RTL) $(SIM)/test.cpp $(SIM)/fifo_random.h $(SIM)/bench.h Makefile | build/OWNER
	$(VERILATOR) $(VFLAGS) --cc --exe --build -j $(JOBS) --Mdir build/test \
		-CFLAGS "-std=c++17" $(RTL) $(abspath $(SIM)/test.cpp)

build/%.bin: diagnostic/%.S Makefile | build/OWNER
	$(CROSS)as -o build/$*.o $<
	$(CROSS)ld -Ttext=$(if $(filter arm9,$*),0x02000000,0x03800000) -o build/$*.elf build/$*.o
	$(CROSS)objcopy -O binary -j .text build/$*.elf $@

build/diagnostic/Vnds_io: $(RTL) $(SIM)/diagnostic.cpp $(SIM)/bench.h Makefile | build/OWNER
	pkg-config --atleast-version=2.0 unicorn
	$(VERILATOR) $(VFLAGS) --cc --exe --build -j $(JOBS) --Mdir build/diagnostic \
		-CFLAGS "-std=c++17 $(shell pkg-config --cflags unicorn)" \
		-LDFLAGS "$(shell pkg-config --libs unicorn)" $(RTL) $(abspath $(SIM)/diagnostic.cpp)

diagnostic: build/diagnostic/Vnds_io build/arm9.bin build/arm7.bin
	$^ build/panels.ppm

# Preserve the two VRAMs, palettes and FIFOs as generic memories.
synth:
	$(YOSYS) -Q -p 'read_verilog -sv $(RTL); hierarchy -check -top nds_io; proc; opt; memory -nomap; check -assert; select -assert-count 6 t:$$mem_v2; stat'
