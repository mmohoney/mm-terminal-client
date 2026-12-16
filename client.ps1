#Requires -Version 7.0
[CmdletBinding()]
param(
    [string]$Server = '',
    [int]$Count = 50,
    [switch]$ReadOnly,
    [switch]$NoRemember,
    [switch]$NoLive,
    [switch]$Logout
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$Server = $Server.Trim().TrimEnd('/')
$Rule = [string][char]0x2500
$Bar = [string][char]0x2502
$Ell = [string][char]0x2026
$script:Token = $null
$script:MeId = ''
$script:MeName = ''
$script:TeamId = ''
$script:TeamName = ''
$script:Names = @{}
$script:Saved = $false
$script:LoginError = ''
$script:Entries = @()
$script:ById = @{}
$script:Buf = @{}
$script:Cur = $null
$script:Scroll = 0
$script:SideTop = 0
$script:PaneH = 20
$script:PaneW = 60
$script:Text = ''
$script:Pos = 0
$script:Hist = [Collections.Generic.List[string]]::new()
$script:HistIx = -1
$script:Mode = 'main'
$script:ThreadRoot = ''
$script:SelId = ''
$script:SelMoved = $false
$script:EditId = ''
$script:ReplyTo = ''
$script:ReplyName = ''
$script:Confirm = $null
$script:Prompt = $null
$script:PromptText = ''
$script:Joinable = @()
$script:Drafts = @{}
$script:SwitchOk = $false
$script:PendingNames = @{}
$script:NameAt = [DateTime]::MinValue
$script:PendingAt = [DateTime]::MinValue
$script:PendingTries = 0
$script:Seen = @{}
$script:SeenQ = [Collections.Generic.Queue[string]]::new()
$script:GotoText = ''
$script:GotoIx = 0
$script:GotoTop = 0
$script:Flash = ''
$script:FlashUntil = $null
$script:Dirty = $true
$script:Quit = $false
$script:ReloadSidebar = $false
$script:ReloadCurrent = $false
$script:ReloadThread = $false
$script:Prev = @{}
$script:Ws = $null
$script:Task = $null
$script:Mem = [IO.MemoryStream]::new()
$script:RecvBuf = [byte[]]::new(16384)
$script:ConnId = $null
$script:NextSeq = -1
$script:Missed = $false
$script:Fails = 0
$script:GiveUp = $false
$script:ReconnectAt = [DateTime]::MinValue
$script:UpAt = [DateTime]::UtcNow
$script:KeyAt = [DateTime]::UtcNow
$script:ViewedAt = [DateTime]::MinValue
$store = Join-Path ([Environment]::GetFolderPath('ApplicationData')) 'tc\session.xml'

function Get-Clean([string]$Text) {
    $Text -replace '[\x00-\x09\x0B-\x1F\x7F-\x9F]', ''
}

function Set-Flash([string]$Text, [int]$Seconds = 8) {
    $script:Flash = Get-Clean $Text
    $script:FlashUntil = [DateTime]::UtcNow.AddSeconds($Seconds)
    $script:Dirty = $true
}

function Invoke-Api([string]$Path, [string]$Method = 'GET', $Body) {
    $p = @{
        Uri = "$Server/api/v4$Path"; Method = $Method; TimeoutSec = 30
        MaximumRedirection = 0; SkipHttpErrorCheck = $true; UseBasicParsing = $true
    }
    if ($script:Token) { $p.Headers = @{ Authorization = "Bearer $script:Token" } }
    if ($null -ne $Body) { $p.Body = ConvertTo-Json -InputObject $Body -Compress; $p.ContentType = 'application/json' }
    $r = Invoke-WebRequest @p
    $code = [int]$r.StatusCode
    if ($code -lt 200 -or $code -gt 299) {
        $msg = try { ($r.Content | ConvertFrom-Json).message } catch { '' }
        $ex = [Exception]::new("$Method $Path failed ($code) $msg")
        $ex.Data['Status'] = $code
        throw $ex
    }
    if ($r.Content) { $r.Content | ConvertFrom-Json }
}

function Request-Login([string]$Login, [securestring]$Secure) {
    $plain = [Net.NetworkCredential]::new('', $Secure).Password
    $p = @{
        Uri = "$Server/api/v4/users/login"; Method = 'POST'; ContentType = 'application/json'
        Body = ConvertTo-Json -Compress -InputObject @{ login_id = $Login; password = $plain }
        MaximumRedirection = 0; SkipHttpErrorCheck = $true; UseBasicParsing = $true; TimeoutSec = 30
    }
    $r = Invoke-WebRequest @p
    $plain = $null
    if ([int]$r.StatusCode -ne 200 -or -not $r.Headers['Token']) {
        $script:LoginError = try { ($r.Content | ConvertFrom-Json).message } catch { "status $([int]$r.StatusCode)" }
        return $false
    }
    $script:Token = $r.Headers['Token'] -join ''
    $true
}

function Save-Session([string]$Login, [securestring]$Secure) {
    if ($NoRemember -or -not $IsWindows) { return }
    $null = New-Item -ItemType Directory -Force (Split-Path $store)
    [pscustomobject]@{
        Server   = $Server
        Login    = $Login
        Token    = ConvertTo-SecureString $script:Token -AsPlainText -Force
        Password = $Secure
    } | Export-Clixml $store
    $script:Saved = $true
}

function Resolve-Server([string]$Text) {
    $s = $Text.Trim().TrimEnd('/')
    if ($s -and $s -notmatch '^[a-zA-Z][a-zA-Z0-9+.-]*://') { $s = "https://$s" }
    $u = $null
    if (-not [Uri]::TryCreate($s, [UriKind]::Absolute, [ref]$u)) { throw 'That is not a valid server address.' }
    $local = $u.Host -in 'localhost', '127.0.0.1', '[::1]'
    if ($u.Scheme -ne 'https' -and -not ($u.Scheme -eq 'http' -and $local)) { throw 'The server address must start with https://' }
    $u.GetLeftPart([UriPartial]::Authority) + $(if ($u.AbsolutePath -ne '/') { $u.AbsolutePath.TrimEnd('/') } else { '' })
}

function Test-Status($Err, [int]$Code) {
    $d = $Err.Exception.Data
    $null -ne $d -and $d.Contains('Status') -and [int]$d['Status'] -eq $Code
}

function Connect-Server {
    $saved = $null
    if (-not $NoRemember -and (Test-Path $store)) { $saved = try { Import-Clixml $store } catch { $null } }
    if (-not $Server) {
        if ($saved -and $saved.Server) { $script:Server = [string]$saved.Server }
        else { $script:Server = Resolve-Server (Read-Host 'Server address (for example https://example.com)') }
    } else {
        $script:Server = Resolve-Server $Server
    }
    if ($saved -and $saved.Server -eq $Server -and $saved.Token) {
        $script:Token = [Net.NetworkCredential]::new('', $saved.Token).Password
        $ok = $false
        try { $null = Invoke-Api '/users/me'; $ok = $true }
        catch {
            $script:Token = $null
            if (-not (Test-Status $_ 401)) { throw }
        }
        if ($ok) { $script:Saved = $true; return }
        if ($saved.Password -and (Request-Login $saved.Login $saved.Password)) { Save-Session $saved.Login $saved.Password; return }
    }
    $login = Read-Host 'Username or email'
    $secure = Read-Host 'Password' -AsSecureString
    if (-not (Request-Login $login $secure)) { throw "Login failed: $script:LoginError" }
    Save-Session $login $secure
}
function Disconnect-Saved {
    $all = $true
    foreach ($path in @($store)) {
        if (-not (Test-Path $path)) { continue }
        $revoked = $false
        $why = ''
        $saved = try { Import-Clixml $path } catch { $null }
        if ($saved -and $saved.Server -and $saved.Token) {
            try {
                $script:Server = Resolve-Server ([string]$saved.Server)
                $script:Token = [Net.NetworkCredential]::new('', $saved.Token).Password
                $null = Invoke-Api '/users/logout' 'POST'
                $revoked = $true
            } catch {
                if (Test-Status $_ 401) { $revoked = $true } else { $why = $_.Exception.Message }
            }
        } else { $why = 'the saved login could not be read' }
        $script:Token = $null
        $removed = $true
        try { Remove-Item $path -Force } catch { $removed = $false; Write-Host "Could not delete $path : $($_.Exception.Message)" -ForegroundColor Yellow }
        if (-not $removed) { $all = $false }
        if (-not $revoked) {
            $all = $false
            Write-Host "Warning: the saved login was removed from this computer, but the server session was not confirmed ended ($why). It stays valid until it expires or you sign out elsewhere." -ForegroundColor Yellow
        }
    }
    $all
}

function Select-Team($Teams) {
    for ($i = 0; $i -lt $Teams.Count; $i++) { Write-Host ('{0,3}  {1}' -f ($i + 1), (Get-Clean $Teams[$i].display_name)) }
    while ($true) {
        $n = (Read-Host 'Team number').Trim()
        if ($n -match '^\d+$' -and [int]$n -ge 1 -and [int]$n -le $Teams.Count) { return $Teams[[int]$n - 1] }
    }
}

function Get-RuneCells([int]$v) {
    if ($v -lt 0x20 -or ($v -ge 0x7F -and $v -lt 0xA0)) { return 0 }
    if (($v -ge 0x300 -and $v -le 0x36F) -or ($v -ge 0x200B -and $v -le 0x200F) -or ($v -ge 0xFE00 -and $v -le 0xFE0F) -or ($v -ge 0x1F3FB -and $v -le 0x1F3FF)) { return 0 }
    if (($v -ge 0x1100 -and $v -le 0x115F) -or ($v -ge 0x2E80 -and $v -le 0xA4CF) -or ($v -ge 0xAC00 -and $v -le 0xD7A3) -or ($v -ge 0xF900 -and $v -le 0xFAFF) -or ($v -ge 0xFE30 -and $v -le 0xFE6F) -or ($v -ge 0xFF00 -and $v -le 0xFF60) -or ($v -ge 0xFFE0 -and $v -le 0xFFE6) -or ($v -ge 0x1F300 -and $v -le 0x1F64F) -or ($v -ge 0x1F900 -and $v -le 0x1F9FF) -or ($v -ge 0x20000 -and $v -le 0x3FFFD)) { return 2 }
    1
}

function Get-Cells([string]$s) {
    if (-not $s) { return 0 }
    if ($s -notmatch '[^\x20-\x7E]') { return $s.Length }
    $n = 0
    foreach ($r in $s.EnumerateRunes()) { $n += Get-RuneCells $r.Value }
    $n
}

function Split-Cells([string]$s, [int]$w) {
    $n = 0
    $i = 0
    foreach ($r in $s.EnumerateRunes()) {
        $c = Get-RuneCells $r.Value
        if ($n + $c -gt $w -and $i -gt 0) { break }
        $n += $c
        $i += $r.Utf16SequenceLength
    }
    @($s.Substring(0, $i), $s.Substring($i))
}

function Fit-Cells([string]$s, [int]$w, [switch]$Pad) {
    if ($w -le 0) { return '' }
    $c = Get-Cells $s
    if ($c -le $w) { return $(if ($Pad) { $s + (' ' * ($w - $c)) } else { $s }) }
    if ($w -eq 1) { return $Ell }
    $head, $null = Split-Cells $s ($w - 1)
    $r = $head + $Ell
    if ($Pad) { $r += ' ' * [Math]::Max(0, $w - (Get-Cells $r)) }
    $r
}

function Split-Wrap([string]$Text, [int]$First, [int]$Rest) {
    $out = [Collections.Generic.List[string]]::new()
    $width = [Math]::Max(1, $First)
    foreach ($para in ($Text -split "`r?`n")) {
        $line = ''
        $lw = 0
        foreach ($word in ($para -split ' ')) {
            $ww = Get-Cells $word
            if ($lw -gt 0 -and $lw + 1 + $ww -le $width) { $line += ' ' + $word; $lw += 1 + $ww; continue }
            if ($lw -gt 0) { $out.Add($line); $line = ''; $lw = 0; $width = [Math]::Max(1, $Rest) }
            while ($ww -gt $width) {
                $head, $word = Split-Cells $word $width
                $out.Add($head)
                $width = [Math]::Max(1, $Rest)
                $ww = Get-Cells $word
            }
            $line = $word
            $lw = $ww
        }
        $out.Add($line)
        $width = [Math]::Max(1, $Rest)
    }
    $out.ToArray()
}

function Get-NameColor([string]$Name) {
    $h = 0
    foreach ($ch in $Name.ToCharArray()) { $h = ($h * 31 + [int]$ch) % 100003 }
    @(36, 33, 35, 32, 91, 94, 96, 93, 95, 92)[$h % 10]
}

function Format-Text([string]$s) {
    $s = [regex]::Replace($s, '\*\*(.+?)\*\*', "`e[1m" + '$1' + "`e[22m")
    $s = [regex]::Replace($s, '`([^`]+)`', "`e[93m" + '$1' + "`e[39m")
    $s = [regex]::Replace($s, 'https?://\S+', "`e[36m" + '$0' + "`e[0m")
    $s = [regex]::Replace($s, '(?<![\w/@])@[A-Za-z0-9._-]+', {
        param($m)
        $v = $m.Value.Substring(1)
        $c = if ($v -eq $script:MeName -or $v -in 'all', 'channel', 'here') { '1;33' } else { '33' }
        "`e[${c}m$($m.Value)`e[0m"
    })
    $s
}

function Format-Rule([string]$Label, [int]$W, [string]$Color) {
    $t = " $Label "
    $c = Get-Cells $t
    $left = [Math]::Max(0, [int](($W - $c) / 2))
    $right = [Math]::Max(0, $W - $left - $c)
    "`e[${Color}m" + ($Rule * $left) + $t + ($Rule * $right) + "`e[0m"
}

function Resolve-Names([string[]]$Ids) {
    $need = @($Ids | Where-Object { $_ -and -not $script:Names.ContainsKey($_) } | Select-Object -Unique)
    if (-not $need.Count) { return }
    try {
        foreach ($u in @(Invoke-Api '/users/ids' 'POST' $need)) { $script:Names[$u.id] = Get-Clean $u.username; $script:PendingNames.Remove($u.id) }
    } catch {
        foreach ($id in $need) { if (-not $script:PendingNames.ContainsKey($id)) { $script:PendingNames[$id] = 0 } }
        $script:NameAt = [DateTime]::UtcNow.AddSeconds(5)
    }
}
function Get-Buf([string]$Id) {
    if (-not $script:Buf.ContainsKey($Id)) {
        $script:Buf[$Id] = [pscustomobject]@{
            Posts = [Collections.Generic.List[object]]::new(); Ids = @{}; Loaded = $false
            AllLoaded = $false; NewAfter = [int64]0; Lines = $null; Width = 0
            Spans = @{}; Thread = $Id.StartsWith('t:')
        }
        if ($Id.StartsWith('t:')) { $script:Buf[$Id].AllLoaded = $true }
    }
    $script:Buf[$Id]
}

function Sort-Posts($b) {
    $b.Posts.Sort([Comparison[object]] { param($x, $y) ([int64]$x.create_at).CompareTo([int64]$y.create_at) })
}

function Add-Post($b, $p, [switch]$NoSort) {
    if ($b.Ids.ContainsKey($p.id)) { return }
    $b.Ids[$p.id] = $true
    $b.Posts.Add($p)
    $n = $b.Posts.Count
    if (-not $NoSort -and $n -gt 1 -and [int64]$p.create_at -lt [int64]$b.Posts[$n - 2].create_at) { Sort-Posts $b }
    $b.Lines = $null
}

function Remove-Post($b, [string]$Id) {
    if (-not $b.Ids.ContainsKey($Id)) { return }
    for ($i = 0; $i -lt $b.Posts.Count; $i++) { if ($b.Posts[$i].id -eq $Id) { $b.Posts.RemoveAt($i); break } }
    $b.Ids.Remove($Id)
    $b.Lines = $null
}

function Load-Posts([string]$Id, [int]$N, [string]$Before = '') {
    $b = Get-Buf $Id
    $url = "/channels/$Id/posts?per_page=$N" + $(if ($Before) { "&before=$Before" } else { '' })
    $data = Invoke-Api $url
    $posts = @($data.order | ForEach-Object { $data.posts.$_ })
    Resolve-Names @($posts.user_id)
    if ($Before) {
        foreach ($p in $posts) { Add-Post $b $p -NoSort }
    } else {
        $full = $posts.Count -lt $N
        $page = @{}
        foreach ($p in $posts) { $page[$p.id] = $true }
        $oldest = if ($posts.Count) { [int64](($posts | Measure-Object create_at -Minimum).Minimum) } else { [int64]::MaxValue }
        $keep = @($b.Posts | Where-Object { -not $page.ContainsKey($_.id) -and -not ($full -or [int64]$_.create_at -ge $oldest) })
        $b.Posts.Clear()
        $b.Ids = @{}
        foreach ($p in $keep) { $b.Ids[$p.id] = $true; $b.Posts.Add($p) }
        foreach ($p in $posts) { $b.Ids[$p.id] = $true; $b.Posts.Add($p) }
    }
    Sort-Posts $b
    if ($posts.Count -lt $N) { $b.AllLoaded = $true }
    $b.Loaded = $true
    $b.Lines = $null
}
function Set-Viewed([string]$ChannelId) {
    if ($ReadOnly -or -not $ChannelId) { return $false }
    $script:ViewedAt = [DateTime]::UtcNow
    try { $null = Invoke-Api '/channels/members/me/view' 'POST' @{ channel_id = $ChannelId } } catch { return $false }
    $en = $script:ById[$ChannelId]
    if ($en) { $en.LastViewed = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() }
    $true
}
function New-Entry([string]$Kind, [string]$Label, $Channel, [string]$UserId, $Members) {
    $m = if ($Channel) { $Members[$Channel.id] }
    $head = if ($Channel.header) { $Channel.header } else { $Channel.purpose }
    [pscustomobject]@{
        Kind       = $Kind
        Label      = $Label
        Id         = $Channel.id
        UserId     = $UserId
        Name       = $Channel.name
        Type       = $Channel.type
        Header     = (Get-Clean ([string]$head)) -replace '\s+', ' '
        Unread     = if ($m) { [Math]::Max(0, [int]$Channel.total_msg_count - [int]$m.msg_count) } else { 0 }
        Mentions   = if ($m) { [int]$m.mention_count } else { 0 }
        LastViewed = if ($m) { [int64]$m.last_viewed_at } else { [int64]0 }
        Status     = 'offline'
    }
}

function Load-Sidebar {
    $tid = $script:TeamId
    $channels = @(Invoke-Api "/users/me/teams/$tid/channels" | Where-Object { $_.delete_at -eq 0 })
    $members = @{}
    foreach ($m in @(Invoke-Api "/users/me/teams/$tid/channels/members")) { $members[$m.channel_id] = $m }
    $users = @(Invoke-Api "/users?in_team=$tid&per_page=200&active=true" | Where-Object { $_.delete_at -eq 0 })
    foreach ($u in $users) { $script:Names[$u.id] = Get-Clean $u.username }
    $dm = @{}
    foreach ($c in @($channels | Where-Object { $_.type -eq 'D' })) {
        $other = @($c.name -split '__' | Where-Object { $_ -ne $script:MeId })[0]
        $dm[$(if ($other) { $other } else { $script:MeId })] = $c
    }
    Resolve-Names @($dm.Keys)
    $chan = @(); $people = @(); $groups = @()
    foreach ($c in @($channels | Where-Object { $_.type -in 'O', 'P' } | Sort-Object { $_.display_name })) {
        $chan += New-Entry 'channel' (Get-Clean $c.display_name) $c '' $members
    }
    $seen = @{}
    foreach ($u in $users) { $seen[$u.id] = $true; $people += New-Entry 'user' (Get-Clean $u.username) $dm[$u.id] $u.id $members }
    foreach ($id in $dm.Keys) { if (-not $seen[$id]) { $people += New-Entry 'user' ($script:Names[$id] ?? '?') $dm[$id] $id $members } }
    foreach ($c in @($channels | Where-Object { $_.type -eq 'G' } | Sort-Object { $_.display_name })) {
        $groups += New-Entry 'group' (Get-Clean $c.display_name) $c '' $members
    }
    $people = @($people | Sort-Object { $_.Label.ToLower() })
    try {
        $status = @{}
        foreach ($s in @(Invoke-Api '/users/status/ids' 'POST' @($people.UserId))) { $status[$s.user_id] = [string]$s.status }
        foreach ($p in $people) { if ($status[$p.UserId]) { $p.Status = $status[$p.UserId] } }
    } catch {}
    $curId = if ($script:Cur) { $script:Cur.Id } else { $null }
    $script:Entries = @($chan + $people + $groups)
    $script:ById = @{}
    foreach ($e in $script:Entries) { if ($e.Id) { $script:ById[$e.Id] = $e } }
    $script:Dirty = $true
    if ($curId -and $script:ById[$curId]) {
        $script:Cur = $script:ById[$curId]
        $script:Cur.Unread = 0
        $script:Cur.Mentions = 0
    } elseif ($curId) {
        Remove-Current
    }
}

function Remove-Current {
    $gone = $script:Cur
    $moved = @()
    if ($script:Text) { $moved += $script:Text }
    $script:Text = ''
    $script:Pos = 0
    $script:EditId = ''
    $script:ReplyTo = ''
    $script:ReplyName = ''
    $script:HistIx = -1
    foreach ($m in $moved) { $script:Hist.Add($m) }
    foreach ($k in @($script:Buf.Keys)) {
        $isThread = $k.StartsWith('t:')
        if ($k -eq $gone.Id -or ($isThread -and $script:ThreadRoot -and $k -eq "t:$($script:ThreadRoot)")) { $script:Buf.Remove($k) }
    }
    foreach ($k in @($script:Drafts.Keys)) {
        if ($k -eq "c:$($gone.Id)" -or ($script:ThreadRoot -and $k -eq "t:$($script:ThreadRoot)")) { $script:Drafts.Remove($k) }
    }
    $script:ThreadRoot = ''
    $script:SelId = ''
    $script:Confirm = $null
    $script:Prompt = $null
    $script:PromptText = ''
    $script:Mode = 'main'
    $script:Scroll = 0
    $script:Cur = $null
    $script:Dirty = $true
    $next = @($script:Entries | Where-Object { $_.Id -and $_.Name -eq 'town-square' })[0]
    if (-not $next) { $next = @($script:Entries | Where-Object { $_.Id })[0] }
    if ($next) {
        Set-Flash "You no longer have access to $($gone.Label)"
        Switch-To $next
    } else {
        Set-Flash 'No conversations available'
    }
}

function Get-DraftKey {
    if ($script:ThreadRoot) { "t:$($script:ThreadRoot)" } elseif ($script:Cur) { "c:$($script:Cur.Id)" } else { '' }
}

function Save-Draft {
    $k = Get-DraftKey
    if (-not $k) { return }
    if ($script:Text -or $script:ReplyTo -or $script:EditId) {
        $script:Drafts[$k] = @{ Text = $script:Text; Pos = $script:Pos; ReplyTo = $script:ReplyTo; ReplyName = $script:ReplyName; EditId = $script:EditId }
    } else {
        $script:Drafts.Remove($k)
    }
}

function Restore-Draft {
    $k = Get-DraftKey
    $d = if ($k) { $script:Drafts[$k] }
    if ($d) {
        $script:Text = [string]$d.Text
        $script:Pos = [Math]::Min([int]$d.Pos, $script:Text.Length)
        $script:ReplyTo = [string]$d.ReplyTo
        $script:ReplyName = [string]$d.ReplyName
        $script:EditId = [string]$d.EditId
    } else {
        $script:Text = ''
        $script:Pos = 0
        $script:ReplyTo = ''
        $script:ReplyName = ''
        $script:EditId = ''
    }
    $script:HistIx = -1
}

function Save-Lost([string]$Why) {
    if ($script:Text) { $script:Hist.Add($script:Text); Set-Flash "$Why Your unsent text is in history (Up arrow)." 12 }
    $script:Text = ''
    $script:Pos = 0
    $script:ReplyTo = ''
    $script:ReplyName = ''
    $script:EditId = ''
    $script:HistIx = -1
}

function Switch-To($e) {
    $script:SwitchOk = $false
    if (-not $e.Id) {
        if ($ReadOnly) { Set-Flash 'Read-only mode: cannot start a new conversation'; return }
        try { $c = Invoke-Api '/channels/direct' 'POST' @($script:MeId, $e.UserId) } catch { Set-Flash $_.Exception.Message; return }
        $e.Id = $c.id
        $e.Type = $c.type
        $e.Name = $c.name
        $script:ById[$c.id] = $e
    }
    $b = Get-Buf $e.Id
    $ack = $true
    if (-not $b.Loaded -or $NoLive -or -not $script:Ws) {
        try { Load-Posts $e.Id $Count }
        catch {
            Set-Flash ('Could not load history: ' + $_.Exception.Message)
            if (-not $b.Loaded) { return }
            $ack = $false
        }
    }
    Save-Draft
    $b.NewAfter = if ($e.Unread -gt 0) { [int64]$e.LastViewed } else { [int64]0 }
    $b.Lines = $null
    $script:Cur = $e
    $script:Scroll = 0
    $script:ThreadRoot = ''
    $script:SelId = ''
    $script:Mode = 'main'
    Restore-Draft
    if ($ack -and ($ReadOnly -or (Set-Viewed $e.Id))) {
        $e.Unread = 0
        $e.Mentions = 0
    }
    $script:SwitchOk = $true
    $script:Dirty = $true
}
function Get-Reactions($p) {
    if ($p.metadata -and $p.metadata.reactions) { @($p.metadata.reactions) } else { @() }
}

function Get-Files($p) {
    if ($p.metadata -and $p.metadata.files) { @($p.metadata.files) } else { @() }
}

function Format-Size($n) {
    $n = [double]$n
    if ($n -lt 1024) { return "$([int]$n) B" }
    if ($n -lt 1048576) { return ('{0:N1} KB' -f ($n / 1024)) }
    if ($n -lt 1073741824) { return ('{0:N1} MB' -f ($n / 1048576)) }
    '{0:N1} GB' -f ($n / 1073741824)
}

function Get-ReactionText($p) {
    $all = @(Get-Reactions $p)
    if (-not $all.Count) { return '' }
    $parts = foreach ($g in ($all | Group-Object emoji_name)) {
        $mine = if (@($g.Group | Where-Object { $_.user_id -eq $script:MeId }).Count) { '*' } else { '' }
        ':' + (Get-Clean $g.Name) + ':x' + $g.Count + $mine
    }
    $parts -join '  '
}

function Set-Reactions($p, $list) {
    if (-not $p.metadata) { Add-Member -InputObject $p -NotePropertyName metadata -NotePropertyValue ([pscustomobject]@{}) -Force }
    Add-Member -InputObject $p.metadata -NotePropertyName reactions -NotePropertyValue @($list) -Force
}

function Build-MsgLines($b, [int]$W) {
    $lines = [Collections.Generic.List[string]]::new()
    $b.Spans = @{}
    $day = ''
    $marked = ($b.NewAfter -le 0)
    $CW = $W - 1
    $ind = ' ' * 10
    foreach ($p in $b.Posts) {
        $t = [DateTimeOffset]::FromUnixTimeMilliseconds([int64]$p.create_at).ToLocalTime()
        $d = $t.ToString('yyyy-MM-dd')
        if ($d -ne $day) { $day = $d; $lines.Add((Format-Rule $d $W '33')) }
        if (-not $marked -and [int64]$p.create_at -gt $b.NewAfter) { $marked = $true; $lines.Add((Format-Rule 'new messages' $W '31')) }
        $first = $lines.Count
        $name = Fit-Cells ($script:Names[$p.user_id] ?? '?') 18
        $time = $t.ToString('HH:mm')
        $pc = Get-Cells "[$time] ${name}: "
        $text = Get-Clean $p.message
        if ($p.root_id -and -not $b.Thread) { $text = '> ' + $text }
        if ([int64]$p.edit_at -gt 0) { $text += ' (edited)' }
        $wrapped = @(Split-Wrap $text ($CW - $pc) ($CW - 9))
        $sys = [bool]$p.type
        $nc = Get-NameColor $name
        for ($i = 0; $i -lt $wrapped.Count; $i++) {
            $body = if ($sys) { "`e[2m$($wrapped[$i])`e[0m" } else { Format-Text $wrapped[$i] }
            if ($i -eq 0) { $lines.Add(" `e[2m[$time]`e[0m `e[${nc}m$name`e[0m: $body") } else { $lines.Add($ind + $body) }
        }
        $rx = Get-ReactionText $p
        if ($rx) { $lines.Add($ind + "`e[2m" + (Fit-Cells $rx ($CW - 9)) + "`e[0m") }
        $files = @(Get-Files $p)
        for ($i = 0; $i -lt $files.Count; $i++) {
            $fl = "[file $($i + 1)] $(Get-Clean ([string]$files[$i].name)) ($(Format-Size $files[$i].size))"
            $lines.Add($ind + "`e[2m" + (Fit-Cells $fl ($CW - 9)) + "`e[0m")
        }
        $b.Spans[$p.id] = @($first, ($lines.Count - 1))
    }
    , $lines
}

function Get-MsgLines($b, [int]$W) {
    if ($null -eq $b.Lines -or $b.Width -ne $W) {
        $b.Lines = Build-MsgLines $b $W
        $b.Width = $W
    }
    , $b.Lines
}

function Get-SideItems {
    $items = [Collections.Generic.List[object]]::new()
    $items.Add(@{ Header = 'Channels' })
    foreach ($e in @($script:Entries | Where-Object { $_.Kind -eq 'channel' })) { $items.Add(@{ Entry = $e }) }
    $items.Add(@{ Header = 'Users' })
    foreach ($e in @($script:Entries | Where-Object { $_.Kind -ne 'channel' })) { $items.Add(@{ Entry = $e }) }
    , $items
}

function Format-SideItem($item, [int]$S) {
    if ($item.Header) {
        $t = ($Rule * 2) + $item.Header
        return "`e[36m" + $t + ($Rule * [Math]::Max(0, $S - (Get-Cells $t))) + "`e[0m"
    }
    $e = $item.Entry
    $count = if ($e.Mentions) { "!$($e.Mentions)" } elseif ($e.Unread) { [string]$e.Unread } else { '' }
    $prefix = Get-EntryPrefix $e
    $avail =[Math]::Max(1, $S - $(if ($count) { (Get-Cells $count) + 1 } else { 0 }))
    $text = Fit-Cells ($prefix + $e.Label) $avail -Pad
    $line = if ($count) { "$text $count" } else { $text }
    if ($e -eq $script:Cur) { return "`e[7m$line`e[0m" }
    $style = if ($e.Mentions) { '1;31' } elseif ($e.Unread) { '1;33' } elseif ($e.Kind -eq 'user') {
        switch ($e.Status) { 'online' { '32' } 'away' { '33' } 'dnd' { '31' } default { '2' } }
    } else { '0' }
    "`e[${style}m$line`e[0m"
}

function Get-EntryPrefix($e) {
    switch ($e.Kind) {
        'channel' { '#' }
        'group' { '@' }
        default { switch ($e.Status) { 'online' { '+' } 'away' { '-' } 'dnd' { '*' } default { ' ' } } }
    }
}

function Find-Entries([string]$Query, $Source = $null) {
    $q = $Query.ToLower()
    if ($null -eq $Source) { $Source = $script:Entries }
    $hits = @($Source | Where-Object { $_.Label.ToLower().Contains($q) })
    $chan = @($hits | Where-Object { $_.Kind -eq 'channel' } | Sort-Object { -not $_.Label.ToLower().StartsWith($q) }, { $_.Label.ToLower() })
    $rest = @($hits | Where-Object { $_.Kind -ne 'channel' } | Sort-Object { -not $_.Label.ToLower().StartsWith($q) }, { $_.Label.ToLower() })
    @($chan + $rest)
}

function Get-GotoMatches {
    if ($script:Mode -eq 'join') { Find-Entries $script:GotoText $script:Joinable } else { Find-Entries $script:GotoText }
}

function Get-ActiveBuf {
    if ($script:ThreadRoot) { Get-Buf "t:$($script:ThreadRoot)" } else { Get-Buf $script:Cur.Id }
}

function Get-SelPost {
    $b = Get-ActiveBuf
    foreach ($p in $b.Posts) { if ($p.id -eq $script:SelId) { return $p } }
}

function Build-Frame([int]$W, [int]$H) {
    if ($W -lt 40 -or $H -lt 8) {
        $rows = [string[]]::new($H)
        for ($i = 0; $i -lt $H; $i++) { $rows[$i] = "`e[$($i + 1);1H`e[K" }
        $rows[0] = "`e[1;1HWindow too small (need at least 40x8)`e[K"
        return @{ Rows = $rows; CurRow = $H; CurCol = 1 }
    }
    $S = [Math]::Min(26, [Math]::Max(16, [int]($W / 4)))
    $RW = $W - $S - 1
    $paneH = $H - 3
    $script:PaneH = $paneH
    $script:PaneW = $RW
    $rows = [string[]]::new($H)
    $e = $script:Cur
    $b = Get-ActiveBuf
    $lines = Get-MsgLines $b $RW
    $total = $lines.Count
    $maxScroll = [Math]::Max(0, $total - $paneH)
    $s0 = -1
    $s1 = -1
    if ($script:Mode -eq 'select') {
        if (-not $b.Spans.ContainsKey($script:SelId)) {
            if ($b.Posts.Count) { $script:SelId = $b.Posts[$b.Posts.Count - 1].id; $script:SelMoved = $true } else { $script:Mode = 'main' }
        }
        if ($b.Spans.ContainsKey($script:SelId)) {
            $s0 = $b.Spans[$script:SelId][0]
            $s1 = $b.Spans[$script:SelId][1]
            if ($script:SelMoved) {
                $endIx = $total - 1 - $script:Scroll
                if ($s1 -gt $endIx) { $script:Scroll = $total - 1 - $s1 }
                elseif ($s0 -lt $endIx - $paneH + 1) { $script:Scroll = $total - $paneH - $s0 }
                if ($s0 -lt $total - 1 - $script:Scroll - $paneH + 1) { $script:Scroll = $total - $paneH - $s0 }
                if ($script:Scroll -lt 0) { $script:Scroll = 0 }
            }
        }
        $script:SelMoved = $false
    }
    if ($script:Scroll -gt $maxScroll) { $script:Scroll = $maxScroll }
    $start = $total - $paneH - $script:Scroll
    $content = [string[]]::new($paneH)
    $mark = "`e[1;33m" + [string][char]0x258C + "`e[0m"
    for ($i = 0; $i -lt $paneH; $i++) {
        $ix = $start + $i
        $content[$i] = if ($ix -ge 0 -and $ix -lt $total) { $lines[$ix] } else { '' }
        if ($ix -ge $s0 -and $ix -le $s1 -and $s0 -ge 0) { $content[$i] = $mark + $content[$i].Substring(1) }
    }
    if ($script:Mode -in 'goto', 'join') {
        $m = @(Get-GotoMatches)
        $list = [Collections.Generic.List[object]]::new()
        $selRow = 0
        $group = ''
        for ($k = 0; $k -lt $m.Count; $k++) {
            $g = if ($m[$k].Kind -eq 'channel') { 'Channels' } else { 'Users' }
            if ($g -ne $group) { $group = $g; $list.Add(@{ Head = $g }) }
            if ($k -eq $script:GotoIx) { $selRow = $list.Count }
            $list.Add(@{ Entry = $m[$k] })
        }
        if (-not $list.Count) {
            $content[$paneH - 1] = "`e[44;97m" + (Fit-Cells ' No matches' $RW -Pad) + "`e[0m"
        } else {
            $n = [Math]::Min($paneH - 1, $list.Count)
            if ($selRow -lt $script:GotoTop) { $script:GotoTop = $selRow }
            if ($selRow -ge $script:GotoTop + $n) { $script:GotoTop = $selRow - $n + 1 }
            $script:GotoTop = [Math]::Max(0, [Math]::Min($script:GotoTop, $list.Count - $n))
            for ($k = 0; $k -lt $n; $k++) {
                $it = $list[$script:GotoTop + $k]
                $line = if ($it.Head) {
                    $hd = ($Rule * 2) + $it.Head
                    "`e[44;36m" + $hd + ($Rule * [Math]::Max(0, $RW - (Get-Cells $hd))) + "`e[0m"
                } else {
                    $style = if ($it.Entry -eq $m[[Math]::Min($script:GotoIx, $m.Count - 1)]) { '7' } else { '44;97' }
                    "`e[${style}m" + (Fit-Cells (' ' + (Get-EntryPrefix $it.Entry) + $it.Entry.Label) $RW -Pad) + "`e[0m"
                }
                $content[$paneH - $n + $k] = $line
            }
        }
    }
    if (-not $e) { $content[[Math]::Max(0, $paneH - 1)] = "`e[2m No conversation is open. Press Ctrl+G or type /join.`e[0m" }
    $items = Get-SideItems
    $curIdx = 0
    for ($i = 0; $i -lt $items.Count; $i++) { if ($items[$i].Entry -and $items[$i].Entry -eq $e) { $curIdx = $i; break } }
    $sideRows = $H - 2
    if ($curIdx -lt $script:SideTop) { $script:SideTop = $curIdx }
    if ($curIdx -ge $script:SideTop + $sideRows) { $script:SideTop = $curIdx - $sideRows + 1 }
    $head = $e.Label
    if ($e.Kind -eq 'user' -and $e.Status) { $head += " $Rule $($e.Status)" }
    elseif ($e.Header) { $head += " $Rule $($e.Header)" }
    if ($script:ThreadRoot) { $head = "Thread in $($e.Label)" }
    for ($r = 0; $r -lt $sideRows; $r++) {
        $ix = $script:SideTop + $r
        $left = if ($ix -lt $items.Count) { Format-SideItem $items[$ix] $S } else { ' ' * $S }
        $right = if ($r -eq 0) { "`e[1m" + (Fit-Cells $head $RW) + "`e[0m" } else { $content[$r - 1] }
        $rows[$r] = "`e[$($r + 1);1H$left`e[$($r + 1);$($S + 1)H`e[2m$Bar`e[0m$right`e[K"
    }
    $parts = @()
    if ($e.Label) { $parts += $e.Label }
    if (-not $NoLive -and -not $script:Ws) { $parts += '[offline]' }
    if ($ReadOnly) { $parts += '[read-only]' }
    if ($script:EditId) { $parts += '[editing: Esc cancels]' }
    if ($script:ReplyTo) { $parts += "[replying to $($script:ReplyName): Esc cancels]" }
    if ($script:Scroll -gt 0) { $parts += "[$($script:Scroll) lines below]" }
    $txt = ' ' + ($parts -join '  ') + ' '
    $statusStyle = '2'
    if ($script:Flash) { $txt = ' ' + $script:Flash + ' '; $statusStyle = '1;31' }
    $hint = ' Tab select  PgUp/PgDn scroll  Ctrl+G go to  Alt+A unread  /q quit '
    if ($script:Mode -eq 'select') { $hint = ' Up/Down choose  e edit  d delete  r reply  t thread  + react  - unreact  f files  Esc back ' }
    elseif ($script:ThreadRoot) { $hint = ' Esc closes thread  Tab select  PgUp/PgDn scroll ' }
    $tc = Get-Cells $txt
    if (-not $script:Flash -and $W - $tc - (Get-Cells $hint) -ge 2) {
        $status = "`e[${statusStyle}m" + $txt + ($Rule * ($W - $tc - (Get-Cells $hint))) + $hint + "`e[0m"
    } else {
        $txt = Fit-Cells $txt $W
        $status = "`e[${statusStyle}m" + $txt + ($Rule * [Math]::Max(0, $W - (Get-Cells $txt))) + "`e[0m"
    }
    $rows[$H - 2] = "`e[$($H - 1);1H$status`e[K"
    switch ($script:Mode) {
        'goto' { $prompt = 'Go to: '; $text = $script:GotoText; $pos = $text.Length }
        'join' { $prompt = 'Join channel: '; $text = $script:GotoText; $pos = $text.Length }
        'prompt' { $prompt = (Fit-Cells $script:Prompt.Label 30) + ': '; $text = $script:PromptText; $pos = $text.Length }
        'confirm' { $prompt = (Fit-Cells $script:Confirm.Text 40) + ' (y/n) '; $text = ''; $pos = 0 }
        'select' { $prompt = 'Select message: '; $text = ''; $pos = 0 }
        default { $prompt = '> '; $text = $script:Text; $pos = $script:Pos }
    }
    $avail = [Math]::Max(1, $W - 1 - $prompt.Length)
    $from = [Math]::Max(0, $pos - $avail + 1)
    $vis = $text.Substring($from, [Math]::Min($text.Length - $from, $avail))
    $rows[$H - 1] = "`e[$H;1H`e[1m$prompt`e[0m$vis`e[K"
    @{ Rows = $rows; CurRow = $H; CurCol = $prompt.Length + 1 + ($pos - $from) }
}

function Write-Frame($f, [bool]$Full) {
    $sb = [Text.StringBuilder]::new()
    [void]$sb.Append("`e[?25l")
    if ($Full) { [void]$sb.Append("`e[2J"); $script:Prev = @{} }
    for ($i = 0; $i -lt $f.Rows.Count; $i++) {
        if ($Full -or $script:Prev[$i] -ne $f.Rows[$i]) { [void]$sb.Append($f.Rows[$i]); $script:Prev[$i] = $f.Rows[$i] }
    }
    [void]$sb.Append("`e[$($f.CurRow);$($f.CurCol)H`e[?25h")
    [Console]::Out.Write($sb.ToString())
}

function Start-Screen { [Console]::Out.Write("`e[?1049h`e[?7l`e[2J") }
function Stop-Screen { [Console]::Out.Write("`e[0m`e[?25h`e[?7h`e[?1049l") }

function Start-Receive {
    $script:Task = $script:Ws.ReceiveAsync([ArraySegment[byte]]::new($script:RecvBuf), [Threading.CancellationToken]::None)
}

function Connect-Socket {
    $ws = [Net.WebSockets.ClientWebSocket]::new()
    $ws.Options.SetRequestHeader('Authorization', "Bearer $script:Token")
    $ws.Options.SetRequestHeader('Origin', $Server)
    $ws.Options.KeepAliveInterval = [TimeSpan]::FromSeconds(30)
    try { $ws.Options.KeepAliveTimeout = [TimeSpan]::FromSeconds(15) } catch {}
    $q = if ($script:ConnId -and $script:NextSeq -ge 0) { "?connection_id=$($script:ConnId)&sequence_number=$($script:NextSeq)" } else { '' }
    $cts = [Threading.CancellationTokenSource]::new(15000)
    try { $null = $ws.ConnectAsync([Uri]("$($Server -replace '^http', 'ws')/api/v4/websocket$q"), $cts.Token).GetAwaiter().GetResult() }
    catch { $ws.Dispose(); throw }
    $script:Ws = $ws
    $script:Mem.SetLength(0)
    $script:UpAt = [DateTime]::UtcNow
    Start-Receive
    $script:Dirty = $true
}

function Set-Backoff {
    $script:ReconnectAt = [DateTime]::UtcNow.AddSeconds([Math]::Min(60, [Math]::Pow(2, $script:Fails)) + (Get-Random -Maximum 1.0))
}

function Lose-Socket([string]$Why) {
    if ($script:Ws) { try { $script:Ws.Abort(); $script:Ws.Dispose() } catch {} }
    $script:Ws = $null
    $script:Task = $null
    $script:Mem.SetLength(0)
    if (([DateTime]::UtcNow - $script:UpAt).TotalSeconds -gt 60) { $script:Fails = 0 } else { $script:Fails++ }
    if ($script:Fails -ge 10) { $script:GiveUp = $true; Set-Flash 'Live updates off. Type /reconnect to retry.'; return }
    Set-Backoff
    Set-Flash "Connection lost ($Why), retrying..."
}

function Reset-Socket {
    $script:GiveUp = $false
    $script:Fails = 0
    $script:ReconnectAt = [DateTime]::MinValue
}

function Test-NewPost([string]$Id) {
    if ($script:Seen.ContainsKey($Id)) { return $false }
    $script:Seen[$Id] = $true
    $script:SeenQ.Enqueue($Id)
    while ($script:SeenQ.Count -gt 500) { $script:Seen.Remove($script:SeenQ.Dequeue()) }
    $true
}

function Invoke-Event($e) {
    $script:Dirty = $true
    switch ($e.event) {
        'hello' {
            $new = $e.data.connection_id
            if ($script:ConnId -and $script:ConnId -ne $new) { $script:Missed = $true }
            $script:ConnId = $new
            if ($script:Missed) {
                $script:Missed = $false
                foreach ($k in @($script:Buf.Keys)) {
                    if ($k.StartsWith('t:')) { $script:Buf.Remove($k); continue }
                    $b = $script:Buf[$k]
                    $b.Loaded = $false; $b.AllLoaded = $false; $b.Posts.Clear(); $b.Ids = @{}; $b.Lines = $null
                }
                $script:ReloadThread = [bool]$script:ThreadRoot
                $script:ReloadSidebar = $true
                $script:ReloadCurrent = $true
            }
        }
        'posted' {
            $p = $e.data.post | ConvertFrom-Json
            $en = $script:ById[$p.channel_id]
            if (-not $en) { $script:ReloadSidebar = $true; return }
            if ($en -eq $script:Cur) {
                $b = Get-Buf $p.channel_id
                Resolve-Names @($p.user_id)
                $ab = Get-ActiveBuf
                $before = (Get-MsgLines $ab $script:PaneW).Count
                Add-Post $b $p
                if ($p.root_id) {
                    $tb = $script:Buf["t:$($p.root_id)"]
                    if ($tb -and $tb.Loaded) { Add-Post $tb $p }
                }
                if ($script:Scroll -gt 0) { $script:Scroll += (Get-MsgLines $ab $script:PaneW).Count - $before }
                $now = [DateTime]::UtcNow
                if (($now - $script:KeyAt).TotalSeconds -lt 60 -and ($now - $script:ViewedAt).TotalSeconds -ge 5) { $null = Set-Viewed $p.channel_id }
            } else {
                $b = $script:Buf[$p.channel_id]
                if ($b -and $b.Loaded) { Resolve-Names @($p.user_id); Add-Post $b $p }
                if ($p.user_id -ne $script:MeId -and (Test-NewPost $p.id)) {
                    $en.Unread++
                    $direct = $e.data.channel_type -in 'D', 'G'
                    $named = $e.data.mentions -and ([string]$e.data.mentions).Contains($script:MeId)
                    if ($direct -or $named) { $en.Mentions++ }
                }
            }
        }
        'post_edited' {
            $p = $e.data.post | ConvertFrom-Json
            Apply-Edit $p.id $p.message $p.edit_at
        }
        'post_deleted' {
            $p = $e.data.post | ConvertFrom-Json
            Apply-Delete $p.id
        }
        { $_ -in 'reaction_added', 'reaction_removed' } {
            $r = $e.data.reaction | ConvertFrom-Json
            Apply-Reaction $r.post_id $r.user_id $r.emoji_name ($e.event -eq 'reaction_added')
        }
        'channel_viewed' {
            $en = $script:ById[$e.data.channel_id]
            if ($en -and $en -ne $script:Cur) { $en.Unread = 0; $en.Mentions = 0 }
        }
        'status_change' {
            foreach ($en in $script:Entries) { if ($en.UserId -eq $e.data.user_id) { $en.Status = [string]$e.data.status } }
        }
        'user_removed' { if (-not $e.data.user_id -or $e.data.user_id -eq $script:MeId) { $script:ReloadSidebar = $true } }
        { $_ -in 'direct_added', 'channel_created', 'channel_deleted', 'channel_updated', 'user_added' } { $script:ReloadSidebar = $true }
    }
}

function Update-Socket {
    if ($NoLive -or $script:GiveUp) { return }
    if (-not $script:Ws) {
        if ([DateTime]::UtcNow -lt $script:ReconnectAt) { return }
        try { Connect-Socket }
        catch {
            $script:Fails++
            $m = $_.Exception.Message
            if ($m -match '401|403|429' -or $script:Fails -ge 10) {
                $script:GiveUp = $true
                Set-Flash "Live updates off: $m. Type /reconnect to retry."
                return
            }
            Set-Backoff
        }
        return
    }
    while ($script:Task -and $script:Task.IsCompleted) {
        try { $res = $script:Task.GetAwaiter().GetResult() } catch { Lose-Socket 'error'; return }
        if ($res.MessageType -eq 'Close') { Lose-Socket 'closed'; return }
        $script:Mem.Write($script:RecvBuf, 0, $res.Count)
        if ($res.EndOfMessage) {
            $json = [Text.Encoding]::UTF8.GetString($script:Mem.ToArray())
            $script:Mem.SetLength(0)
            $e = try { $json | ConvertFrom-Json } catch { $null }
            if ($e -and $e.event) {
                if ($null -ne $e.seq) {
                    if ($script:NextSeq -ge 0 -and $e.event -ne 'hello' -and [int64]$e.seq -ne $script:NextSeq) {
                        $script:Missed = $true
                        $script:ConnId = $null
                        $script:NextSeq = -1
                        Lose-Socket 'missed messages'
                        return
                    }
                    $script:NextSeq = [int64]$e.seq + 1
                }
                try { Invoke-Event $e }
                catch {
                    $script:ReloadSidebar = $true
                    $script:ReloadCurrent = $true
                    if ($script:ThreadRoot) { $script:ReloadThread = $true }
                    $script:PendingAt = [DateTime]::MinValue
                }
            }
        }
        Start-Receive
    }
}

function Invoke-Pending {
    $now = [DateTime]::UtcNow
    if ($script:PendingNames.Count -and $now -ge $script:NameAt) {
        $ids = @($script:PendingNames.Keys)
        foreach ($id in $ids) { $script:PendingNames[$id]++ }
        foreach ($id in @($script:PendingNames.Keys)) { if ($script:PendingNames[$id] -gt 5) { $script:PendingNames.Remove($id) } }
        $left = @($script:PendingNames.Keys | Where-Object { -not $script:Names.ContainsKey($_) })
        if ($left.Count) {
            try {
                foreach ($u in @(Invoke-Api '/users/ids' 'POST' $left)) { $script:Names[$u.id] = Get-Clean $u.username; $script:PendingNames.Remove($u.id) }
                foreach ($b in $script:Buf.Values) { $b.Lines = $null }
                $script:Dirty = $true
            } catch { $script:NameAt = $now.AddSeconds([Math]::Min(60, [Math]::Pow(2, @($script:PendingNames.Values)[0]))) }
        }
    }
    if (-not ($script:ReloadSidebar -or $script:ReloadCurrent -or $script:ReloadThread)) { $script:PendingTries = 0; return }
    if ($now -lt $script:PendingAt) { return }
    $failed = ''
    if ($script:ReloadSidebar) {
        try { Load-Sidebar; $script:ReloadSidebar = $false } catch { $failed = $_.Exception.Message }
    }
    if ($script:ReloadCurrent -and -not $script:ReloadSidebar) {
        if ($script:Cur) {
            try { Load-Posts $script:Cur.Id $Count; $script:ReloadCurrent = $false; $script:Dirty = $true } catch { $failed = $_.Exception.Message }
        } else { $script:ReloadCurrent = $false }
    }
    if ($script:ReloadThread -and -not $script:ReloadSidebar) {
        if ($script:ThreadRoot) {
            try { Load-Thread $script:ThreadRoot; $script:ReloadThread = $false; $script:Dirty = $true } catch { $failed = $_.Exception.Message }
        } else { $script:ReloadThread = $false }
    }
    if ($failed) {
        $script:PendingTries++
        if ($script:PendingTries -ge 6) {
            $script:ReloadSidebar = $false
            $script:ReloadCurrent = $false
            $script:ReloadThread = $false
            $script:PendingTries = 0
            Set-Flash "Could not refresh: $failed. Switch conversations to reload."
        } else {
            $script:PendingAt = $now.AddSeconds([Math]::Min(60, [Math]::Pow(2, $script:PendingTries)))
            Set-Flash "Refresh failed, retrying: $failed"
        }
    } elseif (-not ($script:ReloadSidebar -or $script:ReloadCurrent -or $script:ReloadThread)) {
        $script:PendingTries = 0
    }
}
function Get-LastRoot {
    $b = Get-ActiveBuf
    if (-not $b.Posts.Count) { return '' }
    $p = $b.Posts[$b.Posts.Count - 1]
    if ($p.root_id) { $p.root_id } else { $p.id }
}

function Move-Entry([int]$Delta) {
    $c = @($script:Entries | Where-Object { $_.Id })
    if (-not $c.Count) { return }
    $i = [Array]::IndexOf($c, $script:Cur)
    Switch-To $c[((($i + $Delta) % $c.Count) + $c.Count) % $c.Count]
}

function Move-Unread {
    $c = @($script:Entries | Where-Object { $_.Id -and $_ -ne $script:Cur -and ($_.Unread -gt 0 -or $_.Mentions -gt 0) })
    if (-not $c.Count) { Set-Flash 'No unread conversations'; return }
    $pick = @($c | Where-Object { $_.Mentions -gt 0 })[0]
    if (-not $pick) { $pick = $c[0] }
    Switch-To $pick
}

function Scroll-Pane([int]$Dir) {
    $b = Get-ActiveBuf
    $page = [Math]::Max(1, $script:PaneH - 2)
    if ($Dir -gt 0) {
        $total = (Get-MsgLines $b $script:PaneW).Count
        if ($script:Scroll + $page -gt [Math]::Max(0, $total - $script:PaneH) -and -not $b.AllLoaded -and $b.Posts.Count) {
            try { Load-Posts $script:Cur.Id $Count $b.Posts[0].id } catch { Set-Flash $_.Exception.Message }
            $total = (Get-MsgLines $b $script:PaneW).Count
        }
        $script:Scroll = [Math]::Min($script:Scroll + $page, [Math]::Max(0, $total - $script:PaneH))
    } else {
        $script:Scroll = [Math]::Max(0, $script:Scroll - $page)
    }
}

function Step-History([int]$d) {
    $n = $script:Hist.Count
    $ix = [Math]::Max(-1, [Math]::Min($n - 1, $script:HistIx + $d))
    $script:HistIx = $ix
    $script:Text = if ($ix -ge 0) { $script:Hist[$n - 1 - $ix] } else { '' }
    $script:Pos = $script:Text.Length
}

function Submit-Input {
    $t = $script:Text.Trim()
    if (-not $t) { return }
    $orig = $script:Text
    $script:Text = ''
    $script:Pos = 0
    $script:HistIx = -1
    if ($script:EditId) { Submit-Edit $t; return }
    $script:Hist.Add($t)
    if ($t -in '/q', '/quit') { $script:Quit = $true; return }
    if ($t -eq '/reconnect') { Reset-Socket; Set-Flash 'Reconnecting...'; return }
    if ($t -match '^/j\s+(.+)$') {
        $q = $Matches[1]
        $m = @(Find-Entries $q)
        if ($m.Count) { Switch-To $m[0] } else { Set-Flash "No match for '$q'" }
        return
    }
    if ($t -match '^/join(\s+.*)?$') { Start-Join ([string]$Matches[1]).Trim(); return }
    if ($t -eq '/leave') { Start-Leave; return }
    if (-not $script:Cur) { Set-Flash 'No conversation is open'; return }
    $root = ''
    if ($t -match '^/r\s+(.+)$') {
        $t = $Matches[1]
        $root = Get-LastRoot
        if (-not $root) { Set-Flash 'Nothing to reply to'; return }
    } elseif ($t.StartsWith('//')) {
        $t = $t.Substring(1)
    } elseif ($t.StartsWith('/')) {
        Set-Flash "Unknown command: $($t.Split(' ')[0])"
        return
    }
    $keepText = { $script:Text = $orig; $script:Pos = $orig.Length }
    if ($ReadOnly) { Set-Flash 'Read-only mode: nothing was sent'; & $keepText; return }
    if ($script:ThreadRoot -and -not (Get-ActiveBuf).Ids.ContainsKey($script:ThreadRoot)) { Set-Flash 'This thread is reloading: try again in a moment'; & $keepText; return }
    if (-not $root) { $root = if ($script:ReplyTo) { $script:ReplyTo } else { $script:ThreadRoot } }
    try {
        $null = Invoke-Api '/posts' 'POST' @{ channel_id = $script:Cur.Id; message = $t; root_id = [string]$root }
    } catch { Set-Flash $_.Exception.Message; & $keepText; return }
    $script:Scroll = 0
    $script:ReplyTo = ''
    $script:ReplyName = ''
    if (-not $script:Ws) {
        try {
            Load-Posts $script:Cur.Id $Count
            if ($script:ThreadRoot) { Load-Thread $script:ThreadRoot }
        } catch { Set-Flash $_.Exception.Message }
    }
}

function Invoke-GotoKey($k) {
    $m = @(Get-GotoMatches)
    switch ($k.Key) {
        'Escape' { $script:Mode = 'main'; $script:GotoText = '' }
        'Enter' {
            $joining = $script:Mode -eq 'join'
            $script:Mode = 'main'
            $script:GotoText = ''
            if ($m.Count) {
                $pick = $m[[Math]::Min($script:GotoIx, $m.Count - 1)]
                if ($joining) { Join-Channel $pick } else { Switch-To $pick }
            }
        }
        'Backspace' {
            if ($script:GotoText.Length) { $script:GotoText = $script:GotoText.Substring(0, $script:GotoText.Length - 1); $script:GotoIx = 0 }
        }
        'UpArrow' { $script:GotoIx = [Math]::Max(0, $script:GotoIx - 1) }
        'DownArrow' { $script:GotoIx = [Math]::Max(0, [Math]::Min($m.Count - 1, $script:GotoIx + 1)) }
        default {
            if (-not [char]::IsControl($k.KeyChar)) { $script:GotoText += [string]$k.KeyChar; $script:GotoIx = 0 }
        }
    }
}

function Invoke-Key($k) {
    $script:Dirty = $true
    if ($script:Mode -in 'goto', 'join') { Invoke-GotoKey $k; return }
    if ($script:Mode -eq 'prompt') { Invoke-PromptKey $k; return }
    if ($script:Mode -eq 'confirm') { Invoke-ConfirmKey $k; return }
    $ctrl = [bool]($k.Modifiers -band [ConsoleModifiers]::Control)
    $alt = [bool]($k.Modifiers -band [ConsoleModifiers]::Alt)
    if ($ctrl -and $k.Key -eq 'N') { Move-Entry 1; return }
    if ($ctrl -and $k.Key -eq 'P') { Move-Entry -1; return }
    if ($ctrl -and $k.Key -eq 'G') { $script:Mode = 'goto'; $script:GotoText = ''; $script:GotoIx = 0; return }
    if ($alt -and $k.Key -eq 'A') { Move-Unread; return }
    if ($script:Mode -eq 'select') { Invoke-SelectKey $k; return }
    if (-not $script:Cur -and $k.Key -in 'Tab', 'PageUp', 'PageDown') { return }
    switch ($k.Key) {
        'Enter' { Submit-Input }
        'Tab' { Enter-Select }
        'Escape' {
            if ($script:Text -or $script:EditId -or $script:ReplyTo) { $script:Text = ''; $script:Pos = 0; $script:EditId = ''; $script:ReplyTo = '' }
            elseif ($script:ThreadRoot) { Close-Thread }
        }
        'Backspace' { if ($script:Pos -gt 0) { $script:Text = $script:Text.Remove($script:Pos - 1, 1); $script:Pos-- } }
        'Delete' { if ($script:Pos -lt $script:Text.Length) { $script:Text = $script:Text.Remove($script:Pos, 1) } }
        'LeftArrow' { if ($script:Pos -gt 0) { $script:Pos-- } }
        'RightArrow' { if ($script:Pos -lt $script:Text.Length) { $script:Pos++ } }
        'Home' { $script:Pos = 0 }
        'End' { $script:Pos = $script:Text.Length }
        'UpArrow' { Step-History 1 }
        'DownArrow' { Step-History -1 }
        'PageUp' { Scroll-Pane 1 }
        'PageDown' { Scroll-Pane -1 }
        default {
            if (-not $ctrl -and -not $alt -and -not [char]::IsControl($k.KeyChar)) {
                $script:Text = $script:Text.Insert($script:Pos, [string]$k.KeyChar)
                $script:Pos++
            }
        }
    }
}

function Apply-Edit([string]$Id, [string]$Message, $EditAt) {
    foreach ($b in $script:Buf.Values) {
        if (-not $b.Ids.ContainsKey($Id)) { continue }
        foreach ($x in $b.Posts) { if ($x.id -eq $Id) { $x.message = $Message; $x.edit_at = $EditAt } }
        $b.Lines = $null
    }
    $script:Dirty = $true
}

function Apply-Delete([string]$Id) {
    foreach ($b in $script:Buf.Values) { Remove-Post $b $Id }
    if ($script:Buf.ContainsKey("t:$Id")) { $script:Buf.Remove("t:$Id") }
    foreach ($k in @($script:Drafts.Keys)) {
        $d = $script:Drafts[$k]
        if ($k -eq "t:$Id" -or $d.ReplyTo -eq $Id -or $d.EditId -eq $Id) {
            if ($d.Text -and $d.Text -ne $script:Text) { $script:Hist.Add([string]$d.Text) }
            $script:Drafts.Remove($k)
        }
    }
    if ($script:ThreadRoot -eq $Id) { Close-Thread -Lost }
    elseif ($script:ReplyTo -eq $Id -or $script:EditId -eq $Id) { Save-Lost 'The message you were answering was deleted.' }
    $script:Dirty = $true
}
function Apply-Reaction([string]$PostId, [string]$UserId, [string]$Emoji, [bool]$Add) {
    foreach ($b in $script:Buf.Values) {
        if (-not $b.Ids.ContainsKey($PostId)) { continue }
        foreach ($p in $b.Posts) {
            if ($p.id -ne $PostId) { continue }
            $keep = @(Get-Reactions $p | Where-Object { -not ($_.user_id -eq $UserId -and $_.emoji_name -eq $Emoji) })
            if ($Add) { $keep += [pscustomobject]@{ user_id = $UserId; post_id = $PostId; emoji_name = $Emoji } }
            Set-Reactions $p $keep
        }
        $b.Lines = $null
    }
    $script:Dirty = $true
}

function Load-Thread([string]$Root) {
    $key = "t:$Root"
    if ($script:Buf.ContainsKey($key)) { $script:Buf.Remove($key) }
    $b = Get-Buf $key
    $data = Invoke-Api "/posts/$Root/thread"
    $posts = @($data.order | ForEach-Object { $data.posts.$_ })
    Resolve-Names @($posts.user_id)
    foreach ($p in $posts) { Add-Post $b $p -NoSort }
    Sort-Posts $b
    $b.Loaded = $true
    $b.Lines = $null
}

function Open-Thread {
    $p = Get-SelPost
    if (-not $p) { return }
    $root = if ($p.root_id) { $p.root_id } else { $p.id }
    try { Load-Thread $root } catch { Set-Flash $_.Exception.Message; return }
    $keep = $p.id
    Save-Draft
    $script:ThreadRoot = $root
    Restore-Draft
    $script:Scroll = 0
    $b = Get-ActiveBuf
    $script:SelId = if ($b.Ids.ContainsKey($keep)) { $keep } elseif ($b.Posts.Count) { $b.Posts[$b.Posts.Count - 1].id } else { '' }
    $script:SelMoved = $true
    $script:Mode = 'select'
}

function Close-Thread([switch]$Lost) {
    if ($Lost) {
        Save-Lost 'The thread was deleted.'
        $script:Drafts.Remove("t:$($script:ThreadRoot)")
    } else {
        Save-Draft
    }
    $script:ThreadRoot = ''
    Restore-Draft
    $script:SelId = ''
    $script:Scroll = 0
    $script:Mode = 'main'
    $script:Dirty = $true
}
function Enter-Select {
    $b = Get-ActiveBuf
    if (-not $b.Posts.Count) { Set-Flash 'No messages here'; return }
    $script:Mode = 'select'
    $script:SelId = $b.Posts[$b.Posts.Count - 1].id
    $script:SelMoved = $true
}

function Find-PostIndex($b, [string]$Id) {
    for ($j = 0; $j -lt $b.Posts.Count; $j++) { if ($b.Posts[$j].id -eq $Id) { return $j } }
    0
}

function Move-Sel([int]$d) {
    $b = Get-ActiveBuf
    if (-not $b.Posts.Count) { return }
    $ni = (Find-PostIndex $b $script:SelId) + $d
    if ($ni -lt 0 -and -not $b.AllLoaded -and -not $script:ThreadRoot) {
        try { Load-Posts $script:Cur.Id $Count $b.Posts[0].id } catch { Set-Flash $_.Exception.Message; return }
        $ni = (Find-PostIndex $b $script:SelId) + $d
    }
    $ni = [Math]::Max(0, [Math]::Min($b.Posts.Count - 1, $ni))
    $script:SelId = $b.Posts[$ni].id
    $script:SelMoved = $true
}

function Start-Edit {
    $p = Get-SelPost
    if (-not $p) { return }
    if ($ReadOnly) { Set-Flash 'Read-only mode: cannot edit'; return }
    if ($p.user_id -ne $script:MeId) { Set-Flash 'You can only edit your own messages'; return }
    if ($p.type) { Set-Flash 'System messages cannot be edited'; return }
    if ([string]$p.message -match '[\r\n]') { Set-Flash 'Multi-line messages cannot be edited here'; return }
    if ($script:Text -or $script:ReplyTo -or $script:EditId) { Set-Flash 'Send or clear (Esc) the current message first'; $script:Mode = 'main'; return }
    $script:EditId = $p.id
    $script:Text = Get-Clean ([string]$p.message)
    $script:Pos = $script:Text.Length
    $script:ReplyTo = ''
    $script:Mode = 'main'
}

function Submit-Edit([string]$t) {
    try {
        $r = Invoke-Api "/posts/$($script:EditId)/patch" 'PUT' @{ message = $t }
        Apply-Edit $r.id ([string]$r.message) $r.edit_at
        $script:EditId = ''
    } catch {
        Set-Flash $_.Exception.Message
        $script:Text = $t
        $script:Pos = $t.Length
    }
}

function Invoke-Delete([string]$Id) {
    try {
        $null = Invoke-Api "/posts/$Id" 'DELETE'
        Apply-Delete $Id
    } catch { Set-Flash $_.Exception.Message }
}

function Start-Delete {
    $p = Get-SelPost
    if (-not $p) { return }
    if ($ReadOnly) { Set-Flash 'Read-only mode: cannot delete'; return }
    if ($p.user_id -ne $script:MeId) { Set-Flash 'You can only delete your own messages'; return }
    Start-Confirm 'Delete this message?' { param($t, $arg) Invoke-Delete $arg } $p.id 'select'
}

function Start-Reply {
    $p = Get-SelPost
    if (-not $p) { return }
    $script:Mode = 'main'
    if ($script:ThreadRoot) { Set-Flash 'Replies in this view go to the thread'; return }
    if ($script:EditId) { Set-Flash 'Finish or cancel (Esc) the edit first'; return }
    $script:ReplyTo = if ($p.root_id) { $p.root_id } else { $p.id }
    $script:ReplyName = Get-Clean ([string]($script:Names[$p.user_id] ?? '?'))
}

function Set-React([string]$PostId, [string]$Text, [bool]$Add) {
    $name = $Text.Trim().Trim(':').ToLower()
    if ($name -notmatch '^[a-z0-9_+-]{1,64}$') { Set-Flash 'Invalid emoji name'; return }
    try {
        if ($Add) { $null = Invoke-Api '/reactions' 'POST' @{ user_id = $script:MeId; post_id = $PostId; emoji_name = $name } }
        else { $null = Invoke-Api "/users/$($script:MeId)/posts/$PostId/reactions/$name" 'DELETE' }
        Apply-Reaction $PostId $script:MeId $name $Add
    } catch { Set-Flash $_.Exception.Message }
}

function Start-React([bool]$Add) {
    $p = Get-SelPost
    if (-not $p) { return }
    if ($ReadOnly) { Set-Flash 'Read-only mode: cannot react'; return }
    $label = if ($Add) { 'React with emoji name' } else { 'Remove emoji name' }
    Start-Prompt $label { param($t, $arg) Set-React $arg.Id $t $arg.Add } @{ Id = $p.id; Add = $Add } 'select'
}

function Get-SafeName([string]$Name) {
    $n = [IO.Path]::GetFileName(($Name -replace '\\', '/'))
    $n = ($n -replace '[<>:"/\\|?*\x00-\x1F\x7F-\x9F]', '_').Trim().TrimEnd('.', ' ')
    if (-not $n) { $n = 'file' }
    if ($n -match '^(con|prn|aux|nul|com[0-9]|lpt[0-9])(\..*)?$') { $n = '_' + $n }
    if ($n.Length -gt 120) {
        $ext = [IO.Path]::GetExtension($n)
        if ($ext.Length -gt 20) { $ext = '' }
        $n = $n.Substring(0, 120 - $ext.Length) + $ext
    }
    $n
}

function Save-File($f) {
    $id = [string]$f.id
    if ($id -notmatch '^[A-Za-z0-9]{1,40}$') { Set-Flash 'Invalid file id'; return }
    if ([double]$f.size -gt 104857600) { Set-Flash 'File is larger than 100 MB: not downloaded'; return }
    $dir = Join-Path ([Environment]::GetFolderPath('UserProfile')) 'Downloads'
    try {
        $null = New-Item -ItemType Directory -Force $dir
        $r = Invoke-WebRequest -Uri "$Server/api/v4/files/$id" -Headers @{ Authorization = "Bearer $script:Token" } -TimeoutSec 120 -MaximumRedirection 0 -SkipHttpErrorCheck -UseBasicParsing
        if ([int]$r.StatusCode -ne 200) { throw "Download failed ($([int]$r.StatusCode))" }
        $safe = Get-SafeName ([string]$f.name)
        $base = [IO.Path]::GetFileNameWithoutExtension($safe)
        $ext = [IO.Path]::GetExtension($safe)
        $path = Join-Path $dir $safe
        $i = 1
        while (Test-Path -LiteralPath $path) { $path = Join-Path $dir "$base ($i)$ext"; $i++ }
        $bytes = $r.RawContentStream.ToArray()
        [IO.File]::WriteAllBytes($path, $bytes)
        Set-Flash "Saved $path" 12
    } catch { Set-Flash $_.Exception.Message }
}

function Start-Files {
    $p = Get-SelPost
    if (-not $p) { return }
    $files = @(Get-Files $p)
    if (-not $files.Count) { Set-Flash 'No files on this message'; return }
    if ($files.Count -eq 1) { Save-File $files[0]; return }
    Start-Prompt "File number (1-$($files.Count))" {
        param($t, $arg)
        if ($t -match '^\d+$' -and [int]$t -ge 1 -and [int]$t -le $arg.Count) { Save-File $arg[[int]$t - 1] } else { Set-Flash 'Invalid file number' }
    } $files 'select'
}

function Start-Prompt([string]$Label, [scriptblock]$Action, $Arg, [string]$Back = 'select') {
    $script:Prompt = @{ Label = $Label; Action = $Action; Arg = $Arg; Back = $Back }
    $script:PromptText = ''
    $script:Mode = 'prompt'
}

function Invoke-PromptKey($k) {
    $pr = $script:Prompt
    switch ($k.Key) {
        'Escape' { $script:Mode = $pr.Back }
        'Enter' {
            $script:Mode = $pr.Back
            $t = $script:PromptText.Trim()
            if ($t) { & $pr.Action $t $pr.Arg }
        }
        'Backspace' { if ($script:PromptText.Length) { $script:PromptText = $script:PromptText.Substring(0, $script:PromptText.Length - 1) } }
        default { if (-not [char]::IsControl($k.KeyChar)) { $script:PromptText += [string]$k.KeyChar } }
    }
}

function Start-Confirm([string]$Text, [scriptblock]$Action, $Arg, [string]$Back = 'select') {
    $script:Confirm = @{ Text = $Text; Action = $Action; Arg = $Arg; Back = $Back }
    $script:Mode = 'confirm'
}

function Invoke-ConfirmKey($k) {
    $c = $script:Confirm
    $script:Mode = $c.Back
    if ($k.KeyChar -eq 'y' -or $k.KeyChar -eq 'Y') { & $c.Action '' $c.Arg }
}

function Start-Join([string]$Query) {
    if ($ReadOnly) { Set-Flash 'Read-only mode: cannot join channels'; return }
    try {
        $all = @(Invoke-Api "/teams/$($script:TeamId)/channels?per_page=200" | Where-Object { $_.type -eq 'O' -and $_.delete_at -eq 0 -and -not $script:ById.ContainsKey($_.id) })
    } catch { Set-Flash $_.Exception.Message; return }
    if (-not $all.Count) { Set-Flash 'No other public channels to join'; return }
    $script:Joinable = @($all | ForEach-Object { New-Entry 'channel' (Get-Clean $_.display_name) $_ '' @{} })
    $script:Mode = 'join'
    $script:GotoText = $Query
    $script:GotoIx = 0
    $script:GotoTop = 0
}

function Join-Channel($e) {
    try {
        $null = Invoke-Api "/channels/$($e.Id)/members" 'POST' @{ user_id = $script:MeId }
        Load-Sidebar
        $en = $script:ById[$e.Id]
        if ($en) { Switch-To $en }
    } catch { Set-Flash $_.Exception.Message }
}

function Start-Leave {
    $c = $script:Cur
    if ($ReadOnly) { Set-Flash 'Read-only mode: cannot leave channels'; return }
    if ($c.Kind -ne 'channel') { Set-Flash 'Only channels can be left'; return }
    Start-Confirm "Leave #$($c.Label)?" { param($t, $arg) Leave-Channel $arg } $c 'main'
}

function Leave-Channel($c) {
    try {
        $null = Invoke-Api "/channels/$($c.Id)/members/$($script:MeId)" 'DELETE'
        if ($script:Buf.ContainsKey($c.Id)) { $script:Buf.Remove($c.Id) }
        $script:ReloadSidebar = $true
        $script:PendingAt = [DateTime]::MinValue
    } catch { Set-Flash $_.Exception.Message }
}

function Invoke-SelectKey($k) {
    switch ($k.Key) {
        { $_ -in 'Escape', 'Tab' } { $script:Mode = 'main'; return }
        'UpArrow' { Move-Sel -1; return }
        'DownArrow' { Move-Sel 1; return }
        'PageUp' { Scroll-Pane 1; return }
        'PageDown' { Scroll-Pane -1; return }
        'Enter' { Open-Thread; return }
    }
    switch -CaseSensitive ([string]$k.KeyChar) {
        'k' { Move-Sel -1 }
        'j' { Move-Sel 1 }
        't' { Open-Thread }
        'e' { Start-Edit }
        'd' { Start-Delete }
        'r' { Start-Reply }
        '+' { Start-React $true }
        '-' { Start-React $false }
        'f' { Start-Files }
    }
}

function Start-MainLoop {
    $lastW = 0
    $lastH = 0
    $full = $true
    while (-not $script:Quit) {
        try {
            Update-Socket
            Invoke-Pending
            while ([Console]::KeyAvailable) {
                $script:KeyAt = [DateTime]::UtcNow
                Invoke-Key ([Console]::ReadKey($true))
            }
        } catch { Set-Flash $_.Exception.Message }
        $w = [Console]::WindowWidth
        $h = [Console]::WindowHeight
        if ($w -ne $lastW -or $h -ne $lastH) { $lastW = $w; $lastH = $h; $full = $true; $script:Dirty = $true }
        if ($script:FlashUntil -and [DateTime]::UtcNow -gt $script:FlashUntil) { $script:Flash = ''; $script:FlashUntil = $null; $script:Dirty = $true }
        if ($script:Dirty) {
            $script:Dirty = $false
            Write-Frame (Build-Frame $w $h) $full
            $full = $false
        }
        Start-Sleep -Milliseconds 30
    }
}

if ($Logout) { $done = Disconnect-Saved; exit $(if ($done) { 0 } else { 1 }) }

$failed = $false
$err = ''
try {
    Connect-Server
    $me = Invoke-Api '/users/me'
    $script:MeId = $me.id
    $script:MeName = Get-Clean $me.username
    $teams = @(Invoke-Api '/users/me/teams' | Sort-Object display_name)
    if (-not $teams.Count) { throw 'No teams found for this account.' }
    $team = if ($teams.Count -eq 1) { $teams[0] } else { Select-Team $teams }
    $script:TeamId = $team.id
    $script:TeamName = Get-Clean $team.display_name
    Load-Sidebar
    $first = @($script:Entries | Where-Object { $_.Id -and $_.Name -eq 'town-square' })[0]
    if (-not $first) { $first = @($script:Entries | Where-Object { $_.Id })[0] }
    if (-not $first) { throw 'No conversations found.' }
    Switch-To $first
    if (-not $script:SwitchOk) { throw "Could not open the first conversation. $script:Flash" }
    Start-Screen
    Start-MainLoop
} catch {
    $err = $_.Exception.Message
    $failed = $true
} finally {
    Stop-Screen
    if ($script:Ws) { try { $script:Ws.Abort(); $script:Ws.Dispose() } catch {} }
    if ($script:Token -and -not $script:Saved) { try { $null = Invoke-Api '/users/logout' 'POST' } catch {} }
}
if ($failed) { Write-Host $err -ForegroundColor Red; exit 1 }
