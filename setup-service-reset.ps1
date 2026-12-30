# One-time setup, must run as administrator.
# Registers a SYSTEM task that restarts TopsecVpnSvc when the guard asks for it.
# After this, no elevation is ever needed again on this machine.
$ErrorActionPreference = 'Stop'
$Root = $PSScriptRoot
$TaskName = 'TopSAPGuard-ServiceReset'

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$isAdmin = (New-Object Security.Principal.WindowsPrincipal($identity)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-Host '需要管理员权限：请右键 setup-service-reset.cmd → 以管理员身份运行。' -ForegroundColor Red
    exit 1
}

$scriptPath = Join-Path $Root 'service-reset.ps1'
if (-not (Test-Path $scriptPath)) { throw "缺少文件：$scriptPath" }

$psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$action = New-ScheduledTaskAction -Execute $psExe -Argument ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $scriptPath + '"')
$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(2) -RepetitionInterval (New-TimeSpan -Minutes 5) -RepetitionDuration (New-TimeSpan -Days 3650)
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 5)
$principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Force | Out-Null

$t = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if ($t) {
    Write-Host ('服务复位 : 已注册计划任务 ' + $TaskName + '（以 SYSTEM 运行，每 5 分钟检查一次请求）') -ForegroundColor Green
    Write-Host '            以后守护进程发现客户端接口卡死时，会自动写请求、由该任务重启服务。'
    Write-Host '            日常运行不再需要管理员权限。'
    Set-Content -Path (Join-Path $Root 'logs\service-reset.enabled') -Value ('已启用 ' + (Get-Date).ToString('yyyy-MM-dd HH:mm')) -Encoding UTF8 -ErrorAction SilentlyContinue
}
else {
    Write-Host '服务复位 : 注册失败' -ForegroundColor Red
    exit 1
}
