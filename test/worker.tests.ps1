# Tests for pc\worker.ps1 (and setup-plane.ps1 -Member), against test\fake-n8n.py and
# test\fake-plane.py and a throwaway vault. Temp folders only; never a real queue,
# Plane or scheduled task. Needs python on PATH.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$pass = 0; $fail = 0
function Check([string]$name, [bool]$cond) {
  if ($cond) { Write-Host "PASS  $name"; $script:pass++ } else { Write-Host "FAIL  $name" -ForegroundColor Red; $script:fail++ }
}
$py = Get-Command python -ErrorAction SilentlyContinue
if (-not $py) { Write-Host 'SKIP  worker: python not found'; exit 0 }

$dir = Join-Path ([System.IO.Path]::GetTempPath()) ("vault-loop-worker-" + [guid]::NewGuid())
$vault = Join-Path $dir 'vault'; $cfgDir = Join-Path $dir 'cfg'
New-Item -ItemType Directory -Path $vault, $cfgDir | Out-Null
$planeToken = 'tp-' + [guid]::NewGuid().ToString('N'); $workerToken = 'tw-' + [guid]::NewGuid().ToString('N')

function Start-Fake([string]$script, [string[]]$fakeArgs, [string]$name) {
  $pf = Join-Path $dir "$name.port"
  $p = Start-Process -FilePath $py.Source -ArgumentList (@('-I', (Join-Path $root "test\$script")) + $fakeArgs) `
         -RedirectStandardOutput $pf -PassThru -WindowStyle Hidden
  for ($i = 0; $i -lt 50 -and -not ((Test-Path $pf) -and (Get-Content $pf -Raw)); $i++) { Start-Sleep -Milliseconds 100 }
  return @{ Proc = $p; Url = "http://127.0.0.1:$((Get-Content $pf -Raw).Trim())" }
}
function Write-Note([string]$rel, [string]$text, [switch]$Crlf) {
  $full = Join-Path $vault $rel
  New-Item -ItemType Directory -Force -Path (Split-Path $full) | Out-Null
  $t = $text -replace "`r`n", "`n"
  if ($Crlf) { $t = $t -replace "`n", "`r`n" }
  [System.IO.File]::WriteAllText($full, $t, [System.Text.UTF8Encoding]::new($false))
}
function Note([string]$rel) { [System.IO.File]::ReadAllText((Join-Path $vault $rel)) }

