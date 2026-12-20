<#
.SYNOPSIS
  Run the app for several branches at once, each in its own git worktree.

.DESCRIPTION
  Up   -Branch <name> [-Seed]  Create a worktree, a throwaway Postgres container
                               (data in tmpfs, so it is in memory), the Go API and
                               the Vite client for that branch.
  Down -Branch <name>          Stop the branch's processes, remove its container
                               and worktree, and free its slot.
  List                         Show the slots in use and whether they answer.
  Dashboard [-Detach] [-Stop]  Serve a live page at http://localhost:7070/ that checks every
                               slot each few seconds. -Detach runs it hidden in the
                               background; -Stop ends it. Nothing is written to disk.

  Slot N uses client port 3000+N, API port 8080+N and Postgres port 5432+N.
  Slot 0 is the main checkout (3000 / 8080 / 5432) and is never touched.
  State lives in C:\code\do-your-dailies-worktrees (registry.json and logs\).

.EXAMPLE
  .\Worktree-Dev.ps1 Up -Branch feature-x -Seed
  .\Worktree-Dev.ps1 List
  .\Worktree-Dev.ps1 Down -Branch feature-x
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [ValidateSet('Up', 'Down', 'List', 'Dashboard')]
    [string]$Command,

    [string]$Branch,

    [switch]$Seed,

    # Dashboard only: serve the live page in a hidden background process, or stop that process.
    [switch]$Detach,
    [switch]$Stop,

    # Dashboard only: the port the page is served on.
    [int]$Port = 7070,

    [ValidateRange(1, 9)]
    [int]$MaxSlots = 4
)

$ErrorActionPreference = 'Stop'

# Development credentials only, matching docker-compose.yml.
$PgImage    = 'postgres:16'
$PgPassword = 'postgres'

$RepoRoot     = $PSScriptRoot
$WorktreeRoot = 'C:\code\do-your-dailies-worktrees'
$RegistryPath = Join-Path $WorktreeRoot 'registry.json'
$LogRoot      = Join-Path $WorktreeRoot 'logs'
$SeedPath     = Join-Path $RepoRoot 'dev-seed.json'

function Test-IsSlot($Item) {
    return ($null -ne $Item) -and ($Item.PSObject.Properties.Name -contains 'slot')
}

function Get-Registry {
    if (-not (Test-Path -LiteralPath $RegistryPath)) { return @() }
    $raw = Get-Content -LiteralPath $RegistryPath -Raw
    if ([string]::IsNullOrWhiteSpace($raw)) { return @() }
    # -InputObject, not the pipeline: in 5.1 a piped JSON array comes back as one object.
    # Keep only real slot records; anything else is stray serialization junk.
    $parsed = ConvertFrom-Json -InputObject $raw
    return @(@($parsed) | Where-Object { Test-IsSlot $_ })
}

function Save-Registry([object[]]$Slots) {
    New-Item -ItemType Directory -Force -Path $WorktreeRoot | Out-Null
    $items = @($Slots | Where-Object { Test-IsSlot $_ })
    # Write an empty list explicitly: ConvertTo-Json on an empty array in 5.1 produces junk.
    if ($items.Count -eq 0) {
        $json = '[]'
    } else {
        $json = ConvertTo-Json -InputObject $items -Depth 6
    }
    Set-Content -LiteralPath $RegistryPath -Value $json -Encoding utf8
}

function Test-HttpOnce([string]$Url) {
    try {
        $response = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 2
        return ($response.StatusCode -eq 200)
    } catch {
        return $false
    }
}

function Test-PortFree([int]$Port) {
    $listening = Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction SilentlyContinue
    return -not $listening
}

function Remove-Container([string]$Name) {
    $names = @(& docker ps -a --format '{{.Names}}')
    if ($names -contains $Name) { & docker rm -f $Name | Out-Null }
}

function Wait-ForPostgres([string]$Container, [int]$TimeoutSec = 90) {
    # The official image logs "ready to accept connections" twice: once for the
    # temporary init server and once for the real one. Wait for the second.
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        $logs = (cmd /c "docker logs $Container 2>&1") -join "`n"
        if (([regex]::Matches($logs, 'ready to accept connections')).Count -ge 2) { return $true }
        Start-Sleep -Seconds 1
    }
    return $false
}

