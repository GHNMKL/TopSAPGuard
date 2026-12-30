#requires -Version 4.0
<#
  TopSAP Guard - keeps the TopSAP / 天融信安全接入 client online.

  What it does, forever, in a hidden window:
    * watches the client window (works even when another window covers it)
    * if an error dialog shows up -> clicks 确认
    * if the client sits on the login page -> clicks 登录 again
    * if the client is gone -> starts it again
    * backs off between attempts (15s, 30s, 60s ... up to 5 min) so a real
      outage does not hammer the gateway / lock the account
    * writes everything to logs\guard.log and a health line every few minutes

  Engine "cdp" is used when the client was started with the local debug port;
  it reads the real page, so it can tell a network error from a wrong password.
  Engine "pixel" is the fallback for a client started by someone else: it
  monitors the window without submitting login fields.

  NOTE: keep this file ASCII-safe for code, Chinese only inside string literals.
  The file must be saved as UTF-8 with BOM, otherwise PowerShell 5.1 mangles it.
#>
param(
    [string]$ConfigFile = '',
    [switch]$Once,
    [switch]$Probe,
    [string]$LogFile = ''
)

$GuardVersion = '4.1.3'
$vf = Join-Path $PSScriptRoot 'version.txt'
if (Test-Path $vf) { $GuardVersion = (Get-Content $vf -Encoding UTF8 | Select-Object -First 1).Trim() }
$ErrorActionPreference = 'Continue'
$Root = $PSScriptRoot
. (Join-Path $Root 'log-storage.ps1')
if (-not $ConfigFile) { $ConfigFile = Join-Path $Root 'config.ini' }

# ------------------------------------------------------------------ config
$Cfg = @{
    ClientExe            = 'C:\Program Files (x86)\NGVONE\Client\html\TopSAP-win32-x64\TopSAP.exe'
    DebugPort            = 9222
    CheckIntervalSeconds = 2
    AutoReloginWhenIdle  = 1
    LoginIdleSeconds     = 20
    TunnelDownSeconds    = 120
    RestartAfterMinutes   = 60
    IdleIntervalSeconds  = 5
    HealthHost           = ''
    LogKeepDays          = 3
    HealthActiveFrom     = '09:30'
    HealthActiveTo       = '22:00'
    RetryDelaySeconds    = 15
    MaxBackoffSeconds    = 300
    HiddenRecovery       = 1
    AutoStartClient      = 1
    AutoPickLine         = 1
    TunnelAdapter        = 'SV-Connection'
    HealthLogMinutes     = 5
    PreferCdp            = 1
}

$configErrors = @()
if (Test-Path $ConfigFile) {
    foreach ($line in (Get-Content -Path $ConfigFile -Encoding UTF8)) {
        if ($line -match '^\s*[#;]' -or $line -match '^\s*$') { continue }
        if ($line -match '^\s*([A-Za-z0-9_]+)\s*=\s*(.*?)\s*$') {
            $k = $matches[1]; $v = $matches[2]
            if (-not $Cfg.ContainsKey($k)) { $configErrors += ('未知配置项，已忽略：' + $k); continue }
            if ($Cfg[$k] -is [int]) {
                $n = 0
                if ([int]::TryParse($v, [ref]$n)) { $Cfg[$k] = $n }
                else { $configErrors += ('配置项 ' + $k + ' 需要数字，当前写的是「' + $v + '」，已用默认值 ' + $Cfg[$k]) }
            }
            else { $Cfg[$k] = $v }
        }
    }
}

# ------------------------------------------------------------------ locate client
function Resolve-ClientExe {
    $candidates = @(
        'C:\Program Files (x86)\NGVONE\Client\html\TopSAP-win32-x64\TopSAP.exe',
        'C:\Program Files\NGVONE\Client\html\TopSAP-win32-x64\TopSAP.exe'
    )
    foreach ($c in $candidates) { if (Test-Path $c) { return $c } }
    foreach ($base in @('C:\Program Files (x86)\NGVONE', 'C:\Program Files\NGVONE')) {
        if (Test-Path $base) {
            $hit = Get-ChildItem $base -Recurse -Filter TopSAP.exe -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($hit) { return $hit.FullName }
        }
    }
    $keys = @(
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )
    foreach ($key in $keys) {
        try {
            $apps = Get-ItemProperty $key -ErrorAction SilentlyContinue |
                Where-Object { $_.DisplayName -match '安全接入|TopSAP|NGVONE' -and $_.InstallLocation }
            foreach ($a in $apps) {
                $hit = Get-ChildItem $a.InstallLocation -Recurse -Filter TopSAP.exe -ErrorAction SilentlyContinue | Select-Object -First 1
                if ($hit) { return $hit.FullName }
            }
        }
        catch { }
    }
    return ''
}

if (-not (Test-Path $Cfg.ClientExe)) {
    $resolvedExe = Resolve-ClientExe
    if ($resolvedExe) { $Cfg.ClientExe = $resolvedExe }
}

# ------------------------------------------------------------------ logging
if (-not $LogFile) { $LogFile = Join-Path $Root 'logs\guard.log' }
$LogDir = Split-Path -Parent $LogFile
if ($LogDir -and -not (Test-Path $LogDir)) { New-Item -ItemType Directory -Force -Path $LogDir | Out-Null }

# Passive diagnostics. Never initiate connections or change recovery decisions here.
$script:diagRun=[guid]::NewGuid().ToString('N').Substring(0,8)
$script:diagFault=''
$script:diagMode=''
$script:diagBoot='未知'
$script:diagNet='未探测'
$script:diagNetTime=''
$script:diagPending=''
$script:diagNetFailed=$null
$script:diagStart=Get-Date
function Get-DiagContext {
    $tag='  [设备='+$diagDevice+' v'+$GuardVersion+' 运行='+$diagRun
    if ($diagFault) { $tag+=' 故障='+$diagFault }
    return $tag+']'
}
function Get-DiagMode($Page) {
    if ($stateReadFailed) { return '读取失败' }
    if (-not $Page) { return '未取得窗口' }
    if ($Page.CaptureFailed) { return '截图失败' }
    return [string]$Page.Mode
}
function Write-DiagMode($Page) {
    $mode=Get-DiagMode $Page
    if ($diagMode -ne $mode) {
        Write-Log ('识别状态变化：'+$mode+' 网卡='+$tunnel.Status)
        $script:diagMode=$mode
    }
}
function Get-DiagStage {
    if ($authBlocked) { return '认证提示，需人工处理' }
    if ($Cfg.HiddenRecovery -ne 1) { return '窗口恢复已关闭' }
    if ($trayPlan.Spent) { return '已用完本次窗口重启机会' }
    if ($trayPlan.Block) { return '表单或提示保护' }
    if (-not $trayPlan.Since) { return '未计时' }
    if ($trayPlan.Note) { return ('最近提示['+$trayPlan.Note+']') }
    return '等待窗口复查'
}
function Get-DiagHealth {
    $now=Get-Date
    $text=' 系统启动='+$diagBoot+' 守护PID='+$PID+' 守护启动='+$diagStart.ToString('MM-dd HH:mm:ss')
    if ($tunnelDownSince) {
        $text+=' 断线起点='+$tunnelDownSince.ToString('MM-dd HH:mm:ss')+' 已观察秒数='+[int](($now-$tunnelDownSince).TotalSeconds)
        if ($diagMode -ne 'cdp') { $text+=' 窗口恢复='+(Get-DiagStage) }
        $text+=' 点击='+$diagClicks+' 复位请求='+$diagRequests+' 启动调用='+$diagRestarts
    }
    $text+=' 探测安排='+$probeReason
    $text+=' 最近探测='+$diagNet+$diagNetTime
    if ($diagPending) { $text+=' 待验证故障='+$diagPending }
    if ($diagMode -in @('未取得窗口','截图失败','读取失败','pixel')) {
        $text+=' 识别='+$diagMode
        if ($Cfg.DebugPort -le 0) { $text+=' 调试端口=关闭' }
        else {
            try {
                $ports=[Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners()
                if (@($ports | Where-Object { $_.Port -eq $Cfg.DebugPort }).Count) { $text+=' 调试端口=有监听' }
                else { $text+=' 调试端口=无监听' }
            } catch { $text+=' 调试端口=未知' }
        }

    }
    return $text
}
function Start-DiagFault($Since,$Nic) {
    if ($diagPending) { Write-Log ('上次故障='+$diagPending+' 尚未确认目标全部可达，已再次断开') }
    $script:diagPending='';$script:diagNetFailed=$null
    $script:diagFault=[guid]::NewGuid().ToString('N').Substring(0,8)
    $script:diagClicks=0;$script:diagRequests=0;$script:diagRestarts=0
    $script:diagNet='断开后未探测';$script:diagNetTime=''
    $script:diagOrigin='运行中检测'
    if ($diagInitial) { $script:diagOrigin='启动时已异常，实际起点未知' }
    Write-Log ('故障开始：'+$diagOrigin+' 网卡='+$Nic.Status+' 适配器='+$Cfg.TunnelAdapter)
}
function Complete-DiagFault($Since) {
    $now=Get-Date
    $script:diagPending=$diagFault
    $script:diagLastCount=-1
    $check='等待探测'
    if (!$healthTargets.Count) { $check='未配置探测目标';$script:diagPending='' }
    elseif (!(($healthFrom -le $healthTo -and $now.TimeOfDay -ge $healthFrom -and $now.TimeOfDay -lt $healthTo) -or
       ($healthFrom -gt $healthTo -and ($now.TimeOfDay -ge $healthFrom -or $now.TimeOfDay -lt $healthTo)))) { $check='探测时段外，待验证' }
    Write-Log ('隧道恢复汇总：'+$diagOrigin+' 起点='+$Since.ToString('yyyy-MM-dd HH:mm:ss')+' 已观察秒数='+[int](($now-$Since).TotalSeconds)+' 确认点击='+$diagClicks+' 复位请求='+$diagRequests+' 客户端启动调用='+$diagRestarts+' 内网='+$check)
    $script:diagNet=$check;$script:diagFault=''
}
function Write-DiagRound([int]$Failures,[int]$Count) {
    $now=Get-Date
    $script:diagNetTime='@'+$now.ToString('MM-dd HH:mm:ss')
    $script:diagNet=([string]($Count-$Failures)+'/'+$Count+'可达')
    if ($Failures -gt 0 -and !$diagNetFailed) { $script:diagNetFailed=$now }
    if ($diagPending -and (!$Failures -or $diagLastCount -ne $Failures)) {
        $script:diagLastCount=$Failures
        Write-Log ('恢复后探测：故障='+$diagPending+' 目标='+$diagNet)
        if (!$Failures) { $script:diagPending='' }
    }
    if (!$Failures -and $diagNetFailed) {
        Write-Log ('内网探测恢复：首次异常至本次全部可达间隔秒数='+[int](($now-$diagNetFailed).TotalSeconds)+'，非实际中断时长')
        $script:diagNetFailed=$null
    }
}


function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    $line = '{0} [{1}] {2}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Level, $Message
    try {
        if ($Message.StartsWith('状态巡检')) { $line+=Get-DiagHealth }
        $line+=Get-DiagContext
    } catch { }
    try { Add-GuardLogLine -Path $LogFile -Line $line }
    catch { Write-Warning ('日志写入失败 ' + $_.Exception.Message) }
    if ($Once -or $Probe) { Write-Host $line }
}

