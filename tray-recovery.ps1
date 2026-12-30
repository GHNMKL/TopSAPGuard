# One recovery sequence per outage. No synthetic clicks or foreground activation.
if (-not ('TopSapGuard.Tray' -as [type])) {
Add-Type -TypeDefinition @"
using System;
using System.Text;
using System.Runtime.InteropServices;
namespace TopSapGuard {
 public static class Tray {
  delegate bool Visitor(IntPtr w, IntPtr arg);
  [StructLayout(LayoutKind.Sequential)] struct LAST { public uint size, tick; }
  [DllImport("user32.dll")] static extern bool GetLastInputInfo(ref LAST info);
  [DllImport("user32.dll")] static extern bool EnumWindows(Visitor visit, IntPtr arg);
  [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr w, out uint pid);
  [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr w);
  [DllImport("user32.dll")] static extern bool IsIconic(IntPtr w);
  [DllImport("user32.dll")] static extern bool ShowWindowAsync(IntPtr w, int cmd);
  [DllImport("user32.dll",CharSet=CharSet.Unicode)] static extern int GetClassName(IntPtr w,StringBuilder name,int max);
  [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr w,out Rect r);
  [StructLayout(LayoutKind.Sequential)] struct Rect {public int l,t,r,b;}
  public static long Idle() {
   LAST x=new LAST(); x.size=8;
   if(!GetLastInputInfo(ref x)) return -1;
   int elapsed=unchecked(Environment.TickCount-(int)x.tick);
   return elapsed<0 ? -1 : elapsed/1000;
  }
  public static long Candidate(int id,long allowed) {
   long found=0; bool blocked=false;
   bool ok=EnumWindows(delegate(IntPtr w, IntPtr a){
    uint pid; GetWindowThreadProcessId(w,out pid);
    if(pid!=id) return true;
    bool shown=IsWindowVisible(w);
    if(shown && w.ToInt64()==allowed) return true;
    if(shown && !IsIconic(w)) { blocked=true; return true; }
    Rect r; var cls=new StringBuilder(128);
    GetClassName(w,cls,128);
    if(cls.ToString()=="Chrome_WidgetWin_1" && GetWindowRect(w,out r) && r.r-r.l>=400 && r.b-r.t>=250){
     if(found!=0) blocked=true;
     found=w.ToInt64();
    } else if(shown) blocked=true;
    return true;
   },IntPtr.Zero);
   return !ok || blocked ? -1 : found;
  }
  public static bool Reveal(int id,long handle) {
   return handle>0 && Candidate(id,0)==handle && ShowWindowAsync(new IntPtr(handle),4);
  }
 }
}
"@
}
function New-TrayPlan {
    return @{Since=$null; Check=[datetime]::MinValue; Shown=$false; Probed=$false; Spent=$false;
             Owner=''; AutoHandle=0L; ShownAt=$null; Note=''; Block=$false}
}
function Test-TrayLink {
    try {
        $nic = @(Get-NetAdapter -ErrorAction Stop | Where-Object { $_.Name -eq $Cfg.TunnelAdapter })
        return ($nic.Count -eq 1 -and $nic[0].Status -eq 'Disconnected' -and
            ($nic[0].Name -eq 'SV-Connection' -or $nic[0].InterfaceDescription -match 'SSL VPN|TopSAP|NGVONE|SecVPN|SV-Connection') -and
            (Get-TunnelInfo).Status -eq 'Disconnected')
    } catch { return $false }
}
function Get-TrayOwner {
    $sid = (Get-Process -Id $PID).SessionId
    $procs = @(Get-CimInstance Win32_Process -Filter "Name='TopSAP.exe' AND SessionId=$sid" -ErrorAction Stop |
        Where-Object { $_.ExecutablePath -eq $Cfg.ClientExe -and $_.CommandLine -and $_.CommandLine -notmatch '(?:^|\s)--type(?:=|\s)' })
    if ($procs.Count -ne 1) { return }
    $app = Get-Process -Id $procs[0].ProcessId -ErrorAction Stop
    if ($app.SessionId -ne $sid -or $app.Path -ne $Cfg.ClientExe -or $app.ProcessName -ne 'TopSAP' -or
        [Math]::Abs(($app.StartTime - $procs[0].CreationDate).TotalMilliseconds) -gt 100) { return }
    return $app
}
function Get-TrayIdle { return [TopSapGuard.Tray]::Idle() }
function Get-TrayWindow($App,[long]$Allowed=0) { return [TopSapGuard.Tray]::Candidate($App.Id,$Allowed) }
function Show-TrayWindow($App,$HandleId) { return [TopSapGuard.Tray]::Reveal($App.Id,$HandleId) }
function Write-TrayNote($Plan,$Message) {
    if ($Plan.Note -ne $Message) { Write-Log ('窗口恢复：' + $Message) 'WARN'; $Plan.Note=$Message }
}
function Test-TrayPortFree {
    try {
        $listeners=[Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners()
        return @($listeners | Where-Object { $_.Port -eq $Cfg.DebugPort }).Count -eq 0
    } catch { return $false }
}
function Restart-TrayClient($App) {
    if (-not [IO.File]::Exists($Cfg.ClientExe)) { Write-Log '窗口恢复：找不到客户端文件，放弃重启' 'WARN'; return }
    if ($App.HasExited -or (Get-TrayIdle) -lt 120 -or (Get-TunnelInfo).Status -ne 'Disconnected') { Write-Log '窗口恢复：最终复核状态已变化，未停止客户端' 'WARN'; return }
    Write-Log ('窗口恢复：开始停止客户端 PID='+$App.Id)
    $App.Kill()
    if (-not $App.WaitForExit(10000)) { Write-Log '窗口恢复：旧客户端未退出，停止重启' 'WARN'; return }
    Write-Log '窗口恢复：已确认旧客户端退出'
    Start-Sleep -Seconds 3
    if ((Get-TunnelInfo).Status -ne 'Disconnected' -or (Get-TrayOwner)) { Write-Log '窗口恢复：网卡状态已变化或已有客户端，取消重复启动'; return }
    $launched=Start-Client
    Write-Log ('窗口恢复：启动后检测到窗口='+[bool]$launched+'，连接结果以隧道和内网探测为准')
}
function Invoke-TrayRecovery($Plan,$Snapshot,$Link,[datetime]$Now) {
    $ErrorActionPreference='Stop'
    if ($Once -or $Probe -or $Cfg.HiddenRecovery -ne 1) { return }
    if ($Link -eq 'Up') {
        if ($Plan.Since -or $Plan.Block -or $Plan.Spent -or $Plan.Shown -or $Plan.Probed) { $script:trayPlan=New-TrayPlan }
        return
    }
    if ($Link -ne 'Disconnected') { $Plan.Since=$null; return }
    if ($Snapshot.Mode -eq 'cdp' -and -not $Snapshot.CaptureFailed) {
        if ($Plan.Since) { Write-Log '窗口恢复：已恢复精确识别，转入常规检查' }
        $Plan.Since=$null
        $Plan.Block=($Snapshot.FormStatus -in @('manual','partial','unavailable') -or $Snapshot.Dialog -or $Snapshot.LineList)
        return
    }
    if ($Snapshot.Dialog -or $Snapshot.LoginPage) { $Plan.Block=$true }
    if ($Plan.Spent -or $authBlocked -or $Plan.Block -or $Snapshot.Dialog -or $Snapshot.LoginPage) { return }
    if (-not $Plan.Since) {
        if ($Snapshot -and -not $Snapshot.CaptureFailed) { return }
        $Plan.Since=$Now
        Write-Log '窗口不可见且隧道断开，开始计时，120 秒后复查' 'WARN'
    }
    $age=($Now-$Plan.Since).TotalSeconds
    if ($age -lt 120 -or $Now -lt $Plan.Check) { return }
    $Plan.Check=$Now.AddSeconds(20)
    if ($age -ge 300 -and -not $Plan.Probed) {
        $Plan.Probed=$true
        if ($script:Conn) { Close-CdpConnection $script:Conn; $script:Conn=$null }
        Write-Log '窗口恢复：已满 5 分钟，重新检查本机精确识别端口和页面'
        $probeState=Get-State
        if ($probeState.Mode -eq 'cdp') { $Plan.Since=$null; $Plan.Block=($probeState.Dialog -or $probeState.FormStatus -in @('manual','partial','unavailable')); Write-Log '窗口恢复：端口复查成功，等待常规检查' }
        else { Write-TrayNote $Plan '精确识别仍不可用，继续检查断线状态' }
        return
    }
    if ($Plan.Shown -and $age -lt 600) { return }
    if ((Get-TrayIdle) -lt 120) { Write-TrayNote $Plan '近期有用户操作或无法确认空闲，等待复查'; return }
    $app=Get-TrayOwner
    if (-not $app) { Write-TrayNote $Plan '无法唯一确认本会话客户端，保留现状';return }
    $key="$($app.Id)|$($app.StartTime.Ticks)"
    if ($Plan.Owner -and $Plan.Owner -ne $key) {
        $Plan.Since=$Now; $Plan.Owner=$key; $Plan.AutoHandle=0L
        Write-TrayNote $Plan '客户端已变化，重新计时';return
    }
    $Plan.Owner=$key
    if (-not (Test-TrayLink)) { Write-TrayNote $Plan '未确认指定 VPN 网卡断开，跳过操作'; return }
    $hw=Get-TrayWindow $app
    if (-not $Plan.Shown) {
        $Plan.Shown=$true
        if ($hw -gt 0 -and (Get-TrayIdle) -ge 120 -and (Show-TrayWindow $app $hw)) {
            $Plan.AutoHandle=$hw; $Plan.ShownAt=$Now
            Write-TrayNote $Plan '已请求显示隐藏窗口，不抢占焦点，等待客户端响应'
        } else { Write-TrayNote $Plan '未找到可安全显示的唯一主窗口，继续复查' }
        return
    }
    if ($age -lt 600) { return }
    if ($Cfg.AutoStartClient -ne 1 -or $Cfg.RestartAfterMinutes -le 0 -or $Cfg.DebugPort -le 0 -or
        $lastClientRestart -ne [datetime]::MinValue -or (Test-Path -LiteralPath $pendingReset)) {
        $why=if ($Cfg.AutoStartClient -ne 1) { '自动启动已关闭' }
        elseif ($Cfg.RestartAfterMinutes -le 0) { '重启配置已关闭' }
        elseif ($Cfg.DebugPort -le 0) { '调试端口已关闭' }
        elseif ($lastClientRestart -ne [datetime]::MinValue) { '本次断线已尝试重启' }
        else { '仍有待处理的服务复位请求' }
        Write-TrayNote $Plan ($why+'，暂缓重启'); return
    }
    if (-not (Test-TrayPortFree)) { Write-TrayNote $Plan '调试端口已有监听或无法确认，保留客户端，请人工检查'; return }
    $review=Get-State
    if ($review -and ($review.Mode -ne 'pixel' -or $review.LoginPage -or $review.Dialog -or $review.CaptureFailed)) { Write-TrayNote $Plan '页面复查发现状态变化或无法读取，暂缓重启'; return }
    $again=Get-TrayOwner
    if (-not $again -or "$($again.Id)|$($again.StartTime.Ticks)" -ne $key -or $app.HasExited) { Write-TrayNote $Plan '进程身份已变化，暂缓重启'; return }
    if (-not (Test-TrayLink) -or -not (Test-TrayPortFree)) { Write-TrayNote $Plan '网卡或端口复查未通过，暂缓重启'; return }
    $idle=Get-TrayIdle
    $win=Get-TrayWindow $again
    if ($idle -lt 120) { Write-TrayNote $Plan '用户近期有操作或空闲时间未知，暂缓重启'; return }
    if ($win -lt 0 -or $review) {
        if (-not $review -or -not $Plan.AutoHandle -or (Get-TrayWindow $again $Plan.AutoHandle) -ne 0 -or $review.Hwnd.ToInt64() -ne $Plan.AutoHandle -or
            $idle -lt (($Now-$Plan.ShownAt).TotalSeconds+1)) {
            Write-TrayNote $Plan '窗口已显示或用户已接管，不重启，请人工检查'; return
        }
    }
    if ((Get-TunnelInfo).Status -ne 'Disconnected' -or (Get-TrayIdle) -lt 120) { Write-TrayNote $Plan '最终网卡或空闲条件未满足，暂缓重启'; return }
    $Plan.Spent=$true; $script:lastClientRestart=$Now
    Write-Log '窗口恢复：断开持续超过 10 分钟且精确识别仍不可用，准备重启客户端，等待最终复核' 'WARN'
    Restart-TrayClient $again
}

