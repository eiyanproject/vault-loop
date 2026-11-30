# The daily planner (docs/superpowers/specs/2026-11-30-p5-builds-and-planner-design.md,
# section 5). Dot-sourced by worker.ps1; uses its $cfg, Invoke-Agent, Get-State, Save-State,
# Send-Alert ...
#
# Once a day one Claude container (the Claude token only, nothing else secret) reads a
# snapshot of every open item and writes /job/plan.json, an order. The worker, with the
# bot's Plane token, dates the ranked items 3 a day, saves the order to plan.json in the
# config folder and alerts the summary. It counts against no cap.

$PlannerPerDay = 3

# "Now": the clock, or the hidden config key planNow (tests only).
function Get-PlanNow() {
  if ($cfg.planNow) { return [datetime]$cfg.planNow }
  return Get-Date
}

# True when the planner should run on its own: it is planHour (default 6) or later,
# today has no plan yet and did not fail already, and no usage-limit pause is on.
# A failed day is not retried by itself (yesterday's order stays in use); Run now can.
function Test-PlanDayDue([hashtable]$state, [datetime]$now) {
  $hour = if ($null -ne $cfg.planHour) { [int]$cfg.planHour } else { 6 }
  $today = $now.ToString('yyyy-MM-dd')
  if ($now.Hour -lt $hour) { return $false }
  if ("$($state.lastPlanDay)" -eq $today -or "$($state.lastPlanFailDay)" -eq $today) { return $false }
  if ($state.pausedUntil -and [long]$state.pausedUntil -gt ([DateTimeOffset]$now).ToUnixTimeSeconds()) { return $false }
  return $true
}

# What the planner reads: every open item (not Done or Cancelled) in the registry's
# projects and in build projects. $script:PlannerProjects maps item id -> Plane project,
# for dating the ranked items; it is not part of the snapshot.
function Get-PlannerSnapshot() {
  $now = Get-PlanNow
  $script:PlannerProjects = @{}
  $s = Get-State
  $midnight = ([DateTimeOffset]$now.Date).ToUnixTimeSeconds()
  $used = @($s.codingStarts | Where-Object { [long]$_ -ge $midnight }).Count
  $capLeft = [Math]::Max(0, $maxPerDay - $used)

  $builds = @(Get-Builds)
  $idents = @(Read-Registry $registryPath | ForEach-Object { $_.Identifier } | Where-Object { $_ })
  $buildOf = @{}; foreach ($b in $builds) { $buildOf["$($b.Proj.id)"] = $b }
  $projects = @(Get-All '/projects/' | Where-Object { $idents -contains $_.identifier -or $buildOf.ContainsKey("$($_.id)") })

  $items = @()
  foreach ($p in $projects) {
    $stateName = @{}; foreach ($x in @(Get-All "/projects/$($p.id)/states/")) { $stateName["$($x.id)"] = "$($x.name)" }
    $labelName = @{}; foreach ($x in @(Get-All "/projects/$($p.id)/labels/")) { $labelName["$($x.id)"] = "$($x.name)" }
    $b = $buildOf["$($p.id)"]
    $chain = if ($b) { @(Get-ChainItems $b | ForEach-Object { "$($_.id)" }) } else { @() }
    $bname = if ($b) { "$($b.Plan.name)" -replace '^Build plan:\s*', '' } else { $null }
    foreach ($i in @(Get-All "/projects/$($p.id)/issues/")) {
      $st = $stateName["$($i.state)"]
      if ($st -in 'Done', 'Cancelled') { continue }
      $age = 0
      if ($i.created_at) { try { $age = [int][Math]::Floor(($now - [datetime]$i.created_at).TotalDays) } catch { $age = 0 } }
      $pos = if ($b) { $k = [array]::IndexOf($chain, "$($i.id)"); if ($k -ge 0) { $k + 1 } else { $null } } else { $null }
      $note = $null
      if ("$($i.external_source)" -eq 'vault-loop' -and $i.external_id) {
        $ref = ("$($i.external_id)" -split '#')[0]
        $full = Join-Path $cfg.vault ($ref -replace '/', [System.IO.Path]::DirectorySeparatorChar)
        if (Test-Path -LiteralPath $full -PathType Leaf) { $note = (Get-Content -LiteralPath $full -TotalCount 40 -Encoding utf8) -join "`n" }
      }
      $script:PlannerProjects["$($i.id)"] = $p
      $items += @{ id = "$($i.id)"; key = "$($p.identifier)-$($i.sequence_id)"; project = "$($p.identifier)"; name = "$($i.name)"
                   state = $st; priority = "$($i.priority)"; labels = @($i.labels | ForEach-Object { $labelName["$_"] } | Where-Object { $_ })
                   ageDays = $age; build = $bname; position = $pos; note = $note }
    }
  }
  return @{ today = $now.ToString('yyyy-MM-dd'); capLeft = $capLeft; items = $items }
}