foreach ($ce in $configErrors) { Write-Log $ce 'WARN' }

# ------------------------------------------------------------------ single instance
$PidFile = Join-Path $LogDir 'guard.pid'
if (-not ($Once -or $Probe)) {
    $createdNew = $false
    $mutex = New-Object System.Threading.Mutex($true, 'Local\TopSAPGuard', [ref]$createdNew)
    if (-not $createdNew) { Write-Log '已经有一个守护进程在运行，本实例退出'; exit 0 }
    $script:WrotePid = $false
    try { Set-Content -Path $PidFile -Value $PID -Encoding ASCII; $script:WrotePid = $true } catch { }
}

# ------------------------------------------------------------------ win32
if (-not ('TopSapGuard.Win32' -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
namespace TopSapGuard {
  public class Win32 {
    [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr hWnd, IntPtr hdc, uint flags);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT r);
    [DllImport("user32.dll")] public static extern bool GetClientRect(IntPtr hWnd, out RECT r);
    [DllImport("user32.dll")] public static extern bool ClientToScreen(IntPtr hWnd, ref POINT p);
    [DllImport("user32.dll")] public static extern IntPtr PostMessage(IntPtr hWnd, uint msg, IntPtr w, IntPtr l);
    [DllImport("user32.dll")] public static extern bool IsWindow(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int cmd);
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L; public int T; public int R; public int B; }
    [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X; public int Y; }
  }
}
"@
}
Add-Type -AssemblyName System.Drawing

$RefClientW = 800.0
$RefClientH = 486.0
$ConfirmX = 544; $ConfirmY = 187


function Get-ClientWindow {
    $p = Get-Process -Name TopSAP -ErrorAction SilentlyContinue |
        Where-Object { $_.SessionId -eq $traySession -and $_.Path -eq $Cfg.ClientExe -and $_.MainWindowHandle -ne 0 } |
        Select-Object -First 1
    if ($p) { return $p.MainWindowHandle }
    return [IntPtr]::Zero
}

function Get-AverageColor {
    param($Bitmap, [int]$X, [int]$Y, [int]$Radius = 1)
    $r = 0; $g = 0; $b = 0; $n = 0
    for ($dy = -$Radius; $dy -le $Radius; $dy++) {
        for ($dx = -$Radius; $dx -le $Radius; $dx++) {
            $px = $X + $dx; $py = $Y + $dy
            if ($px -ge 0 -and $py -ge 0 -and $px -lt $Bitmap.Width -and $py -lt $Bitmap.Height) {
                $c = $Bitmap.GetPixel($px, $py)
                $r += $c.R; $g += $c.G; $b += $c.B; $n++
            }
        }
    }
    if ($n -eq 0) { return $null }
    return [pscustomobject]@{ R = [int]($r / $n); G = [int]($g / $n); B = [int]($b / $n) }
}

function Test-White($c) { return ($c -and $c.R -ge 232 -and $c.G -ge 232 -and $c.B -ge 232) }
function Test-Red($c) { return ($c -and $c.R -ge 140 -and ($c.R - $c.G) -ge 50 -and ($c.R - $c.B) -ge 50) }
function Test-DarkRed($c) { return ($c -and $c.R -ge 55 -and $c.R -le 210 -and $c.G -le 70 -and $c.B -le 70) }

function Invoke-ClientClick {
    param([IntPtr]$Hwnd, [int]$X, [int]$Y)
    $lp = [IntPtr](($Y -shl 16) -bor ($X -band 0xFFFF))
    [void][TopSapGuard.Win32]::PostMessage($Hwnd, 0x0200, [IntPtr]::Zero, $lp)   # WM_MOUSEMOVE
    Start-Sleep -Milliseconds 60
    [void][TopSapGuard.Win32]::PostMessage($Hwnd, 0x0201, [IntPtr]1, $lp)        # WM_LBUTTONDOWN
    Start-Sleep -Milliseconds 50
    [void][TopSapGuard.Win32]::PostMessage($Hwnd, 0x0202, [IntPtr]::Zero, $lp)   # WM_LBUTTONUP
}

# ------------------------------------------------------------------ cdp engine
. (Join-Path $Root 'cdp.ps1')
. (Join-Path $Root 'tray-recovery.ps1')
$trayPlan = New-TrayPlan
$traySession = (Get-Process -Id $PID).SessionId

$FormCheckJs = @'
function missingFields() {
    var missing = [];
    var address = document.getElementById('addr');
    var account = document.getElementById('name_1');
    var password = document.getElementById('pwd_1');
    if (!address || !account || !password) return '字段无法识别';
    if (!address.value.trim()) missing.push('网关地址');
    if (!account.value.trim()) missing.push('用户名');
    if (!password.value) missing.push('密码');
    return missing.join('、');
}

function userActive() {
    return !!document.__topSapGuardEdited ||
        Date.now() - document.__topSapGuardLastInput < 60000;
}
function inspectForm() {
    var button = document.getElementById('submitLogin');
    var address = document.getElementById('addr');
    var account = document.getElementById('name_1');
    var password = document.getElementById('pwd_1');
    if (!document.__topSapGuardWatch) {
        document.__topSapGuardWatch = true;
        document.__topSapGuardLastInput = Date.now();
        ['keydown', 'mousedown', 'touchstart', 'paste'].forEach(function (kind) {
            document.addEventListener(kind, function (event) {
                if (event.isTrusted) document.__topSapGuardLastInput = Date.now();
            }, true);
        });
        document.addEventListener('input', function (event) {
            if (event.isTrusted && /^(addr|name_1|pwd_1)$/.test(event.target.id)) {
                document.__topSapGuardEdited = true;
            }
        }, true);
    }
    if (!button || !address || !account || !password) return 'unavailable';
    if (document.__topSapGuardEdited) return 'manual';
    if (!address.value && !account.value && !password.value) return 'empty';
    if (!address.value.trim() || !account.value.trim() || !password.value) return 'partial';
    return button.disabled ? 'busy' : 'ready';
}
'@
$BackupIdentityJs = @'
(function () {
    __FORM_CHECK__
    if (inspectForm() !== 'partial' || userActive() || missingFields() !== '密码') return '';
    return JSON.stringify({
        url:location.href,
        gateway:document.getElementById('addr').value.trim(),
        account:document.getElementById('name_1').value.trim()
    });
})()
'@
$BackupIdentityJs = $BackupIdentityJs.Replace('__FORM_CHECK__', $FormCheckJs)
$BackupFillJs = @'
function (url, gateway, account, backup) {
    __FORM_CHECK__
    if (this !== document || window !== window.top || location.href !== url || location.protocol !== 'file:') return 'skip';
    if (inspectForm() !== 'partial' || userActive() || !backup) return 'skip';
    var popup = document.getElementById('msg_show');
    var lines = document.getElementById('check_line_div');
    if ((popup && popup.classList.contains('in')) || (lines && lines.classList.contains('in'))) return 'skip';
    var input = document.getElementById('pwd_1');
    if (input.type !== 'password' || input.disabled || input.readOnly || input.value || input.offsetParent === null) return 'skip';
    if (document.getElementById('addr').value.trim() !== gateway ||
        document.getElementById('name_1').value.trim() !== account) return 'skip';
    input.value = backup;
    input.dispatchEvent(new Event('input', {bubbles:true}));
    input.dispatchEvent(new Event('change', {bubbles:true}));
    return input.value ? 'filled' : 'skip';
}
'@
$BackupFillJs = $BackupFillJs.Replace('__FORM_CHECK__', $FormCheckJs)

