#Requires -Version 7.0
[CmdletBinding()]
param([string]$Script = (Join-Path $PSScriptRoot '..\client.ps1'))

$ErrorActionPreference = 'Stop'
$Script = (Resolve-Path $Script).Path
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("client-tests-" + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory $tmp

class FakeWs {
    [Collections.Generic.Queue[string]] $Q = [Collections.Generic.Queue[string]]::new()
    [object] ReceiveAsync([ArraySegment[byte]]$seg, [Threading.CancellationToken]$ct) {
        if ($this.Q.Count -eq 0) { return ([Threading.Tasks.TaskCompletionSource[object]]::new()).Task }
        $b = [Text.Encoding]::UTF8.GetBytes($this.Q.Dequeue())
        [Array]::Copy($b, 0, $seg.Array, $seg.Offset, $b.Length)
        return [Threading.Tasks.Task]::FromResult([pscustomobject]@{ MessageType = 'Text'; Count = $b.Length; EndOfMessage = $true })
    }
    [void] Abort() {}
    [void] Dispose() {}
}

$script:TestFail = 0
$script:TestPass = 0
function Ck([string]$Name, $Cond) {
    if ($Cond) { $script:TestPass++; "ok   $Name" } else { $script:TestFail++; "FAIL $Name" }
}

$Server = 'https://x.test'
$Count = 50
$ReadOnly = [switch]$false
$NoRemember = [switch]$false
$NoLive = [switch]$false
$Logout = [switch]$false

$t = $null
$e = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($Script, [ref]$t, [ref]$e)
if ($e.Count) { "FAIL parse: $($e[0].Message)"; exit 1 }
$fns = $ast.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] }, $false)
$text = Get-Content $Script -Raw
$firstFn = ($fns | Sort-Object { $_.Extent.StartOffset })[0].Extent.StartOffset
$startPre = $text.IndexOf('$ErrorActionPreference')
$pre = $text.Substring($startPre, $firstFn - $startPre)
foreach ($f in $fns) { . ([scriptblock]::Create($f.Extent.Text)) }
$mainText = $text.Substring($text.IndexOf('if ($Logout)'))

$script:Log = [Collections.Generic.List[object]]::new()
$script:Prompts = [Collections.Generic.List[string]]::new()
$script:Web = $null
$script:W = $null

function Read-Host {
    param([string]$Prompt, [switch]$AsSecureString)
    $script:Prompts.Add($Prompt)
    if ($AsSecureString) { ConvertTo-SecureString 'synthetic' -AsPlainText -Force } else { 'synthetic-user' }
}

function Invoke-WebRequest {
    param($Uri, $Method = 'GET', $Headers, $Body, $ContentType, $TimeoutSec, $MaximumRedirection, [switch]$SkipHttpErrorCheck, [switch]$UseBasicParsing)
    $path = [string]$Uri -replace '^https?://[^/]+/api/v4', ''
    $auth = if ($Headers) { [string]$Headers.Authorization } else { '' }
    $script:Log.Add([pscustomobject]@{ M = $Method; Path = $path; Uri = [string]$Uri; Auth = $auth; Body = $Body })
    $r = & $script:Web $Method $path $Body ([string]$Uri)
    $content = if ($null -ne $r.Body) { ConvertTo-Json -InputObject $r.Body -Depth 12 -Compress } else { '' }
    $h = @{}
    if ($r.Token) { $h['Token'] = @($r.Token) }
    [pscustomobject]@{ StatusCode = $r.Code; Content = $content; Headers = $h }
}

function Calls([string]$Regex) { @($script:Log | Where-Object { "$($_.M) $($_.Path)" -match $Regex }) }

function New-Post($Id, $User, $Msg, $N, $Root = '', $Channel = 'c1') {
    @{ id = $Id; user_id = $User; channel_id = $Channel; message = $Msg; create_at = 1700000000000 + $N * 1000; edit_at = 0; root_id = $Root; type = ''; delete_at = 0 }
}

