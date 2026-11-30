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
  function Set-Config([string]$planNow) {
    @{ n8nUrl = $n8n.Url; planeUrl = $plane.Url; planeWebUrl = 'https://plane.example.test'; workspace = 'ws'; vault = $vault
       registry = 'Systems.md'; docker = (Join-Path $root 'test\fake-docker.ps1'); maxCodingPerDay = 3; vaultsRoot = $dir
       ntfyUrl = "$($n8n.Url)/ntfy/topic"; planNow = $planNow; standards = $stdDir } |
      ConvertTo-Json | Set-Content -Path (Join-Path $cfgDir 'config.json') -Encoding utf8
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
  $s = StateJson; $s.pausedUntil = ([DateTimeOffset][datetime]'2026-12-03T07:00:00').ToUnixTimeSeconds() + 7200; PutState $s
  Enq 'plan-day' 'now2'
  $null = RunWorker $good
  $j2 = @(Jobs | Where-Object { $_.kind -eq 'plan-day' -and $_.ref -eq 'now2' })[0]
  Check "planner: usage-limit pause -> no run, the plan-day job stays queued" (@(PlanCalls).Count -eq 3 -and $j2.status -eq 'queued')
  # capped (not paused): the planner still runs, outside the cap
  $s = StateJson; $s.pausedUntil = 0; $n = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds(); $s.codingStarts = @($n, $n, $n); PutState $s
  $null = RunWorker $good
  Check "planner: cap reached -> still planned, not counted in the cap" (@(PlanCalls).Count -eq 5 -and @((StateJson).codingStarts).Count -eq 3 -and
    @(Jobs | Where-Object { $_.kind -eq 'plan-day' -and $_.ref -eq 'now2' })[0].status -eq 'done')
} finally {
  foreach ($f in $plane, $n8n) { Stop-Process -Id $f.Proc.Id -Force -ErrorAction SilentlyContinue }
  Remove-Item Env:\FAKE_DOCKER_ROOT, Env:\FAKE_PLANDAY -ErrorAction SilentlyContinue
  Remove-Item -Recurse -Force $dir -ErrorAction SilentlyContinue
}
Write-Host "planner: $pass passed, $fail failed"
exit $fail
