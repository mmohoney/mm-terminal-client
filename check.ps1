#Requires -Version 7.0
[CmdletBinding()]
param(
    [string]$Server = '',
    [switch]$SkipLogin,
    [switch]$Detail
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
if (-not $Server) { $Server = Read-Host 'Server address (for example https://example.com)' }
$Server = $Server.Trim().TrimEnd('/')
if ($Server -notmatch '^[a-zA-Z][a-zA-Z0-9+.-]*://') { $Server = "https://$Server" }
$results = [System.Collections.Generic.List[object]]::new()

function Add-Check([string]$Name, [bool]$Ok, [string]$Why) {
    $results.Add([pscustomobject]@{ Name = $Name; Ok = $Ok })
    if ($Detail) {
        Write-Host ('[{0}] {1}' -f $(if ($Ok) { 'PASS' } else { 'FAIL' }), $Name) -ForegroundColor $(if ($Ok) { 'Green' } else { 'Red' }) -NoNewline
        Write-Host $(if ($Why) { ": $Why" } else { '' })
    }
}

function Invoke-Api {
    param([string]$Path, [string]$Method = 'GET', $Body, [string]$Token)
    $h = @{}
    if ($Token) { $h['Authorization'] = "Bearer $Token" }
    $p = @{
        Uri = "$Server$Path"; Method = $Method; Headers = $h
        TimeoutSec = 20; MaximumRedirection = 0; SkipHttpErrorCheck = $true; UseBasicParsing = $true
    }
    if ($null -ne $Body) { $p.Body = ($Body | ConvertTo-Json -Compress); $p.ContentType = 'application/json' }
    Invoke-WebRequest @p
}

function Test-Page([string]$Path, [string]$Type, [bool]$NeedServerHeader) {
    try {
        $r = Invoke-Api -Path $Path
        $ct = ($r.Headers['Content-Type'] -join '')
        $why = @()
        if ([int]$r.StatusCode -ne 200) { $why += "status $([int]$r.StatusCode)" + $(if ($r.Headers['Location']) { " -> $($r.Headers['Location'])" }) }
        if ($ct -notmatch $Type) { $why += "content-type '$ct'" }
        if ($NeedServerHeader -and -not $r.Headers['X-Version-ID']) { $why += 'server header missing' }
        Add-Check "GET $Path" (-not $why) ($why -join '; ')
        return $r
    } catch { Add-Check "GET $Path" $false $_.Exception.Message }
}

$ping = Test-Page '/api/v4/system/ping' 'json' $true
if ($ping) {
    $pingOk = try { ($ping.Content | ConvertFrom-Json).status -eq 'OK' } catch { $false }
    Add-Check 'ping body' $pingOk $(if (-not $pingOk) { 'not {status: OK}' })
}
$null = Test-Page '/' 'html' $true
$null = Test-Page '/static/manifest.json' 'json' $false

if (-not $SkipLogin) {
    $token = $null
    try {
        $login = Read-Host 'Username or email'
        $secure = Read-Host 'Password' -AsSecureString
        $plain = [Net.NetworkCredential]::new('', $secure).Password
        $r = Invoke-Api -Path '/api/v4/users/login' -Method POST -Body @{ login_id = $login; password = $plain }
        $plain = $null
        if ([int]$r.StatusCode -eq 200 -and $r.Headers['Token']) {
            $token = ($r.Headers['Token'] -join '')
            Add-Check 'login' $true ''
        } else {
            $msg = try { ($r.Content | ConvertFrom-Json).message } catch { "status $([int]$r.StatusCode)" }
            Add-Check 'login' $false $msg
        }

        if ($token) {
            $me = Invoke-Api -Path '/api/v4/users/me' -Token $token
            Add-Check 'GET /api/v4/users/me' ([int]$me.StatusCode -eq 200) "status $([int]$me.StatusCode)"

            $ws = [Net.WebSockets.ClientWebSocket]::new()
            try {
                $ws.Options.SetRequestHeader('Authorization', "Bearer $token")
                $ws.Options.SetRequestHeader('Origin', $Server)
                $cts = [Threading.CancellationTokenSource]::new(15000)
                $wsUri = [Uri](($Server -replace '^http', 'ws') + '/api/v4/websocket')
                $null = $ws.ConnectAsync($wsUri, $cts.Token).GetAwaiter().GetResult()
                $buf = [byte[]]::new(65536)
                $hello = $false
                for ($i = 0; $i -lt 3 -and -not $hello; $i++) {
                    $res = $ws.ReceiveAsync([ArraySegment[byte]]::new($buf), $cts.Token).GetAwaiter().GetResult()
                    $evt = try { [Text.Encoding]::UTF8.GetString($buf, 0, $res.Count) | ConvertFrom-Json } catch { $null }
                    $hello = ($evt.event -eq 'hello')
                }
                Add-Check 'websocket' $hello $(if (-not $hello) { 'connected but no hello event' })
                try { $null = $ws.CloseAsync('NormalClosure', 'done', [Threading.CancellationToken]::None).GetAwaiter().GetResult() } catch {}
            } catch { Add-Check 'websocket' $false $_.Exception.Message }
            finally { $ws.Dispose() }
        }
    } catch { Add-Check 'login' $false $_.Exception.Message }
    finally {
        $plain = $null
        if ($token) {
            try { $null = Invoke-Api -Path '/api/v4/users/logout' -Method POST -Token $token } catch {}
        }
    }
}

$good = ($results.Count -gt 0) -and -not @($results | Where-Object { -not $_.Ok }).Count
Write-Output $good
exit $(if ($good) { 0 } else { 1 })
