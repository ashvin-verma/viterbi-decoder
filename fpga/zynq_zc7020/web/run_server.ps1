# Keeps the web server up: restarts it 10 s after any exit (crash, kill, OOM).
# Started at logon by the ViterbiDecoderServer scheduled task.
$py  = "C:\Users\ashvi\AppData\Local\Microsoft\WindowsApps\PythonSoftwareFoundation.Python.3.12_qbz5n2kfra8p0\python.exe"
$dir = $PSScriptRoot
Set-Location $dir
while ($true) {
    Add-Content "$dir\server.log" "=== start $(Get-Date -Format s) ==="
    & $py -u server.py --board http://192.168.2.99:8800 >> "$dir\server.log" 2>> "$dir\server.err.log"
    Add-Content "$dir\server.log" "=== exit $LASTEXITCODE $(Get-Date -Format s) ==="
    Start-Sleep -Seconds 10
}
