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
// Game Bub (Vivado). Xilinx block RAM has no 128-bit write port: a 128-bit
// row costs two RAMB36 (or four RAMB18) whatever the depth up to 512, so
// below 256 sets the RAM is LUT RAM, from 256 sets block RAM. Both read the
// old data when the row read is being written, as MiSTer's altsyncram.
if (IDXW < 8) begin : lut
	// four word-wide RAMs, one per slot, read asynchronously and the word
	// picked before the register: q is a register, as in the altsyncram
	wire [31:0] rd [4];
	for (genvar s = 0; s < 4; s++) begin : slot
		(* ram_style = "distributed" *) logic [31:0] m [1 << IDXW];
		always_ff @(posedge clk)
			if (we[s]) m[waddr] <= d[32*s +: 32];
		assign rd[s] = m[raddr[IDXW+1:2]];
	end
	always_ff @(posedge clk)
		q <= rd[raddr[1:0]];
end
else begin : bram
	// one 128-bit row a set, a word-wide write enable each slot; the row is
	// read and its word picked after the RAM (a LUT behind the block RAM)
	(* ram_style = "block" *) logic [127:0] m [1 << IDXW];
	logic [127:0] row_q;
	logic [1:0]   slot_q;
	always_ff @(posedge clk) begin
		for (int s = 0; s < 4; s++)
			if (we[s]) m[waddr][32*s +: 32] <= d[32*s +: 32];
	end
	always_ff @(posedge clk) begin
		row_q  <= m[raddr[IDXW+1:2]];
		slot_q <= raddr[1:0];
	end
	assign q = row_q[32*slot_q +: 32];
end
`endif
"""


def patch_cache_ram(text):
    """altsyncram (Quartus) -> an inferred RAM (Vivado): LUT RAM or block RAM."""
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


def patch_cache_tags(text):
    """The tag RAM as one flat RAM per way.

    Vivado does not infer a RAM from a two-dimensional array of structs
    ([WAYS][SETS] of tag_t) and builds it from registers (11,264 of them at
    128 sets). One packed-vector array per way is the same RAM.
    """
    text = replace_once(
        text,
        '(* ramstyle = "no_rw_check" *) tag_t tag_mem [WAYS][SETS];\n',
        "// (Game Bub: the tag RAMs are one flat array per way, in the generate below)\n",
        "DSPPC604_cache.sv: tag_mem declaration")
    return replace_once(
        text,
        "always_ff @(posedge clk) begin\n"
        "\tfor (int w = 0; w < WAYS; w++) begin\n"
        "\t\ttag_ram_q[w] <= tag_mem[w][rd_idx];\n"
        "\t\tif (tag_we[w]) tag_mem[w][wr_idx] <= tag_wd;\n"
        "\tend\n"
        "end\n",
        "for (genvar tw = 0; tw < WAYS; tw++) begin : tagway\n"
        "\t(* ramstyle = \"no_rw_check\" *) logic [$bits(tag_t)-1:0] tag_mem [SETS];\n"
        "\talways_ff @(posedge clk) begin\n"
        "\t\ttag_ram_q[tw] <= tag_mem[rd_idx];\n"
        "\t\tif (tag_we[tw]) tag_mem[wr_idx] <= tag_wd;\n"
        "\tend\n"
        "end\n",
        "DSPPC604_cache.sv: tag RAM process")


def patch_btb_meta(text):
    """The BTB's metadata RAMs as packed vectors.

    Vivado builds an array of structs from registers (12,288 each at 256
    sets); a packed vector of the struct's width is the same RAM, and the
    assignments to and from btb_meta_t are between packed types.
    """
    return replace_once(
        text,
        '(* ramstyle = "no_rw_check" *) btb_meta_t btb_meta0 [BTB_SETS], btb_meta1 [BTB_SETS];\n',
        '(* ramstyle = "no_rw_check" *) logic [$bits(btb_meta_t)-1:0] btb_meta0 [BTB_SETS], btb_meta1 [BTB_SETS];\n',
        "DSPPC604.sv: btb_meta declaration")


PATCHES = {
    "DSPPC604_cache_ram.sv": patch_cache_ram,
    "DSPPC604_cache.sv": patch_cache_tags,
    "DSPPC604.sv": patch_btb_meta,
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
