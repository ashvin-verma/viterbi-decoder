# Keeps the web server up. Started at logon by the ViterbiWebServer scheduled task.
#
# The server runs under pythonw.exe, which has no console: twice the old
# python.exe child and this script died together with 0xC000013A (a console
# Ctrl+C / close event reaching the shared hidden console), which took the
# site down. This script is a watchdog: every 10 s, if nothing is listening
# on port 5000 it starts the server. A server left running by an earlier
# copy of this script is adopted rather than fought over the port.
#
# Live logs: server.current.log / server.current.err.log (this run).
# History:   server.log / server.err.log (appended when a run ends).
$pyw  = "C:\Users\ashvi\AppData\Local\Microsoft\WindowsApps\PythonSoftwareFoundation.Python.3.12_qbz5n2kfra8p0\pythonw.exe"
$dir  = $PSScriptRoot
$port = 5000
Set-Location $dir

function Test-ServerUp {
    $null -ne (Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue)
}

while ($true) {
    if (Test-ServerUp) { Start-Sleep -Seconds 10; continue }
    Add-Content "$dir\server.log" "=== start $(Get-Date -Format s) ==="
    $p = Start-Process -FilePath $pyw -ArgumentList "-u", "server.py", "--board", "http://192.168.2.99:8800" `
        -WorkingDirectory $dir -WindowStyle Hidden -PassThru `
        -RedirectStandardOutput "$dir\server.current.log" -RedirectStandardError "$dir\server.current.err.log"
    $p.WaitForExit()
    Get-Content "$dir\server.current.log" -ErrorAction SilentlyContinue | Add-Content "$dir\server.log"
    Get-Content "$dir\server.current.err.log" -ErrorAction SilentlyContinue | Add-Content "$dir\server.err.log"
    Add-Content "$dir\server.log" "=== exit $($p.ExitCode) $(Get-Date -Format s) ==="
    Start-Sleep -Seconds 10
}
