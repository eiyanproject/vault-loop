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

# --- The dispatcher (design sections 3, 5 and 6; no AI) -------------------------------------
# Every worker run, after the job loop: retry pending auto-merges, finish completed builds,
# remember the items the owner stopped, then start at most one item by moving it to Approved
# (Plane's webhook queues its job; the dispatcher never runs coding itself).

$PriorityRank = @{ urgent = 0; high = 1; medium = 2; low = 3; none = 4 }
$GateName = 'Deploy + Release gate'

# config autoStart: which kinds of item may start on their own.
function Get-AutoStart() {
  if ($cfg.PSObject.Properties.Name -contains 'autoStart' -and $null -ne $cfg.autoStart) { return @($cfg.autoStart | ForEach-Object { "$_".ToLower() }) }
  return @('error', 'urgent', 'core', 'build')
}

# The autoStart kinds of an ordinary item: an incident is an error; then its priority.
function Get-StartKinds([string]$priority, [string[]]$labels) {
  $k = @()
  if (@($labels) -contains 'incident') { $k += 'error' }
  switch ($priority) { 'urgent' { $k += 'urgent' } 'high' { $k += 'core' } 'medium' { $k += 'should' } 'low' { $k += 'nice' } }
  return $k
}

function Get-PriorityRank([string]$p) { if ($PriorityRank.ContainsKey($p)) { $PriorityRank[$p] } else { 4 } }

# Every item in every project, read now: id -> @{ proj; item; state; labels }.
function Get-ItemIndex() {
  $ix = @{}
  foreach ($p in @(Get-All '/projects/')) {
    $sn = Get-StateNames $p
    $ln = @{}; foreach ($l in @(Get-All "/projects/$($p.id)/labels/")) { $ln["$($l.id)"] = "$($l.name)" }
    foreach ($i in @(Get-All "/projects/$($p.id)/issues/")) {
      $ix["$($i.id)"] = @{ proj = $p; item = $i; state = $sn["$($i.state)"]
                           labels = @(@($i.labels) | ForEach-Object { $ln["$(if ($_ -is [string]) { $_ } else { $_.id })"] } | Where-Object { $_ }) }
    }
  }
  return $ix
}

# state.stopped from what Plane shows now. Who moved an item can't be told reliably, so every
# item in Needs you counts as stopped (decision items and the Gate start there by design and
# are left out); an id leaves the list when its item is Proposed, Approved or Done again.
function Update-Stopped($ix) {
  $s = Get-State
  $old = @($s.stopped | Where-Object { $_ } | ForEach-Object { "$_" })
  $list = [System.Collections.Generic.List[string]]::new()
  foreach ($x in $old) { if (-not $list.Contains($x)) { $list.Add($x) } }
  foreach ($id in $ix.Keys) {
    $e = $ix[$id]
    if ($e.state -eq 'Needs you') {
      if (@($e.labels) -notcontains 'decision' -and "$($e.item.name)" -ne $GateName -and -not $list.Contains($id)) { $list.Add($id) }
    } elseif ($e.state -in 'Proposed', 'Approved', 'Done') { [void]$list.Remove($id) }
  }
  $new = @($list)
  if (($old -join ',') -ne ($new -join ',')) { $s.stopped = $new; Save-State $s }
  return $new
}

