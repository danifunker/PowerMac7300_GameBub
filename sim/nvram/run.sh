#!/usr/bin/env bash
# The NVRAM's load and save (tb_nvram.cpp), in WSL: sim/nvram/run.sh
set -euo pipefail
cd "$(dirname "$0")"
obj=${OBJ_DIR:-$HOME/.cache/ppc7300gb/nvram}
verilator --cc --exe --build -j 4 --top-module gb_nvram -Wno-fatal -Wno-WIDTH -GIDLE=10000 --Mdir "$obj" \
	../../rtl/gamebub/gb_nvram.sv "$(pwd)/tb_nvram.cpp" >/dev/null
"$obj/Vgb_nvram"
