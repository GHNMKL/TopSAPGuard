# Shows whether the guard is running, the autostart entry and the latest log lines.
$Root = $PSScriptRoot
$PidFile = Join-Path $Root 'logs\guard.pid'
$Log = Join-Path $Root 'logs\guard.log'

. (Join-Path $Root 'guard-identity.ps1')
$Ver = '4.1.3'
$vf = Join-Path $Root 'version.txt'
if (Test-Path $vf) { $Ver = (Get-Content $vf -Encoding UTF8 | Select-Object -First 1).Trim() }
Write-Host ('TopSAP Guard v' + $Ver)
try { $gp=Get-VerifiedGuard $Root | Select-Object -First 1 }
catch { Write-Warning '无法核实守护进程，请检查权限'; return }
if ($gp) { Write-Host ("守护进程 : 运行中 (PID " + $gp.Id + ")") -ForegroundColor Green }
else { Write-Host "守护进程 : 未运行（运行 start.cmd 启动）" -ForegroundColor Yellow }

$run = (Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -Name 'TopSAPGuard' -ErrorAction SilentlyContinue).TopSAPGuard
$task = $null
try { $task = Get-ScheduledTask -TaskName 'TopSAPGuard-Watchdog' -ErrorAction Stop } catch { }
if ($task -and (!(Test-GuardTask $task (Join-Path $Root 'watchdog.ps1')) -or $task.State -eq 'Disabled')) { Write-Host '定时守护 : 任务已禁用或指向其他目录，请重新安装' -ForegroundColor Yellow }
elseif ($task) { Write-Host '定时守护 : 已注册（每 15 分钟）' }
else { Write-Host '定时守护 : 未注册（重跑 install.cmd）' -ForegroundColor Yellow }

if ($run -and !(Test-GuardLauncher $run $Root)) { Write-Host '开机自启 : 路径不匹配，请从正式安装目录检查' -ForegroundColor Yellow }
elseif ($run) { Write-Host "开机自启 : 已设置" }
else { Write-Host "开机自启 : 未设置（运行 install.cmd 安装）" -ForegroundColor Yellow }

$sid=(Get-Process -Id $PID).SessionId
$procs = Get-Process -Name TopSAP -ErrorAction SilentlyContinue | Where-Object { $_.SessionId -eq $sid }
if ($procs) {
    $win = $procs | Where-Object { $_.MainWindowHandle -ne 0 } | Select-Object -First 1
    if ($win) { Write-Host ("客户端   : 运行中 (PID " + $win.Id + ")") }
    else { Write-Host ("客户端   : 运行中，但未检测到可见主窗口 (PID " + (($procs | Select-Object -First 1).Id) + ")") -ForegroundColor Yellow }
}
else { Write-Host "客户端   : 未运行" -ForegroundColor Yellow }

# adapter name comes from config.ini, with a fallback
$adapter = 'SV-Connection'
$cfg = Join-Path $Root 'config.ini'
if (Test-Path $cfg) {
    foreach ($line in (Get-Content $cfg -Encoding UTF8)) {
        if ($line -match '^\s*TunnelAdapter\s*=\s*(.+)$') { $adapter = $matches[1].Trim() }
    }
}
$a = $null
try { $a = Get-NetAdapter -Name $adapter -ErrorAction Stop } catch { }
if (-not $a) {
    try { $a = Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.InterfaceAlias -match 'SV-Connection|TopSAP|NGVONE|SecVPN' } | Select-Object -First 1 } catch { }
}
if ($a) {
    $ip = (Get-NetIPAddress -InterfaceAlias $a.InterfaceAlias -AddressFamily IPv4 -ErrorAction SilentlyContinue | Select-Object -First 1).IPAddress
    Write-Host ("隧道网卡 : " + $a.Status + "  " + $ip)
}
else { Write-Host "隧道网卡 : 未建立" -ForegroundColor Yellow }

Write-Host ''
Write-Host '---- 最近日志 ----'
if (Test-Path $Log) { Get-Content $Log -Tail 20 -Encoding UTF8 }
else { Write-Host '（还没有日志）' }