#requires -Version 5.1
[CmdletBinding()]
param([switch]$NoElevate,[switch]$RepairLinksOnly)
$ErrorActionPreference = 'Stop'
$Source = $PSScriptRoot
$CommonDesktop = [Environment]::GetFolderPath('CommonDesktopDirectory')
$Desktop = [Environment]::GetFolderPath('DesktopDirectory')
$RunKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
function Select-GuardDestination($Drives) {
    foreach ($drive in $Drives) {
        if ($drive.Name -eq 'D:\' -and $drive.DriveType -eq 'Fixed' -and $drive.IsReady) {
            return 'D:\TopSAPGuardVPN'
        }
    }
    Write-Host '未检测到可用的本地固定 D 盘，使用 C:\TopSAPGuardVPN。'
    return 'C:\TopSAPGuardVPN'
}
$InstallRoot = Select-GuardDestination ([IO.DriveInfo]::GetDrives())
$DefaultRoot = Join-Path $env:LOCALAPPDATA 'TopSAPGuard'
$Session = (Get-Process -Id $PID).SessionId
$Ver = (Get-Content -LiteralPath (Join-Path $Source 'version.txt') -Raw -Encoding UTF8).Trim()
if ($Ver -notmatch '^\d+(\.\d+){1,3}(-[a-zA-Z0-9.]+)?$') { throw '版本号无效' }
$Payload = @(
    'cdp.ps1',
    'guard-tray.cs',
    'guard-identity.ps1',
    'tray-recovery.ps1',
    'config.ini',
    'guard.ps1',
    'install.cmd',
    'install.ps1',
    'README.txt',
    'run-hidden.vbs',
    'service-reset.ps1',
    'setup-service-reset.cmd',
    'setup-service-reset.ps1',
    'start.cmd',
    'status.cmd',
    'status.ps1',
    'stop.cmd',
    'stop.ps1',
    'uninstall.cmd',
    'uninstall.ps1',
    'version.txt',
    'watchdog.ps1',
    '使用说明.docx',
    'js/autofill.js',
    'js/goto-login.js',
    'js/ipc-probe.js',
    'log-storage.ps1',
    '设置备用密码.cmd',
    'manual-backup.cs',
    'backup-setup.ps1',
    '一键安装或升级.cmd'
)

function Test-GuardDirectory([string]$Directory) {
    if (-not $Directory -or $Directory -notmatch '^[A-Za-z]:\\') { return $false }
    $scriptFile = Join-Path $Directory 'guard.ps1'
    if (-not [IO.File]::Exists($scriptFile)) { return $false }
    return [bool](Select-String -LiteralPath $scriptFile -Pattern 'TopSAPGuard|TopSAP Guard' -Quiet -Encoding UTF8)
}

