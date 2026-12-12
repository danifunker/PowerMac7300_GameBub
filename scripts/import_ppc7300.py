#!/usr/bin/env python3
"""
Import the Power Macintosh 7300 machine RTL from the MiSTer core into rtl/ppc7300/.

The MiSTer repository (../MacPPC7300_MiSTer by default) stays the source of
truth for the machine itself. This script copies the files the Game Bub build
needs and applies the small number of platform patches listed in PATCHES
below. Every patch is an exact text match: if upstream changes the text a
patch targets, the import stops with an error instead of silently producing a
different design. Re-run it after pulling MiSTer changes, review the diff,
and commit.

    python3 scripts/import_ppc7300.py [--src ../MacPPC7300_MiSTer]

What goes where:
  rtl/ppc7300/      the CPU (DSPPC604) and the machine, built by Vivado
                    (every .v/.sv/.vhdl under rtl/ is picked up by the
                    framework build; any other file type there makes the
                    build crash). The file lists come from the MiSTer
                    .qip files, in their order (the packages first).
  scripts/import_ppc7300.txt
                    the MiSTer commit the RTL was imported from

Not imported: MacPPC7300.sv and sys/ (the MiSTer top and framework) and
MacPPC7300_sdram.sv (the Game Bub has its own SDRAM controller).
"""

import argparse
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

QIPS = ["rtl/DSPPC604/DSPPC604.qip", "rtl/machine/MacPPC7300_machine.qip"]


class PatchError(Exception):
    pass


def replace_once(text, old, new, what):
    n = text.count(old)
    if n != 1:
        raise PatchError(f"{what}: expected 1 match, found {n}")
    return text.replace(old, new)


def qip_files(src, qip):
    """The SystemVerilog files a MiSTer .qip lists, relative to the repo."""
    out = []
    base = Path(qip).parent
    for line in (src / qip).read_text().splitlines():
        m = re.search(r"SYSTEMVERILOG_FILE \[file join \$::quartus\(qip_path\) (\S+)\]", line)
        if m:
            out.append(base / m.group(1))
    if not out:
        raise PatchError(f"{qip}: no files found")
    return out


# --- Patches ------------------------------------------------------------------

CACHE_RAM_XILINX = """`ifdef VERILATOR
logic [127:0] ram [1 << IDXW];
always_ff @(posedge clk) begin
	q <= ram[raddr[IDXW+1:2]][32*raddr[1:0] +: 32];
	for (int s = 0; s < 4; s++)
		if (we[s]) ram[waddr][32*s +: 32] <= d[32*s +: 32];
end
`else
// Game Bub (Vivado): the asymmetric simple-dual-port RAM of UG901, a wide
// write as four narrow writes at {waddr, slot}, a narrow registered read.
// Same contents and read-during-write (old data) as MiSTer's altsyncram.
(* ram_style = "block" *) logic [31:0] ram [4 << IDXW];
always_ff @(posedge clk) begin
	for (int s = 0; s < 4; s++)
		if (we[s]) ram[{waddr, s[1:0]}] <= d[32*s +: 32];
end
always_ff @(posedge clk)
	q <= ram[raddr];
`endif
"""


def patch_cache_ram(text):
    """altsyncram (Quartus) -> an inferred asymmetric RAM (Vivado)."""
    start = text.index("`ifdef VERILATOR\n")
    end = text.index("`endif\n", start) + len("`endif\n")
    if "altsyncram" not in text[start:end]:
        raise PatchError("DSPPC604_cache_ram.sv: altsyncram block not found")
    return text[:start] + CACHE_RAM_XILINX + text[end:]


def patch_system_cpu_params(text):
    """Pass the CPU's cache and branch-predictor sizes through the system.

    The MiSTer build uses DSPPC604's defaults (a 64 KB instruction cache, a
    2048-entry BTB, a 4096-entry indirect target table). The Game Bub has
    far less block RAM left after the framework's framebuffers, so its top
    chooses smaller ones. The defaults here are DSPPC604's own, so a build
    that sets nothing gets the MiSTer machine.
    """
    text = replace_once(
        text,
        "\tparameter int unsigned SND_TRACE = 0            // 1: the codec's output frames into the trace (kind 13; needs TRACE)\n)",
        "\tparameter int unsigned SND_TRACE = 0,           // 1: the codec's output frames into the trace (kind 13; needs TRACE)\n"
        "\t// Game Bub: the CPU's sizes (DSPPC604's parameters, its defaults)\n"
        "\tparameter int          IC_IDXW  = 9,           // instruction cache sets, a power of two: 9 is 64 KB, 7 is 16 KB (the 604's)\n"
        "\tparameter int          DC_IDXW  = 7,           // data cache sets, likewise\n"
        "\tparameter int          BTB_BITS = 11,          // branch target buffer entries, a power of two\n"
        "\tparameter int          ITT_BITS = 12           // indirect target table entries, a power of two (8 to 12)\n"
        ")",
        "MacPPC7300_system.sv: parameter list")
    return replace_once(
        text,
        "DSPPC604 #(.PERF(PERF)) cpu (",
        "DSPPC604 #(.PERF(PERF), .IC_IDXW(IC_IDXW), .DC_IDXW(DC_IDXW), .BTB_BITS(BTB_BITS), .ITT_BITS(ITT_BITS)) cpu (",
        "MacPPC7300_system.sv: DSPPC604 instance")


PATCHES = {
    "DSPPC604_cache_ram.sv": patch_cache_ram,
    "MacPPC7300_system.sv": patch_system_cpu_params,
}


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--src", type=Path, default=ROOT.parent / "MacPPC7300_MiSTer")
    args = parser.parse_args()

    if not (args.src / "rtl").is_dir():
        sys.exit(f"MiSTer source not found at {args.src}")

    try:
        commit = subprocess.check_output(
            ["git", "-C", str(args.src), "rev-parse", "HEAD"], text=True).strip()
        dirty = subprocess.check_output(
            ["git", "-C", str(args.src), "status", "--porcelain", "--", "rtl"], text=True).strip()
    except (OSError, subprocess.CalledProcessError):
        commit, dirty = "unknown", ""

    dst = ROOT / "rtl" / "ppc7300"
    if dst.exists():
        shutil.rmtree(dst)
    dst.mkdir(parents=True)

    names = []
    try:
        for qip in QIPS:
            for rel in qip_files(args.src, qip):
                text = (args.src / rel).read_bytes().decode("latin-1").replace("\r\n", "\n")
                if rel.name in PATCHES:
                    text = PATCHES[rel.name](text)
                (dst / rel.name).write_bytes(text.encode("latin-1"))
                names.append(rel.name)
    except (PatchError, ValueError) as e:
        sys.exit(f"Patch failed (upstream changed?): {e}")

    missing = set(PATCHES) - set(names)
    if missing:
        sys.exit(f"Patched files not in the .qip lists: {sorted(missing)}")

    # The compile order (packages first), for scripts and the lint; not in
    # rtl/, whose non-RTL files crash the framework build.
    (ROOT / "scripts" / "import_ppc7300.txt").write_bytes((
        "rtl/ppc7300/ is imported by scripts/import_ppc7300.py - do not edit it by hand.\n"
        "Change the MiSTer source (or the patches in the script) and re-import.\n\n"
        f"source: {os.path.relpath(args.src.resolve(), ROOT)}\n"
        f"commit: {commit}{' (rtl/ had uncommitted changes)' if dirty else ''}\n\n"
        "order:\n" + "".join(f"  {n}\n" for n in names)
    ).encode())
    print(f"Imported {len(names)} files from {commit[:12]} into {dst}")


if __name__ == "__main__":
    main()
