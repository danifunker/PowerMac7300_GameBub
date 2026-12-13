#!/usr/bin/env bash
# The dock keyboard and mouse bench (tb_hid.cpp), in WSL: sim/hid/run.sh
set -euo pipefail
cd "$(dirname "$0")"
obj=${OBJ_DIR:-$HOME/.cache/ppc7300gb/hid}
verilator --cc --exe --build -j 4 --top-module gb_hid -Wno-fatal -Wno-WIDTH -GGAP=200 --Mdir "$obj" \
	../../rtl/gamebub/gb_hid.sv "$(pwd)/tb_hid.cpp" >/dev/null
"$obj/Vgb_hid"
