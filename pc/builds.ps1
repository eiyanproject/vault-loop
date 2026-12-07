# Phase 5 builds (docs/superpowers/specs/2026-11-30-p5-builds-and-planner-design.md).
# Dot-sourced by worker.ps1; uses its $cfg, Invoke-Agent, Update-Note, Get-State ...
#
# The plan step: a ready idea note for one system not in the registry becomes a
# Plane roadmap. One container with the Claude token only reads the note (and the
# plan vault named by its plan:) and writes /job/roadmap.json; the worker checks it
# and creates the project, Modules, Build plan, decisions and the Deploy + Release gate
# with the bot's Plane token. The roadmap's items go into the note under "## Tickets";
# each becomes an item in its Module when the owner ticks it (Add-BuildLineItem).

$MaxRoadmapItems = 60

# $null when the roadmap (from roadmap.json) can be created, else why not.
function Test-Roadmap($rm, [string]$ownIdent = '') {
  if (-not $rm -or $rm -isnot [psobject]) { return 'roadmap.json is not a JSON object' }
  $text = { param($o, [string]$k) $o -and ($o.PSObject.Properties.Name -contains $k) -and "$($o.$k)".Trim() -ne '' }
  $list = { param($o, [string]$k) $o -and ($o.PSObject.Properties.Name -contains $k) -and ($null -eq $o.$k -or $o.$k -is [array]) }
  if (-not (& $text $rm 'name')) { return 'it has no name' }
  # The name goes into the registry's markdown table.
  if ("$($rm.name)" -match '[|\r\n]' -or "$($rm.name)".Length -gt 80) { return 'its name must be one line of at most 80 characters, without |' }
  if ("$($rm.identifier)" -cnotmatch '^[A-Z][A-Z0-9]{1,9}$') { return "identifier '$($rm.identifier)' must be 2-10 capital letters and digits, starting with a letter" }
  if ("$($rm.repo)" -notmatch '^[\w.-]+/[\w.-]+$') { return "repo '$($rm.repo)' is not owner/name" }
  if ("$($rm.visibility)" -notin 'public', 'private') { return "visibility '$($rm.visibility)' must be public or private" }
  $mods = @($rm.modules | Where-Object { $null -ne $_ })
  if (-not $mods.Count) { return 'it has no modules' }
  $total = 0
  for ($m = 0; $m -lt $mods.Count; $m++) {
    $mod = $mods[$m]; $n = $m + 1
    foreach ($k in 'name', 'goal') { if (-not (& $text $mod $k)) { return "module $n has no $k" } }
    $items = @($mod.items | Where-Object { $null -ne $_ })
    if (-not $items.Count) { return "module $n has no items" }
    for ($i = 0; $i -lt $items.Count; $i++) {
      foreach ($k in 'name', 'description') { if (-not (& $text $items[$i] $k)) { return "module $n item $($i + 1) has no $k" } }
      if (-not (& $list $items[$i] 'requirements')) { return "module $n item $($i + 1) has no requirements list" }
    }
    $total += $items.Count
  }
  if ($total -gt $MaxRoadmapItems) { return "$total items (at most $MaxRoadmapItems)" }
  if ($rm.PSObject.Properties.Name -contains 'decisions' -and $null -ne $rm.decisions -and $rm.decisions -isnot [array]) { return 'decisions is not a list' }
  $d = 0
  foreach ($dec in @($rm.decisions | Where-Object { $null -ne $_ })) {
    $d++
    if (-not (& $text $dec 'name')) { return "decision $d has no name" }
    $b = 0
    if (-not [int]::TryParse("$($dec.blocks_module)", [ref]$b) -or $b -lt 1 -or $b -gt $mods.Count) {
      return "decision $d blocks module '$($dec.blocks_module)', not a module number (1-$($mods.Count))"
    }
  }
  if (-not (& $list $rm 'not_covered')) { return 'it has no not_covered list' }
  if ("$($rm.identifier)" -ne $ownIdent -and (@(Get-All '/projects/') | Where-Object { $_.identifier -eq $rm.identifier })) { return "identifier $($rm.identifier) is already taken in Plane" }
  return $null
}

# A note's markdown (frontmatter dropped) as simple HTML paragraphs.
function ConvertTo-HtmlParas([string]$md) {
  $md = $md -replace "`r", ''
  if ($md -match '(?s)\A---\n.*?\n---\n') { $md = $md.Substring($Matches[0].Length) }
  return ((($md.Trim()) -split "`n\s*`n") | Where-Object { $_.Trim() } |
    ForEach-Object { '<p>' + ((ConvertTo-Html $_.Trim()) -replace "`n", '<br>') + '</p>' }) -join ''
}

