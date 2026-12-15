#!/usr/bin/env bash
# MacPPC7300_cdaudio's ring of 16 frames (import_ppc7300.py, patch_cdaudio_ring):
# frames played in order through the card's stalls, a seek, a stop
set -euo pipefail
cd "$(dirname "$0")"
obj=${OBJ_DIR:-$HOME/.cache/ppc7300gb/cdaudio}
verilator --cc --exe --build -j 4 -O2 --top-module MacPPC7300_cdaudio -Wno-fatal -Wno-WIDTH -GCLK_HZ=75000000 --Mdir "$obj" \
	../../rtl/ppc7300/MacPPC7300_cdaudio.sv "$(pwd)/tb_cdaudio.cpp" >/dev/null
"$obj/VMacPPC7300_cdaudio"