$plane = Start-Fake 'fake-plane.py' @($planeToken, '0', '1', 'u-bot') 'plane'
$n8n = Start-Fake 'fake-n8n.py' @($workerToken) 'n8n'
try {
  # --- registry and Plane projects (setup-plane.ps1 -Member) ----------------------
  Write-Note 'Systems.md' @'
# Systems

## For the loop

| System | Name | Repo | Plane project |
|---|---|---|---|
| alpha | Alpha | `o/alpha` | `ALP` |
| beta | Beta | `o/beta` | `BET` |
'@
  $env:PLANE_API_TOKEN = $planeToken
  $sp = @('-NoProfile', '-File', (Join-Path $root 'pc\setup-plane.ps1'), '-Registry', (Join-Path $vault 'Systems.md'),
          '-BaseUrl', $plane.Url, '-Workspace', 'ws')
  $out = & pwsh @sp -Member 'loop-bot' 2>&1 | Out-String
  Check "setup-plane -Member plans to add the bot" ($out -match 'member loop-bot\s+add')
  $out = & pwsh @sp -Member 'loop-bot' -Apply 2>&1 | Out-String
  $store = Invoke-RestMethod "$($plane.Url)/_dump"
  Check "setup-plane -Member adds the bot to every project" (@($store.projects | Where-Object { $_.members -notcontains 'u-bot' }).Count -eq 0)
  $out = & pwsh @sp -Member 'loop-bot' 2>&1 | Out-String
  Check "setup-plane -Member: second run has nothing to do" ($out -match 'Nothing to do')
  $out = & pwsh @sp -Member 'nobody' 2>&1 | Out-String
  Check "setup-plane -Member: an unknown member is refused" ($out -match "no workspace member 'nobody'")
  Remove-Item Env:\PLANE_API_TOKEN

  # --- install (plan, then apply without a task) -------------------------------------
  Set-Content -Path (Join-Path $cfgDir 'worker-token') -Value $workerToken -NoNewline
  Set-Content -Path (Join-Path $cfgDir 'plane-token') -Value $planeToken -NoNewline
  # every token install would ask for, or its hidden prompt waits for input forever
  Set-Content -Path (Join-Path $cfgDir 'claude-token') -Value 'tc-test' -NoNewline
  $wk = @('-NoProfile', '-File', (Join-Path $root 'pc\worker.ps1'), '-ConfigDir', $cfgDir, '-TaskName', "vault-loop-test-$([guid]::NewGuid())")
  $ia = @('-Install', '-N8nUrl', $n8n.Url, '-PlaneUrl', $plane.Url, '-PlaneWebUrl', 'https://plane.example.test', '-Workspace', 'ws', '-Vault', $vault, '-NoTask')
  $out = & pwsh @wk @ia 2>&1 | Out-String
  Check "install plan changes nothing" ($out -match 'Nothing changed' -and -not (Test-Path (Join-Path $cfgDir 'config.json')))
  $out = & pwsh @wk @ia -Apply 2>&1 | Out-String
  Check "install writes config.json" (Test-Path (Join-Path $cfgDir 'config.json'))
  Check "install keeps existing token files" ((Get-Content (Join-Path $cfgDir 'plane-token') -Raw) -eq $planeToken -and (Get-Content (Join-Path $cfgDir 'claude-token') -Raw) -eq 'tc-test')
  # A re-install merges into config.json: hand-added settings survive, new options land.
  $cj = Get-Content -Raw (Join-Path $cfgDir 'config.json') | ConvertFrom-Json -AsHashtable
  $cj.maxCodingPerDay = 5
  $cj | ConvertTo-Json | Set-Content -Path (Join-Path $cfgDir 'config.json') -Encoding utf8
  Set-Content -Path (Join-Path $cfgDir 'ntfy-token') -Value 'tn-test' -NoNewline
  $out = & pwsh @wk @ia -NtfyUrl 'https://ntfy.example.test/topic' -MetricsUrl 'http://vm-a:8428/,http://vm-b:8428' -Apply 2>&1 | Out-String
  $cj = Get-Content -Raw (Join-Path $cfgDir 'config.json') | ConvertFrom-Json
  Check "re-install keeps hand-added settings" ($cj.maxCodingPerDay -eq 5)
  Check "re-install adds ntfy and metrics" ($cj.ntfyUrl -eq 'https://ntfy.example.test/topic' -and (@($cj.metricsUrls) -join ',') -eq 'http://vm-a:8428,http://vm-b:8428')

  # --- notes ------------------------------------------------------------------------
  Write-Note 'Improvements/Ready one.md' @'
---
tags: [homelab, improvement]
type: improvement
status: ready
priority: core
systems: [alpha]
created: 2026-11-29
---
# Ship the ready one

Part of [[Improvements/Improvements|Improvements]].

Do the <thing> & more.
'@
  Write-Note 'Errors/Two systems.md' @'
---
type: error
status: ready
priority: urgent
systems: [alpha, beta]
---
# Broken in two places

Both are broken.

## Loop

- 2026-11-01 00:00 an older line

## Found in

somewhere
'@
  Write-Note 'Housekeeping/Not ready.md' "---`ntype: housekeeping`nstatus: open`nsystems: [alpha]`n---`n# Not yet`n"
  Write-Note 'Improvements/No system.md' "---`ntype: improvement`nstatus: ready`nsystems: []`n---`n# Which one`n"
  Write-Note 'Errors/Unknown.md' "---`ntype: error`nstatus: ready`nsystems: [gamma]`n---`n# Gamma is down`n"
  # Two new systems in one idea: needs you (one new system becomes a roadmap: builds.tests.ps1).
  Write-Note 'Wishlist/New thing.md' "---`ntype: idea`nstatus: ready`nsystems: [newsys, othersys]`n---`n# Build newsys`n"
  Write-Note 'Improvements/Improvements.md' "---`nstatus: ready`n---`n# Improvements`n"
  Write-Note 'Discussions/Talk.md' "---`ntype: discussion`nstatus: ready`n---`n# Talk`n"
  Write-Note 'Housekeeping/Crlf.md' "---`ntype: housekeeping`nstatus: ready`npriority: nice`nsystems:`n  - beta`n---`n# Windows line endings`n`nBody.`n" -Crlf
  $notReadyBefore = Note 'Housekeeping/Not ready.md'

  foreach ($ref in 'Improvements/Ready one.md', 'Errors/Two systems.md', 'Housekeeping/Not ready.md', 'Improvements/No system.md',
                   'Errors/Unknown.md', 'Wishlist/New thing.md', 'Improvements/Improvements.md', 'Discussions/Talk.md',
                   'Housekeeping/Crlf.md', 'Improvements/../Systems.md') {
    Invoke-RestMethod -Method Post "$($n8n.Url)/_enqueue" -ContentType 'application/json' -Body (@{ kind = 'triage'; ref = $ref } | ConvertTo-Json) | Out-Null
  }
  Invoke-RestMethod -Method Post "$($n8n.Url)/_enqueue" -ContentType 'application/json' -Body '{"kind":"plane-item","ref":"some-item-id"}' | Out-Null
  Invoke-RestMethod -Method Post "$($n8n.Url)/_enqueue" -ContentType 'application/json' -Body '{"kind":"mystery","ref":"x"}' | Out-Null

  $out = & pwsh @wk 2>&1 | Out-String
  # A coding job ends that run's coding, and other kinds after it wait for the
  # next run (one coding job per run): run again, as the task would.
  $out += & pwsh @wk 2>&1 | Out-String
  $jobs = Invoke-RestMethod "$($n8n.Url)/_jobs"
  $byRef = @{}; foreach ($j in $jobs) { $byRef[$j.ref] = $j }
  $store = Invoke-RestMethod "$($plane.Url)/_dump"
  $alp = $store.projects | Where-Object identifier -eq 'ALP'; $bet = $store.projects | Where-Object identifier -eq 'BET'

  Check "every job was reported" (@($jobs | Where-Object { $_.status -in 'queued', 'running' }).Count -eq 0)
  Check "a log file was written" (@(Get-ChildItem (Join-Path $cfgDir 'logs') -Filter '*.log').Count -eq 1)

  $i = @($alp.issues | Where-Object external_id -eq 'Improvements/Ready one.md#alpha')[0]
  Check "ready note -> one ALP item" ($i -and $i.name -eq 'Ship the ready one')
  Check "item: priority core -> high" ($i.priority -eq 'high')
  Check "item: state Proposed" ($i.state -eq (@($alp.states | Where-Object name -eq 'Proposed')[0].id))
  Check "item: label change" (@($i.labels).Count -eq 1 -and $i.labels[0] -eq (@($alp.labels | Where-Object name -eq 'change')[0].id))
  Check "item: description escapes HTML and names the note" ($i.description_html -match '&lt;thing&gt; &amp; more' -and $i.description_html -match 'Improvements/Ready one.md')
  $n = Note 'Improvements/Ready one.md'
  Check "note: status queued" ($n -match '(?m)^status: queued$')
  Check "note: plane: [ALP-1] after status" ($n -match "(?m)^status: queued\nplane: \[ALP-1\]$")
  Check "note: Loop line links the item" ($n -match '(?m)^## Loop$' -and $n -match 'queued in Plane: \[ALP-1\]\(https://plane.example.test/ws/browse/ALP-1/\)')
  Check "note: the rest is untouched" ($n -match 'Do the <thing> & more.' -and $n -match 'priority: core')

  Check "two systems -> one item in each" ((@($alp.issues | Where-Object external_id -eq 'Errors/Two systems.md#alpha').Count -eq 1) -and (@($bet.issues | Where-Object external_id -eq 'Errors/Two systems.md#beta').Count -eq 1))
  Check "error -> label incident, urgent -> urgent" ((@($bet.issues)[0].priority -eq 'urgent') -and (@($bet.issues)[0].labels[0] -eq (@($bet.labels | Where-Object name -eq 'incident')[0].id)))
  $n = Note 'Errors/Two systems.md'
  Check "existing Loop section: new line added inside it" ($n -match "older line\n- \d{4}-\d\d-\d\d \d\d:\d\d queued in Plane: \[ALP-2\]\([^)]*\), \[BET-1\]" -and $n -match '## Found in\n\nsomewhere')

  Check "not ready: reported done, note unchanged" ($byRef['Housekeeping/Not ready.md'].status -eq 'done' -and $byRef['Housekeeping/Not ready.md'].detail -match 'not ready \(status: open\)' -and (Note 'Housekeeping/Not ready.md') -eq $notReadyBefore)
  $n = Note 'Improvements/No system.md'
  Check "no system: back to open, needs you, nothing created" ($n -match '(?m)^status: open$' -and $n -match 'needs you: systems: is empty' -and -not ($alp.issues | Where-Object external_id -like 'Improvements/No system.md*'))
  $n = Note 'Errors/Unknown.md'
  Check "unknown system: needs you, names it" ($n -match '(?m)^status: open$' -and $n -match 'not in the registry: gamma')
  $n = Note 'Wishlist/New thing.md'
  Check "idea for two new systems: needs you, names them" ($n -match '(?m)^status: open$' -and $n -match 'not in the registry: newsys, othersys')
  Check "folder index note is skipped" ($byRef['Improvements/Improvements.md'].detail -match 'folder index note')
  Check "a note outside the ticket folders is skipped" ($byRef['Discussions/Talk.md'].detail -match 'not a ticket folder' -and (Note 'Discussions/Talk.md') -match 'status: ready')
  Check "a path with .. is refused" ($byRef['Improvements/../Systems.md'].status -eq 'failed' -and $byRef['Improvements/../Systems.md'].detail -match 'refused path')

  $raw = [System.IO.File]::ReadAllBytes((Join-Path $vault 'Housekeeping/Crlf.md'))
  $txt = [System.Text.Encoding]::UTF8.GetString($raw)
  Check "CRLF note: block list read, item made" (@($bet.issues | Where-Object external_id -eq 'Housekeeping/Crlf.md#beta').Count -eq 1)
  Check "CRLF note: stays CRLF, no BOM" (-not ($txt -match "[^`r]`n") -and -not ($raw[0] -eq 0xEF))
  Check "CRLF note: plane: added after status, systems block list kept" ($txt -match "status: queued`r`nplane: \[BET-2\]`r`n" -and $txt -match "systems:`r`n  - beta`r`n")

  Check "plane-item for a missing item: done, not found" ($byRef['some-item-id'].status -eq 'done' -and $byRef['some-item-id'].detail -match 'not found')
  Check "unknown kind: failed" ($byRef['x'].status -eq 'failed')

  # --- retry after a crash: the item exists, the note was never written back ---------
  Write-Note 'Improvements/Ready one.md' "---`ntype: improvement`nstatus: ready`npriority: core`nsystems: [alpha]`n---`n# Ship the ready one`n"
  Invoke-RestMethod -Method Post "$($n8n.Url)/_enqueue" -ContentType 'application/json' -Body '{"kind":"triage","ref":"Improvements/Ready one.md"}' | Out-Null
  $before = @((Invoke-RestMethod "$($plane.Url)/_dump").projects | Where-Object identifier -eq 'ALP')[0].issues.Count
  $out = & pwsh @wk 2>&1 | Out-String
  $after = @((Invoke-RestMethod "$($plane.Url)/_dump").projects | Where-Object identifier -eq 'ALP')[0].issues.Count
  Check "retry: no second item" ($after -eq $before)
  Check "retry: note points at the existing item" ((Note 'Improvements/Ready one.md') -match 'plane: \[ALP-1\]')

  # --- scan -------------------------------------------------------------------------
  Write-Note 'Improvements/Scan me.md' "---`ntype: improvement`nstatus: ready`nsystems: [beta]`n---`n# Found by scan`n"
  Invoke-RestMethod -Method Post "$($n8n.Url)/_enqueue" -ContentType 'application/json' -Body '{"kind":"scan","ref":"ready"}' | Out-Null
  $out = & pwsh @wk 2>&1 | Out-String
  # Assign first: Invoke-RestMethod pipes a JSON array as one object.
  $all = Invoke-RestMethod "$($n8n.Url)/_jobs"
  $scan = @($all | Where-Object kind -eq 'scan')[0]
  Check "scan: triages the ready note" ($scan.status -eq 'done' -and (Note 'Improvements/Scan me.md') -match 'status: queued')
  Check "scan: leaves Discussions alone" ((Note 'Discussions/Talk.md') -match 'status: ready')
  $out = & pwsh @wk 2>&1 | Out-String
  Check "empty queue: says so" ($out -match 'Queue empty')

  # --- a "## Tickets" list: each ticked line is its own item ----------------------------
  function Enq([string]$kind, [string]$ref) {
    Invoke-RestMethod -Method Post "$($n8n.Url)/_enqueue" -ContentType 'application/json' -Body (@{ kind = $kind; ref = $ref } | ConvertTo-Json) | Out-Null
  }
  function LastJob([string]$ref) { $a = Invoke-RestMethod "$($n8n.Url)/_jobs"; @($a | Where-Object ref -eq $ref)[-1] }
  function ItemsLike([string]$ident, [string]$like) { @(@((Invoke-RestMethod "$($plane.Url)/_dump").projects | Where-Object identifier -eq $ident)[0].issues | Where-Object external_id -like $like) }
  function TickLine([string]$rel, [string]$text) {
    $p = Join-Path $vault $rel
    [System.IO.File]::WriteAllText($p, ([System.IO.File]::ReadAllText($p) -replace "(?m)^- \[ \] $([regex]::Escape($text))", "- [x] $text"), [System.Text.UTF8Encoding]::new($false))
  }
  Write-Note 'Improvements/List.md' @'
---
type: improvement
status: ready
priority: should
systems: [alpha, beta]
---
# Small fixes

Context for all of them.

## Tickets

- [x] Rotate the <old> key
- [ ] Add a health check

## Notes

kept below
'@
  Enq 'triage' 'Improvements/List.md'
  $out = & pwsh @wk 2>&1 | Out-String
  $ia = ItemsLike 'ALP' 'Improvements/List.md#alpha#*'; $ib = ItemsLike 'BET' 'Improvements/List.md#beta#*'
  Check "tickets: a ticked line -> one item per system, named after the line" ($ia.Count -eq 1 -and $ib.Count -eq 1 -and
    $ia[0].name -eq 'Rotate the <old> key' -and $ia[0].priority -eq 'medium' -and $ia[0].external_source -eq 'vault-loop')
  Check "tickets: the whole note is not a ticket, the unticked line has no item" (
    (ItemsLike 'ALP' 'Improvements/List.md#alpha').Count -eq 0 -and (ItemsLike 'ALP' '*List.md*').Count -eq 1)
  Check "tickets: description = the line and the note, not the other lines" ($ia[0].description_html -match 'Task: Rotate the &lt;old&gt; key' -and
    $ia[0].description_html -match 'Context for all of them' -and $ia[0].description_html -match 'kept below' -and $ia[0].description_html -notmatch 'health check')
  $n = Note 'Improvements/List.md'
  $ka = "ALP-$($ia[0].sequence_id)"; $kb = "BET-$($ib[0].sequence_id)"
  Check "tickets: the line links its items, note queued, plane: lists them" (
    $n -match "(?m)^- \[x\] Rotate the <old> key → \[$ka\]\(https://plane.example.test/ws/browse/$ka/\), \[$kb\]\(https://plane.example.test/ws/browse/$kb/\)$" -and
    $n -match '(?m)^- \[ \] Add a health check$' -and $n -match '(?m)^status: queued$' -and $n -match "(?m)^plane: \[$ka, $kb\]$" -and
    $n -match 'tickets in Plane:' -and $n -match '## Notes\n\nkept below')

  # Ticked later, while queued: the next sync makes just that one.
  TickLine 'Improvements/List.md' 'Add a health check'
  Enq 'triage' 'Improvements/List.md'
  $out = & pwsh @wk 2>&1 | Out-String
  $n = Note 'Improvements/List.md'
  Check "tickets: a line ticked later while queued -> its own items, the first ones not made again" (
    (ItemsLike 'ALP' 'Improvements/List.md#alpha#*').Count -eq 2 -and (ItemsLike 'BET' 'Improvements/List.md#beta#*').Count -eq 2 -and
    $n -match '(?m)^- \[x\] Add a health check → \[ALP-\d+\]' -and $n -match '(?m)^status: queued$' -and
    ([regex]::Matches($n, 'Rotate the <old> key →')).Count -eq 1)
  Enq 'triage' 'Improvements/List.md'
  $out = & pwsh @wk 2>&1 | Out-String
  Check "tickets: synced again with nothing new -> nothing made, note unchanged" ((LastJob 'Improvements/List.md').detail -match 'no new ticked lines' -and
    (Note 'Improvements/List.md') -eq $n)

  # A crash after making the item, before writing the note: the retry links the same item.
  $p = Join-Path $vault 'Improvements/List.md'
  [System.IO.File]::WriteAllText($p, ([System.IO.File]::ReadAllText($p) -replace '(?m)^(- \[x\] Add a health check) → .*$', '$1'), [System.Text.UTF8Encoding]::new($false))
  Enq 'triage' 'Improvements/List.md'
  $out = & pwsh @wk 2>&1 | Out-String
  Check "tickets: retry after a crash -> no second item, the line links the first" ((ItemsLike 'ALP' 'Improvements/List.md#alpha#*').Count -eq 2 -and
    (Note 'Improvements/List.md') -match '(?m)^- \[x\] Add a health check → \[ALP-\d+\]')

  # Ready with nothing ticked: queued, told to tick.
  Write-Note 'Housekeeping/Empty list.md' "---`ntype: housekeeping`nstatus: ready`nsystems: [alpha]`n---`n# Later`n`n## Tickets`n`n- [ ] one`n"
  Enq 'triage' 'Housekeeping/Empty list.md'
  $out = & pwsh @wk 2>&1 | Out-String
  $n = Note 'Housekeeping/Empty list.md'
  Check "tickets: ready with nothing ticked -> queued, says to tick, no item" ($n -match '(?m)^status: queued$' -and $n -match 'no ticked lines under ## Tickets yet' -and
    (ItemsLike 'ALP' 'Housekeeping/Empty list.md*').Count -eq 0)
  # The scan finds a queued list with a ticked line no sync event reported.
  TickLine 'Housekeeping/Empty list.md' 'one'
  Enq 'scan' 'ready'
  $out = & pwsh @wk 2>&1 | Out-String
  Check "tickets: the scan picks up a ticked line in a queued note" ((ItemsLike 'ALP' 'Housekeeping/Empty list.md#alpha#*').Count -eq 1 -and
    (Note 'Housekeeping/Empty list.md') -match '(?m)^- \[x\] one → \[ALP-\d+\]')
  # Not ready and never queued: a ticked line does nothing.
  Write-Note 'Housekeeping/Open list.md' "---`ntype: housekeeping`nstatus: open`nsystems: [alpha]`n---`n# Open`n`n## Tickets`n`n- [x] early`n"
  Enq 'triage' 'Housekeeping/Open list.md'
  $out = & pwsh @wk 2>&1 | Out-String
  Check "tickets: an open note's ticked line does nothing" ((ItemsLike 'ALP' 'Housekeeping/Open list.md*').Count -eq 0 -and (LastJob 'Housekeeping/Open list.md').detail -match 'not ready')
  # Checkboxes without a "## Tickets" heading are steps of one ticket, as before.
  Write-Note 'Housekeeping/Steps.md' "---`ntype: housekeeping`nstatus: ready`nsystems: [alpha]`n---`n# Push it`n`n- [ ] git push`n- [x] update`n"
  Enq 'triage' 'Housekeeping/Steps.md'
  $out = & pwsh @wk 2>&1 | Out-String
  Check "checkboxes without ## Tickets -> one ticket for the note, as before" ((ItemsLike 'ALP' 'Housekeeping/Steps.md#alpha').Count -eq 1 -and
    (ItemsLike 'ALP' 'Housekeeping/Steps.md#alpha#*').Count -eq 0 -and (Note 'Housekeeping/Steps.md') -notmatch '→')

  # --- a wrong worker token is an error, not a silent no-op ---------------------------
  Set-Content -Path (Join-Path $cfgDir 'worker-token') -Value 'wrong' -NoNewline
  $out = & pwsh @wk 2>&1 | Out-String
  Check "wrong worker token: fails loudly" ($LASTEXITCODE -ne 0 -and $out -match 'HTTP 403')
  Check "no token is ever printed or logged" (-not ($out -match [regex]::Escape($planeToken)) -and -not ((Get-ChildItem (Join-Path $cfgDir 'logs') | Get-Content -Raw) -match [regex]::Escape($planeToken)))

  # --- uninstall (test task name only) ------------------------------------------------
  $out = & pwsh @wk -Uninstall 2>&1 | Out-String
  Check "uninstall plan changes nothing" ($out -match 'Nothing changed' -and (Test-Path $cfgDir))
  $out = & pwsh @wk -Uninstall -Apply 2>&1 | Out-String
  Check "uninstall removes the folder" (-not (Test-Path $cfgDir))
  Check "uninstall keeps the vault" ((Note 'Improvements/Scan me.md') -match 'status: queued')
} finally {
  foreach ($f in $plane, $n8n) { Stop-Process -Id $f.Proc.Id -Force -ErrorAction SilentlyContinue }
  Remove-Item -Recurse -Force $dir -ErrorAction SilentlyContinue
}
Write-Host "worker: $pass passed, $fail failed"
exit $fail
