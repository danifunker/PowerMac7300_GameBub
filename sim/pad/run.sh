#!/usr/bin/env bash
# Build and run the pad bench (tb_pad.cpp) with Verilator.
set -euo pipefail
cd "$(dirname "$0")"
obj=${OBJ_DIR:-/tmp/pad_obj}
verilator --cc --exe --build -j 4 --top-module gb_pad -GHOLD_CLKS=100 -GRAMP_SH=4 -Wno-fatal -Wno-WIDTH \
	--Mdir "$obj" ../../rtl/gamebub/gb_pad.sv "$(pwd)/tb_pad.cpp" >/dev/null
"$obj/Vgb_pad"