# $planned: the registry row of a planned system (no repo, its Plane project has no Build
# plan): the roadmap goes into that project, under its identifier, and no row is added.
function Invoke-PlanBuild([string]$ref, $note, [string]$full, $planned = $null) {
  $base = [System.IO.Path]::GetFileNameWithoutExtension($ref)
  $system = "$(@($note.Fm['systems'])[0])"
  $needsYou = {
    param([string]$why, [string]$status)
    Update-Note $full $note @{ status = 'open' } "needs you: $why"
    return @{ status = $(if ($status) { $status } else { 'done' }); detail = "${ref}: needs you - $why"
              alert = @{ title = "Needs you: $base"; msg = "$why ($ref)"; priority = 'high'; tags = 'raising_hand' } }
  }
  # The id becomes a job folder name and a registry cell.
  if ($system -notmatch '^[A-Za-z0-9._-]+$') { return & $needsYou "the system id '$system' may only use letters, digits, ., _ and -" }

  # The plan vault: a folder next to the inbox vault, like the registry's Vault column.
  $planName = "$($note.Fm['plan'])".Trim()
  # A planned system's own vault (the registry's Vault column) is its plan vault by default.
  if (-not $planName -and $planned -and $planned.Vault) { $planName = "$($planned.Vault)" }
  $planDir = $null
  if ($planName) {
    if ($planName -match '(^|[\\/])\.\.([\\/]|$)' -or [System.IO.Path]::IsPathRooted($planName)) { return & $needsYou "plan folder $planName must be a folder next to the inbox vault" }
    $planDir = Join-Path $vaultsRoot $planName
    if (-not (Test-Path -LiteralPath $planDir -PathType Container)) { return & $needsYou "plan folder $planName not found" }
  }

  # A plan whose Plane part stopped part-way is saved; setting the note ready again
  # continues it with the same roadmap: no second Claude run, no cap.
  $resumePath = Join-Path $ConfigDir "builds\$system.json"
  $saved = if (Test-Path -LiteralPath $resumePath) { try { Get-Content -Raw -LiteralPath $resumePath | ConvertFrom-Json } catch { $null } } else { $null }
  if ($saved -and "$($saved.ref)" -eq $ref -and $saved.roadmap) {
    $standards = if ($cfg.standards -and (Test-Path -LiteralPath $cfg.standards -PathType Container)) { $cfg.standards } else { $null }
    Log "  ${ref}: continuing the saved plan for $system in Plane"
    return New-BuildInPlane $ref $note $full $system $planName $saved.roadmap "$($saved.session)" $null $resumePath $standards $needsYou
  }
  $ownIdent = if ($planned) { "$($planned.Identifier)" } else { '' }

  # A plan is a coding job: the daily cap, a usage-limit pause and one per run apply.
  # Waiting leaves the note ready, so the next scan tries again.
  $block =if ($script:codedThisRun) { 'one coding job per run' } else { Get-CodingBlock }
  if ($block) { return @{ status = 'done'; detail = "${ref}: new system plan waits: $block" } }
  $claudeToken = Get-Secret 'claude-token' $null
  if (-not $claudeToken) { throw "no claude-token in $ConfigDir - run worker.ps1 -Install ... -Apply (it asks for it)" }
  $s = Get-State
  $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
  $s.codingStarts = @(@($s.codingStarts | Where-Object { [long]$_ -ge $now - 7 * 86400 }) + $now)
  Save-State $s
  $script:codedThisRun = $true

  $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
  $jobDir = Join-Path $jobsDir "plan-$system-$stamp"
  $sessDir = Join-Path $sessionsDir "plan-$system-$stamp"
  New-Item -ItemType Directory -Force -Path $jobDir, $sessDir | Out-Null
  try {
    Copy-Item -LiteralPath $full (Join-Path $jobDir 'idea.md')
    $standards = if ($cfg.standards -and (Test-Path -LiteralPath $cfg.standards -PathType Container)) { $cfg.standards } else { $null }
    $reg = @(Read-Registry $registryPath)
    $owner = @($reg | ForEach-Object { $_.Repos } | ForEach-Object { ($_ -split '/')[0] } | Group-Object | Sort-Object Count -Descending | Select-Object -First 1 -ExpandProperty Name)
    $repoRule = if ($note.Fm['repo']) { "``$($note.Fm['repo'])`` (the note's repo:)" }
                elseif ($owner) { "the one the plan names, else ``$($owner[0])/$system``" } else { "the one the plan names, else ``<owner>/$system``" }
    $visRule = if ($note.Fm['visibility']) { "``$($note.Fm['visibility'])`` (the note's visibility:)" } else { '`private`, unless the plan says public' }
    $stdText = if ($standards) {
      $lists = @(Get-Checklists $standards | ForEach-Object { "- /standards/$_" })
      @"
# Standards

The owner's requirements vault is mounted read-only at /standards: Requirements.md (each requirement
with an ID, a priority, when it applies and what counts as evidence), Systems/ (graded checks) and
these checklists:
$($lists -join "`n")

- Work out which requirements apply to this system, from their "applies" rules and the plan.
- The roadmap must cover every applicable **Core** requirement. Give each item the IDs it satisfies
  in its "requirements" list. A Core requirement no item covers becomes an item, or a decision when
  the owner must choose (for example where backups go).
- What code can't deliver (deployment, monitoring registration in another repo, the Access hostname)
  is prepared in this repo (scripts, /healthz, runbook); the worker adds a last "Deploy + Release gate"
  item for the owner, so do not add one yourself.
- List any applicable requirement the roadmap leaves out in "not_covered", with why.
"@
    } else { "# Standards`n`nNo standards vault is configured: leave every ""requirements"" list and ""not_covered"" empty.`n" }

    Write-Utf8 (Join-Path $jobDir 'prompt.md') @"
You are the vault-loop planner, working unattended. Nobody will answer questions during this run.

# The idea

/job/idea.md is the owner's idea note for a new system, ``$system``. $(if ($planDir) { "Its plan vault is mounted read-only at /vault: read Roadmap.md first, then the other notes. They are the source of the roadmap." } else { 'There is no plan vault: plan from the idea note alone.' })

# What to write

Write /job/roadmap.json and nothing else:

``````json
{ "name": "News Bulletin", "identifier": "NB", "summary": "what the system is and does, 2-4 sentences",
  "repo": "owner/name", "visibility": "private",
  "modules": [ { "name": "Phase 1 - one keyword, one source", "goal": "what works when this module is done",
                 "items": [ { "name": "short imperative title", "description": "what to build, enough for one pull request",
                              "acceptance": ["a check that shows it works"], "requirements": ["OBS-01"] } ] } ],
  "decisions": [ { "name": "Pick the name", "question": "...", "options": ["..."], "blocks_module": 1 } ],
  "not_covered": [ { "id": "BAK-01", "why": "..." } ] }
``````

- name: the system's name. identifier: $(if ($ownIdent) { "``$ownIdent`` (its Plane project exists already)." } else { '2-10 capital letters and digits, starting with a letter, short.' })
- repo: $repoRule. visibility: $visRule.
- modules: in build order; each module a phase that leaves something working. Items in order; each one
  pull request's worth of work. At most $MaxRoadmapItems items in all.
- decisions: only what the owner must choose; blocks_module is the number (1 = first) of the first
  module that can't start until it is answered.

$stdText
# Rules

1. Do not write code or touch anything outside /job.
2. Never print or write a secret or the contents of an environment variable.
3. If the idea is too unclear to plan, write no roadmap.json; write /job/result.md starting with the line
   "NEEDS YOU:" followed by your question.
"@

    $mounts = @("${jobDir}:/job", "${sessDir}:/home/node/.claude")
    if ($planDir) { $mounts += "${planDir}:/vault:ro" }
    if ($standards) { $mounts += "${standards}:/standards:ro" }
    $c = Invoke-Agent 'plan' $mounts @{ CLAUDE_CODE_OAUTH_TOKEN = $claudeToken } @'
cd /job
# 60 minutes at most: n8n marks a job failed after 2 hours without a report
timeout 60m claude -p "$(cat /job/prompt.md)" --output-format json --dangerously-skip-permissions > /job/claude.json
echo $? > /job/claude.exit
exit 0
'@
    if ($c.Code -ne 0) { throw "plan step failed to start (exit $($c.Code)): $("$($c.Out)".Trim())" }
    $cjPath = Join-Path $jobDir 'claude.json'
    $cj = if (Test-Path $cjPath) { try { Get-Content -Raw $cjPath | ConvertFrom-Json } catch { $null } } else { $null }
    $sid = if ($cj) { $cj.session_id } else { '' }
    $claudeText = if ($cj) { "$($cj.result) $($cj.errors -join ' ')" } else { '' }
    if (-not $cj -or $cj.is_error) {
      if ($claudeText -match '(?i)limit') {
        $until = Get-ResetTime $claudeText
        $s = Get-State; $s.pausedUntil = ([DateTimeOffset]$until).ToUnixTimeSeconds(); Save-State $s
        $msg = "Claude's usage limit was hit; coding paused until $($until.ToString('yyyy-MM-dd HH:mm')), then the plan is retried"
        Update-Note $full $note @{} "plan for $system waits: $msg"
        return @{ status = 'failed'; detail = "${ref}: $msg"; claude = $cj
                  alert = @{ title = 'Coding paused: usage limit'; msg = $msg; priority = 'default'; tags = 'hourglass' } }
      }
      $err = if ($cj) { $claudeText.Trim() } else { 'no result from claude' }
      return & $needsYou "the plan run failed: $err (session $sid)" 'failed'
    }
    $resPath = Join-Path $jobDir 'result.md'
    $result = if (Test-Path $resPath) { (Get-Content -Raw $resPath).Trim() } else { '' }
    if ($result -match '^NEEDS YOU:') { return & $needsYou "the planner asks: $(($result -replace '^NEEDS YOU:\s*', ''))" }
    $rmPath = Join-Path $jobDir 'roadmap.json'
    $rm = if (Test-Path $rmPath) { try { Get-Content -Raw $rmPath | ConvertFrom-Json } catch { $null } } else { $null }
    if (-not $rm) { return & $needsYou "the plan run wrote no usable roadmap.json (session $sid)" }
    $ownId = $null
    if ($ownIdent) {
      # A planned system keeps its project: its identifier wins over the planner's.
      if ($rm -is [psobject]) { $rm | Add-Member -NotePropertyName identifier -NotePropertyValue $ownIdent -Force }
      $ownId = "$((Get-Project $ownIdent).id)"
    }
    $why = Test-Roadmap $rm $ownIdent
    if ($why) { return & $needsYou "the roadmap is not usable: $why (session $sid)" }

    # --- create it in Plane. The roadmap is saved first: if Plane stops part-way, what
    # exists is kept and setting the note ready again continues from there.
    New-Item -ItemType Directory -Force -Path (Split-Path $resumePath) | Out-Null
    Write-Utf8 $resumePath (@{ ref = $ref; session = $sid; roadmap = $rm; projectId = $ownId } | ConvertTo-Json -Depth 12)
    return New-BuildInPlane $ref $note $full $system $planName $rm $sid $cj $resumePath $standards $needsYou
  } finally {
    foreach ($fn in 'prompt.md', 'claude.json', 'roadmap.json', 'result.md') { $p = Join-Path $jobDir $fn; if (Test-Path $p) { Copy-Item $p $sessDir -Force } }
    Remove-Item -Recurse -Force $jobDir -ErrorAction SilentlyContinue
  }
}