function New-World {
    $script:W = @{
        Fail     = @{}
        Channels = [Collections.Generic.List[object]]::new()
        Members  = @{}
        Posts    = @{ c1 = [Collections.Generic.List[object]]::new(); c2 = [Collections.Generic.List[object]]::new(); d1 = [Collections.Generic.List[object]]::new() }
        Users    = @{ u1 = 'me'; u2 = 'bob'; u9 = 'zed' }
        Sent     = [Collections.Generic.List[object]]::new()
    }
    foreach ($c in @(
            @{ id = 'c1'; type = 'O'; name = 'town-square'; display_name = 'Town Square' },
            @{ id = 'c2'; type = 'O'; name = 'off-topic'; display_name = 'Off Topic' },
            @{ id = 'd1'; type = 'D'; name = 'u1__u2'; display_name = '' })) {
        $c.delete_at = 0; $c.header = ''; $c.purpose = ''; $c.total_msg_count = 0
        $script:W.Channels.Add($c)
        $script:W.Members[$c.id] = @{ channel_id = $c.id; msg_count = 0; mention_count = 0; last_viewed_at = 0 }
    }
    $script:Web = {
        param($Method, $Path, $Body, $Uri)
        $w = $script:W
        foreach ($k in @($w.Fail.Keys)) {
            if ("$Method $Path" -match $k) {
                $v = $w.Fail[$k]
                if ($v -is [string]) { throw ([Type]$v)::new('mock failure') }
                return @{ Code = [int]$v; Body = @{ message = "mock $v" } }
            }
        }
        switch -Regex ($Path) {
            '^/users/me$' { return @{ Code = 200; Body = @{ id = 'u1'; username = 'me' } } }
            '^/users/me/teams/t1/channels/members$' { return @{ Code = 200; Body = @($w.Members.Values) } }
            '^/users/me/teams/t1/channels$' { return @{ Code = 200; Body = @($w.Channels) } }
            '^/users\?in_team' { return @{ Code = 200; Body = @(@{ id = 'u2'; username = 'bob'; delete_at = 0 }) } }
            '^/users/status/ids$' { return @{ Code = 200; Body = @() } }
            '^/users/ids$' { $ids = @(ConvertFrom-Json $Body); return @{ Code = 200; Body = @($ids | Where-Object { $w.Users.ContainsKey($_) } | ForEach-Object { @{ id = $_; username = $w.Users[$_] } }) } }
            '^/channels/(\w+)/posts\?per_page=(\d+)(&before=(\w+))?$' {
                $list = @($w.Posts[$Matches[1]] | Sort-Object { $_.create_at })
                $n = [int]$Matches[2]
                if ($Matches[4]) {
                    $i = 0
                    for ($j = 0; $j -lt $list.Count; $j++) { if ($list[$j].id -eq $Matches[4]) { $i = $j } }
                    $list = @($list[0..([Math]::Max(0, $i) - 1)] | Where-Object { $_ })
                    if ($i -eq 0) { $list = @() }
                }
                $page = @($list | Select-Object -Last $n)
                [array]::Reverse($page)
                $posts = @{}
                foreach ($p in $page) { $posts[$p.id] = $p }
                return @{ Code = 200; Body = @{ order = @($page | ForEach-Object { $_.id }); posts = $posts } }
            }
            '^/posts/(\w+)/thread$' {
                $root = $Matches[1]
                $all = @($w.Posts.Values | ForEach-Object { $_ } | Where-Object { $_.id -eq $root -or $_.root_id -eq $root })
                $posts = @{}
                foreach ($p in $all) { $posts[$p.id] = $p }
                return @{ Code = 200; Body = @{ order = @($all | ForEach-Object { $_.id }); posts = $posts } }
            }
            '^/posts$' { $w.Sent.Add((ConvertFrom-Json $Body)); return @{ Code = 201; Body = @{ id = 'new1' } } }
            '^/channels/members/me/view$' { return @{ Code = 200; Body = @{ status = 'OK' } } }
            '^/users/logout$' { return @{ Code = 200; Body = @{ status = 'OK' } } }
            '^/users/login$' { return @{ Code = 200; Token = 'fresh-token'; Body = @{ id = 'u1' } } }
            default { return @{ Code = 200; Body = @{} } }
        }
    }
}

function Reset-App {
    $script:Log.Clear()
    $script:Prompts.Clear()
    Invoke-Expression $pre
    $script:store = Join-Path $tmp 'current\session.xml'
    $script:MeId = 'u1'
    $script:MeName = 'me'
    $script:TeamId = 't1'
    $script:Names = @{ u1 = 'me'; u2 = 'bob' }
}

function Set-Unread($Id, $Total, $Seen, $Mentions) {
    ($script:W.Channels | Where-Object { $_.id -eq $Id }).total_msg_count = $Total
    $script:W.Members[$Id].msg_count = $Seen
    $script:W.Members[$Id].mention_count = $Mentions
    $script:W.Members[$Id].last_viewed_at = 1700000000000
}

