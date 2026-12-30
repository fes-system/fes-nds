# SPDX-License-Identifier: GPL-3.0-or-later
VERILATOR ?= verilator
CROSS ?= arm-none-eabi-
JOBS ?= 4
YOSYS ?= yosys
# Assembled under sources/misteross or checked out under out/dev/fes-nds.
FES_ROOT ?= $(if $(wildcard fes/core.toml),../../../..,../../../../..)
RUNTIME := $(abspath $(FES_ROOT)/sources/libmister-runtime)
IMAGE_HEADERS := $(addprefix $(RUNTIME)/src/native/,de25_nds_image.hpp de25_nds_bootstrap.hpp generated/fes_de25_nds_loader.hpp)
ARM := $(FES_ROOT)/sources/misteross/cores/fes-common/rtl/arm/fes_arm.sv
RTL := $(wildcard rtl/*.sv)
DE25 := $(FES_ROOT)/sources/misteross/boards/de25nano
BOARD := ../../boards/de25nano/nds
EMIF_BOARD := $(DE25)/mister_shell/fes_mister_lpddr_board.v
EMIF := $(BOARD)/nds_emif.sv build/nds_emif_board.v \
	$(DE25)/mister_shell/fes_mister_lpddr_calibration.v $(DE25)/hps/fes_de25_top_reset.v \
	$(BOARD)/sim/fes_mister_emif_b.sv
DISPLAY := ../../boards/de25nano/nds/nds_display.sv $(DE25)/shared-rtl/fes_de25_raw_capture_dyn.v
GUARD := $(FES_ROOT)/sources/misteross/cores/fes-common/rtl/fes_hps_ddr_guard.v
GUARD_RESET := -DFES_HPS_DDR_GUARD_RESET=1
HOST_PORT := ../../boards/de25nano/nds/nds_host_port.sv
LOADER_HEADER := $(DE25)/shared-rtl/generated/fes_de25_nds_loader.vh
SESSION_HEADERS := $(LOADER_HEADER) $(DE25)/shared-rtl/generated/fes_de25_hps_window.vh
SHARED_INCLUDE := -I$(DE25)/shared-rtl
SESSION := $(RTL) $(ARM) $(DISPLAY) $(HOST_PORT) ../../boards/de25nano/nds/nds_session.sv \
	$(DE25)/shared-rtl/fes_de25_hps_window_control.v \
	$(DE25)/shared-rtl/fes_de25_pcm_capture.v $(DE25)/shared-rtl/fes_de25_hps_window_capture.v \
	build/fes_hps_ddr_guard.v
# Older standalone releases reject the newer PROCASSINIT rule.
LINT_CONFIG := $(shell $(VERILATOR) -Wno-PROCASSINIT --version >/dev/null 2>&1 && echo sim/verilator-5054.vlt)
VFLAGS := -Wall $(LINT_CONFIG)
COMMON := --cc --exe --build -j $(JOBS)
BLOCKS := aux audio video video_matrix video_palette video_fx_order video_scan video_cache \
	video_transfer card wifi bus backing tcm
IO := rtl/nds_io.sv rtl/nds_ipc.sv rtl/nds_lcd.sv $(wildcard rtl/nds_aux*.sv rtl/nds_video*.sv)
SIM := build/machine/Vnds_machine
SDL_FLAGS := $(shell sdl2-config --cflags 2>/dev/null)
SDL_LIBS := $(shell sdl2-config --libs 2>/dev/null)

.PHONY: test lint diagnostic synth machine
test: lint emif component build/host_port/Vnds_host_port build/bank/Vnds_video_bank build/geometry_fifo/Vnds_video_fifo build/display/Vnds_display build/controls build/image_test build/test/Vnds_io $(foreach b,$(BLOCKS),build/$(b)/Vnds_$(b))
	python3 -B ../../boards/de25nano/nds/test_resources.py
	build/host_port/Vnds_host_port
	build/controls
	build/bank/Vnds_video_bank
	build/geometry_fifo/Vnds_video_fifo
	build/display/Vnds_display
	build/image_test
	build/test/Vnds_io
	$(foreach b,$(BLOCKS),build/$(b)/Vnds_$(b) && ) true

.PHONY: emif
emif: build/emif/Vnds_emif_tb build/emif_link/Vnds_emif_link_tb
	python3 -B $(BOARD)/test_emif.py $(EMIF_BOARD)
	build/emif/Vnds_emif_tb
	build/emif_link/Vnds_emif_link_tb

.PHONY: component
component: build/fes_hps_ddr_guard.v
	python3 -B $(BOARD)/test_component.py "$(FES_ROOT)" . build/component
	python3 -B $(BOARD)/test_graph.py "$(FES_ROOT)" build

build/nds_emif_board.v: $(BOARD)/emif.py $(EMIF_BOARD) Makefile | build/OWNER
	python3 -B $< $(EMIF_BOARD) $@

build/emif/Vnds_emif_tb: $(EMIF) $(BOARD)/sim/nds_emif_tb.sv Makefile $(LINT_CONFIG) | build/OWNER
	$(VERILATOR) $(VFLAGS) -Wno-PINCONNECTEMPTY --binary --timing --timescale 1ns/1ps -j $(JOBS) \
		--top-module nds_emif_tb --Mdir $(@D) $(EMIF) $(BOARD)/sim/nds_emif_tb.sv

build/emif_link/Vnds_emif_link_tb: $(SESSION) $(SESSION_HEADERS) $(EMIF) $(BOARD)/sim/nds_emif_link_tb.sv sim/session.vlt Makefile $(LINT_CONFIG) | build/OWNER
	$(VERILATOR) $(VFLAGS) -Wno-PINCONNECTEMPTY --binary --timing --timescale 1ns/1ps -j $(JOBS) \
		--top-module nds_emif_link_tb --Mdir $(@D) $(SHARED_INCLUDE) $(GUARD_RESET) sim/session.vlt \
		$(SESSION) $(EMIF) $(BOARD)/sim/nds_emif_link_tb.sv

build/host_port/Vnds_host_port: $(HOST_PORT) $(LOADER_HEADER) sim/host_port.cpp Makefile $(LINT_CONFIG) | build/OWNER
	$(VERILATOR) $(VFLAGS) $(SHARED_INCLUDE) --top-module nds_host_port $(COMMON) --Mdir $(@D) \
		-CFLAGS "-std=c++17" $(HOST_PORT) $(abspath sim/host_port.cpp)

build/geometry_fifo/Vnds_video_fifo: rtl/nds_video_fifo.sv sim/geometry_fifo.cpp Makefile $(LINT_CONFIG) | build/OWNER
	$(VERILATOR) $(VFLAGS) --top-module nds_video_fifo $(COMMON) --Mdir $(@D) \
		-CFLAGS "-std=c++17" $< $(abspath sim/geometry_fifo.cpp)

build/bank/Vnds_video_bank: rtl/nds_video_bank.sv rtl/nds_video_bank_ram.sv sim/bank.cpp Makefile $(LINT_CONFIG) | build/OWNER
	$(VERILATOR) $(VFLAGS) --top-module nds_video_bank -GID=0 $(COMMON) --Mdir $(@D) \
		-CFLAGS "-std=c++17 -DBANK_ID=0" $(filter %.sv,$^) $(abspath sim/bank.cpp)

build/display/Vnds_display: $(DISPLAY) sim/display.cpp Makefile $(LINT_CONFIG) | build/OWNER
	$(VERILATOR) $(VFLAGS) --top-module nds_display $(COMMON) --Mdir $(@D) \
		-CFLAGS "-std=c++17" $(DISPLAY) $(abspath sim/display.cpp)

build/controls: sim/controls.cpp sim/controls.h Makefile | build/OWNER
	$(CXX) -std=c++17 -Wall -Wextra -Werror $(SDL_FLAGS) $< $(SDL_LIBS) -o $@

build/image_test build/inspect: build/%: sim/%.cpp sim/image.h $(IMAGE_HEADERS) sim/storage.h sim/input.h Makefile | build/OWNER
	$(CXX) -std=c++17 -Wall -Wextra -Werror -I$(RUNTIME)/src $< -o $@

# Reuse the pinned DE25 derivation so the window and its guard discard
# outstanding commands together on a bridge reset.
build/fes_hps_ddr_guard.v: $(GUARD) $(DE25)/pc386/derive.py Makefile | build/OWNER
	python3 -B -c 'from pathlib import Path; import sys; sys.path.insert(0,sys.argv[1]); from derive import retarget_window_guard; Path(sys.argv[3]).write_bytes(retarget_window_guard(Path(sys.argv[2]).read_bytes())[0])' "$(DE25)/pc386" "$<" "$@"

lint: build/fes_hps_ddr_guard.v
	$(VERILATOR) --lint-only $(VFLAGS) $(SHARED_INCLUDE) $(GUARD_RESET) --top-module nds_session sim/session.vlt $(SESSION)

build/OWNER:
	mkdir -p build
	printf 'owner: Codex / fes-nds / simulation\npurpose: Verilator and ARM test builds\nwhen: after simulation\n' > $@

build/test/Vnds_io: $(IO) sim/test.cpp sim/fifo_random.h sim/bench.h Makefile $(LINT_CONFIG) | build/OWNER
	$(VERILATOR) $(VFLAGS) --top-module nds_io $(COMMON) --Mdir $(@D) \
		-CFLAGS "-std=c++17" $(IO) $(abspath sim/test.cpp)

define block
build/$(1)/Vnds_$(1): $$(wildcard rtl/nds_$(1)*.sv) sim/$(1).cpp Makefile $(LINT_CONFIG) | build/OWNER
	$$(VERILATOR) $$(VFLAGS) --top-module nds_$(1) $$(COMMON) --Mdir $$(@D) \
		-CFLAGS "-std=c++17" $(2) $$(filter %.sv,$$^) $$(abspath sim/$(1).cpp)
endef
$(eval $(call block,aux))
$(eval $(call block,audio))
$(eval $(call block,wifi))
$(eval $(call block,backing))
$(eval $(call block,tcm))
build/video/Vnds_video: sim/gx_store.h
$(eval $(call block,video))
$(eval $(call block,video_matrix))
$(eval $(call block,video_palette))
$(eval $(call block,video_fx_order))
$(eval $(call block,video_scan))
$(eval $(call block,video_cache))
$(eval $(call block,video_transfer))
build/bus/Vnds_bus: $(filter-out rtl/nds_machine.sv rtl/nds_loader.sv rtl/nds_system.sv rtl/nds_backing.sv,$(RTL))
$(eval $(call block,bus))
$(eval $(call block,card,-GRTC_HZ=65536 -CFLAGS -DTEST_RTC_HZ=65536))

build/%.bin: diagnostic/%.S Makefile | build/OWNER
	$(CROSS)as -o build/$*.o $<
	$(CROSS)ld -Ttext=$(if $(filter %9,$*),0x02000000,0x03800000) -o build/$*.elf build/$*.o
	$(CROSS)objcopy -O binary -j .text build/$*.elf $@

build/probe9.bin build/probe7.bin: diagnostic/probe_shift.inc

build/clock7.bin: diagnostic/clock9.S Makefile | build/OWNER
	$(CROSS)as --defsym ARM7=1 -o build/clock7.o $<
	$(CROSS)objcopy -O binary -j .text build/clock7.o $@

build/services7.bin build/sync7.bin: build/%7.bin: diagnostic/%9.S Makefile | build/OWNER
	$(CROSS)as --defsym ARM7=1 -o build/$*7.o $<
	$(CROSS)ld -Ttext=0x03800000 -o build/$*7.elf build/$*7.o
	$(CROSS)objcopy -O binary -j .text build/$*7.elf $@

.PHONY: check-system
check-system: $(SIM) build/services.nds
	python3 -B sim/services.py $(SIM) build/services.nds

.PHONY: check-bootstrap
check-bootstrap:
	python3 $(RUNTIME)/tools/de25_nds_bootstrap.py --cross "$(CROSS)"

build/panels.nds: build/arm9.bin build/arm7.bin diagnostic/image.py
	python3 diagnostic/image.py $< build/arm7.bin $@

build/cube.nds build/overload.nds build/parquet.nds build/gxdma.nds build/wdepth.nds build/kites.nds build/ribbons.nds build/regatta.nds: build/%.nds: build/%9.bin build/arm7.bin diagnostic/image.py
	python3 diagnostic/image.py $< build/arm7.bin $@

# A trimmed 32 MiB card. The seven-byte marker starts at 0x004001f8.
build/dsimem.nds: build/dsimem9.bin build/dsimem7.bin diagnostic/image.py
	python3 diagnostic/image.py $< build/dsimem7.bin $@ --dsi-memory

build/capacity.nds: build/capacity9.bin build/arm7.bin diagnostic/image.py
	python3 diagnostic/image.py $< build/arm7.bin $@
	printf '\010' | dd of=$@ bs=1 seek=20 conv=notrunc status=none
	printf 'NDS-FES' | dd of=$@ bs=1 seek=4194808 conv=notrunc status=none

build/flash.nds: build/save9.bin build/flash7.bin diagnostic/image.py
	python3 diagnostic/image.py $< build/flash7.bin $@

build/mic.nds: build/lid9.bin build/mic7.bin diagnostic/image.py
	python3 diagnostic/image.py $< build/mic7.bin $@

build/%.nds: build/%9.bin build/%7.bin diagnostic/image.py
	python3 diagnostic/image.py $(filter %.bin,$^) $@

$(SIM): $(RTL) $(ARM) $(LOADER_HEADER) sim/machine.cpp sim/gx_store.h sim/panels.h sim/beacon.h sim/cube.h sim/image.h $(IMAGE_HEADERS) sim/storage.h sim/input.h sim/checkpoint.h sim/controls.h sim/clock.h Makefile $(LINT_CONFIG) | build/OWNER
	$(VERILATOR) $(VFLAGS) $(SHARED_INCLUDE) --top-module nds_machine $(COMMON) --savable --Mdir $(@D) \
		-CFLAGS "-std=c++17 -I$(RUNTIME)/src $(SDL_FLAGS)" -LDFLAGS "$(SDL_LIBS)" \
		$(RTL) $(ARM) $(abspath sim/machine.cpp)

machine: build/dsimem.nds build/inspect $(SIM) build/panels.nds build/touch.nds build/probe.nds build/cube.nds build/save.nds build/flash.nds build/clock.nds build/overload.nds build/parquet.nds build/gxdma.nds build/wdepth.nds build/kites.nds build/ribbons.nds build/regatta.nds build/capacity.nds build/lid.nds build/mic.nds build/loopback.nds build/services.nds build/sync.nds

# Boot through the actual computer transport and loader, with simulated
# Bank B, HPS capture and scanout memories. The emif target models calibration.
BOARD_COMMON := $(FES_ROOT)/sources/misteross/cores/fes-common
BOARD_GUEST := $(BOARD)/sim/nds_board_guest.sv $(BOARD)/fes_de25_nds.sv \
	$(DE25)/shared-rtl/fes_de25_computer_transport.v $(DE25)/shared-rtl/fes_computer_mailbox.v \
	$(DE25)/shared-rtl/fes_menu_control.v $(DE25)/scanout/fes_de25_min_session_display.v \
	$(DE25)/scanout/fes_de25_min_scanout.v $(DE25)/shared-rtl/fes_de25_machine_audio.v \
	$(BOARD_COMMON)/rtl/fes_display_cdc.v $(BOARD_COMMON)/rtl/fes_audio_output.v \
	$(BOARD_COMMON)/rtl/fes_audio_i2s.v
BOARD_HEADERS := $(DE25)/scanout/generated/fes_de25_scanout.vh \
	$(DE25)/shared-rtl/generated/fes_de25_computer.vh $(BOARD_COMMON)/generated/fes_computer.vh \
	$(BOARD_COMMON)/generated/fes_application.vh $(BOARD_COMMON)/generated/fes_display_plane.vh

.PHONY: board-guest
board-guest: build/board_guest/Vnds_board_guest build/touch.nds
	$< build/touch.nds

build/board_guest/Vnds_board_guest: $(SESSION) $(SESSION_HEADERS) $(BOARD_GUEST) $(BOARD_HEADERS) \
	sim/session.vlt sim/session.cpp sim/board_guest.h sim/image.h $(IMAGE_HEADERS) sim/panels.h Makefile $(LINT_CONFIG) | build/OWNER
	$(VERILATOR) $(VFLAGS) -Wno-PINCONNECTEMPTY --assert $(SHARED_INCLUDE) -I$(DE25)/scanout \
		-I$(BOARD_COMMON)/generated $(GUARD_RESET) \
		--top-module nds_board_guest $(COMMON) --Mdir $(@D) \
		-CFLAGS "-std=c++17 -I$(RUNTIME)/src -DNDS_BOARD_GUEST" \
		sim/session.vlt $(SESSION) $(BOARD_GUEST) $(abspath sim/session.cpp)

build/session/Vnds_session: $(SESSION) $(SESSION_HEADERS) sim/session.vlt sim/session.cpp sim/image.h $(IMAGE_HEADERS) sim/panels.h Makefile $(LINT_CONFIG) | build/OWNER
	$(VERILATOR) $(VFLAGS) $(SHARED_INCLUDE) $(GUARD_RESET) --top-module nds_session $(COMMON) --Mdir $(@D) \
		-CFLAGS "-std=c++17 -I$(RUNTIME)/src" sim/session.vlt $(SESSION) $(abspath sim/session.cpp)

build/loader/Vnds_loader: $(RTL) $(ARM) $(LOADER_HEADER) sim/loader.cpp sim/image.h $(IMAGE_HEADERS) Makefile $(LINT_CONFIG) | build/OWNER
	$(VERILATOR) $(VFLAGS) $(SHARED_INCLUDE) --top-module nds_loader $(COMMON) --Mdir $(@D) \
		-CFLAGS "-std=c++17 -I$(RUNTIME)/src" $(RTL) $(ARM) $(abspath sim/loader.cpp)

diagnostic: check-bootstrap machine build/session/Vnds_session build/loader/Vnds_loader
	build/loader/Vnds_loader build/probe.nds
	$(SIM) build/cube.nds --cube --capture build/cube.ppm
	$(SIM) build/parquet.nds --frames 4 --stalls --trace --capture build/parquet.ppm > build/parquet.log
	python3 -B sim/parquet.py --native build/parquet.ppm --trace build/parquet.log
	build/session/Vnds_session build/probe.nds build/save.nds build/cube.nds build/cube.ppm build/panels.nds build/touch.nds build/parquet.nds build/parquet.ppm
	build/session/Vnds_session --dsi-memory build/dsimem.nds
	build/inspect build
	python3 sim/save.py $(SIM) build/save.nds
	python3 -B sim/flash.py $(SIM) build/flash.nds
	$(SIM) build/probe.nds --probe --stalls --trace
	$(SIM) build/clock.nds --clock --stalls
	python3 sim/overload.py $(SIM) build/overload.nds
	python3 -B -c 'import sys; sys.path.insert(0,"sim"); from green import run; run("$(SIM)","build/dsimem.nds",frames=3)'
	python3 sim/green.py $(SIM) build/gxdma.nds build/loopback.nds build/sync.nds
	python3 sim/wdepth.py $(SIM) build/wdepth.nds
	python3 sim/kites.py $(SIM) build/kites.nds
	python3 sim/ribbons.py $(SIM) build/ribbons.nds
	python3 sim/regatta.py $(SIM) build/regatta.nds
	python3 sim/capacity.py $(SIM) build/capacity.nds 0x1f
	python3 sim/lid.py $(SIM) build/lid.nds
	python3 sim/mic.py $(SIM) build/mic.nds
	$(SIM) build/panels.nds --panels --capture build/panels.ppm
	$(SIM) build/touch.nds --beacon --capture build/beacon.ppm
	python3 sim/replay.py $(SIM) build/touch.nds

# Match storage, geometry and synchronous ports together. A correctly
# sized AUTO memory can still become thousands of FFs in a full board.
RAM_CHECK = select -assert-count $(2) $(1)/t:$$mem_v2 $(1)/a:ramstyle=$(3)*no_rw_check %i \
	$(1)/r:WIDTH=$(4) %i $(1)/r:SIZE=$(5) %i \
	$(1)/r:RD_PORTS=1 %i $(1)/r:WR_PORTS=1 %i $(1)/r:RD_CLK_ENABLE>0 %i $(1)/r:WR_CLK_ENABLE>0 %i;

# Count memory definitions separately from their instances. Four raster
# rows share one module and the 36 VRAM lanes share eight parameter sets.
# Yosys folds the cache FIFO's registered read pointer into its RAM port.
MEM_CHECKS := select -assert-count 1 nds_backing/t:$$mem_v2; \
	$(call RAM_CHECK,nds_backing,1,M20K,145,512) \
	$(call RAM_CHECK,nds_card_backup,1,MLAB,8,256) \
	select -assert-none nds_video_gx/t:$$mem_v2; \
	select -assert-count 3 nds_video_cache/t:$$mem_v2; \
	$(call RAM_CHECK,nds_video_cache,1,M20K,380,512) \
	$(call RAM_CHECK,nds_video_cache,1,MLAB,25,512) \
	$(call RAM_CHECK,nds_video_cache,1,MLAB,20,32) \
	$(call RAM_CHECK,nds_video_matrix,1,MLAB,64,512) \
	select -assert-count 3 nds_video_fx_order/t:$$mem_v2; \
	$(call RAM_CHECK,nds_video_fx_order,3,M20K,38,2048) \
	$(call RAM_CHECK,nds_video_palette,1,MLAB,32,256) \
	select -assert-count 36 *nds_video_bank*/t:*nds_video_bank_ram*; \
	select -assert-count 8 *nds_video_bank_ram*/t:$$mem_v2; \
	$(call RAM_CHECK,nds_video_raster,1,M20K,20,1024) \
	select -assert-count 4 nds_video_raster/t:nds_video_raster_row; \
	select -assert-count 1 nds_video_raster_row/t:$$mem_v2; \
	$(call RAM_CHECK,nds_video_raster_row,1,MLAB,59,256) \
	select -assert-none nds_video_texture/t:$$div nds_video_texture/t:$$mod; \
	select -assert-count 1 nds_video_texture/t:$$mem_v2; \
	$(call RAM_CHECK,nds_video_texture,1,MLAB,46,16) \
	select -assert-count 1 nds_video_palette/t:$$mem_v2; \
	select -assert-count 2 *nds_video_engine*/t:nds_video_palette; \
	select -assert-count 6 *nds_video_obj*/t:$$mem_v2; \
	select -assert-count 1 nds_video_fifo/t:$$mem_v2; \
	$(call RAM_CHECK,nds_video_fifo,1,MLAB,40,256) \
	select -assert-count 12 nds_video_matrix/t:*nds_video_matrix_ram*; \
	select -assert-count 2 *nds_video_matrix_ram*/t:$$mem_v2 *nds_video_matrix_ram*/a:ramstyle=MLAB*no_rw_check %i \
		*nds_video_matrix_ram*/r:RD_PORTS=1 %i *nds_video_matrix_ram*/r:WR_PORTS=1 %i \
		*nds_video_matrix_ram*/r:RD_CLK_ENABLE>0 %i; \
	select -assert-count 1 nds_video_matrix/t:$$mem_v2 nds_video_matrix/a:ramstyle=MLAB*no_rw_check %i nds_video_matrix/r:WIDTH=32 %i nds_video_matrix/r:SIZE=64 %i; \
	select -assert-count 3 nds_wifi/t:$$mem_v2; \
	$(call RAM_CHECK,nds_wifi,2,M20K,16,2048) \
	select -assert-count 2 nds_tcm/t:$$mem_v2; \
	select -assert-count 2 nds_ipc/t:$$mem_v2; \
	select -assert-min 26 *nds_video*/t:$$mem_v2;

# Look through sign extension. One-bit array indexing in the matrix
# frontend can otherwise pass all memory and connectivity checks.
DOT_CHECK := wreduce nds_video_matrix; select -assert-count 4 nds_video_matrix/t:$$mul \
	nds_video_matrix/r:A_WIDTH=32 %i nds_video_matrix/r:B_WIDTH=32 %i \
	nds_video_matrix/r:A_SIGNED=1 %i nds_video_matrix/r:B_SIGNED=1 %i;

synth: build/fes_hps_ddr_guard.v
	$(YOSYS) -Q -p 'read_verilog -sv $(SHARED_INCLUDE) $(GUARD_RESET) $(SESSION); hierarchy -check -top nds_session; proc; opt; memory -nomap; check -assert; $(MEM_CHECKS) $(DOT_CHECK) stat'

.PHONY: session-sources
session-sources: build/fes_hps_ddr_guard.v
	@printf '%s\n' $(SESSION) $(SESSION_HEADERS)

build/firmware-reset/Vnds_machine: $(RTL) $(ARM) $(LOADER_HEADER) sim/firmware_reset.cpp sim/image.h $(IMAGE_HEADERS) Makefile | build/OWNER
	$(VERILATOR) $(VFLAGS) $(SHARED_INCLUDE) --top-module nds_machine "-GFIRMWARE_RESET=1'b1" $(COMMON) --Mdir $(@D) \
		-CFLAGS "-std=c++17 -I$(RUNTIME)/src" $(RTL) $(ARM) $(abspath sim/firmware_reset.cpp)

# Original diagnostic reset pair. ROM windows are exactly 64 KiB.
.PHONY: dsi-reset-roms
dsi-reset-roms: build/reset9.rom build/emmc7.rom

build/reset9.rom: RESET_BASE = 0xffff0000
build/emmc7.rom: RESET_BASE = 0
build/reset9.rom build/emmc7.rom: build/%.rom: diagnostic/%.S | build/OWNER
	$(CROSS)as -o build/$*.o $<
	$(CROSS)ld -Ttext=$(RESET_BASE) -o build/$*.elf build/$*.o
	$(CROSS)objcopy -O binary -j .text build/$*.elf $@
	python3 -c 'from pathlib import Path; import sys; p=Path(sys.argv[1]); data=p.read_bytes(); assert 32 <= len(data) <= 65536; p.write_bytes(data.ljust(65536, bytes(1)))' "$@"