# Creates a checked roadmap in Plane: the project, Modules (empty), Build plan, decisions
# and the Deploy + Release gate, and writes the items into the note as ticket lines. Every step first looks for what an earlier, stopped
# attempt made (items by external id, Modules by name, links by membership), so running
# it again continues where it stopped and never duplicates. $resumePath holds the saved
# roadmap and, once made, the project id; it is removed when everything exists.
function New-BuildInPlane([string]$ref, $note, [string]$full, [string]$system, [string]$planName, $rm, [string]$sid, $cj,
                          [string]$resumePath, $standards, [scriptblock]$needsYou) {
  $base = [System.IO.Path]::GetFileNameWithoutExtension($ref)
  $ident = "$($rm.identifier)"
  $saved = try { Get-Content -Raw -LiteralPath $resumePath | ConvertFrom-Json } catch { $null }
  $pid_ = if ($saved) { "$($saved.projectId)" } else { '' }
  $at = 'creating the project'
  try {
    $proj = if ($pid_) { @(Get-All '/projects/') | Where-Object { "$($_.id)" -eq $pid_ } | Select-Object -First 1 } else { $null }
    if (-not $proj) {
      $projName = (("$($rm.name)" -replace '[&+,:;$^}{*=?@#|''<>.()%!\-]', ' ') -replace '\s+', ' ').Trim()
      $proj = Invoke-Plane POST '/projects/' @{ name = $projName; identifier = $ident } -Allow 403, 409
      if ($proj.PSObject.Properties.Name -contains 'HttpAllowed') {
        if ($proj.HttpAllowed -eq 409) {
          # Not ours: the saved roadmap can't be used; a fresh plan picks another identifier.
          Remove-Item -LiteralPath $resumePath -Force -ErrorAction SilentlyContinue
          return & $needsYou "identifier $ident was taken in Plane meanwhile"
        }
        # Not setup-plane.ps1: a registry row would make the retry a normal item, not a roadmap.
        $bot = try { "$((Get-Me).display_name)" } catch { '' }
        if (-not $bot) { $bot = 'the bot account' }
        return & $needsYou ("Plane refused to create project $ident (HTTP 403): make $bot a workspace Admin in Plane " +
          "(Workspace settings -> Members), then set this note back to ready - it continues with the same plan, no new Claude run")
      }
      $pid_ = "$($proj.id)"
      Write-Utf8 $resumePath (@{ ref = $ref; session = $sid; roadmap = $rm; projectId = $pid_ } | ConvertTo-Json -Depth 12)
    }
    $script:projects = $null
    $at = 'setting up the project'
    # Plane makes the creator a project member; make sure, since only members may add items.
    $me = Get-Me
    if (-not (@(Get-All "/projects/$pid_/project-members/") | Where-Object { $_.id -eq $me.id })) {
      Invoke-Plane POST "/projects/$pid_/project-members/" @{ member = $me.id; role = 15 } | Out-Null
    }
    Initialize-LoopProject $pid_ | Out-Null
    # A project made before its plan (a planned system) may have Modules switched off.
    if ($proj.PSObject.Properties.Name -contains 'module_view' -and -not $proj.module_view) {
      Invoke-Plane PATCH "/projects/$pid_/" @{ module_view = $true } | Out-Null
    }
    $states = @{}; foreach ($x in @(Get-All "/projects/$pid_/states/")) { $states[$x.name] = $x.id }
    $labels = @{}; foreach ($x in @(Get-All "/projects/$pid_/labels/")) { $labels[$x.name] = $x.id }
    $url = { param($seq) "$($cfg.planeWebUrl)/$($cfg.workspace)/browse/$ident-$seq/" }
    # What an earlier attempt made: items by external id, Modules by name.
    $have = @{}
    foreach ($x in @(Get-All "/projects/$pid_/issues/")) {
      if ($x.external_source -and $x.external_id) { $have["$($x.external_source)|$($x.external_id)"] = $x }
    }
    $haveMods = @{}; foreach ($x in @(Get-All "/projects/$pid_/modules/")) { if (-not $haveMods.ContainsKey("$($x.name)")) { $haveMods["$($x.name)"] = $x } }
    $made = 0
    # Build items carry source vault-loop-build, so nothing reads them as linked to a ticket note.
    $item = {
      param([string]$src, [string]$ext, [string]$name, [string]$html, [string]$state, [string[]]$labelNames, [string]$priority, [string]$parent)
      $old = $have["$src|$ext"]
      if ($old) { return $old }
      $b = @{ name = $name; description_html = $html; state = $states[$state]; labels = @($labelNames | ForEach-Object { $labels[$_] } | Where-Object { $_ })
              priority = $(if ($priority) { $priority } else { 'none' }); external_source = $src; external_id = $ext }
      $own = Get-OwnerAssignees $pid_ $state; if ($own) { $b.assignees = $own }
      if ($parent) { $b.parent = $parent }   # a sub-issue of the Build plan
      $r = Invoke-Plane POST "/projects/$pid_/issues/" $b
      $have["$src|$ext"] = $r; $script:madeNow++
      return $r
    }
    $link = {
      param($modId, [string[]]$ids)
      $in = @(Get-All "/projects/$pid_/modules/$modId/module-issues/" | ForEach-Object { "$($_.id)" })
      $add = @($ids | Where-Object { $in -notcontains $_ })
      if ($add.Count) { Invoke-Plane POST "/projects/$pid_/modules/$modId/module-issues/" @{ issues = $add } | Out-Null }
    }
    $h = { param([string]$t) ConvertTo-Html $t }
    $script:madeNow = 0

    # The Build plan first, so it is <IDENT>-1; its full description once the rest exists.
    $at = 'adding the Build plan'
    # The idea note's priority: (urgent/core/should/nice), else Medium. The chain's items take it.
    $bpPrio = if ($note -and $note.Fm -and $Priority["$($note.Fm['priority'])"]) { $Priority["$($note.Fm['priority'])"] } else { 'medium' }
    $bp = & $item 'vault-loop' "$ref#$system" "Build plan: $($rm.name)" "<p>$(& $h $rm.summary)</p>" 'Proposed' @('build-plan') $bpPrio
    $bpKey = "$ident-$($bp.sequence_id)"

    # The Modules, empty: the roadmap's items go into the note's "## Tickets" list, and each
    # becomes an item in its Module only when the owner ticks it (Add-BuildLineItem).
    $mods = @($rm.modules | Where-Object { $null -ne $_ })
    $modIds = @()
    $nItems = 0
    for ($m = 0; $m -lt $mods.Count; $m++) {
      $mod = $mods[$m]
      $at = "adding module $($m + 1) of $($mods.Count)"
      $pm = $haveMods["$($mod.name)"]
      if (-not $pm) { $pm = Invoke-Plane POST "/projects/$pid_/modules/" (New-ModuleBody $pid_ $mod); $haveMods["$($mod.name)"] = $pm }
      $modIds += $pm.id
      $nItems += @($mod.items | Where-Object { $null -ne $_ }).Count
    }

    $at = 'adding the decisions'
    $decKeys = @()
    $d = 0
    foreach ($dec in @($rm.decisions | Where-Object { $null -ne $_ })) {
      $d++
      $html = "<p>$(& $h $dec.question)</p>"
      $opts = @($dec.options | Where-Object { "$_".Trim() })
      if ($opts.Count) { $html += '<p>Options:</p><ul>' + (($opts | ForEach-Object { "<li>$(& $h $_)</li>" }) -join '') + '</ul>' }
      $html += "<p>Blocks module: $([int]$dec.blocks_module)</p><p>Answer in a comment, then move this item to Approved. If it isn't needed, move it to Done.</p>"
      $r = & $item 'vault-loop-build' "$ident/d$d" "$($dec.name)" $html 'Needs you' @('decision') $null "$($bp.id)"
      $decKeys += "$ident-$($r.sequence_id) $($dec.name) (blocks module $([int]$dec.blocks_module))"
    }

    $at = 'adding the Deploy + Release gate'
    $gateFile = if ($standards) { Join-Path $standards 'Release gate.md' } else { $null }
    $gateHtml = if ($gateFile -and (Test-Path -LiteralPath $gateFile)) { ConvertTo-HtmlParas ([System.IO.File]::ReadAllText($gateFile)) }
                else { '<p>Release gate: deploy the system, then check its backups and a tested restore, monitoring and alerts, and its hostname before moving this item to Done.</p>' }
    $gate = & $item 'vault-loop-build' "$ident/gate" 'Deploy + Release gate' ('<p>Yours, never coded: deploy the system, go through this checklist, then move this item to Done.</p>' + $gateHtml) 'Needs you' @('release-gate') $null "$($bp.id)"
    & $link $modIds[-1] @("$($gate.id)")
    $gateKey = "$ident-$($gate.sequence_id)"

    $at = 'writing the Build plan'
    $order = for ($m = 0; $m -lt $mods.Count; $m++) {
      "<p>Module $($m + 1): $(& $h $mods[$m].name) - $(& $h $mods[$m].goal)</p><ul>" +
        ((@($mods[$m].items | Where-Object { $null -ne $_ }) | ForEach-Object { "<li>$(& $h $_.name)</li>" }) -join '') + '</ul>'
    }
    $nc = @($rm.not_covered | Where-Object { $null -ne $_ })
    $bpHtml = "<p>$(& $h $rm.summary)</p>" +
      "<p>Repo: $(& $h $rm.repo) ($(& $h $rm.visibility))</p>" +
      "<h3>Order</h3><p>Each item is a line under ## Tickets in the note $(& $h $ref): tick a line to make it a ticket here, in its Module.</p>" +
      "$($order -join '')<p>Last: $gateKey Deploy + Release gate (yours: deploy, tick the gate, move it to Done).</p>" +
      '<h3>Decisions</h3>' + $(if ($decKeys.Count) { '<p>Answer each in a comment, then move it to Approved; move one that isn''t needed to Done.</p><ul>' + (($decKeys | ForEach-Object { "<li>$(& $h $_)</li>" }) -join '') + '</ul>' } else { '<p>None.</p>' }) +
      '<h3>Not covered</h3>' + $(if ($nc.Count) { '<ul>' + (($nc | ForEach-Object { "<li>$(& $h "$($_.id): $($_.why)")</li>" }) -join '') + '</ul>' } else { '<p>None.</p>' }) +
      '<h3>To approve</h3><p>Move this item to Approved to start the build; comment <code>auto-merge</code> to let PRs merge themselves.</p>' +
      "<p>From the inbox vault: <code>$(& $h $ref)</code></p>"
    Invoke-Plane PATCH "/projects/$pid_/issues/$($bp.id)/" @{ description_html = $bpHtml } | Out-Null

    $at = 'adding the registry row'
    if (-not @(Read-Registry $registryPath | Where-Object { $_.System -eq $system }).Count) {
      Add-RegistryRow $registryPath @{ System = $system; Name = "$($rm.name)"; 'Plane project' = "``$ident``"; Repo = '-'
                                       Vault = $(if ($planName) { $planName } else { '-' }) }
    }
    # The roadmap stays on the PC: a ticked line needs its item's text and Module.
    $at = 'saving the roadmap'
    Write-Utf8 (Get-RoadmapPath $system) (@{ ref = $ref; identifier = $ident; roadmap = $rm } | ConvertTo-Json -Depth 12)
    Remove-Item -LiteralPath $resumePath -Force -ErrorAction SilentlyContinue
    $bpUrl = & $url $bp.sequence_id
    $how = if ($saved) { 'continued after the earlier stop' } else { "session $sid" }
    Add-RoadmapLines $note $mods
    Update-Note $full $note @{ status = 'queued'; plane = "[$bpKey]" } "plan ready in Plane: [$bpKey]($bpUrl) - tick the roadmap lines under ## Tickets to make them tickets, review the Build plan, then move it to Approved ($how)"
    return @{ status = 'done'; detail = "${ref}: plan ready as $bpKey ($nItems roadmap lines in $($mods.Count) modules, $($decKeys.Count) decisions; $how)"; claude = $cj
              alert = @{ title = "Plan ready: $($rm.name)"; msg = "$nItems roadmap lines in the note to tick, $($mods.Count) modules, $($decKeys.Count) decisions - review the Build plan"
                         priority = 'default'; tags = 'clipboard'; click = $bpUrl } }
  } catch {
    $err = "$($_.Exception.Message)"
    if ($err.Length -gt 1500) { $err = $err.Substring(0, 1500) + '...' }
    # Open, not ready: a retry waits for you. What exists stays; the instruction comes
    # before the error, which the Loop line may cut short.
    $what = "creating $ident in Plane stopped while $at"
    try { Update-Note $full $note @{ status = 'open' } "needs you: $what; what was made is kept - set this note to ready to continue where it stopped (same plan, no new Claude run). Error: $err" }
    catch { Log "  (could not update ${ref}: $($_.Exception.Message))" }
    return @{ status = 'failed'; detail = "${ref}: $what ($($script:madeNow) items added this time): $err"
              alert = @{ title = "Plan stopped: $base"; msg = "$what; set the note to ready to continue. $err"; priority = 'high'; tags = 'x' } }
  }
}

