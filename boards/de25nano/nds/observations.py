# SPDX-License-Identifier: GPL-3.0-or-later
"""Raw timing observations from a private copy of a completed diagnostic fit."""
from pathlib import Path
import shutil
import subprocess

HERE = Path(__file__).resolve().parent
AUDIO_MASTER = "fes_audio_pll|iopll_0_outclk0"
QUERIES = ("setup_paths", "bridge_reset", "audio_clocks")


def collect(directory, tool, scanout):
    """Keep these reports separate from the fitted database and admission receipts."""
    # The unmodified fit, including failing paths, remains available for
    # the standard timing reader. Never use these queries as waivers.
    scratch = directory / "observations"
    scratch.mkdir()
    (scratch / "OWNER").write_text("owner: fes-nds / DE25 pool\npurpose: timing queries\n"
                                   "when: after collecting the diagnostic reports\n")
    project = scratch / "project"
    shutil.copytree(directory / "project", project)
    failures = []
    for name in QUERIES:
        reports = scratch / name
        reports.mkdir()
        script = (HERE if name == "setup_paths" else scanout) / (name + ".tcl")
        extra = [AUDIO_MASTER] if name == "audio_clocks" else []
        with (directory / (name + ".log")).open("wb") as stream:
            try:
                result = subprocess.run([tool.with_name("quartus_sta"), "-t", script, project, reports, *extra],
                                        cwd=project, stdout=stream, stderr=subprocess.STDOUT, timeout=600)
                if result.returncode:
                    failures.append(name)
            except subprocess.TimeoutExpired:
                failures.append(name)
    if failures:
        raise ValueError("DS diagnostic timing queries failed for " + ", ".join(failures))