function Wait-ForHttp([string]$Url, [int]$TimeoutSec = 120) {
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        try {
            $response = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 3
            if ($response.StatusCode -eq 200) { return $true }
        } catch {
            # Not up yet; retry.
        }
        Start-Sleep -Seconds 2
    }
    return $false
}

function Test-TreeOwnsPort([int]$RootId, [int[]]$Ports) {
    # True if the process, or one of its descendants, is listening on one of the ports.
    $owners = @(Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue |
        Where-Object { $Ports -contains $_.LocalPort } |
        Select-Object -ExpandProperty OwningProcess -Unique)
    if ($owners.Count -eq 0) { return $false }
    $parentOf = @{}
    foreach ($p in (Get-CimInstance Win32_Process)) { $parentOf[[int]$p.ProcessId] = [int]$p.ParentProcessId }
    foreach ($owner in $owners) {
        $current = [int]$owner
        for ($depth = 0; $current -and $depth -lt 20; $depth++) {
            if ($current -eq $RootId) { return $true }
            $current = $parentOf[$current]
        }
    }
    return $false
}

function Stop-SlotProcesses($Slot) {
    # Windows reuses process ids, so a recorded id may now belong to another slot's process.
    # Only stop an id that still looks like this slot's: it (or a child) listens on the slot's
    # ports, or its command line names the slot's worktree or client port.
    $ports = @([int]$Slot.clientPort, [int]$Slot.apiPort)
    foreach ($processId in @($Slot.pids)) {
        $proc = Get-CimInstance Win32_Process -Filter "ProcessId=$processId" -ErrorAction SilentlyContinue
        if (-not $proc) { continue }
        $cmd = [string]$proc.CommandLine
        $named = $cmd.IndexOf($Slot.worktree, [StringComparison]::OrdinalIgnoreCase) -ge 0 -or
                 $cmd -match "--port $($Slot.clientPort)\b"
        if ($named -or (Test-TreeOwnsPort $processId $ports)) {
            # taskkill /T also stops child processes (go run -> the built binary, cmd -> npx -> vite).
            & taskkill /T /F /PID $processId | Out-Null
        } else {
            Write-Host "Skipping process ${processId}: it is not this slot's any more (the id was reused)."
        }
    }
}