# --- The roadmap as ticket lines in the note -----------------------------------------------

# Where a made build's roadmap is kept (builds\<system>.roadmap.json).
function Get-RoadmapPath([string]$system) {
  $d = Join-Path $ConfigDir 'builds'
  New-Item -ItemType Directory -Force -Path $d | Out-Null
  return Join-Path $d "$system.roadmap.json"
}

# A roadmap item's Plane description.
function Get-BuildItemHtml($it, $mod) {
  $html = "<p>$(ConvertTo-Html "$($it.description)")</p>"
  $acc = @($it.acceptance | Where-Object { "$_".Trim() })
  if ($acc.Count) { $html += '<p>Acceptance:</p><ul>' + (($acc | ForEach-Object { "<li>$(ConvertTo-Html "$_")</li>" }) -join '') + '</ul>' }
  $req = @($it.requirements | Where-Object { "$_".Trim() })
  if ($req.Count) { $html += "<p>Requirements: $(ConvertTo-Html ($req -join ', '))</p>" }
  return $html + "<p>Module goal: $(ConvertTo-Html "$($mod.goal)")</p>"
}

# Writes the roadmap into $note's lines (saved by the caller's Update-Note) under
# "## Tickets": a "### Module n: name" heading per Module and "- [ ] item %%m<n>/i<n>%%" per
# item, all unticked. Into the note's own Tickets section if it has one, else a new one
# before "## Loop". Lines already there (an earlier, stopped attempt) are not added again.
function Add-RoadmapLines($note, $mods) {
  $lines = $note.Lines
  $body = $lines | Select-Object -Skip ($note.FmEnd + 1)
  if (@($body | Where-Object { $_ -match '%%\s*m\d+/i\d+\s*%%' }).Count) { return }
  $add = @()
  for ($m = 0; $m -lt $mods.Count; $m++) {
    $add += ''; $add += "### Module $($m + 1): $($mods[$m].name)"; $add += ''
    $its = @($mods[$m].items | Where-Object { $null -ne $_ })
    for ($i = 0; $i -lt $its.Count; $i++) { $add += "- [ ] $(("$($its[$i].name)" -replace '\s+', ' ').Trim()) %%m$($m + 1)/i$($i + 1)%%" }
  }
  $tAt = -1; $loopAt = -1
  for ($i = $note.FmEnd + 1; $i -lt $lines.Count; $i++) {
    if ($tAt -lt 0 -and $lines[$i] -match '^##\s+Tickets\s*$') { $tAt = $i }
    if ($loopAt -lt 0 -and $lines[$i] -match '^##\s+Loop\s*$') { $loopAt = $i }
  }
  if ($tAt -ge 0) {
    $end = $tAt + 1
    while ($end -lt $lines.Count -and $lines[$end] -notmatch '^##?\s') { $end++ }
    while ($end -gt $tAt + 1 -and $lines[$end - 1].Trim() -eq '') { $end-- }
  } else {
    $head = @('## Tickets', '', 'Tick a line to make it a ticket in Plane, in its Module. Untick does nothing once the ticket exists.')
    $end = if ($loopAt -ge 0) { $loopAt } else { $lines.Count }
    while ($end -gt $note.FmEnd + 1 -and $lines[$end - 1].Trim() -eq '') { $end-- }
    $add = @('') + $head + $add
  }
  if ($end -lt $lines.Count) { $add += '' }
  for ($k = $add.Count - 1; $k -ge 0; $k--) { $lines.Insert($end, $add[$k]) }
}