function Test-RepairableRoot([string]$Directory) {
    if (-not (Test-Path -LiteralPath $Directory)) { return $true }
    $item = Get-Item -LiteralPath $Directory -Force
    if (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return $false }
    foreach ($name in @('logs','backup','js')) {
        $child = Join-Path $Directory $name
        if (Test-Path -LiteralPath $child) {
            $folder = Get-Item -LiteralPath $child -Force
            if (-not $folder.PSIsContainer -or ($folder.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return $false }
        }
    }
    if (Test-GuardDirectory $Directory) { return $true }
    $children = @(Get-ChildItem -LiteralPath $Directory -Force)
    if ($children.Count -eq 0) { return $true }
    # A previous interrupted install may have created only logs and backup.
    foreach ($child in $children) {
        if ($child.PSIsContainer -and $child.Name -in @('logs','backup')) { continue }
        if ($child.Name -eq 'config.ini' -and -not $child.PSIsContainer -and
            (Select-String -LiteralPath $child.FullName -Encoding UTF8 -Quiet -Pattern '^\s*(TunnelAdapter|AutoReloginWhenIdle|LoginIdleSeconds|RestartAfterMinutes|HealthLogMinutes)\s*=|^\s*ClientExe\s*=.*TopSAP\.exe')) { continue }
        if ($child.Name -eq 'run-hidden.vbs' -and -not $child.PSIsContainer -and
            (Select-String -LiteralPath $child.FullName -Encoding UTF8 -Quiet -SimpleMatch 'guard.ps1')) { continue }
        return $false
    }
    return $true
}

function Get-RunningGuards([switch]$IncludeMissing) {
    $processes = Get-CimInstance Win32_Process -Filter "Name='powershell.exe' AND SessionId=$Session"
    foreach ($process in $processes) {
        if ($process.ProcessId -eq $PID -or $process.CommandLine -notmatch '(?i)\s-File\s+(?:"([^"]+\\guard\.ps1)"|([^\s"]+\\guard\.ps1))\s*$') { continue }
        $scriptPath = $Matches[1]
        if (-not $scriptPath) { $scriptPath = $Matches[2] }
        $directory = Split-Path -Parent $scriptPath
        $known = Test-GuardDirectory $directory
        if (-not $known -and $IncludeMissing -and
            $directory -match '\\TopSAPGuard(?:VPN|(?:[0-9]+(?:\.[0-9]+){1,3}(?:-test)?)?|-App(?:-\d+)?)$' -and
            -not (Test-Path -LiteralPath $scriptPath) -and
            $process.CommandLine -match '^(?:"(?:[^"]*\\)?powershell\.exe"|(?:[^\s"]*\\)?powershell\.exe)\s+-NoProfile\s+-ExecutionPolicy\s+Bypass\s+-WindowStyle\s+Hidden\s+-File\s+"[A-Z]:\\[^"]+\\guard\.ps1"\s*$') {
            $owner = Invoke-CimMethod -InputObject $process -MethodName GetOwnerSid
            if ($owner.ReturnValue -eq 0 -and $owner.Sid -eq [Security.Principal.WindowsIdentity]::GetCurrent().User.Value) {
                [pscustomobject]@{ Directory=$directory; ProcessId=$process.ProcessId; Created=$process.CreationDate; Missing=$true }
            }
        }
        if ($known) {
            [pscustomobject]@{ Directory=$directory; ProcessId=$process.ProcessId; Created=$process.CreationDate }
        }
    }
}

function Stop-InstalledGuard([string]$Directory,[int]$MissingId=0) {
    foreach ($item in (Get-RunningGuards -IncludeMissing:($MissingId -gt 0))) {
        if ($MissingId -and (-not $item.Missing -or $item.ProcessId -ne $MissingId)) { continue }
        if ($item.Directory -ne $Directory) { continue }
        $app = Get-Process -Id $item.ProcessId -ErrorAction SilentlyContinue
        if (-not $app) { continue }
        if ($app.ProcessName -ne 'powershell' -or $app.SessionId -ne $Session -or
            [Math]::Abs(($app.StartTime - $item.Created).TotalMilliseconds) -gt 100) { throw '进程身份发生变化，请重新运行安装程序' }
        Write-Host ('正在停止旧守护 PID ' + $app.Id + '，目录 ' + $Directory)
        $app.Kill()
        if (-not $app.WaitForExit(10000)) { throw '旧版守护进程尚未退出' }
    }
}

function Read-GuardLink($file) {
    if ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) { return }
    try {
        $link = $Shell.CreateShortcut($file.FullName)
        $target = [Environment]::ExpandEnvironmentVariables(([string]$link.TargetPath).Trim('"'))
        if ([IO.Path]::GetFileName($target) -ieq 'wscript.exe') {
            $arg=([string]$link.Arguments).Trim()
            if ($arg -notmatch '^(?:(?://B|//NoLogo)\s+)*(?:"([^"]+)"|([^\s"]+))$') { return }
            $target=$Matches[1]
            if (!$target) { $target=$Matches[2] }
            $target=[Environment]::ExpandEnvironmentVariables($target)
        } elseif ($link.Arguments) { return }
        if ($target -notmatch '^[A-Za-z]:\\[^"]+\\run-hidden\.vbs$') { return }
        $parent = Split-Path -Parent $target
        $official=($link.Description -eq 'TopSAP Guard')
        $versioned=($file.BaseName -match '^安全接入守护\s*v?(\d+(?:\.\d+){1,3})(?:-[a-zA-Z0-9.]+)?(?:\s*\(\d+\))?$')
        $number=$null
        if ($versioned) { $number=[version]$Matches[1] }
        if ($official -or ($versioned -and (Test-GuardDirectory $parent))) {
            [pscustomobject]@{Path=$file.FullName;Directory=$parent;Number=$number;Official=$official}
        }
    } catch { Write-Warning ('无法检查快捷方式 '+$file.FullName) }
}
function Get-GuardLinks([string]$Folder=$Desktop) {
    if (!$Folder -or !(Test-Path -LiteralPath $Folder -PathType Container)) { return }
    foreach ($file in (Get-ChildItem -LiteralPath $Folder -Filter '安全接入守护*.lnk' -File -Force -ErrorAction Continue)) {
        Read-GuardLink $file
    }
}
function Get-CurrentLink([string]$Path) {
    if (Test-Path -LiteralPath $Path -PathType Leaf) { Read-GuardLink (Get-Item -LiteralPath $Path -Force) }
}

