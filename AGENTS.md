# Working in fes-nds

Follow [the FES rulebook](https://github.com/fes-system/fes/blob/main/AGENTS.md#pr-workflow-lanes-merge-gate-review-stacks-hil-ops)
for lanes, review, merge gates and authority. The PR base here is main.
Complete a clean `@codex review` cycle before marking a PR ready and
handing it to `lane:lander`. Record the checks and open work in the handoff.

Run `make -C cores/fes-nds test diagnostic synth board-guest` for the
standalone checks. In an [assembled tree](https://github.com/fes-system/fes/blob/main/docs/native-core-repos.md),
run `make -C sources/misteross sim-fes-nds sim-fes-nds-native`.
Hardware testing is due at the distribution pin.

Keep the machine in this family and reusable processors in FES's fes-common.
Use public hardware documentation and original diagnostics. Keep Nintendo
code, firmware, logos, commercial games and data extracted from them out of
this repository.