# A ticked roadmap line ("m<n>/i<n>"): the item in the build's project and Module, from the
# saved roadmap, or the one an earlier run made (same external id). Key, Url.
function Add-BuildLineItem($row, [string]$mi) {
  $rmPath = Get-RoadmapPath $row.System
  if (-not (Test-Path -LiteralPath $rmPath)) { throw "no saved roadmap for $($row.System) on this PC ($rmPath)" }
  $saved = Get-Content -Raw -LiteralPath $rmPath | ConvertFrom-Json
  if ($mi -notmatch '^m(\d+)/i(\d+)$') { throw "bad roadmap line id $mi" }
  $mods = @($saved.roadmap.modules | Where-Object { $null -ne $_ })
  $m = [int]$Matches[1]; $i = [int]$Matches[2]
  if ($m -lt 1 -or $m -gt $mods.Count) { throw "roadmap line ${mi}: no module $m" }
  $its = @($mods[$m - 1].items | Where-Object { $null -ne $_ })
  if ($i -lt 1 -or $i -gt $its.Count) { throw "roadmap line ${mi}: module $m has no item $i" }
  $mod = $mods[$m - 1]; $it = $its[$i - 1]
  $proj = Get-Project $row.Identifier
  if (-not $proj) { throw "Plane has no project $($row.Identifier) for $($row.System)" }
  $ext = "$($proj.identifier)/$mi"
  $state = (@(Get-All "/projects/$($proj.id)/states/") | Where-Object { $_.name -eq 'Proposed' } | Select-Object -First 1).id
  $b = @{ name = "$($it.name)"; description_html = (Get-BuildItemHtml $it $mod); state = $state
          priority = 'none'; external_source = 'vault-loop-build'; external_id = $ext }
  $own = Get-OwnerAssignees "$($proj.id)" 'Proposed'; if ($own) { $b.assignees = $own }
  # A sub-issue of the build's Build plan.
  $bp = Find-ExtItem $proj "$($saved.ref)#$($row.System)" 'vault-loop'
  if ($bp) { $b.parent = "$($bp.id)" }
  $r = Invoke-Plane POST "/projects/$($proj.id)/issues/" $b -Allow 409
  $fresh = -not ($r -and $r.PSObject.Properties.Name -contains 'HttpAllowed' -and $r.HttpAllowed -eq 409)
  if (-not $fresh) {
    # Made by an earlier run that stopped before writing the note back.
    $r = Invoke-Plane GET "/projects/$($proj.id)/issues/?external_id=$([uri]::EscapeDataString($ext))&external_source=vault-loop-build"
  }
  $pm = @(Get-All "/projects/$($proj.id)/modules/") | Where-Object { "$($_.name)" -eq "$($mod.name)" } | Select-Object -First 1
  if (-not $pm) { $pm = Invoke-Plane POST "/projects/$($proj.id)/modules/" (New-ModuleBody "$($proj.id)" $mod) }
  $in = @(Get-All "/projects/$($proj.id)/modules/$($pm.id)/module-issues/" | ForEach-Object { "$($_.id)" })
  if ($in -notcontains "$($r.id)") { Invoke-Plane POST "/projects/$($proj.id)/modules/$($pm.id)/module-issues/" @{ issues = @("$($r.id)") } | Out-Null }
  if ($fresh) { Add-BuildRelations $proj $r $m $i @($saved.roadmap.decisions | Where-Object { $null -ne $_ }) }
  $key = "$($proj.identifier)-$($r.sequence_id)"
  return [pscustomobject]@{ Key = $key; Url = "$($cfg.planeWebUrl)/$($cfg.workspace)/browse/$key/" }
}

# One item by its external id and source, or $null.
function Find-ExtItem($proj, [string]$ext, [string]$src) {
  $r = Invoke-Plane GET "/projects/$($proj.id)/issues/?external_id=$([uri]::EscapeDataString($ext))&external_source=$src" -Allow 404
  if (-not $r -or ($r.PSObject.Properties.Name -contains 'HttpAllowed')) { return $null }
  if ($r.PSObject.Properties.Name -contains 'results') { return @($r.results)[0] }
  return $r
}

# A new Module: its goal, status planned, the owner as lead (config "owner").
function New-ModuleBody([string]$projectId, $mod) {
  $b = @{ name = "$($mod.name)"; description = "$($mod.goal)"; status = 'planned' }
  $own = Get-OwnerAssignees $projectId 'Proposed'
  if ($own) { $b.lead = $own[0]; $b.members = $own }
  return $b
}

# Relations for a newly ticked build item (m, i), so Plane shows the build order:
# blocked by the nearest earlier ticked item, blocking the nearest later one, and blocked by
# each decision that blocks its Module. Shown in Plane only: the dispatcher keeps its own order.
# Never stops the ticket: a failure is logged.
function Add-BuildRelations($proj, $item, [int]$m, [int]$i, $decisions) {
  try {
    $pos = { param([string]$ext) if ($ext -match '/m(\d+)/i(\d+)$') { [int]$Matches[1] * 10000 + [int]$Matches[2] } else { -1 } }
    $me = $m * 10000 + $i
    $build = @(Get-All "/projects/$($proj.id)/issues/" | Where-Object { $_.external_source -eq 'vault-loop-build' -and "$($_.id)" -ne "$($item.id)" })
    $ranked = @($build | ForEach-Object { [pscustomobject]@{ Item = $_; Pos = (& $pos "$($_.external_id)") } } | Where-Object { $_.Pos -ge 0 })
    $before = $ranked | Where-Object { $_.Pos -lt $me } | Sort-Object Pos | Select-Object -Last 1
    $after = $ranked | Where-Object { $_.Pos -gt $me } | Sort-Object Pos | Select-Object -First 1
    $blockers = @()
    if ($before) { $blockers += "$($before.Item.id)" }
    for ($d = 0; $d -lt @($decisions).Count; $d++) {
      if ([int]$decisions[$d].blocks_module -ne $m) { continue }
      $dec = $build | Where-Object { "$($_.external_id)" -eq "$($proj.identifier)/d$($d + 1)" } | Select-Object -First 1
      if ($dec) { $blockers += "$($dec.id)" }
    }
    if ($blockers.Count) { Invoke-Plane POST "/projects/$($proj.id)/work-items/$($item.id)/relations/" @{ relation_type = 'blocked_by'; issues = $blockers } | Out-Null }
    if ($after) { Invoke-Plane POST "/projects/$($proj.id)/work-items/$($after.Item.id)/relations/" @{ relation_type = 'blocked_by'; issues = @("$($item.id)") } | Out-Null }
  } catch { Log "  (could not add the build order relations for $($proj.identifier)-$($item.sequence_id): $($_.Exception.Message))" }
}

