# Minimal Chrome DevTools Protocol client (PowerShell 5.1 compatible).
# New-CdpConnection / Invoke-CdpJs / Invoke-CdpMethod / Close-CdpConnection

$script:CdpMsgId = 100

function Receive-CdpMessage {
    param($Connection, [int]$TimeoutMs = 8000)
    $ms = New-Object System.IO.MemoryStream
    $buf = New-Object byte[] 65536
    $deadline = [DateTime]::UtcNow.AddMilliseconds($TimeoutMs)
    while ([DateTime]::UtcNow -lt $deadline) {
        $seg = New-Object -TypeName 'System.ArraySegment[byte]' -ArgumentList (,$buf)
        $recv = $Connection.Ws.ReceiveAsync($seg, $Connection.Token)
        if (-not $recv.Wait($TimeoutMs)) { return $null }
        $ms.Write($buf, 0, $recv.Result.Count)
        if ($recv.Result.EndOfMessage) { break }
    }
    $text = [Text.Encoding]::UTF8.GetString($ms.ToArray())
    $ms.Dispose()
    return $text
}

function Get-TopSapListener([int]$Port) {
    try {
        $listeners = @(Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction Stop)
        if ($listeners.Count -ne 1 -or $listeners[0].LocalAddress -ne '127.0.0.1') { return $null }
        $app = Get-Process -Id $listeners[0].OwningProcess -ErrorAction Stop
        if ($app.SessionId -ne (Get-Process -Id $PID).SessionId -or $app.Path -ine $Cfg.ClientExe) { return $null }
        $allowed = @('C:\Program Files (x86)\NGVONE\', 'C:\Program Files\NGVONE\')
        if ($app.Name -ne 'TopSAP' -or -not ($allowed | Where-Object { $app.Path.StartsWith($_,[StringComparison]::OrdinalIgnoreCase) })) { return $null }
        return ('{0}|{1}|{2}' -f $app.Id,$app.StartTime.Ticks,$app.Path)
    } catch { return $null }
}

function New-CdpConnection {
    param([int]$Port = 9222, [int]$TimeoutMs = 4000)
    $vpnOwner = Get-TopSapListener $Port
    $targets = Invoke-RestMethod ("http://127.0.0.1:{0}/json/list" -f $Port) -TimeoutSec ([Math]::Max(1, [int]($TimeoutMs / 1000)))
    $page = $targets | Where-Object { $_.type -eq 'page' } | Select-Object -First 1
    if (-not $page) { throw 'no page target' }

    $endpoint = [uri]$page.webSocketDebuggerUrl
    if ($endpoint.Scheme -ne 'ws' -or $endpoint.Host -notin @('127.0.0.1','localhost') -or $endpoint.Port -ne $Port) {
        throw 'Unexpected debugging endpoint'
    }
    if ($endpoint.Host -ne '127.0.0.1' -or $endpoint.UserInfo) { $vpnOwner = $null }
    $ws = New-Object System.Net.WebSockets.ClientWebSocket
    $ws.Options.Proxy = $null
    $ct = [System.Threading.CancellationToken]::None
    $task = $ws.ConnectAsync([Uri]$page.webSocketDebuggerUrl, $ct)
    if (-not $task.Wait($TimeoutMs)) { throw 'websocket connect timeout' }

    return [pscustomobject]@{
        VpnOwner = $vpnOwner
        Ws    = $ws
        Token = $ct
        Url   = $page.url
        Title = $page.title
    }
}

function Invoke-CdpMethod {
    param($Connection, [string]$Method, [hashtable]$Params = @{}, [int]$TimeoutMs = 8000)
    $script:CdpMsgId++
    $id = $script:CdpMsgId
    $payload = @{ id = $id; method = $Method; params = $Params } | ConvertTo-Json -Depth 8 -Compress
    $bytes = [Text.Encoding]::UTF8.GetBytes($payload)
    $segSend = New-Object -TypeName 'System.ArraySegment[byte]' -ArgumentList (,$bytes)
    $send = $Connection.Ws.SendAsync($segSend, [System.Net.WebSockets.WebSocketMessageType]::Text, $true, $Connection.Token)
    if (-not $send.Wait($TimeoutMs)) { throw 'cdp send timeout' }

    $deadline = [DateTime]::UtcNow.AddMilliseconds($TimeoutMs)
    while ([DateTime]::UtcNow -lt $deadline) {
        $text = Receive-CdpMessage -Connection $Connection -TimeoutMs $TimeoutMs
        if (-not $text) { continue }
        $obj = $text | ConvertFrom-Json
        if ($obj.id -ne $id) { continue }
        if ($obj.error) { throw ('cdp error: ' + ($obj.error | ConvertTo-Json -Compress)) }
        return $obj.result
    }
    throw 'cdp response timeout'
}

function Invoke-CdpJs {
    param($Connection, [string]$Expression, [int]$TimeoutMs = 8000)
    $r = Invoke-CdpMethod -Connection $Connection -Method 'Runtime.evaluate' -Params @{
        expression    = $Expression
        returnByValue = $true
        awaitPromise  = $true
    } -TimeoutMs $TimeoutMs
    if ($r.exceptionDetails) { throw ('js error: ' + $r.exceptionDetails.text) }
    return $r.result.value
}

function Close-CdpConnection {
    param($Connection)
    try {
        if ($Connection -and $Connection.Ws.State -eq 'Open') {
            $Connection.Ws.CloseAsync([System.Net.WebSockets.WebSocketCloseStatus]::NormalClosure, '', $Connection.Token).Wait(1000) | Out-Null
        }
    } catch { }
    try { $Connection.Ws.Dispose() } catch { }
}
