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
       ntfyUrl = "$($n8n.Url)/ntfy/topic"; standards = $stdDir } |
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
    @('change', 'project', 'incident', 'small', 'build-plan', 'decision', 'planner' | Where-Object { -not $lb[$_] }).Count -eq 0)
  Check "plan: modules in roadmap order" ((@($nb.modules | ForEach-Object name) -join '|') -eq 'Phase 1 - one keyword|Phase 2 - many keywords')
  $bySeq = @{}; foreach ($i in $nb.issues) { $bySeq[[int]$i.sequence_id] = $i }
  $m1 = @($nb.modules)[0]; $m2 = @($nb.modules)[1]
  $items = @($bySeq[2], $bySeq[3], $bySeq[4])
  Check "plan: items in Proposed, in order, each in its module with Requirements line" (
    (@($items | ForEach-Object name) -join '|') -eq 'Fetch one source|Show the page|Add keywords' -and
    @($items | Where-Object { $st[$_.state] -ne 'Proposed' }).Count -eq 0 -and
    (@($m1.issue_ids) -join ',') -eq "$($bySeq[2].id),$($bySeq[3].id)" -and @($m2.issue_ids)[0] -eq $bySeq[4].id -and
    $bySeq[3].description_html -match 'Requirements: OBS-01, REL-01' -and $bySeq[2].description_html -match 'the feed is parsed' -and
    $bySeq[2].description_html -match 'Module goal: One keyword from one source\.' -and $bySeq[4].description_html -match 'Requirements: REL-01')
  $bp = $bySeq[1]
  Check "plan: Build plan item labelled build-plan" ($bp.name -match 'Build plan' -and @($bp.labels) -contains $lb['build-plan'] -and $bp.priority -eq 'medium' -and
    $bp.description_html -match 'Repo: o/news-bulletin \(public\)' -and $bp.description_html -match 'A keyword news magazine' -and
    $bp.description_html -match 'BAK-01' -and $bp.description_html -match 'Approved' -and $bp.description_html -match 'auto-merge' -and
    $bp.description_html -match 'NB-2' -and $bp.description_html -match 'NB-4')
  $dec = $bySeq[5]
  Check "plan: decisions in Needs you labelled decision" ($dec.name -eq 'Pick the name' -and $st[$dec.state] -eq 'Needs you' -and @($dec.labels) -contains $lb['decision'] -and
    $dec.description_html -match 'What is it called\?' -and $dec.description_html -match 'Digest' -and $dec.description_html -match 'Blocks module: 2')
  $gate = $bySeq[6]
  Check "plan: Deploy + Release gate last, in Needs you, with the gate checklist" ($gate.name -eq 'Deploy + Release gate' -and $st[$gate.state] -eq 'Needs you' -and
    @($m2.issue_ids)[-1] -eq $gate.id -and $gate.description_html -match 'backups tested' -and $gate.description_html -match 'restore tested' -and @($nb.issues).Count -eq 6)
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

  . (Join-Path $root 'pc\loop-common.ps1')
  $dupErr = try { Add-RegistryRow (Join-Path $vault 'Systems.md') @{ System = 'news'; Name = 'Again'; 'Plane project' = '`NB2`'; Repo = '-'; Vault = '-' }; '' } catch { "$($_.Exception.Message)" }
  Check "registry: a duplicate System is refused, the file unchanged" ($dupErr -match 'news' -and [System.IO.File]::ReadAllText((Join-Path $vault 'Systems.md')) -eq $reg)

  # --- bad roadmaps: nothing created, note open with the reason, Needs you ---------------
  $projCount = @((Dump).projects).Count
  $r61 = Roadmap; $r61.identifier = 'BIG'
  $r61.modules[0].items = @(1..60 | ForEach-Object { [ordered]@{ name = "Item $_"; description = 'x'; acceptance = @(); requirements = @() } })
  $taken = Roadmap; $taken.identifier = 'ALP'
  $nogoal = Roadmap; $nogoal.identifier = 'NG'; $nogoal.modules[1].Remove('goal')
  foreach ($case in @(@('big', $r61, '61 items|at most 60'), @('taken', $taken, 'ALP.*taken|taken.*ALP'), @('nogoal', $nogoal, 'goal'))) {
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

  # --- Plane fails part-way: the note goes to open, no retry wastes a plan run -----------
  Invoke-RestMethod -Method Post "$($plane.Url)/_fail_module_issues" -ContentType 'application/json' -Body '{"on": true}' | Out-Null
  $rHalf = Roadmap; $rHalf.identifier = 'HALF'
  Write-Note 'Wishlist/Half.md' ($idea -replace 'systems: \[news\]', 'systems: [half]')
  Triage 'Wishlist/Half.md'
  Remove-Item (Join-Path $cfgDir 'state.json') -ErrorAction SilentlyContinue
  $out = Run (Fixture 'half' $rHalf)
  Invoke-RestMethod -Method Post "$($plane.Url)/_fail_module_issues" -ContentType 'application/json' -Body '{"on": false}' | Out-Null
  $n = Note 'Wishlist/Half.md'
  $jH = @(Jobs | Where-Object ref -eq 'Wishlist/Half.md')[0]
  Check "plan: Plane fails part-way -> job failed, note open with the clean-up line" ($jH.status -eq 'failed' -and (Proj 'HALF') -and
    $n -match '(?m)^status: open$' -and $n -match 'needs you: creating HALF in Plane failed part-way; clean up project HALF by hand, then set ready\. Error: .*HTTP 500')
  Check "plan: Plane fails part-way -> alert Plan failed" ((Alerts 'Plan failed: Half').Count -eq 1)
  $planCalls = @(Calls | Where-Object step -eq 'plan').Count
  Remove-Item (Join-Path $cfgDir 'state.json') -ErrorAction SilentlyContinue
  Invoke-RestMethod -Method Post "$($n8n.Url)/_enqueue" -ContentType 'application/json' -Body '{"kind":"scan","ref":"ready"}' | Out-Null
  $out = Run (Fixture 'half' $rHalf)
  Check "plan: Plane fails part-way -> the next scan runs no second plan" (@(Calls | Where-Object step -eq 'plan').Count -eq $planCalls -and
    (Note 'Wishlist/Half.md') -match '(?m)^status: open$')

  # --- Phase 5 task 5: approving the Build plan creates the repo, once ---------------------
  . (Join-Path $root 'pc\builds.ps1')
  Set-PlaneClient $plane.Url 'ws' $planeToken
  $hdr = @{ 'X-Api-Key' = $planeToken }
  function Api5([string]$method, [string]$path, $body = $null) {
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
  Invoke-RestMethod -Method Post "$($plane.Url)/_comment" -ContentType 'application/json' -Body (@{ project = $np.id; issue = $bpi.id; comment_html = '<p>Please use Auto-Merge.</p>'; created_by = 'u-owner' } | ConvertTo-Json) | Out-Null
  Check "build: auto-merge on with the owner's comment" ((Get-AutoMerge $np $bpi) -eq $true)

  $b = Get-Build $np
  Check "build: Get-Build shape - modules in order, items by sequence, decisions, gate, repo" (
    $b.Plan.id -eq $bpi.id -and (@($b.Modules | ForEach-Object Name) -join '|') -eq 'Phase 1 - one keyword|Phase 2 - many keywords' -and
    $b.Modules[0].Goal -eq 'One keyword from one source.' -and (@($b.Modules[0].Items | ForEach-Object name) -join '|') -eq 'Fetch one source|Show the page' -and
    (@($b.Modules[1].Items | ForEach-Object name) -join '|') -eq 'Add keywords|Deploy + Release gate' -and
    @($b.Decisions).Count -eq 1 -and $b.Decisions[0].name -eq 'Pick the name' -and $b.Gate.name -eq 'Deploy + Release gate' -and
    $b.AutoMerge -eq $true -and $b.Repo -eq 'o/news-bulletin' -and $b.Proj.id -eq $np.id -and
    $null -eq (Get-Build (Proj 'ALP')) -and (@(Get-ItemLabels $np $bpi) -join ',') -eq 'build-plan')

  # --- Phase 5 task 6: decision items are answered by comment ------------------------------
  function DecItem { $p = Proj 'NB'; @($p.issues | Where-Object sequence_id -eq 5)[0] }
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
    (Alerts 'Needs you: NB-5').Count -eq 1 -and @(Calls).Count -eq $callsBefore)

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
  Check "decision: answer is the owner's latest comment" ($ans.Count -eq 1 -and $ans[0].Key -eq 'NB-5' -and $ans[0].Answer -eq 'Go with Digest & ship' -and
    $ans[0].Question -match 'What is it called\?' -and $ans[0].Question -match 'Digest' -and $ans[0].Question -notmatch 'Blocks module')
} finally {
  foreach ($f in $plane, $n8n) { Stop-Process -Id $f.Proc.Id -Force -ErrorAction SilentlyContinue }
  Remove-Item Env:\FAKE_DOCKER_ROOT, Env:\FAKE_PLAN -ErrorAction SilentlyContinue
  Remove-Item -Recurse -Force $dir -ErrorAction SilentlyContinue
}
Write-Host "builds: $pass passed, $fail failed"
exit $fail