function Find-InstallRoot($Running,$Links,[string]$Startup) {
    $folders = @($Running | ForEach-Object { $_.Directory } | Sort-Object -Unique)
    if ($folders.Count -gt 1) { throw '存在多个正在运行的守护目录，已取消覆盖。' }
    if ($folders.Count -eq 1) { return $folders[0] }
    if ($Startup -match '(?i)"([A-Za-z]:\\[^"]+\\run-hidden\.vbs)"\s*$') {
        $folder = Split-Path -Parent $Matches[1]
        if (Test-GuardDirectory $folder) { return $folder }
    }
    $folders = @($Links | ForEach-Object { if (Test-GuardDirectory $_.Directory) { $_.Directory } } | Sort-Object -Unique)
    if ($folders.Count -eq 1) { return $folders[0] }
    if ($folders.Count -gt 1) { throw '检测到多个旧目录，无法唯一确定升级位置。' }
    foreach ($candidate in @($InstallRoot,$DefaultRoot,($DefaultRoot+'-App'))) {
        if (Test-GuardDirectory $candidate) { return $candidate }
    }
    return $InstallRoot
}

function Start-InstalledGuard([string]$Directory) {
    $launcher = Join-Path $Directory 'run-hidden.vbs'
    Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\wscript.exe') -ArgumentList ('"' + $launcher + '"') -WorkingDirectory $Directory -WindowStyle Hidden
}

function Wait-GuardReady([string]$Directory) {
    $ready = Join-Path $Directory 'logs\guard.ready'
    for ($i=0; $i -lt 40; $i++) {
        Start-Sleep -Milliseconds 500
        $line = Get-Content -LiteralPath $ready -First 1 -ErrorAction SilentlyContinue
        if ($line -and $line -match '^(\d+)\|(.+)$' -and $Matches[2] -eq $Ver) {
            $number = [int]$Matches[1]
            foreach ($entry in (Get-RunningGuards)) {
                if ($entry.Directory -eq $Directory -and $entry.ProcessId -eq $number) { return $true }
            }
        }
    }
    return $false
}

