# Tests for pc\builds.ps1 (Phase 5): a ready idea for a new system becomes a Plane
# roadmap. Runs pc\worker.ps1 against test\fake-n8n.py, test\fake-plane.py and
# test\fake-docker.ps1 (its "plan" step copies the roadmap named by $env:FAKE_PLAN to
# /job/roadmap.json). No real container, Claude, GitHub, Plane or scheduled task.
# Needs python on PATH.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$pass = 0; $fail = 0
function Check([string]$name, [bool]$cond) {
  if ($cond) { Write-Host "PASS  $name"; $script:pass++ } else { Write-Host "FAIL  $name" -ForegroundColor Red; $script:fail++ }
}
$py = Get-Command python -ErrorAction SilentlyContinue
if (-not $py) { Write-Host 'SKIP  builds: python not found'; exit 0 }

$dir = Join-Path ([System.IO.Path]::GetTempPath()) ("vault-loop-builds-" + [guid]::NewGuid())
$vault = Join-Path $dir 'inbox'; $cfgDir = Join-Path $dir 'cfg'; $dockerRoot = Join-Path $dir 'docker'
$planVault = Join-Path $dir 'News Bulletin'; $stdDir = Join-Path $dir 'Standards'; $fixtures = Join-Path $dir 'fixtures'
New-Item -ItemType Directory -Path $vault, $cfgDir, $dockerRoot, $planVault, $stdDir, $fixtures | Out-Null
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
function Note([string]$rel) { [System.IO.File]::ReadAllText((Join-Path $vault $rel)) }

$plane = Start-Fake 'fake-plane.py' @($planeToken, '0', '1', 'u-bot') 'plane'
$n8n = Start-Fake 'fake-n8n.py' @($workerToken) 'n8n'
function Dump { Invoke-RestMethod "$($plane.Url)/_dump" }
function Proj([string]$ident) { @((Dump).projects | Where-Object identifier -eq $ident)[0] }
function Jobs { $j = Invoke-RestMethod "$($n8n.Url)/_jobs"; @($j) }
function Captures { $c = Invoke-RestMethod "$($n8n.Url)/_captures"; $c }
function Calls { @(Get-Content (Join-Path $dockerRoot 'calls.log') -ErrorAction SilentlyContinue | ForEach-Object { $_ | ConvertFrom-Json }) }
function Triage([string]$ref) {
  Invoke-RestMethod -Method Post "$($n8n.Url)/_enqueue" -ContentType 'application/json' -Body (@{ kind = 'triage'; ref = $ref } | ConvertTo-Json) | Out-Null
}
function Alerts([string]$title) { @(Captures | Where-Object { $_.path -eq '/ntfy/topic' -and [uri]::UnescapeDataString($_.query) -match "title=$([regex]::Escape($title))" }) }
function Fixture([string]$name, $rm) { $p = Join-Path $fixtures "$name.json"; [System.IO.File]::WriteAllText($p, ($rm | ConvertTo-Json -Depth 8), $u8); $p }
function Roadmap {
  # A fresh copy each time, so a test can break one field.
  [ordered]@{
    name = 'News Bulletin'; identifier = 'NB'; summary = 'A keyword news magazine.'; repo = 'o/news-bulletin'; visibility = 'public'
    modules = @(
      [ordered]@{ name = 'Phase 1 - one keyword'; goal = 'One keyword from one source.'
                  items = @([ordered]@{ name = 'Fetch one source'; description = 'Read one feed.'; acceptance = @('the feed is parsed'); requirements = @('OBS-01') },
                            [ordered]@{ name = 'Show the page'; description = 'One page.'; acceptance = @('the page renders'); requirements = @('OBS-01', 'REL-01') }) }
      [ordered]@{ name = 'Phase 2 - many keywords'; goal = 'Any keyword.'
                  items = @([ordered]@{ name = 'Add keywords'; description = 'Many keywords.'; acceptance = @('two keywords work'); requirements = @('REL-01') }) }
    )
    decisions = @([ordered]@{ name = 'Pick the name'; question = 'What is it called?'; options = @('Bulletin', 'Digest'); blocks_module = 2 })
    not_covered = @([ordered]@{ id = 'BAK-01'; why = 'where backups go is your call' })
  }
}

