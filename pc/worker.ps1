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
                   created; the note says why ("needs you") and goes back to open
                   (an idea for a system that doesn't exist yet: back to idea,
                   "waits for Phase 5").
    scan           triage every ready note in the ticket folders.
    plane-item     an Approved Plane item. Coding is Phase 4: reported failed
                   for now, retry it from Run now once Phase 4 exists.

  Uses no Claude Code and no AI: triage is deterministic.

  Everything it keeps is in -ConfigDir (default ~\.vault-loop):
    config.json    n8n and Plane addresses, workspace, inbox vault path
    worker-token   n8n's worker token (from the n8n host's TOKEN_FILE)
    plane-token    the bot account's Plane API token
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

  [Parameter(ParameterSetName = 'Uninstall', Mandatory)] [switch]$Uninstall,

  [Parameter(ParameterSetName = 'Install')] [Parameter(ParameterSetName = 'Uninstall')] [switch]$Apply,

  [Parameter(ParameterSetName = 'Run')] [int]$MaxJobs = 20,
  [Parameter(ParameterSetName = 'Run')] [int]$MaxSeconds = 100
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'loop-common.ps1')

# The inbox vault's ticket folders (docs/PHASE1.md section 2). Same list as the n8n workflow.
$LoopFolders = @('Errors', 'Improvements', 'Housekeeping', 'Wishlist')
$Priority = @{ urgent = 'urgent'; core = 'high'; should = 'medium'; nice = 'low' }
$LabelFor = @{ error = 'incident'; improvement = 'change'; housekeeping = 'change'; idea = 'project' }

# --- Install / Uninstall ------------------------------------------------------------

function Write-Utf8([string]$path, [string]$text) {
  [System.IO.File]::WriteAllText($path, $text, [System.Text.UTF8Encoding]::new($false))
}