function Set-VersionLink {
    $name='安全接入守护 v'+$Ver+'.lnk'
    $versionNumber=[version]($Ver.Split('-')[0])
    $privatePath=Join-Path $Desktop $name
    $linkPath=$privatePath
    $shared=@()
    if ($CommonDesktop -and $CommonDesktop -ne $Desktop) {
        $shared=@(Get-GuardLinks $CommonDesktop | Where-Object { $_.Directory -eq $Root -and $_.Official -and $_.Number -and $_.Number -le $versionNumber })
        $commonPath=Join-Path $CommonDesktop $name
        if ($shared.Path -contains $commonPath) {
            $linkPath=$commonPath
        } elseif ($shared.Count -and !(Test-Path -LiteralPath $commonPath)) {
            # Preserve shared access; update the display name only for this same installation.
            $old=$shared[0]
            try {
                $check=Get-CurrentLink $old.Path
                if (!$check.Official -or $check.Directory -ne $Root -or $check.Number -ne $old.Number) { throw '快捷方式发生变化' }
                Rename-Item -LiteralPath $old.Path -NewName $name -ErrorAction Stop
                $linkPath=$commonPath
            } catch { Write-Warning ('公共桌面图标未更新，请由管理员核对 '+$old.Path+'。'+$_.Exception.Message) }
        }
    }
    if ($linkPath -eq $privatePath) {
        if ((Test-Path -LiteralPath $privatePath) -and !(Get-CurrentLink $privatePath)) { throw '桌面同名快捷方式属于其他程序，已保留。' }
        $shortcut=$Shell.CreateShortcut($privatePath)
        $shortcut.TargetPath=Join-Path $env:SystemRoot 'System32\wscript.exe'
        $shortcut.Arguments='"'+$Vbs+'"'
        $shortcut.WorkingDirectory=$Root
        $shortcut.Description='TopSAP Guard'
        if ($Exe) { $shortcut.IconLocation=$Exe+',0' }
        $shortcut.Save()
    }
    $current=Get-CurrentLink $linkPath
    if (!$current -or $current.Directory -ne $Root -or !$current.Official) { throw '新快捷方式未通过核对，保留旧图标。' }
    Write-Host ('已核对快捷方式 '+$linkPath+' -> '+$Vbs)
    $oldLinks=@(Get-GuardLinks)
    if ($linkPath -ne $privatePath) { $oldLinks+=@(Get-GuardLinks $CommonDesktop | Where-Object { $_.Official -and $_.Directory -eq $Root }) }
    foreach ($old in $oldLinks) {
        if ($old.Path -eq $linkPath -or !$old.Number -or $old.Number -gt $versionNumber) { continue }
        if ($old.Directory -ne $Root -and $old.Directory -ne $previous -and !$old.Official) { continue }
        try {
            $check=Get-CurrentLink $old.Path
            if (!$check -or $check.Directory -ne $old.Directory -or $check.Number -ne $old.Number -or $check.Official -ne $old.Official) { continue }
            Remove-Item -LiteralPath $old.Path -Force -ErrorAction Stop
            Write-Host ('已清理重复快捷方式 '+$old.Path)
        } catch { Write-Warning ('旧快捷方式仍在 '+$old.Path+'。'+$_.Exception.Message) }
    }
    if (@(Get-GuardLinks | Where-Object { $_.Path -ne $linkPath -and $_.Number }).Count -or
        @($shared | Where-Object { $_.Path -ne $linkPath -and (Test-Path -LiteralPath $_.Path) }).Count) {
        Write-Warning '仍有其他版本图标，请核对路径。若为公共桌面权限不足，请用同一账号以管理员身份运行修复。'
    }
}

function Repair-VersionLink {
    $Shell=New-Object -ComObject WScript.Shell
    $Root=$InstallRoot
    $previous=$Root
    $Vbs=Join-Path $Root 'run-hidden.vbs'
    $vf=Join-Path $Root 'version.txt'
    if (!(Test-GuardDirectory $Root) -or !(Test-RepairableRoot $Root) -or ![IO.File]::Exists($Vbs) -or
        ![IO.File]::Exists($vf) -or ([IO.File]::ReadAllText($vf)).Trim() -ne $Ver) {
        throw ('未能确认 '+$Root+' 已安装 v'+$Ver+'，保留全部图标。请先运行一键安装或升级。')
    }
    $Exe=$null
    $line=Get-Content -LiteralPath (Join-Path $Root 'config.ini') -Encoding UTF8 -ErrorAction SilentlyContinue | Where-Object { $_ -match '^ClientExe=' } | Select-Object -First 1
    if ($line -and [IO.File]::Exists($line.Substring(10).Trim())) { $Exe=$line.Substring(10).Trim() }
    Write-Host ('已核对安装目录 '+$Root+'，版本 '+$Ver+'。仅修复快捷方式。')
    Set-VersionLink
}



