# Tests for pc\planner.ps1 (Phase 5): the daily planner ranks open work with one
# Claude run and dates it in Plane. Runs pc\worker.ps1 against test\fake-n8n.py,
# test\fake-plane.py and test\fake-docker.ps1 (its "plan-day" step copies the file named by
# $env:FAKE_PLANDAY to /job/plan.json). "Now" is the hidden config key planNow.
# No real container, Claude, GitHub, Plane or scheduled task. Needs python on PATH.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$pass = 0; $fail = 0
function Check([string]$name, [bool]$cond) {
  if ($cond) { Write-Host "PASS  $name"; $script:pass++ } else { Write-Host "FAIL  $name" -ForegroundColor Red; $script:fail++ }
}
$py = Get-Command python -ErrorAction SilentlyContinue
if (-not $py) { Write-Host 'SKIP  planner: python not found'; exit 0 }

$dir = Join-Path ([System.IO.Path]::GetTempPath()) ("vault-loop-planner-" + [guid]::NewGuid())
$vault = Join-Path $dir 'inbox'; $cfgDir = Join-Path $dir 'cfg'; $dockerRoot = Join-Path $dir 'docker'
$stdDir = Join-Path $dir 'Standards'; $fixtures = Join-Path $dir 'fixtures'
New-Item -ItemType Directory -Path $vault, $cfgDir, $dockerRoot, $stdDir, $fixtures | Out-Null
$planeToken = 'tp-' + [guid]::NewGuid().ToString('N'); $workerToken = 'tw-' + [guid]::NewGuid().ToString('N')
$claudeToken = 'tc-' + [guid]::NewGuid().ToString('N'); $ghToken = 'tg-' + [guid]::NewGuid().ToString('N')
$u8 = [System.Text.UTF8Encoding]::new($false)

function Start-Fake([string]$script, [string[]]$fakeArgs, [string]$name) {
  $pf = Join-Path $dir "$name.port"
  $p = Start-Process -FilePath $py.Source -ArgumentList (@('-I', (Join-Path $root "test\$script")) + $fakeArgs) `
         -RedirectStandardOutput $pf -PassThru -WindowStyle Hidden
  for ($i = 0; $i -lt 50 -and -not ((Test-Path $pf) -and (Get-Content $pf -Raw)); $i++) { Start-Sleep -Milliseconds 100 }
  return @{ Proc = $p; Url = "http://127.0.0.1:$((Get-Content $pf -Raw).Trim())" }
}
function Write-Note([string]$rel, [string]$text) {
  $full = Join-Path $vault $rel
  New-Item -ItemType Directory -Force -Path (Split-Path $full) | Out-Null
  [System.IO.File]::WriteAllText($full, ($text -replace "`r`n", "`n"), $u8)
}
$plane = Start-Fake 'fake-plane.py' @($planeToken, '0', '1', 'u-bot') 'plane'
$n8n = Start-Fake 'fake-n8n.py' @($workerToken) 'n8n'
function Dump { Invoke-RestMethod "$($plane.Url)/_dump" }
function Proj([string]$ident) { @((Dump).projects | Where-Object identifier -eq $ident)[0] }
function Jobs { $j = Invoke-RestMethod "$($n8n.Url)/_jobs"; @($j) }
function Captures { $c = Invoke-RestMethod "$($n8n.Url)/_captures"; $c }
function Calls { @(Get-Content (Join-Path $dockerRoot 'calls.log') -ErrorAction SilentlyContinue | ForEach-Object { $_ | ConvertFrom-Json }) }
function PlanCalls { @(Calls | Where-Object step -eq 'plan-day') }
function Alerts([string]$title) { @(Captures | Where-Object { $_.path -eq '/ntfy/topic' -and [uri]::UnescapeDataString($_.query) -match "title=$([regex]::Escape($title))" }) }
function Enq([string]$kind, [string]$ref) {
  Invoke-RestMethod -Method Post "$($n8n.Url)/_enqueue" -ContentType 'application/json' -Body (@{ kind = $kind; ref = $ref } | ConvertTo-Json) | Out-Null
}

