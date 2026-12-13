#!/usr/bin/env bash
# The full Game Bub build, in WSL (Ubuntu-24.04), with the Windows Vivado
# through scripts/wsl/vivado:
#   wsl -d Ubuntu-24.04 -u root -- bash /mnt/c/.../scripts/wsl/build.sh
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$root"
export PATH="$root/scripts/wsl:$PATH"
exec ./mill root.buildCore --target gamebub_rev4
