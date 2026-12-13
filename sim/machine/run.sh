#!/usr/bin/env bash
# The machine bench, in WSL: builds dingusppc's reference (ref/), Main's CD
# layer (maincd/) and the bench, then runs it with the arguments given, in
# lockstep unless --no-lockstep (core_main.cpp's usage lists the options).
#
#   wsl -d Ubuntu -- bash /mnt/c/.../sim/machine/run.sh --rom ROM [--hd IMAGE] --max-instr N ...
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
make -s -C "$here" BUILD="$cache/verilator" REF_LIB="$cache/dingusref/libdingusref.a" \
	MAINCD_LIB="$cache/maincd/libmaincd.a" MAIN_MISTER="$main"
args=("$@")
lock=(--lockstep)
for a in "${args[@]}"; do [[ "$a" == --no-lockstep ]] && lock=(); done
filtered=()
for a in "${args[@]}"; do [[ "$a" != --no-lockstep ]] && filtered+=("$a"); done
exec "$cache/verilator/machine_ref/machine_tb" --machine "${lock[@]}" "${filtered[@]}"
