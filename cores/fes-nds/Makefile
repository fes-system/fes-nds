# SPDX-License-Identifier: GPL-3.0-or-later
VERILATOR ?= verilator
CROSS ?= arm-none-eabi-
JOBS ?= 4
YOSYS ?= yosys
FES_ROOT ?= ../../../../../
ARM := $(FES_ROOT)/sources/misteross/cores/fes-common/rtl/arm/fes_arm.sv
RTL := $(wildcard rtl/*.sv)
VFLAGS := -Wall
COMMON := --cc --exe --build -j $(JOBS)
BLOCKS := aux audio video card wifi bus
IO := rtl/nds_io.sv rtl/nds_ipc.sv rtl/nds_lcd.sv $(wildcard rtl/nds_aux*.sv rtl/nds_video*.sv)
SIM := build/machine/Vnds_machine
SDL_FLAGS := $(shell sdl2-config --cflags 2>/dev/null)
SDL_LIBS := $(shell sdl2-config --libs 2>/dev/null)

.PHONY: test lint diagnostic synth machine
test: lint build/image_test build/test/Vnds_io $(foreach b,$(BLOCKS),build/$(b)/Vnds_$(b))
	build/image_test
	build/test/Vnds_io
	$(foreach b,$(BLOCKS),build/$(b)/Vnds_$(b) && ) true

build/image_test build/inspect: build/%: sim/%.cpp sim/image.h sim/storage.h sim/input.h build/bootstrap.h Makefile | build/OWNER
	$(CXX) -std=c++17 -Wall -Wextra -Werror -Ibuild $< -o $@

lint:
	$(VERILATOR) --lint-only $(VFLAGS) --top-module nds_machine $(RTL) $(ARM)

build/OWNER:
	mkdir -p build
	printf 'owner: Codex / fes-nds / simulation\npurpose: Verilator and ARM test builds\nwhen: after simulation\n' > $@

build/test/Vnds_io: $(IO) sim/test.cpp sim/fifo_random.h sim/bench.h Makefile | build/OWNER
	$(VERILATOR) $(VFLAGS) --top-module nds_io $(COMMON) --Mdir $(@D) \
		-CFLAGS "-std=c++17" $(IO) $(abspath sim/test.cpp)

define block
build/$(1)/Vnds_$(1): $$(wildcard rtl/nds_$(1)*.sv) sim/$(1).cpp Makefile | build/OWNER
	$$(VERILATOR) $$(VFLAGS) --top-module nds_$(1) $$(COMMON) --Mdir $$(@D) \
		-CFLAGS "-std=c++17" $(2) $$(filter %.sv,$$^) $$(abspath sim/$(1).cpp)
endef
$(eval $(call block,aux))
$(eval $(call block,audio))
$(eval $(call block,wifi))
$(eval $(call block,video))
build/bus/Vnds_bus: $(filter-out rtl/nds_machine.sv,$(RTL))
$(eval $(call block,bus))
$(eval $(call block,card,-GRTC_HZ=1024 -CFLAGS -DTEST_RTC_HZ=1024))

build/%.bin: diagnostic/%.S Makefile | build/OWNER
	$(CROSS)as -o build/$*.o $<
	$(CROSS)ld -Ttext=$(if $(filter %9,$*),0x02000000,0x03800000) -o build/$*.elf build/$*.o
	$(CROSS)objcopy -O binary -j .text build/$*.elf $@

build/boot%.bin: diagnostic/bootstrap.S Makefile | build/OWNER
	$(CROSS)as --defsym ARM$*=1 -o build/boot$*.o $<
	$(CROSS)objcopy -O binary -j .text build/boot$*.o $@

build/bootstrap.h: build/boot9.bin build/boot7.bin
	python3 -c 'from pathlib import Path; [print("constexpr unsigned char", p.stem, "[] = {", ",".join(map(str,p.read_bytes())), "};") for p in map(Path, "$^".split())]' > $@

build/panels.nds: build/arm9.bin build/arm7.bin diagnostic/image.py
	python3 diagnostic/image.py $< build/arm7.bin $@

build/cube.nds: build/cube9.bin build/arm7.bin diagnostic/image.py
	python3 diagnostic/image.py $< build/arm7.bin $@

build/%.nds: build/%9.bin build/%7.bin diagnostic/image.py
	python3 diagnostic/image.py $(filter %.bin,$^) $@

$(SIM): $(RTL) $(ARM) sim/machine.cpp sim/panels.h sim/beacon.h sim/cube.h sim/image.h sim/storage.h sim/input.h build/bootstrap.h Makefile | build/OWNER
	$(VERILATOR) $(VFLAGS) --top-module nds_machine $(COMMON) --Mdir $(@D) \
		-CFLAGS "-std=c++17 -I$(abspath build) $(SDL_FLAGS)" -LDFLAGS "$(SDL_LIBS)" \
		$(RTL) $(ARM) $(abspath sim/machine.cpp)

machine: build/inspect $(SIM) build/panels.nds build/touch.nds build/probe.nds build/cube.nds build/save.nds

diagnostic: machine
	build/inspect build
	python3 sim/save.py $(SIM) build/save.nds
	$(SIM) build/probe.nds --probe --stalls
	$(SIM) build/cube.nds --cube --capture build/cube.ppm
	$(SIM) build/panels.nds --panels --capture build/panels.ppm
	$(SIM) build/touch.nds --beacon --capture build/beacon.ppm
	$(SIM) build/touch.nds --frames 3 --at 2,0,64,64 --capture build/replay.ppm
	cmp build/beacon.ppm build/replay.ppm

synth:
	$(YOSYS) -Q -p 'read_verilog -sv $(RTL) $(ARM); hierarchy -check -top nds_machine; proc; opt; memory -nomap; check -assert; select -assert-count 9 *nds_video_bank*/t:$$mem_v2; select -assert-count 2 nds_tcm/t:$$mem_v2; select -assert-count 2 nds_ipc/t:$$mem_v2; select -assert-min 25 *nds_video*/t:$$mem_v2; stat'
