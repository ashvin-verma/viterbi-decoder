# Out-of-context Vivado run of one module (see ooc.tcl). From PowerShell, not
# Git Bash: under Git Bash's environment Vivado's synthesis fails to source
# its own scripts.
#   run_ooc.ps1 -Tag core_a2 -Top ooc_hsv_core -Period 2.576 -Generics "ARCH=2" -Files rtl/hsv_prim.v,...
# Files are relative to fpga/hs. Results in D:/viterbi-ci/v2/fpga/runs/<Tag>.
param(
    [Parameter(Mandatory)][string]$Tag,
    [Parameter(Mandatory)][string]$Top,
    [Parameter(Mandatory)][string]$Period,
    [string]$Generics = "",
    [Parameter(Mandatory)][string[]]$Files,
    [string]$Place = "Default",
    [string]$Route = "Explore",
    [string]$Xdc = "",
    [string]$Synth = "",
    [string]$Clk2 = "",
    [switch]$Dcp
)
if ($Tag -notmatch '^[A-Za-z0-9_.-]+$') { throw "bad tag" }
$hs  = (Resolve-Path "$PSScriptRoot\..").Path -replace '\\', '/'
$out = "D:/viterbi-ci/v2/fpga/runs/$Tag"
$free = (Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory / 1MB
if ($free -lt 5) { Write-Output ("only {0:N1} GB free, not starting Vivado" -f $free); exit 3 }
if (Get-Process vivado -ErrorAction SilentlyContinue) { Write-Output "a Vivado is already running"; exit 4 }
New-Item -ItemType Directory -Force $out | Out-Null
if (Test-Path "$out/summary.txt") { Remove-Item "$out/summary.txt" }
$env:OOC_GENERICS = $Generics
$env:OOC_PLACE = $Place
$env:OOC_ROUTE = $Route
$env:OOC_SYNTH = $Synth
$env:OOC_DCP = if ($Dcp) { "1" } else { "0" }
if ($Clk2) { $env:OOC_CLK2 = $Clk2 } else { Remove-Item Env:OOC_CLK2 -ErrorAction SilentlyContinue }
if ($Xdc) { $env:OOC_XDC = "$hs/$Xdc" } else { Remove-Item Env:OOC_XDC -ErrorAction SilentlyContinue }
$fl = $Files | ForEach-Object { "$hs/$_" }
# Now and then synth_design stops at once with "couldn't read file" on one of
# Vivado's own scripts (seen while other jobs load the disk); a second try works.
foreach ($try in 1..3) {
    & "D:\Xilinx\Vivado\2024.2\bin\vivado.bat" -mode batch -nojournal -log "$out/vivado.log" -source "$hs/scripts/ooc.tcl" -tclargs $out $Top $Period @fl > "$out/stdout.log"
    if ((Test-Path "$out/summary.txt") -or -not (Select-String -Path "$out/vivado.log" -Pattern "couldn't read file" -Quiet)) { break }
    Write-Output "Vivado could not read one of its own scripts (try $try)"
    Start-Sleep -Seconds 20
}
if (Test-Path "$out/summary.txt") { Get-Content "$out/summary.txt" } else { Write-Output "VIVADO FAILED"; Select-String -Path "$out/vivado.log" -Pattern '^ERROR' | Select-Object -First 10 | ForEach-Object { $_.Line } }
