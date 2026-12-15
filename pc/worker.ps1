<#
.SYNOPSIS
  The vault-loop PC worker (Phase 3): takes jobs from n8n's queue and handles them.

.DESCRIPTION
  Started by Task Scheduler every 2 minutes; each run takes jobs until the queue
  is empty (or 20 jobs / ~100 s), then exits. Nothing stays running between runs.

  Jobs (docs/PHASE2.md):
    triage <note>  a note in the inbox vault. Unless its frontmatter says
                   status: ready, nothing happens. A ready note becomes one Plane
                   work item per system in systems: (state Proposed), and the note
                   gets status: queued, plane: [...] and a line under "## Loop".
                   No system, or one missing from the registry: nothing is
                   created; the note says why ("needs you") and goes back to open.
                   An idea for one system that doesn't exist yet runs the plan
                   step instead (pc\builds.ps1): its roadmap becomes a Plane
                   project, and the note points at the Build plan item; its
                   roadmap items are written into the note under "## Tickets".
                   A note with a "## Tickets" section: each ticked line
                   ("- [x] ...") becomes its own Plane item instead, and the
                   line gets a link to it. Once the note is queued (or
                   in-progress / in-review), ticking another line is enough.
    scan           triage every ready note in the ticket folders, and every
                   queued one with a ticked line that has no item yet.
    plane-item     an Approved Plane item: Claude Code makes the change in a
                   container and the worker opens a PR (never merges). At most
                   one per run, maxCodingPerDay a day (default 3), none while a
                   usage-limit pause lasts; those wait in the queue. docs/PHASE4.md

  Triage uses no AI; only plane-item jobs run Claude Code.

  After the jobs, the dispatcher (pc\planner.ps1) retries pending auto-merges, finishes
  completed builds, remembers items in Needs you, and may start one item (the planner's
  top startable one or a build's next item) by moving it to Approved, within the cap.

  Everything it keeps is in -ConfigDir (default ~\.vault-loop):
    config.json    n8n and Plane addresses, workspace, inbox vault path
    worker-token   n8n's worker token (from the n8n host's TOKEN_FILE)
    plane-token    the bot account's Plane API token
    claude-token   a 1-year Claude subscription token for coding runs (claude setup-token)
    github-token   optional; without it the worker uses `gh auth token`
    state.json     coding jobs started today, any usage-limit pause, and the
                   items you stopped (moved to Needs you while coding)
    sessions\      each coding run's Claude Code session and summary, 30 days
    logs\          one file per day, deleted after 14 days

.EXAMPLE
  pwsh -File pc\worker.ps1 -Install -N8nUrl http://<n8n-ip>:5678 -PlaneUrl http://<plane-ip> -PlaneWebUrl https://<plane-host> -Workspace <slug> -Vault '<inbox vault>'
  pwsh -File pc\worker.ps1 -Install ... -Apply      # writes config, asks for the two tokens, adds the scheduled task
  pwsh -File pc\worker.ps1                          # one run now (what the task does)
  pwsh -File pc\worker.ps1 -Uninstall -Apply        # removes the task and -ConfigDir
#>
[CmdletBinding(DefaultParameterSetName = 'Run')]
param(
  [string]$ConfigDir = (Join-Path $HOME '.vault-loop'),
  # Only tests should change this; it keeps them away from the real task.
  [string]$TaskName = 'vault-loop worker',

  [Parameter(ParameterSetName = 'Install', Mandatory)] [switch]$Install,
  [Parameter(ParameterSetName = 'Install', Mandatory)] [string]$N8nUrl,
  [Parameter(ParameterSetName = 'Install', Mandatory)] [string]$PlaneUrl,
  [Parameter(ParameterSetName = 'Install', Mandatory)] [string]$PlaneWebUrl,
  [Parameter(ParameterSetName = 'Install', Mandatory)] [string]$Workspace,
  [Parameter(ParameterSetName = 'Install', Mandatory)] [string]$Vault,
  [Parameter(ParameterSetName = 'Install')] [string]$Registry = 'Systems.md',
  [Parameter(ParameterSetName = 'Install')] [switch]$NoTask,
  # Optional: ntfy topic URL for phone alerts (asks for an ntfy token), and
  # VictoriaMetrics base URLs (one per store) for coding usage.
  [Parameter(ParameterSetName = 'Install')] [string]$NtfyUrl,
  [Parameter(ParameterSetName = 'Install')] [string[]]$MetricsUrl,
  # Optional: the requirements vault (Requirements.md, Systems/, checklists); mounted read-only
  # in the coding runs.
  [Parameter(ParameterSetName = 'Install')] [string]$Standards,

  [Parameter(ParameterSetName = 'Uninstall', Mandatory)] [switch]$Uninstall,

  [Parameter(ParameterSetName = 'Install')] [Parameter(ParameterSetName = 'Uninstall')] [switch]$Apply,

  [Parameter(ParameterSetName = 'Run')] [int]$MaxJobs = 20,
  [Parameter(ParameterSetName = 'Run')] [int]$MaxSeconds = 100
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'loop-common.ps1')
. (Join-Path $PSScriptRoot 'standards.ps1')
. (Join-Path $PSScriptRoot 'builds.ps1')
. (Join-Path $PSScriptRoot 'planner.ps1')

# The inbox vault's ticket folders (docs/PHASE1.md section 2). Same list as the n8n workflow.
$LoopFolders = @('Errors', 'Improvements', 'Housekeeping', 'Wishlist')
$Priority = @{ urgent = 'urgent'; core = 'high'; should = 'medium'; nice = 'low' }
$LabelFor = @{ error = 'incident'; improvement = 'change'; housekeeping = 'change'; idea = 'project' }
# A note with a "## Tickets" section is read again while it has one of these statuses,
# so ticking a line later makes its ticket without setting the note ready again.
$TicketStatuses = @('ready', 'queued', 'in-progress', 'in-review')
# Written after a ticked line once its item exists: "- [x] Add login → [NB-4](url)".
$Arrow = [string][char]0x2192

# --- Install / Uninstall ------------------------------------------------------------

function Write-Utf8([string]$path, [string]$text) {
  [System.IO.File]::WriteAllText($path, $text, [System.Text.UTF8Encoding]::new($false))
}

if ($Install) {
  $vaultFull = (Resolve-Path -LiteralPath $Vault).Path
  # Merge into an existing config.json, so settings added by hand (maxCodingPerDay,
  # image ...) survive a re-install; the parameters given here win.
  $cfgFile = Join-Path $ConfigDir 'config.json'
  $cfg = [ordered]@{}
  if (Test-Path $cfgFile) { (Get-Content -Raw $cfgFile | ConvertFrom-Json -AsHashtable).GetEnumerator() | ForEach-Object { $cfg[$_.Key] = $_.Value } }
  $cfg.n8nUrl = $N8nUrl.TrimEnd('/'); $cfg.planeUrl = $PlaneUrl.TrimEnd('/'); $cfg.planeWebUrl = $PlaneWebUrl.TrimEnd('/')
  $cfg.workspace = $Workspace; $cfg.vault = $vaultFull; $cfg.registry = $Registry
  if ($NtfyUrl) { $cfg.ntfyUrl = $NtfyUrl }
  if ($Standards) {
    if (-not (Test-Path -LiteralPath $Standards -PathType Container)) { throw "-Standards '$Standards' is not a folder" }
    $cfg.standards = (Resolve-Path -LiteralPath $Standards).Path
  }
  # Split here: through pwsh -File a comma list arrives as one string.
  if ($MetricsUrl) {
    $cfg.metricsUrls = @($MetricsUrl | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim().Trim("'", '"').TrimEnd('/') } | Where-Object { $_ })
  }
  $haveW = Test-Path (Join-Path $ConfigDir 'worker-token')
  $haveP = Test-Path (Join-Path $ConfigDir 'plane-token')
  $haveC = Test-Path (Join-Path $ConfigDir 'claude-token')
  $haveN = Test-Path (Join-Path $ConfigDir 'ntfy-token')
  Write-Host "Plan ($(if ($Apply) { 'APPLY' } else { 'plan only' }))"
  Write-Host "  folder        $ConfigDir  (config.json, logs\)"
  Write-Host "  config        $($cfg | ConvertTo-Json -Compress)"
  Write-Host "  worker-token  $(if ($haveW) { 'keep the one there' } else { 'ask for it (hidden)' })"
  Write-Host "  plane-token   $(if ($haveP) { 'keep the one there' } else { 'ask for it (hidden)' })"
  Write-Host "  claude-token  $(if ($haveC) { 'keep the one there' } else { 'ask for it (hidden; Enter to skip until Phase 4)' })"
  if ($cfg.ntfyUrl) { Write-Host "  ntfy-token    $(if ($haveN) { 'keep the one there' } else { 'ask for it (hidden; Enter to skip: no phone alerts)' })" }
  if (-not $NoTask) { Write-Host "  task          '$TaskName': every 2 minutes, hidden, one run at a time, as you" }
  if (-not $Apply) { Write-Host "`nNothing changed. Re-run with -Apply."; exit 0 }

  New-Item -ItemType Directory -Force -Path (Join-Path $ConfigDir 'logs') | Out-Null
  Write-Utf8 $cfgFile ($cfg | ConvertTo-Json)
  foreach ($t in @(@{ f = 'worker-token'; have = $haveW; q = "n8n worker token (contents of the n8n host's /root/worker-token)" },
                   @{ f = 'plane-token';  have = $haveP; q = "Plane API token of the bot account" },
                   @{ f = 'claude-token'; have = $haveC; optional = $true
                      q = "Claude subscription token (from: docker run -it --rm vault-loop-agent claude setup-token), or Enter to skip" },
                   @{ f = 'ntfy-token'; have = ($haveN -or -not $cfg.ntfyUrl); optional = $true
                      q = "ntfy token that may publish to the topic (ntfy token add <user>), or Enter to skip" })) {
    if ($t.have) { continue }
    $v = [System.Net.NetworkCredential]::new('', (Read-Host -AsSecureString $t.q)).Password.Trim()
    if (-not $v -and $t.optional) { continue }
    if (-not $v) { throw "no $($t.f) given" }
    Write-Utf8 (Join-Path $ConfigDir $t.f) $v
  }
  if (-not $NoTask) {
    $pwsh = (Get-Command pwsh).Source
    # conhost --headless: no console window flashes up every 2 minutes.
    $action = New-ScheduledTaskAction -Execute 'conhost.exe' `
      -Argument "--headless `"$pwsh`" -NoProfile -NonInteractive -File `"$PSCommandPath`" -ConfigDir `"$ConfigDir`""
    $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 2)
    $settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -StartWhenAvailable `
      -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Hours 2)
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings `
      -Description 'vault-loop: takes jobs from n8n and handles them (pc\worker.ps1)' -Force | Out-Null
    Write-Host "Scheduled task '$TaskName' registered."
  }
  Write-Host "Installed. Test a run now with:  pwsh -File `"$PSCommandPath`""
  exit 0
}

if ($Uninstall) {
  $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
  Write-Host "Plan ($(if ($Apply) { 'APPLY' } else { 'plan only' }))"
  Write-Host "  task    '$TaskName': $(if ($task) { 'remove' } else { 'not there' })"
  Write-Host "  folder  ${ConfigDir}: $(if (Test-Path $ConfigDir) { 'remove (config, tokens, logs)' } else { 'not there' })"
  Write-Host "  kept    your vault notes and Plane items"
  if (-not $Apply) { Write-Host "`nNothing changed. Re-run with -Apply."; exit 0 }
  if ($task) { Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false }
  if (Test-Path $ConfigDir) { Remove-Item -Recurse -Force $ConfigDir }
  Write-Host 'Uninstalled.'
  exit 0
}

# --- Run ---------------------------------------------------------------------------

$cfgPath = Join-Path $ConfigDir 'config.json'
if (-not (Test-Path $cfgPath)) { throw "no $cfgPath - run with -Install first" }
$cfg = Get-Content -Raw $cfgPath | ConvertFrom-Json
$logDir = Join-Path $ConfigDir 'logs'
New-Item -ItemType Directory -Force -Path $logDir | Out-Null

function Log([string]$msg) {
  $line = '{0}  {1}' -f (Get-Date -Format 'HH:mm:ss'), $msg
  Add-Content -Path (Join-Path $logDir ((Get-Date -Format 'yyyy-MM-dd') + '.log')) -Value $line -Encoding utf8
  Write-Host $line
}

# One run at a time, also when started by hand while the task runs.
$lock = $null
try { $lock = [System.IO.File]::Open((Join-Path $ConfigDir 'worker.lock'), 'OpenOrCreate', 'ReadWrite', 'None') }
catch { Write-Host 'Another run is in progress; exiting.'; exit 0 }

