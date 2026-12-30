# Removes autostart + shortcut and stops the guard. The TopSAP client is not touched.
$Root = $PSScriptRoot
. (Join-Path $Root 'guard-identity.ps1')
$ErrorActionPreference='Stop'
$RunKey='HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$entry=(Get-ItemProperty -LiteralPath $RunKey -Name TopSAPGuard -ErrorAction SilentlyContinue).TopSAPGuard
if ($entry -and !(Test-GuardLauncher $entry $Root)) { throw '当前自启项属于其他目录，请在实际安装目录运行卸载。' }
$incomplete=$false
Stop-VerifiedGuard $Root
if ($entry) {
# restore the vendor autostart value (remove the debug port we added)
$BackupFile = Join-Path $Root 'logs\run-TopSAP-backup.txt'
if (Test-Path $BackupFile) {
    $orig = (Get-Content $BackupFile -Encoding UTF8 | Select-Object -First 1)
    if ($orig) {
        try {
            Set-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -Name 'TopSAP' -Value $orig -ErrorAction Stop
            Write-Host '已还原厂商自启（去掉调试端口）'
        }
        catch { $incomplete=$true; Write-Host ('还原厂商自启失败：' + $_.Exception.Message) }
    }

}
else {
    $cur = (Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -Name 'TopSAP' -ErrorAction SilentlyContinue).TopSAP
    if ($cur -and $cur -match '--remote-debugging-port') {
        try {
            Set-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -Name 'TopSAP' -Value ($cur -replace '\s*--remote-debugging-port=\d+', '') -ErrorAction Stop
            Write-Host '已从厂商自启移除调试端口（无备份文件，按当前值反推）'
        }
        catch { $incomplete=$true; Write-Host ('移除调试端口失败：' + $_.Exception.Message) }
    }
}

$RunKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
if (Get-ItemProperty -Path $RunKey -Name 'TopSAPGuard' -ErrorAction SilentlyContinue) {
    Remove-ItemProperty -Path $RunKey -Name 'TopSAPGuard'
    Write-Host '已移除开机自启'
}

}
foreach ($item in @(@('TopSAPGuard-Watchdog','watchdog.ps1'),@('TopSAPGuard-ServiceReset','service-reset.ps1'))) {
    try {
        $task=Get-ScheduledTask -TaskName $item[0] -TaskPath '\' -ErrorAction Stop
        if (!(Test-GuardTask $task (Join-Path $Root $item[1]))) { Write-Warning ('已保留不匹配的任务 '+$item[0]); continue }
        Unregister-ScheduledTask -InputObject $task -Confirm:$false -ErrorAction Stop
        Write-Host ('已移除 '+$item[0])
        if ($item[1] -eq 'service-reset.ps1') { Remove-Item -LiteralPath (Join-Path $Root 'logs\service-reset.enabled') -Force -ErrorAction SilentlyContinue }
    } catch {
        if ($_.CategoryInfo.Category -ne 'ObjectNotFound') { $incomplete=$true; Write-Warning ('请核查任务 '+$item[0]+'，可能需要管理员权限') }
    }
}
$shell=New-Object -ComObject WScript.Shell
foreach ($file in (Get-ChildItem -LiteralPath ([Environment]::GetFolderPath('DesktopDirectory')) -Filter '安全接入守护*.lnk' -File)) {
    $link=$shell.CreateShortcut($file.FullName)
    if ([IO.Path]::GetFileName($link.TargetPath) -eq 'wscript.exe' -and $link.Arguments.Trim().Trim('"') -eq (Join-Path $Root 'run-hidden.vbs')) {
        Remove-Item -LiteralPath $file.FullName -Force
    }
}
if ($incomplete) { Write-Warning '部分启动项或任务未能确认，请保留安装目录并核查。';exit 1 }
Write-Host '已完成卸载检查，请确认无需保留日志及配置后再清理安装目录。'
