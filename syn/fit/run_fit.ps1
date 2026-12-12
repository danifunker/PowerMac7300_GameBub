# Run the out-of-context fit check (syn/fit/fit.tcl) with the Windows Vivado.
#
#   .\syn\fit\run_fit.ps1 <tag> <cpu_ns> <mem_ns> <impl 0|1> [NAME=VALUE ...]
#   .\syn\fit\run_fit.ps1 trim 15.0 10.0 1 IC_IDXW=7 BTB_BITS=9 ITT_BITS=9
#
# Results go to build\fit\<tag>\, the log to build\fit\<tag>.log. Set
# $env:VIVADO_BAT to choose a Vivado; otherwise the newest under C:\AMDFPGA,
# C:\AMDDesignTools or C:\Xilinx is used.
param([Parameter(ValueFromRemainingArguments = $true)] [string[]] $FitArgs)

$ErrorActionPreference = 'Stop'
$root = Resolve-Path (Join-Path $PSScriptRoot '..\..')
$bat = $env:VIVADO_BAT
if (-not $bat) {
	$bat = Get-ChildItem -Path 'C:\AMDFPGA\*\Vivado\bin\vivado.bat', 'C:\AMDDesignTools\*\Vivado\bin\vivado.bat', 'C:\Xilinx\*\Vivado\bin\vivado.bat' -ErrorAction SilentlyContinue |
		Sort-Object { [version]($_.FullName -replace '^.*\\(\d+\.\d+)\\Vivado.*$', '$1') } |
		Select-Object -Last 1 -ExpandProperty FullName
}
if (-not $bat) { throw 'No vivado.bat found; set $env:VIVADO_BAT' }

$tag = if ($FitArgs.Count -gt 0) { $FitArgs[0] } else { 'base' }
New-Item -ItemType Directory -Force (Join-Path $root 'build\fit') | Out-Null
Push-Location $root
try {
	& $bat -mode batch -nojournal -log "build\fit\$tag.log" -source syn\fit\fit.tcl -tclargs @FitArgs
} finally {
	Pop-Location
}