function Install-ProgramFiles {
    foreach ($relative in $Payload) {
        $from = Join-Path $Source $relative
        $target = Join-Path $Root $relative
        if ($relative -eq 'config.ini' -and [IO.File]::Exists($target) -and (Get-Item -LiteralPath $target).Length -gt 0) { continue }
        if ($migrating -and $relative -eq 'config.ini') {
            $oldConfig = Join-Path $previous 'config.ini'
            if ([IO.File]::Exists($oldConfig) -and (Get-Item -LiteralPath $oldConfig).Length -gt 0) { $from = $oldConfig }
        }
        if ($from -eq $target) { continue }
        $parent = Split-Path -Parent $target
        [void][IO.Directory]::CreateDirectory($parent)
        $saved = Join-Path $Backup $relative
        $staged = $target + '.' + $JobId + '.tmp'
        try {
            [IO.File]::Copy($from,$staged)
            if ([IO.File]::Exists($target)) {
                [void][IO.Directory]::CreateDirectory((Split-Path -Parent $saved))
                [IO.File]::Replace($staged,$target,$saved)
            } else { [IO.File]::Move($staged,$target) }
            $changed.Add($relative)
        } finally { if ([IO.File]::Exists($staged)) { [IO.File]::Delete($staged) } }
    }
}

function Restore-ProgramFiles {
    foreach ($relative in $changed) {
        $target = Join-Path $Root $relative
        $saved = Join-Path $Backup $relative
        if ([IO.File]::Exists($saved)) { [IO.File]::Copy($saved,$target,$true) }
        else { [IO.File]::Delete($target) }
    }
}

