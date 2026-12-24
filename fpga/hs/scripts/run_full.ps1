# Full build (full_build.tcl) from PowerShell; see run_ooc.ps1 for why not Git Bash.
#   run_full.ps1 -Tag full12 -Lanes 12 -Mult 21.0 -DivB 3 -DivR 3.0 -Floorplan floorplan_full.tcl
# Results in D:/viterbi-ci/v2/fpga/runs/<Tag>; the processing system is made once in -Bd
# (D:/viterbi-ci/v2/fpga/bd_hp, with the HP0 port for the DMA; builds up to commit 019d70c used
# D:/viterbi-ci/v2/fpga/bd, without it).
param(
    [Parameter(Mandatory)][string]$Tag,
    [int]$Lanes = 12,
    [int]$Copy = 0,
    [string]$Mult = "21.0",
    [string]$DivB = "3",
    [string]$DivR = "3.0",
    [string]$Floorplan = "none",
    [string]$Place = "Default",
    [string]$Route = "Explore",
    [string]$PhysOpt = "AggressiveExplore",
    [string]$SynthDcp = "",
    [string]$Bd = "D:/viterbi-ci/v2/fpga/bd_hp",
    [switch]$BitAnyway
)
if ($Tag -notmatch '^[A-Za-z0-9_.-]+$') { throw "bad tag" }
$hs  = (Resolve-Path "$PSScriptRoot\..").Path -replace '\\', '/'
$out = "D:/viterbi-ci/v2/fpga/runs/$Tag"
$bd  = $Bd
$viv = "D:\Xilinx\Vivado\2024.2\bin\vivado.bat"
function Test-Ready {
    $free = (Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory / 1MB
    if ($free -lt 5) { Write-Output ("only {0:N1} GB free, not starting Vivado" -f $free); exit 3 }
    if (Get-Process vivado -ErrorAction SilentlyContinue) { Write-Output "a Vivado is already running"; exit 4 }
}
New-Item -ItemType Directory -Force $out | Out-Null
if (-not (Test-Path "$bd/hs_bd.gen/sources_1/bd/system/hdl/system_wrapper.v")) {
    Test-Ready
    & $viv -mode batch -nojournal -log "$out/bd.log" -source "$hs/scripts/full_bd.tcl" -tclargs $bd > "$out/bd_stdout.log"
    if (-not (Test-Path "$bd/hs_bd.gen/sources_1/bd/system/hdl/system_wrapper.v")) { Write-Output "block design failed, see $out/bd.log"; exit 5 }
}
if (Test-Path "$out/summary.txt") { Remove-Item "$out/summary.txt" }
$env:FULL_NLANE = "$Lanes"; $env:FULL_COPY = "$Copy"; $env:FULL_MULT = $Mult; $env:FULL_DIVB = $DivB; $env:FULL_DIVR = $DivR
$env:FULL_FLOORPLAN = $Floorplan; $env:FULL_PLACE = $Place; $env:FULL_ROUTE = $Route; $env:FULL_PHYSOPT = $PhysOpt
$env:FULL_SYNTH_DCP = $SynthDcp; $env:FULL_BIT = if ($BitAnyway) { "1" } else { "0" }
$env:FULL_BUILD = (git -C $hs rev-parse --short=8 HEAD)
foreach ($try in 1..3) {
    Test-Ready
    & $viv -mode batch -nojournal -log "$out/vivado.log" -source "$hs/scripts/full_build.tcl" -tclargs $out $bd $hs > "$out/stdout.log"
    if ((Test-Path "$out/summary.txt") -or -not (Select-String -Path "$out/vivado.log" -Pattern "couldn't read file" -Quiet)) { break }
    Write-Output "Vivado could not read one of its own scripts (try $try)"
    Start-Sleep -Seconds 20
}
if (Test-Path "$out/summary.txt") { Get-Content "$out/summary.txt" } else { Write-Output "VIVADO FAILED"; Select-String -Path "$out/vivado.log" -Pattern '^ERROR' | Select-Object -First 10 | ForEach-Object { $_.Line } }