try {
  Write-Note 'Systems.md' @'
## For the loop

| System | Name | Repo | Plane project | Vault |
|---|---|---|---|---|
| alpha | Alpha | `o/alpha` | `ALP` | - |
| news | News Bulletin | `o/news-bulletin` | `NB` | - |
'@
  $env:PLANE_API_TOKEN = $planeToken
  & pwsh -NoProfile -File (Join-Path $root 'pc\setup-plane.ps1') -Registry (Join-Path $vault 'Systems.md') -BaseUrl $plane.Url -Workspace ws -Member loop-bot -Apply *> $null
  Remove-Item Env:\PLANE_API_TOKEN
  [System.IO.File]::WriteAllText((Join-Path $stdDir 'Requirements.md'), "# Requirements`n", $u8)
  foreach ($t in @(@('worker-token', $workerToken), @('plane-token', $planeToken), @('claude-token', $claudeToken), @('github-token', $ghToken), @('ntfy-token', 'tn-x'))) {
    Set-Content -Path (Join-Path $cfgDir $t[0]) -Value $t[1] -NoNewline
  }
  function Set-Config([string]$planNow, [string[]]$autoStart = $null) {
    $c = @{ n8nUrl = $n8n.Url; planeUrl = $plane.Url; planeWebUrl = 'https://plane.example.test'; workspace = 'ws'; vault = $vault
       registry = 'Systems.md'; docker = (Join-Path $root 'test\fake-docker.ps1'); maxCodingPerDay = 3; vaultsRoot = $dir
       ntfyUrl = "$($n8n.Url)/ntfy/topic"; planNow = $planNow; standards = $stdDir }
    if ($null -ne $autoStart) { $c.autoStart = @($autoStart) }
    $c | ConvertTo-Json | Set-Content -Path (Join-Path $cfgDir 'config.json') -Encoding utf8
  }
  $env:FAKE_DOCKER_ROOT = $dockerRoot
  $wk = @('-NoProfile', '-File', (Join-Path $root 'pc\worker.ps1'), '-ConfigDir', $cfgDir)
  function RunWorker([string]$planday) {
    if ($planday) { $env:FAKE_PLANDAY = $planday } else { Remove-Item Env:\FAKE_PLANDAY -ErrorAction SilentlyContinue }
    & pwsh @wk 2>&1 | Out-String
  }
  $statePath = Join-Path $cfgDir 'state.json'
  function StateJson { if (Test-Path $statePath) { Get-Content -Raw $statePath | ConvertFrom-Json -AsHashtable } else { @{} } }
  function PutState($s) { [System.IO.File]::WriteAllText($statePath, ($s | ConvertTo-Json -Depth 5), $u8) }
  $planJson = Join-Path $cfgDir 'plan.json'

  # --- the pure due check (no worker) -------------------------------------------------------
  $cfg = [pscustomobject]@{ planHour = $null }
  . (Join-Path $root 'pc\planner.ps1')
  Check "planner: due after 06:00 once a day" (
    -not (Test-PlanDayDue @{ pausedUntil = 0 } ([datetime]'2026-12-01T05:59:00')) -and (Test-PlanDayDue @{ pausedUntil = 0 } ([datetime]'2026-12-01T06:00:00')) -and
    (Test-PlanDayDue @{ pausedUntil = 0; lastPlanDay = '2026-11-30' } ([datetime]'2026-12-01T23:00:00')) -and
    -not (Test-PlanDayDue @{ pausedUntil = 0; lastPlanDay = '2026-12-01' } ([datetime]'2026-12-01T23:00:00')))
  $cfg = [pscustomobject]@{ planHour = 9 }
  Check "planner: planHour from config" (-not (Test-PlanDayDue @{ pausedUntil = 0 } ([datetime]'2026-12-01T08:00:00')) -and (Test-PlanDayDue @{ pausedUntil = 0 } ([datetime]'2026-12-01T09:00:00')))
  $cfg = [pscustomobject]@{ planHour = $null }
  $noon = [datetime]'2026-12-01T12:00:00'
  $until = ([DateTimeOffset]$noon).ToUnixTimeSeconds() + 3600
  Check "planner: not due during a usage-limit pause" (-not (Test-PlanDayDue @{ pausedUntil = $until } $noon) -and
    (Test-PlanDayDue @{ pausedUntil = $until - 7200 } $noon))
  Check "planner: not due after today's failure (yesterday's order is used)" (-not (Test-PlanDayDue @{ pausedUntil = 0; lastPlanFailDay = '2026-12-01' } $noon))

  # --- Plane data ------------------------------------------------------------------------------
  $hdr = @{ 'X-Api-Key' = $planeToken }
  function Api([string]$method, [string]$path, $body = $null) {
    $p = @{ Method = $method; Uri = "$($plane.Url)/api/v1/workspaces/ws$path"; Headers = $hdr }
    if ($body) { $p.Body = ($body | ConvertTo-Json -Depth 5); $p.ContentType = 'application/json' }
    Invoke-RestMethod @p
  }
  function NewItem([string]$ident, [string]$name, [string]$state, [string]$priority, [string[]]$labels = @(), [hashtable]$extra = @{}) {
    $p = Proj $ident
    $b = @{ name = $name; state = @($p.states | Where-Object name -eq $state)[0].id; priority = $priority
            labels = @($labels | ForEach-Object { $l = $_; @($p.labels | Where-Object name -eq $l)[0].id }) } + $extra
    Api POST "/projects/$($p.id)/issues/" $b
  }
  $longNote = "---`ntype: error`nstatus: queued`n---`n" + ((1..50 | ForEach-Object { "line $_" }) -join "`n") + "`n"
  Write-Note 'Errors/Crash.md' $longNote
  $a1 = NewItem 'ALP' 'Fix the crash' 'Proposed' 'urgent' @('incident') @{ external_source = 'vault-loop'; external_id = 'Errors/Crash.md#alpha' }
  $a2 = NewItem 'ALP' 'Add export' 'Proposed' 'medium'
  $a3 = NewItem 'ALP' 'Tidy logs' 'Proposed' 'low'
  $a4 = NewItem 'ALP' 'Rename flag' 'Proposed' 'none'
  $a5 = NewItem 'ALP' 'Docs pass' 'Approved' 'low'
  $a6 = NewItem 'ALP' 'Old job' 'Done' 'high'
  $nb = Proj 'NB'
  $bp = NewItem 'NB' 'Build plan: News Bulletin' 'Approved' 'medium' @('build-plan')
  $n2 = NewItem 'NB' 'Fetch one source' 'Proposed' 'none'
  $n3 = NewItem 'NB' 'Show the page' 'Proposed' 'none'
  $mod = Api POST "/projects/$($nb.id)/modules/" @{ name = 'Phase 1'; description = 'One keyword.' }
  Api POST "/projects/$($nb.id)/modules/$($mod.id)/module-issues/" @{ issues = @($n2.id, $n3.id) } | Out-Null
  # one coding start today (capLeft 2 of 3)
  $today = '2026-12-01'
  @{ codingStarts = @(([DateTimeOffset][datetime]'2026-12-01T05:00:00').ToUnixTimeSeconds()); pausedUntil = 0 } | ConvertTo-Json | Set-Content $statePath -Encoding utf8

  # the planner's answer: seven ranked, one unknown id, one duplicate
  $order = @(foreach ($x in @($a1, $n2, $a2, $a3, 'no-such-id', $a5, $n3, $a4, $a1)) {
    if ($x -is [string]) { @{ id = $x; start = $true; reason = 'ghost' } } else { @{ id = $x.id; start = ($x.priority -ne 'none'); reason = "why $($x.name)" } } })
  $good = Join-Path $fixtures 'plan.json'
  [System.IO.File]::WriteAllText($good, (@{ order = $order; summary = "Fix the crash first.`nThen the build.`nThen the rest." } | ConvertTo-Json -Depth 5), $u8)

  # --- 06:59 on the first day: due, runs before any job ----------------------------------------
  Set-Config '2026-12-01T06:59:00'
  $out = RunWorker $good
  $calls = @(PlanCalls)
  $snap = Get-Content -Raw (Join-Path $dockerRoot 'last-planday\snapshot.json') | ConvertFrom-Json
  $byName = @{}; foreach ($i in $snap.items) { $byName[$i.name] = $i }
  Check "planner: snapshot has open items only, with today and capLeft" ($snap.today -eq $today -and $snap.capLeft -eq 2 -and @($snap.items).Count -eq 8 -and -not $byName['Old job'])
  Check "planner: snapshot item fields (key, project, state, priority, labels, build, position)" (
    $byName['Fix the crash'].key -eq 'ALP-1' -and $byName['Fix the crash'].project -eq 'ALP' -and $byName['Fix the crash'].state -eq 'Proposed' -and
    $byName['Fix the crash'].priority -eq 'urgent' -and @($byName['Fix the crash'].labels) -contains 'incident' -and $null -eq $byName['Fix the crash'].build -and
    $byName['Show the page'].build -eq 'News Bulletin' -and $byName['Show the page'].position -eq 2 -and $byName['Fetch one source'].position -eq 1 -and
    $null -eq $byName['Build plan: News Bulletin'].position -and $byName['Docs pass'].state -eq 'Approved')
  Check "planner: snapshot note = first 40 lines of the linked note" ($byName['Fix the crash'].note -match 'line 36' -and $byName['Fix the crash'].note -notmatch 'line 38' -and $null -eq $byName['Add export'].note)
  Check "planner: keys - Claude only" ($calls.Count -eq 1 -and @($calls[0].env) -contains 'CLAUDE_CODE_OAUTH_TOKEN' -and @($calls[0].env) -notcontains 'GH_TOKEN' -and
    @($calls[0].env | Where-Object { $_ -match 'PLANE' }).Count -eq 0 -and -not $calls[0].secretOnCmd -and
    @($calls[0].mounts) -contains '/job' -and @($calls[0].ro) -contains '/standards' -and @($calls[0].ro) -notcontains '/job')
  $dd = @{}; foreach ($i in @((Proj 'ALP').issues) + @((Proj 'NB').issues)) { $dd[$i.id] = $i }
  $ranked = @($a1, $n2, $a2, $a3, $a5, $n3, $a4)   # the seven valid ids, in order
  $expect = @('2026-12-01', '2026-12-01', '2026-12-01', '2026-12-02', '2026-12-02', '2026-12-02', '2026-12-03')
  $ok = $true; for ($k = 0; $k -lt 7; $k++) { $i = $dd[$ranked[$k].id]; if ($i.start_date -ne $expect[$k] -or $i.target_date -ne $expect[$k]) { $ok = $false } }
  Check "planner: dates set 3 a day in order" $ok
  $cyc = { param($ident) @((Proj $ident).cycles) }
  $inCycle = { param($ident, $c) @($c.issue_ids) }
  $ca = & $cyc 'ALP'; $cn = & $cyc 'NB'
  Check "planner: the dated items go into their week's cycle per project (from today, to Sunday)" (
    $ca.Count -eq 1 -and $ca[0].name -eq 'Week of 2026-11-30' -and $ca[0].start_date -eq '2026-12-01' -and $ca[0].end_date -eq '2026-12-06' -and
    @($a1, $a2, $a3, $a4, $a5 | Where-Object { @($ca[0].issue_ids) -notcontains $_.id }).Count -eq 0 -and
    $cn.Count -eq 1 -and @($n2, $n3 | Where-Object { @($cn[0].issue_ids) -notcontains $_.id }).Count -eq 0 -and @($cn[0].issue_ids) -notcontains $bp.id)
  Check "planner: unknown id ignored, others applied (and the duplicate counted once)" ($ok -and -not $dd[$bp.id].start_date -and -not $dd[$a6.id].start_date -and $out -match 'no-such-id')
  $saved = Get-Content -Raw $planJson | ConvertFrom-Json
  Check "planner: plan.json saved" ($saved.date -eq $today -and @($saved.order).Count -eq 7 -and $saved.order[0].id -eq $a1.id -and $saved.order[0].start -eq $true -and
    $saved.order[0].reason -eq 'why Fix the crash' -and $saved.order[6].start -eq $false -and $saved.summary -match 'Fix the crash first' -and (@($saved.order.id) -notcontains 'no-such-id'))
  $al = @(Alerts "Today's plan")
  Check "planner: alert Today's plan" ($al.Count -eq 1 -and $al[0].body -match 'Fix the crash first' -and $al[0].query -match 'priority=default')
  $null = RunWorker $good
  Check "planner: lastPlanDay saved, no second run the same day" ((StateJson).lastPlanDay -eq $today -and @(PlanCalls).Count -eq 1)

  # --- the next day: the output is missing -> yesterday's plan stays, one alert ------------------
  $before = Get-Content -Raw $planJson
  Set-Config '2026-12-02T07:00:00'
  $null = RunWorker $null
  $null = RunWorker $null
  Check "planner: failure keeps yesterday's plan, one alert" ((Get-Content -Raw $planJson) -eq $before -and @(PlanCalls).Count -eq 2 -and
    (Alerts 'Planner failed').Count -eq 1 -and (StateJson).lastPlanDay -eq $today -and (StateJson).lastPlanFailDay -eq '2026-12-02')

  # --- Run now: the plan-day job runs at any hour, even after today's failure -------------------
  Set-Config '2026-12-02T03:00:00'
  Enq 'plan-day' 'now'
  $null = RunWorker $good
  $j = @(Jobs | Where-Object kind -eq 'plan-day')[0]
  $saved = Get-Content -Raw $planJson | ConvertFrom-Json
  Check "planner: plan-day job runs at 03:00 and plans for that day" ($j.status -eq 'done' -and @(PlanCalls).Count -eq 3 -and $saved.date -eq '2026-12-02' -and @(Alerts "Today's plan").Count -eq 2)

  # --- a usage-limit pause: no planner run, a plan-day job waits queued -------------------------
  Set-Config '2026-12-03T07:00:00'
  # The pause is checked against the real clock (planNow only moves the planner's own day and hour),
  # so it must end in the real future - a fixed date stops pausing once that day has passed.
  $s = StateJson; $s.pausedUntil = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() + 7200; PutState $s
  Enq 'plan-day' 'now2'
  $null = RunWorker $good
  $j2 = @(Jobs | Where-Object { $_.kind -eq 'plan-day' -and $_.ref -eq 'now2' })[0]
  Check "planner: usage-limit pause -> no run, the plan-day job stays queued" (@(PlanCalls).Count -eq 3 -and $j2.status -eq 'queued')
  # capped (not paused): the planner still runs, outside the cap
  $s = StateJson; $s.pausedUntil = 0; $n = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds(); $s.codingStarts = @($n, $n, $n); PutState $s
  $null = RunWorker $good
  Check "planner: cap reached -> still planned, not counted in the cap" (@(PlanCalls).Count -eq 5 -and @((StateJson).codingStarts).Count -eq 3 -and
    @(Jobs | Where-Object { $_.kind -eq 'plan-day' -and $_.ref -eq 'now2' })[0].status -eq 'done')

  # An order whose ids are all unknown is a failed plan: yesterday's plan.json stays, one alert.
  $ghost = Join-Path $fixtures 'ghost.json'
  [System.IO.File]::WriteAllText($ghost, (@{ order = @(@{ id = 'nope-1'; start = $true; reason = 'x' }, @{ id = 'nope-2'; start = $false; reason = 'y' }); summary = 'ghosts' } | ConvertTo-Json -Depth 5), $u8)
  $before = Get-Content -Raw $planJson
  $fails = (Alerts 'Planner failed').Count
  Enq 'plan-day' 'ghost'
  $null = RunWorker $ghost
  $jg = @(Jobs | Where-Object { $_.kind -eq 'plan-day' -and $_.ref -eq 'ghost' })[0]
  Check "planner: an order with no valid id -> failed, plan.json kept, one alert" ($jg.status -eq 'failed' -and (Get-Content -Raw $planJson) -eq $before -and
    (Alerts 'Planner failed').Count -eq $fails + 1 -and (StateJson).lastPlanFailDay -eq '2026-12-03')

  # Idle runs: the dispatcher's full scan only every dispatchEveryMinutes (Plane stores a log
  # row per API request; every 2 minutes it was ~30,000 a day).
  $s = StateJson; $s.lastDispatchScan = 0; PutState $s
  $q0 = (Invoke-RestMethod "$($plane.Url)/_count").requests
  $null = RunWorker $null
  $q1 = (Invoke-RestMethod "$($plane.Url)/_count").requests
  $null = RunWorker $null
  $q2 = (Invoke-RestMethod "$($plane.Url)/_count").requests
  Check "dispatch: an idle run scans when due and records it" ($q1 - $q0 -gt 0 -and [long](StateJson).lastDispatchScan -gt 0)
  Check "dispatch: the next idle run within the interval reads nothing from Plane" ($q2 - $q1 -eq 0)

  # === The dispatcher (Task 11) ================================================================
  # Two more registry projects: GAM gets a Build plan with an empty Module, DEL a Module but no
  # Build plan (Review Focus 4).
  Write-Note 'Systems.md' @'
## For the loop

| System | Name | Repo | Plane project | Vault |
|---|---|---|---|---|
| alpha | Alpha | `o/alpha` | `ALP` | - |
| news | News Bulletin | `o/news-bulletin` | `NB` | - |
| gamma | Gamma | `o/gamma` | `GAM` | - |
| delta | Delta | `o/delta` | `DEL` | - |
'@
  $env:PLANE_API_TOKEN = $planeToken
  & pwsh -NoProfile -File (Join-Path $root 'pc\setup-plane.ps1') -Registry (Join-Path $vault 'Systems.md') -BaseUrl $plane.Url -Workspace ws -Member loop-bot -Apply *> $null
  Remove-Item Env:\PLANE_API_TOKEN
  function ProjOf($x) { @((Dump).projects | Where-Object { @($_.issues | ForEach-Object { $_.id }) -contains $x.id })[0] }
  function SetSt($x, [string]$name) {
    $p = ProjOf $x
    Api PATCH "/projects/$($p.id)/issues/$($x.id)/" @{ state = @($p.states | Where-Object name -eq $name)[0].id } | Out-Null
  }
  function Info($x) {
    $p = ProjOf $x; $i = @($p.issues | Where-Object id -eq $x.id)[0]
    [pscustomobject]@{ State = @($p.states | Where-Object id -eq $i.state)[0].name
                       Labels = @(@($i.labels) | ForEach-Object { $l = $_; @($p.labels | Where-Object id -eq $l)[0].name })
                       Comments = [System.Net.WebUtility]::HtmlDecode((@($i.comments) | ForEach-Object { $_.comment_html }) -join ' ') }
  }
  function StartedCount { @((Dump).projects | ForEach-Object { $_.issues } | Where-Object { ((@($_.comments) | ForEach-Object { $_.comment_html }) -join ' ') -match 'started by the (planner|build chain)' }).Count }
  function PutPlan([object[]]$items) {
    $o = @($items | ForEach-Object { @{ id = $_.id; start = $true; reason = "why $($_.name)" } })
    [System.IO.File]::WriteAllText($planJson, (@{ date = '2026-12-05'; order = $o; summary = 'x' } | ConvertTo-Json -Depth 5), $u8)
  }
  # Each RunDispatch is a full dispatch: the scan is made due first (idle runs in between
  # only retry pending merges; tested above).
  function RunDispatch([string[]]$extra = @()) {
    Remove-Item Env:\FAKE_PLANDAY -ErrorAction SilentlyContinue
    $s = StateJson; $s.lastDispatchScan = 0; PutState $s
    & pwsh @wk @extra 2>&1 | Out-String
  }
  function Stopped { @((StateJson).stopped | Where-Object { $_ }) }

  # Everything from the planner tests is Done; the NB build continues in a new Module.
  foreach ($ident in 'ALP', 'NB') { foreach ($i in @((Proj $ident).issues)) { SetSt $i 'Done' } }
  SetSt $bp 'In review'
  $u1 = NewItem 'ALP' 'Urgent fix' 'Proposed' 'urgent'
  $k1 = NewItem 'ALP' 'Core work' 'Proposed' 'high'
  $m1 = NewItem 'ALP' 'Should work' 'Proposed' 'medium'
  $l1 = NewItem 'ALP' 'Nice work' 'Proposed' 'low'
  $o1 = NewItem 'ALP' 'Owner approved' 'Approved' 'high'
  $loose = NewItem 'NB' 'Loose idea' 'Proposed' 'urgent'
  $b1 = NewItem 'NB' 'Build step 1' 'Proposed' 'none'
  $b2 = NewItem 'NB' 'Build step 2' 'Proposed' 'none'
  $b3 = NewItem 'NB' 'Build step 3' 'Proposed' 'none'
  $mod2 = Api POST "/projects/$($nb.id)/modules/" @{ name = 'Phase 2'; description = 'More.' }
  Api POST "/projects/$($nb.id)/modules/$($mod2.id)/module-issues/" @{ issues = @($b1.id, $b2.id, $b3.id) } | Out-Null
  $gam = Proj 'GAM'
  $null = NewItem 'GAM' 'Build plan: Gamma' 'Approved' 'medium' @('build-plan')
  $null = Api POST "/projects/$($gam.id)/modules/" @{ name = 'Empty'; description = 'Nothing yet.' }
  $del = Proj 'DEL'
  $d1 = NewItem 'DEL' 'Delta thing' 'Proposed' 'high'
  $modD = Api POST "/projects/$($del.id)/modules/" @{ name = 'Loose module'; description = 'No build.' }
  Api POST "/projects/$($del.id)/modules/$($modD.id)/module-issues/" @{ issues = @($d1.id) } | Out-Null
  PutState @{ codingStarts = @(); pausedUntil = 0; lastPlanDay = '2026-12-05' }
  Set-Config '2026-12-05T12:00:00'
  $base = StartedCount

  # A: the no-Module item and the owner's own Approved item come first in the plan; should/nice
  # are not allowed; core k1 is the top startable item, ahead of urgent u1 (the planner's order).
  PutPlan @($loose, $o1, $m1, $k1, $u1, $l1)
  $out = RunDispatch
  $i = Info $k1
  Check "dispatch: starts the top startable item" ($i.State -eq 'Approved' -and $i.Labels -contains 'planner' -and $i.Comments -match 'vault-loop: started by the planner: why Core work')
  Check "dispatch: one per run" ((StartedCount) -eq $base + 1 -and (Info $u1).State -eq 'Proposed' -and (Info $b1).State -eq 'Proposed')
  $i = Info $loose
  Check "dispatch: an item with no Module in a build project is never auto-started" ($i.State -eq 'Proposed' -and $i.Comments -notmatch 'started by')
  $i = Info $o1
  Check "dispatch: owner-approved jobs unaffected" ($i.State -eq 'Approved' -and $i.Labels -notcontains 'planner' -and -not $i.Comments)
  Check "dispatch: build with no Build plan / empty module -> skipped, others still dispatched" (
    (Info $d1).State -eq 'Proposed' -and (Info $k1).State -eq 'Approved' -and $out -notmatch 'dispatch(er)? failed|could not read the build')

  # B: capped
  SetSt $k1 'Done'
  $n = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
  $s = StateJson; $s.codingStarts = @($n, $n, $n); PutState $s
  $null = RunDispatch
  Check "dispatch: nothing when capped" ((StartedCount) -eq $base + 1 -and (Info $u1).State -eq 'Proposed')

  # C: a plane-item job waits in the queue (the run stopped at -MaxJobs before taking it)
  $s = StateJson; $s.codingStarts = @(); PutState $s
  Enq 'plane-item' 'owner-job'
  $null = RunDispatch @('-MaxJobs', '0')
  Check "dispatch: nothing while a plane-item job is queued" ((StartedCount) -eq $base + 1 -and (Info $u1).State -eq 'Proposed' -and
    @(Jobs | Where-Object { $_.kind -eq 'plane-item' -and $_.status -eq 'queued' }).Count -eq 1)
  $null = RunDispatch   # the worker takes the job (item not found -> done) and starts nothing after a coding job
  Check "dispatch: nothing after a coding job ran this run" ((StartedCount) -eq $base + 1 -and
    @(Jobs | Where-Object { $_.kind -eq 'plane-item' -and $_.status -eq 'queued' }).Count -eq 0)

  # D: the owner stops u1 (Needs you); the build's next item goes instead
  SetSt $u1 'Needs you'
  $null = RunDispatch
  $stop1 = @(Stopped)
  $ib = Info $b1
  Check "dispatch: build next item started by the build chain" ($ib.State -eq 'Approved' -and $ib.Labels -contains 'planner' -and
    $ib.Comments -match 'vault-loop: started by the build chain: next item of News Bulletin')
  SetSt $u1 'Proposed'; SetSt $b1 'Done'
  $null = RunDispatch
  Check "dispatch: stopped id never started; cleared when owner moves it to Proposed" ($stop1 -contains $u1.id -and $ib.State -eq 'Approved' -and
    (Stopped) -notcontains $u1.id -and (Info $u1).State -eq 'Approved' -and (Info $u1).Comments -match 'started by the planner: why Urgent fix')

  # E/F: should and nice wait unless autoStart is widened (the build is not approved meanwhile)
  SetSt $u1 'Done'; SetSt $bp 'Proposed'
  PutPlan @($m1, $l1)
  $before = StartedCount
  $null = RunDispatch
  Check "dispatch: should/nice not started by default" ((StartedCount) -eq $before -and (Info $m1).State -eq 'Proposed' -and (Info $l1).State -eq 'Proposed')
  Set-Config '2026-12-05T12:00:00' @('error', 'urgent', 'core', 'build', 'should')
  $null = RunDispatch
  Check "dispatch: autoStart widened -> should started" ((Info $m1).State -eq 'Approved' -and (Info $l1).State -eq 'Proposed')
  SetSt $m1 'Done'

  # G: the build (Build plan Medium) goes after urgent work and before medium work
  SetSt $bp 'In review'
  $u2 = NewItem 'ALP' 'Urgent two' 'Proposed' 'urgent'
  $m2 = NewItem 'ALP' 'Should two' 'Proposed' 'medium'
  PutPlan @($u2, $m2)
  $null = RunDispatch
  $firstU2 = (Info $u2).State
  SetSt $u2 'Done'
  $null = RunDispatch
  Check "dispatch: build next item before medium items, after urgent" ($firstU2 -eq 'Approved' -and (Info $b2).State -eq 'Approved' -and (Info $m2).State -eq 'Proposed')

  # H: the owner raises the Build plan to High: the build goes before core work
  SetSt $b2 'Done'
  Api PATCH "/projects/$($nb.id)/issues/$($bp.id)/" @{ priority = 'high' } | Out-Null
  $k2 = NewItem 'ALP' 'Core two' 'Proposed' 'high'
  PutPlan @($k2, $m2)
  $null = RunDispatch
  Check "dispatch: Build plan raised to High -> before core" ((Info $b3).State -eq 'Approved' -and (Info $k2).State -eq 'Proposed')

  # A finished build's project is an ordinary system; a running build's no-Module item still waits.
  SetSt $b3 'Done'
  $gp = @((Proj 'GAM').issues | Where-Object name -eq 'Build plan: Gamma')[0]
  SetSt $gp 'Done'
  $gInc = NewItem 'GAM' 'Gamma outage' 'Proposed' 'medium' @('incident')
  PutPlan @($loose, $gInc)
  $null = RunDispatch
  $i = Info $gInc
  Check "dispatch: incident in a project whose Build plan is Done starts" ($i.State -eq 'Approved' -and $i.Comments -match 'started by the planner: why Gamma outage')
  $i = Info $loose
  Check "dispatch: no-Module item in a project whose Build plan is In review never starts" ((Info $bp).State -eq 'In review' -and $i.State -eq 'Proposed' -and $i.Comments -notmatch 'started by')

  # The item started last (Gamma outage) is still Approved: its webhook may be lost. The wait
  # is logged, and after 30 minutes one "Planner waiting" alert is sent (once per item).
  $logToday = Join-Path $cfgDir "logs\$((Get-Date).ToString('yyyy-MM-dd')).log"
  $null = RunDispatch
  Check "dispatch: the wait for the last start is logged" ((StateJson).lastDispatch -eq $gInc.id -and
    (Get-Content -Raw $logToday) -match 'waiting for GAM-\d+, started earlier, to be taken')
  $s = StateJson; $s.lastDispatchAt = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - 1700; PutState $s
  $null = RunDispatch
  Check "dispatch: no waiting alert before 30 minutes" ((Alerts 'Planner waiting').Count -eq 0)
  $s = StateJson; $s.lastDispatchAt = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - 1900; PutState $s
  $null = RunDispatch
  $null = RunDispatch
  $gKey = "GAM-$($gInc.sequence_id)"
  Check "dispatch: waiting over 30 minutes -> one 'Planner waiting' alert" (@(Alerts "Planner waiting: $gKey is still Approved").Count -eq 1)

  # An idle run (empty queue, no plan due, nothing to start) reads Plane a bounded number of
  # times: per run Get-Builds = 1 project list + 2 per registry project (labels, issues) +
  # per build 2 (states, modules) + 1 per module; the index = 1 project list + 3 per registry
  # project (states, labels, issues). Here: 4 registry projects, 2 builds (NB, GAM), 3 modules.
  $r0 = (Invoke-RestMethod "$($plane.Url)/_count").requests
  $null = RunDispatch
  $reqs = (Invoke-RestMethod "$($plane.Url)/_count").requests - $r0
  $bound = (1 + 2 * 4 + 2 * 2 + 3) + (1 + 3 * 4)
  Check "dispatch: an idle run reads Plane at most $bound times (it did $reqs)" ($reqs -gt 0 -and $reqs -le $bound)
  # Blocked (capped): the dispatcher reads no items at all, only the builds to complete.
  $s = StateJson; $n = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds(); $s.codingStarts = @($n, $n, $n); PutState $s
  $r0 = (Invoke-RestMethod "$($plane.Url)/_count").requests
  $null = RunDispatch
  $reqs = (Invoke-RestMethod "$($plane.Url)/_count").requests - $r0
  Check "dispatch: a capped run skips the item index ($reqs reads)" ($reqs -le (1 + 2 * 4 + 2 * 2 + 3))
  $s = StateJson; $s.codingStarts = @(); PutState $s

  # Review Focus 1: Plane says Needs you when the dispatcher re-reads the item -> nothing changes.
  $script:touched = 0
  function Find-PlaneItem([string]$id) { @{ proj = @{ id = 'p' }; item = @{ id = $id; labels = @() }; key = 'X-1'; state = 'Needs you' } }
  function Set-ItemState { $script:touched++ }
  function Add-ItemComment { $script:touched++ }
  function Invoke-Plane { $script:touched++ }
  function Log([string]$m) { }
  $r = Start-DispatchItem @{ id = 'i-1'; key = 'X-1'; comment = 'vault-loop: started by the planner: x' }
  Check "dispatch: item moved to Needs you just before -> skipped" ($r -eq $false -and $script:touched -eq 0)

  # A peek answer without both counts blocks the start (fail closed).
  $script:codedThisRun = $false
  function Get-CodingBlock { $null }
  function Invoke-Queue([string]$what, $body) { [pscustomobject]@{ queued = 0 } }
  $pb = try { Get-DispatchBlock } catch { "error: $($_.Exception.Message)" }
  Check "dispatch: a malformed peek answer blocks" ("$pb" -match 'peek')
  function Invoke-Queue([string]$what, $body) { [pscustomobject]@{ queued = 'x'; running = 0 } }
  $pb = try { Get-DispatchBlock } catch { "error: $($_.Exception.Message)" }
  Check "dispatch: a peek answer with a non-number blocks" ("$pb" -match 'peek')
  function Invoke-Queue([string]$what, $body) { [pscustomobject]@{ queued = 0; running = 0 } }
  $pb = try { Get-DispatchBlock } catch { "error: $($_.Exception.Message)" }
  Check "dispatch: a well-formed empty peek doesn't block" ($null -eq $pb)

  # Get-Build failed for NB (so Get-Builds dropped it): the index still marks NB a build
  # project, and nothing in it starts; the ordinary ALP item still does.
  $pNB = [pscustomobject]@{ id = 'p-nb'; identifier = 'NB' }; $pA = [pscustomobject]@{ id = 'p-alp'; identifier = 'ALP' }
  $ixF = @{
    'nb-bp' = @{ proj = $pNB; item = [pscustomobject]@{ id = 'nb-bp'; name = 'Build plan: News Bulletin'; priority = 'medium'; sequence_id = 1 }; state = 'In review'; labels = @('build-plan') }
    'nb-loose' = @{ proj = $pNB; item = [pscustomobject]@{ id = 'nb-loose'; name = 'Loose idea'; priority = 'urgent'; sequence_id = 9 }; state = 'Proposed'; labels = @() }
    'nb-step' = @{ proj = $pNB; item = [pscustomobject]@{ id = 'nb-step'; name = 'Build step'; priority = 'high'; sequence_id = 2 }; state = 'Proposed'; labels = @('incident') }
    'alp-x' = @{ proj = $pA; item = [pscustomobject]@{ id = 'alp-x'; name = 'Alpha fix'; priority = 'urgent'; sequence_id = 3 }; state = 'Proposed'; labels = @() }
  }
  $planF = [pscustomobject]@{ order = @(
    [pscustomobject]@{ id = 'nb-loose'; start = $true; reason = 'r' }, [pscustomobject]@{ id = 'nb-step'; start = $true; reason = 'r' },
    [pscustomobject]@{ id = 'alp-x'; start = $true; reason = 'r' }) }
  $cf = @(Get-DispatchCandidates $planF @() @{ stopped = @() } $ixF)
  Check "dispatch: Get-Build failed for a build project -> nothing in it starts (fail closed)" ($cf.Count -eq 1 -and $cf[0].id -eq 'alp-x')
} finally {
  foreach ($f in $plane, $n8n) { Stop-Process -Id $f.Proc.Id -Force -ErrorAction SilentlyContinue }
  Remove-Item Env:\FAKE_DOCKER_ROOT, Env:\FAKE_PLANDAY -ErrorAction SilentlyContinue
  Remove-Item -Recurse -Force $dir -ErrorAction SilentlyContinue
}
Write-Host "planner: $pass passed, $fail failed"
exit $fail
