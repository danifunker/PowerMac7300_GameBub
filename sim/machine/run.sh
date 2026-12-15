#!/usr/bin/env bash
# The machine bench, in WSL: builds dingusppc's reference (ref/), Main's CD
# layer (maincd/) and the bench, then runs it with the arguments given, in
# lockstep unless --no-lockstep (core_main.cpp's usage lists the options).
#
#   wsl -d Ubuntu -- bash /mnt/c/.../sim/machine/run.sh --rom ROM [--disk0 IMAGE] --max-instr N ...
#   GBVID=1 ...: the Game Bub's VRAM path (gb_vram_port, gb_sdram, the chip model) in place of DDR3
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"
cache="${PPC7300_CACHE:-$HOME/.cache/ppc7300gb}"
dingus="${DINGUS:-$root/../dingusppc}"
main="${MAIN_MISTER:-$root/../Main_MiSTer}"
mkdir -p "$cache"
export TMPDIR="$cache/tmp"; mkdir -p "$TMPDIR"
make -s -C "$here/ref" BUILD="$cache/dingusref" DINGUS="$dingus" >/dev/null
make -s -C "$here/maincd" MAIN_MISTER="$main" BUILD="$cache/maincd" "$cache/maincd/libmaincd.a" >/dev/null
target=all; bin="$cache/verilator/machine_ref/machine_tb"
if [[ "${GBVID:-0}" == 1 ]]; then target=gbvid; bin="$cache/verilator/gbvid/machine_tb"; fi
if [[ "${GBMEM:-0}" == 1 ]]; then target=gbmem; bin="$cache/verilator/gbmem/machine_tb"; fi
if [[ "${GBCD:-0}" == 1 ]]; then target=gbcd; bin="$cache/verilator/gbcd/machine_tb"; fi
make -s -C "$here" BUILD="$cache/verilator" REF_LIB="$cache/dingusref/libdingusref.a" \
	MAINCD_LIB="$cache/maincd/libmaincd.a" MAIN_MISTER="$main" $target
args=("$@")
lock=(--lockstep)
for a in "${args[@]}"; do [[ "$a" == --no-lockstep ]] && lock=(); done
filtered=()
for a in "${args[@]}"; do [[ "$a" != --no-lockstep ]] && filtered+=("$a"); done
exec "$bin" --machine "${lock[@]}" "${filtered[@]}"