function Register-Guard {
    # --- per-user autostart -----------------------------------------------------
    $RunKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
    $RunValue = '"' + (Join-Path $env:SystemRoot 'System32\wscript.exe') + '" "' + $Vbs + '"'
    New-ItemProperty -Path $RunKey -Name 'TopSAPGuard' -Value $RunValue -PropertyType String -Force | Out-Null
    Write-Host "开机自启 : HKCU\Run -> TopSAPGuard"

    # --- vendor autostart: make the client always start with the local debug port ----
    # Only with the port can the guard read the page while the client sits in the tray.
    $Port = 9222
    if (Test-Path $CfgPath) {
        foreach ($line in (Get-Content $CfgPath -Encoding UTF8)) {
            if ($line -match '^\s*DebugPort\s*=\s*(\d+)') { $Port = [int]$matches[1] }
        }
    }
    if ($Port -gt 0) {
        $BackupFile = Join-Path $Root 'logs\run-TopSAP-backup.txt'
        $RunRoot = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
        $vendor = (Get-ItemProperty -Path $RunRoot -Name 'TopSAP' -ErrorAction SilentlyContinue).TopSAP
        if ($vendor) {
            if ($vendor -match 'remote-debugging-port') {
                Write-Host '厂商自启 : 已带调试端口'
                if (-not (Test-Path $BackupFile)) {
                    $logDir2 = Split-Path -Parent $BackupFile
                    if (-not (Test-Path $logDir2)) { New-Item -ItemType Directory -Force -Path $logDir2 | Out-Null }
                    $orig = ($vendor -replace '\s*--remote-debugging-port=\d+', '')
                    Set-Content -Path $BackupFile -Value $orig -Encoding UTF8
                    Write-Host '厂商自启 : 备份文件缺失，已按当前值反推补记（无 NUL 填充，功能等价）'
                }
            }
            else {
                $logDir = Split-Path -Parent $BackupFile
                if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Force -Path $logDir | Out-Null }
                if (-not (Test-Path -LiteralPath $BackupFile)) { Set-Content -LiteralPath $BackupFile -Value $vendor -Encoding UTF8 }
                $clean = $vendor.TrimEnd([char[]](0, 32))
                Set-ItemProperty -Path $RunRoot -Name 'TopSAP' -Value ($clean + ' --remote-debugging-port=' + $Port)
                Write-Host ('厂商自启 : 已加入调试端口 ' + $Port + '（原值备份在 logs\run-TopSAP-backup.txt）')
            }
        }
        else {
            $hklm = (Get-ItemProperty -Path 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Run' -Name 'TopSAP' -ErrorAction SilentlyContinue).TopSAP
            if ($hklm) { Write-Host '厂商自启 : 在 HKLM 下，需要管理员权限才能改，本次跳过' -ForegroundColor Yellow }
            else {
            if ($Exe) {
                try {
                    $newVal = '"' + $Exe + '" --remote-debugging-port=' + $Port
                    Set-ItemProperty -Path $RunRoot -Name 'TopSAP' -Value $newVal -ErrorAction Stop
                    Write-Host ('厂商自启 : 原本没有，已创建（带调试端口 ' + $Port + '）')
                }
                catch { Write-Host ('厂商自启 : 创建失败（' + $_.Exception.Message + '）') -ForegroundColor Yellow }
            }
            else { Write-Host '厂商自启 : 未找到 TopSAP 启动项，且未定位到客户端路径，跳过' -ForegroundColor Yellow }
        }
        }
    }

    # --- scheduled task: keep the guard alive even if the process is killed --------
    $TaskName = 'TopSAPGuard-Watchdog'
    try {
        $wscript = Join-Path $Root 'watchdog.ps1'
        $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $action = New-ScheduledTaskAction -Execute $psExe -Argument ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $wscript + '"')
        $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(3) -RepetitionInterval (New-TimeSpan -Minutes 15) -RepetitionDuration (New-TimeSpan -Days 3650)
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 10)
        $principal = New-ScheduledTaskPrincipal -UserId ("$env:USERDOMAIN\$env:USERNAME") -LogonType Interactive -RunLevel Limited
        Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Force | Out-Null
        Write-Host ('定时守护 : 已注册计划任务 ' + $TaskName + '（每 15 分钟检查一次）')
    }
    catch {
        Write-Host ('定时守护 : 注册失败（' + $_.Exception.Message + '），不影响主功能') -ForegroundColor Yellow
    }


    $marker = Join-Path $Root 'logs\service-reset.enabled'
    $setup = Join-Path $Root 'setup-service-reset.ps1'
    $reset = $null
    try { $reset = Get-ScheduledTask -TaskName 'TopSAPGuard-ServiceReset' -ErrorAction Stop } catch { }
    $target = Join-Path $Root 'service-reset.ps1'
    if ($reset -and ($reset.Actions.Arguments -like ('*"' + [WildcardPattern]::Escape($target) + '"*'))) {
        if (-not (Test-Path -LiteralPath $marker)) { Set-Content -LiteralPath $marker -Value 'enabled' }
        Write-Host '已保留服务复位任务'
    }
    else {
        if ([IO.File]::Exists($marker)) { [IO.File]::Delete($marker) }
        if ($NoElevate) { Write-Warning '服务复位任务未确认，普通守护继续运行。'; return }
        Write-Host '首次启用或迁移服务复位任务需要管理员授权，取消后仍可使用普通守护。'
        try {
            $job = Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "' + $setup + '"') -Verb RunAs -WorkingDirectory $Root -WindowStyle Hidden -PassThru -Wait
            if ($job.ExitCode -ne 0) { Write-Warning '服务复位任务未启用。' }
        } catch { Write-Warning '本次未启用服务复位任务。' }
    }


}

