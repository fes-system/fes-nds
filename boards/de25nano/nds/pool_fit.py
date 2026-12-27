# SPDX-License-Identifier: GPL-3.0-or-later
"""Run the pushed DS timing or board generation experiment inside a FES Quartus pool job."""
import gzip
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys


def verify(repo, revision):
    head = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo, text=True).strip()
    if head != revision or subprocess.check_output(["git", "status", "--porcelain"], cwd=repo):
        raise ValueError(f"expected a clean checkout of {revision} in {repo}")


def fit(driver, fes, output, package):
    """Keep the original job status, including failed placement or timing."""
    job = subprocess.run([sys.executable, "-B", driver, "--fes", fes, "--internal-fit",
                          "--output", output])
    reports = output / "output_files"
    for src in (output / "sources.sha256", *reports.glob("*.summary")):
        if src.is_file():
            shutil.copyfile(src, package / src.name)
    for src in reports.glob("*.rpt"):
        with src.open("rb") as source, gzip.open(package / (src.name + ".gz"), "wb", 1) as dest:
            shutil.copyfileobj(source, dest)
    # Only report a successful run if the staged bytes still match the
    # pre-synthesis manifest, including the project and timing inputs.
    status = job.returncode
    if not status:
        status = subprocess.run(["sha256sum", "--status", "-c", "sources.sha256"],
                                cwd=output, timeout=60).returncode
        if status:
            print("Staged inputs failed source manifest verification", file=sys.stderr)
    (package / "exit-code").write_text(f"{status}\n")
    return status


def board(driver, fes, output, package, *, compile_board=False):
    """Preserve diagnostics from a generation failure without copying the vendor tree."""
    archive = Path(os.environ["FES_DE25_VENDOR_ARCHIVE"])
    command = [sys.executable, "-B", driver, "--fes", fes, "--vendor-archive", archive, "--output", output]
    if compile_board:
        command.append("--compile")
    job = subprocess.run(command)
    parent = output / "board/combined/hps"
    reports = parent / "project/output_files"
    for src in reports.glob("*.summary"):
        shutil.copyfile(src, package / src.name)
    receipts = [parent / name for name in ("inputs.json", "generation.json", "build.json", "timing.json")]
    selected = [(src, src.name) for src in (*parent.glob("*.log"), *receipts, *reports.glob("*.rpt"))]
    for query in ("setup_paths", "bridge_reset", "audio_clocks"):
        selected.extend((src, query + "-" + src.name) for src in (parent / "observations" / query).glob("*")
                        if src.suffix in (".tsv", ".rpt"))
    for src, name in selected:
        if src.is_file() and not src.is_symlink():
            with src.open("rb") as source, gzip.open(package / (name + ".gz"), "wb", 1) as target:
                shutil.copyfileobj(source, target)
    (package / "exit-code").write_text(f"{job.returncode}\n")
    return job.returncode


def main(fes_sha, nds_sha, mode="internal"):
    if mode not in ("internal", "board", "board-fit"):
        raise ValueError("expected internal, board or board-fit")
    if not all(re.fullmatch("[0-9a-f]{40}", sha) for sha in (fes_sha, nds_sha)):
        raise ValueError("use full FES and DS commit IDs")
    run = Path(os.environ["FES_QUARTUS_RUN_DIR"]).resolve()
    fes, nds, package = run / "src", run / "fes-nds", run / "package"
    if Path.cwd() != fes / "sources/misteross":
        raise ValueError("expected quartus_jobs.py remote working directory")
    for folder in (run, package, nds):
        if folder != run:
            folder.mkdir()
        with (folder / "OWNER").open("x") as owner:
            owner.write("owner: fes-nds / DE25 pool\npurpose: DS diagnostic\n"
                        "when: after collecting the characterization reports\n")
    verify(fes, fes_sha)
    subprocess.run(["git", "init", "-q"], cwd=nds, check=True)
    subprocess.run(["git", "fetch", "--depth=1", "--no-tags",
                    "https://github.com/fes-system/fes-nds.git", nds_sha],
                   cwd=nds, check=True, timeout=180, env=dict(os.environ, GIT_TERMINAL_PROMPT="0"))
    subprocess.run(["git", "checkout", "-q", "--detach", "FETCH_HEAD"], cwd=nds, check=True)
    verify(nds, nds_sha)
    (package / "revisions").write_text(f"fes {fes_sha}\nfes-nds {nds_sha}\n")

    if mode != "internal":
        return board(nds / "boards/de25nano/nds/generate.py", fes, run / "generation", package,
                     compile_board=mode == "board-fit")

    # The pool supplies FES_TOOLCHAIN_CACHE_ROOT even on hosts without Yosys on PATH.
    if not shutil.which("yosys"):
        from scripts import toolchain_cache
        request = toolchain_cache.request_from_environment(Path.cwd(), gpu_router="OFF", tool="yosys")
        binary = toolchain_cache.resolve_install(request, "yosys").binary
        os.environ["PATH"] = str(binary.parent) + os.pathsep + os.environ["PATH"]
    (package / "yosys-version").write_bytes(subprocess.check_output(["yosys", "-V"], timeout=30))
    return fit(nds / "boards/de25nano/nds/resources.py", fes, run / "fit", package)


if __name__ == "__main__":
    sys.exit(main(*sys.argv[1:]))