# The candidates in the order they would start: plan.json's startable items in the planner's
# order, with each build's next item (Get-BuildNext) placed by its Build plan's priority after
# every candidate of higher priority (so before core work when the Build plan is High).
# Items of build projects (a Build plan not Done, read from $ix) come only from the chain: an
# item with no Module waits for the owner.
# Each: @{ id; key; kind = planner|build; rank; comment }. The item is re-read before starting.
function Get-DispatchCandidates($plan, $builds, $state, $ix = $null) {
  if ($null -eq $ix) { $ix = Get-ItemIndex }
  $allow = @(Get-AutoStart)
  $stopped = @($state.stopped | Where-Object { $_ } | ForEach-Object { "$_" })
  # Build projects from the index, not from $builds: a project whose Get-Build failed is
  # still a build project (fail closed: nothing in it starts this run). A project counts
  # while its Build plan is not Done; after that it is an ordinary system.
  $buildProj = @{}
  foreach ($e in $ix.Values) {
    if (@($e.labels) -contains 'build-plan' -and $e.state -ne 'Done') { $buildProj["$($e.proj.id)"] = $true }
  }
  $out = [System.Collections.Generic.List[object]]::new()
  $seen = @{}
  foreach ($o in @($plan.order | Where-Object { $null -ne $_ })) {
    $id = "$($o.id)"
    if ($o.start -ne $true -or $seen.ContainsKey($id)) { continue }
    $e = $ix[$id]
    if (-not $e -or $buildProj.ContainsKey("$($e.proj.id)")) { continue }
    if ($e.state -ne 'Proposed' -or $stopped -contains $id) { continue }
    if (@($e.labels | Where-Object { $_ -in 'build-plan', 'decision' }).Count -or "$($e.item.name)" -eq $GateName) { continue }
    if (-not @(Get-StartKinds "$($e.item.priority)" $e.labels | Where-Object { $allow -contains $_ }).Count) { continue }
    $seen[$id] = $true
    $out.Add(@{ id = $id; key = "$($e.proj.identifier)-$($e.item.sequence_id)"; kind = 'planner'; rank = (Get-PriorityRank "$($e.item.priority)")
                comment = "vault-loop: started by the planner: $($o.reason)" })
  }
  if ($allow -contains 'build') {
    foreach ($b in @($builds)) {
      $n = $null
      try { $n = Get-BuildNext $b ([string[]]$stopped) } catch { Log "  (dispatch: could not read the chain of $($b.Proj.identifier): $($_.Exception.Message))" }
      if (-not $n) { continue }
      $e = $ix["$($n.id)"]
      if (-not $e -or $e.state -ne 'Proposed') { continue }   # Approved: it has started already
      $c = @{ id = "$($n.id)"; key = "$($b.Proj.identifier)-$($n.sequence_id)"; kind = 'build'; rank = (Get-PriorityRank "$($b.Plan.priority)")
              comment = "vault-loop: started by the build chain: next item of $("$($b.Plan.name)" -replace '^Build plan:\s*', '')" }
      # After every higher-priority candidate, and after builds of the same priority already placed.
      $at = 0
      for ($k = 0; $k -lt $out.Count; $k++) {
        if ($out[$k].rank -lt $c.rank -or ($out[$k].kind -eq 'build' -and $out[$k].rank -le $c.rank)) { $at = $k + 1 }
      }
      $out.Insert($at, $c)
    }
  }
  return @($out)
}

# Starts one candidate: re-reads it from Plane and starts it only if it is still Proposed.
# Approved and label planner (the item's other labels kept) in one change, then the comment.
function Start-DispatchItem($c) {
  $f = Find-PlaneItem "$($c.id)"
  if (-not $f -or $f.state -ne 'Proposed') {
    Log "  dispatch: $($c.key) is $(if ($f) { "'$($f.state)'" } else { 'gone' }) now, not Proposed: skipped"
    return $false
  }
  $approved = @(Get-All "/projects/$($f.proj.id)/states/") | Where-Object { $_.name -eq 'Approved' } | Select-Object -First 1
  if (-not $approved) { Log "  dispatch: $($f.key)'s project has no Approved state: skipped"; return $false }
  $body = @{ state = $approved.id }
  $pl = @(Get-All "/projects/$($f.proj.id)/labels/") | Where-Object { $_.name -eq 'planner' } | Select-Object -First 1
  if ($pl) {
    $body.labels = @(@(@($f.item.labels) | Where-Object { $_ } | ForEach-Object { if ($_ -is [string]) { $_ } else { "$($_.id)" } }) + "$($pl.id)" | Select-Object -Unique)
  } else { Log "  (dispatch: $($f.proj.identifier) has no planner label)" }
  Invoke-Plane PATCH "/projects/$($f.proj.id)/issues/$($f.item.id)/" $body | Out-Null
  $s = Get-State; $s.lastDispatch = "$($f.item.id)"; Save-State $s
  try { Add-ItemComment $f.proj $f.item $c.comment } catch { Log "  (could not comment on $($f.key): $($_.Exception.Message))" }
  Log "  dispatch: started $($f.key) ($($c.kind)): $($c.comment -replace '^vault-loop:\s*', '')"
  return $true
}