try {
  Get-ChildItem $logDir -Filter '*.log' | Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-14) } | Remove-Item -Force

  $workerToken = (Get-Content -Raw (Join-Path $ConfigDir 'worker-token')).Trim()
  $planeToken = (Get-Content -Raw (Join-Path $ConfigDir 'plane-token')).Trim()
  Set-PlaneClient $cfg.planeUrl $cfg.workspace $planeToken
  $registryPath = if ([System.IO.Path]::IsPathRooted($cfg.registry)) { $cfg.registry } else { Join-Path $cfg.vault $cfg.registry }

  function Invoke-Queue([string]$what, $body) {
    $p = @{ Method = 'POST'; Uri = "$($cfg.n8nUrl)/webhook/vault-loop/jobs/$what"; Headers = @{ 'X-Worker-Token' = $workerToken }
            Body = ($body | ConvertTo-Json -Compress); ContentType = 'application/json'; SkipHttpErrorCheck = $true; StatusCodeVariable = 'code' }
    $r = Invoke-RestMethod @p
    if ($code -ge 400) { throw "n8n answered HTTP $code for jobs/${what}: $($r | ConvertTo-Json -Compress -Depth 5)" }
    return $r
  }

  # ---- notes ----

  function Read-Note([string]$full) {
    $text = [System.IO.File]::ReadAllText($full)
    $nl = if ($text.Contains("`r`n")) { "`r`n" } else { "`n" }
    $lines = [System.Collections.Generic.List[string]]($text -split "`r?`n")
    $fmEnd = -1
    if ($lines.Count -gt 1 -and $lines[0].Trim() -eq '---') {
      for ($i = 1; $i -lt $lines.Count; $i++) { if ($lines[$i].Trim() -eq '---') { $fmEnd = $i; break } }
    }
    $fm = @{}
    for ($i = 1; $i -lt $fmEnd; $i++) {
      $m = [regex]::Match($lines[$i], '^([A-Za-z_][\w-]*):\s*(.*)$')
      if (-not $m.Success) { continue }
      $key = $m.Groups[1].Value; $val = $m.Groups[2].Value.Trim()
      if ($val -match '^\[(.*)\]$') {
        $fm[$key] = @($Matches[1].Split(',') | ForEach-Object { $_.Trim().Trim('"', "'") } | Where-Object { $_ })
      } elseif ($val -eq '') {
        # a block list: following "  - item" lines
        $items = @()
        while ($i + 1 -lt $fmEnd -and $lines[$i + 1] -match '^\s+-\s+(.*)$') { $items += $Matches[1].Trim().Trim('"', "'"); $i++ }
        $fm[$key] = $items
      } else {
        $fm[$key] = $val.Trim('"', "'")
      }
    }
    $title = $null
    for ($i = $fmEnd + 1; $i -lt $lines.Count; $i++) { if ($lines[$i] -match '^#\s+(.+)$') { $title = $Matches[1].Trim(); break } }
    return [pscustomobject]@{ Lines = $lines; Nl = $nl; FmEnd = $fmEnd; Fm = $fm; Title = $title }
  }

  # Sets frontmatter keys (in place, or after status:) and appends one line under "## Loop".
  function Update-Note([string]$full, $note, [hashtable]$set, [string]$loopLine) {
    $lines = $note.Lines
    $fmEnd = $note.FmEnd
    foreach ($k in $set.Keys) {
      $newLine = "${k}: $($set[$k])"
      $at = -1
      for ($i = 1; $i -lt $fmEnd; $i++) { if ($lines[$i] -match "^$([regex]::Escape($k)):") { $at = $i; break } }
      if ($at -ge 0) {
        $lines[$at] = $newLine
        while ($at + 1 -lt $fmEnd -and $lines[$at + 1] -match '^\s+-\s+') { $lines.RemoveAt($at + 1); $fmEnd-- }
      } else {
        $after = $fmEnd - 1
        for ($i = 1; $i -lt $fmEnd; $i++) { if ($lines[$i] -match '^status:') { $after = $i; break } }
        $lines.Insert($after + 1, $newLine); $fmEnd++
      }
    }
    # One line in the note, however long or multi-line the reason (the full text goes in Plane).
    $loopLine = ($loopLine -replace '\s+', ' ').Trim()
    if ($loopLine.Length -gt 300) { $loopLine = $loopLine.Substring(0, 300).TrimEnd() + '... (full text in Plane)' }
    $stamp = Get-Date -Format 'yyyy-MM-dd HH:mm'
    $loopAt = -1
    for ($i = $fmEnd + 1; $i -lt $lines.Count; $i++) { if ($lines[$i] -match '^##\s+Loop\s*$') { $loopAt = $i; break } }
    if ($loopAt -lt 0) {
      while ($lines.Count -and $lines[$lines.Count - 1].Trim() -eq '') { $lines.RemoveAt($lines.Count - 1) }
      $lines.Add(''); $lines.Add('## Loop'); $lines.Add('')
      $lines.Add("- $stamp $loopLine")
    } else {
      $end = $loopAt + 1
      while ($end -lt $lines.Count -and $lines[$end] -notmatch '^#{1,2}\s') { $end++ }
      while ($end -gt $loopAt + 1 -and $lines[$end - 1].Trim() -eq '') { $end-- }
      if ($end -eq $loopAt + 1) { $lines.Insert($end, ''); $end++ }
      $lines.Insert($end, "- $stamp $loopLine")
    }
    $text = ($lines -join $note.Nl)
    if (-not $text.EndsWith($note.Nl)) { $text += $note.Nl }
    $tmp = "$full.vault-loop.tmp"
    Write-Utf8 $tmp $text
    Move-Item -Force $tmp $full
  }

  function ConvertTo-Html([string]$s) { [System.Net.WebUtility]::HtmlEncode($s) }

  function Get-Description([string]$ref, $note) {
    $body = @()
    $inTickets = $false
    for ($i = $note.FmEnd + 1; $i -lt $note.Lines.Count; $i++) {
      if ($note.Lines[$i] -match '^#\s') { continue }   # the title is the item's name
      if ($note.Lines[$i] -match '^##\s+Loop\s*$') { break }
      # The ticket list is the note's other tickets, not this one's work.
      if ($note.Lines[$i] -match '^##\s+Tickets\s*$') { $inTickets = $true; continue }
      if ($inTickets -and $note.Lines[$i] -match '^##?\s') { $inTickets = $false }
      if ($inTickets) { continue }
      $body += $note.Lines[$i]
    }
    $paras = (($body -join "`n").Trim() -split "`n\s*`n") | Where-Object { $_.Trim() } |
      ForEach-Object { '<p>' + ((ConvertTo-Html $_.Trim()) -replace "`n", '<br>') + '</p>' }
    return "<p>From the inbox vault: <code>$(ConvertTo-Html $ref)</code></p>" + ($paras -join '')
  }

  # ---- the "## Tickets" section ----
  # Checkbox lines under "## Tickets" (to the next # or ## heading; ### module headings stay
  # inside). A ticked line with no "→ [KEY](url)" yet is waiting for its item. A build's
  # roadmap line carries %%m<n>/i<n>%%: the roadmap item it stands for.
  function Test-HasTickets($note) {
    for ($i = $note.FmEnd + 1; $i -lt $note.Lines.Count; $i++) { if ($note.Lines[$i] -match '^##\s+Tickets\s*$') { return $true } }
    return $false
  }
  function Get-TicketLines($note) {
    $out = @(); $in = $false
    for ($i = $note.FmEnd + 1; $i -lt $note.Lines.Count; $i++) {
      $l = $note.Lines[$i]
      if ($l -match '^##\s+Tickets\s*$') { $in = $true; continue }
      if (-not $in) { continue }
      if ($l -match '^##?\s') { break }
      $m = [regex]::Match($l, '^\s*[-*]\s+\[([ xX])\]\s+(.*?)\s*$')
      if (-not $m.Success) { continue }
      $rest = $m.Groups[2].Value
      $build = if ($rest -match '%%\s*(m\d+/i\d+)\s*%%') { $Matches[1] } else { $null }
      $text = (($rest -split [regex]::Escape($Arrow))[0] -replace '%%.*?%%', '').Trim()
      $out += [pscustomobject]@{ Index = $i; Ticked = ($m.Groups[1].Value -ne ' '); Build = $build; Text = $text
                                 Linked = ($rest -match "$([regex]::Escape($Arrow))\s*\[[A-Z][A-Z0-9]*-\d+\]") }
    }
    return $out
  }
  # Ticked lines still waiting for their item.
  function Get-WaitingLines($note) { @(Get-TicketLines $note | Where-Object { $_.Ticked -and -not $_.Linked -and $_.Text }) }
  # A line's own external id part: the same text gives the same id, so a retry after a
  # crash finds the item it already made instead of making a second one.
  function Get-LineKey([string]$text) {
    $b = [System.Security.Cryptography.SHA1]::HashData([System.Text.Encoding]::UTF8.GetBytes(($text -replace '\s+', ' ').Trim().ToLowerInvariant()))
    return 't' + (([System.BitConverter]::ToString($b) -replace '-', '').Substring(0, 10).ToLowerInvariant())
  }

  # ---- jobs ----

  $script:projects = $null
  function Get-Project([string]$identifier) {
    if (-not $script:projects) { $script:projects = @(Get-All '/projects/') }
    return $script:projects | Where-Object { $_.identifier -eq $identifier } | Select-Object -First 1
  }

  function Invoke-Triage([string]$ref) {
    $ref = ($ref -replace '\\', '/').Trim('/')
    if ($ref -match '(^|/)\.\.(/|$)' -or [System.IO.Path]::IsPathRooted($ref)) { return @{ status = 'failed'; detail = "refused path: $ref" } }
    $folder = $ref.Split('/')[0]
    if ($LoopFolders -notcontains $folder) { return @{ status = 'done'; detail = "not a ticket folder: $ref" } }
    $base = [System.IO.Path]::GetFileNameWithoutExtension($ref)
    if ($base -ieq $folder) { return @{ status = 'done'; detail = "folder index note, not a ticket: $ref" } }
    $full = Join-Path $cfg.vault ($ref -replace '/', [System.IO.Path]::DirectorySeparatorChar)
    if (-not (Test-Path -LiteralPath $full)) { return @{ status = 'done'; detail = "note not found (moved or deleted?): $ref" } }

    $note = Read-Note $full
    $status = "$($note.Fm['status'])"
    $hasTickets = Test-HasTickets $note
    if ($status -ne 'ready' -and -not ($hasTickets -and $TicketStatuses -contains $status)) {
      return @{ status = 'done'; detail = "not ready (status: $(if ($status) { $status } else { 'none' })): $ref" }
    }
    # Queued already: only new ticked lines matter, and none means nothing to do.
    if ($status -ne 'ready' -and -not (Get-WaitingLines $note).Count) { return @{ status = 'done'; detail = "no new ticked lines: $ref" } }

    $type = "$($note.Fm['type'])"
    $systems = @($note.Fm['systems'] | Where-Object { $_ })
    $title = if ($note.Title) { $note.Title } else { $base }
    $reg = @(Read-Registry $registryPath)
    $known = @($systems | ForEach-Object { $s = $_; $reg | Where-Object { $_.System -ieq $s } | Select-Object -First 1 } | Where-Object { $_ })
    $unknown = @($systems | Where-Object { $s = $_; -not ($reg | Where-Object { $_.System -ieq $s }) })

    # An idea for one system not in the registry yet: the plan step makes its roadmap (pc\builds.ps1).
    if ($type -eq 'idea' -and $systems.Count -eq 1 -and $unknown.Count -eq 1 -and $status -eq 'ready') { return Invoke-PlanBuild $ref $note $full }
    # The same for a system the registry lists as planned: no repo yet, and its Plane project
    # holds no Build plan. The roadmap goes into that project.
    if ($type -eq 'idea' -and $systems.Count -eq 1 -and $known.Count -eq 1 -and -not $known[0].Repos.Count -and $status -eq 'ready') {
      $pp = Get-Project $known[0].Identifier
      # A saved plan (builds\<system>.json, deleted once the build is made) means an earlier try
      # stopped part-way, maybe after the Build plan item: continue it, not a plain ticket.
      $unfinished = Test-Path -LiteralPath (Join-Path $ConfigDir "builds\$($systems[0]).json")
      if ($pp -and ($unfinished -or -not (Test-BuildProject $pp))) { return Invoke-PlanBuild $ref $note $full $known[0] }
    }
    if (-not $systems.Count -or $unknown.Count) {
      $why = if (-not $systems.Count) { 'needs you: systems: is empty - which system is this for?' } else { "needs you: not in the registry: $($unknown -join ', ')" }
      Update-Note $full $note @{ status = 'open' } $why
      return @{ status = 'done'; detail = "${ref}: $why"
                alert = @{ title = "Needs you: $base"; msg = "$why ($ref)"; priority = 'high'; tags = 'raising_hand' } }
    }

    $prio = if ($Priority["$($note.Fm['priority'])"]) { $Priority["$($note.Fm['priority'])"] } else { 'none' }
    if ($hasTickets) { return Invoke-TicketLines $ref $note $full $known $type $prio $status }

    $created = @()
    foreach ($row in $known) {
      $created += New-NoteItem $row "$ref#$($row.System)" $title (Get-Description $ref $note) $type $prio
    }
    $links = ($created | ForEach-Object { "[$($_.Key)]($($_.Url))" }) -join ', '
    Update-Note $full $note @{ status = 'queued'; plane = '[' + (($created | ForEach-Object Key) -join ', ') + ']' } "queued in Plane: $links - move to Approved to start"
    return @{ status = 'done'; detail = "${ref}: queued as $(($created | ForEach-Object Key) -join ', ')" }
  }

  # One Proposed item from a note in a registry project, or the one an earlier run made
  # with the same external id (it stopped before writing the note back). Key, Url.
  function New-NoteItem($row, [string]$ext, [string]$name, [string]$html, [string]$type, [string]$prio) {
    $proj = Get-Project $row.Identifier
    if (-not $proj) { throw "Plane has no project $($row.Identifier) for $($row.System) - run pc\setup-plane.ps1" }
    $state = @(Get-All "/projects/$($proj.id)/states/") | Where-Object { $_.name -eq 'Proposed' } | Select-Object -First 1
    if (-not $state) { throw "project $($row.Identifier) has no Proposed state - run pc\setup-plane.ps1" }
    $labels = @()
    if ($LabelFor[$type]) {
      $l = @(Get-All "/projects/$($proj.id)/labels/") | Where-Object { $_.name -eq $LabelFor[$type] } | Select-Object -First 1
      if ($l) { $labels = @($l.id) }
    }
    if ($name.Length -gt 200) { $name = $name.Substring(0, 200).TrimEnd() }
    $body = @{ name = $name; description_html = $html; state = $state.id; labels = $labels; priority = $prio
               external_source = 'vault-loop'; external_id = $ext }
    $own = Get-OwnerAssignees "$($proj.id)" 'Proposed'; if ($own) { $body.assignees = $own }
    $r = Invoke-Plane POST "/projects/$($proj.id)/issues/" $body -Allow 409
    if ($r -and $r.PSObject.Properties.Name -contains 'HttpAllowed' -and $r.HttpAllowed -eq 409) {
      $q = [uri]::EscapeDataString($ext)
      $r = Invoke-Plane GET "/projects/$($proj.id)/issues/?external_id=$q&external_source=vault-loop"
    }
    $key = "$($row.Identifier)-$($r.sequence_id)"
    return [pscustomobject]@{ Key = $key; Url = "$($cfg.planeWebUrl)/$($cfg.workspace)/browse/$key/" }
  }

  # A note with "## Tickets": each ticked line without an item becomes one - per system for
  # an ordinary line, in the build's Module for a roadmap line (%%m<n>/i<n>%%) - and the line
  # gets "→ [KEY](url)". The whole note is never a ticket itself.
  function Invoke-TicketLines([string]$ref, $note, [string]$full, $known, [string]$type, [string]$prio, [string]$status) {
    $waiting = @(Get-WaitingLines $note)
    $set = @{}
    if ($status -eq 'ready') { $set.status = 'queued' }
    if (-not $waiting.Count) {
      Update-Note $full $note $set 'no ticked lines under ## Tickets yet - tick the ones to do, each becomes its own ticket'
      return @{ status = 'done'; detail = "${ref}: no ticked lines yet" }
    }
    $keys = @(); $links = @()
    foreach ($ln in $waiting) {
      $made = if ($ln.Build) {
        if ($known.Count -ne 1) { throw "a roadmap line ($($ln.Build)) needs exactly one system in systems:" }
        @(Add-BuildLineItem $known[0] $ln.Build)
      } else {
        $html = "<p>Task: $(ConvertTo-Html $ln.Text)</p>" + (Get-Description $ref $note)
        @(foreach ($row in $known) { New-NoteItem $row "$ref#$($row.System)#$(Get-LineKey $ln.Text)" $ln.Text $html $type $prio })
      }
      $note.Lines[$ln.Index] = $note.Lines[$ln.Index].TrimEnd() + " $Arrow " + (($made | ForEach-Object { "[$($_.Key)]($($_.Url))" }) -join ', ')
      $keys += $made | ForEach-Object Key
      $links += $made | ForEach-Object { "[$($_.Key)]($($_.Url))" }
    }
    $set.plane = '[' + ((@($note.Fm['plane'] | Where-Object { $_ }) + $keys | Select-Object -Unique) -join ', ') + ']'
    Update-Note $full $note $set "tickets in Plane: $($links -join ', ') - move each to Approved to start"
    return @{ status = 'done'; detail = "${ref}: $($keys.Count) ticket(s) made: $($keys -join ', ')" }
  }

  function Invoke-Scan {
    $results = @()
    foreach ($f in $LoopFolders) {
      $dir = Join-Path $cfg.vault $f
      if (-not (Test-Path $dir)) { continue }
      foreach ($file in Get-ChildItem $dir -Filter '*.md' -File) {
        if ($file.BaseName -ieq $f) { continue }
        $n = Read-Note $file.FullName
        $st = "$($n.Fm['status'])"
        # Ready, or holding ticked lines that have no item yet (a missed sync event).
        if ($st -ne 'ready' -and -not ($TicketStatuses -contains $st -and (Test-HasTickets $n) -and (Get-WaitingLines $n).Count)) { continue }
        try { $one = Invoke-Triage "$f/$($file.Name)"; $results += $one; if ($one.alert) { Send-Alert $one.alert } }
        catch { $results += @{ status = 'failed'; detail = "$f/$($file.Name): $($_.Exception.Message)" } }
      }
    }
    if (-not $results.Count) { return @{ status = 'done'; detail = 'scan: no ready notes' } }
    $failed = @($results | Where-Object { $_.status -eq 'failed' })
    return @{ status = $(if ($failed.Count -eq $results.Count) { 'failed' } else { 'done' })
              detail = "scan: $($results.Count) ready note(s); " + (($results | ForEach-Object { $_.detail }) -join ' | ') }
  }

  # ---- coding (Phase 4) ----
  # An Approved item runs in three short containers sharing one Docker volume,
  # so no step holds both keys (docs/PHASE4.md):
  #   fetch   GitHub token, no Claude: clone, branch
  #   code    Claude token, no GitHub token: claude -p edits, tests, commits locally
  #   publish GitHub token, no Claude: push the branch, open the PR (never merge)

  $image = if ($cfg.image) { $cfg.image } else { 'vault-loop-agent' }
  $docker = if ($cfg.docker) { $cfg.docker } else { 'docker' }
  $maxPerDay = if ($cfg.maxCodingPerDay) { [int]$cfg.maxCodingPerDay } else { 3 }
  $vaultsRoot = if ($cfg.vaultsRoot) { $cfg.vaultsRoot } else { Split-Path $cfg.vault }
  $statePath = Join-Path $ConfigDir 'state.json'
  $sessionsDir = Join-Path $ConfigDir 'sessions'
  $jobsDir = Join-Path $ConfigDir 'jobs'

  function Get-State {
    $s = if (Test-Path $statePath) { Get-Content -Raw $statePath | ConvertFrom-Json -AsHashtable } else { @{} }
    if (-not $s.codingStarts) { $s.codingStarts = @() }
    if (-not $s.pausedUntil) { $s.pausedUntil = 0 }
    return $s
  }
  function Save-State($s) { Write-Utf8 $statePath ($s | ConvertTo-Json -Depth 4) }

  # Why coding jobs must wait, or $null. Checked before each claim, so waiting
  # coding jobs stay queued (jobs/next with kinds) and other jobs still run.
  function Get-CodingBlock {
    $s = Get-State
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    if ([long]$s.pausedUntil -gt $now) {
      return "paused for the usage limit until $([DateTimeOffset]::FromUnixTimeSeconds([long]$s.pausedUntil).LocalDateTime.ToString('yyyy-MM-dd HH:mm'))"
    }
    # Unix seconds: JSON date strings would come back as DateTime objects.
    $midnight = ([DateTimeOffset](Get-Date).Date).ToUnixTimeSeconds()
    $n = @($s.codingStarts | Where-Object { [long]$_ -ge $midnight }).Count
    if ($n -ge $maxPerDay) { return "daily cap reached ($n of $maxPerDay coding jobs today)" }
    return $null
  }

  # Claude's "You've hit your ... limit · resets 3:45pm": pause until that time
  # (the next one, local), or an hour if it can't be read.
  function Get-ResetTime([string]$text) {
    $m = [regex]::Match($text, 'resets\s+(?:\w{3}\s+)?(\d{1,2})(?::(\d{2}))?\s*(am|pm)?', 'IgnoreCase')
    $now = Get-Date
    if (-not $m.Success) { return $now.AddHours(1) }
    $h = [int]$m.Groups[1].Value; $min = if ($m.Groups[2].Success) { [int]$m.Groups[2].Value } else { 0 }
    $ap = $m.Groups[3].Value.ToLower()
    if ($ap -eq 'pm' -and $h -lt 12) { $h += 12 } elseif ($ap -eq 'am' -and $h -eq 12) { $h = 0 }
    $t = $now.Date.AddHours($h).AddMinutes($min)
    if ($t -le $now) { $t = $t.AddDays(1) }
    return $t
  }

  function Get-Secret([string]$file, [string]$fallbackCmd) {
    $p = Join-Path $ConfigDir $file
    if (Test-Path $p) { return (Get-Content -Raw $p).Trim() }
    if ($fallbackCmd) { $v = (& ([scriptblock]::Create($fallbackCmd)) 2>$null | Out-String).Trim(); if ($v) { return $v } }
    return $null
  }

  # ---- telemetry and alerts (both optional; a failure never fails a job) ----

  # Usage into VictoriaMetrics: one sample set per coding job, posted once to
  # each store (like the OCI box's push, so nothing lands twice).
  $metricsUrls = @($cfg.metricsUrls | Where-Object { $_ })
  function Send-Metrics([string[]]$lines) {
    if (-not $metricsUrls.Count -or -not $lines.Count) { return }
    $body = ($lines -join "`n") + "`n"
    $q = "extra_label=$([uri]::EscapeDataString('job=vault-loop-worker'))&timestamp=$([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())"
    foreach ($u in $metricsUrls) {
      try { Invoke-RestMethod -Method Post -Uri "$($u.TrimEnd('/'))/api/v1/import/prometheus?$q" -Body $body -ContentType 'text/plain' -TimeoutSec 10 | Out-Null }
      catch { Log "  (metrics to $u failed: $($_.Exception.Message))" }
    }
  }
  function Send-CodingMetrics($res, [double]$seconds) {
    $o = if ($res.outcome) { $res.outcome } else { 'error' }
    $lines = @("vault_loop_coding_runs{outcome=`"$o`"} 1", "vault_loop_coding_duration_seconds{outcome=`"$o`"} $([math]::Round($seconds))")
    $cj = $res.claude
    if ($cj -and $cj.num_turns) { $lines += "vault_loop_coding_turns{outcome=`"$o`"} $($cj.num_turns)" }
    # Per model when Claude reports it (subagents included), else the main loop's totals.
    $pairs = @(@('input', 'inputTokens', 'input_tokens'), @('output', 'outputTokens', 'output_tokens'),
               @('cache_read', 'cacheReadInputTokens', 'cache_read_input_tokens'), @('cache_write', 'cacheCreationInputTokens', 'cache_creation_input_tokens'))
    if ($cj -and $cj.modelUsage) {
      foreach ($m in $cj.modelUsage.PSObject.Properties) {
        $model = $m.Name -replace '[^\w.\-]', '_'
        foreach ($t in $pairs) { $v = $m.Value.($t[1]); if ($null -ne $v) { $lines += "vault_loop_coding_tokens{type=`"$($t[0])`",model=`"$model`"} $v" } }
      }
    } elseif ($cj -and $cj.usage) {
      foreach ($t in $pairs) { $v = $cj.usage.($t[2]); if ($null -ne $v) { $lines += "vault_loop_coding_tokens{type=`"$($t[0])`",model=`"unknown`"} $v" } }
    }
    Send-Metrics $lines
  }

  # Phone alerts through ntfy. Title, priority, tags and link go in the query
  # string, so non-ASCII titles (an item name) are fine.
  function Send-Alert($a) {
    if (-not $a -or -not $cfg.ntfyUrl) { return }
    $tok = Get-Secret 'ntfy-token' $null
    if (-not $tok) { return }
    $q = @("title=$([uri]::EscapeDataString($a.title))", "priority=$($a.priority)", "tags=$($a.tags)")
    if ($a.click) { $q += "click=$([uri]::EscapeDataString($a.click))" }
    $msg = "$($a.msg)"; if ($msg.Length -gt 1500) { $msg = $msg.Substring(0, 1500) + '...' }
    # Two tries: a send through the public hostname has timed out once while the
    # next one took 2 seconds.
    for ($try = 1; $try -le 2; $try++) {
      try {
        Invoke-RestMethod -Method Post -Uri "$($cfg.ntfyUrl)?$($q -join '&')" -Headers @{ Authorization = "Bearer $tok" } `
          -Body ([System.Text.Encoding]::UTF8.GetBytes($msg)) -ContentType 'text/plain; charset=utf-8' -TimeoutSec 20 | Out-Null
        return
      } catch {
        if ($try -eq 2) { Log "  (alert failed after 2 tries: $($_.Exception.Message))" } else { Start-Sleep -Seconds 5 }
      }
    }
  }

  # One step in the agent image. Secrets and values go in as environment
  # variables named on the command line but valued from this process, so they
  # never appear in a command line or a log.
  #
  # With -Watch the container gets a name and runs in a background process; every
  # stopPollSeconds (default 60) & $Watch is asked, and $true kills the container
  # (Stopped = $true). The process inherits the environment set here, as before.
  $stopPollMs = 1000 * $(if ($cfg.stopPollSeconds) { [int]$cfg.stopPollSeconds } else { 60 })
  $script:agentRuns = 0
  function Invoke-Agent([string]$step, [string[]]$mounts, [hashtable]$envs, [string]$script, [scriptblock]$Watch = $null) {
    $a = @('run', '--rm', '--label', "vault-loop.step=$step")
    $name = $null
    if ($Watch) { $script:agentRuns++; $name = "vault-loop-$step-$PID-$($script:agentRuns)"; $a += @('--name', $name) }
    foreach ($m in $mounts) { $a += @('-v', $m) }
    foreach ($k in $envs.Keys) { $a += @('-e', $k) }
    # A Windows checkout (core.autocrlf) gives the here-strings CRLF; bash needs LF.
    # `bash -c`, never `-lc`: a login shell runs the image's ~/.bash_logout on exit, and
    # under `set -e` its failing clear_console test turns every `exit N` into exit 1, so
    # the step's exit codes (conflicts, checks running...) were lost.
    # test/agent-image.tests.ps1 checks this against the real image.
    $a += @($image, 'bash', '-c', ($script -replace "`r", ''))
    $stopped = $false
    foreach ($k in $envs.Keys) { Set-Item "Env:$k" $envs[$k] }
    try {
      if (-not $Watch) {
        $out = & $docker @a 2>&1 | Out-String; $code = $LASTEXITCODE
      } else {
        $psi = [System.Diagnostics.ProcessStartInfo]::new()
        # Tests point docker at a .ps1 stand-in.
        if ($docker -like '*.ps1') {
          $psi.FileName = (Get-Process -Id $PID).Path
          foreach ($x in '-NoProfile', '-File', $docker) { $psi.ArgumentList.Add($x) }
        } else { $psi.FileName = $docker }
        foreach ($x in $a) { $psi.ArgumentList.Add("$x") }
        $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
        $p = [System.Diagnostics.Process]::Start($psi)
        $so = $p.StandardOutput.ReadToEndAsync(); $se = $p.StandardError.ReadToEndAsync()
        while (-not $p.WaitForExit($stopPollMs)) {
          if (& $Watch) {
            Log "  stopping ${name}: the owner moved the item to Needs you"
            $stopped = $true
            $ko = (& $docker kill $name 2>&1 | Out-String).Trim(); $kc = $LASTEXITCODE
            if ($kc -ne 0) { Log "  (docker kill $name failed (exit $kc): $ko)" }
            # A killed container ends its `docker run`. If it doesn't (or the kill
            # failed, e.g. while the container was still being created), remove the
            # container: killing only the local client would leave it running.
            if (-not $p.WaitForExit($(if ($kc -eq 0) { 60000 } else { $stopPollMs }))) {
              $ro = (& $docker rm -f $name 2>&1 | Out-String).Trim(); $rc = $LASTEXITCODE
              if ($rc -eq 0) { Log "  removed $name (docker rm -f)" }
              else { Log "  (docker rm -f $name failed (exit $rc): $ro - the container may still be running)" }
              if (-not $p.WaitForExit(60000)) { $p.Kill($true) }
            }
            break
          }
        }
        $p.WaitForExit()
        $out = $so.Result + $se.Result; $code = $p.ExitCode
        $p.Dispose()
      }
    }
    finally { foreach ($k in $envs.Keys) { Remove-Item "Env:$k" -ErrorAction SilentlyContinue } }
    return [pscustomobject]@{ Code = $code; Out = $out; Stopped = $stopped }
  }

  # The owner stops a running item by moving it to Needs you: re-read its state
  # from Plane. A failed read is not a stop.
  function Test-StoppedByOwner($proj, $item) {
    try {
      $r = Invoke-Plane GET "/projects/$($proj.id)/issues/$($item.id)/" -Allow 404
      if (-not $r -or $r.PSObject.Properties.Name -contains 'HttpAllowed') { return $false }
      $st = @(Get-All "/projects/$($proj.id)/states/") | Where-Object { $_.id -eq $r.state } | Select-Object -First 1
      return ($st.name -eq 'Needs you')
    } catch { Log "  (could not read $($item.id)'s state: $($_.Exception.Message))"; return $false }
  }

  function ConvertFrom-Html([string]$h) {
    $t = $h -replace '(?i)<br\s*/?>', "`n" -replace '(?i)</p>|</li>|</h\d>', "`n" -replace '<[^>]+>', ''
    return ([System.Net.WebUtility]::HtmlDecode($t) -replace "`n{3,}", "`n`n").Trim()
  }

  function Set-ItemState($proj, $item, [string]$name) {
    $st = @(Get-All "/projects/$($proj.id)/states/") | Where-Object { $_.name -eq $name } | Select-Object -First 1
    if ($st) {
      $b = @{ state = $st.id }
      $own = Get-OwnerAssignees "$($proj.id)" $name
      if ($own) {
        # PATCH replaces the list: keep whoever is assigned already.
        $cur = @(if ($item.PSObject.Properties.Name -contains 'assignees') { @($item.assignees) | ForEach-Object { if ($_ -is [string]) { $_ } else { "$($_.id)" } } })
        if ($cur -notcontains $own[0]) { $b.assignees = @($cur + $own | Where-Object { $_ }) }
      }
      Invoke-Plane PATCH "/projects/$($proj.id)/issues/$($item.id)/" $b | Out-Null
      # A finished item can finish its Module (Update-BuildModules never throws).
      if ($name -eq 'Done') { Update-BuildModules $proj }
    }
  }
  function Add-ItemComment($proj, $item, [string]$text) {
    Invoke-Plane POST "/projects/$($proj.id)/issues/$($item.id)/comments/" @{ comment_html = '<p>' + ((ConvertTo-Html $text) -replace "`n", '<br>') + '</p>' } | Out-Null
  }

  # The ticket note an item came from: triage wrote external_id "<note>#<system>", or
  # "<note>#<system>#<line>" for one ticked line of a "## Tickets" list. A line's item
  # only adds Loop lines: the note's status belongs to the whole list.
  function Update-TicketNote($item, [hashtable]$set, [string]$line, [string]$addPr) {
    if ($item.external_source -ne 'vault-loop' -or -not $item.external_id) { return }
    $parts = "$($item.external_id)" -split '#'
    $ref = $parts[0]
    if ($parts.Count -gt 2) { $set = @{} + $set; $set.Remove('status') }
    $full = Join-Path $cfg.vault ($ref -replace '/', [System.IO.Path]::DirectorySeparatorChar)
    if (-not (Test-Path -LiteralPath $full)) { return }
    $note = Read-Note $full
    # An error ticket ends as fixed, every other type as done.
    if ($set['status'] -eq 'done' -and "$($note.Fm['type'])" -eq 'error') { $set['status'] = 'fixed' }
    if ($addPr) {
      $prs = @($note.Fm['pr'] | Where-Object { $_ }) + $addPr | Select-Object -Unique
      $set['pr'] = '[' + ($prs -join ', ') + ']'
    }
    Update-Note $full $note $set $line
  }

  # A Plane item by id, searched across the projects: proj, item, key, url, state name.
  function Find-PlaneItem([string]$itemId) {
    # Run now's "Start a Plane item" gives the key (HOME-1) instead of the id.
    if ($itemId -match '^([A-Za-z0-9]+)-(\d+)$') {
      $p = @(if (-not $script:projects) { $script:projects = @(Get-All '/projects/') }; $script:projects) | Where-Object { "$($_.identifier)" -eq $Matches[1].ToUpper() } | Select-Object -First 1
      $seq = [int]$Matches[2]
      if (-not $p) { return $null }
      $hit = @(Get-All "/projects/$($p.id)/issues/") | Where-Object { [int]$_.sequence_id -eq $seq } | Select-Object -First 1
      if (-not $hit) { return $null }
      $itemId = "$($hit.id)"; $keyProj = "$($p.id)"
    }
    # Plane's item URL needs the project. state.itemProjects (item id -> project id)
    # remembers where an item was found, so a later lookup asks that project first
    # instead of every project (each miss is a request against the 60/min limit).
    $projects = @(if (-not $script:projects) { $script:projects = @(Get-All '/projects/') }; $script:projects)
    $st = Get-State
    $known = if ($keyProj) { $keyProj } elseif ($st.itemProjects) { "$($st.itemProjects[$itemId])" } else { '' }
    $order = @($projects | Where-Object { "$($_.id)" -eq $known }) + @($projects | Where-Object { "$($_.id)" -ne $known })
    foreach ($p in $order) {
      $r = Invoke-Plane GET "/projects/$($p.id)/issues/$itemId/" -Allow 404
      if ($r -and -not ($r.PSObject.Properties.Name -contains 'HttpAllowed')) {
        if ($known -ne "$($p.id)") {
          $st = Get-State
          $ip = @{}; if ($st.itemProjects) { foreach ($k in $st.itemProjects.Keys) { $ip[$k] = $st.itemProjects[$k] } }
          $ip[$itemId] = "$($p.id)"; $st.itemProjects = $ip; Save-State $st
        }
        if (-not $script:projStates) { $script:projStates = @{} }
        if (-not $script:projStates.ContainsKey("$($p.id)")) { $script:projStates["$($p.id)"] = @(Get-All "/projects/$($p.id)/states/") }
        $key = "$($p.identifier)-$($r.sequence_id)"
        return @{ proj = $p; item = $r; key = $key; url = "$($cfg.planeWebUrl)/$($cfg.workspace)/browse/$key/"
                  state = (@($script:projStates["$($p.id)"]) | Where-Object { $_.id -eq $r.state } | Select-Object -First 1).name }
      }
    }
    return $null
  }

  # state.pendingMerges: item id -> unix seconds an auto-merge first found its checks
  # still running. $since $null removes the entry.
  # state.ownerMerges: the pending merges the owner moved to Merge (-Owner): waiting for
  # their checks never needs the build's auto-merge comment.
  # state.conflictFixes: item id -> how often the loop updated its PR from the base branch.
  $autoMergeWait = if ($null -ne $cfg.autoMergeWaitSeconds) { [int]$cfg.autoMergeWaitSeconds } else { 7200 }
  function Set-PendingMerge([string]$itemId, $since, [switch]$Owner) {
    $s = Get-State
    $pm = @{}; if ($s.pendingMerges) { foreach ($k in $s.pendingMerges.Keys) { $pm[$k] = $s.pendingMerges[$k] } }
    $om = @(@($s.ownerMerges) | Where-Object { $_ })
    $cf = @{}; if ($s.conflictFixes) { foreach ($k in $s.conflictFixes.Keys) { $cf[$k] = $s.conflictFixes[$k] } }
    if ($null -eq $since) {
      if (-not $pm.ContainsKey($itemId) -and $om -notcontains $itemId -and -not $cf.ContainsKey($itemId)) { return }
      $pm.Remove($itemId); $cf.Remove($itemId); $om = @($om | Where-Object { $_ -ne $itemId })
    } else { $pm[$itemId] = [long]$since; if ($Owner -and $om -notcontains $itemId) { $om += $itemId } }
    $s.pendingMerges = $pm; $s.ownerMerges = @($om); $s.conflictFixes = $cf; Save-State $s
  }
  function Add-ConflictFix([string]$itemId) {
    $s = Get-State
    $cf = @{}; if ($s.conflictFixes) { foreach ($k in $s.conflictFixes.Keys) { $cf[$k] = $s.conflictFixes[$k] } }
    $cf[$itemId] = 1 + $(if ($cf.ContainsKey($itemId)) { [int]$cf[$itemId] } else { 0 })
    $s.conflictFixes = $cf; Save-State $s
  }

  # A PR that conflicts with its base (another PR merged first): merge the base into its
  # loop/ branch and push it, never forced. Keys split as in a coding run: the fetch and the
  # push hold the GitHub token; the resolve step holds only the Claude token and runs only
  # when git can't combine the files itself. Then the push checks the result: nothing left
  # unmerged, no conflict markers, the base really merged in. Returns @{ How } when the PR
  # was updated, @{ Same } when it already had its base, or @{ Why } when it needs you.
  $MaxConflictFixes = 2
  function Update-PrBranch($item, [string]$key, [string]$prUrl, [string]$repo, [string]$ghToken) {
    $stamp = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $tag = "update-$($key.ToLower())-$PID-$stamp"
    $jobDir = Join-Path $jobsDir $tag
    $sessDir = Join-Path $sessionsDir "$key-update-$stamp"
    New-Item -ItemType Directory -Force -Path $jobDir, $sessDir | Out-Null
    $vol = "vault-loop-$tag"
    & $docker volume create $vol | Out-Null
    try {
      $f = Invoke-Agent 'update-fetch' @("${vol}:/work", "${jobDir}:/job") @{ GH_TOKEN = $ghToken; PR = $prUrl; REPO = $repo } @'
set -e
info=$(gh pr view "$PR" --json headRefName,baseRefName,isCrossRepository)
head=$(jq -r .headRefName <<<"$info")
base=$(jq -r .baseRefName <<<"$info")
if [ "$(jq -r .isCrossRepository <<<"$info")" = true ]; then echo "the PR comes from a fork: resolve the conflict on GitHub"; exit 11; fi
case "$head" in loop/*) ;; *) echo "the PR's branch $head is not one of the loop's: resolve the conflict on GitHub"; exit 11 ;; esac
gh repo clone "$REPO" /work/repo -- --quiet
cd /work/repo
git config user.name "vault-loop"
git config user.email "vault-loop@users.noreply.github.com"
git checkout -q "$head"
printf '%s' "$head" > /job/head.txt
printf '%s' "$base" > /job/base-branch.txt
git rev-parse HEAD > /job/before.txt
if git merge --no-edit "origin/$base" > /job/merge.log 2>&1; then echo "merged $base cleanly"; exit 0; fi
git diff --name-only --diff-filter=U > /job/conflicts.txt
if [ ! -s /job/conflicts.txt ]; then cat /job/merge.log; exit 1; fi
exit 10
'@
      if ($f.Code -eq 11) { return @{ Why = (("$($f.Out)".Trim() -split "`n")[-1].Trim()) } }
      if ($f.Code -notin 0, 10) { throw "updating the PR from its base failed (exit $($f.Code)): $("$($f.Out)".Trim())" }
      $base = (Get-Content -Raw (Join-Path $jobDir 'base-branch.txt')).Trim()
      $head = (Get-Content -Raw (Join-Path $jobDir 'head.txt')).Trim()
      $how = "git merged $base into it cleanly"
      $sid = ''
      if ($f.Code -eq 10) {
        $files = @(Get-Content (Join-Path $jobDir 'conflicts.txt') | Where-Object { "$_".Trim() })
        $claudeToken = Get-Secret 'claude-token' $null
        if (-not $claudeToken) { throw "no claude-token in $ConfigDir - run worker.ps1 -Install ... -Apply (it asks for it)" }
        Write-Utf8 (Join-Path $jobDir 'prompt.md') @"
You are the vault-loop agent, working unattended, resolving a merge conflict. Nobody will answer questions during this run.

# The pull request

$prUrl - $key $($item.name). Repository $repo, cloned at /work/repo (your working directory), on its branch $head.

# What happened

Another change was merged into $base first. The loop merged $base into this branch, and git could not combine these files on its own:

$(($files | ForEach-Object { "- $_" }) -join "`n")

The $base side is work that is already merged. The other side is this pull request's change.

# Rules

1. First read the repository's CLAUDE.md and follow it.
2. Resolve every conflict so both changes survive: keep what $base has and apply this pull request's change on top of it. Make no other change.
3. Run the repository's tests that can run here (there is no Docker inside this container).
4. Then ``git add`` the resolved files and finish the merge with ``git commit --no-edit``. Never push, never switch branches, never rebase, never abort the merge.
5. Never print, log or commit a secret or the contents of an environment variable.
6. If a conflict can't be resolved without guessing what someone meant: commit nothing, and write /job/result.md starting with the line "NEEDS YOU:" followed by your question.
7. Otherwise write /job/result.md: how each file was resolved, and which tests ran.
"@
        $c = Invoke-Agent 'update-code' @("${vol}:/work", "${jobDir}:/job", "${sessDir}:/home/node/.claude") @{ CLAUDE_CODE_OAUTH_TOKEN = $claudeToken } @'
cd /work/repo
# 30 minutes at most: a conflict fix is small
timeout 30m claude -p "$(cat /job/prompt.md)" --output-format json --dangerously-skip-permissions > /job/claude.json
echo $? > /job/claude.exit
exit 0
'@
        if ($c.Code -ne 0) { throw "the resolve step failed to start (exit $($c.Code)): $("$($c.Out)".Trim())" }
        $cjPath = Join-Path $jobDir 'claude.json'
        $cj = if (Test-Path $cjPath) { try { Get-Content -Raw $cjPath | ConvertFrom-Json } catch { $null } } else { $null }
        $sid = if ($cj) { "$($cj.session_id)" } else { '' }
        if (-not $cj -or $cj.is_error) {
          $err = if ($cj) { "$($cj.result) $($cj.errors -join ' ')".Trim() } else { 'no result from claude' }
          return @{ Why = "the PR conflicts with $base in $($files -join ', '), and Claude could not resolve it: $err (session $sid)" }
        }
        $resPath = Join-Path $jobDir 'result.md'
        $result = if (Test-Path $resPath) { (Get-Content -Raw $resPath).Trim() } else { '' }
        if ($result -match '^NEEDS YOU:') {
          return @{ Why = "the PR conflicts with $base in $($files -join ', '), and Claude asks: $(($result -replace '^NEEDS YOU:\s*', '')) (session $sid)" }
        }
        $how = "Claude resolved the conflicts in $($files -join ', ') (session $sid)"
      }
      $p = Invoke-Agent 'update-push' @("${vol}:/work", "${jobDir}:/job") @{ GH_TOKEN = $ghToken } @'
set -e
cd /work/repo
base=$(cat /job/base-branch.txt)
if [ -n "$(git diff --name-only --diff-filter=U)" ]; then echo "some files are still unmerged"; exit 12; fi
if git rev-parse -q --verify MERGE_HEAD >/dev/null; then echo "the merge was not committed"; exit 12; fi
left=""
if [ -s /job/conflicts.txt ]; then
  while IFS= read -r f; do
    if [ -f "$f" ] && grep -qE '^(<<<<<<<|>>>>>>>)( |$)' "$f"; then left="$left $f"; fi
  done < /job/conflicts.txt
fi
if [ -n "$left" ]; then echo "conflict markers are left in:$left"; exit 12; fi
if ! git merge-base --is-ancestor "origin/$base" HEAD; then echo "$base is not merged into the branch"; exit 12; fi
if [ "$(git rev-parse HEAD)" = "$(cat /job/before.txt)" ]; then echo "the branch already has $base"; exit 13; fi
gh auth setup-git
git push -q origin "HEAD:refs/heads/$(cat /job/head.txt)"
echo "pushed"
'@
      if ($p.Code -eq 13) { return @{ Same = $true } }
      if ($p.Code -eq 12) { return @{ Why = "the conflict fix was not clean: $(("$($p.Out)".Trim() -split "`n")[-1].Trim())$(if ($sid) { " (session $sid)" })" } }
      if ($p.Code -ne 0) { throw "pushing the updated PR branch failed (exit $($p.Code)): $("$($p.Out)".Trim())" }
      return @{ How = $how }
    } finally {
      foreach ($fn in 'result.md', 'claude.json', 'prompt.md', 'conflicts.txt', 'merge.log') { $q = Join-Path $jobDir $fn; if (Test-Path $q) { Copy-Item $q $sessDir -Force } }
      & $docker volume rm -f $vol 2>&1 | Out-Null
      Remove-Item -Recurse -Force $jobDir -ErrorAction SilentlyContinue
    }
  }

  # An item moved to Merge: squash-merge its linked PR, delete the loop/ branch,
  # move the item to Done and the note to done (fixed for an error). Anything
  # that stops the merge (no PR, conflicts, failing checks) -> Needs you.
  # -Auto (the worker moved a build item to Merge itself, auto-merge on): checks
  # still running leave it in Merge, retried later, for at most autoMergeWaitSeconds.
  function Invoke-Merge($job, [switch]$Auto) {
    $f = Find-PlaneItem "$($job.ref)"
    if (-not $f) {
      # A deleted item's pending auto-merge would be retried every run.
      try { Set-PendingMerge "$($job.ref)" $null } catch { Log "  (could not clear the pending merge of $($job.ref): $($_.Exception.Message))" }
      return @{ status = 'done'; detail = "Plane item $($job.ref) not found (deleted?)" }
    }
    $proj = $f.proj; $item = $f.item; $key = $f.key; $itemUrl = $f.url
    $script:mergeTried["$($item.id)"] = $true   # the dispatcher retries pending merges not tried this run
    $pending = (Get-State).pendingMerges
    $since = if ($pending -and $pending.ContainsKey("$($item.id)")) { [long]$pending["$($item.id)"] } else { $null }
    # The owner's own move to Merge, or a pending merge that started as one.
    $byOwner = ((-not $Auto) -and $null -eq $since) -or (@((Get-State).ownerMerges) -contains "$($item.id)")
    # Plane's webhook for the worker's own move to Merge queues a plane-merge job too:
    # while the item is pending, that job is an auto-merge as well.
    if ($null -ne $since) { $Auto = $true }
    if ($f.state -ne 'Merge') {
      if ($null -ne $since) { Set-PendingMerge "$($item.id)" $null }
      return @{ status = 'done'; detail = "${key} is '$($f.state)', not Merge: skipped" }
    }
    $needsYou = {
      param([string]$why, [string]$status)
      try {
        Set-PendingMerge "$($item.id)" $null
        Set-ItemState $proj $item 'Needs you' | Out-Null; Add-ItemComment $proj $item "vault-loop could not merge: $why" | Out-Null
        Update-TicketNote $item @{} "needs you on ${key}: could not merge - $why" $null | Out-Null
      } catch { Log "  (could not move $key to Needs you: $($_.Exception.Message))" }
      return @{ status = $status; detail = "${key}: not merged - $why"
                alert = @{ title = "Needs you: $key"; msg = "Not merged: $why"; priority = 'high'; tags = 'raising_hand'; click = $itemUrl } }
    }
    try {
      # An auto-merge re-reads the Build plan's comments: the owner may have turned it off
      # since the item went to Merge.
      if ($Auto -and -not $byOwner) {
        $b = Get-Build $proj
        if (-not $b -or -not $b.AutoMerge) {
          Set-PendingMerge "$($item.id)" $null
          Set-ItemState $proj $item 'In review'
          Add-ItemComment $proj $item 'vault-loop: auto-merge is off for this build - review it and move it to Merge'
          return @{ status = 'done'; detail = "${key}: auto-merge is off for this build; back to In review" }
        }
      }
      $row = @(Read-Registry $registryPath) | Where-Object { $_.Identifier -eq $proj.identifier } | Select-Object -First 1
      if (-not $row -or -not @($row.Repos).Count) { return & $needsYou "$($proj.identifier) has no repo in the registry" 'done' }
      $prs = @(Get-All "/projects/$($proj.id)/issues/$($item.id)/links/" | ForEach-Object { "$($_.url)".TrimEnd('/') } |
               Where-Object { $_ -match '^https://github\.com/[^/]+/[^/]+/pull/\d+$' } | Select-Object -Unique)
      # No PR: the work may be commits made on this PC and never pushed. Your move to Merge
      # pushes them (never for an auto-merge, which always has its PR).
      if ($prs.Count -eq 0 -and -not $Auto) {
        $pick = Resolve-ItemRepo $proj $item $row
        if (-not $pick.Repo) { return & $needsYou "no pull request is linked, and $(if ($pick.Split) { 'a split item has nothing to push itself: merge its per-repo sub-items' } else { $pick.Why })" 'done' }
        return Invoke-LocalPush $pick.Repo $proj $item $key $itemUrl $needsYou
      }
      if ($prs.Count -eq 0) { return & $needsYou 'no pull request is linked on the item' 'done' }
      if ($prs.Count -gt 1) { return & $needsYou "several pull requests are linked ($($prs -join ', ')): remove all but one" 'done' }
      $prUrl = $prs[0]
      $prRepo = ([regex]::Match($prUrl, 'github\.com/([^/]+/[^/]+)/pull/')).Groups[1].Value
      # Any of the system's registry repos (the PR itself says which one); never another.
      if (-not @($row.Repos | Where-Object { "$_" -ieq $prRepo }).Count) { return & $needsYou "the linked PR is in $prRepo, which is not one of $($row.System)'s repos ($($row.Repos -join ', '))" 'done' }
      $ghToken = Get-Secret 'github-token' 'gh auth token'
      if (-not $ghToken) { throw "no GitHub token: put one in $ConfigDir\github-token or sign in with gh" }

      # Exit 5 conflicts, 6 checks failing, 7 closed unmerged, 8 checks still running,
      # 9 GitHub has not worked out yet whether the PR can merge (right after another merge).
      # AUTO (an auto-merge): no check registered yet while the repo has workflows counts as
      # still running, so a PR is not merged before CI has started. A repo without
      # workflows (or the owner's own Merge) merges as before.
      $menv = @{ GH_TOKEN = $ghToken; PR = $prUrl; REPO = $prRepo }
      if ($Auto) { $menv.AUTO = '1' }
      $m = Invoke-Agent 'merge' @() $menv @'
set -e
info=$(gh pr view "$PR" --json state,mergeable,headRefName,statusCheckRollup)
state=$(jq -r .state <<<"$info")
branch=$(jq -r .headRefName <<<"$info")
if [ "$state" = CLOSED ]; then echo "the PR was closed without merging"; exit 7; fi
if [ "$state" = OPEN ]; then
  tries=0
  while [ "$(jq -r .mergeable <<<"$info")" = UNKNOWN ] && [ "$tries" -lt 6 ]; do
    sleep 5; tries=$((tries + 1))
    info=$(gh pr view "$PR" --json state,mergeable,headRefName,statusCheckRollup)
  done
  if [ "$(jq -r .mergeable <<<"$info")" = CONFLICTING ]; then echo "the PR has conflicts with its base branch"; exit 5; fi
  if [ "$(jq -r .mergeable <<<"$info")" = UNKNOWN ]; then echo "GitHub has not worked out yet whether the PR can merge"; exit 9; fi
  bad=$(jq '[.statusCheckRollup[]? | (.conclusion // .state // "") | select(test("FAILURE|ERROR|CANCELLED|TIMED_OUT|ACTION_REQUIRED|STARTUP_FAILURE"))] | length' <<<"$info")
  if [ "$bad" -gt 0 ]; then echo "$bad check(s) failed on the PR"; exit 6; fi
  running=$(jq '[.statusCheckRollup[]? | select((.status // "COMPLETED") != "COMPLETED" or (.state // "") == "PENDING" or (.state // "") == "EXPECTED")] | length' <<<"$info")
  if [ "$running" -gt 0 ]; then echo "$running check(s) still running: move it to Merge again when they finish"; exit 8; fi
  if [ -n "$AUTO" ] && [ "$(jq '.statusCheckRollup | length' <<<"$info")" -eq 0 ]; then
    # a failed lookup counts as "has workflows": waiting is the safe side
    workflows=$(gh api "repos/$REPO/actions/workflows" --jq .total_count 2>/dev/null) || workflows=1
    case "$workflows" in ''|*[!0-9]*) workflows=1 ;; esac
    if [ "$workflows" -gt 0 ]; then echo "no checks have registered yet: waiting for CI"; exit 8; fi
  fi
  if ! out=$(gh pr merge "$PR" --squash 2>&1); then
    echo "$out"
    case "$out" in *"cannot be cleanly created"*|*"merge conflict"*) echo "the PR has conflicts with its base branch"; exit 5 ;; esac
    exit 1
  fi
  echo "merged"
else
  echo "already merged"
fi
case "$branch" in
  loop/*) if gh api -X DELETE "repos/$REPO/git/refs/heads/$branch" >/dev/null 2>&1; then echo "deleted branch $branch"; else echo "branch $branch was already gone"; fi ;;
esac
'@
      $out = "$($m.Out)".Trim()
      if (($m.Code -eq 8 -and $Auto) -or $m.Code -eq 9) {
        $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        $first = if ($null -ne $since) { $since } else { $now }
        if ($now - $first -ge $autoMergeWait) {
          $for = if ($autoMergeWait % 3600 -eq 0) { "$($autoMergeWait / 3600) hours" } else { "$autoMergeWait seconds" }
          return & $needsYou "checks still running after $for" 'done'
        }
        Set-PendingMerge "$($item.id)" $first -Owner:$byOwner
        $what = if ($m.Code -eq 9) { 'GitHub is still working out whether it can merge' } else { 'checks still running' }
        return @{ status = 'done'; detail = "${key}: $what; the merge is retried later" }
      }
      # Conflicts: bring the PR up to date with its base and retry once its checks have run.
      if ($m.Code -eq 5) {
        $fixes = [int]$(if ((Get-State).conflictFixes) { (Get-State).conflictFixes["$($item.id)"] } else { 0 })
        if ($fixes -ge $MaxConflictFixes) { return & $needsYou "the PR still conflicts with its base after $fixes update(s) by the loop: resolve it on GitHub" 'done' }
        $u = Update-PrBranch $item $key $prUrl $prRepo $ghToken
        if ($u.Why) { return & $needsYou $u.Why 'done' }
        $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        Set-PendingMerge "$($item.id)" $now -Owner:$byOwner
        Add-ConflictFix "$($item.id)"
        if ($u.Same) { return @{ status = 'done'; detail = "${key}: GitHub reported a conflict, but the branch already has its base; the merge is retried later" } }
        Add-ItemComment $proj $item "vault-loop: the PR conflicted with its base branch (another change merged first). $($u.How), and the branch is pushed. The merge is retried once its checks have run."
        Update-TicketNote $item @{} "updated the PR for ${key} from its base: $($u.How); merging when its checks pass" $null
        return @{ status = 'done'; detail = "${key}: PR updated from its base ($($u.How)); the merge is retried later"
                  alert = @{ title = "PR updated: $key"; msg = "Conflict fixed: $($u.How). Merging when checks pass."; priority = 'low'; tags = 'arrows_counterclockwise'; click = $prUrl } }
      }
      if ($m.Code -in 5, 6, 7, 8) { return & $needsYou (($out -split "`n")[-1].Trim()) 'done' }
      if ($m.Code -ne 0) { throw "merge failed (exit $($m.Code)): $out" }

      $how = if ($out -match 'already merged') { 'was already merged' } else { 'merged (squash)' }
      $br = if ($out -match 'deleted branch (\S+)') { "; deleted branch $($Matches[1])" } else { '' }
      Set-ItemState $proj $item 'Done'
      Add-ItemComment $proj $item "vault-loop: $prUrl $how$br."
      Update-TicketNote $item @{ status = 'done' } "merged ${key}: [$prUrl]($prUrl)" $null
      Complete-SplitParent $proj $item
      # Last and on its own: the PR is merged, so a failed state write must not send it to Needs you.
      try { Set-PendingMerge "$($item.id)" $null } catch { Log "  (could not clear the pending merge of ${key}: $($_.Exception.Message))" }
      return @{ status = 'done'; detail = "${key}: $prUrl $how$br"
                alert = @{ title = "Merged: $key"; msg = "$($item.name)"; priority = 'default'; tags = 'tada'; click = $prUrl } }
    } catch {
      $err = "$($_.Exception.Message)"
      if ($err.Length -gt 1500) { $err = $err.Substring(0, 1500) + '...' }
      return & $needsYou $err 'failed'
    }
  }

  # ---- Merge with no PR: push the PC's unpushed commits ----
  # The folders searched for a system's local checkout: config checkoutsRoot, else the folder
  # that holds this vault-loop checkout (Documents\Claudecode).
  $checkoutsRoot = if ($cfg.checkoutsRoot) { $cfg.checkoutsRoot } else { Split-Path (Split-Path $PSScriptRoot) }

  # git on this PC, the GitHub token as an HTTP header from the environment (never on the
  # command line, never prompting). Returns @{ Code; Out }.
  function Invoke-Git([string]$path, [string[]]$gitArgs, [string]$token) {
    $keep = @{}
    $set = @{ GIT_TERMINAL_PROMPT = '0' }
    if ($token) {
      $b64 = [Convert]::ToBase64String([System.Text.Encoding]::ASCII.GetBytes("x-access-token:$token"))
      $set += @{ GIT_CONFIG_COUNT = '1'; GIT_CONFIG_KEY_0 = 'http.https://github.com/.extraheader'; GIT_CONFIG_VALUE_0 = "AUTHORIZATION: basic $b64" }
    }
    foreach ($k in $set.Keys) { $keep[$k] = [Environment]::GetEnvironmentVariable($k); [Environment]::SetEnvironmentVariable($k, $set[$k]) }
    try {
      $out = & git -C $path @gitArgs 2>&1 | Out-String
      return @{ Code = $LASTEXITCODE; Out = $out.Trim() }
    } finally { foreach ($k in $keep.Keys) { [Environment]::SetEnvironmentVariable($k, $keep[$k]) } }
  }

  # The top-level folders under $checkoutsRoot whose origin is github.com/<repo> (any URL form).
  # Which of a system's repos an item is for: @{ Repo } | @{ Split } | @{ Why }.
  # One repo: that one. Several: the item's own 'Repo: owner/name' line (a sub-item made by
  # a split carries one), else the owner's newest comment that answers - naming exactly one
  # of the repos (full or short name) picks it, 'split' asks for one sub-item per repo.
  # Without this a multi-repo item went back to Needs you on every approval and the
  # owner's reply was never read (CAT, 2026-12-08).
  function Resolve-ItemRepo($proj, $item, $row) {
    $repos = @($row.Repos)
    if ($repos.Count -eq 0) { return @{ Why = "$($row.System) has no repo yet" } }
    if ($repos.Count -eq 1) { return @{ Repo = "$($repos[0])" } }
    $desc = ConvertFrom-Html "$($item.description_html)"
    if ($desc -match '(?m)^\s*Repo:\s*([\w.-]+/[\w.-]+)\s*$') {
      $want = $Matches[1]; $hit = @($repos | Where-Object { "$_" -ieq $want })
      if ($hit.Count) { return @{ Repo = "$($hit[0])" } }
    }
    $me = "$((Get-Me).id)"
    # Newest first: by created_at (ISO, so it sorts as text), list order reversed for ties.
    $all = @(Get-All "/projects/$($proj.id)/issues/$($item.id)/comments/" | Where-Object { "$($_.created_by)" -ne $me })
    [array]::Reverse($all)
    $mine = @($all | Sort-Object { "$($_.created_at)" } -Descending -Stable)
    foreach ($c in $mine) {
      $ans = Get-RepoAnswer (ConvertFrom-Html "$($c.comment_html)") $repos
      if ($ans) { return $ans }
    }
    $short = ($repos | ForEach-Object { ($_ -split '/')[-1] }) -join ' or '
    return @{ Why = "$($row.System) has $($repos.Count) repos ($($repos -join ', ')). Comment the repo to use ($short), or 'split' for one sub-item per repo, then approve it again" }
  }

  # Split an approved multi-repo item: one sub-item per repo, each Approved with a
  # 'Repo:' line, so each is coded and reviewed on its own. Idempotent: a sub-item that
  # exists already (same external id) is kept. The parent waits in Agent working and
  # closes when every sub-item is Done (Complete-SplitParent).
  function Split-ItemPerRepo($proj, $item, $row, [string]$key) {
    $approved = @(Get-All "/projects/$($proj.id)/states/") | Where-Object { $_.name -eq 'Approved' } | Select-Object -First 1
    if (-not $approved) { throw "$($proj.identifier) has no Approved state" }
    $kids = @(Get-All "/projects/$($proj.id)/issues/") | Where-Object { "$($_.parent)" -eq "$($item.id)" }
    $base = if ($item.external_source -eq 'vault-loop' -and $item.external_id) { "$($item.external_id)" } else { "plane/$($item.id)" }
    $labels = @(if ($item.PSObject.Properties.Name -contains 'labels') { @($item.labels) | ForEach-Object { if ($_ -is [string]) { $_ } else { "$($_.id)" } } })
    $made = @()
    foreach ($r in @($row.Repos)) {
      # '#split#' keeps a third '#' part: Update-TicketNote then logs on the ticket note
      # without marking it done - the parent does that when it closes.
      $ext = "$base#split#$r"
      $old = $kids | Where-Object { "$($_.external_id)" -eq $ext } | Select-Object -First 1
      if ($old) { $made += "$($proj.identifier)-$($old.sequence_id)"; continue }
      $b = @{ name = "$($item.name) ($(($r -split '/')[-1]))"; state = $approved.id; parent = "$($item.id)"; labels = $labels
              description_html = "$($item.description_html)<p>Repo: $r</p>"
              priority = $(if ($item.priority) { "$($item.priority)" } else { 'none' })
              external_source = $(if ($item.external_source -eq 'vault-loop') { 'vault-loop' } else { 'vault-loop-split' }); external_id = $ext }
      $new = Invoke-Plane POST "/projects/$($proj.id)/issues/" $b
      $made += "$($proj.identifier)-$($new.sequence_id)"
    }
    Set-ItemState $proj $item 'Agent working'
    Add-ItemComment $proj $item "vault-loop: split per repo into $($made -join ', '). Each is coded on its own; this item closes when they are all Done."
    Update-TicketNote $item @{ status = 'in-progress' } "split ${key} per repo: $($made -join ', ')" $null
    return $made
  }

  # A sub-item of a split went Done: when all its siblings are Done too, close the parent.
  # Best-effort - the merge that called it has already succeeded.
  function Complete-SplitParent($proj, $item) {
    try {
      if ("$($item.external_id)" -notmatch '#split#' -or -not $item.parent) { return }
      $all = @(Get-All "/projects/$($proj.id)/issues/")
      $parent = $all | Where-Object { "$($_.id)" -eq "$($item.parent)" } | Select-Object -First 1
      if (-not $parent) { return }
      $done = @(Get-All "/projects/$($proj.id)/states/") | Where-Object { $_.name -eq 'Done' } | Select-Object -First 1
      $kids = @($all | Where-Object { "$($_.parent)" -eq "$($parent.id)" -and "$($_.external_id)" -match '#split#' })
      if (-not $done -or -not $kids.Count) { return }
      if (@($kids | Where-Object { "$($_.id)" -ne "$($item.id)" -and "$($_.state)" -ne "$($done.id)" }).Count) { return }
      if ("$($parent.state)" -eq "$($done.id)") { return }
      $pkey = "$($proj.identifier)-$($parent.sequence_id)"
      Set-ItemState $proj $parent 'Done'
      Add-ItemComment $proj $parent "vault-loop: every per-repo sub-item is Done."
      Update-TicketNote $parent @{ status = 'done' } "done ${pkey}: every per-repo sub-item is Done" $null
      Log "  closed ${pkey}: its per-repo sub-items are all Done"
    } catch { Log "  (could not close the split parent of $($item.id): $($_.Exception.Message))" }
  }

  function Find-Checkouts([string]$repo) {
    $want = [regex]::Escape($repo.ToLowerInvariant())
    return @(Get-ChildItem -LiteralPath $checkoutsRoot -Directory -ErrorAction SilentlyContinue | Where-Object {
      (Test-Path -LiteralPath (Join-Path $_.FullName '.git')) -and
      ((& git -C $_.FullName remote get-url origin 2>$null) -replace '\\', '/').ToLowerInvariant() -match "[/:]$want(\.git)?/?$"
    } | ForEach-Object { $_.FullName })
  }

  # The owner moved an item with no PR to Merge: push the commits the local checkout's default
  # branch has and GitHub doesn't, as a fast-forward (never a force push), then Done.
  function Invoke-LocalPush([string]$repo, $proj, $item, [string]$key, [string]$itemUrl, [scriptblock]$needsYou) {
    $dirs = @(Find-Checkouts $repo)
    if (-not $dirs.Count) { return & $needsYou "no pull request is linked, and there is no local checkout of $repo in $checkoutsRoot to push from" 'done' }
    if ($dirs.Count -gt 1) { return & $needsYou "no pull request is linked, and several local checkouts of $repo exist ($($dirs -join ', ')): keep one" 'done' }
    $path = $dirs[0]
    $token = Get-Secret 'github-token' 'gh auth token'
    if (-not $token) { throw "no GitHub token: put one in $ConfigDir\github-token or sign in with gh" }
    $f = Invoke-Git $path @('fetch', '-q', 'origin') $token
    if ($f.Code -ne 0) { throw "git fetch in $path failed: $($f.Out)" }
    $h = Invoke-Git $path @('symbolic-ref', '--short', 'refs/remotes/origin/HEAD') $null
    $branch = if ($h.Code -eq 0 -and $h.Out -match '^origin/(.+)$') { $Matches[1] } else { 'main' }
    if ((Invoke-Git $path @('rev-parse', '--verify', '-q', "refs/heads/$branch") $null).Code -ne 0) {
      return & $needsYou "no pull request is linked, and $path has no local $branch branch" 'done'
    }
    $ahead = [int](Invoke-Git $path @('rev-list', '--count', "origin/$branch..$branch") $null).Out
    if ($ahead -eq 0) { return & $needsYou "no pull request is linked, and $path has nothing unpushed on $branch" 'done' }
    if ((Invoke-Git $path @('merge-base', '--is-ancestor', "origin/$branch", $branch) $null).Code -ne 0) {
      $behind = (Invoke-Git $path @('rev-list', '--count', "$branch..origin/$branch") $null).Out
      return & $needsYou "$path's $branch and GitHub have diverged ($ahead local, $behind on GitHub): pull and resolve it there, then move it to Merge again" 'done'
    }
    $from = (Invoke-Git $path @('rev-parse', '--short', "origin/$branch") $null).Out
    $to = (Invoke-Git $path @('rev-parse', '--short', $branch) $null).Out
    $list = (Invoke-Git $path @('log', '--format=%h %s', "origin/$branch..$branch") $null).Out -split "`r?`n" | Where-Object { $_ }
    $p = Invoke-Git $path @('push', '-q', 'origin', "refs/heads/${branch}:refs/heads/$branch") $token
    if ($p.Code -ne 0) { throw "git push from $path failed: $($p.Out)" }
    $what = "pushed $ahead local commit(s) from $path to $repo $branch ($from..$to)"
    Set-ItemState $proj $item 'Done'
    Add-ItemComment $proj $item ("vault-loop: $what`n" + (($list | ForEach-Object { "- $_" }) -join "`n"))
    Update-TicketNote $item @{ status = 'done' } "merged ${key}: $what" $null
    Complete-SplitParent $proj $item
    return @{ status = 'done'; detail = "${key}: $what"
              alert = @{ title = "Pushed: $key"; msg = "$($item.name): $ahead commit(s) to $repo"; priority = 'default'; tags = 'tada'; click = $itemUrl } }
  }

  function Invoke-Coding($job) {
    $f = Find-PlaneItem "$($job.ref)"
    if (-not $f) { return @{ status = 'done'; detail = "Plane item $($job.ref) not found (deleted?)" } }
    # n8n queues a plane-item job when Plane's event had no state name: it may be a merge.
    if ($f.state -eq 'Merge') { return Invoke-Merge $job }
    $proj = $f.proj; $item = $f.item; $key = $f.key; $itemUrl = $f.url; $stateName = $f.state
    if ($stateName -ne 'Approved') { return @{ status = 'done'; detail = "${key} is '$stateName', not Approved: skipped" } }
    # Builds first: a Build plan has no registry Repo until its repo is created.
    $labels = @(Get-ItemLabels $proj $item)
    if ($labels -contains 'build-plan') { return Invoke-BuildStart $job $f }
    if ($labels -contains 'decision') { return Invoke-Decision $f }
    # The Release gate is the owner's: never coded, no containers, no cap.
    if ($labels -contains 'release-gate') {
      Set-ItemState $proj $item 'Needs you'
      Add-ItemComment $proj $item 'vault-loop: the Release gate is never coded - deploy, tick the checklist, then move it to Done'
      return @{ status = 'done'; detail = "${key}: the Release gate is never coded; back to Needs you"; outcome = 'needs-you' }
    }

    $row = @(Read-Registry $registryPath) | Where-Object { $_.Identifier -eq $proj.identifier } | Select-Object -First 1
    $pick = if ($row) { Resolve-ItemRepo $proj $item $row } else { @{ Why = "project $($proj.identifier) is not in the registry" } }
    if ($pick.Split) {
      $made = Split-ItemPerRepo $proj $item $row $key
      return @{ status = 'done'; detail = "${key}: split per repo into $($made -join ', ')" }
    }
    $why = $pick.Why
    if ($why) {
      Set-ItemState $proj $item 'Needs you'; Add-ItemComment $proj $item "vault-loop: $why."
      Update-TicketNote $item @{} "needs you on ${key}: $why" $null
      return @{ status = 'done'; detail = "${key}: needs you - $why"; outcome = 'needs-you'
                alert = @{ title = "Needs you: $key"; msg = $why; priority = 'high'; tags = 'raising_hand'; click = $itemUrl } }
    }
    # Everything above uses no Claude, so it ran even while coding waits. From here it is a
    # coding run: the daily cap, a usage-limit pause and one per run apply, and a job that
    # must wait goes back to the queue. Run now's "Start a Plane item" (source run-now) is the
    # owner's own start: it skips the cap and one-per-run, never a usage-limit pause.
    $block = Get-CodingBlock
    if ($job.source -eq 'run-now') { if ($block -notlike 'paused*') { $block = $null } }
    elseif ($script:codedThisRun) { $block = 'one coding job per run' }
    if ($block) { return @{ status = 'queued'; detail = "${key} waits: $block"; waits = $block } }
    $claudeToken = Get-Secret 'claude-token' $null
    $ghToken = Get-Secret 'github-token' 'gh auth token'
    if (-not $claudeToken) { throw "no claude-token in $ConfigDir - run worker.ps1 -Install ... -Apply (it asks for it)" }
    if (-not $ghToken) { throw "no GitHub token: put one in $ConfigDir\github-token or sign in with gh" }

    $repo = $pick.Repo
    $slug =(($item.name.ToLower() -replace '[^a-z0-9]+', '-').Trim('-'))
    if ($slug.Length -gt 40) { $slug = $slug.Substring(0, 40).Trim('-') }
    $branch = "loop/$($key.ToLower())-$slug"
    $s = Get-State
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $s.codingStarts = @(@($s.codingStarts | Where-Object { [long]$_ -ge $now - 7 * 86400 }) + $now)
    Save-State $s
    $script:codedThisRun = $true
    Set-ItemState $proj $item 'Agent working'
    Update-TicketNote $item @{ status = 'in-progress' } "agent working on $key" $null

    $jobDir = Join-Path $jobsDir "$($job.id)"
    $sessDir = Join-Path $sessionsDir "$key-job$($job.id)"
    New-Item -ItemType Directory -Force -Path $jobDir, $sessDir | Out-Null
    $vol = "vault-loop-job-$($job.id)"
    & $docker volume create $vol | Out-Null
    try {
      # A build item (in one of its project's Modules) gets the build's context and may
      # auto-merge; an item with no Module is an ordinary item. If the build can't be read,
      # a build project's item takes the Needs-you path below; in a project with no Build
      # plan the item is ordinary.
      $build = $null
      try { $build = Get-Build $proj -NoAutoMerge }   # auto-merge is read after the PR opens
      catch {
        $buildErr = $_
        $isBuild = try { Test-BuildProject $proj } catch { $true }
        if ($isBuild) { throw $buildErr }
        Log "  (could not read the build of $($proj.identifier), which has no Build plan, so $key is an ordinary item: $($buildErr.Exception.Message))"
      }
      if (-not (Get-BuildModule $build $item)) { $build = $null }

      $vaultDir = if ($row.Vault) { Join-Path $vaultsRoot $row.Vault } else { $null }
      $desc = ConvertFrom-Html "$($item.description_html)"
      $standards = if ($cfg.standards -and (Test-Path -LiteralPath $cfg.standards -PathType Container)) { $cfg.standards } else { $null }
      $standardsText = if ($standards) { "`n" + (Get-StandardsPrompt $standards (Get-ItemRequirementIds $desc) $row.System) + "`n" } else { '' }
      $buildText = if ($build) { "`n" + (Get-BuildPromptSection $build $item) + "`n" } else { '' }
      Write-Utf8 (Join-Path $jobDir 'prompt.md') @"
You are the vault-loop coding agent, working unattended. Nobody will answer questions during this run.

# Work item $key - $($item.name)

$desc
$standardsText$buildText
# Where you are

- Repository: $repo, cloned at /work/repo (your working directory), on branch $branch.
- The system's Obsidian vault (notes about this system): $(if ($vaultDir) { '/vault' } else { 'none for this system' }).

# Rules

1. First read the repository's CLAUDE.md and its README or handover docs, and follow them.
2. Do only this work item. $(if ($build) { 'Ideas outside it go in /job/proposed.json (see Scope above), not into the code or /job/result.md.' } else { 'Ideas outside it go under "Follow-ups" in /job/result.md, not into the code.' })
3. Run the repository's tests that can run here (there is no Docker inside this container). Say which ran, and which could not and why.
4. Commit your work on the current branch with clear messages. Never push, never switch branches, never touch other repositories.
5. Never print, log or commit a secret or the contents of an environment variable.
6. $(if ($vaultDir) { 'Read /vault to orient. After the change, correct the notes in /vault that the change made wrong. Do not add new notes. List every note you edited.' } else { 'There is no vault for this system.' })
7. Finish by writing /job/result.md: a short summary for the pull request - what changed and why, tests run, vault notes edited$(if (-not $build) { ', follow-ups' }).
8. If the item is unclear, too big for one change, or blocked: do not guess. Commit nothing, and write /job/result.md starting with the line "NEEDS YOU:" followed by your question.
"@

      $f = Invoke-Agent 'fetch' @("${vol}:/work", "${jobDir}:/job") @{ GH_TOKEN = $ghToken; REPO = $repo; BRANCH = $branch } @'
set -e
gh repo clone "$REPO" /work/repo -- --quiet
cd /work/repo
git checkout -q -b "$BRANCH"
git config user.name "vault-loop"
git config user.email "vault-loop@users.noreply.github.com"
git rev-parse HEAD > /job/base.txt
'@
      if ($f.Code -ne 0) { throw "fetch failed (exit $($f.Code)): $($f.Out.Trim())" }

      $mounts = @("${vol}:/work", "${jobDir}:/job", "${sessDir}:/home/node/.claude")
      if ($vaultDir -and (Test-Path -LiteralPath $vaultDir)) { $mounts += "${vaultDir}:/vault" }
      if ($standards) { $mounts += "${standards}:/standards:ro" }
      # Moving the item to Needs you while this runs stops it (only this step: the
      # others are short).
      $c = Invoke-Agent 'code' $mounts @{ CLAUDE_CODE_OAUTH_TOKEN = $claudeToken } -Watch { Test-StoppedByOwner $proj $item } @'
cd /work/repo
# 90 minutes at most: n8n marks a job failed after 2 hours without a report
timeout 90m claude -p "$(cat /job/prompt.md)" --output-format json --dangerously-skip-permissions > /job/claude.json
echo $? > /job/claude.exit
exit 0
'@
      if ($c.Stopped) {
        Add-ItemComment $proj $item "vault-loop: stopped by you"
        Update-TicketNote $item @{ status = 'queued' } "stopped by you" $null
        $s = Get-State; $s.stopped = @(@($s.stopped | Where-Object { $_ }) + "$($item.id)" | Select-Object -Unique); Save-State $s
        return @{ status = 'done'; detail = "${key}: stopped by you"; outcome = 'stopped'
                  alert = @{ title = "Stopped: $key"; priority = 'default'; tags = 'stop_sign' } }
      }
      if ($c.Code -ne 0) { throw "code step failed to start (exit $($c.Code)): $($c.Out.Trim())" }
      $cjPath = Join-Path $jobDir 'claude.json'
      $cj = if (Test-Path $cjPath) { try { Get-Content -Raw $cjPath | ConvertFrom-Json } catch { $null } } else { $null }
      $sid = if ($cj) { $cj.session_id } else { '' }
      $claudeText = if ($cj) { "$($cj.result) $($cj.errors -join ' ')" } else { '' }
      if ($cj -and $cj.credential_expires_at) {
        $exp = [DateTimeOffset]::FromUnixTimeSeconds([long]$cj.credential_expires_at).LocalDateTime
        if ($exp -lt (Get-Date).AddDays(30)) { Log "  WARNING: the Claude token expires $($exp.ToString('yyyy-MM-dd')) - renew it (docs/PHASE4.md)" }
      }
      if (-not $cj -or $cj.is_error) {
        if ($claudeText -match '(?i)limit') {
          $until = Get-ResetTime $claudeText
          $s = Get-State; $s.pausedUntil = ([DateTimeOffset]$until).ToUnixTimeSeconds(); Save-State $s
          $msg = "Claude's usage limit was hit; coding paused until $($until.ToString('yyyy-MM-dd HH:mm')), then $key is retried"
          # After the report: back to Approved re-queues it through Plane's webhook.
          return @{ status = 'failed'; detail = "${key}: $msg"; requeue = @{ proj = $proj; item = $item; msg = $msg }
                    outcome = 'limit'; claude = $cj
                    alert = @{ title = "Coding paused: usage limit"; msg = $msg; priority = 'default'; tags = 'hourglass'; click = $itemUrl } }
        }
        $err = if ($cj) { $claudeText.Trim() } else { 'no result from claude' }
        Set-ItemState $proj $item 'Needs you'; Add-ItemComment $proj $item "vault-loop: the coding run failed: $err (session $sid)"
        Update-TicketNote $item @{ status = 'queued' } "needs you on ${key}: the coding run failed (session $sid)" $null
        return @{ status = 'failed'; detail = "${key}: claude failed: $err"; outcome = 'error'; claude = $cj
                  alert = @{ title = "Coding failed: $key"; msg = $err; priority = 'high'; tags = 'x'; click = $itemUrl } }
      }

      $resPath = Join-Path $jobDir 'result.md'
      $result = if (Test-Path $resPath) { (Get-Content -Raw $resPath).Trim() } else { '' }
      if ($result -match '^NEEDS YOU:') {
        $q = ($result -replace '^NEEDS YOU:\s*', '')
        Set-ItemState $proj $item 'Needs you'; Add-ItemComment $proj $item "vault-loop needs you: $q"
        Update-TicketNote $item @{ status = 'queued' } "needs you on ${key}: see the Plane comment (session $sid)" $null
        return @{ status = 'done'; detail = "${key}: needs you - $(($q -split "`n")[0])"; outcome = 'needs-you'; claude = $cj
                  alert = @{ title = "Needs you: $key"; msg = $q; priority = 'high'; tags = 'raising_hand'; click = $itemUrl } }
      }

      Write-Utf8 (Join-Path $jobDir 'pr.md') ("$(if ($result) { $result } else { '(The agent wrote no summary.)' })`n`n---`nPlane: [$key]($itemUrl)`nClaude Code session: ``$sid```n`n🤖 Generated with [Claude Code](https://claude.com/claude-code)`n")
      $pub = Invoke-Agent 'publish' @("${vol}:/work", "${jobDir}:/job") @{ GH_TOKEN = $ghToken; BRANCH = $branch; TITLE = "$key $($item.name)" } @'
set -e
cd /work/repo
n=$(git rev-list --count "$(cat /job/base.txt)"..HEAD)
[ "$n" -gt 0 ] || exit 3
gh auth setup-git
git push -q -u origin "$BRANCH"
gh pr create --head "$BRANCH" --title "$TITLE" --body-file /job/pr.md > /job/pr-url.txt
'@
      if ($pub.Code -eq 3) {
        Set-ItemState $proj $item 'Needs you'; Add-ItemComment $proj $item "vault-loop: the agent finished without committing a change. Its notes: $result"
        Update-TicketNote $item @{ status = 'queued' } "needs you on ${key}: no change was made (session $sid)" $null
        return @{ status = 'done'; detail = "${key}: no commits - needs you"; outcome = 'no-change'; claude = $cj
                  alert = @{ title = "Needs you: $key"; msg = "The agent made no change. Its notes: $result"; priority = 'high'; tags = 'raising_hand'; click = $itemUrl } }
      }
      if ($pub.Code -ne 0) { throw "publish failed (exit $($pub.Code)): $($pub.Out.Trim())" }
      $prUrl = (Get-Content -Raw (Join-Path $jobDir 'pr-url.txt')).Trim().Split("`n")[-1].Trim()

      # Auto-merge is read from the Build plan's comments now, so a deleted comment counts.
      $auto = $false
      if ($build) {
        try { $auto = Get-AutoMerge $proj $build.Plan }
        catch { Log "  (could not read auto-merge for ${key}, so it waits In review: $($_.Exception.Message))" }
      }
      Invoke-Plane POST "/projects/$($proj.id)/issues/$($item.id)/links/" @{ title = "Pull request"; url = $prUrl } | Out-Null
      Set-ItemState $proj $item 'In review'
      Add-ItemComment $proj $item $(if ($auto) { "vault-loop opened a pull request: $prUrl (Claude Code session $sid). Auto-merge is on: it merges when its checks pass." }
                                   else { "vault-loop opened a pull request: $prUrl (Claude Code session $sid). Review it, then move this item to Merge (or merge it on GitHub)." })
      Update-TicketNote $item @{ status = 'in-review' } "PR for ${key}: [$prUrl]($prUrl) - review it, then move $key to Merge (session ``$sid``)" $prUrl

      # Build items: what the agent proposed becomes Proposed items with no Module. The
      # PR is open, so a failure here is logged, never a failed run.
      $propPath = Join-Path $jobDir 'proposed.json'
      if ($build -and (Test-Path $propPath)) {
        try {
          $list = try { Get-Content -Raw $propPath | ConvertFrom-Json } catch { Log "  ${key}: proposed.json is not valid JSON; ignored"; $null }
          if ($null -ne $list) {
            $all = @($list)
            $keys = @(Add-ProposedItems $proj $all)
            if ($keys.Count) {
              $more = if ($all.Count -gt $MaxProposedItems) { "; $($all.Count - $MaxProposedItems) more dropped (at most $MaxProposedItems)" } else { '' }
              Add-ItemComment $proj $item "vault-loop: the agent proposed $($keys.Count) item(s), now in Proposed with no Module (add one to a Module to make it part of the build): $($keys -join ', ')$more"
              Log "  proposed items: $($keys -join ', ')"
            }
          }
        } catch { Log "  (could not add the proposed items for ${key}: $($_.Exception.Message))" }
      }

      # Auto-merge: the worker moves it to Merge itself and merges now; the merge logs and
      # alerts its own outcome, and this job's result stays the PR.
      if ($auto) {
        try {
          Set-ItemState $proj $item 'Merge'
          $mr = Invoke-Merge @{ ref = $item.id } -Auto
          Log "  auto-merge ${key}: $($mr.status): $($mr.detail)"
          if ($mr.alert) { Send-Alert $mr.alert }
        } catch { Log "  (auto-merge of ${key} failed: $($_.Exception.Message))" }
      }
      return @{ status = 'done'; detail = "${key}: PR $prUrl (session $sid)"; outcome = 'pr'; claude = $cj
                alert = @{ title = "PR ready: $key"; msg = $(if ($auto) { "$($item.name) - auto-merge is on" } else { "$($item.name) - review it, then move it to Merge" })
                           priority = 'default'; tags = 'white_check_mark'; click = $prUrl } }
    } catch {
      # A step failed after the item went to Agent working (clone, push, PR...):
      # hand it back to you instead of leaving it there.
      $err = "$($_.Exception.Message)"
      if ($err.Length -gt 1500) { $err = $err.Substring(0, 1500) + '...' }
      try {
        Set-ItemState $proj $item 'Needs you'
        Add-ItemComment $proj $item "vault-loop: the coding run failed: $err"
        Update-TicketNote $item @{ status = 'queued' } "needs you on ${key}: the coding run failed (see the Plane comment)" $null
      } catch { Log "  (could not move $key to Needs you: $($_.Exception.Message))" }
      return @{ status = 'failed'; detail = "${key}: $err"; outcome = 'error'
                alert = @{ title = "Coding failed: $key"; msg = $err; priority = 'high'; tags = 'x'; click = $itemUrl } }
    } finally {
      foreach ($fn in 'result.md', 'claude.json', 'prompt.md', 'proposed.json') { $p = Join-Path $jobDir $fn; if (Test-Path $p) { Copy-Item $p $sessDir -Force } }
      & $docker volume rm -f $vol 2>&1 | Out-Null
      Remove-Item -Recurse -Force $jobDir -ErrorAction SilentlyContinue
    }
  }

  # ---- the run ----

  Get-ChildItem $sessionsDir -Directory -ErrorAction SilentlyContinue |
    Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-30) } | Remove-Item -Recurse -Force

  $started = Get-Date
  $handled = 0
  $codedThisRun = $false
  $mergeTried = @{}
  $planned = $false
  # The daily planner, before any job is claimed. It is not a coding job: no cap, no
  # $codedThisRun, and a failure never stops the run.
  try {
    if (Test-PlanDayDue (Get-State) (Get-PlanNow)) {
      Log 'plan-day: due'
      $planned = $true
      $pd = Invoke-PlanDay
      Log "  -> $($pd.status): $($pd.detail)"
      if ($pd.alert) { Send-Alert $pd.alert }
    }
  } catch { Log "  (the daily planner failed: $($_.Exception.Message))" }
  # Coding jobs put back this run, and (state.waiting) those put back for the cap or a
  # pause until it ends: jobs/next skips them, so the jobs behind them are reached.
  $runSkip = @()
  while ($handled -lt $MaxJobs -and ((Get-Date) - $started).TotalSeconds -lt $MaxSeconds) {
    # At most one coding job per run, and none while capped or paused: Invoke-Coding puts
    # those back. Plane jobs that need no Claude (a Build plan start, a decision, the Release
    # gate, an item no longer Approved) and the owner's Run now start go through meanwhile.
    $block = if ($codedThisRun) { 'one coding job per run' } else { Get-CodingBlock }
    # Merges use no Claude, so they go through while coding is capped or paused.
    # The planner needs Claude, so plan-day waits only for a usage-limit pause, not for the cap.
    $kinds = @('triage', 'scan', 'plane-merge', 'plane-item')
    if ([long](Get-State).pausedUntil -le [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) { $kinds += 'plan-day' }
    $st = Get-State
    $waiting = if ($st.waiting -and [long]$st.waiting.until -gt [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) { @($st.waiting.ids) } else { @() }
    $skip = @(@($runSkip) + @($waiting) | Where-Object { $_ } | ForEach-Object { [long]$_ } | Select-Object -Unique)
    $next = if ($block) { Invoke-Queue 'next' @{ kinds = $kinds; skip = $skip } } else { Invoke-Queue 'next' @{ skip = $skip } }
    $job = $next.job
    if (-not $job) {
      if ($block -and -not $codedThisRun) { Write-Host "Coding jobs wait: $block." }   # not logged: it would repeat every 2 minutes
      break
    }
    $handled++
    Log "job $($job.id) $($job.kind) $($job.ref)"
    $jobStart = Get-Date
    try {
      $res = switch ($job.kind) {
        'triage'     { Invoke-Triage $job.ref }
        'scan'       { Invoke-Scan }
        'plane-item' { Invoke-Coding $job }
        'plane-merge' { Invoke-Merge $job }
        'plan-day'   { Invoke-PlanDay }
        default      { @{ status = 'failed'; detail = "unknown job kind '$($job.kind)'" } }
      }
    } catch {
      $res = @{ status = 'failed'; detail = "error: $($_.Exception.Message)" }
      if ($job.kind -eq 'plane-item') {
        $res.outcome = 'error'
        $res.alert = @{ title = 'Coding failed'; msg = "$($job.ref): $($_.Exception.Message)"; priority = 'high'; tags = 'x' }
      }
    }
    $detail = "$($res.detail)"
    if ($detail.Length -gt 1000) { $detail = $detail.Substring(0, 1000) + '...' }
    if ($res.status -eq 'queued') {
      # A coding run that must wait: back to the queue, skipped for the rest of this run and,
      # for the cap or a pause, until that ends. Not logged and not counted: it repeats.
      Invoke-Queue 'report' @{ id = $job.id; status = 'queued'; detail = $detail } | Out-Null
      $handled--
      $runSkip += [long]$job.id
      $until = if ("$($res.waits)" -like 'paused*') { [long](Get-State).pausedUntil }
               elseif ("$($res.waits)" -like 'daily cap*') { ([DateTimeOffset](Get-Date).Date.AddDays(1)).ToUnixTimeSeconds() }
               else { 0 }
      if ($until -gt 0) {
        $st = Get-State
        $ids = if ($st.waiting -and [long]$st.waiting.until -eq $until) { @($st.waiting.ids) } else { @() }
        $st.waiting = @{ until = $until; ids = @(@($ids) + [long]$job.id | Select-Object -Unique) }
        Save-State $st
      }
      Write-Host "job $($job.id) waits: $detail"
      continue
    }
    # As before: any Plane job that ran counts as this run's coding job (one per run, and
    # the dispatcher starts nothing after it). Jobs that need no Claude still run after it.
    if ($job.kind -eq 'plane-item') { $codedThisRun = $true }
    Invoke-Queue 'report' @{ id = $job.id; status = $res.status; detail = $detail } | Out-Null
    Log "  -> $($res.status): $detail"
    # After the report: e.g. moving an item back to Approved re-queues it through
    # Plane's webhook, which needs this job to be finished first.
    if ($job.kind -eq 'plane-item' -and ($res.outcome -or $res.status -eq 'failed')) { Send-CodingMetrics $res ((Get-Date) - $jobStart).TotalSeconds }
    if ($res.alert) { Send-Alert $res.alert }
    # Once a day while the Claude token has under 30 days left.
    if ($res.claude -and $res.claude.credential_expires_at) {
      $exp = [DateTimeOffset]::FromUnixTimeSeconds([long]$res.claude.credential_expires_at).LocalDateTime
      $st = Get-State
      if ($exp -lt (Get-Date).AddDays(30) -and $st.lastExpiryAlert -ne (Get-Date).ToString('yyyy-MM-dd')) {
        $st.lastExpiryAlert = (Get-Date).ToString('yyyy-MM-dd'); Save-State $st
        Send-Alert @{ title = 'Renew the Claude token'; msg = "It expires $($exp.ToString('yyyy-MM-dd')). Run claude setup-token again (docs/PHASE4.md)."; priority = 'default'; tags = 'key' }
      }
    }
    if ($res.requeue) {
      try { Set-ItemState $res.requeue.proj $res.requeue.item 'Approved'; Add-ItemComment $res.requeue.proj $res.requeue.item "vault-loop: $($res.requeue.msg)." }
      catch { Log "  (could not move it back to Approved: $($_.Exception.Message))" }
    }
  }
  if ($handled -eq 0) { Write-Host 'Queue empty.' }
  # The dispatcher (pc\planner.ps1): pending auto-merges, finished builds, the items you
  # stopped, then at most one new start. A failure never fails the run.
  # The full scan reads every project's builds and items, so it runs only after a run
  # that handled a job or planned, or once dispatchEveryMinutes (default 10) have passed;
  # in between, only the pending auto-merges. Every 2 minutes it was ~30,000 Plane
  # requests a day, each one a stored log row (2026-12-15).
  try {
    $every = if ($cfg.PSObject.Properties.Name -contains 'dispatchEveryMinutes') { [int]$cfg.dispatchEveryMinutes } else { 10 }
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $full = ($handled -gt 0) -or $planned -or ($now - [long](Get-State).lastDispatchScan -ge $every * 60)
    if ($full) { $s = Get-State; $s.lastDispatchScan = $now; Save-State $s }
    foreach ($a in @(Invoke-Dispatch -PendingOnly:(-not $full))) { Send-Alert $a }
  }
  catch { Log "  (the dispatcher failed: $($_.Exception.Message))" }
} finally {
  if ($lock) { $lock.Dispose() }
}
