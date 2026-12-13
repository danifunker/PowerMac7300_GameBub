#!/usr/bin/env bash
# Build and run the VRAM path's bench (tb_vram.cpp) with Verilator.
#   sim/vram/run.sh [--count N] [--seed S]
set -euo pipefail
cd "$(dirname "$0")"
obj=${OBJ_DIR:-/tmp/vram_obj}
r=../../rtl
verilator --cc --exe --build -j 8 -O2 --top-module vram_tb_top -Wno-fatal -Wno-WIDTH -Wno-lint -Wno-style \
	-CFLAGS -O1 --Mdir "$obj" vram_tb_top.sv $r/gamebub/gb_vram_port.sv $r/gamebub/gb_sdram.sv \
	"$(pwd)/tb_vram.cpp" -CFLAGS -I"$(pwd)" >/dev/null
"$obj/Vvram_tb_top" "$@"
