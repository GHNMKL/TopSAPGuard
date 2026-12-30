# Runs from the "TopSAPGuard-Watchdog" scheduled task every 15 minutes.
# Does exactly one thing: if the guard process is not alive, start it again.
$Root = $PSScriptRoot
. (Join-Path $Root 'log-storage.ps1')
$PidFile = Join-Path $Root 'logs\guard.pid'
$LogFile = Join-Path $Root 'logs\watchdog.log'
$GuardPath = Join-Path $Root 'guard.ps1'
$Vbs = Join-Path $Root 'run-hidden.vbs'

function Write-WLog([string]$m) {
    $line = '{0} {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $m
    $line+='  [设备='+$diagDevice+' v4.1.3]'
    try { Add-GuardLogLine -Path $LogFile -Line $line }
    catch { Write-Warning ('日志写入失败 ' + $_.Exception.Message) }
}

$logDir = Split-Path -Parent $LogFile
if ($logDir -and -not (Test-Path $logDir)) { New-Item -ItemType Directory -Force -Path $logDir | Out-Null }

. (Join-Path $Root 'guard-identity.ps1')
try {
    if (@(Get-VerifiedGuard $Root).Count) { exit 0 }
    $run=(Get-ItemProperty -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -Name TopSAPGuard -ErrorAction SilentlyContinue).TopSAPGuard
    if ($run -and !(Test-GuardLauncher $run $Root)) { Write-WLog '自启项指向其他目录，跳过旧版拉起'; exit 0 }
} catch { Write-WLog '无法核实守护进程，跳过本次检查'; exit 1 }
Write-WLog '守护进程未运行，自动拉起'
try {
    Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\wscript.exe') -ArgumentList ('"' + $Vbs + '"') -ErrorAction Stop
}
catch {
    Write-WLog ('拉起失败：' + $_.Exception.Message)
}
