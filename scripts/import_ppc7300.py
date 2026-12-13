#!/usr/bin/env python3
"""
Import the Power Macintosh 7300 machine and the PowerPC 603 into rtl/ppc7300/.

The Game Bub's 7300 is the 7300's machine around a 603 at 75 MHz (a 603 is
what the Game Bub's FPGA can run at a real machine's clock; the real 7300's
604e at 166-200 MHz is out of reach). Two MiSTer repositories stay the
sources of truth:

  ../MacPPC7300_MiSTer     the machine (rtl/machine, MacPPC7300_*)
  ../BandaiPippin_MiSTer   the CPU (rtl/DSPPC603), the Pippin's 603

This script copies the files the Game Bub build needs and applies the small
number of platform patches listed in PATCHES below. Every patch is an exact
text match: if upstream changes the text a patch targets, the import stops
with an error instead of silently producing a different design. Re-run it
after pulling MiSTer changes, review the diff, and commit.

    python3 scripts/import_ppc7300.py [--src ../MacPPC7300_MiSTer] [--cpu-src ../BandaiPippin_MiSTer]

What goes where:
  rtl/ppc7300/      the CPU (DSPPC603) and the machine, built by Vivado
                    (every .v/.sv/.vhdl under rtl/ is picked up by the
                    framework build; any other file type there makes the
                    build crash). The file lists come from the MiSTer
                    .qip files, in their order (the packages first).
  scripts/import_ppc7300.txt
                    the MiSTer commits the RTL was imported from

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

CPU_QIP  = "rtl/DSPPC603/DSPPC603.qip"
MACH_QIP = "rtl/machine/MacPPC7300_machine.qip"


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
        raise PatchError("DSPPC603_cache_ram.sv: altsyncram block not found")
    return text[:start] + CACHE_RAM_XILINX + text[end:]


def patch_system(text):
    """The 603 in the 604's place, and its sizes passed through the system.

    The 7300's system wrapper holds a DSPPC604; the 603 (DSPPC603, the
    Pippin core's) has the same ports plus two debug ones, tied off here:
    dbg_dense (its dense sampling window) and dbg_capflags (its instruction
    capture, off). Every DSPPC604_ name becomes DSPPC603_ (the clock
    crossings, DSPPC603_memcdc, are the same module).

    The CPU's cache and branch-predictor sizes are passed through, as the
    Pippin port does: the Game Bub has far less block RAM than the MiSTer.
    The defaults are DSPPC603's own.
    """
    text = replace_once(
        text,
        "\tparameter int unsigned SND_TRACE = 0            // 1: the codec's output frames into the trace (kind 13; needs TRACE)\n)",
        "\tparameter int unsigned SND_TRACE = 0,           // 1: the codec's output frames into the trace (kind 13; needs TRACE)\n"
        "\t// Game Bub: the CPU's sizes (DSPPC603's parameters, its defaults)\n"
        "\tparameter int          IC_IDXW  = 7,           // instruction cache sets, a power of two: 7 is the 603's 8 KB (two ways)\n"
        "\tparameter int          DC_IDXW  = 7,           // data cache sets, likewise\n"
        "\tparameter int          BTB_BITS = 11,          // branch target buffer entries, a power of two\n"
        "\tparameter int          ITT_BITS = 12           // indirect target table entries, a power of two (8 to 12)\n"
        ")",
        "MacPPC7300_system.sv: parameter list")
    text = replace_once(
        text,
        "DSPPC604 #(.PERF(PERF)) cpu (",
        "DSPPC603 #(.PERF(PERF), .IC_IDXW(IC_IDXW), .DC_IDXW(DC_IDXW), .BTB_BITS(BTB_BITS), .ITT_BITS(ITT_BITS)) cpu (",
        "MacPPC7300_system.sv: DSPPC604 instance")
    text = replace_once(
        text,
        ".perf_cnt, .dbg_ev(cpu_dbg_ev), .dbg_rec(cpu_dbg_rec)\n",
        ".perf_cnt, .dbg_dense(1'b0), .dbg_ev(cpu_dbg_ev), .dbg_rec(cpu_dbg_rec),\n"
        "\t/* verilator lint_off PINCONNECTEMPTY */\n"
        "\t.dbg_capflags()                         // (Game Bub: the 603's instruction capture is off)\n"
        "\t/* verilator lint_on PINCONNECTEMPTY */\n",
        "MacPPC7300_system.sv: the CPU's debug ports")
    return text.replace("DSPPC604", "DSPPC603")


def patch_cache_tags(text):
    """The tag RAM as one flat RAM per way.

    Vivado does not infer a RAM from a two-dimensional array of structs
    ([WAYS][SETS] of tag_t) and builds it from registers (11,264 of them at
    128 sets). One packed-vector array per way is the same RAM.

    The 75 MHz build (2026-12-13): in LUT RAM, read into the register
    tag_ram_q as the data RAMs are, not in block RAM. A block RAM's 2.45 ns
    from clock to data stood in front of every tag compare: the hit, the
    load's data into WB, the memory unit's and the MMU's next state (-0.36
    to -0.75 ns at 75 MHz). Its contents and its read timing are the same.
    """
    text = replace_once(
        text,
        '(* ramstyle = "no_rw_check" *) tag_t tag_mem [WAYS][SETS];\n',
        "// (Game Bub: the tag RAMs are one flat array per way, in the generate below)\n",
        "DSPPC603_cache.sv: tag_mem declaration")
    return replace_once(
        text,
        "always_ff @(posedge clk) begin\n"
        "\tfor (int w = 0; w < WAYS; w++) begin\n"
        "\t\ttag_ram_q[w] <= tag_mem[w][rd_idx];\n"
        "\t\tif (tag_we[w]) tag_mem[w][wr_idx] <= tag_wd;\n"
        "\tend\n"
        "end\n",
        "for (genvar tw = 0; tw < WAYS; tw++) begin : tagway\n"
        "\t(* ramstyle = \"no_rw_check\", ram_style = \"distributed\" *) logic [$bits(tag_t)-1:0] tag_mem [SETS];\n"
        "\talways_ff @(posedge clk) begin\n"
        "\t\ttag_ram_q[tw] <= tag_mem[rd_idx];\n"
        "\t\tif (tag_we[tw]) tag_mem[wr_idx] <= tag_wd;\n"
        "\tend\n"
        "end\n",
        "DSPPC603_cache.sv: tag RAM process")


def patch_cache_icbi(text):
    """icbi's invalidate raised from S_ICBI only, a clock after S_LOOK.

    In S_LOOK the request came from the end of a priority chain behind the
    tag compare (the hit), and went on to the instruction cache's snoop
    request, which picks the read address of every one of its LUT RAMs (a
    fanout of 1,060): -0.75 ns at 75 MHz, the worst path of the build. The
    cache goes to S_ICBI next anyway and raises it there; an icbi takes a
    clock longer.
    """
    return replace_once(
        text,
        "\t\telse if (k_icbi) inv_req = 1'b1;                 // -> S_ICBI\n",
        "\t\telse if (k_icbi) ;                                // -> S_ICBI (Game Bub: the request from there, a clock later)\n",
        "DSPPC603_cache.sv: icbi in S_LOOK")


def patch_cache(text):
    return patch_cache_icbi(patch_cache_tags(text))


def patch_btb_meta(text):
    """The BTB's metadata RAMs as packed vectors.

    Vivado builds an array of structs from registers (12,288 each at 256
    sets); a packed vector of the struct's width is the same RAM, and the
    assignments to and from btb_meta_t are between packed types.
    """
    text = replace_once(
        text,
        '(* ramstyle = "no_rw_check" *) btb_meta_t btb_meta0 [BTB_SETS], btb_meta1 [BTB_SETS];\n',
        '(* ramstyle = "no_rw_check" *) logic [$bits(btb_meta_t)-1:0] btb_meta0 [BTB_SETS], btb_meta1 [BTB_SETS];\n',
        "DSPPC603.sv: btb_meta declaration")
    return patch_btb_write_late(text)


def patch_btb_write_late(text):
    """The BTB's writes a clock after EX decides them.

    The write's enable and its entry's valid bit come from EX's commit (ex_final,
    behind the instruction leaving EX, a fanout of 122) and went into the BTB's
    LUT RAMs in the same clock: -0.23 ns at 75 MHz. Registered, they are
    written a clock later; the forwarding of a write to the row being read
    compares the registered index. A fetch in that clock may still see the
    old entry, which EX checks as it checks any prediction (and a folded
    branch's entry carries the fold epoch, so an icbi still retires it).
    """
    text = replace_once(
        text,
        "// Whether the row read at this edge is the row written: the candidates\n",
        "// Game Bub: the write a clock after EX decides it (import_ppc7300.py, patch_btb_write_late)\n"
        "logic                    btb_wr_meta_d, btb_wway_d, btb_wtgt_d;\n"
        "logic [BTB_SET_BITS-1:0] btb_widx_d;\n"
        "btb_meta_t               btb_new_meta_d;\n"
        "logic [29:0]             btb_wtgt_data_d;\n"
        "always_ff @(posedge clk) begin\n"
        "\tbtb_wr_meta_d   <= btb_wr_meta & ~reset;\n"
        "\tbtb_wtgt_d      <= btb_we & btb_wtgt & ~reset;\n"
        "\tbtb_wway_d      <= btb_wway;\n"
        "\tbtb_widx_d      <= btb_widx;\n"
        "\tbtb_new_meta_d  <= btb_new_meta;\n"
        "\tbtb_wtgt_data_d <= btb_wtgt_data;\n"
        "end\n\n"
        "// Whether the row read at this edge is the row written: the candidates\n",
        "DSPPC603.sv: before the BTB's write compare")
    for w in ("btb_write_current = (btb_widx == btb_idx)", "btb_write_next = (btb_widx == btb_next_idx)",
              "btb_write_tgt = (btb_widx == btb_tgt_idx)", "btb_write_seq = (btb_widx == btb_seq_idx)"):
        text = replace_once(text, w, w.replace("(btb_widx ==", "(btb_widx_d =="), "DSPPC603.sv: " + w)
    return replace_once(
        text,
        "\tbtb_forward0 <= btb_wr_meta & ~btb_wway & btb_write_read & ~reset;\n"
        "\tbtb_forward1 <= btb_wr_meta & btb_wway & btb_write_read & ~reset;\n"
        "\tbtb_write_meta <= btb_new_meta;\n"
        "\tif (btb_sweep) begin\n"
        "\t\tbtb_meta0[btb_sweep_idx] <= '0;\n"
        "\t\tbtb_meta1[btb_sweep_idx] <= '0;\n"
        "\tend\n"
        "\telse begin\n"
        "\t\tif (btb_wr_meta & ~btb_wway) btb_meta0[btb_widx] <= btb_new_meta;\n"
        "\t\tif (btb_wr_meta & btb_wway) btb_meta1[btb_widx] <= btb_new_meta;\n"
        "\tend\n"
        "\tif (btb_we & btb_wtgt & ~btb_wway) btb_target0[btb_widx] <= btb_wtgt_data;\n"
        "\tif (btb_we & btb_wtgt & btb_wway) btb_target1[btb_widx] <= btb_wtgt_data;\n",
        "\tbtb_forward0 <= btb_wr_meta_d & ~btb_wway_d & btb_write_read & ~reset;\n"
        "\tbtb_forward1 <= btb_wr_meta_d & btb_wway_d & btb_write_read & ~reset;\n"
        "\tbtb_write_meta <= btb_new_meta_d;\n"
        "\tif (btb_sweep) begin\n"
        "\t\tbtb_meta0[btb_sweep_idx] <= '0;\n"
        "\t\tbtb_meta1[btb_sweep_idx] <= '0;\n"
        "\tend\n"
        "\telse begin\n"
        "\t\tif (btb_wr_meta_d & ~btb_wway_d) btb_meta0[btb_widx_d] <= btb_new_meta_d;\n"
        "\t\tif (btb_wr_meta_d & btb_wway_d) btb_meta1[btb_widx_d] <= btb_new_meta_d;\n"
        "\tend\n"
        "\tif (btb_wtgt_d & ~btb_wway_d) btb_target0[btb_widx_d] <= btb_wtgt_data_d;\n"
        "\tif (btb_wtgt_d & btb_wway_d) btb_target1[btb_widx_d] <= btb_wtgt_data_d;\n",
        "DSPPC603.sv: the BTB's writes")


def patch_fpu_sticky(text):
    """The divider's sticky bit compared beside its last subtraction.

    r_sticky was (d_next_b != 0): the second radix-4 step's remainder, behind
    its subtraction's carry chain, then a 53-bit OR (34 logic levels, -0.17 ns
    at 75 MHz). A candidate's low 53 bits are zero exactly when the
    subtraction's operands agree there, so each candidate's test is an
    equality of d_r4_b with what it subtracts, made beside the subtraction;
    the step's own choice picks one. The same value (checked on 5 million
    operand pairs, 187,000 with a zero remainder).
    """
    text = replace_once(
        text,
        "wire [56:0] d_quo_next = {d_quo[52:0], d_digit, d_digit_b};\n",
        "wire [56:0] d_quo_next = {d_quo[52:0], d_digit, d_digit_b};\n"
        "// Game Bub: d_next_b != 0, each candidate's as an equality beside its subtraction (patch_fpu_sticky)\n"
        "wire        d_nz_b = ~d_t3_b[55] ? (d_r4_b[52:0] != d_three[52:0]) :\n"
        "                     ~d_t2_b[55] ? (d_r4_b[52:0] != {mz[51:0], 1'b0}) :\n"
        "                     ~d_t1_b[55] ? (d_r4_b[52:0] != mz) : (d_r4_b[52:0] != 53'd0);\n",
        "DSPPC603_fpu.sv: d_quo_next")
    return replace_once(
        text,
        "\t\t\tr_sticky <= (d_next_b != 53'd0);\n",
        "\t\t\tr_sticky <= d_nz_b;\n",
        "DSPPC603_fpu.sv: the division's sticky bit")


PATCHES = {
    "DSPPC603_fpu.sv": patch_fpu_sticky,
    "DSPPC603_cache_ram.sv": patch_cache_ram,
    "DSPPC603_cache.sv": patch_cache,
    "DSPPC603.sv": patch_btb_meta,
    "MacPPC7300_system.sv": patch_system,
}


def git_rev(src):
    try:
        commit = subprocess.check_output(
            ["git", "-C", str(src), "rev-parse", "HEAD"], text=True).strip()
        dirty = subprocess.check_output(
            ["git", "-C", str(src), "status", "--porcelain", "--", "rtl"], text=True).strip()
    except (OSError, subprocess.CalledProcessError):
        commit, dirty = "unknown", ""
    return commit + (" (rtl/ had uncommitted changes)" if dirty else "")


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--src", type=Path, default=ROOT.parent / "MacPPC7300_MiSTer")
    parser.add_argument("--cpu-src", type=Path, default=ROOT.parent / "BandaiPippin_MiSTer")
    args = parser.parse_args()

    for s in (args.src, args.cpu_src):
        if not (s / "rtl").is_dir():
            sys.exit(f"MiSTer source not found at {s}")

    dst = ROOT / "rtl" / "ppc7300"
    # the folder's files replaced (not the folder: a shell may be in it)
    dst.mkdir(parents=True, exist_ok=True)
    for old in dst.iterdir():
        if old.is_file():
            old.unlink()

    names = []
    try:
        files = [(args.cpu_src, rel) for rel in qip_files(args.cpu_src, CPU_QIP)] + \
                [(args.src, rel) for rel in qip_files(args.src, MACH_QIP)]
        for src, rel in files:
            text = (src / rel).read_bytes().decode("latin-1").replace("\r\n", "\n")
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
        "Change the MiSTer sources (or the patches in the script) and re-import.\n\n"
        f"machine: {os.path.relpath(args.src.resolve(), ROOT)} {git_rev(args.src)}\n"
        f"cpu:     {os.path.relpath(args.cpu_src.resolve(), ROOT)} {git_rev(args.cpu_src)}\n\n"
        "order:\n" + "".join(f"  {n}\n" for n in names)
    ).encode())
    print(f"Imported {len(names)} files into {dst}")


if __name__ == "__main__":
    main()