$StateJs = @'
(function(){
  var m=document.getElementById('msg_show');
  var cls=m?(' '+m.className+' '):' ';
  var dialog=cls.indexOf(' in ')>=0 && m && (m.innerText||'').replace(/\s+/g,' ').length>3;
  var txt=dialog?(m.innerText||'').replace(/\s+/g,' ').slice(0,120):'';
  var cl=document.getElementById('check_line_div');
  var lineList=cl?(' '+cl.className+' ').indexOf(' in ')>=0:false;
  var lp=!!document.getElementById('submitLogin');
  __FORM_CHECK__
  if (!lp && location.href.indexOf('/vone/portal/') >= 0) {
      document.__topSapGuardEdited = false;
      document.__topSapGuardReloads = 0;
      document.__topSapGuardLastReload = 0;
  }
  var form = inspectForm();
  var filled = form === 'ready';
  var loading=false;
  try{
    var els=document.querySelectorAll('div,span,label');
    for(var i=0;i<els.length;i++){
      var e=els[i];
      if(e.offsetParent!==null && (e.innerText||'').indexOf('正在加载数据')>=0){ loading=true; break; }
    }
  }catch(e){ }
  return JSON.stringify({form:form,missing:lp ? missingFields() : '',active:userActive(),
      lp:lp,dialog:dialog,txt:txt,lineList:lineList,url:location.href,filled:filled,loading:loading});
})()
'@

$DismissJs = "(function(){var b=document.querySelector('#msg_show .btn-confirm');if(!b){return 'no-button';}b.click();return 'ok';})()"
$StateJs = $StateJs.Replace('__FORM_CHECK__', $FormCheckJs)
$LoginJs = @'
(function () {
    __FORM_CHECK__
    if (inspectForm() !== 'ready' || userActive()) return 'skip';
    var popup = document.getElementById('msg_show');
    if (popup && popup.classList.contains('in')) return 'skip';
    document.getElementById('submitLogin').click();
    return 'ok';
})()
'@
$LoginJs = $LoginJs.Replace('__FORM_CHECK__', $FormCheckJs)
$PickLineJs = "(function(){var a=document.querySelectorAll('#check_line_div .check_line_list');if(!a||!a.length){return 'no-line';}a[0].click();return 'ok';})()"

# optional helpers loaded from the js folder (kept as files so they stay readable)
$GoLoginJs = ''
$AutoFillJs = ''
$IpcProbeJs = ''
$JsDir = Join-Path $Root 'js'
if (Test-Path $JsDir) {
    $f1 = Join-Path $JsDir 'goto-login.js'
    if (Test-Path $f1) { $GoLoginJs = [IO.File]::ReadAllText($f1, [Text.Encoding]::UTF8) }
    $f2 = Join-Path $JsDir 'autofill.js'
    if (Test-Path $f2) { $AutoFillJs = [IO.File]::ReadAllText($f2, [Text.Encoding]::UTF8).Replace('__FORM_CHECK__', $FormCheckJs) }
    $f5 = Join-Path $JsDir 'ipc-probe.js'
    if (Test-Path $f5) { $IpcProbeJs = [IO.File]::ReadAllText($f5, [Text.Encoding]::UTF8) }
}

function Get-AuthCategory([string]$Text) {
    if ($Text -match '锁定|已锁|已冻结|冻结中|被锁') { return '账号锁定' }
    if ($Text -match '停用|禁用') { return '账号停用或禁用' }
    if ($Text -match '用户名或密码|账号或密码|帐号或密码|账号或口令') { return '账号或密码错误' }
    if ($Text -match '(密码|口令).{0,8}(错误|不正确|有误|失败|不匹配)|错误的密码') { return '密码错误' }
    if ($Text -match '即将|将于|将在|天后|剩余|还有' -and $Text -match '到期|过期|失效') {
        if ($Text -match 'undefined|NaN') { return '到期提醒（期限未知）' }
        return '到期提醒（请核实有效期）'
    }
    if ($Text -match '已过期|已到期|已经过期|已经到期|密码过期|账号过期|证书过期|密码到期失效') { return '凭据已到期' }
    if ($Text -match '到期|过期|有效期|即将失效') {
        if ($Text -match 'undefined|NaN') { return '到期提醒（期限未知）' }
        return '到期提醒（请核实有效期）'
    }
    if ($Text -match '验证码|动态口令|短信验证') { return '需要验证' }
    if ($Text -match '密码|账号|帐号|锁定|用户名|证书|认证|口令') { return '其他认证提示' }
    return ''
}

function Test-RestartSafe($Snapshot, [string]$AdapterStatus, [bool]$Blocked) {
    if ($Blocked -or $AdapterStatus -ne 'Disconnected' -or -not $Snapshot) { return $false }
    if ($Snapshot.Mode -ne 'cdp' -or $Snapshot.CaptureFailed -or $Snapshot.Active -ne $false -or
        $Snapshot.Dialog -or $Snapshot.LineList -or $Snapshot.Loading -or $Snapshot.AuthError) { return $false }
    return ($Snapshot.LoginPage -and $Snapshot.FormStatus -in @('empty','ready')) -or
        ($Snapshot.Portal -and -not $Snapshot.LoginPage)
}

function Get-CdpState {
    param($Connection)
    $raw = Invoke-CdpJs -Connection $Connection -Expression $StateJs -TimeoutMs 6000
    $o = $raw | ConvertFrom-Json
    $category = ''
    if ($o.dialog) { $category = Get-AuthCategory $o.txt }
    return [pscustomobject]@{
        Mode      = 'cdp'
        LoginPage = [bool]$o.lp
        Dialog    = [bool]$o.dialog
        Text      = [string]$o.txt
        AuthError = [bool]$category
        Category  = $category
        Missing   = [string]$o.missing
        Active    = $o.active
        FormStatus = [string]$o.form
        Loading = [bool]$o.loading
        LineList  = [bool]$o.lineList
        Filled    = [bool]$o.filled
        Portal    = ($o.url -match 'portal')
        Url       = [string]$o.url
        CaptureFailed = $false
    }
}

