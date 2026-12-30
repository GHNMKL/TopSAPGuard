# Revalidate the running script in this session. Never act on a PID file alone.
function Get-VerifiedGuard([string]$Directory) {
    $sid=(Get-Process -Id $PID).SessionId
    $path=Join-Path $Directory 'guard.ps1'
    $rows=Get-CimInstance Win32_Process -Filter "Name='powershell.exe' AND SessionId=$sid" -ErrorAction Stop
    foreach ($row in $rows) {
        if ($row.ProcessId -eq $PID -or -not $row.CommandLine) { continue }
        if ($row.CommandLine -notmatch '^(?:"(?:[^"]*\\)?powershell\.exe"|(?:[^\s"]*\\)?powershell\.exe)\s+(?:(?:-NoProfile|-NonInteractive|-ExecutionPolicy\s+Bypass|-WindowStyle\s+Hidden)\s+)*-File\s+(?:"([^"]+)"|([^\s"]+))\s*$') { continue }
        $file=$Matches[1]
        if (!$file) { $file=$Matches[2] }
        if ($file -ne $path) { continue }
        $p=Get-Process -Id $row.ProcessId -ErrorAction SilentlyContinue
        if (!$p) { continue }
        if ($p.ProcessName -ne 'powershell' -or $p.SessionId -ne $sid -or
            [Math]::Abs(($p.StartTime-$row.CreationDate).TotalMilliseconds) -gt 100) { throw '守护进程身份已变化，请重试。' }
        $p
    }
}
function Stop-VerifiedGuard([string]$Directory) {
    $found=@(Get-VerifiedGuard $Directory)
    if ($found.Count -gt 1) { throw '存在多个匹配进程，已取消停止操作。' }
    if (!$found.Count) { Write-Host '当前目录未检测到守护进程'; return }
    $app=$found[0]
    if (!$app.HasExited) {
        $app.Kill()
        if (!$app.WaitForExit(10000)) { throw '守护尚未退出' }
    }
    Write-Host ('已停止当前目录守护 PID '+$app.Id)
}
function Test-GuardLauncher([string]$Command,[string]$Directory) {
    $target=Join-Path $Directory 'run-hidden.vbs'
    return ($Command -match '^(?:"(?:[^"]*\\)?wscript\.exe"|(?:[^\s"]*\\)?wscript\.exe)\s+"([^"]+)"\s*$' -and $Matches[1] -eq $target)
}
function Test-GuardTask($Task,[string]$ScriptPath) {
    $actions=@($Task.Actions)
    if ($actions.Count -ne 1 -or !$actions[0].Execute -or [IO.Path]::GetFileName($actions[0].Execute) -ne 'powershell.exe') { return $false }
    return ($actions[0].Arguments -match '^\s*(?:(?:-NoProfile|-NonInteractive|-ExecutionPolicy\s+Bypass|-WindowStyle\s+Hidden)\s+)*-File\s+"([^"]+)"\s*$' -and $Matches[1] -eq $ScriptPath)
}