# Why nothing may start this run, or $null.
function Get-DispatchBlock($ix) {
  if ($script:codedThisRun) { return 'a coding job ran this run' }
  $block = Get-CodingBlock
  if ($block) { return $block }
  $q = Invoke-Queue 'peek' @{ kinds = @('plane-item') }
  if ([int]$q.queued + [int]$q.running -gt 0) { return "a coding job is queued or running ($([int]$q.queued) queued, $([int]$q.running) running)" }
  # The item started last must have left Approved (its job was taken) before another starts,
  # so a lost webhook can't let starts pile up past the cap.
  $last = "$((Get-State).lastDispatch)"
  if ($last -and $ix.ContainsKey($last) -and $ix[$last].state -eq 'Approved') {
    return "waiting for $($ix[$last].proj.identifier)-$($ix[$last].item.sequence_id), started earlier, to be taken"
  }
  return $null
}

# The four steps; each is wrapped, so one failure doesn't stop the others. Returns the alerts.
function Invoke-Dispatch() {
  $alerts = @()
  # 1. auto-merges whose checks were still running (Invoke-Merge times them out and clears them)
  try {
    $pm = (Get-State).pendingMerges
    foreach ($id in @(if ($pm) { @($pm.Keys) })) {
      if ($script:mergeTried -and $script:mergeTried.ContainsKey("$id")) { continue }
      try {
        $r = Invoke-Merge @{ ref = "$id" } -Auto
        Log "  pending merge ${id}: $($r.status): $($r.detail)"
        if ($r.alert) { $alerts += , $r.alert }
      } catch { Log "  (pending merge $id failed: $($_.Exception.Message))" }
    }
  } catch { Log "  (dispatch: pending merges failed: $($_.Exception.Message))" }
  # 2. builds whose items and Gate are all Done
  try { foreach ($a in @(Complete-Builds)) { $alerts += , $a } } catch { Log "  (dispatch: completing builds failed: $($_.Exception.Message))" }
  # 3. the owner's stops
  $ix = $null
  try { $ix = Get-ItemIndex; $null = Update-Stopped $ix } catch { Log "  (dispatch: reading the items failed, so nothing starts: $($_.Exception.Message))"; $ix = $null }
  # 4. at most one start
  if ($null -ne $ix) {
    try {
      $why = Get-DispatchBlock $ix
      if ($why) { Write-Host "Nothing started: $why." }   # not logged: it would repeat every 2 minutes
      else {
        $pp = Join-Path $ConfigDir 'plan.json'
        $plan = $null
        if (Test-Path $pp) { try { $plan = Get-Content -Raw $pp | ConvertFrom-Json } catch { Log "  (dispatch: plan.json unreadable: $($_.Exception.Message))" } }
        if (-not $plan) { $plan = [pscustomobject]@{ order = @() } }
        $started = $false
        foreach ($c in @(Get-DispatchCandidates $plan @(Get-Builds) (Get-State) $ix)) { if (Start-DispatchItem $c) { $started = $true; break } }
        if (-not $started) { Write-Host 'Nothing to start.' }
      }
    } catch { Log "  (dispatch: starting an item failed: $($_.Exception.Message))" }
  }
  return $alerts
}