# ------------------------------------------------------------------ pixel engine
function Get-PixelState {
    param([IntPtr]$Hwnd)
    if ($Hwnd -eq [IntPtr]::Zero -or -not [TopSapGuard.Win32]::IsWindow($Hwnd)) { return $null }

    $wr = New-Object TopSapGuard.Win32+RECT
    [void][TopSapGuard.Win32]::GetWindowRect($Hwnd, [ref]$wr)
    $w = $wr.R - $wr.L; $h = $wr.B - $wr.T
    if ($w -le 50 -or $h -le 50) { return $null }

    $bmp = New-Object System.Drawing.Bitmap $w, $h
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $hdc = $g.GetHdc()
    $ok = [TopSapGuard.Win32]::PrintWindow($Hwnd, $hdc, 2)
    $g.ReleaseHdc($hdc)
    $g.Dispose()

    if (-not $ok) {
        $bmp.Dispose()
        return [pscustomobject]@{
            Mode = 'pixel'; LoginPage = $false; Dialog = $false; Text = '';
            AuthError = $false; LineList = $false; Filled = $false; Portal = $false;
            Url = ''; CaptureFailed = $true
        }
    }

    try {
        $cr = New-Object TopSapGuard.Win32+RECT
        [void][TopSapGuard.Win32]::GetClientRect($Hwnd, [ref]$cr)
        $pt = New-Object TopSapGuard.Win32+POINT
        [void][TopSapGuard.Win32]::ClientToScreen($Hwnd, [ref]$pt)
        $ox = $pt.X - $wr.L
        $oy = $pt.Y - $wr.T
        $sx = $cr.R / $RefClientW
        $sy = $cr.B / $RefClientH
        if ($sx -le 0 -or $sy -le 0) { return $null }

        $iHdr = Get-AverageColor $bmp ($ox + [int](347 * $sx)) ($oy + [int](34 * $sy))
        $iBody = Get-AverageColor $bmp ($ox + [int](541 * $sx)) ($oy + [int](163 * $sy))
        $iBtn = Get-AverageColor $bmp ($ox + [int](544 * $sx)) ($oy + [int](187 * $sy))
        $iLog1 = Get-AverageColor $bmp ($ox + [int](120 * $sx)) ($oy + [int](337 * $sy))
        $iLog2 = Get-AverageColor $bmp ($ox + [int](261 * $sx)) ($oy + [int](337 * $sy))
        $iLog3 = Get-AverageColor $bmp ($ox + [int](405 * $sx)) ($oy + [int](337 * $sy))
        # portal page has a dark red left sidebar, the login page is blank there
        $iSide = Get-AverageColor $bmp ($ox + [int](40 * $sx)) ($oy + [int](100 * $sy))

        $loginPage = (Test-DarkRed $iLog1) -and (Test-DarkRed $iLog2) -and (Test-DarkRed $iLog3) -and (-not (Test-DarkRed $iSide))
        $dialog = $loginPage -and (Test-White $iHdr) -and (Test-White $iBody) -and (Test-Red $iBtn)

        return [pscustomobject]@{
            Mode = 'pixel'
            LoginPage = $loginPage
            Dialog    = $dialog
            Text      = ''
            AuthError = $false
            LineList  = $false
            Filled    = $false
            Portal    = (-not $loginPage)
            Url       = ''
            CaptureFailed = $false
            Hwnd      = $Hwnd
            ScaleX    = $sx
            ScaleY    = $sy
            Probe     = ('几何 {0}x{1} 偏移 {2},{3} 缩放 {4:0.00}x{5:0.00} | 标题 {6},{7},{8} 正文 {9},{10},{11} 按钮 {12},{13},{14} 登录条 {15},{16},{17}/{18},{19},{20}/{21},{22},{23} 侧栏 {24},{25},{26}' -f `
                    $w, $h, $ox, $oy, $sx, $sy,
                $iHdr.R, $iHdr.G, $iHdr.B, $iBody.R, $iBody.G, $iBody.B, $iBtn.R, $iBtn.G, $iBtn.B,
                $iLog1.R, $iLog1.G, $iLog1.B, $iLog2.R, $iLog2.G, $iLog2.B, $iLog3.R, $iLog3.G, $iLog3.B,
                $iSide.R, $iSide.G, $iSide.B)
        }
    }
    finally {
        $bmp.Dispose()
    }
}

# ------------------------------------------------------------------ state
$script:Conn = $null

function Get-State {
    if ($Cfg.DebugPort -gt 0) {
        try {
            if (-not $script:Conn -or $script:Conn.Ws.State -ne [System.Net.WebSockets.WebSocketState]::Open) {
                $script:Conn = New-CdpConnection -Port $Cfg.DebugPort -TimeoutMs 3000
            }
            return Get-CdpState -Connection $script:Conn
        }
        catch {
            if ($script:Conn) { Close-CdpConnection $script:Conn; $script:Conn = $null }
        }
    }
    $hwnd = Get-ClientWindow
    if ($hwnd -eq [IntPtr]::Zero) { return $null }
    return Get-PixelState -Hwnd $hwnd
}

# ------------------------------------------------------------------ actions
function Invoke-Dismiss {
    param($State)
    if ($State.Mode -eq 'cdp') {
        if (-not $script:Conn) { return 'no-connection' }
        return Invoke-CdpJs -Connection $script:Conn -Expression $DismissJs -TimeoutMs 6000
    }
    Invoke-ClientClick -Hwnd $State.Hwnd -X ([int]($ConfirmX * $State.ScaleX)) -Y ([int]($ConfirmY * $State.ScaleY))
    return 'ok'
}

function Invoke-Login {
    param($State)
    if ($State.Mode -eq 'cdp') {
        if (-not $script:Conn) { return 'no-connection' }
        return Invoke-CdpJs -Connection $script:Conn -Expression $LoginJs -TimeoutMs 6000
    }
    return 'skip'
}
 
function Invoke-PickLine {
    param($State)
    if ($State.Mode -eq 'cdp') {
        if (-not $script:Conn) { return 'no-connection' }
        return Invoke-CdpJs -Connection $script:Conn -Expression $PickLineJs -TimeoutMs 6000
    }
    return 'skip'
}

function Invoke-GoLogin {
    param($State)
    if ($State.Mode -eq 'cdp' -and $script:GoLoginJs) {
        if (-not $script:Conn) { return 'no-connection' }
        return Invoke-CdpJs -Connection $script:Conn -Expression $script:GoLoginJs -TimeoutMs 8000
    }
    return 'skip'
}

function Invoke-AutoFill {
    param($State)
    if ($State.Mode -eq 'cdp' -and $script:AutoFillJs) {
        if (-not $script:Conn) { return 'no-connection' }
        return Invoke-CdpJs -Connection $script:Conn -Expression $script:AutoFillJs -TimeoutMs 20000
    }
    return 'skip'
}

function Test-BackupTarget($Connection, [string]$PageUrl) {
    if (-not $Connection -or -not $Connection.VpnOwner -or $Connection.Ws.State -ne 'Open') { return $false }
    $owner = Get-TopSapListener $Cfg.DebugPort
    if (-not $owner -or $owner -ne $Connection.VpnOwner) { return $false }
    $uri = [uri]$PageUrl
    if (-not $uri.IsFile -or $uri.IsUnc -or $uri.Host -or $uri.Query -or $uri.UserInfo) { return $false }
    $path = [IO.Path]::GetFullPath($uri.LocalPath)
    $folder = [IO.Path]::GetDirectoryName($owner.Split('|')[2]) + '\'
    return $path.StartsWith($folder,[StringComparison]::OrdinalIgnoreCase) -and
        [IO.Path]::GetFileName($path) -ieq 'index.html'
}

function Invoke-ManualBackup($Snapshot) {
    if ($Snapshot.Mode -ne 'cdp' -or $Snapshot.Active -ne $false -or $Snapshot.Dialog -or
        $Snapshot.Loading -or $Snapshot.LineList -or $Snapshot.Missing -ne '密码' -or
        $Snapshot.FormStatus -ne 'partial' -or $authBlocked) { return 'skip' }
    $stored = $null
    try {
        $connection = $script:Conn
        if (-not (Test-BackupTarget $connection $Snapshot.Url)) { return 'unverified' }
        $identity = Invoke-CdpJs -Connection $connection -Expression $script:BackupIdentityJs -TimeoutMs 3000
        if (-not $identity) { return 'skip' }
        $info = $identity | ConvertFrom-Json
        if ($info.url -cne $Snapshot.Url -or -not $info.gateway -or -not $info.account) { return 'skip' }
        if (-not ('TopSapManualBackup' -as [type])) {
            Add-Type -Path (Join-Path $Root 'manual-backup.cs') -ErrorAction Stop
        }
        $stored = [TopSapManualBackup]::ForLogin($info.gateway,$info.account)
        if (-not $stored) { return 'no-match' }
        if ((Get-TunnelInfo).Status -ne 'Disconnected' -or -not (Test-BackupTarget $connection $info.url)) { return 'skip' }
        $pageObject = Invoke-CdpMethod -Connection $connection -Method 'Runtime.evaluate' -Params @{expression='document';returnByValue=$false;objectGroup='guard-backup'} -TimeoutMs 3000
        if (-not $pageObject.result.objectId) { return 'skip' }
        $request = @{
            functionDeclaration = $script:BackupFillJs
            objectId = $pageObject.result.objectId
            returnByValue = $true
            arguments = @(
                @{value = $info.url}
                @{value = $info.gateway}
                @{value = $info.account}
                @{value = (New-Object Net.NetworkCredential('', $stored)).Password}
            )
        }
        $reply = Invoke-CdpMethod -Connection $connection -Method 'Runtime.callFunctionOn' -Params $request -TimeoutMs 4000
        if ($reply.result.value -eq 'filled') { return 'filled' }
        return 'skip'
    } catch { return 'unavailable' }
    finally {
        if ($stored) { $stored.Dispose() }
        $request = $null
        if ($pageObject) {
            try { $null = Invoke-CdpMethod -Connection $connection -Method 'Runtime.releaseObjectGroup' -Params @{objectGroup='guard-backup'} -TimeoutMs 2000 } catch { }
        }
    }
}

function Trim-Logs {
    if ([int]$Cfg.LogKeepDays -le 0) { return }
    $cut = (Get-Date).AddDays(-[int]$Cfg.LogKeepDays)
    $cut = $cut.AddTicks(-($cut.Ticks % [TimeSpan]::TicksPerSecond))
    foreach ($name in @('guard.log', 'watchdog.log', 'service-reset.log')) {
        foreach ($suffix in @('', '.1')) {
            $path = Join-Path $LogDir ($name + $suffix)
            try {
                $count = Remove-ExpiredGuardLines -Path $path -Cutoff $cut
                if ($count -gt 0) { Write-Log ('日志清理 ' + $name + $suffix + '，删除过期行数 ' + $count) }
            }
            catch { Write-Log ('日志清理失败 ' + $name + $suffix + '，' + $_.Exception.Message) 'WARN' }
        }
    }
}

function Test-HealthHost {
    param([string]$HostName, [int]$Port)
    try {
        $c = New-Object Net.Sockets.TcpClient
        try {
            $task = $c.ConnectAsync($HostName, $Port)
            if (-not $task.Wait(5000)) { return $false }
            return $c.Connected
        }
        finally { $c.Close() }
    }
    catch { return $false }
}

function Invoke-ClickCancel {
    param($State)
    if ($State.Mode -ne 'cdp' -or -not $script:Conn) { return 'skip' }
    $js = "(function(){var a=document.querySelectorAll('button,span,a,div');for(var i=0;i<a.length;i++){var e=a[i];var t=(e.innerText||'').trim();if(/^\u53D6\u6D88$/.test(t)&&e.offsetParent!==null&&e.children.length<=1){e.click();return 'clicked:'+e.tagName;}}return 'not-found';})()"
    try { return Invoke-CdpJs -Connection $script:Conn -Expression $js -TimeoutMs 6000 } catch { return 'err' }
}

function Invoke-IpcProbe {
    param($State)
    if (-not $script:IpcProbeJs -or $State.Mode -ne 'cdp' -or -not $script:Conn) { return 'skip' }
    try { return Invoke-CdpJs -Connection $script:Conn -Expression $script:IpcProbeJs -TimeoutMs 8000 }
    catch { return 'timeout' }
}

function Get-TunnelInfo {
    # .NET instead of Get-NetAdapter: the CIM cmdlet costs ~640 ms per call,
    # this costs ~10 ms, and the guard calls it every 30 seconds.
    try {
        $nics = [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()
        $hit = $null
        foreach ($n in $nics) { if ($n.Name -eq $Cfg.TunnelAdapter) { $hit = $n; break } }
        if (-not $hit) {
            foreach ($n in $nics) {
                if ($n.Description -match 'SV-Connection|TopSAP|NGVONE|SecVPN|SSL VPN') { $hit = $n; break }
            }
        }
        if (-not $hit) { return [pscustomobject]@{ Status = 'absent'; Ip = '' } }
        $st = 'Disconnected'
        if ($hit.OperationalStatus -eq [System.Net.NetworkInformation.OperationalStatus]::Up) { $st = 'Up' }
        $ip = ''
        foreach ($ua in $hit.GetIPProperties().UnicastAddresses) {
            if ($ua.Address.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) { continue }
            $ip = $ua.Address.ToString()
            if ($ip -notmatch '^(169\.254\.|127\.|0\.)') { break }
        }
        if ($st -eq 'Up' -and (-not $ip -or $ip -match '^(169\.254\.|127\.|0\.)')) {
            $st = 'WaitingForIPv4'
        }
        return [pscustomobject]@{ Status = $st; Ip = $ip }
    }
    catch {
        return [pscustomobject]@{ Status = 'absent'; Ip = '' }
    }
}
function Start-Client {
    if ($diagFault) { $script:diagRestarts++ }
    Write-Log '客户端启动：进入启动流程，等待窗口确认'
    if (-not (Test-Path $Cfg.ClientExe)) {
        Write-Log ('找不到客户端：' + $Cfg.ClientExe) 'ERROR'
        return $false
    }
    $dir = Split-Path -Parent $Cfg.ClientExe
    $usePort = ($Cfg.DebugPort -gt 0)

    for ($attempt = 1; $attempt -le 2; $attempt++) {
        $proc = $null
        try {
            if ($usePort) {
                $proc = Start-Process -FilePath $Cfg.ClientExe -ArgumentList ('--remote-debugging-port=' + $Cfg.DebugPort) -WorkingDirectory $dir -PassThru
            }
            else {
                $proc = Start-Process -FilePath $Cfg.ClientExe -WorkingDirectory $dir -PassThru
            }
        }
        catch {
            Write-Log ('启动客户端失败：' + $_.Exception.Message) 'ERROR'
            return $false
        }
        for ($i = 0; $i -lt 12; $i++) {
            Start-Sleep -Seconds 1
            if (Get-ClientWindow) { Write-Log ('客户端已启动，检测到窗口，启动进程PID='+$proc.Id+' 调试端口参数='+$usePort+'，待确认隧道'); return $true }
            if ($proc -and $proc.HasExited) { break }
        }
        if ($proc -and $proc.HasExited) {
            Write-Log ('客户端启动后立刻退出（退出码 ' + $proc.ExitCode + '），改用普通方式再试一次') 'WARN'
        }
        else {
            Write-Log '客户端启动后 12 秒内没有出现窗口，改用普通方式再试一次' 'WARN'
        }
        $usePort = $false
    }
    Write-Log '客户端启动失败（两种方式都没起来）' 'ERROR'
    return $false
}

function Get-BackoffSeconds {
    param([int]$Failures)
    $n = [Math]::Min([Math]::Max($Failures - 1, 0), 8)
    $d = $Cfg.RetryDelaySeconds * [Math]::Pow(2, $n)
    if ($d -gt $Cfg.MaxBackoffSeconds) { $d = $Cfg.MaxBackoffSeconds }
    if ($d -lt $Cfg.RetryDelaySeconds) { $d = $Cfg.RetryDelaySeconds }
    return [int]$d
}

# ------------------------------------------------------------------ main
$failures = 0
$nextAttemptAt = [DateTime]::MinValue
$loginSince = $null
$missingSince = $null
$hiddenSince = $null
$tunnelDownSince = $null
$lastHealth = [DateTime]::MinValue
$lastTunnelCheck = [DateTime]::MinValue
$lastForceLogin = [DateTime]::MinValue
$authBlocked = $false
$backupUsed = $false
$lastBackupStatus = ''
$previousCategory = ''
$previousMissing = ''
$permit = Join-Path $Root 'logs\service-reset.ready'
$pendingReset = Join-Path $Root 'logs\service-reset.request'
$lastQuietWarn = [DateTime]::MinValue
$ipcFails = 0
$loadingSince = $null
$healthFails = 0
$lastPartial = $false
$healthFrom = [timespan]::Parse("09:30")
$healthTo = [timespan]::Parse("22:00")
try { if ($Cfg.HealthActiveFrom) { $healthFrom = [timespan]::Parse([string]$Cfg.HealthActiveFrom) } } catch { }
try { if ($Cfg.HealthActiveTo) { $healthTo = [timespan]::Parse([string]$Cfg.HealthActiveTo) } } catch { }
$lastTrim = [DateTime]::MinValue
$resetWarned = $false
$lastHealthProbe = [DateTime]::MinValue
$healthTargets = @()
if ($Cfg.HealthHost) {
    foreach ($item in ([string]$Cfg.HealthHost).Split(',')) {
        $s = $item.Trim()
        if (-not $s) { continue }
        $hp = $s.Split(':')
        $hn = $hp[0].Trim()
        $hpn = 80
        if ($hp.Count -gt 1) { [void][int]::TryParse($hp[1].Trim(), [ref]$hpn) }
        if ($hpn -le 0) { $hpn = 80 }
        if ($hn) { $healthTargets += [pscustomobject]@{ Host = $hn; Port = $hpn } }
    }
}
$lastIpcProbe = [DateTime]::MinValue
$lastResetRequest = [DateTime]::MinValue
$lastClientRestart = [DateTime]::MinValue
$tunnel = Get-TunnelInfo
$diagInitial=$true
try { $diagBoot=(Get-CimInstance Win32_OperatingSystem -Property LastBootUpTime -ErrorAction Stop).LastBootUpTime.ToString('yyyy-MM-dd HH:mm:ss') } catch { }
Trim-Logs
$lastTrim = Get-Date
Write-Log ('守护进程启动 v' + $GuardVersion + '：间隔=' + $Cfg.CheckIntervalSeconds + 's 重试=' + $Cfg.RetryDelaySeconds + 's 最大退避=' + $Cfg.MaxBackoffSeconds + 's 调试端口=' + $Cfg.DebugPort + ' 断线判定=' + $Cfg.TunnelDownSeconds + 's 空闲间隔=' + $Cfg.IdleIntervalSeconds + 's')
if (-not ($Once -or $Probe)) {
    Set-Content -LiteralPath (Join-Path $LogDir 'guard.ready') -Value ($PID.ToString() + '|' + $GuardVersion) -Encoding ASCII -ErrorAction Stop
}


# --- one-time: prefer the debug port, so a hidden (tray) client stays controllable ---
if ($Cfg.PreferCdp -eq 1 -and $Cfg.DebugPort -gt 0 -and $Cfg.AutoStartClient -eq 1 -and -not ($Once -or $Probe)) {
    $cdpOk = $false
    try {
        $probeConn = New-CdpConnection -Port $Cfg.DebugPort -TimeoutMs 2500
        Close-CdpConnection $probeConn
        $cdpOk = $true
    }
    catch { }
    if ($cdpOk) {
        Write-Log '客户端已带调试端口，使用精确识别（cdp）'
    }
    elseif (Get-Process -Name TopSAP -ErrorAction SilentlyContinue) {
        Write-Log '精确识别暂不可用，保留现有客户端。请在方便时退出并重新打开 TopSAP' 'WARN'
    }
}

function Get-TraySummary([string]$Link,[bool]$Scheduled,[bool]$Checked,[bool]$Failed) {
    if ($Link -eq 'Disconnected') { return @(2,'VPN 隧道已断开') }
    if ($Link -eq 'WaitingForIPv4') { return @(1,'正在等待内网地址') }
    if ($Link -ne 'Up') { return @(1,'未确认 VPN 网卡状态') }
    if ($Scheduled -and $Checked -and $Failed) { return @(1,'隧道已连接，内网探测异常') }
    if ($Scheduled -and $Checked) { return @(0,'隧道已连接，探测目标可达') }
    return @(0,'VPN 隧道已连接')
}
$trayEnabled=$false
if (!$Once -and !$Probe -and [Environment]::UserInteractive) {
    try {
        Add-Type -Path (Join-Path $Root 'guard-tray.cs') -ReferencedAssemblies 'System.Drawing.dll','System.Windows.Forms.dll','System.dll' -ErrorAction Stop
        [GuardTray]::Start($Root,$GuardVersion)
        $trayEnabled=$true
    } catch { Write-Log '托盘初始化失败，保留后台守护' 'WARN' }
}


Write-Log ('启动环境：系统启动='+$diagBoot+' 守护PID='+$PID+' 窗口恢复='+$Cfg.HiddenRecovery+' 自动启动='+$Cfg.AutoStartClient+' 自动登录='+$Cfg.AutoReloginWhenIdle+' 探测时段='+$Cfg.HealthActiveFrom+'至'+$Cfg.HealthActiveTo+' 目标数='+$healthTargets.Count+' 日志天数='+$Cfg.LogKeepDays)
while ($true) {
    # ---- keep only the last N days of logs
    if (((Get-Date) - $lastTrim).TotalHours -ge 24) {
        Trim-Logs
        $lastTrim = Get-Date
    }
    # Check more often while disconnected to avoid acting on stale status.
    $refreshSeconds = 30
    if ($tunnelDownSince) { $refreshSeconds = 5 }
    if (((Get-Date) - $lastTunnelCheck).TotalSeconds -ge $refreshSeconds) {
        $lastTunnelCheck = Get-Date
        $t = Get-TunnelInfo
        if ($t.Status -eq 'Up') {
            if ($tunnelDownSince) {
                $lastClientRestart = [DateTime]::MinValue
                Write-Log ('隧道已恢复，内网IP=' + $t.Ip + '，待验证内网连通性')
                Complete-DiagFault $tunnelDownSince
                $tunnelDownSince = $null
                $backupUsed = $false
                $lastBackupStatus = ''
                $ipcFails = 0
                $lastHealthProbe = [DateTime]::MinValue
                $nextAttemptAt = [DateTime]::MinValue
                $failures = 0
            }
            if (Test-Path -LiteralPath $pendingReset) {
                try {
                    Remove-Item -LiteralPath $pendingReset -ErrorAction Stop
                    Write-Log '网卡已恢复，撤销未执行的复位请求'
                } catch { Write-Log '待处理复位请求可能已被取走，请核对复位日志' 'WARN' }
            }
        }
        elseif (-not $tunnelDownSince) {
            $tunnelDownSince = Get-Date
            Start-DiagFault $tunnelDownSince $t
            Write-Log ('隧道断开（网卡=' + $t.Status + '）') 'WARN'
        }
        $diagInitial=$false
        $tunnel = $t
    }
    $tunnelUp = ($tunnel.Status -eq 'Up')

    # A round covers every configured endpoint. An application outage alone
    # must not tear down an active tunnel.
    $clockNow = (Get-Date).TimeOfDay
    $inWindow = $clockNow -ge $healthFrom -and $clockNow -lt $healthTo
    if ($healthFrom -gt $healthTo) {
        $inWindow = $clockNow -ge $healthFrom -or $clockNow -lt $healthTo
    }
    $probeReason='等待下一轮'
    if (!$tunnelUp) { $probeReason='网卡未就绪' }
    elseif (!$inWindow) { $probeReason='探测时段外' }
    elseif (!$healthTargets.Count) { $probeReason='未配置目标' }
    elseif ($Probe) { $probeReason='诊断模式' }
    if (-not $tunnelUp -or -not $inWindow) {
        $diagNetFailed=$null
        $healthFails = 0
        $lastHealthProbe = [DateTime]::MinValue
    }
    elseif (!$Probe -and $healthTargets.Count -gt 0 -and ((Get-Date) - $lastHealthProbe).TotalSeconds -ge 240) {
        $probeReason="本轮已检查"
        $firstRound = $lastHealthProbe -eq [DateTime]::MinValue
        $lastHealthProbe = Get-Date
        $unreachable = @()
        foreach ($target in $healthTargets) {
            if (-not (Test-HealthHost -HostName $target.Host -Port $target.Port)) {
                $unreachable += ($target.Host + ':' + $target.Port)
            }
        }
        Write-DiagRound $unreachable.Count $healthTargets.Count
        if ($unreachable.Count -eq $healthTargets.Count) {
            $healthFails++
            Write-Log ('内网探测全部失败（连续 ' + $healthFails + ' 轮），网卡仍为 Up，保留连接。目标 ' + ($unreachable -join ', ')) 'WARN'
        }
        else {
            if ($unreachable.Count) {
                Write-Log ('部分内网目标不可达，其他目标可达。失败目标 ' + ($unreachable -join ', ')) 'WARN'
            }
            elseif ($firstRound -or $healthFails -gt 0 -or $lastPartial) {
                Write-Log '本轮全部内网目标可达'
            }
            $healthFails = 0
        }
        $lastPartial = $unreachable.Count -gt 0
    }
    $state = $null
    $stateReadFailed = $false
    try { $state = Get-State }
    catch { $stateReadFailed=$true; Write-Log ('读取状态失败：' + $_.Exception.GetType().Name) 'WARN' }

    Write-DiagMode $state
    if ($trayEnabled) {
        try {
            if ([GuardTray]::Error) { throw 'tray' }
            $summary=Get-TraySummary $tunnel.Status $inWindow ($lastHealthProbe -ne [datetime]::MinValue) ([bool]$lastPartial)
            $note=$diagNet+$diagNetTime
            if (!$inWindow) { $note='时段外，最近 '+$note }
            elseif (!$healthTargets.Count) { $note='未配置目标' }
            $engineLabel=switch ($diagMode) { 'cdp' {'精确模式'} 'pixel' {'截图模式'} default {$diagMode} }
            [GuardTray]::Publish($summary[0],$summary[1],$note,$engineLabel)
        } catch { $trayEnabled=$false; Write-Log '托盘状态更新失败，后台守护继续运行' 'WARN' }
    }
    try {
        if (-not $stateReadFailed) {
            if (-not $state -and $tunnel.Status -eq 'Disconnected' -and
                -not (Get-Process -Name TopSAP -ErrorAction SilentlyContinue | Where-Object { $_.SessionId -eq $traySession })) {
                $trayPlan.Since=$null
            } else { Invoke-TrayRecovery $trayPlan $state $tunnel.Status (Get-Date) }
        }
    } catch { Write-TrayNote $trayPlan ('恢复检查失败，保留客户端，请核对环境。' + $_.Exception.Message) }

    # A pending SYSTEM reset requires a recent observation from the interactive session.
    if (Test-Path -LiteralPath $pendingReset) {
        if (Test-RestartSafe $state $tunnel.Status $authBlocked) {
            try { [IO.File]::WriteAllText($permit, [DateTime]::UtcNow.Ticks.ToString()) }
            catch { Write-Log '复位确认写入失败，暂缓复位' 'WARN' }
        }
        else {
            Remove-Item -LiteralPath $permit -Force -ErrorAction SilentlyContinue
        }
    }
    elseif (Test-Path -LiteralPath $permit) {
        Remove-Item -LiteralPath $permit -Force -ErrorAction SilentlyContinue
    }
    # ---- window not inspectable (hidden to tray, or capture failed)
    if (-not $state -or $state.CaptureFailed) {
        $clientProcs = Get-Process -Name TopSAP -ErrorAction SilentlyContinue | Where-Object { $_.SessionId -eq $traySession }
        if ($clientProcs) {
            if (-not $hiddenSince) {
                $hiddenSince = Get-Date
                Write-Log '客户端窗口不可见或无法读取，继续检查网卡与页面' 'WARN'
            }
            $missingSince = $null
            if (((Get-Date) - $lastHealth).TotalMinutes -ge $Cfg.HealthLogMinutes) {
                $lastHealth = Get-Date
                Write-Log ('状态巡检：v' + $GuardVersion + ' 窗口不可见 恢复开关=' + $Cfg.HiddenRecovery + ' 网卡=' + $tunnel.Status + ' 内网IP=' + $tunnel.Ip + ' 登录尝试次数=' + $failures)
            }
        }
        elseif ($Cfg.AutoStartClient -eq 1) {
            if (-not $missingSince) { $missingSince = Get-Date; Write-Log '客户端未运行，等待 30 秒后尝试启动' }
            elseif (((Get-Date) - $missingSince).TotalSeconds -ge 30) {
                $started = Start-Client
                $missingSince = $null
                if (-not $started) {
                    Write-Log '客户端没能起来，2 分钟后再试' 'WARN'
                    Start-Sleep -Seconds 120
                }
            }
        }
        if ($Once -or $Probe) { break }
        $hidSleep = $Cfg.CheckIntervalSeconds
        if ($tunnelUp) { $hidSleep = [Math]::Max($hidSleep, $Cfg.IdleIntervalSeconds) }
        Start-Sleep -Seconds $hidSleep
        continue
    }
    if ($hiddenSince) {
        Write-Log ('客户端页面已可读取，继续判断（引擎=' + $state.Mode + '）')
        $hiddenSince = $null
    }
    $missingSince = $null

    if ($Probe) {
        Write-Host ('模式=' + $state.Mode + ' 登录页=' + $state.LoginPage + ' 弹窗=' + $state.Dialog + ' 已填充=' + $state.Filled + ' 文字=' + $state.Text)
        if ($state.PSObject.Properties['Probe'] -and $state.Probe) { Write-Host $state.Probe }
        if ($state.Mode -eq 'cdp') { Write-Host ('url=' + $state.Url) }
        Write-Host ('隧道=' + $tunnel.Status + ' ' + $tunnel.Ip)
        break
    }

    # ---- transitions
    if ($state.LoginPage -and -not $loginSince) {
        $loginSince = Get-Date
        Write-Log '检测到未连接（登录页）'
    }
    if (-not $state.LoginPage -and $loginSince) {
        $loginSince = $null
        Write-Log '已离开登录页，以网卡检查结果为准'
    }

    if ($state.AuthError) {
        $authBlocked = $true
        if ($state.Category -ne $previousCategory) {
            Write-Log ('认证提示分类=' + $state.Category + '，暂停自动提交，请人工核实') 'WARN'
        }
    }
    $previousCategory = $state.Category
    if ($state.Mode -eq 'cdp' -and $state.LoginPage) {
        if ($state.Missing -and $state.Missing -ne $previousMissing -and -not $state.Loading) {
            if ($state.FormStatus -eq 'unavailable') {
                Write-Log '无法识别登录字段，暂停操作，请人工检查客户端页面' 'WARN'
            }
            else {
                Write-Log ('登录表单缺少字段=' + $state.Missing + '，保留已有输入。若未自动恢复，请手动补全并登录') 'WARN'
            }
        }
        if (-not $state.Loading) { $previousMissing = $state.Missing }
    }
    else { $previousMissing = '' }
    if ($tunnelUp -and $state.Mode -eq 'cdp' -and $state.Portal -and -not $state.Dialog) {
        $authBlocked = $false
        $lastClientRestart = [DateTime]::MinValue
    }
    # ---- health line
    if (((Get-Date) - $lastHealth).TotalMinutes -ge $Cfg.HealthLogMinutes) {
        $lastHealth = Get-Date
        Write-Log ('状态巡检：v' + $GuardVersion + ' 引擎=' + $state.Mode + ' 登录页=' + $state.LoginPage + ' 弹窗=' + $state.Dialog +
            ' 已填充=' + $state.Filled + ' 网卡=' + $tunnel.Status + ' 内网IP=' + $tunnel.Ip + ' 登录尝试次数=' + $failures)
    }

    # Only a confirmed empty, unattended form is eligible for one fallback restart.
    if ($Cfg.RestartAfterMinutes -gt 0 -and $tunnelDownSince -and $state.FormStatus -eq 'empty' -and
        (Test-RestartSafe $state $tunnel.Status $authBlocked) -and $lastClientRestart -eq [DateTime]::MinValue) {
        $downMin = ((Get-Date) - $tunnelDownSince).TotalMinutes
        if ($downMin -ge $Cfg.RestartAfterMinutes) {
            $session = (Get-Process -Id $PID).SessionId
            $clients = @(Get-Process -Name TopSAP -ErrorAction SilentlyContinue |
                Where-Object { $_.SessionId -eq $session -and $_.Path -eq $Cfg.ClientExe })
            $review = $null
            try { $review = Get-State } catch { Write-Log '重启前无法复查表单，跳过重启' 'WARN' }
            if ($clients.Count -gt 0 -and $review.FormStatus -eq 'empty' -and
                (Test-RestartSafe $review (Get-TunnelInfo).Status $authBlocked)) {
                $lastClientRestart = Get-Date
                Write-Log ('已连续断开 ' + [int]$downMin + ' 分钟仍未恢复，重启一次客户端（清掉残留会话，让登录页重新载入账号）') 'WARN'
                $clients | Stop-Process -Force -ErrorAction SilentlyContinue
                Start-Sleep -Seconds 3
                Start-Client | Out-Null
                if ($Once) { break }
                Start-Sleep -Seconds 5
                continue
            }
        }
    }
    # ---- stuck at "正在加载数据": the login call never comes back.
    if ($state.Loading -and $state.Mode -eq 'cdp' -and -not $state.Active -and -not $authBlocked) {
        if (-not $loadingSince) { $loadingSince = Get-Date }
        elseif (((Get-Date) - $loadingSince).TotalSeconds -ge 60) {
            $loadingSince = Get-Date
            $r = Invoke-ClickCancel -State $state
            Write-Log ('登录卡在「正在加载数据」超过 60 秒，已点取消：' + $r) 'WARN'
        }
    }
    else { $loadingSince = $null }
    # Legacy installation requests cannot verify who is using the client.
    $reqFile = Join-Path $Root 'logs\restart-client.request'
    if (Test-Path $reqFile) {
        Remove-Item $reqFile -Force -ErrorAction SilentlyContinue
        Write-Log '已忽略旧安装重启请求，保留正在运行的客户端'
    }
    # ---- wedged service: the client IPC stops answering while the tunnel is down.
    #      Only a service restart clears it, and that needs admin, so leave a
    #      request for the SYSTEM task installed by setup-service-reset.cmd.
    if ((Test-RestartSafe $state $tunnel.Status $authBlocked) -and $tunnelDownSince -and
        ((Get-Date) - $tunnelDownSince).TotalSeconds -ge 300 -and
        ((Get-Date) - $lastIpcProbe).TotalSeconds -ge 60 -and
        ((Get-Date) - $lastResetRequest).TotalMinutes -ge 30) {
        $lastIpcProbe = Get-Date
        $ipc = Invoke-IpcProbe -State $state
        if ($ipc -eq 'timeout') {
            $ipcFails++
            Write-Log ('客户端接口无响应（连续 ' + $ipcFails + ' 次）') 'WARN'
            if ($ipcFails -ge 3) {
                $ipcFails = 0
                $lastResetRequest = Get-Date
                try {
                    if (-not (Test-Path (Join-Path $Root 'logs\service-reset.enabled'))) {
                        if (-not $resetWarned) { $resetWarned = $true; Write-Log '复位通道未启用（缺 service-reset.enabled），跳过复位请求；用管理员运行一次 install.cmd 可启用' 'WARN' }
                    }
                    else {
                        Remove-Item -LiteralPath $permit -Force -ErrorAction SilentlyContinue
                        Set-Content -LiteralPath (Join-Path $Root 'logs\service-reset.request') -Encoding UTF8 -ErrorAction Stop -Value ('接口无响应，隧道断开 ' + [int]((Get-Date) - $tunnelDownSince).TotalMinutes + ' 分钟')
                        $script:diagRequests++
                        $rid='未知'
                        try { $rid=(Get-Item -LiteralPath $pendingReset -ErrorAction Stop).LastWriteTimeUtc.Ticks } catch { }
                        Write-Log ('已提交服务复位请求，执行结果见 service-reset.log 请求号='+$rid) 'WARN'
                    }
                }
                catch { Write-Log ('提交复位请求失败：' + $_.Exception.Message) 'WARN' }
            }
        }
        else { $ipcFails = 0 }
    }
    # ---- watchdog: tunnel is down but the UI still shows the portal -> push it back to the login page
    if ($state.Mode -eq 'cdp' -and $state.Active -and $state.FormStatus -ne 'manual' -and -not $authBlocked) {
        if ($Once) { break }
        Start-Sleep -Seconds $Cfg.CheckIntervalSeconds
        continue
    }
    if (-not $authBlocked -and -not $state.Active -and $tunnelDownSince -and $tunnel.Status -eq 'Disconnected' -and -not $state.LoginPage -and -not $state.Dialog) {
        $downSec = [int]((Get-Date) - $tunnelDownSince).TotalSeconds
        if ($downSec -ge $Cfg.TunnelDownSeconds) {
            if ($state.Mode -eq 'cdp') {
                if (((Get-Date) - $lastForceLogin).TotalMinutes -ge 10) {
                    $lastForceLogin = Get-Date
                    $r = Invoke-GoLogin -State $state
                    Write-Log ('隧道已断开 ' + $downSec + ' 秒，界面仍停在资源页；已强制切回登录页：' + $r) 'WARN'
                    Start-Sleep -Seconds 3
                    if ($Once) { break }
                    Start-Sleep -Seconds $Cfg.CheckIntervalSeconds
                    continue
                }
            }
            elseif (((Get-Date) - $lastForceLogin).TotalMinutes -ge 30) {
                $lastForceLogin = Get-Date
                Write-Log ('隧道已断开 ' + $downSec + ' 秒，界面不在登录页；当前为截图模式无法操作（建议启用调试端口）') 'WARN'
            }
        }
    }

    # Screenshot mode cannot confirm input state or authentication errors.
    if ($state.Mode -ne 'cdp' -or $state.FormStatus -eq 'manual' -or $authBlocked) {
        if ($state.LoginPage -or $state.Dialog) {
            if (((Get-Date) - $lastQuietWarn).TotalMinutes -ge 10) {
                $lastQuietWarn = Get-Date
                $why = '截图模式无法核实表单'
                if ($authBlocked) { $why = '检测到认证提示，请人工确认并登录' }
                elseif ($state.FormStatus -eq 'manual') { $why = '检测到人工输入，请手动完成登录' }
                Write-Log ($why + '，暂停自动提交') 'WARN'
            }
        }
        if ($Once) { break }
        Start-Sleep -Seconds $Cfg.IdleIntervalSeconds
        continue
    }
    $now = Get-Date
    $attempt = $false
    $reason = ''

    if ($state.Dialog) {
        $r = Invoke-Dismiss -State $state
        $kind='其他'
        if ($state.Text -match '当前会话超时') { $kind='会话超时' }
        elseif ($state.Text -match '客户端服务异常') { $kind='客户端服务异常' }
        elseif ($state.Text -match '正在注销') { $kind='正在注销' }
        elseif ($state.Text -match '连接超时') { $kind='连接超时' }
        if ($state.Text -match '错误码\s*[:：]\s*(\d{1,8})') { $kind+=' 错误码='+$Matches[1] }
        Write-Log ('关闭错误弹窗：分类='+$kind+' 结果='+$r)
        Start-Sleep -Milliseconds 1200
        $attempt = $true
        $reason = '弹窗后重连'
    }
    elseif ($state.LineList -and $Cfg.AutoPickLine -eq 1) {
        $r = Invoke-PickLine -State $state
        Write-Log ('出现线路列表，选择第一条线路：' + $r)
        Start-Sleep -Seconds 2
        $attempt = $true
        $reason = '选择线路'
    }
    elseif ($state.LoginPage -and $Cfg.AutoReloginWhenIdle -eq 1 -and $loginSince -and
        ((Get-Date) - $loginSince).TotalSeconds -ge $Cfg.LoginIdleSeconds -and $now -ge $nextAttemptAt) {
        $attempt = $true
        $reason = '登录页空闲主动登录'
    }

    if ($attempt -and (Get-Date) -ge $nextAttemptAt) {
        if (-not $state.LoginPage) {
            $nextAttemptAt = (Get-Date).AddSeconds($Cfg.RetryDelaySeconds)
        }
        else {
            $filled = [bool]$state.Filled

            if ($tunnelUp) {
                if (((Get-Date) - $lastQuietWarn).TotalMinutes -ge 30) {
                    $lastQuietWarn = Get-Date
                    Write-Log ('界面停在登录页，但网卡已连接（内网IP=' + $tunnel.Ip + '），判定为已连接，不点登录')
                }
                $nextAttemptAt = (Get-Date).AddMinutes(5)
            }
            elseif (-not $filled -or $state.Loading) {
                if (-not $backupUsed -and $state.Missing -eq '密码' -and $Cfg.AutoReloginWhenIdle -eq 1) {
                    $backupResult = Invoke-ManualBackup $state
                    if ($backupResult -eq 'filled') {
                        $backupUsed = $true
                        Write-Log '已补填用户设置的备用密码，等待登录前复查'
                        $nextAttemptAt = (Get-Date).AddSeconds(3)
                        if ($Once) { break }
                        continue
                    }
                    if ($backupResult -ne $lastBackupStatus) {
                        $lastBackupStatus = $backupResult
                        switch ($backupResult) {
                            'unverified' { Write-Log '无法确认本机 TopSAP 登录页面，跳过备用密码' 'WARN' }
                            'no-match' { Write-Log '未配置匹配的备用密码，请核对设置或手动登录' 'WARN' }
                            'unavailable' { Write-Log '备用密码不可用，请检查本机设置或手动登录' 'WARN' }
                        }
                    }
                }
                if ($state.FormStatus -eq 'empty' -and -not $state.Dialog -and -not $state.Loading -and
                    (Get-TunnelInfo).Status -eq 'Disconnected') {
                    try { $result = Invoke-AutoFill -State $state } catch { $result = 'unavailable' }
                    if ($result -match '^(requested|unavailable|no-api):([123])$') {
                        Write-Log ('保存的连接加载请求 ' + $Matches[2] + '/3，结果=' + $Matches[1])
                    }
                    elseif ($result -eq 'exhausted') {
                        Write-Log '已尝试加载保存的连接 3 次，表单仍为空，请人工检查并登录' 'WARN'
                    }
                }
                if (((Get-Date) - $lastQuietWarn).TotalMinutes -ge 10) {
                    $lastQuietWarn = Get-Date
                    Write-Log ('登录表单未就绪，状态=' + $state.FormStatus + '，保留现有输入，等待客户端加载或人工登录') 'WARN'
                }
                $nextAttemptAt = (Get-Date).AddSeconds(30)
            }
            else {
                if ((Get-Date) -ge $nextAttemptAt) { Start-Sleep -Seconds $Cfg.RetryDelaySeconds }
                $fresh = $null
                try { $fresh = Get-State } catch { Write-Log '登录前读取页面失败' 'WARN' }
                if (-not $fresh -or $fresh.Mode -ne 'cdp' -or $fresh.CaptureFailed -or $fresh.Dialog -or $fresh.Loading -or
                    $fresh.Active -or
                    -not $fresh.LoginPage -or -not $fresh.Filled -or (Get-TunnelInfo).Status -in @('Up','WaitingForIPv4')) {
                    $lastTunnelCheck = [DateTime]::MinValue
                    $nextAttemptAt = (Get-Date).AddSeconds($Cfg.RetryDelaySeconds)
                    Write-Log '登录前复查未满足条件，跳过本次点击'
                    if ($Once) { break }
                    continue
                }
                try { $r = Invoke-Login -State $fresh } catch { $r = 'unavailable' }
                if ($r -ne 'ok') {
                    $nextAttemptAt = (Get-Date).AddSeconds(30)
                    Write-Log '未确认登录点击，稍后复查' 'WARN'
                    if ($Once) { break }
                    continue
                }
                $script:diagClicks++
                $failures++
                if ($failures -ge 6) {
                    $nextAttemptAt = (Get-Date).AddMinutes(30)
                }
                else {
                    $nextAttemptAt = (Get-Date).AddSeconds((Get-BackoffSeconds $failures))
                }
                Write-Log ('登录操作结果：' + $r + '；第 ' + $failures + ' 次（' + $reason + '），下次不早于 ' + $nextAttemptAt.ToString('HH:mm:ss'))
            }
        }
    }

    if ($Once) { break }
    $sleepSec = $Cfg.CheckIntervalSeconds
    if (-not $state.LoginPage -and -not $state.Dialog -and $tunnelUp) {
        $sleepSec = [Math]::Max($sleepSec, $Cfg.IdleIntervalSeconds)
    }
    Start-Sleep -Seconds $sleepSec
}

if ($script:Conn) { Close-CdpConnection $script:Conn }
if ($script:WrotePid -and (Test-Path $PidFile)) { Remove-Item $PidFile -Force -ErrorAction SilentlyContinue }
if ($trayEnabled) { [GuardTray]::Close() }
Write-Log '守护进程退出'