function Install-Guard {
    foreach ($relative in $Payload) {
        $file = Join-Path $Source $relative
        if (-not [IO.File]::Exists($file)) { throw ('安装包不完整，请完整解压，缺少 ' + $relative) }
        if ($relative -like '*.ps1') {
            $errors = $null
            $null = [Management.Automation.Language.Parser]::ParseFile($file,[ref]$null,[ref]$errors)
            if ($errors) { throw ('脚本解析失败 ' + $relative) }
        }
    }
    $Shell = New-Object -ComObject WScript.Shell
    $Links = @(Get-GuardLinks)
    $Running = @(Get-RunningGuards)
    $startup = (Get-ItemProperty -LiteralPath $RunKey -Name TopSAPGuard -ErrorAction SilentlyContinue).TopSAPGuard
    $Root = $InstallRoot
    if (-not [IO.Directory]::Exists([IO.Path]::GetPathRoot($Root))) { throw ('目标磁盘不可用，无法安装到 ' + $Root) }
    $previous = Find-InstallRoot $Running $Links $startup
    $migrating = $previous -ne $Root
    if ($migrating) {
        if (-not (Test-RepairableRoot $previous)) { throw ('无法安全读取旧目录 ' + $previous) }
        Write-Host ('从旧目录迁移，保留原文件 ' + $previous)
    }
    if (-not (Test-RepairableRoot $Root)) { throw ('目标位置存在无法识别的文件或链接，已停止安装，请检查 ' + $Root) }
    $Vbs = Join-Path $Root 'run-hidden.vbs'
    $CfgPath = Join-Path $Root 'config.ini'
    $JobId = [guid]::NewGuid().ToString('N')
    $Backup = Join-Path $Root ('backup\' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + $JobId.Substring(0,6))
    $changed = New-Object 'System.Collections.Generic.List[string]'
    $existing = Test-GuardDirectory $Root
    Write-Host ('安装目录 ' + $Root)
    foreach ($location in (@($Root,$previous) | Select-Object -Unique)) {
    $versionFile = Join-Path $location 'version.txt'
    if ((Test-GuardDirectory $location) -and [IO.File]::Exists($versionFile)) {
        $oldVersion = ([string](Get-Content -LiteralPath $versionFile -Raw -Encoding UTF8)).Trim()
        Write-Host ('已安装版本 ' + $oldVersion + '，目标版本 ' + $Ver)
        if ($oldVersion -match '^(\d+(?:\.\d+){1,3})' -and [version]$Matches[1] -gt [version]($Ver.Split('-')[0])) {
            throw '本机版本更高，已跳过降级。'
        }
    }
    }
    if (-not [IO.Directory]::Exists($Root)) {
        $acl = New-Object System.Security.AccessControl.DirectorySecurity
        $acl.SetAccessRuleProtection($true,$false)
        foreach ($sid in @([Security.Principal.WindowsIdentity]::GetCurrent().User.Value,'S-1-5-18','S-1-5-32-544')) {
            $identity = [Security.Principal.SecurityIdentifier]::new($sid)
            $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($identity,'FullControl','ContainerInherit,ObjectInherit','None','Allow'))
        }
        [void][IO.Directory]::CreateDirectory($Root,$acl)
    }
    [void][IO.Directory]::CreateDirectory((Join-Path $Root 'logs'))
    $probe = Join-Path $Root ($JobId + '.tmp')
    [IO.File]::Open($probe,'CreateNew','Write','None').Dispose()
    [IO.File]::Delete($probe)
    $ready = Join-Path $Root 'logs\guard.ready'
    $alreadyCurrent = -not $migrating -and $existing -and [IO.File]::Exists($CfgPath) -and $Running.Count -eq 1 -and
        ((Get-Content -LiteralPath $ready -First 1 -ErrorAction SilentlyContinue) -eq ($Running[0].ProcessId.ToString() + '|' + $Ver))
    if ($alreadyCurrent) {
        foreach ($relative in $Payload) {
            if ($relative -eq 'config.ini') { continue }
            $installed = Join-Path $Root $relative
            if (-not [IO.File]::Exists($installed) -or
                (Get-FileHash -LiteralPath $installed).Hash -ne (Get-FileHash -LiteralPath (Join-Path $Source $relative)).Hash) {
                $alreadyCurrent = $false
                break
            }
        }
    }
    $Exe = $null
    if (-not $alreadyCurrent) {
        $gate = New-Object Threading.Mutex($false,'Local\TopSAPGuard')
        $held = $false
        try {
            try {
                for ($attempt=1; $attempt -le 4; $attempt++) {
                    Stop-InstalledGuard $previous
                    try { $held = $gate.WaitOne(1500) } catch [Threading.AbandonedMutexException] { $held=$true }
                    if ($held) { break }
                    $pending = @(Get-RunningGuards -IncludeMissing)
                    Write-Host ('运行锁仍被占用，复查旧守护 ' + $attempt + '/4，候选数 ' + $pending.Count)
                    if ($pending.Count -eq 1 -and $pending[0].Missing) {
                        Stop-InstalledGuard $pending[0].Directory $pending[0].ProcessId
                        try { $held = $gate.WaitOne(1000) } catch [Threading.AbandonedMutexException] { $held=$true }
                        if ($held) { break }
                    }
                }
                if (-not $held) { throw '守护运行锁仍被占用，未覆盖程序文件。请保存工作，注销 Windows 后重新登录，再运行一键安装。' }
                [IO.File]::Delete($ready)
                Install-ProgramFiles
                if ($migrating) {
                    foreach ($name in @('guard.log','watchdog.log','service-reset.log','run-TopSAP-backup.txt','guard.log.1','watchdog.log.1','service-reset.log.1')) {
                        $relative = 'logs\' + $name
                        $src = Join-Path $previous $relative
                        $dest = Join-Path $Root $relative
                        if ([IO.File]::Exists($src) -and -not [IO.File]::Exists($dest)) {
                            [IO.File]::Copy($src,$dest)
                            $changed.Add($relative)
                        }
                    }
                }
            } finally {
                if ($held) { $gate.ReleaseMutex() }
                $gate.Dispose()
            }
            Start-InstalledGuard $Root
            if (-not (Wait-GuardReady $Root)) { throw '新版守护未能在 20 秒内完成启动' }
        } catch {
            $failure = $_.Exception.Message
            if ($held) {
                Stop-InstalledGuard $Root
                Restore-ProgramFiles
                [IO.File]::Delete($ready)
                if ($Running.Count -and (Test-GuardDirectory $previous)) { Start-InstalledGuard $previous }
            }
            throw ('安装未完成。' + $failure)
        }
    }
    $exeLine = Get-Content -LiteralPath $CfgPath -Encoding UTF8 | Where-Object { $_ -match '^ClientExe=' } | Select-Object -First 1
    if ($exeLine) { $Exe = $exeLine.Substring(10).Trim() }
    if ($Exe -and -not (Test-Path -LiteralPath $Exe)) { $Exe=$null }
    Set-VersionLink
    Register-Guard
    Write-Host ('安装完成，安全接入守护 v' + $Ver + ' 正在运行。') -ForegroundColor Green
}

$installMutex = New-Object Threading.Mutex($false,'Local\TopSAPGuardInstaller')
$locked=$false
try {
    try { $locked=$installMutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $locked=$true }
    if (-not $locked) { throw '另一个安装程序正在运行。' }
    if ($RepairLinksOnly) { Repair-VersionLink } else { Install-Guard }
} finally {
    if ($locked) { $installMutex.ReleaseMutex() }
    $installMutex.Dispose()
}
