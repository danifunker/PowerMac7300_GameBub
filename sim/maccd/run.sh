#!/usr/bin/env bash
#
# Build and run the CD bench (tb_maccd.cpp) with Verilator, for both host
# byte packings. From the repository root or anywhere:
#
#   sim/maccd/run.sh
#
set -euo pipefail
cd "$(dirname "$0")"
root=../..
obj=${OBJ_DIR:-/tmp/maccd_obj}
verilator --cc --exe --build -j 8 -O2 --top-module gb_maccd -GMOUNT_DELAY=2000 -GHD_RETRY=3000 -Wno-fatal -Wno-WIDTH -Wno-lint \
	-CFLAGS "-I$(pwd)/ref -O1" --Mdir "$obj" \
	"$root/rtl/gamebub/gb_maccd.sv" "$root/rtl/gamebub/gb_cue.sv" "$root/rtl/gamebub/gb_msf.sv" \
	"$(pwd)/tb_maccd.cpp" "$(pwd)/ref/mac_cdrom_resp.cpp" "$(pwd)/ref/mac_cdrom_play.cpp" >/dev/null
"$obj/Vgb_maccd"
"$obj/Vgb_maccd" +be