# Each Module of a project: start and target dates from its items' dates, the owner as lead,
# and a status from its items: completed when every item is Done and every roadmap line of
# the Module has its item, in-progress once one has started (or is done), else planned. Only
# the build's own items count (not a Build plan linked to it); the Release gate counts only
# toward completed. Writes only what changed; never throws.
function Update-BuildModules($proj) {
  try {
    $mods = @(Get-All "/projects/$($proj.id)/modules/")
    if (-not $mods.Count) { return }
    $names = @{}; foreach ($s in @(Get-All "/projects/$($proj.id)/states/")) { $names["$($s.id)"] = "$($s.name)" }
    $row = @(Read-Registry $registryPath | Where-Object { $_.Identifier -eq $proj.identifier })[0]
    $rmMods = $null
    if ($row) { $rp = Get-RoadmapPath $row.System; if (Test-Path -LiteralPath $rp) { $rmMods = @((Get-Content -Raw -LiteralPath $rp | ConvertFrom-Json).roadmap.modules | Where-Object { $null -ne $_ }) } }
    $own = Get-OwnerAssignees "$($proj.id)" 'Proposed'
    foreach ($pm in $mods) {
      # Only the build's own items (roadmap items, the gate): not a Build plan or a ticket linked by hand.
      $its = @(Get-All "/projects/$($proj.id)/modules/$($pm.id)/module-issues/" | Where-Object { $_.external_source -eq 'vault-loop-build' })
      $work = @($its | Where-Object { "$($_.external_id)" -notmatch '/gate$' })
      $st = @($work | ForEach-Object { $names["$($_.state)"] })
      $want = $rmMods | Where-Object { "$($_.name)" -eq "$($pm.name)" } | Select-Object -First 1
      $allLines = -not $want -or $work.Count -ge @($want.items | Where-Object { $null -ne $_ }).Count
      $status = if ($its.Count -and @($its | Where-Object { $names["$($_.state)"] -ne 'Done' }).Count -eq 0 -and $allLines) { 'completed' }
                elseif (@($st | Where-Object { $_ -in 'Approved', 'Agent working', 'In review', 'Merge', 'Needs you', 'Done' }).Count) { 'in-progress' }
                else { 'planned' }
      $starts = @($its | ForEach-Object { "$($_.start_date)" } | Where-Object { $_ } | Sort-Object)
      $ends = @($its | ForEach-Object { "$($_.target_date)" } | Where-Object { $_ } | Sort-Object)
      $b = @{}
      if ("$($pm.status)" -ne $status) { $b.status = $status }
      if ($starts.Count -and "$($pm.start_date)" -ne $starts[0]) { $b.start_date = $starts[0] }
      if ($ends.Count -and "$($pm.target_date)" -ne $ends[-1]) { $b.target_date = $ends[-1] }
      if ($own -and -not $pm.lead) { $b.lead = $own[0] }
      if ($b.Count) { Invoke-Plane PATCH "/projects/$($proj.id)/modules/$($pm.id)/" $b | Out-Null }
    }
  } catch { Log "  (could not update $($proj.identifier)'s modules: $($_.Exception.Message))" }
}

# --- Approving the build (design section 2) ------------------------------------------------

# Label names on an item, resolved through the project's labels list.
function Get-ItemLabels($proj, $item) {
  $ids = @($item.labels | Where-Object { $_ })
  if (-not $ids.Count) { return @() }
  $byId = @{}; foreach ($l in @(Get-All "/projects/$($proj.id)/labels/")) { $byId["$($l.id)"] = "$($l.name)" }
  return @($ids | ForEach-Object { $byId["$(if ($_ -is [string]) { $_ } else { $_.id })"] } | Where-Object { $_ })
}

function ConvertFrom-BuildHtml([string]$h) {
  $t = $h -replace '(?i)<br\s*/?>', "`n" -replace '(?i)</p>|</li>|</h\d>', "`n" -replace '<[^>]+>', ''
  return [System.Net.WebUtility]::HtmlDecode($t)
}

# True when someone other than the bot commented exactly "auto-merge" on the Build plan:
# a comment whose plain text, or one of whose lines, is only auto-merge (any case), so
# "no auto-merge" or a sentence that mentions it doesn't count.
# Read from Plane every time, never cached.
function Get-AutoMerge($proj, $plan) {
  $me = (Get-Me).id
  foreach ($c in @(Get-All "/projects/$($proj.id)/issues/$($plan.id)/comments/")) {
    if ("$($c.created_by)" -eq "$me") { continue }
    $lines = @((ConvertFrom-BuildHtml "$($c.comment_html)") -split "`n" | ForEach-Object { $_.Trim() })
    if ($lines -contains 'auto-merge') { return $true }   # -contains ignores case
  }
  return $false
}

# The build in a project: its Build plan, Modules (in the order Plane lists them, or by
# created_at when every module has one), items per module by sequence_id, the decision
# items, the Release gate (the item labelled release-gate, also the last item of the last module), the
# auto-merge flag and the repo from the plan's "Repo:" line. $null without a build-plan item.
# Names and Groups map the project's state ids to their names and groups, read once here.
# -NoAutoMerge skips reading the Build plan's comments (AutoMerge is then $null).
function Get-Build($proj, [switch]$NoAutoMerge) {
  $labelName = @{}; foreach ($l in @(Get-All "/projects/$($proj.id)/labels/")) { $labelName["$($l.id)"] = "$($l.name)" }
  $issues = @(Get-All "/projects/$($proj.id)/issues/")
  $has = { param($i, [string]$n) @($i.labels | ForEach-Object { $labelName["$_"] }) -contains $n }
  $plan = @($issues | Where-Object { & $has $_ 'build-plan' } | Sort-Object { [int]$_.sequence_id })[0]
  if (-not $plan) { return $null }
  $byId = @{}; foreach ($i in $issues) { $byId["$($i.id)"] = $i }
  $mods = @(Get-All "/projects/$($proj.id)/modules/")
  if ($mods.Count -gt 1 -and -not @($mods | Where-Object { -not $_.created_at }).Count) { $mods = @($mods | Sort-Object { [datetime]$_.created_at }) }
  $modules = @(foreach ($m in $mods) {
    $items = @(Get-All "/projects/$($proj.id)/modules/$($m.id)/module-issues/" | ForEach-Object { $x = $byId["$($_.id)"]; if ($x) { $x } else { $_ } })
    # Roadmap order (/m<n>/i<n>), not creation order: lines may be ticked in any order.
    # Anything else in the Module (the Gate, items added by hand) after them, by sequence_id.
    $order = { if ("$($_.external_source)" -eq 'vault-loop-build' -and "$($_.external_id)" -match '/m\d+/i(\d+)$') { [int]$Matches[1] } else { 100000 + [int]$_.sequence_id } }
    @{ Id = $m.id; Name = "$($m.name)"; Goal = "$($m.description)"; Items = @($items | Sort-Object $order) }
  })
  $repo = ''
  if ((ConvertFrom-BuildHtml "$($plan.description_html)") -match '(?m)^\s*Repo:\s*([\w.-]+/[\w.-]+)\s*\((public|private)\)') { $repo = $Matches[1] }
  $names = @{}; $groups = @{}
  foreach ($s in @(Get-All "/projects/$($proj.id)/states/")) { $names["$($s.id)"] = "$($s.name)"; $groups["$($s.id)"] = "$($s.group)" }
  return [pscustomobject]@{
    Proj = $proj; Plan = $plan; Modules = $modules
    Decisions = @($issues | Where-Object { & $has $_ 'decision' } | Sort-Object { [int]$_.sequence_id })
    Gate = @($issues | Where-Object { & $has $_ 'release-gate' } | Sort-Object { [int]$_.sequence_id })[0]
    AutoMerge = $(if ($NoAutoMerge) { $null } else { Get-AutoMerge $proj $plan }); Repo = $repo
    Names = $names; Groups = $groups
  }
}

