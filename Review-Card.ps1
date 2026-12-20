<#
.SYNOPSIS
  Builds the review page for one card branch: evidence\<branch-slug>\review.html

.DESCRIPTION
  Reads, from the evidence folder (C:\code\do-your-dailies-worktrees\evidence\<branch-slug>\):
    report.md      the agent's final report (what it did, what it did not verify)
    checks.json    [{ "name": "...", "status": "pass|fail|skipped", "preExisting": true|false, "note": "..." }]
    checklist.md   one line per test case
    before-*/after-*  .webm videos and .png screenshots, paired by the rest of the name
  and the diff of <Branch> against main from the repo. Never changes location.

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File C:\code\do-your-dailies\Review-Card.ps1 -Branch card/editable-cells -Title "Make chore cells look more editable" -AppUrl http://localhost:3002/chores/manage
#>
param(
    [Parameter(Mandatory)][string]$Branch,
    [string]$Title = '',
    [string]$AppUrl = ''
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$repo = 'C:\code\do-your-dailies'
$root = 'C:\code\do-your-dailies-worktrees'
$slug = $Branch -replace '/', '-'
$ev = Join-Path (Join-Path $root 'evidence') $slug
if (-not (Test-Path $ev)) { throw "No evidence folder at $ev" }

function Enc([string]$s) { [System.Net.WebUtility]::HtmlEncode($s) }
function Read-Optional([string]$name) {
    $p = Join-Path $ev $name
    if (Test-Path $p) { (Get-Content -LiteralPath $p -Raw -Encoding utf8) } else { $null }
}

$sha = (git -C $repo rev-parse --short $Branch).Trim()
if (-not $Title) { $Title = $Branch }

# ---- diff -------------------------------------------------------------------
$numstat = @(git -C $repo diff --numstat "main...$Branch")
$diffHtml = New-Object System.Text.StringBuilder
$totalAdd = 0; $totalDel = 0
foreach ($line in $numstat) {
    $parts = $line -split "`t"
    if ($parts.Count -lt 3) { continue }
    $add = $parts[0]; $del = $parts[1]; $file = $parts[2]
    if ($add -match '^\d+$') { $totalAdd += [int]$add }
    if ($del -match '^\d+$') { $totalDel += [int]$del }
    $body = (@(git -C $repo diff "main...$Branch" -- $file) -join "`n")
    [void]$diffHtml.AppendLine("<details><summary><code>$(Enc $file)</code> <span class='add'>+$add</span> <span class='del'>-$del</span></summary><pre>$(Enc $body)</pre></details>")
}
if ($numstat.Count -eq 0) { [void]$diffHtml.AppendLine('<p class="muted">No changes against main.</p>') }

# ---- checks -----------------------------------------------------------------
$checksHtml = New-Object System.Text.StringBuilder
$checksRaw = Read-Optional 'checks.json'
$summary = 'No checks.json found'
if ($checksRaw) {
    $checks = @(ConvertFrom-Json -InputObject $checksRaw)
    $pass = @($checks | Where-Object { $_.status -eq 'pass' }).Count
    $skip = @($checks | Where-Object { $_.status -eq 'skipped' }).Count
    $failOld = @($checks | Where-Object { $_.status -eq 'fail' -and $_.preExisting }).Count
    $failNew = @($checks | Where-Object { $_.status -eq 'fail' -and -not $_.preExisting }).Count
    $summary = "$pass pass, $failNew new failure(s), $failOld pre-existing failure(s), $skip skipped"
    foreach ($c in $checks) {
        $label = $c.status
        if ($c.status -eq 'fail' -and $c.preExisting) { $label = 'fail (also fails on main)' }
        [void]$checksHtml.AppendLine("<tr class='$($c.status)'><td>$(Enc $c.name)</td><td>$(Enc $label)</td><td>$(Enc $c.note)</td></tr>")
    }
}

# ---- before/after pairs ------------------------------------------------------
$mediaHtml = New-Object System.Text.StringBuilder
$videos = @(Get-ChildItem $ev -Filter 'before-*.webm' -ErrorAction SilentlyContinue)
$pairIndex = 0
foreach ($b in $videos) {
    $rest = $b.Name.Substring('before-'.Length)
    $afterName = "after-$rest"
    $hasAfter = Test-Path (Join-Path $ev $afterName)
    $pairIndex++
    [void]$mediaHtml.AppendLine("<h3>$(Enc $rest)</h3>")
    [void]$mediaHtml.AppendLine("<div class='pair' data-pair='$pairIndex'><figure><figcaption>Before (main)</figcaption><video controls muted src='$(Enc $b.Name)'></video></figure>")
    if ($hasAfter) {
        [void]$mediaHtml.AppendLine("<figure><figcaption>After ($(Enc $Branch))</figcaption><video controls muted src='$(Enc $afterName)'></video></figure></div>")
        [void]$mediaHtml.AppendLine("<button class='sync' data-pair='$pairIndex'>Play both together</button>")
    } else {
        [void]$mediaHtml.AppendLine("<figure><figcaption>After</figcaption><p class='muted'>Missing: $(Enc $afterName)</p></figure></div>")
    }
}
$shots = @(Get-ChildItem $ev -Filter 'before-*.png' -ErrorAction SilentlyContinue)
if ($shots.Count -gt 0) { [void]$mediaHtml.AppendLine('<h3>Screenshots</h3>') }
foreach ($b in $shots) {
    $rest = $b.Name.Substring('before-'.Length)
    $afterName = "after-$rest"
    $afterCell = if (Test-Path (Join-Path $ev $afterName)) { "<img src='$(Enc $afterName)' alt='after'>" } else { "<p class='muted'>Missing: $(Enc $afterName)</p>" }
    [void]$mediaHtml.AppendLine("<div class='pair'><figure><figcaption>Before: $(Enc $rest)</figcaption><img src='$(Enc $b.Name)' alt='before'></figure><figure><figcaption>After</figcaption>$afterCell</figure></div>")
}
if ($videos.Count -eq 0 -and $shots.Count -eq 0) { [void]$mediaHtml.AppendLine('<p class="muted">No before/after files in the evidence folder.</p>') }

# ---- text sections ------------------------------------------------------------
$report = Read-Optional 'report.md'
$checklist = Read-Optional 'checklist.md'
$reportHtml = if ($report) { "<pre>$(Enc $report)</pre>" } else { '<p class="muted">No report.md.</p>' }
$checklistHtml = if ($checklist) { "<pre>$(Enc $checklist)</pre>" } else { '<p class="muted">No checklist.md.</p>' }
$appLink = if ($AppUrl) { "<a href='$(Enc $AppUrl)'>$(Enc $AppUrl)</a>" } else { '' }
$approveText = 'approve'
$rejectText = 'reject: <reason>'

$html = @"
<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Review: $(Enc $Title)</title>
<style>
 body{font-family:system-ui,sans-serif;margin:0;background:#f6f7f9;color:#16181d}
 main{max-width:1100px;margin:0 auto;padding:24px 16px 64px}
 h1{margin:0 0 4px} h2{margin-top:32px;border-bottom:1px solid #d9dce2;padding-bottom:4px}
 .muted{color:#667} code,pre{font-family:ui-monospace,Consolas,monospace;font-size:13px}
 pre{background:#fff;border:1px solid #d9dce2;border-radius:6px;padding:12px;overflow:auto;white-space:pre-wrap}
 table{border-collapse:collapse;width:100%;background:#fff;border:1px solid #d9dce2}
 td{padding:6px 10px;border-top:1px solid #e6e8ec;vertical-align:top}
 tr.pass td:nth-child(2){color:#1a7f37} tr.fail td:nth-child(2){color:#b42318} tr.skipped td:nth-child(2){color:#9a6700}
 .pair{display:flex;gap:16px;flex-wrap:wrap} figure{margin:0;flex:1 1 420px}
 figcaption{font-weight:600;margin-bottom:4px} video,img{width:100%;border:1px solid #d9dce2;border-radius:6px;background:#fff}
 .add{color:#1a7f37} .del{color:#b42318} details{margin:6px 0} summary{cursor:pointer}
 button{font:inherit;padding:6px 12px;border:1px solid #4F5BD5;background:#fff;color:#4F5BD5;border-radius:6px;cursor:pointer;margin:8px 8px 0 0}
 .decision code{background:#fff;border:1px solid #d9dce2;padding:4px 8px;border-radius:6px}
</style></head><body><main>
<h1>$(Enc $Title)</h1>
<div class="muted">Branch <code>$(Enc $Branch)</code> at <code>$sha</code> &middot; $appLink</div>
<p><strong>Checks:</strong> $(Enc $summary) &middot; <strong>Diff:</strong> $($numstat.Count) file(s), <span class="add">+$totalAdd</span> <span class="del">-$totalDel</span></p>

<h2>Agent report</h2>
$reportHtml

<h2>Test cases</h2>
$checklistHtml

<h2>Before and after</h2>
$($mediaHtml.ToString())

<h2>Checks</h2>
<table>$($checksHtml.ToString())</table>

<h2>Diff</h2>
$($diffHtml.ToString())

<h2 class="decision">Decision</h2>
<p>Tell Claude, in chat:</p>
<p><code id="a">$approveText</code> <button data-copy="a">Copy</button>
 <code id="r">$(Enc $rejectText)</code> <button data-copy="r">Copy</button></p>
<script>
 document.querySelectorAll('button[data-copy]').forEach(function(b){b.onclick=function(){navigator.clipboard.writeText(document.getElementById(b.dataset.copy).textContent)}});
 document.querySelectorAll('button.sync').forEach(function(b){b.onclick=function(){
   document.querySelectorAll('.pair[data-pair="'+b.dataset.pair+'"] video').forEach(function(v){v.currentTime=0;v.play()})}});
</script>
</main></body></html>
"@

$out = Join-Path $ev 'review.html'
[System.IO.File]::WriteAllText($out, $html, (New-Object System.Text.UTF8Encoding($false)))
Write-Output $out
