#!/usr/bin/env bash
# The VRAM path's bench with the 7300's layout (sim/vram/run.sh's, swapped):
# the VRAM on chip 0, the CPU's RAM on chip 1. Seeds 1-3, or the arguments.
set -euo pipefail
cd "$(dirname "$0")"
r=../../rtl
obj=${OBJ_DIR:-$HOME/.cache/ppc7300gb/vramswap}
verilator --cc --exe --build -j 8 -O2 --top-module vram_tb_top -GVBASE=0 -Wno-fatal -Wno-WIDTH -Wno-lint -Wno-style \
	-CFLAGS -O1 --Mdir "$obj" vram_tb_top.sv $r/gamebub/gb_vram_port.sv $r/gamebub/gb_sdram.sv \
	"$(pwd)/tb_vram.cpp" -CFLAGS -I"$(pwd)" >/dev/null
for s in ${SEEDS:-1 2 3}; do "$obj/Vvram_tb_top" --swap --seed "$s" | tail -2; done