# True when a project holds a build-plan item (a cheaper check than Get-Build).
function Test-BuildProject($proj) {
  $id = @(Get-All "/projects/$($proj.id)/labels/" | Where-Object { $_.name -eq 'build-plan' } | ForEach-Object { "$($_.id)" })
  if (-not $id.Count) { return $false }
  return [bool](@(Get-All "/projects/$($proj.id)/issues/" | Where-Object { @($_.labels | ForEach-Object { "$_" }) -contains $id[0] }).Count)
}

# An Approved Build plan: create the repo (once), then In review. $f is Find-PlaneItem's result.
# The create-repo step holds the GitHub token only; "ours" is a bot comment on the Build plan.
function Invoke-BuildStart($job, $f) {
  $proj = $f.proj; $item = $f.item; $key = $f.key
  $needsYou = {
    param([string]$why, [string]$status)
    try { Set-ItemState $proj $item 'Needs you'; Add-ItemComment $proj $item "vault-loop: $why." }
    catch { Log "  (could not move $key to Needs you: $($_.Exception.Message))" }
    return @{ status = $(if ($status) { $status } else { 'done' }); detail = "${key}: needs you - $why"; outcome = 'needs-you'
              alert = @{ title = "Needs you: $key"; msg = $why; priority = 'high'; tags = 'raising_hand'; click = $f.url } }
  }
  try {
    $text = ConvertFrom-BuildHtml "$($item.description_html)"
    if ($text -notmatch '(?m)^\s*Repo:\s*([\w.-]+/[\w.-]+)\s*\((public|private)\)') { return & $needsYou "the Build plan has no 'Repo: owner/name (public|private)' line" }
    $repo = $Matches[1]; $vis = $Matches[2]
    $me = (Get-Me).id
    $ours = @(Get-All "/projects/$($proj.id)/issues/$($item.id)/comments/" | Where-Object {
      "$($_.created_by)" -eq "$me" -and (ConvertFrom-BuildHtml "$($_.comment_html)") -match "vault-loop: created repo $([regex]::Escape($repo))(\s|$)" }).Count -gt 0
    if (-not $ours) {
      $ghToken = Get-Secret 'github-token' 'gh auth token'
      if (-not $ghToken) { throw "no GitHub token: put one in $ConfigDir\github-token or sign in with gh" }
      # Exit 4: the repo already exists.
      $c = Invoke-Agent 'create-repo' @() @{ GH_TOKEN = $ghToken; REPO = $repo; VIS = $vis } @'
set -e
if gh repo view "$REPO" >/dev/null 2>&1; then echo "the repo $REPO already exists"; exit 4; fi
gh repo create "$REPO" --"$VIS" --add-readme
echo "created $REPO"
'@
      if ($c.Code -eq 4) { return & $needsYou "repo exists and this build didn't create it: pick another name or delete it ($repo). Change the Repo line, then move this item to Approved again" }
      if ($c.Code -ne 0) { throw "create-repo failed (exit $($c.Code)): $("$($c.Out)".Trim())" }
      Add-ItemComment $proj $item "vault-loop: created repo $repo"
    }
    $row = @(Read-Registry $registryPath) | Where-Object { $_.Identifier -eq $proj.identifier } | Select-Object -First 1
    if ($row) { Set-RegistryCell $registryPath $proj.identifier 'Repo' "``$repo``" | Out-Null }
    Set-ItemState $proj $item 'In review'
    $name = ("$($item.name)" -replace '^Build plan:\s*', '')
    return @{ status = 'done'; detail = "${key}: build started, repo $repo$(if ($ours) { ' (already created)' })"; outcome = 'build-started'
              alert = @{ title = "Build started: $name"; msg = "$repo is ready; the first Module is next"; priority = 'default'; tags = 'rocket'; click = $f.url } }
  } catch {
    $err = "$($_.Exception.Message)"
    if ($err.Length -gt 1500) { $err = $err.Substring(0, 1500) + '...' }
    return & $needsYou "starting the build failed: $err" 'failed'
  }
}

# --- Decision items (design section 4) -----------------------------------------------------

# The owner's latest comment on an item as plain text, '' when only the bot has commented.
# Latest = by created_at when every comment has one, else Plane's list order.
function Get-LatestOwnerComment($proj, $item) {
  $me = (Get-Me).id
  $cs = @(Get-All "/projects/$($proj.id)/issues/$($item.id)/comments/")
  if ($cs.Count -gt 1 -and -not @($cs | Where-Object { -not $_.created_at }).Count) { $cs = @($cs | Sort-Object { [datetime]$_.created_at }) }
  $own = @($cs | Where-Object { "$($_.created_by)" -ne "$me" })
  if (-not $own.Count) { return '' }
  return (ConvertFrom-BuildHtml "$($own[-1].comment_html)").Trim()
}

# An Approved decision item: the owner's latest comment is the answer. Done, no containers.
function Invoke-Decision($f) {
  $proj = $f.proj; $item = $f.item; $key = $f.key
  try {
    if (-not (Get-LatestOwnerComment $proj $item)) {
      Set-ItemState $proj $item 'Needs you'
      Add-ItemComment $proj $item 'vault-loop: answer in a comment first, then move this to Approved'
      return @{ status = 'done'; detail = "${key}: needs you - answer in a comment first"; outcome = 'needs-you'
                alert = @{ title = "Needs you: $key"; msg = 'answer in a comment first, then move this to Approved'; priority = 'high'; tags = 'raising_hand'; click = $f.url } }
    }
    Set-ItemState $proj $item 'Done'
    Add-ItemComment $proj $item 'vault-loop: answer recorded'
    return @{ status = 'done'; detail = "${key}: decision answered"; outcome = 'decision-answered' }
  } catch {
    $err = "$($_.Exception.Message)"
    if ($err.Length -gt 1500) { $err = $err.Substring(0, 1500) + '...' }
    return @{ status = 'failed'; detail = "${key}: recording the decision failed: $err" }
  }
}

# Answered decisions, for the module prompt: @{ Key; Question; Answer }. Only those the
# worker recorded (moved to Approved with an answer); one the owner moved straight to Done
# was not needed and is left out.
function Get-DecisionAnswers($build) {
  $doneId = (@(Get-All "/projects/$($build.Proj.id)/states/") | Where-Object { $_.name -eq 'Done' } | Select-Object -First 1).id
  $me = "$((Get-Me).id)"
  return @(foreach ($d in $build.Decisions) {
    if (-not $doneId -or "$($d.state)" -ne "$doneId") { continue }
    $cs = @(Get-All "/projects/$($build.Proj.id)/issues/$($d.id)/comments/")
    if (-not @($cs | Where-Object { "$($_.created_by)" -eq $me -and "$($_.comment_html)" -match 'vault-loop: answer recorded' }).Count) { continue }
    $q = (ConvertFrom-BuildHtml "$($d.description_html)") -split "`n" | Where-Object { $_ -notmatch '^\s*(Blocks module:|Answer in a comment)' }
    @{ Key = "$($build.Proj.identifier)-$($d.sequence_id)"; Question = (($q -join "`n") -replace "`n{3,}", "`n`n").Trim()
       Answer = (Get-LatestOwnerComment $build.Proj $d) }
  })
}

# --- Build items in the coding run (design section 3) --------------------------------------

$MaxProposedItems = 10

# The Module a build item is in, or $null (an item with no Module is an ordinary item).
function Get-BuildModule($build, $item) {
  if (-not $build) { return $null }
  return @($build.Modules | Where-Object { @($_.Items | ForEach-Object { "$($_.id)" }) -contains "$($item.id)" })[0]
}