try {
  Write-Note 'Systems.md' @'
## For the loop

| System | Name | Repo | Plane project | Vault |
|---|---|---|---|---|
| alpha | Alpha | `o/alpha` | `ALP` | - |
| planned | Planned | - (planned) | `PLN` | - |

## Other notes

kept
'@
  $env:PLANE_API_TOKEN = $planeToken
  & pwsh -NoProfile -File (Join-Path $root 'pc\setup-plane.ps1') -Registry (Join-Path $vault 'Systems.md') -BaseUrl $plane.Url -Workspace ws -Member loop-bot -Apply *> $null
  Remove-Item Env:\PLANE_API_TOKEN

  [System.IO.File]::WriteAllText((Join-Path $planVault 'Roadmap.md'), "# Roadmap`n`nPhase 1: one keyword.`n", $u8)
  [System.IO.File]::WriteAllText((Join-Path $stdDir 'Requirements.md'), "# Requirements`n`n### OBS-01 Metrics`n**Core** - applies: ``all```n`nExpose /metrics.`n", $u8)
  [System.IO.File]::WriteAllText((Join-Path $stdDir 'Release gate.md'), "---`ntags: [checklist]`n---`n# Release gate`n`n- [ ] backups tested`n- [ ] restore tested`n", $u8)

  foreach ($t in @(@('worker-token', $workerToken), @('plane-token', $planeToken), @('claude-token', $claudeToken), @('github-token', $ghToken), @('ntfy-token', 'tn-x'))) {
    Set-Content -Path (Join-Path $cfgDir $t[0]) -Value $t[1] -NoNewline
  }
  function Set-Config([int]$cap) {
    @{ n8nUrl = $n8n.Url; planeUrl = $plane.Url; planeWebUrl = 'https://plane.example.test'; workspace = 'ws'; vault = $vault
       registry = 'Systems.md'; docker = (Join-Path $root 'test\fake-docker.ps1'); maxCodingPerDay = $cap; vaultsRoot = $dir
       ntfyUrl = "$($n8n.Url)/ntfy/topic"; standards = $stdDir; owner = 'owner' } |
      ConvertTo-Json | Set-Content -Path (Join-Path $cfgDir 'config.json') -Encoding utf8
  }
  $env:FAKE_DOCKER_ROOT = $dockerRoot
  $wk = @('-NoProfile', '-File', (Join-Path $root 'pc\worker.ps1'), '-ConfigDir', $cfgDir)
  function Run([string]$fixture) { $env:FAKE_PLAN = $fixture; & pwsh @wk 2>&1 | Out-String }
  $good = Fixture 'good' (Roadmap)
  $idea = "---`ntype: idea`nstatus: ready`nsystems: [news]`nplan: News Bulletin`n---`n# A news magazine`n`nKeywords in, a magazine out.`n"

  # --- capped: the plan waits, the note stays ready ------------------------------------
  Set-Config 1
  $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
  @{ codingStarts = @($now); pausedUntil = 0 } | ConvertTo-Json | Set-Content (Join-Path $cfgDir 'state.json') -Encoding utf8
  Write-Note 'Wishlist/News.md' $idea
  Triage 'Wishlist/News.md'
  $out = Run $good
  $j = @(Jobs | Where-Object ref -eq 'Wishlist/News.md')[0]
  Check "plan: capped -> note stays ready, nothing created" ($j.status -eq 'done' -and $j.detail -match 'new system plan waits: daily cap' -and
    (Note 'Wishlist/News.md') -match '(?m)^status: ready$' -and -not (Proj 'NB') -and @(Calls | Where-Object step -eq 'plan').Count -eq 0)

  # --- the happy path ---------------------------------------------------------------------
  Remove-Item (Join-Path $cfgDir 'state.json')
  Set-Config 10
  Triage 'Wishlist/News.md'
  $out = Run $good
  $nb = Proj 'NB'
  $st = @{}; foreach ($s in $nb.states) { $st[$s.id] = $s.name }
  $lb = @{}; foreach ($l in $nb.labels) { $lb[$l.name] = $l.id }
  $stateNames = @($nb.states | ForEach-Object name)
  Check "plan: project NB created with seven states and labels" ($nb -and $nb.name -eq 'News Bulletin' -and
    @('Proposed', 'Approved', 'Agent working', 'In review', 'Merge', 'Needs you', 'Done' | Where-Object { $stateNames -notcontains $_ }).Count -eq 0 -and
    @('change', 'project', 'incident', 'small', 'build-plan', 'decision', 'planner', 'release-gate' | Where-Object { -not $lb[$_] }).Count -eq 0)
  Check "plan: modules in roadmap order" ((@($nb.modules | ForEach-Object name) -join '|') -eq 'Phase 1 - one keyword|Phase 2 - many keywords')
  $bySeq = @{}; foreach ($i in $nb.issues) { $bySeq[[int]$i.sequence_id] = $i }
  $m1 = @($nb.modules)[0]; $m2 = @($nb.modules)[1]
  Check "plan: no roadmap item in Plane until its line is ticked" (@($nb.issues).Count -eq 3 -and @($m1.issue_ids).Count -eq 0 -and
    -not @($nb.issues | Where-Object { "$($_.external_id)" -match '/m\d+/i\d+$' }).Count)
  $bp = $bySeq[1]
  Check "plan: Build plan item labelled build-plan, lists the items and points at the note" ($bp.name -match 'Build plan' -and @($bp.labels) -contains $lb['build-plan'] -and $bp.priority -eq 'medium' -and
    $bp.description_html -match 'Repo: o/news-bulletin \(public\)' -and $bp.description_html -match 'A keyword news magazine' -and
    $bp.description_html -match 'BAK-01' -and $bp.description_html -match 'Approved' -and $bp.description_html -match 'auto-merge' -and
    $bp.description_html -match 'Fetch one source' -and $bp.description_html -match 'Add keywords' -and $bp.description_html -match '## Tickets')
  $dec = $bySeq[2]
  Check "plan: decisions in Needs you labelled decision" ($dec.name -eq 'Pick the name' -and $st[$dec.state] -eq 'Needs you' -and @($dec.labels) -contains $lb['decision'] -and
    $dec.description_html -match 'What is it called\?' -and $dec.description_html -match 'Digest' -and $dec.description_html -match 'Blocks module: 2')
  $gate = $bySeq[3]
  Check "plan: Deploy + Release gate in the last module, in Needs you, labelled release-gate, with the gate checklist" ($gate.name -eq 'Deploy + Release gate' -and $st[$gate.state] -eq 'Needs you' -and
    @($gate.labels) -contains $lb['release-gate'] -and
    (@($m2.issue_ids) -join ',') -eq $gate.id -and $gate.description_html -match 'backups tested' -and $gate.description_html -match 'restore tested')
  $n = Note 'Wishlist/News.md'
  Check "plan: the roadmap is in the note under ## Tickets, unticked, by module" (
    $n -match "(?s)## Tickets\n\nTick a line.*?\n\n### Module 1: Phase 1 - one keyword\n\n- \[ \] Fetch one source %%m1/i1%%\n- \[ \] Show the page %%m1/i2%%\n\n### Module 2: Phase 2 - many keywords\n\n- \[ \] Add keywords %%m2/i1%%\n\n## Loop" -and
    $n -match 'Keywords in, a magazine out\.\n\n## Tickets')
  Check "plan: the roadmap is kept on the PC for the ticked lines" ((Get-Content -Raw (Join-Path $cfgDir 'builds\news.roadmap.json') | ConvertFrom-Json).identifier -eq 'NB')
  $reg = [System.IO.File]::ReadAllText((Join-Path $vault 'Systems.md'))
  Check "plan: registry row added (Repo -)" ($reg -match '(?m)^\| alpha \|' -and $reg -match '(?m)^\| news \| News Bulletin \| - \| `NB` \| News Bulletin \|$' -and
    $reg -match '\|\n\n## Other notes\n\nkept')
  $n = Note 'Wishlist/News.md'
  Check "plan: note queued with plane: [NB-1]" ($n -match '(?m)^status: queued$' -and $n -match '(?m)^plane: \[NB-1\]$' -and $n -match 'plane.example.test/ws/browse/NB-1/')
  $a = Alerts 'Plan ready: News Bulletin'
  Check "plan: alert Plan ready" ($a.Count -eq 1 -and [uri]::UnescapeDataString($a[0].query) -match 'click=https://plane.example.test/ws/browse/NB-1/')
  $pc = @(Calls | Where-Object step -eq 'plan')
  Check "plan: keys - Claude only, /vault and /standards read-only" ($pc.Count -eq 1 -and (@($pc[0].env) -join ',') -eq 'CLAUDE_CODE_OAUTH_TOKEN' -and
    @($pc[0].ro) -contains '/vault' -and @($pc[0].ro) -contains '/standards' -and @($pc[0].mounts) -contains '/job' -and -not $pc[0].secretOnCmd)
  function Kept([string]$f) { $p = Join-Path $dockerRoot "last-plan\$f"; if (Test-Path $p) { [System.IO.File]::ReadAllText($p) } else { '' } }
  $pr = Kept 'prompt.md'
  Check "plan: the note is at /job/idea.md, the prompt asks for roadmap.json and Core coverage" (
    (Kept 'idea.md') -match 'Keywords in, a magazine out' -and $pr -match '/job/roadmap\.json' -and $pr -match 'Core' -and $pr -match 'not_covered' -and
    $pr -match '/vault' -and $pr -notmatch [regex]::Escape($claudeToken))
  $stJ = if (Test-Path (Join-Path $cfgDir 'state.json')) { Get-Content -Raw (Join-Path $cfgDir 'state.json') | ConvertFrom-Json } else { @{} }
  Check "plan: counts as a coding start" (@($stJ.codingStarts | Where-Object { $_ }).Count -eq 1)

  # --- ticking roadmap lines makes the items, in roadmap order whatever the tick order ---
  function Tick([string]$ref, [string]$pattern) {
    $p = Join-Path $vault $ref
    [System.IO.File]::WriteAllText($p, ([System.IO.File]::ReadAllText($p) -replace "(?m)^- \[ \] ($pattern)", '- [x] $1'), $u8)
  }
  $planCalls = @(Calls | Where-Object step -eq 'plan').Count
  Tick 'Wishlist/News.md' 'Show the page'; Triage 'Wishlist/News.md'
  $out = Run $good
  Tick 'Wishlist/News.md' 'Fetch one source'; Tick 'Wishlist/News.md' 'Add keywords'; Triage 'Wishlist/News.md'
  $out = Run $good
  $nb = Proj 'NB'
  $bySeq = @{}; foreach ($i in $nb.issues) { $bySeq[[int]$i.sequence_id] = $i }
  $m1 = @($nb.modules)[0]; $m2 = @($nb.modules)[1]
  Check "tick: each ticked line -> one Proposed item in its module, from the roadmap" (@($nb.issues).Count -eq 6 -and
    $bySeq[4].name -eq 'Show the page' -and $bySeq[5].name -eq 'Fetch one source' -and $bySeq[6].name -eq 'Add keywords' -and
    @(4, 5, 6 | Where-Object { $st[$bySeq[$_].state] -ne 'Proposed' }).Count -eq 0 -and
    @($m1.issue_ids) -contains $bySeq[4].id -and @($m1.issue_ids) -contains $bySeq[5].id -and @($m2.issue_ids) -contains $bySeq[6].id -and
    $bySeq[4].description_html -match 'Requirements: OBS-01, REL-01' -and $bySeq[5].description_html -match 'the feed is parsed' -and
    $bySeq[5].description_html -match 'Module goal: One keyword from one source\.' -and $bySeq[6].description_html -match 'Requirements: REL-01' -and
    $bySeq[5].external_source -eq 'vault-loop-build' -and $bySeq[5].external_id -eq 'NB/m1/i1')
  $rel = { param($i) @($i.relations.blocked_by) }
  Check "plane: decisions, gate and ticked items are sub-issues of the Build plan" (
    @(2, 3, 4, 5, 6 | Where-Object { "$($bySeq[$_].parent)" -ne "$($bySeq[1].id)" }).Count -eq 0 -and -not $bySeq[1].parent)
  Check "plane: ticked items are blocked by the one before them in the roadmap, and by the decisions of their module" (
    (& $rel $bySeq[4]) -join ',' -eq "$($bySeq[5].id)" -and -not (& $rel $bySeq[5]).Count -and
    (& $rel $bySeq[6]) -contains "$($bySeq[4].id)" -and (& $rel $bySeq[6]) -contains "$($bySeq[2].id)")
  Check "plane: Modules are planned, led by the owner" (@($nb.modules | Where-Object { $_.lead -ne 'u-owner' -or $_.status -ne 'planned' }).Count -eq 0)
  $n = Note 'Wishlist/News.md'
  Check "tick: the lines link their items, the note lists them, no Claude run" (
    $n -match '(?m)^- \[x\] Show the page %%m1/i2%% → \[NB-4\]\(https://plane.example.test/ws/browse/NB-4/\)$' -and
    $n -match '(?m)^- \[x\] Fetch one source %%m1/i1%% → \[NB-5\]\(' -and $n -match '(?m)^- \[x\] Add keywords %%m2/i1%% → \[NB-6\]\(' -and
    $n -match '(?m)^plane: \[NB-1, NB-4, NB-5, NB-6\]$' -and $n -match 'tickets in Plane: \[NB-4\]' -and $n -match '(?m)^status: queued$' -and
    @(Calls | Where-Object step -eq 'plan').Count -eq $planCalls)
  Triage 'Wishlist/News.md'
  $out = Run $good
  Check "tick: synced again with nothing new -> nothing made" (@((Proj 'NB').issues).Count -eq 6 -and
    @(Jobs | Where-Object ref -eq 'Wishlist/News.md')[-1].detail -match 'no new ticked lines')

  . (Join-Path $root 'pc\loop-common.ps1')
  $dupErr = try { Add-RegistryRow (Join-Path $vault 'Systems.md') @{ System = 'news'; Name = 'Again'; 'Plane project' = '`NB2`'; Repo = '-'; Vault = '-' }; '' } catch { "$($_.Exception.Message)" }
  Check "registry: a duplicate System is refused, the file unchanged" ($dupErr -match 'news' -and [System.IO.File]::ReadAllText((Join-Path $vault 'Systems.md')) -eq $reg)

  # --- bad roadmaps: nothing created, note open with the reason, Needs you ---------------
  $projCount = @((Dump).projects).Count
  $r61 = Roadmap; $r61.identifier = 'BIG'
  $r61.modules[0].items = @(1..60 | ForEach-Object { [ordered]@{ name = "Item $_"; description = 'x'; acceptance = @(); requirements = @() } })
  $taken = Roadmap; $taken.identifier = 'ALP'
  $nogoal = Roadmap; $nogoal.identifier = 'NG'; $nogoal.modules[1].Remove('goal')
  # The name goes into the registry table: no |, no line break, at most 80 characters.
  $pipe = Roadmap; $pipe.identifier = 'PIPE'; $pipe.name = 'News | Bulletin'
  $twoline = Roadmap; $twoline.identifier = 'TWO'; $twoline.name = "News`nBulletin"
  $longname = Roadmap; $longname.identifier = 'LONG'; $longname.name = 'N' * 81
  $nameRule = 'name must be one line of at most 80 characters'
  foreach ($case in @(@('big', $r61, '61 items|at most 60'), @('taken', $taken, 'ALP.*taken|taken.*ALP'), @('nogoal', $nogoal, 'goal'),
                      @('pipe', $pipe, $nameRule), @('twoline', $twoline, $nameRule), @('longname', $longname, $nameRule))) {
    $ref = "Wishlist/Bad $($case[0]).md"
    Write-Note $ref ($idea -replace 'systems: \[news\]', "systems: [bad$($case[0])]")
    Triage $ref
    Remove-Item (Join-Path $cfgDir 'state.json') -ErrorAction SilentlyContinue
    $out = Run (Fixture $case[0] $case[1])
    $n = Note $ref
    Check "plan: bad roadmap ($($case[0])) -> nothing created, note open with the reason, alert Needs you" (
      @((Dump).projects).Count -eq $projCount -and $n -match '(?m)^status: open$' -and $n -match "needs you" -and $n -match $case[2] -and
      (Alerts "Needs you: Bad $($case[0])").Count -eq 1 -and -not ([System.IO.File]::ReadAllText((Join-Path $vault 'Systems.md')) -match "bad$($case[0])"))
  }

  # --- a plan folder that doesn't exist ------------------------------------------------
  $planCalls = @(Calls | Where-Object step -eq 'plan').Count
  Write-Note 'Wishlist/Lost.md' ($idea -replace 'systems: \[news\]', 'systems: [lost]' -replace 'plan: News Bulletin', 'plan: Nowhere')
  Triage 'Wishlist/Lost.md'
  $out = Run $good
  $n = Note 'Wishlist/Lost.md'
  Check "plan: missing plan folder -> needs you, no container" ($n -match '(?m)^status: open$' -and $n -match 'needs you: plan folder Nowhere not found' -and
    @(Calls | Where-Object step -eq 'plan').Count -eq $planCalls -and (Alerts 'Needs you: Lost').Count -eq 1)

  # --- a new system's id must be a plain name (it becomes a folder and registry cell) ---
  Write-Note 'Wishlist/Spaced.md' ($idea -replace 'systems: \[news\]', 'systems: [my news]')
  Triage 'Wishlist/Spaced.md'
  $out = Run $good
  $n = Note 'Wishlist/Spaced.md'
  Check "plan: a system id with a space -> needs you, no container" ($n -match '(?m)^status: open$' -and
    $n -match "needs you: the system id 'my news' may only use letters, digits, \., _ and -" -and
    @(Calls | Where-Object step -eq 'plan').Count -eq $planCalls -and (Alerts 'Needs you: Spaced').Count -eq 1)

  # --- the bot may not create projects (403) -------------------------------------------
  Invoke-RestMethod -Method Post "$($plane.Url)/_deny_project_create" -ContentType 'application/json' -Body '{"on": true}' | Out-Null
  $r403 = Roadmap; $r403.identifier = 'DEN'
  Write-Note 'Wishlist/Denied.md' ($idea -replace 'systems: \[news\]', 'systems: [denied]')
  Triage 'Wishlist/Denied.md'
  Remove-Item (Join-Path $cfgDir 'state.json') -ErrorAction SilentlyContinue
  $out = Run (Fixture 'denied' $r403)
  $n = Note 'Wishlist/Denied.md'
  Check "plan: Plane refuses project creation (403) -> needs you: make loop-bot a workspace Admin, nothing created" (
    $n -match '(?m)^status: open$' -and $n -match 'make loop-bot a workspace Admin in Plane \(Workspace settings -> Members\), then set this note back to ready' -and
    $n -notmatch 'setup-plane' -and -not (Proj 'DEN') -and @((Dump).projects).Count -eq $projCount -and (Alerts 'Needs you: Denied').Count -eq 1)
  Invoke-RestMethod -Method Post "$($plane.Url)/_deny_project_create" -ContentType 'application/json' -Body '{"on": false}' | Out-Null
  Check "plan: 403 -> the roadmap is saved for the retry" (Test-Path (Join-Path $cfgDir 'builds\denied.json'))

  # Ready again once loop-bot is Admin: the saved roadmap is used, Claude is not run again.
  function SetReady([string]$ref) {
    $p = Join-Path $vault $ref
    [System.IO.File]::WriteAllText($p, ([System.IO.File]::ReadAllText($p) -replace '(?m)^status: open$', 'status: ready'), $u8)
  }
  $planCalls = @(Calls | Where-Object step -eq 'plan').Count
  SetReady 'Wishlist/Denied.md'; Triage 'Wishlist/Denied.md'
  $out = Run (Fixture 'other' ((Roadmap) | ForEach-Object { $_.identifier = 'OTHER'; $_ }))
  $den = Proj 'DEN'
  Check "plan: 403 then ready -> continues with the saved plan, no second Claude run" ($den -and @($den.issues).Count -eq 3 -and -not (Proj 'OTHER') -and
    @(Calls | Where-Object step -eq 'plan').Count -eq $planCalls -and (Note 'Wishlist/Denied.md') -match '(?m)^status: queued$' -and
    -not (Test-Path (Join-Path $cfgDir 'builds\denied.json')))

  # --- Plane fails part-way: what exists is kept, the note goes to open ------------------
  Invoke-RestMethod -Method Post "$($plane.Url)/_fail_module_issues" -ContentType 'application/json' -Body '{"on": true}' | Out-Null
  $rHalf = Roadmap; $rHalf.identifier = 'HALF'
  Write-Note 'Wishlist/Half.md' ($idea -replace 'systems: \[news\]', 'systems: [half]')
  Triage 'Wishlist/Half.md'
  Remove-Item (Join-Path $cfgDir 'state.json') -ErrorAction SilentlyContinue
  $out = Run (Fixture 'half' $rHalf)
  Invoke-RestMethod -Method Post "$($plane.Url)/_fail_module_issues" -ContentType 'application/json' -Body '{"on": false}' | Out-Null
  $n = Note 'Wishlist/Half.md'
  $jH = @(Jobs | Where-Object ref -eq 'Wishlist/Half.md')[0]
  Check "plan: Plane fails part-way -> job failed, project kept, note says where it stopped and how to continue" ($jH.status -eq 'failed' -and (Proj 'HALF') -and
    $n -match '(?m)^status: open$' -and
    $n -match "needs you: creating HALF in Plane stopped while adding the Deploy \+ Release gate; what was made is kept - set this note to ready to continue where it stopped \(same plan, no new Claude run\)\. Error: .*HTTP 500")
  Check "plan: Plane fails part-way -> alert Plan stopped" ((Alerts 'Plan stopped: Half').Count -eq 1)
  $planCalls = @(Calls | Where-Object step -eq 'plan').Count
  Remove-Item (Join-Path $cfgDir 'state.json') -ErrorAction SilentlyContinue
  Invoke-RestMethod -Method Post "$($n8n.Url)/_enqueue" -ContentType 'application/json' -Body '{"kind":"scan","ref":"ready"}' | Out-Null
  $out = Run (Fixture 'half' $rHalf)
  Check "plan: Plane fails part-way -> the next scan runs no second plan" (@(Calls | Where-Object step -eq 'plan').Count -eq $planCalls -and
    (Note 'Wishlist/Half.md') -match '(?m)^status: open$')

  function StartsNow { $sp = Join-Path $cfgDir 'state.json'; if (Test-Path $sp) { @((Get-Content -Raw $sp | ConvertFrom-Json).codingStarts | Where-Object { $_ }).Count } else { 0 } }
  # Ready again: continues where it stopped - nothing made twice, no Claude run, no cap use.
  $halfBefore = @((Proj 'HALF').issues).Count
  $starts = (StartsNow)
  SetReady 'Wishlist/Half.md'; Triage 'Wishlist/Half.md'
  $out = Run (Fixture 'other' ((Roadmap) | ForEach-Object { $_.identifier = 'OTHER'; $_ }))
  $hp = Proj 'HALF'
  $hSeq = @{}; foreach ($i in $hp.issues) { $hSeq[[int]$i.sequence_id] = $i }
  $hm = @($hp.modules)
  $hGate = @($hp.issues | Where-Object name -eq 'Deploy + Release gate')
  Check "plan: continue -> the half project is finished, nothing duplicated" ($halfBefore -ge 2 -and @($hp.issues).Count -eq 3 -and
    $hm.Count -eq 2 -and (@($hm | ForEach-Object name) -join '|') -eq 'Phase 1 - one keyword|Phase 2 - many keywords' -and
    $hGate.Count -eq 1 -and @($hm[0].issue_ids).Count -eq 0 -and (@($hm[1].issue_ids) -join ',') -eq $hGate[0].id)
  $n = Note 'Wishlist/Half.md'
  Check "plan: continue -> no Claude run, no cap use, note queued, registry row, saved plan removed" (
    @(Calls | Where-Object step -eq 'plan').Count -eq $planCalls -and -not (Proj 'OTHER') -and
    (StartsNow) -eq $starts -and
    $n -match '(?m)^status: queued$' -and $n -match 'continued after the earlier stop' -and (Alerts 'Plan ready: News Bulletin').Count -ge 2 -and
    [System.IO.File]::ReadAllText((Join-Path $vault 'Systems.md')) -match '(?m)^\| half \| News Bulletin \| - \| `HALF` \|' -and
    -not (Test-Path (Join-Path $cfgDir 'builds\half.json')) -and (Test-Path (Join-Path $cfgDir 'builds\half.roadmap.json')) -and
    ([regex]::Matches($n, '%%m1/i1%%')).Count -eq 1)
  Check "plan: build items are not read as linked to a ticket note" (@($hp.issues | Where-Object { $_.external_source -eq 'vault-loop' }).Count -eq 1)

  # --- a planned system (registry row without a repo, empty project): planned into it ------
  $projCount = @((Dump).projects).Count
  # Made before its plan, with Modules off (like a real planned project): the plan turns them on.
  Invoke-RestMethod -Method Patch "$($plane.Url)/api/v1/workspaces/ws/projects/$((Proj 'PLN').id)/" -Headers @{ 'X-Api-Key' = $planeToken } `
    -ContentType 'application/json' -Body '{"module_view": false}' | Out-Null
  $rPl = Roadmap; $rPl.identifier = 'XYZ'
  Write-Note 'Wishlist/Planned.md' ($idea -replace 'systems: \[news\]', "systems: [planned]`npriority: core")
  # First try stops after the Build plan item (Plane refuses the Modules): set ready again, it continues.
  Invoke-RestMethod -Method Post "$($plane.Url)/_fail_modules" -ContentType 'application/json' -Body '{"on": true}' | Out-Null
  Triage 'Wishlist/Planned.md'
  Remove-Item (Join-Path $cfgDir 'state.json') -ErrorAction SilentlyContinue
  $out = Run (Fixture 'planned' $rPl)
  Invoke-RestMethod -Method Post "$($plane.Url)/_fail_modules" -ContentType 'application/json' -Body '{"on": false}' | Out-Null
  $planCalls = @(Calls | Where-Object step -eq 'plan').Count
  Check "plan: a planned system's plan stopped part-way -> needs you, Build plan kept" (
    (Note 'Wishlist/Planned.md') -match '(?m)^status: open$' -and @((Proj 'PLN').issues | Where-Object name -match '^Build plan').Count -eq 1)
  Check "plan: the idea note's priority (core) becomes the Build plan's (high)" (@((Proj 'PLN').issues | Where-Object name -match '^Build plan')[0].priority -eq 'high')
  Write-Note 'Wishlist/Planned.md' ((Note 'Wishlist/Planned.md') -replace '(?m)^status: open$', 'status: ready')
  Triage 'Wishlist/Planned.md'
  $out = Run (Fixture 'planned' $rPl)
  Check "plan: setting it ready again continues the same plan (no new Claude run), not a plain ticket" (
    @(Calls | Where-Object step -eq 'plan').Count -eq $planCalls -and @((Proj 'PLN').issues | Where-Object external_id -eq 'Wishlist/Planned.md#planned').Count -eq 1 -and $out -match 'continued after the earlier stop')
  $pl = Proj 'PLN'
  $own = { param($i) @($i.assignees) -contains 'u-owner' }
  Check "owner: the Build plan, decisions and gate wait on the owner and are assigned to them" (
    @($pl.issues).Count -eq 3 -and @($pl.issues | Where-Object { -not (& $own $_) }).Count -eq 0)
  $n = Note 'Wishlist/Planned.md'
  $regTxt = [System.IO.File]::ReadAllText((Join-Path $vault 'Systems.md'))
  Check "plan: a planned system's idea -> roadmap in its existing project, its identifier kept, no new project or row" (
    @((Dump).projects).Count -eq $projCount -and -not (Proj 'XYZ') -and @($pl.issues).Count -eq 3 -and
    @($pl.issues | Where-Object name -match '^Build plan').Count -eq 1 -and @($pl.modules).Count -eq 2 -and
    $n -match '(?m)^status: queued$' -and $n -match '(?m)^plane: \[PLN-1\]$' -and $n -match '- \[ \] Fetch one source %%m1/i1%%' -and
    ([regex]::Matches($regTxt, '(?m)^\| planned \|')).Count -eq 1)
  Write-Note 'Wishlist/Planned again.md' ($idea -replace 'systems: \[news\]', 'systems: [planned]')
  $planCalls = @(Calls | Where-Object step -eq 'plan').Count
  Triage 'Wishlist/Planned again.md'
  $out = Run (Fixture 'planned' $rPl)
  Check "plan: a planned system that already has a Build plan -> an ordinary ticket, no second plan" (
    @(Calls | Where-Object step -eq 'plan').Count -eq $planCalls -and @((Proj 'PLN').issues | Where-Object external_id -eq 'Wishlist/Planned again.md#planned').Count -eq 1)

  # --- Phase 5 task 5: approving the Build plan creates the repo, once ---------------------
  . (Join-Path $root 'pc\builds.ps1')
  Set-PlaneClient $plane.Url 'ws' $planeToken
  $hdr = @{ 'X-Api-Key' = $planeToken }
  function Api5([string]$method, [string]$path, $body = $null) {
    # The owner's change in Plane: the in-process functions must read it at once, so forget
    # Get-All's cache (a real run accepts up to planeReadSeconds of not seeing it).
    $script:planeReads = @{}
    $p = @{ Method = $method; Uri = "$($plane.Url)/api/v1/workspaces/ws$path"; Headers = $hdr }
    if ($body) { $p.Body = ($body | ConvertTo-Json -Depth 5); $p.ContentType = 'application/json' }
    Invoke-RestMethod @p
  }
  function ApproveBuild([string]$repoMode) {
    $np = Proj 'NB'; $bpi = @($np.issues | Where-Object sequence_id -eq 1)[0]
    $ap = @($np.states | Where-Object name -eq 'Approved')[0].id
    Api5 PATCH "/projects/$($np.id)/issues/$($bpi.id)/" @{ state = $ap } | Out-Null
    Invoke-RestMethod -Method Post "$($n8n.Url)/_enqueue" -ContentType 'application/json' -Body (@{ kind = 'plane-item'; ref = $bpi.id } | ConvertTo-Json) | Out-Null
    $env:FAKE_REPO = $repoMode
    & pwsh @wk 2>&1 | Out-String | Out-Null
  }
  function BpState { $np = Proj 'NB'; $i = @($np.issues | Where-Object sequence_id -eq 1)[0]; @($np.states | Where-Object id -eq $i.state)[0].name }
  function RepoCalls { @(Calls | Where-Object step -eq 'create-repo') }
  function BpComments { @((Api5 GET "/projects/$((Proj 'NB').id)/issues/$(@((Proj 'NB').issues | Where-Object sequence_id -eq 1)[0].id)/comments/").results) }
  Remove-Item (Join-Path $cfgDir 'state.json') -ErrorAction SilentlyContinue

  ApproveBuild 'exists-other'
  $cm = [System.Net.WebUtility]::HtmlDecode((BpComments | ForEach-Object { $_.comment_html }) -join ' ')
  Check "build: repo exists, not ours -> Needs you, nothing created" ((BpState) -eq 'Needs you' -and (RepoCalls).Count -eq 1 -and
    -not (Test-Path (Join-Path $dockerRoot 'repos.log')) -and $cm -match "repo exists and this build didn't create it: pick another name or delete it" -and
    $cm -notmatch 'created repo' -and (Alerts 'Needs you: NB-1').Count -eq 1 -and
    [System.IO.File]::ReadAllText((Join-Path $vault 'Systems.md')) -match '(?m)^\| news \| News Bulletin \| - \|')

  ApproveBuild 'new'
  $repoLog = @(Get-Content (Join-Path $dockerRoot 'repos.log') -ErrorAction SilentlyContinue)
  $cm = @(BpComments | Where-Object { $_.comment_html -match 'vault-loop: created repo o/news-bulletin' })
  Check "build: approve -> repo created once, Build plan In review, registry Repo set, alert" (
    $repoLog.Count -eq 1 -and $repoLog[0] -match 'o/news-bulletin public' -and (RepoCalls).Count -eq 2 -and (BpState) -eq 'In review' -and $cm.Count -eq 1 -and
    [System.IO.File]::ReadAllText((Join-Path $vault 'Systems.md')) -match '(?m)^\| news \| News Bulletin \| `o/news-bulletin` \| `NB` \|' -and
    (Alerts 'Build started: News Bulletin').Count -eq 1)

  ApproveBuild 'exists-other'
  Check "build: approve again -> repo step skipped (ours)" ((RepoCalls).Count -eq 2 -and @(Get-Content (Join-Path $dockerRoot 'repos.log')).Count -eq 1 -and
    (BpState) -eq 'In review' -and @(BpComments | Where-Object { $_.comment_html -match 'created repo' }).Count -eq 1 -and (Alerts 'Build started: News Bulletin').Count -eq 2)

  $rc = (RepoCalls)[-1]
  Check "build: keys - create-repo GitHub only" ((@($rc.env) -contains 'GH_TOKEN') -and (@($rc.env) -notcontains 'CLAUDE_CODE_OAUTH_TOKEN') -and
    (@($rc.env | Where-Object { $_ -match 'PLANE|CLAUDE' }).Count -eq 0) -and -not $rc.secretOnCmd -and @($rc.mounts).Count -eq 0)

  $np = Proj 'NB'; $bpi = @($np.issues | Where-Object sequence_id -eq 1)[0]
  Check "build: auto-merge off without the comment" ((Get-AutoMerge $np $bpi) -eq $false)
  Api5 POST "/projects/$($np.id)/issues/$($bpi.id)/comments/" @{ comment_html = '<p>vault-loop: auto-merge is off unless the owner comments it.</p>' } | Out-Null
  Check "build: bot's own comment saying auto-merge doesn't count" ((Get-AutoMerge $np $bpi) -eq $false)
  function OwnerSays([string]$html) {
    Invoke-RestMethod -Method Post "$($plane.Url)/_comment" -ContentType 'application/json' -Body (@{ project = $np.id; issue = $bpi.id; comment_html = $html; created_by = 'u-owner' } | ConvertTo-Json) | Out-Null
  }
  OwnerSays '<p>Please use Auto-Merge.</p>'
  Check "build: a comment that only mentions auto-merge doesn't turn it on" ((Get-AutoMerge $np $bpi) -eq $false)
  OwnerSays '<p>no auto-merge</p>'
  Check "build: 'no auto-merge' doesn't turn it on" ((Get-AutoMerge $np $bpi) -eq $false)
  OwnerSays '<p>Looks good.<br>Auto-Merge </p>'
  Check "build: auto-merge on with the owner's comment (a line of only auto-merge, any case)" ((Get-AutoMerge $np $bpi) -eq $true)

  $b = Get-Build $np
  Check "build: Get-Build shape - modules in order, items by sequence, decisions, gate, repo" (
    $b.Plan.id -eq $bpi.id -and (@($b.Modules | ForEach-Object Name) -join '|') -eq 'Phase 1 - one keyword|Phase 2 - many keywords' -and
    $b.Modules[0].Goal -eq 'One keyword from one source.' -and (@($b.Modules[0].Items | ForEach-Object name) -join '|') -eq 'Fetch one source|Show the page' -and
    (@($b.Modules[1].Items | ForEach-Object name) -join '|') -eq 'Add keywords|Deploy + Release gate' -and
    @($b.Decisions).Count -eq 1 -and $b.Decisions[0].name -eq 'Pick the name' -and $b.Gate.name -eq 'Deploy + Release gate' -and
    $b.AutoMerge -eq $true -and $b.Repo -eq 'o/news-bulletin' -and $b.Proj.id -eq $np.id -and
    $null -eq (Get-Build (Proj 'ALP')) -and (@(Get-ItemLabels $np $bpi) -join ',') -eq 'build-plan')

  # --- Phase 5 task 6: decision items are answered by comment ------------------------------
  function DecItem { $p = Proj 'NB'; @($p.issues | Where-Object sequence_id -eq 2)[0] }
  function DecState { $p = Proj 'NB'; $i = DecItem; @($p.states | Where-Object id -eq $i.state)[0].name }
  function DecComments { $p = Proj 'NB'; @((Api5 GET "/projects/$($p.id)/issues/$((DecItem).id)/comments/").results) }
  function ApproveDecision {
    $p = Proj 'NB'; $ap = @($p.states | Where-Object name -eq 'Approved')[0].id
    Api5 PATCH "/projects/$($p.id)/issues/$((DecItem).id)/" @{ state = $ap } | Out-Null
    Invoke-RestMethod -Method Post "$($n8n.Url)/_enqueue" -ContentType 'application/json' -Body (@{ kind = 'plane-item'; ref = (DecItem).id } | ConvertTo-Json) | Out-Null
    & pwsh @wk 2>&1 | Out-String | Out-Null
  }
  $callsBefore = @(Calls).Count
  ApproveDecision
  $cm = [System.Net.WebUtility]::HtmlDecode((DecComments | ForEach-Object { $_.comment_html }) -join ' ')
  Check "decision: approved with no owner comment -> Needs you `"answer in a comment first`"" (
    (DecState) -eq 'Needs you' -and $cm -match 'vault-loop: answer in a comment first, then move this to Approved' -and
    (Alerts 'Needs you: NB-2').Count -eq 1 -and @(Calls).Count -eq $callsBefore)

  $np = Proj 'NB'
  foreach ($t in '<p>Maybe Bulletin</p>', '<p>Go with <b>Digest</b> &amp; ship</p>') {
    Invoke-RestMethod -Method Post "$($plane.Url)/_comment" -ContentType 'application/json' -Body (@{ project = $np.id; issue = (DecItem).id; comment_html = $t; created_by = 'u-owner' } | ConvertTo-Json) | Out-Null
  }
  ApproveDecision
  $cm = [System.Net.WebUtility]::HtmlDecode((DecComments | ForEach-Object { $_.comment_html }) -join ' ')
  Check "decision: approved -> Done, no container" ((DecState) -eq 'Done' -and $cm -match 'vault-loop: answer recorded' -and
    @(Calls).Count -eq $callsBefore)

  $b = Get-Build (Proj 'NB')
  $ans = @(Get-DecisionAnswers $b)
  Check "decision: answer is the owner's latest comment" ($ans.Count -eq 1 -and $ans[0].Key -eq 'NB-2' -and $ans[0].Answer -eq 'Go with Digest & ship' -and
    $ans[0].Question -match 'What is it called\?' -and $ans[0].Question -match 'Digest' -and $ans[0].Question -notmatch 'Blocks module' -and
    $ans[0].Question -notmatch 'Answer in a comment')

  # A decision moved straight to Done was not needed: it unblocks the build, its comment is not used.
  $hp = Proj 'HALF'; $hd = @($hp.issues | Where-Object name -eq 'Pick the name')[0]
  Check "decision: the item says Approved to answer, Done if not needed" ($hd.description_html -match 'move this item to Approved\. If it isn.t needed, move it to Done')
  Api5 PATCH "/projects/$($hp.id)/issues/$($hd.id)/" @{ state = @($hp.states | Where-Object name -eq 'Done')[0].id } | Out-Null
  Invoke-RestMethod -Method Post "$($plane.Url)/_comment" -ContentType 'application/json' -Body (@{ project = $hp.id; issue = $hd.id; comment_html = '<p>skip this</p>'; created_by = 'u-owner' } | ConvertTo-Json) | Out-Null
  $hb = Get-Build (Proj 'HALF')
  Check "decision: moved straight to Done -> left out of the answers" (@($hb.Decisions).Count -eq 1 -and @(Get-DecisionAnswers $hb).Count -eq 0)

  # --- Phase 5 task 7: build items in the coding run, proposed items, auto-merge -----------
  # NB now: Build plan In review with the owner's auto-merge comment, NB-2 answered,
  # NB-5/NB-4 in module 1, NB-6 and the gate NB-3 in module 2, repo o/news-bulletin.
  function NbItem([int]$seq) { @((Proj 'NB').issues | Where-Object sequence_id -eq $seq)[0] }
  function NbState([int]$seq) { $p = Proj 'NB'; $i = NbItem $seq; @($p.states | Where-Object id -eq $i.state)[0].name }
  function SetNbState([int]$seq, [string]$name) {
    $p = Proj 'NB'; Api5 PATCH "/projects/$($p.id)/issues/$((NbItem $seq).id)/" @{ state = @($p.states | Where-Object name -eq $name)[0].id } | Out-Null
  }
  function NbComments([int]$seq) { [System.Net.WebUtility]::HtmlDecode((@((NbItem $seq).comments) | ForEach-Object { $_.comment_html }) -join ' ') }
  function Enq([string]$kind, [string]$ref) {
    Invoke-RestMethod -Method Post "$($n8n.Url)/_enqueue" -ContentType 'application/json' -Body (@{ kind = $kind; ref = $ref } | ConvertTo-Json) | Out-Null
  }
  $statePath = Join-Path $cfgDir 'state.json'
  function StateJson { if (Test-Path $statePath) { Get-Content -Raw $statePath | ConvertFrom-Json -AsHashtable } else { @{} } }
  function PutState($s) { [System.IO.File]::WriteAllText($statePath, ($s | ConvertTo-Json -Depth 5), $u8) }
  function Pending { $s = StateJson; if ($s.pendingMerges) { $s.pendingMerges } else { @{} } }
  function Merges7 { @(Get-Content (Join-Path $dockerRoot 'merges.log') -ErrorAction SilentlyContinue | ForEach-Object { $_ | ConvertFrom-Json }) }
  function RunWorker([string]$merge) { $env:FAKE_MERGE = $merge; & pwsh @wk 2>&1 | Out-String }
  function Code7([int]$seq, [string]$merge, [string]$proposed) {
    $s = StateJson; $s.codingStarts = @(); PutState $s
    SetNbState $seq 'Approved'; Enq 'plane-item' (NbItem $seq).id
    $env:FAKE_AGENT_SCENARIO = 'ok'; $env:FAKE_PR_URL = "https://github.com/o/news-bulletin/pull/$seq"
    if ($proposed) { $pp = Join-Path $fixtures "proposed-$seq.json"; [System.IO.File]::WriteAllText($pp, $proposed, $u8); $env:FAKE_PROPOSED = $pp }
    else { Remove-Item Env:\FAKE_PROPOSED -ErrorAction SilentlyContinue }
    RunWorker $merge
  }
  function CodeJob([int]$seq) { $id = (NbItem $seq).id; @(Jobs | Where-Object { $_.ref -eq $id -and $_.kind -eq 'plane-item' })[-1] }
  function Prompt7([int]$seq) {
    $p = Join-Path $cfgDir "sessions\NB-$seq-job$((CodeJob $seq).id)\prompt.md"
    if (Test-Path $p) { [System.IO.File]::ReadAllText($p) } else { '' }
  }
  function InModule([string]$id) { @((Proj 'NB').modules | Where-Object { @($_.issue_ids) -contains $id }).Count -gt 0 }

  # The Release gate approved by mistake: never coded, back to Needs you, no cap used.
  $s = StateJson; $s.codingStarts = @(); PutState $s
  $callsBefore = @(Calls).Count
  SetNbState 3 'Approved'; Enq 'plane-item' (NbItem 3).id
  $out = RunWorker 'ok'
  $jg = @(Jobs | Where-Object { $_.ref -eq (NbItem 3).id -and $_.kind -eq 'plane-item' })[-1]
  Check "release gate: Approved -> back to Needs you with the gate comment, no containers, no cap" ((NbState 3) -eq 'Needs you' -and
    (NbComments 3) -match 'vault-loop: the Release gate is never coded - deploy, tick the checklist, then move it to Done' -and
    $jg.status -eq 'done' -and @(Calls).Count -eq $callsBefore -and @((StateJson).codingStarts | Where-Object { $_ }).Count -eq 0)

  # A: the prompt, 12 proposed items (10 kept), auto-merge merges in the same run.
  $long = 'L' * 250
  $prop = '[' + ((@("{`"name`": `"$long`", `"description`": `"Too long a name.`"}") + (2..12 | ForEach-Object { "{`"name`": `"Extra $_`", `"description`": `"More work $_.`"}" })) -join ',') + ']'
  $issuesBefore = @((Proj 'NB').issues).Count
  $out = Code7 5 'ok' $prop
  $pr2 = Prompt7 5
  Check "build item: prompt has module goal, summary, answered decisions" (
    $pr2 -match 'One keyword from one source\.' -and $pr2 -match 'A keyword news magazine\.' -and $pr2 -match 'What is it called\?' -and
    $pr2 -match 'Go with Digest & ship' -and $pr2 -match '/job/proposed\.json' -and $pr2 -match '/standards' -and $pr2 -match 'Work item NB-5')
  Check "build item: prompt rule 2 sends ideas to /job/proposed.json, not Follow-ups in result.md" (
    $pr2 -match '(?m)^2\. Do only this work item\. Ideas outside it go in /job/proposed\.json' -and $pr2 -notmatch 'follow-ups')
  $newItems = @((Proj 'NB').issues | Where-Object { [int]$_.sequence_id -gt $issuesBefore })
  $pst = @{}; foreach ($x in (Proj 'NB').states) { $pst[$x.id] = $x.name }
  Check "build item: proposed.json -> Proposed items without a module" (
    $newItems.Count -eq 10 -and @($newItems | Where-Object { $pst[$_.state] -ne 'Proposed' }).Count -eq 0 -and
    @($newItems | Where-Object { InModule $_.id }).Count -eq 0 -and @($newItems | Where-Object { $_.name.Length -gt 200 }).Count -eq 0 -and
    $newItems[0].name.Length -eq 200 -and $newItems[1].description_html -match 'More work 2' -and
    (NbComments 5) -match "NB-$($issuesBefore + 1)" -and (NbComments 5) -match "NB-$($issuesBefore + 10)")
  $j2 = CodeJob 5
  Check "auto-merge on: PR merged in the same run" ((NbState 5) -eq 'Done' -and (Merges7)[-1].pr -eq 'https://github.com/o/news-bulletin/pull/5' -and
    $j2.status -eq 'done' -and $j2.detail -match 'PR https://github.com/o/news-bulletin/pull/5' -and (Alerts 'Merged: NB-5').Count -eq 1 -and
    (NbComments 5) -match 'merged \(squash\)' -and -not (Pending).Contains((NbItem 5).id))

  # B: checks still running -> stays in Merge, pendingMerges keeps the first-seen time.
  $issuesBefore = @((Proj 'NB').issues).Count
  $t0 = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
  $out = Code7 4 'running' '{ not json'
  $id3 = (NbItem 4).id
  $first3 = (Pending)[$id3]
  Check "auto-merge on: running checks -> stays Merge, pendingMerges set" ((NbState 4) -eq 'Merge' -and $first3 -and [long]$first3 -ge $t0 - 5 -and
    [long]$first3 -le $t0 + 120 -and (CodeJob 4).status -eq 'done' -and (Alerts 'Needs you: NB-4').Count -eq 0 -and (Merges7)[-1].pr -match '/pull/4$')
  Check "build item: malformed proposed.json -> ignored" (@((Proj 'NB').issues).Count -eq $issuesBefore -and $out -match 'proposed\.json')
  # Plane's webhook for the worker's own move to Merge queues a plane-merge job: it waits too.
  Enq 'plane-merge' $id3
  $out = RunWorker 'running'
  Check "auto-merge: the webhook's merge job for a pending item waits too, first-seen kept" ((NbState 4) -eq 'Merge' -and
    "$((Pending)[$id3])" -eq "$first3" -and (Alerts 'Needs you: NB-4').Count -eq 0)
  Enq 'plane-merge' $id3
  $out = RunWorker 'ok'
  Check "auto-merge: checks finish -> merged, pendingMerges cleared" ((NbState 4) -eq 'Done' -and -not (Pending).Contains($id3))

  # B2: CI has not registered any check yet (empty rollup) but the repo has workflows: an
  # auto-merge waits instead of merging at once.
  $out = Code7 4 'nochecks' $null
  $lm = [System.IO.File]::ReadAllText((Join-Path $dockerRoot 'last-merge.sh'))
  Check "auto-merge: empty rollup with workflows -> waits in Merge, pending set" ((NbState 4) -eq 'Merge' -and (Pending).Contains($id3) -and
    (Merges7)[-1].auto -eq '1' -and (Alerts 'Needs you: NB-4').Count -eq 0)
  Check "merge script: an empty rollup waits (exit 8) only in auto mode and only when the repo has workflows" (
    $lm -match 'statusCheckRollup \| length' -and $lm -match [regex]::Escape('gh api "repos/$REPO/actions/workflows" --jq .total_count') -and
    $lm -match '-n "\$AUTO"' -and $lm -match 'exit 8')
  Enq 'plane-merge' $id3
  $out = RunWorker 'ok'
  Check "auto-merge: checks registered and passed -> merged" ((NbState 4) -eq 'Done' -and -not (Pending).Contains($id3))

  # C: pending since more than 2 hours -> Needs you.
  $id4 = (NbItem 6).id
  $s = StateJson; $s.pendingMerges = @{ $id4 = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - 7300 }; PutState $s
  $out = Code7 6 'running' $null
  Check "auto-merge: pending > 2h -> Needs you" ((NbState 6) -eq 'Needs you' -and (NbComments 6) -match 'checks still running after 2 hours' -and
    -not (Pending).Contains($id4) -and (Alerts 'Needs you: NB-6').Count -eq 1)

  # D: a failed check -> Needs you.
  $out = Code7 6 'checks' $null
  Check "auto-merge on: failed checks -> Needs you" ((NbState 6) -eq 'Needs you' -and (NbComments 6) -match 'check\(s\) failed' -and
    -not (Pending).Contains($id4) -and (Alerts 'Needs you: NB-6').Count -eq 2)

  # D2: the merge went through, but clearing its pendingMerges entry fails (state.json can't
  # be written): the item is still Done, never Needs you.
  SetNbState 6 'Merge'
  $s = StateJson; $s.pendingMerges = @{ $id4 = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() }; PutState $s
  $mergesD2 = @(Merges7).Count
  Set-ItemProperty -LiteralPath $statePath -Name IsReadOnly -Value $true
  try { Enq 'plane-merge' $id4; $out = RunWorker 'ok' } finally { Set-ItemProperty -LiteralPath $statePath -Name IsReadOnly -Value $false }
  Check "auto-merge: merged but the pending entry can't be cleared -> still Done, logged, no Needs you" ((NbState 6) -eq 'Done' -and
    @(Merges7).Count -eq $mergesD2 + 1 -and $out -match 'could not clear the pending merge' -and (Alerts 'Needs you: NB-6').Count -eq 2)
  $s = StateJson; $s.pendingMerges = @{}; PutState $s

  # E: an item with no Module in a build project is an ordinary item.
  $seqE = $issuesBefore   # the last proposed item
  $mergesBefore = @(Merges7).Count; $issuesBefore = @((Proj 'NB').issues).Count
  $out = Code7 $seqE 'ok' '[{"name": "Should not appear", "description": "x"}]'
  Check "item without a Module in a build project: no build section, no auto-merge, no proposed items" ((NbState $seqE) -eq 'In review' -and
    @(Merges7).Count -eq $mergesBefore -and (Prompt7 $seqE) -notmatch 'proposed\.json' -and (Prompt7 $seqE) -match "Work item NB-$seqE" -and (Prompt7 $seqE) -match 'under "Follow-ups"' -and
    @((Proj 'NB').issues).Count -eq $issuesBefore)

  # F (Review Focus 3): the owner deletes the auto-merge comment -> the next PR waits In review.
  $np = Proj 'NB'
  Invoke-RestMethod -Method Post "$($plane.Url)/_uncomment" -ContentType 'application/json' -Body (@{ project = $np.id; issue = (NbItem 1).id; created_by = 'u-owner' } | ConvertTo-Json) | Out-Null
  $out = Code7 6 'ok' $null
  Check "auto-merge comment deleted -> next PR waits In review" ((NbState 6) -eq 'In review' -and @(Merges7).Count -eq $mergesBefore -and
    (CodeJob 6).detail -match 'PR https://github.com/o/news-bulletin/pull/6')

  # F2: auto-merge turned off (comment deleted) while a merge is pending: back to In review,
  # not merged. A pending entry for an item that was deleted from Plane is cleared too.
  SetNbState 6 'Merge'
  $s = StateJson; $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds(); $s.pendingMerges = @{ $id4 = $now; 'gone-item' = $now }; PutState $s
  $mergesF2 = @(Merges7).Count
  $out = RunWorker 'ok'
  Check "auto-merge off while pending -> In review with a comment, not merged, entry cleared" ((NbState 6) -eq 'In review' -and
    @(Merges7).Count -eq $mergesF2 -and (NbComments 6) -match 'vault-loop: auto-merge is off for this build - review it and move it to Merge' -and
    -not (Pending).Contains($id4))
  Check "pending merge of a deleted item -> entry cleared" (-not (Pending).Contains('gone-item'))

  # G: the owner's own move to Merge keeps today's behaviour.
  SetNbState 6 'Merge'; Enq 'plane-merge' $id4
  $out = RunWorker 'running'
  Check "owner's own Merge with running checks -> Needs you (unchanged)" ((NbState 6) -eq 'Needs you' -and (NbComments 6) -match 'still running: move it to Merge again' -and
    -not (Pending).Contains($id4) -and (Alerts 'Needs you: NB-6').Count -eq 3)
  SetNbState 6 'Merge'; Enq 'plane-merge' $id4
  $out = RunWorker 'nochecks'
  Check "owner's own Merge with an empty rollup -> merged as before (no AUTO)" ((NbState 6) -eq 'Done' -and (Merges7)[-1].auto -eq '' -and
    (Merges7)[-1].scenario -eq 'nochecks')

  # H: reading the build fails (Plane 500 once). A build item takes the Needs-you path, no
  # container; an item of a project without a Build plan runs as an ordinary item.
  function FailGet([string]$match, [int]$times = 1) {
    Invoke-RestMethod -Method Post "$($plane.Url)/_fail_get" -ContentType 'application/json' -Body (@{ match = $match; times = $times } | ConvertTo-Json) | Out-Null
  }
  $s = StateJson; $s.lastPlanDay = (Get-Date).ToString('yyyy-MM-dd'); PutState $s   # no planner run reads Plane first
  $fetches = @(Calls | Where-Object step -eq 'fetch').Count
  FailGet "/projects/$((Proj 'NB').id)/modules/"
  $out = Code7 5 'ok' $null
  Check "Get-Build fails for a build item -> Needs you (coding run failed), alert, no container" ((NbState 5) -eq 'Needs you' -and
    (NbComments 5) -match 'vault-loop: the coding run failed: .*HTTP 500' -and (CodeJob 5).status -eq 'failed' -and
    @(Calls | Where-Object step -eq 'fetch').Count -eq $fetches -and (Alerts 'Coding failed: NB-5').Count -eq 1)
  $alp = Proj 'ALP'
  $ai = Api5 POST "/projects/$($alp.id)/issues/" @{ name = 'Alpha tweak'; state = @($alp.states | Where-Object name -eq 'Approved')[0].id }
  Enq 'plane-item' $ai.id
  FailGet "/projects/$($alp.id)/labels/"
  $env:FAKE_PR_URL = 'https://github.com/o/alpha/pull/9'
  $out = RunWorker 'ok'
  $ast2 = @($alp.states | Where-Object id -eq @((Proj 'ALP').issues | Where-Object id -eq $ai.id)[0].state)[0].name
  Check "Get-Build fails for a project without a Build plan -> ordinary item, logged" ($ast2 -eq 'In review' -and
    $out -match 'could not read the build of ALP' -and @(Jobs | Where-Object ref -eq $ai.id)[0].status -eq 'done')

  # --- Phase 5 task 8: the chain and build completion --------------------------------------
  # The worker's own helpers (inside its try block) are pulled out of worker.ps1 by AST so
  # Complete-Builds runs here against the real note and Plane code.
  $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'pc\worker.ps1'), [ref]$null, [ref]$null)
  $want = 'Log', 'Write-Utf8', 'Read-Note', 'Update-Note', 'Update-TicketNote', 'Set-ItemState', 'Add-ItemComment', 'ConvertTo-Html'
  foreach ($fd in $ast.FindAll({ param($a) $a -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $want -contains $a.Name }, $true)) {
    . ([scriptblock]::Create($fd.Extent.Text))
  }
  $logDir = Join-Path $cfgDir 'logs'; New-Item -ItemType Directory -Force -Path $logDir | Out-Null
  $cfg = [pscustomobject]@{ vault = $vault; planeWebUrl = 'https://plane.example.test'; workspace = 'ws' }
  $registryPath = Join-Path $vault 'Systems.md'   # Get-Builds reads the registry's projects
  # NB: module 1 = NB-5, NB-4; module 2 = NB-6 and the gate NB-3; NB-2 is the decision (blocks module 2).
  function SetAll([string]$s2, [string]$s3, [string]$s4, [string]$dec, [string]$gate, [string]$plan = 'In review') {
    SetNbState 5 $s2; SetNbState 4 $s3; SetNbState 6 $s4; SetNbState 2 $dec; SetNbState 3 $gate; SetNbState 1 $plan
  }
  function Next($stop = @()) { $x = Get-BuildNext (Get-Build (Proj 'NB')) ([string[]]@($stop)); if ($x) { "NB-$($x.sequence_id)" } else { $null } }

  SetAll 'Proposed' 'Proposed' 'Proposed' 'Done' 'Needs you'
  Check "chain: item 2 not eligible until item 1 Done" ((Next) -eq 'NB-5')
  SetNbState 5 'Approved'
  Check "chain: an Approved first item is returned (already started)" ((Next) -eq 'NB-5')
  foreach ($busy in 'Agent working', 'In review', 'Merge') {
    SetNbState 5 $busy
    Check "chain: first item in $busy -> one at a time, nothing returned" ($null -eq (Next))
  }
  SetAll 'Done' 'Proposed' 'Proposed' 'Done' 'Needs you'
  Check "chain: item 1 Done -> item 2 next, never item 3 ahead of it" ((Next) -eq 'NB-4')
  SetAll 'Done' 'Done' 'Proposed' 'Done' 'Needs you'
  Check "chain: module 2 follows module 1" ((Next) -eq 'NB-6')

  SetAll 'Done' 'Proposed' 'Proposed' 'Needs you' 'Needs you'
  Check "chain: blocking decision holds its module only (module 1 still runs)" ((Next) -eq 'NB-4')
  SetAll 'Done' 'Done' 'Proposed' 'Needs you' 'Needs you'
  Check "chain: blocking decision not Done -> its module waits" ($null -eq (Next))
  SetNbState 2 'Approved'
  Check "chain: decision Approved but not Done still blocks" ($null -eq (Next))
  SetNbState 2 'Done'
  Check "chain: decision Done -> module 2 starts" ((Next) -eq 'NB-6')

  # Module status and dates follow the items (the Release gate only counts for completed).
  if (-not $ConfigDir) { $ConfigDir = $cfgDir }
  $np = Proj 'NB'
  function NbId([int]$seq) { "$(@((Proj 'NB').issues | Where-Object sequence_id -eq $seq)[0].id)" }
  Api5 PATCH "/projects/$($np.id)/issues/$(NbId 5)/" @{ start_date = '2026-12-02'; target_date = '2026-12-02' } | Out-Null
  Api5 PATCH "/projects/$($np.id)/issues/$(NbId 4)/" @{ start_date = '2026-12-04'; target_date = '2026-12-04' } | Out-Null
  function ModOf([int]$k) { @((Proj 'NB').modules)[$k] }
  SetAll 'Proposed' 'Proposed' 'Proposed' 'Done' 'Needs you'
  Api5 POST "/projects/$($np.id)/modules/$((ModOf 0).id)/module-issues/" @{ issues = @(NbId 1) } | Out-Null   # a Build plan linked by hand
  Update-BuildModules (Proj 'NB')
  Check "modules: nothing started -> planned, dates from the items, the gate in Needs you does not start module 2" (
    (ModOf 0).status -eq 'planned' -and (ModOf 0).start_date -eq '2026-12-02' -and (ModOf 0).target_date -eq '2026-12-04' -and (ModOf 1).status -eq 'planned')
  SetAll 'Done' 'Agent working' 'Proposed' 'Done' 'Needs you'
  Update-BuildModules (Proj 'NB')
  Check "modules: an item started -> in-progress" ((ModOf 0).status -eq 'in-progress' -and (ModOf 1).status -eq 'planned')
  SetAll 'Done' 'Done' 'Done' 'Done' 'Needs you'
  Update-BuildModules (Proj 'NB')
  Check "modules: all items Done -> completed; the last module waits for its gate" ((ModOf 0).status -eq 'completed' -and (ModOf 1).status -eq 'in-progress')
  SetAll 'Done' 'Done' 'Done' 'Done' 'Done'
  Update-BuildModules (Proj 'NB')
  Check "modules: the gate Done too -> the last module completed" ((ModOf 1).status -eq 'completed')
  Invoke-RestMethod -Method Post "$($plane.Url)/_unlink_module" -ContentType 'application/json' -Body (@{ project = $np.id; issue = (NbId 1) } | ConvertTo-Json) | Out-Null

  SetAll 'Done' 'Proposed' 'Needs you' 'Done' 'Needs you'
  Check "chain: any build item in Needs you stops the chain (a later one)" ($null -eq (Next))
  SetAll 'Done' 'Needs you' 'Proposed' 'Done' 'Needs you'
  Check "chain: any build item in Needs you stops the chain (the next one)" ($null -eq (Next))

  SetAll 'Done' 'Done' 'Done' 'Done' 'Proposed'
  Check "chain: Gate is never started" ($null -eq (Next))
  SetAll 'Done' 'Done' 'Done' 'Done' 'Approved'
  Check "chain: Gate Approved is never returned either" ($null -eq (Next))

  SetAll 'Done' 'Proposed' 'Proposed' 'Done' 'Needs you'
  Check "chain: stopped id never returned" ($null -eq (Next @((NbItem 4).id)) -and (Next @('nope')) -eq 'NB-4')

  SetAll 'Done' 'Done' 'Done' 'Done' 'Needs you'
  $loose = @((Proj 'NB').issues | Where-Object { -not (InModule $_.id) -and $_.sequence_id -gt 6 })
  SetNbState ([int]$loose[0].sequence_id) 'Needs you'
  Check "chain: no-module items ignored (Proposed or Needs you, none returned, none stop)" ($loose.Count -gt 2 -and $null -eq (Next))
  SetAll 'Done' 'Proposed' 'Proposed' 'Done' 'Needs you'
  Check "chain: no-module Needs you item does not stop the chain" ((Next) -eq 'NB-4')

  foreach ($ps in 'Proposed', 'Needs you', 'Done') {
    SetAll 'Done' 'Proposed' 'Proposed' 'Done' 'Needs you' $ps
    Check "chain: Build plan in $ps -> nothing returned" ($null -eq (Next))
  }
  SetAll 'Done' 'Proposed' 'Proposed' 'Done' 'Needs you' 'Approved'
  Check "chain: Build plan Approved -> chain runs" ((Next) -eq 'NB-4')
  SetAll 'Done' 'Cancelled' 'Proposed' 'Done' 'Needs you' 'Approved'
  Check "chain: a Cancelled item is skipped, the next one runs" ((Next) -eq 'NB-6')

  Check "builds: Get-Builds finds NB, skips projects without a Build plan" (
    @(Get-Builds | ForEach-Object { $_.Proj.identifier }) -contains 'NB' -and @(Get-Builds | ForEach-Object { $_.Proj.identifier }) -notcontains 'ALP')

  # complete
  SetAll 'Done' 'Done' 'Done' 'Done' 'Needs you'
  $alertsBefore = (Alerts 'Build finished: News Bulletin').Count
  $al = @(Complete-Builds)
  Check "complete: Gate still Needs you -> not finished" ($al.Count -eq 0 -and (NbState 1) -eq 'In review' -and
    (Note 'Wishlist/News.md') -notmatch 'build finished')
  # The Gate is found by its release-gate label, not its name: renamed it is still the Gate;
  # without the label Get-Build finds none, and all Module items Done is not enough.
  SetAll 'Done' 'Done' 'Done' 'Done' 'Done'
  $gp = Proj 'NB'; $gi = NbItem 3
  Api5 PATCH "/projects/$($gp.id)/issues/$($gi.id)/" @{ name = 'Deploy done' } | Out-Null
  Check "gate: renamed, still found by its release-gate label" ((Get-Build (Proj 'NB')).Gate.id -eq $gi.id)
  Api5 PATCH "/projects/$($gp.id)/issues/$($gi.id)/" @{ name = 'Deploy + Release gate'; labels = @() } | Out-Null
  Check "complete: Gate missing (label removed) -> not finished" ($null -eq (Get-Build (Proj 'NB')).Gate -and @(Complete-Builds).Count -eq 0 -and (NbState 1) -eq 'In review')
  Api5 PATCH "/projects/$($gp.id)/issues/$($gi.id)/" @{ labels = @(@($gp.labels | Where-Object name -eq 'release-gate')[0].id) } | Out-Null
  SetAll 'Done' 'Done' 'Done' 'Done' 'Cancelled'
  Check "complete: a Cancelled Gate does not finish the build" (@(Complete-Builds).Count -eq 0 -and (NbState 1) -eq 'In review')
  SetAll 'Done' 'Cancelled' 'Done' 'Done' 'Done'
  $al = @(Complete-Builds)
  $nn = Note 'Wishlist/News.md'
  Check "complete: all Done (a Cancelled item counts as done) incl. Gate -> Build plan Done, alert, note done" (
    $al.Count -eq 1 -and $al[0].title -eq 'Build finished: News Bulletin' -and $al[0].click -eq 'https://plane.example.test/ws/browse/NB-1/' -and
    $al[0].msg -match 'NB' -and (NbState 1) -eq 'Done' -and (NbComments 1) -match 'build finished' -and
    $nn -match '(?m)^status: done$' -and $nn -match 'build finished: NB')
  Check "complete: runs once - a finished build gives no second alert" (@(Complete-Builds).Count -eq 0)
  SetAll 'Done' 'Done' 'Done' 'Done' 'Done' 'Proposed'
  Check "complete: a Build plan never approved is not completed" (@(Complete-Builds).Count -eq 0 -and (NbState 1) -eq 'Proposed')
} finally {
  foreach ($f in $plane, $n8n) { Stop-Process -Id $f.Proc.Id -Force -ErrorAction SilentlyContinue }
  Remove-Item Env:\FAKE_DOCKER_ROOT, Env:\FAKE_PLAN, Env:\FAKE_MERGE, Env:\FAKE_PROPOSED, Env:\FAKE_PR_URL, Env:\FAKE_AGENT_SCENARIO, Env:\FAKE_REPO -ErrorAction SilentlyContinue
  Remove-Item -Recurse -Force $dir -ErrorAction SilentlyContinue
}
Write-Host "builds: $pass passed, $fail failed"
exit $fail
