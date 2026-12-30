# All three writers and the daily cleanup use the same per-file lock.
function Open-GuardLogLock([string]$Path) {
    $deadline = [DateTime]::UtcNow.AddSeconds(10)
    while ($true) {
        try {
            return [IO.File]::Open($Path + '.lock', 'OpenOrCreate', 'ReadWrite', 'None')
        }
        catch [IO.IOException] {
            if ([DateTime]::UtcNow -ge $deadline) { throw }
            Start-Sleep -Milliseconds 50
        }
    }
}

function Add-GuardLogLine([string]$Path, [string]$Line) {
    $handle = Open-GuardLogLock $Path
    try {
        [IO.File]::AppendAllText($Path, $Line + [Environment]::NewLine, [Text.Encoding]::UTF8)
    }
    finally { $handle.Dispose() }
}

function Remove-ExpiredGuardLines([string]$Path, [datetime]$Cutoff) {
    if (-not [IO.File]::Exists($Path)) { return 0 }
    $handle = Open-GuardLogLock $Path
    $temp = $Path + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        $removed = 0
        $keep = $true
        $timestamp = [datetime]::MinValue
        $writer = New-Object IO.StreamWriter($temp, $false, [Text.Encoding]::UTF8)
        try {
            foreach ($line in [IO.File]::ReadLines($Path, [Text.Encoding]::UTF8)) {
                if ($line.Length -ge 19 -and [datetime]::TryParseExact(
                    $line.Substring(0,19), 'yyyy-MM-dd HH:mm:ss',
                    [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$timestamp)) {
                    $keep = $timestamp -ge $Cutoff
                }
                if ($keep) { $writer.WriteLine($line) }
                else { $removed++ }
            }
        }
        finally { $writer.Dispose() }
        if ($removed -gt 0) {
            [IO.File]::Replace($temp, $Path, $temp + '.bak')
            [IO.File]::Delete($temp + '.bak')
        }
        return $removed
    }
    finally {
        $handle.Dispose()
        if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) }
    }
}

$diagDevice='未知'
try {
    $sha=[Security.Cryptography.SHA256]::Create()
    $diagDevice=[BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($env:COMPUTERNAME))).Replace('-','').Substring(0,10)
    $sha.Dispose()
} catch { }