# One planner run. Never throws: a failure is returned as @{ status = 'failed'; ... } with
# yesterday's plan.json untouched and "Planner failed" alerted once a day.
function Invoke-PlanDay() {
  $now = Get-PlanNow
  $today = $now.ToString('yyyy-MM-dd')
  $jobDir = $null; $sessDir = $null
  try {
    $claudeToken = Get-Secret 'claude-token' $null
    if (-not $claudeToken) { throw "no claude-token in $ConfigDir - run worker.ps1 -Install ... -Apply (it asks for it)" }
    $snap = Get-PlannerSnapshot
    if (-not @($snap.items).Count) {
      $s = Get-State; $s.lastPlanDay = $today; Save-State $s
      return @{ status = 'done'; detail = 'plan-day: no open items to plan' }
    }
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $jobDir = Join-Path $jobsDir "plan-day-$stamp"
    $sessDir = Join-Path $sessionsDir "plan-day-$stamp"
    New-Item -ItemType Directory -Force -Path $jobDir, $sessDir | Out-Null
    Write-Utf8 (Join-Path $jobDir 'snapshot.json') ($snap | ConvertTo-Json -Depth 6)
    $standards = if ($cfg.standards -and (Test-Path -LiteralPath $cfg.standards -PathType Container)) { $cfg.standards } else { $null }
    $stdText = if ($standards) {
      "The owner's requirements vault is mounted read-only at /standards (Requirements.md, Systems/ with each system's last graded check, and checklists). A Core requirement failing on a live system makes its item more urgent."
    } else { 'No standards vault is configured.' }
    Write-Utf8 (Join-Path $jobDir 'prompt.md') @"
You are the vault-loop daily planner, working unattended. Nobody will answer questions during this run.

# What you have

/job/snapshot.json: today's date, capLeft (how many coding jobs may still start today) and items, every open work item across the owner's systems: id, key, project, name, state, priority, labels, ageDays, build and position (the build the item belongs to and its place in that build's chain, or null), and note (the first 40 lines of the ticket note it came from, or null). $stdText

# What to write

Write /job/plan.json and nothing else:

``````json
{ "order": [ { "id": "<item id from the snapshot>", "start": true, "reason": "error on a live system" } ],
  "summary": "three short lines for the phone" }
``````

- order: the items worth doing next, best first, at most about 30. Use ids from the snapshot only.
- start: true only for an item the worker may start now: it is in Proposed, it is not waiting on the owner (Needs you), and an earlier item in its build is not still open. At most capLeft items should have start true.
- Rank errors on live systems and urgent or core work first. Items in a build follow their position in it; a long build must not starve errors.
- reason: one short sentence.
- summary: three lines at most: what comes first and why.

# Rules

1. Do not write code or touch anything outside /job.
2. Never print or write a secret or the contents of an environment variable.
"@
    $mounts = @("${jobDir}:/job", "${sessDir}:/home/node/.claude")
    if ($standards) { $mounts += "${standards}:/standards:ro" }
    $c = Invoke-Agent 'plan-day' $mounts @{ CLAUDE_CODE_OAUTH_TOKEN = $claudeToken } @'
cd /job
# 20 minutes at most: it is one short ranking
timeout 20m claude -p "$(cat /job/prompt.md)" --output-format json --dangerously-skip-permissions > /job/claude.json
echo $? > /job/claude.exit
exit 0
'@
    if ($c.Code -ne 0) { throw "plan-day step failed to start (exit $($c.Code)): $("$($c.Out)".Trim())" }
    $cjPath = Join-Path $jobDir 'claude.json'
    $cj = if (Test-Path $cjPath) { try { Get-Content -Raw $cjPath | ConvertFrom-Json } catch { $null } } else { $null }
    if (-not $cj -or $cj.is_error) {
      $text = if ($cj) { "$($cj.result) $($cj.errors -join ' ')" } else { '' }
      if ($text -match '(?i)limit') {
        # Not a planner failure: wait out the pause, then Test-PlanDayDue allows it again.
        $until = Get-ResetTime $text
        $s = Get-State; $s.pausedUntil = ([DateTimeOffset]$until).ToUnixTimeSeconds(); Save-State $s
        $msg = "Claude's usage limit was hit; the daily plan waits until $($until.ToString('yyyy-MM-dd HH:mm'))"
        return @{ status = 'failed'; detail = "plan-day: $msg"
                  alert = @{ title = 'Coding paused: usage limit'; msg = $msg; priority = 'default'; tags = 'hourglass' } }
      }
      throw "the planner run failed: $(if ($cj) { $text.Trim() } else { 'no result from claude' })"
    }
    $pp = Join-Path $jobDir 'plan.json'
    $plan = if (Test-Path $pp) { try { Get-Content -Raw $pp | ConvertFrom-Json } catch { $null } } else { $null }
    if (-not $plan -or $plan -isnot [psobject] -or -not ($plan.PSObject.Properties.Name -contains 'order') -or ($null -ne $plan.order -and $plan.order -isnot [array])) {
      throw 'the planner wrote no usable plan.json'
    }
    # Only ids the snapshot has, each once; the rest are logged and ignored.
    $known = @{}; foreach ($i in $snap.items) { $known[$i.id] = $true }
    $seen = @{}; $order = @()
    foreach ($o in @($plan.order | Where-Object { $null -ne $_ })) {
      $id = "$($o.id)"
      if (-not $known.ContainsKey($id)) { Log "  (planner: ignored id $id, not an open item in the snapshot)"; continue }
      if ($seen.ContainsKey($id)) { continue }
      $seen[$id] = $true
      $order += @{ id = $id; start = ($o.start -eq $true); reason = "$($o.reason)".Trim() }
    }
    $summary = "$($plan.summary)".Trim()
    if (-not $summary) { $summary = "$($order.Count) items ranked." }

    # Dates: 3 a day from today, start and target the same day, so Plane's timeline shows the forecast.
    for ($k = 0; $k -lt $order.Count; $k++) {
      $day = $now.Date.AddDays([Math]::Floor($k / $PlannerPerDay)).ToString('yyyy-MM-dd')
      $p = $script:PlannerProjects[$order[$k].id]
      try { Invoke-Plane PATCH "/projects/$($p.id)/issues/$($order[$k].id)/" @{ start_date = $day; target_date = $day } | Out-Null }
      catch { Log "  (could not date $($p.identifier) item $($order[$k].id): $($_.Exception.Message))" }
    }
    Write-Utf8 (Join-Path $ConfigDir 'plan.json') (@{ date = $today; order = @($order); summary = $summary } | ConvertTo-Json -Depth 5)
    $s = Get-State; $s.lastPlanDay = $today; Save-State $s
    return @{ status = 'done'; detail = "plan-day: ranked $($order.Count) of $(@($snap.items).Count) open items"; claude = $cj
              alert = @{ title = "Today's plan"; msg = $summary; priority = 'default'; tags = 'calendar' } }
  } catch {
    $err = "$($_.Exception.Message)"
    if ($err.Length -gt 1500) { $err = $err.Substring(0, 1500) + '...' }
    Log "  (planner failed: $err)"
    $res = @{ status = 'failed'; detail = "plan-day: $err" }
    try {
      $s = Get-State
      # Once a day; yesterday's plan.json stays as it is.
      if ("$($s.lastPlanFailDay)" -ne $today) {
        $s.lastPlanFailDay = $today; Save-State $s
        $res.alert = @{ title = 'Planner failed'; msg = "$err (yesterday's order stays in use)"; priority = 'default'; tags = 'x' }
      }
    } catch { Log "  (could not record the planner failure: $($_.Exception.Message))" }
    return $res
  } finally {
    if ($jobDir) {
      foreach ($fn in 'prompt.md', 'claude.json', 'plan.json', 'snapshot.json') { $p = Join-Path $jobDir $fn; if ($sessDir -and (Test-Path $p)) { Copy-Item $p $sessDir -Force } }
      Remove-Item -Recurse -Force $jobDir -ErrorAction SilentlyContinue
    }
  }
}