function Invoke-ApiPost([string]$Url, $Body) {
    $headers = @{ 'Idempotency-Key' = [guid]::NewGuid().ToString() }
    # Send UTF-8 bytes explicitly: Windows PowerShell 5.1 otherwise mangles emoji.
    $json = ConvertTo-Json -InputObject $Body -Depth 6
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    return Invoke-RestMethod -Method Post -Uri $Url -Headers $headers `
        -ContentType 'application/json; charset=utf-8' -Body $bytes
}

function Invoke-Seed([int]$ApiPort) {
    if (-not (Test-Path -LiteralPath $SeedPath)) { throw "Seed file not found: $SeedPath" }
    $seed = ConvertFrom-Json -InputObject (Get-Content -LiteralPath $SeedPath -Raw -Encoding utf8)
    $base = "http://localhost:$ApiPort/api"

    $completorIds = @{}
    foreach ($name in @($seed.completors)) {
        $completor = Invoke-ApiPost "$base/chore-completors" @{ name = $name }
        $completorIds[$name] = $completor.id
    }

    $bulk = New-Object System.Collections.ArrayList
    foreach ($chore in @($seed.chores)) {
        $item = [ordered]@{
            name          = $chore.name
            cadenceInDays = [int]$chore.cadenceInDays
            displayUnit   = $chore.displayUnit
            emoji         = $chore.emoji
        }
        if ($null -ne $chore.daysSinceDone) {
            # Backdates a completion so the chore is not "just done now".
            $item['lastCompletedAt'] = (Get-Date).ToUniversalTime().AddDays(-[double]$chore.daysSinceDone).ToString('yyyy-MM-ddTHH:mm:ssZ')
        }
        [void]$bulk.Add($item)
    }
    # No @(...) here: in 5.1 Invoke-RestMethod returns a JSON array as one nested item,
    # and wrapping it in @() nests it again, so the name lookup below would miss.
    $created = Invoke-ApiPost "$base/chores/bulk" @{ chores = $bulk }
    $choreIds = @{}
    for ($i = 0; $i -lt $created.Count; $i++) {
        $choreIds[$created[$i].name] = $created[$i].id
    }

    $completions = @($seed.completions)
    foreach ($completion in $completions) {
        $ids = @($completion.by | ForEach-Object { $completorIds[$_] })
        $body = @{ choreId = $choreIds[$completion.chore]; choreCompletorIds = $ids }
        Invoke-ApiPost "$base/chore-completions" $body | Out-Null
    }

    Write-Host "Seeded $($completorIds.Count) completors, $($created.Count) chores, $($completions.Count) completions."
}

function Invoke-Up {
    if ([string]::IsNullOrWhiteSpace($Branch)) { throw 'Up needs -Branch <name>.' }

    $slots = @(Get-Registry)
    if ($slots | Where-Object { $_.branch -eq $Branch }) {
        throw "Branch '$Branch' is already running. Run Down -Branch '$Branch' first."
    }
    if ($slots.Count -ge $MaxSlots) {
        $names = ($slots | ForEach-Object { $_.branch }) -join ', '
        throw "All $MaxSlots slots are in use ($names). Run Down on one of them first."
    }

    $porcelain = @(& git -C $RepoRoot worktree list --porcelain)
    if ($porcelain -contains "branch refs/heads/$Branch") {
        throw "Branch '$Branch' is already checked out in another worktree (the main checkout counts). Use a different branch."
    }

    # Find the first slot whose three ports are free.
    $usedNumbers = @($slots | ForEach-Object { [int]$_.slot })
    $slotNumber = $null
    for ($n = 1; $n -le $MaxSlots; $n++) {
        if ($usedNumbers -contains $n) { continue }
        $ports = @((3000 + $n), (8080 + $n), (5432 + $n))
        $busy = @($ports | Where-Object { -not (Test-PortFree $_) })
        if ($busy.Count -eq 0) { $slotNumber = $n; break }
        Write-Warning "Slot $n skipped: port(s) $($busy -join ', ') already in use."
    }
    if ($null -eq $slotNumber) { throw 'No slot has all of its ports free.' }

    $clientPort = 3000 + $slotNumber
    $apiPort    = 8080 + $slotNumber
    $pgPort     = 5432 + $slotNumber
    $wt         = Join-Path $WorktreeRoot ($Branch -replace '[\\/]', '-')
    $container  = "dyd-pg-$slotNumber"
    $logDir     = Join-Path $LogRoot "slot-$slotNumber"

    if (Test-Path -LiteralPath $wt) { throw "Worktree folder already exists: $wt" }
    New-Item -ItemType Directory -Force -Path $logDir | Out-Null

    # Record the slot before starting anything, so a failed Up can still be cleaned with Down.
    $entry = [pscustomobject]@{
        slot       = $slotNumber
        branch     = $Branch
        worktree   = $wt
        container  = $container
        clientPort = $clientPort
        apiPort    = $apiPort
        pgPort     = $pgPort
        pids       = @()
        status     = 'starting'
        createdAt  = (Get-Date).ToString('o')
    }
    $slots = @($slots) + $entry
    Save-Registry $slots

    # 1. Branch: create it from main if it does not exist yet.
    & git -C $RepoRoot rev-parse --verify --quiet "refs/heads/$Branch" | Out-Null
    if ($LASTEXITCODE -ne 0) {
        & git -C $RepoRoot branch $Branch main
        if ($LASTEXITCODE -ne 0) { throw "Could not create branch '$Branch' from main." }
    }

    # 2. Worktree.
    & git -C $RepoRoot worktree add $wt $Branch
    if ($LASTEXITCODE -ne 0) { throw "git worktree add failed for '$Branch'." }

    # 3. In-memory Postgres: data directory on tmpfs, durability turned off.
    Remove-Container $container
    & docker run -d --name $container `
        -e POSTGRES_USER=postgres -e "POSTGRES_PASSWORD=$PgPassword" -e POSTGRES_DB=dailies `
        --tmpfs /var/lib/postgresql/data `
        -p "${pgPort}:5432" `
        $PgImage `
        -c fsync=off -c synchronous_commit=off -c full_page_writes=off | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'docker run failed. Is Docker Desktop running?' }
    if (-not (Wait-ForPostgres $container)) {
        throw "Postgres in $container did not become ready. See: docker logs $container"
    }

    # 4. Client dependencies (each worktree has its own node_modules).
    Write-Host "Installing client dependencies in $wt ..."
    & npm --prefix (Join-Path $wt 'client') ci
    if ($LASTEXITCODE -ne 0) { throw 'npm ci failed. Run Down, then check the output above.' }

    # 5. API. Config comes from env vars, so no .env file is needed in the worktree.
    $env:DATABASE_URL = "host=localhost port=$pgPort user=postgres password=$PgPassword dbname=dailies sslmode=disable"
    $env:PORT = "$apiPort"
    try {
        $api = Start-Process -FilePath 'go' -ArgumentList 'run', '.' `
            -WorkingDirectory (Join-Path $wt 'server') -WindowStyle Hidden -PassThru `
            -RedirectStandardOutput (Join-Path $logDir 'api.log') `
            -RedirectStandardError (Join-Path $logDir 'api.err.log')
    } finally {
        Remove-Item Env:DATABASE_URL, Env:PORT -ErrorAction SilentlyContinue
    }
    $entry.pids = @($entry.pids) + $api.Id
    Save-Registry $slots

    # 6. Client. Vite reads VITE_API_BASE_URL from the process env, so .env.local is not needed.
    $env:VITE_API_BASE_URL = "http://localhost:$apiPort"
    try {
        $client = Start-Process -FilePath 'cmd.exe' `
            -ArgumentList '/c', 'npx', 'vite', 'dev', '--port', "$clientPort", '--strictPort' `
            -WorkingDirectory (Join-Path $wt 'client') -WindowStyle Hidden -PassThru `
            -RedirectStandardOutput (Join-Path $logDir 'client.log') `
            -RedirectStandardError (Join-Path $logDir 'client.err.log')
    } finally {
        Remove-Item Env:VITE_API_BASE_URL -ErrorAction SilentlyContinue
    }
    $entry.pids = @($entry.pids) + $client.Id
    Save-Registry $slots

    # 7. Wait until both answer.
    if (-not (Wait-ForHttp "http://localhost:$apiPort/health")) {
        throw "API did not answer on port $apiPort. See $logDir\api.err.log and api.log. Run Down to clean up."
    }
    if (-not (Wait-ForHttp "http://localhost:$clientPort/")) {
        throw "Client did not answer on port $clientPort. See $logDir\client.err.log. Run Down to clean up."
    }
    $entry.status = 'running'
    Save-Registry $slots

    if ($Seed) { Invoke-Seed $apiPort }

    Write-Host ''
    Write-Host "Slot $slotNumber running '$Branch'"
    Write-Host "  App:      http://localhost:$clientPort/today"
    Write-Host "  API:      http://localhost:$apiPort/health"
    Write-Host "  Postgres: localhost:$pgPort (container $container, in memory)"
    Write-Host "  Worktree: $wt"
}

function Invoke-Down {
    if ([string]::IsNullOrWhiteSpace($Branch)) { throw 'Down needs -Branch <name>.' }

    $slots = @(Get-Registry)
    $entry = $slots | Where-Object { $_.branch -eq $Branch } | Select-Object -First 1
    if (-not $entry) { throw "No slot is recorded for branch '$Branch'. Run List to see what is running." }

    Stop-SlotProcesses $entry
    Remove-Container $entry.container

    if (Test-Path -LiteralPath $entry.worktree) {
        # Not forced: git refuses if the worktree has uncommitted changes, so nothing is lost silently.
        & git -C $RepoRoot worktree remove $entry.worktree
        if ($LASTEXITCODE -ne 0) {
            throw "Processes and container are stopped, but the worktree at $($entry.worktree) was not removed (uncommitted changes?). Commit or discard them, then run Down again."
        }
    }
    & git -C $RepoRoot worktree prune

    Save-Registry @($slots | Where-Object { $_.branch -ne $Branch })
    Write-Host "Slot $($entry.slot) for '$Branch' is down and free."
}

function Invoke-List {
    $slots = @(Get-Registry)
    if ($slots.Count -eq 0) {
        Write-Host 'No worktree slots in use.'
        return
    }

    # Checks what is answering right now, not the status recorded at Up time.
    $runningNames = @(& docker ps --format '{{.Names}}')
    $rows = foreach ($s in $slots) {
        $apiOk = Test-HttpOnce "http://localhost:$($s.apiPort)/health"
        $appOk = Test-HttpOnce "http://localhost:$($s.clientPort)/"
        $dbOk  = $runningNames -contains $s.container
        $state = 'DOWN'
        if ($apiOk -and $appOk -and $dbOk) { $state = 'up' }
        elseif ($apiOk -or $appOk -or $dbOk) { $state = 'PARTIAL' }
        [pscustomobject]@{
            Slot     = $s.slot
            Branch   = $s.branch
            State    = $state
            App      = "$(if ($appOk) { 'up' } else { 'DOWN' })  http://localhost:$($s.clientPort)/today"
            API      = "$(if ($apiOk) { 'up' } else { 'DOWN' })  :$($s.apiPort)"
            Postgres = "$(if ($dbOk) { 'up' } else { 'DOWN' })  :$($s.pgPort)"
            Worktree = $s.worktree
        }
    }
    $rows | Format-List | Out-String | Write-Host
}

$GitCache = @{}

function Get-SlotGit($Slot) {
    # git is the slow part, so it is cached for a few seconds; process checks are always live.
    $cached = $GitCache[$Slot.worktree]
    if ($cached -and ((Get-Date) - $cached.At).TotalSeconds -lt 10) { return $cached }

    $dirty = 0
    $lastCommit = ''
    $ahead = @()
    if (Test-Path -LiteralPath $Slot.worktree) {
        $dirty = @(& git -C $Slot.worktree status --porcelain).Count
        # Formats avoid spaces: 5.1 splits a native argument like '%cr - %s' into pieces.
        $lastCommit = (& git -C $Slot.worktree log -1 '--format=%cr%x20-%x20%s')
        # "What it is working on": the commits this branch has that main does not.
        $ahead = @(& git -C $Slot.worktree log '--format=%h%x20%s' "main..$($Slot.branch)" | Select-Object -First 10)
    }
    $entry = [pscustomobject]@{ At = Get-Date; Dirty = $dirty; LastCommit = $lastCommit; Ahead = $ahead }
    $GitCache[$Slot.worktree] = $entry
    return $entry
}

function Get-SlotStatus($Slot, [string[]]$RunningContainers) {
    # Checks what is answering right now, not the status recorded at Up time.
    $apiOk = Test-HttpOnce "http://localhost:$($Slot.apiPort)/health"
    $appOk = Test-HttpOnce "http://localhost:$($Slot.clientPort)/"
    $dbOk = $RunningContainers -contains $Slot.container

    $state = 'DOWN'
    if ($apiOk -and $appOk -and $dbOk) { $state = 'up' }
    elseif ($apiOk -or $appOk -or $dbOk) { $state = 'PARTIAL' }

    $git = Get-SlotGit $Slot
    return [pscustomobject]@{
        Slot       = $Slot
        State      = $state
        AppOk      = $appOk
        ApiOk      = $apiOk
        DbOk       = $dbOk
        Dirty      = $git.Dirty
        LastCommit = $git.LastCommit
        Ahead      = $git.Ahead
    }
}

function Get-DashboardState {
    $running = @(& docker ps --format '{{.Names}}')
    $items = @(foreach ($s in @(Get-Registry)) {
        $st = Get-SlotStatus $s $running
        $slug = $s.branch -replace '/', '-'
        $review = Join-Path (Join-Path $WorktreeRoot 'evidence') "$slug\review.html"
        [ordered]@{
            slot       = $s.slot
            branch     = $s.branch
            state      = $st.State
            appUrl     = "http://localhost:$($s.clientPort)/today"
            appOk      = $st.AppOk
            apiPort    = $s.apiPort
            apiOk      = $st.ApiOk
            pgPort     = $s.pgPort
            container  = $s.container
            dbOk       = $st.DbOk
            dirty      = $st.Dirty
            lastCommit = $st.LastCommit
            ahead      = @($st.Ahead)
            worktree   = $s.worktree
            createdAt  = $s.createdAt
            reviewPage = $(if (Test-Path -LiteralPath $review) { $review } else { $null })
        }
    })
    return [ordered]@{ updated = (Get-Date).ToString('HH:mm:ss'); slots = $items }
}

$DashboardHtml = @'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Worktree dashboard</title>
<style>
  body { font-family: system-ui, sans-serif; margin: 24px; background: #F6F7F9; color: #1d2027; }
  h1 { font-size: 20px; margin: 0 0 4px; }
  .sub { color: #6b7280; margin: 0 0 20px; font-size: 13px; }
  .grid { display: grid; grid-template-columns: repeat(auto-fill, minmax(340px, 1fr)); gap: 16px; }
  .card { background: #fff; border: 1px solid #e3e6eb; border-left: 4px solid #9ca3af; border-radius: 6px; padding: 14px 16px; }
  .card.up { border-left-color: #16a34a; }
  .card.partial { border-left-color: #d97706; }
  .card.down { border-left-color: #dc2626; }
  .card header { display: flex; justify-content: space-between; align-items: center; gap: 8px; }
  .card h2 { font-size: 16px; margin: 0; overflow-wrap: anywhere; }
  .card h3 { font-size: 13px; margin: 12px 0 4px; color: #374151; }
  .badge { font-size: 12px; font-weight: 600; padding: 2px 8px; border-radius: 999px; background: #e5e7eb; }
  .badge.up { background: #dcfce7; color: #166534; }
  .badge.partial { background: #fef3c7; color: #92400e; }
  .badge.down { background: #fee2e2; color: #991b1b; }
  ul { margin: 6px 0; padding-left: 18px; font-size: 13px; }
  ul.links { list-style: none; padding: 0; font-size: 14px; }
  .muted { color: #6b7280; font-size: 12px; }
  .err { color: #991b1b; }
  p { font-size: 14px; margin: 6px 0; }
</style>
</head>
<body>
<h1>Worktree dashboard</h1>
<p class="sub" id="status">Loading...</p>
<div class="grid" id="grid"></div>
<script>
  function el(tag, cls, text) {
    var e = document.createElement(tag);
    if (cls) e.className = cls;
    if (text !== undefined) e.textContent = text;
    return e;
  }
  function link(text, href) { var a = el('a', null, text); a.href = href; return a; }
  function row(label, ok, okNode, badText) {
    var li = el('li');
    li.appendChild(document.createTextNode(label + ': '));
    li.appendChild(ok ? okNode : document.createTextNode(badText));
    return li;
  }
  function card(s) {
    var c = el('section', 'card ' + s.state.toLowerCase());
    var h = el('header');
    h.appendChild(el('h2', null, 'Slot ' + s.slot + ': ' + s.branch));
    h.appendChild(el('span', 'badge ' + s.state.toLowerCase(), s.state));
    c.appendChild(h);
    var links = el('ul', 'links');
    links.appendChild(row('App', s.appOk, link(s.appUrl.replace('http://', ''), s.appUrl), 'not answering'));
    links.appendChild(row('API', s.apiOk, link('localhost:' + s.apiPort + '/health', 'http://localhost:' + s.apiPort + '/health'), 'not answering'));
    links.appendChild(row('Postgres', s.dbOk, document.createTextNode('localhost:' + s.pgPort + ' (' + s.container + ')'), 'container not running'));
    c.appendChild(links);
    var d = el('p'); d.appendChild(document.createTextNode('Uncommitted files: ')); d.appendChild(el('strong', null, String(s.dirty))); c.appendChild(d);
    c.appendChild(el('p', null, 'Last commit: ' + s.lastCommit));
    if (s.reviewPage) c.appendChild(el('p', null, 'Review page: ' + s.reviewPage));
    c.appendChild(el('h3', null, 'Working on (commits ahead of main)'));
    if (s.ahead.length === 0) { c.appendChild(el('p', 'muted', 'No commits ahead of main.')); }
    else { var ul = el('ul'); s.ahead.forEach(function (a) { ul.appendChild(el('li', null, a)); }); c.appendChild(ul); }
    c.appendChild(el('p', 'muted', 'Started ' + s.createdAt + ' - ' + s.worktree));
    return c;
  }
  async function refresh() {
    var status = document.getElementById('status');
    try {
      var r = await fetch('/api/state', { cache: 'no-store' });
      var d = await r.json();
      var grid = document.getElementById('grid');
      grid.replaceChildren();
      if (d.slots.length === 0) grid.appendChild(el('p', 'muted', 'No worktree slots in use.'));
      d.slots.forEach(function (s) { grid.appendChild(card(s)); });
      status.className = 'sub';
      status.textContent = 'Live - updated ' + d.updated + ', refreshing every 3 seconds';
    } catch (e) {
      status.className = 'sub err';
      status.textContent = 'Dashboard server not reachable. Restart it with Worktree-Dev.ps1 Dashboard -Detach';
    }
  }
  refresh();
  setInterval(refresh, 3000);
</script>
</body>
</html>
'@

function Get-DashboardPid([string]$PidFile) {
    if (-not (Test-Path -LiteralPath $PidFile)) { return $null }
    $id = (Get-Content -LiteralPath $PidFile -Raw).Trim()
    if ($id -notmatch '^\d+$') { return $null }
    # Windows reuses process ids, so only trust it if the command line is this script's dashboard.
    $proc = Get-CimInstance Win32_Process -Filter "ProcessId=$id" -ErrorAction SilentlyContinue
    if ($proc -and $proc.CommandLine -match 'Worktree-Dev\.ps1' -and $proc.CommandLine -match 'Dashboard') { return [int]$id }
    return $null
}

function Send-Response($Context, [string]$Body, [string]$ContentType, [int]$Status = 200) {
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Body)
    $Context.Response.StatusCode = $Status
    $Context.Response.ContentType = $ContentType
    $Context.Response.Headers.Add('Cache-Control', 'no-store')
    $Context.Response.ContentLength64 = $bytes.Length
    $Context.Response.OutputStream.Write($bytes, 0, $bytes.Length)
    $Context.Response.OutputStream.Close()
}

function Invoke-Dashboard {
    $pidFile = Join-Path $WorktreeRoot 'dashboard.pid'
    $url = "http://localhost:$Port/"

    if ($Stop) {
        $id = Get-DashboardPid $pidFile
        if ($id) {
            & taskkill /T /F /PID $id | Out-Null
            Remove-Item -LiteralPath $pidFile -Force
            Write-Host "Dashboard server stopped (process $id)."
        } else {
            Write-Host 'No dashboard server of this script is running.'
        }
        return
    }

    if (-not (Test-PortFree $Port)) {
        Write-Host "Port $Port is already in use. If that is the dashboard, it is at $url"
        Start-Process -FilePath $url
        return
    }

    if ($Detach) {
        New-Item -ItemType Directory -Force -Path $WorktreeRoot | Out-Null
        $proc = Start-Process -FilePath 'powershell' -WindowStyle Hidden -PassThru -WorkingDirectory $RepoRoot `
            -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath, 'Dashboard', '-Port', $Port
        Set-Content -LiteralPath $pidFile -Value $proc.Id -Encoding ascii
        $deadline = (Get-Date).AddSeconds(15)
        while (-not (Test-HttpOnce $url) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 300 }
        Write-Host "Dashboard server running (process $($proc.Id)) at $url. Stop it with: Worktree-Dev.ps1 Dashboard -Stop"
        Start-Process -FilePath $url
        return
    }

    $listener = New-Object System.Net.HttpListener
    $listener.Prefixes.Add($url)
    $listener.Start()
    Write-Host "Dashboard live at $url (Ctrl+C to stop)"
    Start-Process -FilePath $url
    try {
        while ($listener.IsListening) {
            $pending = $listener.BeginGetContext($null, $null)
            # Poll so Ctrl+C is honoured; a plain GetContext() would block it.
            while (-not $pending.AsyncWaitHandle.WaitOne(500)) { }
            $ctx = $listener.EndGetContext($pending)
            try {
                switch ($ctx.Request.Url.AbsolutePath) {
                    '/'          { Send-Response $ctx $DashboardHtml 'text/html; charset=utf-8' }
                    '/api/state' { Send-Response $ctx (ConvertTo-Json -InputObject (Get-DashboardState) -Depth 6) 'application/json; charset=utf-8' }
                    default      { Send-Response $ctx 'Not found' 'text/plain' 404 }
                }
            } catch {
                try { Send-Response $ctx "Error: $($_.Exception.Message)" 'text/plain' 500 } catch { }
            }
        }
    } finally {
        $listener.Stop()
        $listener.Close()
    }
}

switch ($Command) {
    'Up'        { Invoke-Up }
    'Down'      { Invoke-Down }
    'List'      { Invoke-List }
    'Dashboard' { Invoke-Dashboard }
}
