#!/usr/bin/env bash
# gb_pad's D-pad pointer (DPAD_POINTER): its speeds and acceleration
set -euo pipefail
cd "$(dirname "$0")"
obj=${OBJ_DIR:-$HOME/.cache/ppc7300gb/pad}
verilator --cc --exe --build -j 4 --top-module gb_pad -Wno-fatal -Wno-WIDTH -GDPAD_POINTER=1 -GRAMP_SH=4 -GHOLD_CLKS=10 --Mdir "$obj" \
	../../rtl/gamebub/gb_pad.sv "$(pwd)/tb_pad.cpp" >/dev/null
"$obj/Vgb_pad"