if ($Install) {
  $vaultFull = (Resolve-Path -LiteralPath $Vault).Path
  $cfg = [ordered]@{ n8nUrl = $N8nUrl.TrimEnd('/'); planeUrl = $PlaneUrl.TrimEnd('/'); planeWebUrl = $PlaneWebUrl.TrimEnd('/')
                     workspace = $Workspace; vault = $vaultFull; registry = $Registry }
  $haveW = Test-Path (Join-Path $ConfigDir 'worker-token')
  $haveP = Test-Path (Join-Path $ConfigDir 'plane-token')
  Write-Host "Plan ($(if ($Apply) { 'APPLY' } else { 'plan only' }))"
  Write-Host "  folder        $ConfigDir  (config.json, logs\)"
  Write-Host "  config        $($cfg | ConvertTo-Json -Compress)"
  Write-Host "  worker-token  $(if ($haveW) { 'keep the one there' } else { 'ask for it (hidden)' })"
  Write-Host "  plane-token   $(if ($haveP) { 'keep the one there' } else { 'ask for it (hidden)' })"
  if (-not $NoTask) { Write-Host "  task          '$TaskName': every 2 minutes, hidden, one run at a time, as you" }
  if (-not $Apply) { Write-Host "`nNothing changed. Re-run with -Apply."; exit 0 }

  New-Item -ItemType Directory -Force -Path (Join-Path $ConfigDir 'logs') | Out-Null
  Write-Utf8 (Join-Path $ConfigDir 'config.json') ($cfg | ConvertTo-Json)
  foreach ($t in @(@{ f = 'worker-token'; have = $haveW; q = "n8n worker token (contents of the n8n host's /root/worker-token)" },
                   @{ f = 'plane-token';  have = $haveP; q = "Plane API token of the bot account" })) {
    if ($t.have) { continue }
    $v = [System.Net.NetworkCredential]::new('', (Read-Host -AsSecureString $t.q)).Password.Trim()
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
      -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 10)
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
    for ($i = $note.FmEnd + 1; $i -lt $note.Lines.Count; $i++) {
      if ($note.Lines[$i] -match '^#\s') { continue }   # the title is the item's name
      if ($note.Lines[$i] -match '^##\s+Loop\s*$') { break }
      $body += $note.Lines[$i]
    }
    $paras = (($body -join "`n").Trim() -split "`n\s*`n") | Where-Object { $_.Trim() } |
      ForEach-Object { '<p>' + ((ConvertTo-Html $_.Trim()) -replace "`n", '<br>') + '</p>' }
    return "<p>From the inbox vault: <code>$(ConvertTo-Html $ref)</code></p>" + ($paras -join '')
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
    if ($status -ne 'ready') { return @{ status = 'done'; detail = "not ready (status: $(if ($status) { $status } else { 'none' })): $ref" } }

    $type = "$($note.Fm['type'])"
    $systems = @($note.Fm['systems'] | Where-Object { $_ })
    $title = if ($note.Title) { $note.Title } else { $base }
    $reg = @(Read-Registry $registryPath)
    $known = @($systems | ForEach-Object { $s = $_; $reg | Where-Object { $_.System -ieq $s } | Select-Object -First 1 } | Where-Object { $_ })
    $unknown = @($systems | Where-Object { $s = $_; -not ($reg | Where-Object { $_.System -ieq $s }) })

    if (-not $systems.Count -or $unknown.Count) {
      if ($type -eq 'idea' -and $known.Count -eq 0) {
        $why = if ($systems.Count) { "new system ($($unknown -join ', ')): waits for Phase 5 (roadmaps)" } else { 'new system with no name in systems: - waits for Phase 5 (roadmaps)' }
        Update-Note $full $note @{ status = 'idea' } $why
        return @{ status = 'done'; detail = "${ref}: $why" }
      }
      $why = if (-not $systems.Count) { 'needs you: systems: is empty - which system is this for?' } else { "needs you: not in the registry: $($unknown -join ', ')" }
      Update-Note $full $note @{ status = 'open' } $why
      return @{ status = 'done'; detail = "${ref}: $why" }
    }

    $created = @()
    foreach ($row in $known) {
      $proj = Get-Project $row.Identifier
      if (-not $proj) { throw "Plane has no project $($row.Identifier) for $($row.System) - run pc\setup-plane.ps1" }
      $state = @(Get-All "/projects/$($proj.id)/states/") | Where-Object { $_.name -eq 'Proposed' } | Select-Object -First 1
      if (-not $state) { throw "project $($row.Identifier) has no Proposed state - run pc\setup-plane.ps1" }
      $labels = @()
      if ($LabelFor[$type]) {
        $l = @(Get-All "/projects/$($proj.id)/labels/") | Where-Object { $_.name -eq $LabelFor[$type] } | Select-Object -First 1
        if ($l) { $labels = @($l.id) }
      }
      $ext = "$ref#$($row.System)"
      $body = @{ name = $title; description_html = (Get-Description $ref $note); state = $state.id; labels = $labels
                 priority = $(if ($Priority["$($note.Fm['priority'])"]) { $Priority["$($note.Fm['priority'])"] } else { 'none' })
                 external_source = 'vault-loop'; external_id = $ext }
      $r = Invoke-Plane POST "/projects/$($proj.id)/issues/" $body -Allow 409
      if ($r -and $r.PSObject.Properties.Name -contains 'HttpAllowed' -and $r.HttpAllowed -eq 409) {
        # Made by an earlier run that stopped before writing the note back.
        $q = [uri]::EscapeDataString($ext)
        $r = Invoke-Plane GET "/projects/$($proj.id)/issues/?external_id=$q&external_source=vault-loop"
      }
      $key = "$($row.Identifier)-$($r.sequence_id)"
      $created += [pscustomobject]@{ Key = $key; Url = "$($cfg.planeWebUrl)/$($cfg.workspace)/browse/$key/" }
    }
    $links = ($created | ForEach-Object { "[$($_.Key)]($($_.Url))" }) -join ', '
    Update-Note $full $note @{ status = 'queued'; plane = '[' + (($created | ForEach-Object Key) -join ', ') + ']' } "queued in Plane: $links - move to Approved to start"
    return @{ status = 'done'; detail = "${ref}: queued as $(($created | ForEach-Object Key) -join ', ')" }
  }

  function Invoke-Scan {
    $results = @()
    foreach ($f in $LoopFolders) {
      $dir = Join-Path $cfg.vault $f
      if (-not (Test-Path $dir)) { continue }
      foreach ($file in Get-ChildItem $dir -Filter '*.md' -File) {
        if ($file.BaseName -ieq $f) { continue }
        if ((Read-Note $file.FullName).Fm['status'] -ne 'ready') { continue }
        try { $results += Invoke-Triage "$f/$($file.Name)" }
        catch { $results += @{ status = 'failed'; detail = "$f/$($file.Name): $($_.Exception.Message)" } }
      }
    }
    if (-not $results.Count) { return @{ status = 'done'; detail = 'scan: no ready notes' } }
    $failed = @($results | Where-Object { $_.status -eq 'failed' })
    return @{ status = $(if ($failed.Count -eq $results.Count) { 'failed' } else { 'done' })
              detail = "scan: $($results.Count) ready note(s); " + (($results | ForEach-Object { $_.detail }) -join ' | ') }
  }

  # ---- the run ----

  $started = Get-Date
  $handled = 0
  while ($handled -lt $MaxJobs -and ((Get-Date) - $started).TotalSeconds -lt $MaxSeconds) {
    $next = Invoke-Queue 'next' @{}
    $job = $next.job
    if (-not $job) { break }
    $handled++
    Log "job $($job.id) $($job.kind) $($job.ref)"
    try {
      $res = switch ($job.kind) {
        'triage'     { Invoke-Triage $job.ref }
        'scan'       { Invoke-Scan }
        'plane-item' { @{ status = 'failed'; detail = 'coding is Phase 4, not built yet - retry from Run now once it is' } }
        default      { @{ status = 'failed'; detail = "unknown job kind '$($job.kind)'" } }
      }
    } catch {
      $res = @{ status = 'failed'; detail = "error: $($_.Exception.Message)" }
    }
    $detail = "$($res.detail)"
    if ($detail.Length -gt 1000) { $detail = $detail.Substring(0, 1000) + '...' }
    Invoke-Queue 'report' @{ id = $job.id; status = $res.status; detail = $detail } | Out-Null
    Log "  -> $($res.status): $detail"
  }
  if ($handled -eq 0) { Write-Host 'Queue empty.' }
} finally {
  if ($lock) { $lock.Dispose() }
}
