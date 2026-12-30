# Runs as SYSTEM from the "TopSAPGuard-ServiceReset" scheduled task.
# It only acts when the guard left a reset request behind: the guard writes
# logs\service-reset.request when the client's IPC stopped answering while the
# tunnel is down. Restarting the service clears that wedged state.
$Root = $PSScriptRoot
. (Join-Path $Root 'log-storage.ps1')
$RequestFile = Join-Path $Root 'logs\service-reset.request'
$LogFile = Join-Path $Root 'logs\service-reset.log'
$ServiceName = 'TopsecVpnSvc'

function Write-RLog([string]$m) {
    $line = '{0} {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $m
    if ($resetId) { $line+=' 请求号='+$resetId }
    $line+='  [设备='+$diagDevice+' v4.1.3]'
    try { Add-GuardLogLine -Path $LogFile -Line $line }
    catch { Write-Warning ('日志写入失败 ' + $_.Exception.Message) }
}

$logDir = Split-Path -Parent $LogFile
if ($logDir -and -not (Test-Path $logDir)) { New-Item -ItemType Directory -Force -Path $logDir | Out-Null }

if (-not (Test-Path $RequestFile)) { exit 0 }

function Get-ResetAdapter {
    $name = 'SV-Connection'
    $config = Join-Path $Root 'config.ini'
    if (Test-Path -LiteralPath $config) {
        foreach ($line in (Get-Content -LiteralPath $config -Encoding UTF8 -ErrorAction Stop)) {
            if ($line -match '^\s*TunnelAdapter\s*=\s*(.+?)\s*$') { $name = $Matches[1] }
        }
    }
    $all = @(Get-NetAdapter -ErrorAction Stop)
    $vpn = @($all | Where-Object { $_.InterfaceDescription -match 'SSL VPN|TopSAP|NGVONE|SecVPN|SV-Connection' })
    $exact = @($vpn | Where-Object { $_.Name -eq $name })
    if ($exact.Count -eq 1) { return $exact[0] }
    if ($vpn.Count -eq 1) { return $vpn[0] }
    return $null
}

try {
    $item = Get-Item -LiteralPath $RequestFile -ErrorAction Stop
    $resetId=$item.LastWriteTimeUtc.Ticks
    $age = ([DateTime]::UtcNow - $item.LastWriteTimeUtc).TotalMinutes
    if ($age -lt 0 -or $age -gt 10) {
        Remove-Item -LiteralPath $RequestFile -Force -ErrorAction Stop
        Write-RLog '请求已过期或时间异常，跳过复位'
        return
    }
    $adapter = Get-ResetAdapter
    if (-not $adapter -or $adapter.Status -ne 'Disconnected') {
        Remove-Item -LiteralPath $RequestFile -Force -ErrorAction Stop
        Write-RLog ('跳过复位，无法唯一确认已断开的 VPN 网卡，状态=' + $adapter.Status)
        return
    }
    $permit = Join-Path $Root 'logs\service-reset.ready'
    $stamp = 0L
    if (Test-Path -LiteralPath $permit) {
        $raw = [IO.File]::ReadAllText($permit)
        [void][long]::TryParse($raw, [ref]$stamp)
        Remove-Item -LiteralPath $permit -Force -ErrorAction SilentlyContinue
    }
    $elapsed = [DateTime]::UtcNow.Ticks - $stamp
    if ($stamp -lt $item.LastWriteTimeUtc.Ticks -or $elapsed -lt 0 -or $elapsed -gt 8 * [TimeSpan]::TicksPerSecond) {
        Remove-Item -LiteralPath $RequestFile -Force -ErrorAction Stop
        Write-RLog '未收到最近 8 秒内的无人操作确认，跳过本次复位'
        return
    }
    Remove-Item -LiteralPath $RequestFile -Force -ErrorAction Stop
    $adapterId = $adapter.InterfaceGuid
    Write-RLog ('收到复位请求，重启服务 ' + $ServiceName)
    Restart-Service -Name $ServiceName -Force -ErrorAction Stop
    Start-Sleep -Seconds 2
    $st = (Get-Service -Name $ServiceName -ErrorAction Stop).Status
    Write-RLog ('重启服务完成，当前状态=' + $st)
    if ($st -ne 'Running') { return }
    $adapter = Get-ResetAdapter
    if (-not $adapter -or $adapter.InterfaceGuid -ne $adapterId -or $adapter.Status -ne 'Disconnected') {
        Write-RLog ('服务重启后网卡已变化或未断开，跳过网卡重置，状态=' + $adapter.Status)
        return
    }
    Write-RLog ('重置网卡 ' + $adapter.Name)
    Disable-NetAdapter -InputObject $adapter -Confirm:$false -ErrorAction Stop
    try { Start-Sleep -Seconds 2 }
    finally {
        try { Enable-NetAdapter -InputObject $adapter -Confirm:$false -ErrorAction Stop }
        catch {
            $disabled = Get-NetAdapter -IncludeHidden -ErrorAction Stop |
                Where-Object { $_.InterfaceGuid -eq $adapterId } | Select-Object -First 1
            if (-not $disabled) { throw }
            Enable-NetAdapter -InputObject $disabled -Confirm:$false -ErrorAction Stop
        }
    }
    Start-Sleep -Seconds 3
    $current = Get-ResetAdapter
    Write-RLog ('网卡重置完成，当前状态=' + $current.Status)
}
catch { Write-RLog ('复位流程异常：' + $_.Exception.Message) }