function OpenT($Id) { $script:SelId = $Id; Open-Thread; $script:Mode = 'main' }
function Entry($Id) { $script:Entries | Where-Object { $_.Id -eq $Id } | Select-Object -First 1 }
function K($ch, $key = $null, $mod = 0) {
    if (-not $key) { $key = [ConsoleKey]::A }
    [ConsoleKeyInfo]::new([char]$ch, $key, (($mod -band 1) -ne 0), (($mod -band 4) -ne 0), (($mod -band 2) -ne 0))
}
function Press($key, $mod = 0) { Invoke-Key (K 0 $key $mod) }
function Typ([string]$s) { foreach ($c in $s.ToCharArray()) { Invoke-Key (K $c) } }
function Feed([string]$Json) { $script:Ws.Q.Enqueue($Json); Start-Receive; Update-Socket }
function Ev($Seq, $Event, $Data) { ConvertTo-Json -InputObject @{ event = $Event; seq = $Seq; data = $Data } -Depth 8 -Compress }
function Plain([int]$Width = 100, [int]$Height = 28) { ((Build-Frame $Width $Height).Rows -join "`n") -replace "`e\[[0-9;?]*[A-Za-z]", '' }

try {
    "== 1. Drafts stay with their recipients"
    New-World; Reset-App
    $script:W.Posts.c1.Add((New-Post 'p1' 'u2' 'first root' 1)); $script:W.Posts.c1.Add((New-Post 'p2' 'u2' 'second root' 2))
    Load-Sidebar
    Switch-To (Entry 'd1')
    Typ 'draft for bob'
    1..3 | ForEach-Object { Press ([ConsoleKey]::LeftArrow) }
    $cursor = $script:Pos
    Press ([ConsoleKey]::N) 2
    Ck 'switched away from the DM' ($script:Cur.Id -ne 'd1')
    Ck 'input is empty in the other channel' ($script:Text -eq '')
    Press ([ConsoleKey]::Enter)
    Ck 'Enter in the other channel posts nothing' ((Calls '^POST /posts$').Count -eq 0)
    Press ([ConsoleKey]::P) 2
    Ck 'back in the DM' ($script:Cur.Id -eq 'd1')
    Ck 'draft text restored' ($script:Text -eq 'draft for bob')
    Ck 'cursor restored' ($script:Pos -eq $cursor -and $cursor -eq 10)
    Typ 'x'
    Ck 'history index reset on switch' ($script:HistIx -eq -1)
    $script:Text = ''; $script:Pos = 0; $script:Drafts.Clear()
    Switch-To (Entry 'c1')
    $script:Text = 'channel note'; $script:Pos = 12
    OpenT 'p1'
    Ck 'thread 1 open with empty draft' ($script:ThreadRoot -eq 'p1' -and $script:Text -eq '')
    Typ 'T1'
    Close-Thread
    Ck 'channel draft restored after thread' ($script:Text -eq 'channel note' -and $script:Pos -eq 12)
    $script:Text = ''; $script:Pos = 0
    OpenT 'p2'
    Typ 'T2'
    Close-Thread
    OpenT 'p1'
    Ck 'thread 1 draft kept while thread 2 was used' ($script:Text -eq 'T1')
    Press ([ConsoleKey]::Enter)
    $s = @($script:W.Sent)
    Ck 'thread 1 reply posts with root p1' ($s.Count -eq 1 -and $s[0].root_id -eq 'p1' -and $s[0].message -eq 'T1')
    Close-Thread
    OpenT 'p2'
    Ck 'thread 2 draft kept' ($script:Text -eq 'T2' -and $script:ThreadRoot -eq 'p2')
    Invoke-Event ([pscustomobject]@{ event = 'post_deleted'; data = [pscustomobject]@{ post = (@{ id = 'p2'; channel_id = 'c1' } | ConvertTo-Json -Compress) } })
    Ck 'deleting the active thread root closes it' ($script:ThreadRoot -eq '')
    Ck 'reply text no longer in the input' ($script:Text -eq '')
    Press ([ConsoleKey]::Enter)
    Ck 'Enter cannot publish the orphaned reply' (@($script:W.Sent).Count -eq 1)
    Ck 'orphaned reply is recoverable from history' ($script:Hist -contains 'T2')
    Ck 'deleted thread draft removed' (-not $script:Drafts.ContainsKey('t:p2'))
    $script:Text = ''; $script:Pos = 0
    $script:SelId = 'p1'; Start-Reply
    Ck 'reply target armed' ($script:ReplyTo -eq 'p1')
    $script:Text = 'answer'; $script:Pos = 6
    Switch-To (Entry 'c2')
    Ck 'reply target does not follow to other channel' ($script:ReplyTo -eq '' -and $script:Text -eq '')
    Switch-To (Entry 'c1')
    Ck 'reply draft and target restored together' ($script:ReplyTo -eq 'p1' -and $script:Text -eq 'answer')
    Invoke-Event ([pscustomobject]@{ event = 'post_deleted'; data = [pscustomobject]@{ post = (@{ id = 'p1'; channel_id = 'c1' } | ConvertTo-Json -Compress) } })
    Ck 'deleted reply target clears the reply' ($script:ReplyTo -eq '' -and $script:Text -eq '' -and $script:Hist -contains 'answer')
    $script:W.Posts.c1.Add((New-Post 'p3' 'u1' 'mine' 3))
    Load-Posts 'c1' 50
    $script:Text = 'half typed'; $script:Pos = 10
    $script:SelId = 'p3'; $script:Mode = 'select'; Start-Edit
    Ck 'edit refuses to overwrite a draft' ($script:EditId -eq '' -and $script:Text -eq 'half typed')
    $script:Text = ''; $script:Pos = 0; $script:Mode = 'select'; Start-Edit
    Ck 'edit loads the post' ($script:EditId -eq 'p3' -and $script:Text -eq 'mine')
    Switch-To (Entry 'c2')
    Ck 'edit does not leak into another channel' ($script:EditId -eq '' -and $script:Text -eq '')
    Switch-To (Entry 'c1')
    Ck 'edit restored with its channel' ($script:EditId -eq 'p3' -and $script:Text -eq 'mine')

    "== 2. Unread counts survive failed history"
    New-World; Reset-App
    $script:W.Posts.c1.Add((New-Post 'a1' 'u2' 'one' 1))
    1..3 | ForEach-Object { $script:W.Posts.c2.Add((New-Post "b$_" 'u2' "msg $_" $_ 'c2')) }
    Set-Unread 'c2' 3 0 1
    Load-Sidebar
    $ts = Entry 'c1'; $ot = Entry 'c2'
    Ck 'sidebar shows unread and mention' ($ot.Unread -eq 3 -and $ot.Mentions -eq 1)
    Switch-To $ts
    $script:Log.Clear()
    $script:W.Fail['^GET /channels/c2/posts'] = 503
    Switch-To $ot
    Ck 'failed switch reports failure' (-not $script:SwitchOk)
    Ck 'still on the previous channel' ($script:Cur.Id -eq 'c1')
    Ck 'unread count kept' ($ot.Unread -eq 3)
    Ck 'mention count kept' ($ot.Mentions -eq 1)
    Ck 'no view request sent' ((Calls 'channels/members/me/view').Count -eq 0)
    Ck 'channel not marked loaded' (-not (Get-Buf 'c2').Loaded)
    $script:W.Fail.Clear()
    Switch-To $ot
    Ck 'retry succeeds' ($script:SwitchOk -and $script:Cur.Id -eq 'c2')
    Ck 'retry acknowledges' ((Calls 'channels/members/me/view').Count -eq 1 -and $ot.Unread -eq 0 -and $ot.Mentions -eq 0)
    $ot.Unread = 2; $ot.Mentions = 1; $ot.LastViewed = 111
    $script:W.Fail['channels/members/me/view'] = 500
    $before = $ot.LastViewed
    Switch-To $ts; Switch-To $ot
    Ck 'failed view request keeps the confirmed view time' ($ot.LastViewed -eq $before)
    Ck 'failed view request keeps counts' ($ot.Unread -eq 2 -and $ot.Mentions -eq 1)
    $script:W.Fail.Clear()
    $ReadOnly = [switch]$true
    $script:Log.Clear()
    $ot.Unread = 2
    Switch-To $ts; Switch-To $ot
    Ck 'read-only sends no view request' ((Calls 'channels/members/me/view').Count -eq 0)
    $ReadOnly = [switch]$false
    $script:Log.Clear()
    $ot.Unread = 2
    Switch-To $ts; Switch-To $ot
    Ck 'normal mode sends a view request' ((Calls 'channels/members/me/view').Count -ge 1)
    Reset-App; New-World
    Load-Sidebar
    $script:W.Fail['^GET /channels/c1/posts'] = 503
    Switch-To (Entry 'c1')
    Ck 'first launch failure leaves no half-open channel' (-not $script:SwitchOk -and $null -eq $script:Cur)
    Ck 'first launch failure sends no view request' ((Calls 'members/me/view').Count -eq 0)
    $f = Plain
    Ck 'frame renders with no current channel' ($f -match 'No conversation is open')

    "== 3. WebSocket event failures recover"
    New-World; Reset-App
    $script:W.Posts.c1.Add((New-Post 'a1' 'u2' 'one' 1))
    Load-Sidebar; Switch-To (Entry 'c1')
    $script:Ws = [FakeWs]::new(); $script:NextSeq = 4; $script:ConnId = 'conn'
    $script:W.Fail['^POST /users/ids'] = 429
    $post4 = @{ id = 'n4'; user_id = 'u9'; channel_id = 'c1'; message = 'from unknown'; create_at = 1700000100000; edit_at = 0; root_id = ''; type = '' } | ConvertTo-Json -Compress
    Feed (Ev 4 'posted' @{ post = $post4; channel_type = 'O'; mentions = '[]' })
    $b = Get-Buf 'c1'
    Ck 'post from unknown author appears once' (@($b.Posts | Where-Object { $_.id -eq 'n4' }).Count -eq 1)
    Ck 'fallback name shown' ((Plain) -match '\? *: *from unknown' -or (Plain) -match '\?: from unknown')
    Ck 'sequence advanced' ($script:NextSeq -eq 5)
    $post5 = @{ id = 'n5'; user_id = 'u2'; channel_id = 'c1'; message = 'next one'; create_at = 1700000200000; edit_at = 0; root_id = ''; type = '' } | ConvertTo-Json -Compress
    Feed (Ev 5 'posted' @{ post = $post5; channel_type = 'O'; mentions = '[]' })
    Ck 'sequence 5 also appears' (@($b.Posts | Where-Object { $_.id -eq 'n5' }).Count -eq 1 -and $script:NextSeq -eq 6)
    Ck 'no resync needed for a name failure' (-not $script:ReloadSidebar -and -not $script:ReloadCurrent)
    Ck 'name lookup is pending' ($script:PendingNames.ContainsKey('u9'))
    $script:W.Fail.Clear()
    $script:NameAt = [DateTime]::MinValue
    Invoke-Pending
    Ck 'name resolved later' ($script:Names['u9'] -eq 'zed' -and $script:PendingNames.Count -eq 0)
    Ck 'real name displayed, post not duplicated' ((Plain) -match 'zed: from unknown' -and @($b.Posts | Where-Object { $_.id -eq 'n4' }).Count -eq 1)
    $script:W.Fail['^POST /users/ids'] = 429
    $script:PendingNames.Clear()
    $script:Names.Remove('u9')
    Resolve-Names @('u9')
    $calls0 = (Calls '^POST /users/ids').Count
    foreach ($i in 1..20) { $script:NameAt = [DateTime]::MinValue; Invoke-Pending }
    Ck 'name retries are bounded' ($script:PendingNames.Count -eq 0 -and ((Calls '^POST /users/ids').Count - $calls0) -le 7)
    $script:W.Fail.Clear()
    $before = (Get-Buf 'c1').Posts.Count
    Feed (Ev 6 'posted' @{ post = 'this is not json'; channel_type = 'O'; mentions = '[]' })
    Ck 'handler failure schedules a resync' ($script:ReloadSidebar -and $script:ReloadCurrent -and $script:NextSeq -eq 7)
    $script:W.Fail['^GET /users/me/teams/t1/channels$'] = 503
    $script:PendingAt = [DateTime]::MinValue
    Invoke-Pending
    Ck 'failed first refresh stays pending' ($script:ReloadSidebar -and $script:PendingTries -eq 1 -and $script:PendingAt -gt [DateTime]::UtcNow)
    $n0 = $script:Log.Count
    Invoke-Pending
    Ck 'backoff prevents an immediate retry' ($script:Log.Count -eq $n0)
    $script:W.Fail.Clear()
    $script:PendingAt = [DateTime]::MinValue
    Invoke-Pending
    Ck 'recovers once connectivity returns' (-not $script:ReloadSidebar -and -not $script:ReloadCurrent -and $script:PendingTries -eq 0)
    Ck 'recovery left no duplicates' ((Get-Buf 'c1').Posts.Count -eq @((Get-Buf 'c1').Posts | Select-Object -ExpandProperty id -Unique).Count)
    $script:ReloadSidebar = $true; $script:ReloadCurrent = $true
    $script:W.Fail['^GET /users/me/teams/t1/channels$'] = 503
    $n = 0
    foreach ($i in 1..12) { $script:PendingAt = [DateTime]::MinValue; $n0 = (Calls 'teams/t1/channels$').Count; Invoke-Pending; $n += (Calls 'teams/t1/channels$').Count - $n0 }
    Ck 'permanent failure stops after a bounded number of tries' (-not $script:ReloadSidebar -and $n -le 6)
    $n0 = $script:Log.Count; Invoke-Pending
    Ck 'no endless retry loop' ($script:Log.Count -eq $n0)
    $script:W.Fail.Clear()
    $script:Ws = [FakeWs]::new(); $script:NextSeq = 1
    Load-Sidebar
    $en2 = Entry 'c2'; $en2.Unread = 0
    $dup = @{ id = 'dupx'; user_id = 'u2'; channel_id = 'c2'; message = 'elsewhere'; create_at = 1700000300000; edit_at = 0; root_id = ''; type = '' } | ConvertTo-Json -Compress
    $evx = [pscustomobject]@{ event = 'posted'; data = [pscustomobject]@{ post = $dup; channel_type = 'O'; mentions = '[]' } }
    Invoke-Event $evx; Invoke-Event $evx
    Ck 'replayed event counts one unread' ($en2.Unread -eq 1)

    "== 4. Stale conversations refresh when live updates are unavailable"
    foreach ($variant in 'NoLive', 'Disconnected') {
        New-World; Reset-App
        $Count = 3
        if ($variant -eq 'NoLive') { $NoLive = [switch]$true } else { $NoLive = [switch]$false }
        foreach ($i in 1..5) { $script:W.Posts.c1.Add((New-Post "a$i" 'u2' "orig $i" $i)) }
        $script:W.Posts.c2.Add((New-Post 'b1' 'u2' 'other' 1 '' 'c2'))
        Load-Sidebar
        Switch-To (Entry 'c1')
        Ck "[$variant] first page holds the newest posts" ((Get-Buf 'c1').Posts.Count -eq 3 -and (Get-Buf 'c1').Posts[0].id -eq 'a3')
        Switch-To (Entry 'c2')
        $script:W.Posts.c1.Add((New-Post 'a6' 'u2' 'brand new' 6))
        ($script:W.Posts.c1 | Where-Object { $_.id -eq 'a4' }).message = 'edited text'
        ($script:W.Posts.c1 | Where-Object { $_.id -eq 'a4' }).edit_at = 1700000999000
        $null = $script:W.Posts.c1.RemoveAll({ param($p) $p.id -eq 'a5' })
        Switch-To (Entry 'c1')
        $ids = @((Get-Buf 'c1').Posts | ForEach-Object { $_.id })
        Ck "[$variant] added, edited and deleted posts reconciled" (($ids -join ',') -eq 'a3,a4,a6' -and ((Get-Buf 'c1').Posts | Where-Object { $_.id -eq 'a4' }).message -eq 'edited text')
        Ck "[$variant] ordering preserved and no duplicates" (($ids | Select-Object -Unique).Count -eq $ids.Count)
        Ck "[$variant] screen shows the new content" ((Plain) -match 'edited text' -and (Plain) -notmatch 'orig 5')
        $script:Scroll = 0
        Scroll-Pane 1
        $ids = @((Get-Buf 'c1').Posts | ForEach-Object { $_.id })
        Ck "[$variant] older history is still reachable" ($ids -contains 'a2' -and $ids -contains 'a1')
        Switch-To (Entry 'c2'); Switch-To (Entry 'c1')
        $ids = @((Get-Buf 'c1').Posts | ForEach-Object { $_.id })
        Ck "[$variant] posts outside the latest page are not treated as deleted" (($ids -join ',') -eq 'a1,a2,a3,a4,a6')
    }
    New-World; Reset-App
    $Count = 50; $NoLive = [switch]$false
    $script:W.Posts.c1.Add((New-Post 'a1' 'u2' 'one' 1)); $script:W.Posts.c2.Add((New-Post 'b1' 'u2' 'two' 1 '' 'c2'))
    Load-Sidebar
    $script:Ws = [FakeWs]::new()
    Switch-To (Entry 'c1'); Switch-To (Entry 'c2')
    $script:Log.Clear()
    Switch-To (Entry 'c1')
    Ck 'live connection does not refetch on revisit' ((Calls '^GET /channels/c1/posts').Count -eq 0)
    $script:Ws = $null
    Switch-To (Entry 'c2'); $script:Log.Clear()
    $script:W.Fail['^GET /channels/c1/posts'] = 503
    Switch-To (Entry 'c1')
    Ck 'failed refresh of a loaded channel still shows cached content' ($script:Cur.Id -eq 'c1' -and (Plain) -match 'one')

    "== 5. Saved passwords are retried only after a confirmed 401"
    foreach ($case in @(@('401', 1), @('403', 0), @('429', 0), @('503', 0), @('System.TimeoutException', 0), @('System.Security.Authentication.AuthenticationException', 0))) {
        New-World; Reset-App
        $null = New-Item -ItemType Directory -Force (Split-Path $store)
        [pscustomobject]@{ Server = 'https://x.test'; Login = 'synthetic-user'; Token = (ConvertTo-SecureString 'old-token' -AsPlainText -Force); Password = (ConvertTo-SecureString 'synthetic' -AsPlainText -Force) } | Export-Clixml $store
        $hashBefore = (Get-FileHash $store).Hash
        $script:W.Fail['^GET /users/me$'] = $(if ($case[0] -match '^\d+$') { [int]$case[0] } else { $case[0] })
        $threw = $false
        try { Connect-Server } catch { $threw = $true }
        $logins = (Calls '^POST /users/login$').Count
        if ($case[0] -eq '401') {
            Ck "401 triggers exactly one saved-password attempt" ($logins -eq 1 -and -not $threw -and $script:Prompts.Count -eq 0)
            Ck '401 re-saves the new session' ($script:Token -eq 'fresh-token' -and (Test-Path $store))
        } else {
            Ck "$($case[0]) triggers no password attempt and no prompt" ($logins -eq 0 -and $script:Prompts.Count -eq 0 -and $threw)
            Ck "$($case[0]) keeps the saved session untouched" ((Get-FileHash $store).Hash -eq $hashBefore)
            Ck "$($case[0]) does not log the saved session out" ($null -eq $script:Token -and (Calls '/users/logout').Count -eq 0)
        }
    }

    "== 6. Logout"
    function Save-Fake([string]$Path, [string]$Srv, [string]$Login, [string]$Tok) {
        $null = New-Item -ItemType Directory -Force (Split-Path $Path)
        [pscustomobject]@{ Server = $Srv; Login = $Login; Token = (ConvertTo-SecureString $Tok -AsPlainText -Force); Password = (ConvertTo-SecureString 'synthetic' -AsPlainText -Force) } | Export-Clixml $Path
    }
    function Clear-Stores { Remove-Item (Join-Path $tmp 'current') -Recurse -Force -ErrorAction SilentlyContinue }
    Clear-Stores; New-World; Reset-App
    Save-Fake $store 'https://x.test' 'current-user' 'current-token'
    Connect-Server
    Ck 'a saved session is used and left untouched' ((Import-Clixml $store).Login -eq 'current-user' -and (Calls '^POST /users/login$').Count -eq 0)
    $script:Log.Clear()
    $ok = Disconnect-Saved
    $lo = @(Calls '^POST /users/logout$')
    Ck 'logout revokes the session on its own server only' ($ok -and $lo.Count -eq 1 -and $lo[0].Uri -eq 'https://x.test/api/v4/users/logout' -and $lo[0].Auth -eq 'Bearer current-token')
    Ck 'logout removes the local file' (-not (Test-Path $store))
    $script:Log.Clear()
    $ok = Disconnect-Saved
    Ck 'no saved session: nothing to do, success' ($ok -and $script:Log.Count -eq 0)
    Clear-Stores; New-World; Reset-App
    Save-Fake $store 'https://x.test' 'current-user' 'current-token'
    $script:W.Fail['^POST /users/logout$'] = 'System.TimeoutException'
    $out = Disconnect-Saved 6>&1
    $result = @($out | Where-Object { $_ -is [bool] })[-1]
    $said = (@($out | Where-Object { $_ -isnot [bool] }) | Out-String)
    Ck 'offline logout is reported as unconfirmed' ($result -eq $false)
    Ck 'offline logout warns the user' ($said -match 'not confirmed')
    Ck 'local credentials are still removed' (-not (Test-Path $store))
    Ck 'the exit code is nonzero when revocation fails' ($mainText -match 'exit \$\(if \(\$done\) \{ 0 \} else \{ 1 \}\)')
    Clear-Stores; New-World; Reset-App
    Save-Fake $store 'https://x.test' 'current-user' 'current-token'
    $script:W.Fail['^POST /users/logout$'] = 401
    $ok = Disconnect-Saved
    Ck 'an already-expired session counts as ended' ($ok -and -not (Test-Path $store))
    Clear-Stores; New-World; Reset-App
    Save-Fake $store 'https://x.test' 'current-user' 'current-token'
    $Server = 'https://other.test'
    $script:Log.Clear()
    try { Connect-Server } catch {}
    Ck 'a saved token is never sent to a different server' (@($script:Log | Where-Object { $_.Auth -match 'current-token' }).Count -eq 0 -and $script:Prompts.Count -ge 1)
    $Server = 'https://x.test'
    Clear-Stores
    "== 7. Access removal"
    function New-Removal {
        New-World; Reset-App
        $script:W.Posts.c1.Add((New-Post 'a1' 'u2' 'town post' 1))
        $script:W.Posts.c2.Add((New-Post 'r1' 'u2' 'secret root' 1 '' 'c2'))
        $script:W.Posts.c2.Add((New-Post 'r2' 'u2' 'secret reply' 2 'r1' 'c2'))
        Load-Sidebar
        Switch-To (Entry 'c2')
        OpenT 'r1'
        Typ 'queued text'
    }
    New-Removal
    $null = $script:W.Channels.RemoveAll({ param($c) $c.id -eq 'c2' })
    Invoke-Event ([pscustomobject]@{ event = 'user_removed'; data = [pscustomobject]@{ user_id = 'u1'; channel_id = 'c2' } })
    Ck 'removing the current user schedules a refresh' ($script:ReloadSidebar)
    Invoke-Pending
    Ck 'falls back to Town Square' ($script:Cur.Id -eq 'c1')
    Ck 'thread closed and old buffers evicted' ($script:ThreadRoot -eq '' -and -not $script:Buf.ContainsKey('c2') -and -not $script:Buf.ContainsKey('t:r1'))
    Ck 'old content is gone from the screen' ((Plain) -notmatch 'secret')
    Ck 'queued input cannot post anywhere' ($script:Text -eq '' -and $script:Hist -contains 'queued text')
    Press ([ConsoleKey]::Enter)
    Ck 'Enter posts nothing to the old channel or the fallback' (@($script:W.Sent).Count -eq 0)
    Ck 'drafts for the removed channel are gone' (-not $script:Drafts.ContainsKey('c:c2') -and -not $script:Drafts.ContainsKey('t:r1'))
    New-Removal
    $null = $script:W.Channels.RemoveAll({ param($c) $c.id -eq 'c2' })
    Invoke-Event ([pscustomobject]@{ event = 'channel_deleted'; data = [pscustomobject]@{ channel_id = 'c2' } })
    Invoke-Pending
    Ck 'deleting the active channel with a thread open recovers' ($script:Cur.Id -eq 'c1' -and $script:ThreadRoot -eq '' -and (Plain) -notmatch 'secret')
    New-Removal
    Invoke-Event ([pscustomobject]@{ event = 'user_removed'; data = [pscustomobject]@{ user_id = 'u2'; channel_id = 'c2' } })
    Ck 'removal of a different user changes nothing' (-not $script:ReloadSidebar -and $script:Cur.Id -eq 'c2' -and $script:ThreadRoot -eq 'r1' -and $script:Text -eq 'queued text')
    $script:ReloadSidebar = $true
    Invoke-Pending
    Ck 'a refresh that still lists the channel keeps it open' ($script:Cur.Id -eq 'c2' -and $script:ThreadRoot -eq 'r1')
    New-Removal
    $null = $script:W.Channels.RemoveAll({ param($c) $true })
    $script:ReloadSidebar = $true
    Invoke-Pending
    Ck 'no channels left: nothing is open' ($null -eq $script:Cur -and $script:ThreadRoot -eq '' -and @($script:Entries | Where-Object { $_.Id }).Count -eq 0)
    Typ 'hello'
    Press ([ConsoleKey]::Enter)
    Ck 'nothing can be posted with no conversation' (@($script:W.Sent).Count -eq 0)
    Ck 'frame renders safely with no conversation' ((Plain) -match 'No conversation is open')
    Press ([ConsoleKey]::Tab); Press ([ConsoleKey]::PageUp)
    Ck 'selection keys are ignored with no conversation' ($script:Mode -eq 'main')
    New-Removal
    $null = $script:W.Channels.RemoveAll({ param($c) $c.id -eq 'c2' })
    $script:W.Fail['^GET /users/me/teams/t1/channels$'] = 503
    $script:ReloadSidebar = $true
    Invoke-Pending
    Ck 'a failed refresh alone does not evict the channel' ($script:Cur.Id -eq 'c2' -and $script:ThreadRoot -eq 'r1' -and $script:Text -eq 'queued text' -and $script:ReloadSidebar)
    $script:W.Fail.Clear()
    $script:PendingAt = [DateTime]::MinValue
    Invoke-Pending
    Ck 'removal is applied once the refresh succeeds' ($script:Cur.Id -eq 'c1')
    "== 8. Nothing leaks onto the screen"
    New-World; Reset-App
    $script:W.Posts.c1.Add((New-Post 'a1' 'u2' 'one' 1))
    Load-Sidebar; Switch-To (Entry 'c1')
    $script:KeyAt = [DateTime]::UtcNow; $script:ViewedAt = [DateTime]::MinValue
    $live = @{ id = 'l1'; user_id = 'u2'; channel_id = 'c1'; message = 'live'; create_at = 1700000500000; edit_at = 0; root_id = ''; type = '' } | ConvertTo-Json -Compress
    $out = @(Invoke-Event ([pscustomobject]@{ event = 'posted'; data = [pscustomobject]@{ post = $live; channel_type = 'O'; mentions = '[]' } }))
    Ck 'a live post in the open channel prints nothing' ($out.Count -eq 0)
    Ck 'and still marks the channel viewed' ((Calls 'members/me/view').Count -ge 2)
}
finally {
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

""
"passed: $script:TestPass   failed: $script:TestFail"
exit $(if ($script:TestFail) { 1 } else { 0 })
