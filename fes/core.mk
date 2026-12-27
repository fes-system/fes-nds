# SPDX-License-Identifier: GPL-3.0-or-later
.PHONY: sim-fes-nds
sim-fes-nds:
	$(MAKE) -C cores/fes-nds FES_ROOT="$(abspath ../..)" test diagnostic synth board-guest

.PHONY: sim-fes-nds-native
sim-fes-nds-native:
	python3 -B boards/de25nano/nds/test_native.py "$(abspath ../..)" cores/fes-nds
