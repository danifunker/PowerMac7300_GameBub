#!/usr/bin/env bash
#
# Verilator lint of the whole core (the Game Bub top and the imported
# machine), no Vivado needed. From the Mac LC port's scripts/lint.sh.
#
#   scripts/lint.sh            # errors, and warnings in rtl/gamebub/
#   scripts/lint.sh --all      # every warning, the imported MiSTer RTL's too
#
# The Xilinx primitives come from sim/xilinx_stubs.v. The machine's files go
# in the import's order (its packages first), then rtl/gamebub/.
set -euo pipefail
cd "$(dirname "$0")/.."

files=(sim/xilinx_stubs.v)
while IFS= read -r f; do files+=("rtl/ppc7300/$f"); done < <(sed -n '/^order:/,$p' scripts/import_ppc7300.txt | tail -n +2 | tr -d ' \r')
while IFS= read -r f; do files+=("$f"); done < <(find rtl/gamebub -name '*.v' -o -name '*.sv' | sort)

# The imported MiSTer RTL is lint-noisy by design (Quartus-era idioms); keep
# the categories that matter for the platform layer.
waivers=(-Wno-WIDTH -Wno-UNUSED -Wno-PINCONNECTEMPTY -Wno-DECLFILENAME
         -Wno-CASEINCOMPLETE -Wno-UNDRIVEN -Wno-SYNCASYNCNET -Wno-MULTIDRIVEN
         -Wno-BLKSEQ -Wno-PINMISSING -Wno-UNOPTFLAT -Wno-GENUNNAMED -Wno-VARHIDDEN
         -Wno-IMPORTSTAR -Wno-LATCH -Wno-COMBDLY -Wno-CASEOVERLAP -Wno-ASCRANGE
         -Wno-SYMRSVDWORD)

log=$(mktemp)
set +e
verilator --lint-only --timing -Wall -Wno-fatal "${waivers[@]}" \
	--top-module ppc7300_gamebub "${files[@]}" >"$log" 2>&1
status=$?
set -e

if [[ "${1:-}" == "--all" ]]; then
	cat "$log"
else
	grep -E -A4 '^%Error' "$log" || true
	grep -E -A3 '^%Warning' "$log" | grep -E -A3 'rtl/gamebub/' || true
fi
errors=$(grep -c '^%Error' "$log" || true)
echo "lint: ${errors} error(s) (verilator exit ${status})"
rm -f "$log"