# The prompt's build section: the Module's goal, the build's summary (the Build plan's
# first paragraph), every answered decision and the scope rule.
function Get-BuildPromptSection($build, $item) {
  $mod = Get-BuildModule $build $item
  $summary = ''
  if ("$($build.Plan.description_html)" -match '(?s)^\s*<p>(.*?)</p>') { $summary = (ConvertFrom-BuildHtml $Matches[1]).Trim() }
  $name = ("$($build.Plan.name)" -replace '^Build plan:\s*', '')
  $answers = @(Get-DecisionAnswers $build)
  $dec = if ($answers.Count) {
    ($answers | ForEach-Object { "- $($_.Key): $(($_.Question -replace "`n+", ' ').Trim())`n  The owner's answer: $(($_.Answer -replace "`n+", ' ').Trim())" }) -join "`n"
  } else { 'None answered yet.' }
  return @"
# The build

This item is part of the build of $name. $summary

## Its Module: $($mod.Name)

Goal: $($mod.Goal)

## Decisions the owner answered

$dec

## Scope

Do only this item. Anything else you think the build needs goes in /job/proposed.json as a JSON
list, [{"name": "short imperative title", "description": "what to build"}]; the worker adds those as
Proposed items for the owner. Do not build them now.
"@
}

# Items the coding run proposed: created in Proposed with no Module (the owner adds one to
# a Module to make it part of the build). At most $MaxProposedItems; returns the new keys.
function Add-ProposedItems($proj, [object[]]$list) {
  $state = (@(Get-All "/projects/$($proj.id)/states/") | Where-Object { $_.name -eq 'Proposed' } | Select-Object -First 1).id
  $keys = @()
  foreach ($p in @($list | Where-Object { $_ -is [System.Management.Automation.PSCustomObject] -and "$($_.name)".Trim() } | Select-Object -First $MaxProposedItems)) {
    $name = "$($p.name)".Trim()
    if ($name.Length -gt 200) { $name = $name.Substring(0, 200) }
    $b = @{ name = $name; description_html = "<p>$(ConvertTo-Html "$($p.description)")</p>"; state = $state; priority = 'none' }
    $own = Get-OwnerAssignees "$($proj.id)" 'Proposed'; if ($own) { $b.assignees = $own }
    $r = Invoke-Plane POST "/projects/$($proj.id)/issues/" $b
    $keys += "$($proj.identifier)-$($r.sequence_id)"
  }
  return $keys
}

# --- The chain and build completion (design section 3) -------------------------------------

# Every registry project's build (Get-Build), skipping projects without a Build plan. One broken
# project is logged and skipped, not fatal.
# Only the registry's projects are read: a build's project gets its registry row when its
# plan is made, so no build lives outside the registry.
function Get-Builds([switch]$NoAutoMerge) {
  $out = @()
  foreach ($p in @(Get-RegistryProjects)) {
    try { $b = Get-Build $p -NoAutoMerge:$NoAutoMerge; if ($b) { $out += $b } }
    catch { Log "  (could not read the build in $($p.identifier): $($_.Exception.Message))" }
  }
  return $out
}

# The Plane projects named in the registry (by identifier).
function Get-RegistryProjects() {
  $idents = @(Read-Registry $registryPath | ForEach-Object { $_.Identifier } | Where-Object { $_ })
  return @(Get-All '/projects/' | Where-Object { $idents -contains $_.identifier })
}

# State id -> name for a project.
function Get-StateNames($proj) {
  $n = @{}; foreach ($s in @(Get-All "/projects/$($proj.id)/states/")) { $n["$($s.id)"] = "$($s.name)" }
  return $n
}

# The build items in order across all Modules: no Gate, no decision.
function Get-ChainItems($build) {
  $skip = @($build.Gate.id) + @($build.Decisions | ForEach-Object { $_.id }) | Where-Object { $_ } | ForEach-Object { "$_" }
  return @($build.Modules | ForEach-Object { $_.Items } | Where-Object { $skip -notcontains "$($_.id)" })
}

# The one item the build may work on next, or $null. Returned only when:
#  - the Build plan is Approved or In review;
#  - no build item is in Needs you (the Gate and decisions are exempt) and none is in
#    Agent working / In review / Merge: one item at a time per build;
#  - the first build item that is not Done (in Module order, items by sequence_id) is
#    Proposed or Approved - an Approved one is returned too, so the dispatcher sees it has
#    started (it only approves Proposed ones); everything before it is Done by definition;
#  - every decision blocking its Module (blocks_module <= its number) is Done;
#  - its id is not in $stopped (items the owner stopped).
# The Gate, items with no Module and Cancelled items are never considered.
function Get-BuildNext($build, [string[]]$stopped = @()) {
  $names = $build.Names
  $st = { param($i) $names["$($i.state)"] }
  if ((& $st $build.Plan) -notin 'Approved', 'In review') { return $null }
  # Items in a Cancelled-group state are left out: the chain goes past them.
  $chain = @(Get-ChainItems $build | Where-Object { $build.Groups["$($_.state)"] -ne 'cancelled' })
  foreach ($i in $chain) { if ((& $st $i) -in 'Needs you', 'Agent working', 'In review', 'Merge') { return $null } }
  $next = $chain | Where-Object { (& $st $_) -ne 'Done' } | Select-Object -First 1
  if (-not $next -or (& $st $next) -notin 'Proposed', 'Approved') { return $null }
  if (@($stopped) -contains "$($next.id)") { return $null }
  $modNo = 0
  for ($m = 0; $m -lt $build.Modules.Count; $m++) {
    if (@($build.Modules[$m].Items | ForEach-Object { "$($_.id)" }) -contains "$($next.id)") { $modNo = $m + 1; break }
  }
  foreach ($d in $build.Decisions) {
    $b = 0
    if ((ConvertFrom-BuildHtml "$($d.description_html)") -match '(?m)^\s*Blocks module:\s*(\d+)' ) { $b = [int]$Matches[1] }
    if ($b -ge 1 -and $b -le $modNo -and (& $st $d) -ne 'Done') { return $null }
  }
  return $next
}

# Builds whose Module items are all Done or Cancelled, and the Gate Done: Build plan -> Done, a comment,
# the inbox note status done with a Loop line. Returns the alerts for the dispatcher.
# $builds: Get-Builds' result when the caller has it (one read per run), else read here.
function Complete-Builds($builds = $null) {
  $alerts = @()
  if ($null -eq $builds) { $builds = @(Get-Builds -NoAutoMerge) }
  foreach ($b in @($builds)) {
    try {
      $names = $b.Names
      if ($names["$($b.Plan.state)"] -notin 'Approved', 'In review') { continue }
      $all = @($b.Modules | ForEach-Object { $_.Items })
      # A Module item in a Cancelled-group state counts as done; the Gate (below) must be Done.
      if (-not $all.Count -or @($all | Where-Object { $names["$($_.state)"] -ne 'Done' -and $b.Groups["$($_.state)"] -ne 'cancelled' }).Count) { continue }
      # The Gate itself must exist and be Done, even if it is not (any longer) a Module item.
      if (-not $b.Gate -or $names["$($b.Gate.state)"] -ne 'Done') { continue }
      $ident = "$($b.Proj.identifier)"; $key = "$ident-$($b.Plan.sequence_id)"
      $name = ("$($b.Plan.name)" -replace '^Build plan:\s*', '')
      Set-ItemState $b.Proj $b.Plan 'Done'
      try { Add-ItemComment $b.Proj $b.Plan "vault-loop: build finished - every item and the Deploy + Release gate are Done." }
      catch { Log "  (could not comment on ${key}: $($_.Exception.Message))" }
      try { Update-TicketNote $b.Plan @{ status = 'done' } "build finished: $ident" $null }
      catch { Log "  (could not update the note of ${key}: $($_.Exception.Message))" }
      $alerts += @{ title = "Build finished: $name"; msg = "$ident is built and released; the Build plan is Done"; priority = 'default'; tags = 'tada'
                    click = "$($cfg.planeWebUrl)/$($cfg.workspace)/browse/$key/" }
    } catch { Log "  (could not complete the build in $($b.Proj.identifier): $($_.Exception.Message))" }
  }
  return $alerts
}
