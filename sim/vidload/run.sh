#!/usr/bin/env bash
# Build the load bench for both memories, then run it (tb_vidload.cpp):
#   sim/vidload/run.sh [args]        one run on the Game Bub's memory (--mister: MiSTer's)
#   sim/vidload/run.sh --table       the table of scenarios on both
set -euo pipefail
cd "$(dirname "$0")"
obj=${OBJ_DIR:-/tmp/vidload_obj}
r=../../rtl
for m in 0 1; do
	verilator --cc --exe --build -j 8 -O2 --top-module vidload_top -GMISTER=$m -GPRI_READ=${PRI_READ:-0} -GMAXR=${MAXR:-4} -GMAXW=${MAXW:-4} -Wno-fatal -Wno-WIDTH -Wno-lint -Wno-style \
		-CFLAGS -O1 --Mdir "$obj$m" vidload_top.sv $r/pippin/Pippin_taosvideo.sv $r/gamebub/gb_vram_port.sv \
		$r/gamebub/gb_sdram.sv "$(pwd)/tb_vidload.cpp" >/dev/null
done
if [ "${1:-}" = "--table" ]; then
	shift
	for bpp in 8 16; do
		for s in "--mr" "--vw" "--vcopy" "--copy" "--copy --work 40"; do
			"${obj}0/Vvidload_top" --bpp $bpp $s "$@"
			"${obj}1/Vvidload_top" --mister --bpp $bpp $s "$@"
		done
	done
	exit 0
fi
m=0; for a in "$@"; do [ "$a" = "--mister" ] && m=1; done
"$obj$m/Vvidload_top" "$@"
