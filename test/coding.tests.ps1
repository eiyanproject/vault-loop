# Tests for pc\worker.ps1's coding jobs (Phase 4), against test\fake-n8n.py,
# test\fake-plane.py and test\fake-docker.ps1. No real container, Claude, GitHub,
# Plane or scheduled task is touched. Needs python on PATH.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$pass = 0; $fail = 0
function Check([string]$name, [bool]$cond) {
  if ($cond) { Write-Host "PASS  $name"; $script:pass++ } else { Write-Host "FAIL  $name" -ForegroundColor Red; $script:fail++ }
}
$py = Get-Command python -ErrorAction SilentlyContinue
if (-not $py) { Write-Host 'SKIP  coding: python not found'; exit 0 }

$dir = Join-Path ([System.IO.Path]::GetTempPath()) ("vault-loop-coding-" + [guid]::NewGuid())
$vault = Join-Path $dir 'inbox'; $cfgDir = Join-Path $dir 'cfg'; $dockerRoot = Join-Path $dir 'docker'
New-Item -ItemType Directory -Path $vault, $cfgDir, $dockerRoot, (Join-Path $dir 'AlphaVault') | Out-Null
$planeToken = 'tp-' + [guid]::NewGuid().ToString('N'); $workerToken = 'tw-' + [guid]::NewGuid().ToString('N')
$claudeToken = 'tc-' + [guid]::NewGuid().ToString('N'); $ghToken = 'tg-' + [guid]::NewGuid().ToString('N')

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
  [System.IO.File]::WriteAllText($full, ($text -replace "`r`n", "`n"), [System.Text.UTF8Encoding]::new($false))
}
function Note([string]$rel) { [System.IO.File]::ReadAllText((Join-Path $vault $rel)) }

$plane = Start-Fake 'fake-plane.py' @($planeToken, '0', '1', 'u-bot') 'plane'
$n8n = Start-Fake 'fake-n8n.py' @($workerToken) 'n8n'
$h = @{ 'X-Api-Key' = $planeToken }
function Api([string]$method, [string]$path, $body = $null) {
  $p = @{ Method = $method; Uri = "$($plane.Url)/api/v1/workspaces/ws$path"; Headers = $h }
  if ($body) { $p.Body = ($body | ConvertTo-Json -Depth 5); $p.ContentType = 'application/json' }
  Invoke-RestMethod @p
}
function Dump { Invoke-RestMethod "$($plane.Url)/_dump" }
function Proj([string]$ident) { @((Dump).projects | Where-Object identifier -eq $ident)[0] }
function StateId([string]$ident, [string]$name) { @((Proj $ident).states | Where-Object name -eq $name)[0].id }
function Item([string]$ident, [int]$seq) { @((Proj $ident).issues | Where-Object sequence_id -eq $seq)[0] }
function StateOf([string]$ident, [int]$seq) { $p = Proj $ident; $i = Item $ident $seq; @($p.states | Where-Object id -eq $i.state)[0].name }
function Enqueue([string]$ref) {
  Invoke-RestMethod -Method Post "$($n8n.Url)/_enqueue" -ContentType 'application/json' -Body (@{ kind = 'plane-item'; ref = $ref } | ConvertTo-Json) | Out-Null
}
function Jobs { $j = Invoke-RestMethod "$($n8n.Url)/_jobs"; @($j) }
# Assign first: Invoke-RestMethod pipes a JSON array as one object.
function Captures { $c = Invoke-RestMethod "$($n8n.Url)/_captures"; $c }
function Calls { @(Get-Content (Join-Path $dockerRoot 'calls.log') -ErrorAction SilentlyContinue | ForEach-Object { $_ | ConvertFrom-Json }) }
function New-ApprovedItem([string]$ident, [string]$name, [string]$noteRef, [string]$line) {
  $p = Proj $ident
  $b = @{ name = $name; description_html = '<p>Do the <b>thing</b>.</p>'; state = (StateId $ident 'Approved') }
  if ($noteRef) { $b.external_source = 'vault-loop'; $b.external_id = "$noteRef#alpha$(if ($line) { "#$line" })" }
  Api POST "/projects/$($p.id)/issues/" $b
}

try {
  Write-Note 'Systems.md' @'
## For the loop

| System | Name | Repo | Plane project | Vault |
|---|---|---|---|---|
| alpha | Alpha | `o/alpha` | `ALP` | `AlphaVault` |
| beta | Beta | `o/b1`, `o/b2` | `BET` | - |
'@
  $env:PLANE_API_TOKEN = $planeToken
  & pwsh -NoProfile -File (Join-Path $root 'pc\setup-plane.ps1') -Registry (Join-Path $vault 'Systems.md') -BaseUrl $plane.Url -Workspace ws -Member loop-bot -Apply *> $null
  Remove-Item Env:\PLANE_API_TOKEN

  $ntfyToken = 'tn-' + [guid]::NewGuid().ToString('N')
  foreach ($t in @(@('worker-token', $workerToken), @('plane-token', $planeToken), @('claude-token', $claudeToken), @('github-token', $ghToken), @('ntfy-token', $ntfyToken))) {
    Set-Content -Path (Join-Path $cfgDir $t[0]) -Value $t[1] -NoNewline
  }
  function Set-Config([int]$cap) {
    @{ n8nUrl = $n8n.Url; planeUrl = $plane.Url; planeWebUrl = 'https://plane.example.test'; workspace = 'ws'; vault = $vault
       registry = 'Systems.md'; docker = (Join-Path $root 'test\fake-docker.ps1'); maxCodingPerDay = $cap; vaultsRoot = $dir
       metricsUrls = @("$($n8n.Url)/vmA", "$($n8n.Url)/vmB"); ntfyUrl = "$($n8n.Url)/ntfy/topic"; stopPollSeconds = 1
       checkoutsRoot = (Join-Path $dir 'checkouts'); owner = 'owner' } |
      ForEach-Object { if ($script:stdDir) { $_.standards = $script:stdDir }; $_ } |
      ConvertTo-Json | Set-Content -Path (Join-Path $cfgDir 'config.json') -Encoding utf8
  }
  Set-Config 10
  $env:FAKE_DOCKER_ROOT = $dockerRoot
  $wk = @('-NoProfile', '-File', (Join-Path $root 'pc\worker.ps1'), '-ConfigDir', $cfgDir)
  function Run([string]$scenario) { $env:FAKE_AGENT_SCENARIO = $scenario; & pwsh @wk 2>&1 | Out-String }

  # --- the happy path -----------------------------------------------------------------
  Write-Note 'Improvements/Do it.md' "---`ntype: improvement`nstatus: queued`nsystems: [alpha]`nplane: [ALP-1]`n---`n# Do the thing`n"
  $i1 = New-ApprovedItem 'ALP' 'Do the thing' 'Improvements/Do it.md'
  Enqueue $i1.id
  $out = Run 'ok'
  $job = @(Jobs | Where-Object ref -eq $i1.id)[0]
  Check "ok: job done with the PR in its detail" ($job.status -eq 'done' -and $job.detail -match 'pull/7' -and $job.detail -match 'sess-ok')
  Check "ok: item moved to In review" ((StateOf 'ALP' 1) -eq 'In review')
  $it = Item 'ALP' 1
  Check "ok: PR linked on the item" (@($it.links | Where-Object url -eq 'https://github.com/o/alpha/pull/7').Count -eq 1)
  Check "ok: a comment names the PR and session" (@($it.comments | Where-Object comment_html -match 'pull/7' | Where-Object comment_html -match 'sess-ok').Count -eq 1)
  $n = Note 'Improvements/Do it.md'
  Check "ok: note in-review with pr: and a Loop line" ($n -match '(?m)^status: in-review$' -and $n -match 'pr: \[https://github.com/o/alpha/pull/7\]' -and $n -match 'move ALP-1 to Merge')
  $c = Calls | Where-Object { $_.step }
  $fetch = @($c | Where-Object step -eq 'fetch')[0]; $code = @($c | Where-Object step -eq 'code')[0]; $pub = @($c | Where-Object step -eq 'publish')[0]
  Check "keys: fetch gets GitHub only" (($fetch.env -contains 'GH_TOKEN') -and -not ($fetch.env -contains 'CLAUDE_CODE_OAUTH_TOKEN'))
  Check "keys: code gets Claude only" (($code.env -contains 'CLAUDE_CODE_OAUTH_TOKEN') -and -not ($code.env -contains 'GH_TOKEN'))
  Check "keys: publish gets GitHub only" (($pub.env -contains 'GH_TOKEN') -and -not ($pub.env -contains 'CLAUDE_CODE_OAUTH_TOKEN'))
  Check "keys: no secret on any command line" (@($c | Where-Object secretOnCmd).Count -eq 0)
  Check "code step sees the system's vault" ($code.mounts -contains '/vault')
  Check "the job volume is removed afterwards" (@(Calls | Where-Object removed).Count -ge 1 -and -not (Test-Path (Join-Path $dockerRoot 'vols\vault-loop-job-1')))
  Check "the job folder is cleaned up" (-not (Test-Path (Join-Path $cfgDir 'jobs\1')))
  $sd = Get-ChildItem (Join-Path $cfgDir 'sessions') -Directory | Select-Object -First 1
  Check "session kept: transcript, summary, prompt" ($sd -and (Test-Path (Join-Path $sd.FullName 'sess-ok.jsonl')) -and (Test-Path (Join-Path $sd.FullName 'result.md')) -and (Test-Path (Join-Path $sd.FullName 'prompt.md')))
  $prompt = Get-Content -Raw (Join-Path $sd.FullName 'prompt.md')
  Check "prompt: the item, the rules, no secret" ($prompt -match 'ALP-1 - Do the thing' -and $prompt -match 'Do the thing\.' -and $prompt -match 'NEEDS YOU' -and -not ($prompt -match [regex]::Escape($claudeToken)))
  $prBody = Get-Content -Raw (Join-Path $dockerRoot 'last-pr.md')
  Check "PR body: summary, Plane link, session" ($prBody -match 'Changed the thing' -and $prBody -match 'plane.example.test/ws/browse/ALP-1/' -and $prBody -match 'sess-ok')
  # --- usage into both stores, and the phone alert ---------------------------------
  $cap = @(Captures)
  $vm = @($cap | Where-Object { $_.path -like '/vm*' })
  Check "metrics: one post to each store" ((@($vm | Where-Object path -eq '/vmA/api/v1/import/prometheus').Count -eq 1) -and (@($vm | Where-Object path -eq '/vmB/api/v1/import/prometheus').Count -eq 1))
  Check "metrics: both stores get the same samples and timestamp" ($vm.Count -eq 2 -and $vm[0].body -eq $vm[1].body -and $vm[0].query -eq $vm[1].query -and $vm[0].query -match 'timestamp=\d{13}')
  Check "metrics: labelled job=vault-loop-worker" ($vm[0].query -match 'extra_label=job%3Dvault-loop-worker')
  Check "metrics: the run and its outcome" ($vm[0].body -match '(?m)^vault_loop_coding_runs\{outcome="pr"\} 1$' -and $vm[0].body -match 'vault_loop_coding_turns\{outcome="pr"\} 12')
  Check "metrics: tokens per model and type" ($vm[0].body -match 'vault_loop_coding_tokens\{type="output",model="claude-opus-5-5"\} 3400' -and $vm[0].body -match 'vault_loop_coding_tokens\{type="cache_read",model="claude-opus-5-5"\} 56000' -and $vm[0].body -match 'model="claude-haiku-5-5"')
  $nt = @($cap | Where-Object { $_.path -eq '/ntfy/topic' })
  $pr = @($nt | Where-Object { [uri]::UnescapeDataString($_.query) -match 'title=PR ready: ALP-1' })[0]
  Check "alert: PR ready, linked to the PR" ($pr -and [uri]::UnescapeDataString($pr.query) -match 'click=https://github.com/o/alpha/pull/7' -and $pr.query -match 'priority=default' -and $pr.body -match 'Do the thing')
  Check "alert: sent with the ntfy token" ($pr.auth -eq "Bearer $ntfyToken")
  Check "alert: token-renewal reminder (expires in 10 days)" (@($nt | Where-Object { [uri]::UnescapeDataString($_.query) -match 'Renew the Claude token' }).Count -eq 1)
  $allPosts = (@($cap | ForEach-Object { "$($_.query) $($_.auth) $($_.body)" }) -join ' ')
  Check "no Claude, GitHub or Plane token in any post" (-not ($allPosts.Contains($claudeToken) -or $allPosts.Contains($ghToken) -or $allPosts.Contains($planeToken)))
  Check "no token in the log" (-not ((Get-ChildItem (Join-Path $cfgDir 'logs') | Get-Content -Raw) -match [regex]::Escape($claudeToken)))

  # --- not Approved, two repos, no change, needs you, error ------------------------
  $i2 = New-ApprovedItem 'ALP' 'Later' $null
  Api PATCH "/projects/$((Proj 'ALP').id)/issues/$($i2.id)/" @{ state = (StateId 'ALP' 'Proposed') } | Out-Null
  Enqueue $i2.id
  $before = @(Calls | Where-Object step).Count
  $out = Run 'ok'
  Check "not Approved: skipped, no containers" ((@(Jobs | Where-Object ref -eq $i2.id)[0].detail -match "not Approved") -and @(Calls | Where-Object step).Count -eq $before)

  $pb = Proj 'BET'
  $i3 = Api POST "/projects/$($pb.id)/issues/" @{ name = 'Two repos'; state = (StateId 'BET' 'Approved') }
  Enqueue $i3.id
  $out = Run 'ok'
  $nt = @(Captures | Where-Object { $_.path -eq '/ntfy/topic' -and [uri]::UnescapeDataString($_.query) -match 'title=Needs you: BET-1' })
  Check "alert: needs you, high priority, links the item" ($nt.Count -eq 1 -and $nt[0].query -match 'priority=high' -and [uri]::UnescapeDataString($nt[0].query) -match 'click=https://plane.example.test/ws/browse/BET-1/')
  Check "owner: an item moved to Needs you is assigned to the owner" (@((Item 'BET' 1).assignees) -contains 'u-owner')
  Check "two repos: Needs you, asks which (repo name or split), no containers" ((StateOf 'BET' 1) -eq 'Needs you' -and (@((Item 'BET' 1).comments)[0].comment_html -match 'Comment the repo to use \(b1 or b2\), or .{1,6}split') -and @(Calls | Where-Object step).Count -eq $before)

  # --- two repos: the owner's comment answers (CAT loop, 2026-12-08) ----------------
  function OwnerSays($it, [string]$text) {
    Invoke-RestMethod -Method Post "$($plane.Url)/_comment" -ContentType 'application/json' -Body (@{ project = $pb.id; issue = $it.id; comment_html = "<p>$text</p>"; created_by = 'u-owner' } | ConvertTo-Json) | Out-Null
  }
  # Clear only the daily coding count: the rest of state.json (the once-a-day renewal
  # reminder among it) must survive, or later checks see a second reminder.
  function ResetCap { $sp_ = Join-Path $cfgDir 'state.json'; if (Test-Path $sp_) { $st_ = Get-Content -Raw $sp_ | ConvertFrom-Json; $st_.codingStarts = @(); $st_ | ConvertTo-Json -Depth 10 | Set-Content $sp_ } }
  function FetchRepo { @(Calls | Where-Object step -eq 'fetch')[-1].repo }
  function Approve($it) { Api PATCH "/projects/$($pb.id)/issues/$($it.id)/" @{ state = (StateId 'BET' 'Approved') } | Out-Null; Enqueue $it.id }
  # No answer yet: approving again asks again (and nothing else).
  Approve $i3; $out = Run 'ok'
  Check "two repos, no answer: Needs you again" ((StateOf 'BET' 1) -eq 'Needs you')
  # The owner names one repo: coded there.
  OwnerSays $i3 'use b2 for this one'
  ResetCap; $env:FAKE_PR_URL = 'https://github.com/o/b2/pull/3'
  Approve $i3; $out = Run 'ok'; Remove-Item Env:\FAKE_PR_URL
  Check "two repos, comment names b2: coded in o/b2" ((StateOf 'BET' 1) -eq 'In review' -and (FetchRepo) -eq 'o/b2')

  # The owner says split: one Approved sub-item per repo, parent waits.
  $sp = Api POST "/projects/$($pb.id)/issues/" @{ name = 'Both halves'; description_html = '<p>Fix both.</p>'; state = (StateId 'BET' 'Approved') }
  OwnerSays $sp 'Split the item per repo.'
  Enqueue $sp.id; $out = Run 'ok'
  $kids = @((Proj 'BET').issues | Where-Object { "$($_.parent)" -eq "$($sp.id)" })
  Check "split: two sub-items, one per repo, Approved, each with its Repo line" ($kids.Count -eq 2 -and @($kids | Where-Object { (StateOf 'BET' $_.sequence_id) -eq 'Approved' }).Count -eq 2 -and @($kids | Where-Object description_html -match 'Repo: o/b1').Count -eq 1 -and @($kids | Where-Object description_html -match 'Repo: o/b2').Count -eq 1)
  Check "split: parent waits in Agent working with a comment naming them" ((StateOf 'BET' $sp.sequence_id) -eq 'Agent working' -and @((Item 'BET' $sp.sequence_id).comments | Where-Object comment_html -match 'split per repo into BET-\d+, BET-\d+').Count -eq 1)
  Approve $sp; $out = Run 'ok'
  Check "split again: no duplicate sub-items" (@((Proj 'BET').issues | Where-Object { "$($_.parent)" -eq "$($sp.id)" }).Count -eq 2)
  $k1 = @($kids | Where-Object description_html -match 'Repo: o/b1')[0]
  $k2 = @($kids | Where-Object description_html -match 'Repo: o/b2')[0]
  ResetCap; $env:FAKE_PR_URL = 'https://github.com/o/b1/pull/4'
  Enqueue $k1.id; $out = Run 'ok'; Remove-Item Env:\FAKE_PR_URL
  ResetCap
  Check "split: a sub-item is coded in its own repo" ((StateOf 'BET' $k1.sequence_id) -eq 'In review' -and (FetchRepo) -eq 'o/b1')
  $script:splitKids = @($k1, $k2); $script:splitParent = $sp

  $i4 = New-ApprovedItem 'ALP' 'Nothing to do' $null
  Enqueue $i4.id
  $out = Run 'nochange'
  Check "no commits: Needs you, no PR" ((StateOf 'ALP' 3) -eq 'Needs you' -and -not (Item 'ALP' 3).links)

  $i5 = New-ApprovedItem 'ALP' 'Unclear' $null
  Enqueue $i5.id
  $out = Run 'needsyou'
  Check "agent asks: Needs you with its question" ((StateOf 'ALP' 4) -eq 'Needs you' -and (@((Item 'ALP' 4).comments)[0].comment_html -match 'Which config file'))

  $i6 = New-ApprovedItem 'ALP' 'Explodes' $null
  Enqueue $i6.id
  $out = Run 'error'
  Check "claude error: job failed, item Needs you" ((@(Jobs | Where-Object ref -eq $i6.id)[0].status -eq 'failed') -and (StateOf 'ALP' 5) -eq 'Needs you')

  # A step that throws after Agent working (here the clone) hands the item back.
  Write-Note 'Improvements/Clone fails.md' "---`ntype: improvement`nstatus: queued`nsystems: [alpha]`n---`n# Clone fails`n"
  $iF = New-ApprovedItem 'ALP' 'Clone fails' 'Improvements/Clone fails.md'
  Enqueue $iF.id
  $env:FAKE_FETCH_FAIL = '1'
  try { $out = Run 'ok' } finally { Remove-Item Env:\FAKE_FETCH_FAIL -ErrorAction SilentlyContinue }
  $jF = @(Jobs | Where-Object ref -eq $iF.id)[0]
  Check "fetch fails: job failed with the error" ($jF.status -eq 'failed' -and $jF.detail -match 'repository not found')
  Check "fetch fails: item Needs you, not Agent working" ((StateOf 'ALP' $iF.sequence_id) -eq 'Needs you')
  Check "fetch fails: a comment gives the error" (@((Item 'ALP' $iF.sequence_id).comments | Where-Object comment_html -match 'repository not found').Count -eq 1)
  $nF = Note 'Improvements/Clone fails.md'
  Check "fetch fails: note back to queued with a Loop line" ($nF -match '(?m)^status: queued$' -and $nF -match 'the coding run failed')
  Check "fetch fails: alert names the item" (@(Captures | Where-Object { [uri]::UnescapeDataString($_.query) -match 'title=Coding failed: ALP-' + $iF.sequence_id }).Count -eq 1)
  Check "fetch fails: no code or publish step ran" (@(Calls | Where-Object step | Select-Object -Last 1)[0].step -eq 'fetch')

  # --- one coding job per run --------------------------------------------------------
  $i7 = New-ApprovedItem 'ALP' 'First' $null; $i8 = New-ApprovedItem 'ALP' '二番目の作業' $null
  Enqueue $i7.id; Enqueue $i8.id
  $out = Run 'ok'
  Check "one coding job per run: the second waits" ((@(Jobs | Where-Object ref -eq $i7.id)[0].status -eq 'done') -and (@(Jobs | Where-Object ref -eq $i8.id)[0].status -eq 'queued'))
  $out = Run 'ok'
  Check "...and runs on the next run" (@(Jobs | Where-Object ref -eq $i8.id)[0].status -eq 'done')
  $ja = @(Captures | Where-Object { $_.path -eq '/ntfy/topic' -and $_.body -match '二番目の作業' })
  Check "alert: Japanese item name arrives intact" ($ja.Count -eq 1)
  Check "alert: the renewal reminder only once a day" (@(Captures | Where-Object { [uri]::UnescapeDataString($_.query) -match 'Renew the Claude token' }).Count -eq 1)

  # --- stopping from Plane: Needs you while the code step runs ------------------------
  # Runs one slow coding job in the background and moves its item to Needs you
  # once the code step runs (the fake step loops until killed, 30 s at most).
  function Stop-Run([string]$name, [string]$killFail) {
    Write-Note "Improvements/$name.md" "---`ntype: improvement`nstatus: queued`nsystems: [alpha]`n---`n# $name`n"
    $it = New-ApprovedItem 'ALP' $name "Improvements/$name.md"
    Enqueue $it.id
    $codeBefore = @(Calls | Where-Object step -eq 'code').Count
    $bg = Start-Job -ScriptBlock {
      $env:FAKE_DOCKER_ROOT = $using:dockerRoot; $env:FAKE_AGENT_SCENARIO = 'slow'
      if ($using:killFail) { $env:FAKE_KILL_FAIL = '1' }
      $a = $using:wk; & pwsh @a 2>&1 | Out-String
    }
    for ($t = 0; $t -lt 300 -and @(Calls | Where-Object step -eq 'code').Count -eq $codeBefore; $t++) { Start-Sleep -Milliseconds 100 }
    Start-Sleep -Seconds 2
    Api PATCH "/projects/$((Proj 'ALP').id)/issues/$($it.id)/" @{ state = (StateId 'ALP' 'Needs you') } | Out-Null
    $bg | Wait-Job -Timeout 90 | Receive-Job | Out-Null
    $bg | Remove-Job -Force
    return $it
  }
  $iS = Stop-Run 'Stop me' $null
  $jS = @(Jobs | Where-Object ref -eq $iS.id)[0]
  Check "stop: container killed" (@(Calls | Where-Object { $_.kill -like 'vault-loop-code-*' }).Count -eq 1)
  Check "stop: a working kill needs no rm -f" (@(Calls | Where-Object rm).Count -eq 0)
  Check "stop: job done, says stopped by you" ($jS.status -eq 'done' -and $jS.detail -match 'stopped by you')
  Check "stop: no publish step ran" (@(Calls | Where-Object step | Select-Object -Last 1)[0].step -eq 'code')
  Check "stop: item stays Needs you" ((StateOf 'ALP' $iS.sequence_id) -eq 'Needs you')
  $nS = Note 'Improvements/Stop me.md'
  Check "stop: note back to queued with a Loop line 'stopped by you'" ($nS -match '(?m)^status: queued$' -and $nS -match 'stopped by you')
  Check "stop: alert 'Stopped: ALP-n'" (@(Captures | Where-Object { [uri]::UnescapeDataString($_.query) -match "title=Stopped: ALP-$($iS.sequence_id)" }).Count -eq 1)
  $stS = Get-Content -Raw (Join-Path $cfgDir 'state.json') | ConvertFrom-Json
  Check "stop: state.json lists the item as stopped" (@($stS.stopped) -contains $iS.id)

  # A failed kill (container still being created, daemon hiccup) must not leave the
  # container running: the failure is logged and the container removed.
  $iK2 = Stop-Run 'Stop me hard' '1'
  $logText = (Get-ChildItem (Join-Path $cfgDir 'logs') | Get-Content -Raw) -join "`n"
  $rmCall = @(Calls | Where-Object { $_.rm -like 'vault-loop-code-*' })
  Check "stop, kill fails: the failure is logged" ($logText -match 'docker kill vault-loop-code-\S+ failed \(exit 1\)')
  Check "stop, kill fails: the container is removed with rm -f" ($rmCall.Count -eq 1 -and $logText -match "removed $([regex]::Escape($rmCall[0].rm)) \(docker rm -f\)")
  Check "stop, kill fails: job still done, stopped by you" (@(Jobs | Where-Object ref -eq $iK2.id)[0].detail -match 'stopped by you')

  # --- the daily cap -----------------------------------------------------------------
  Set-Config 1
  Invoke-RestMethod -Method Post "$($n8n.Url)/_enqueue" -ContentType 'application/json' -Body '{"kind":"triage","ref":"Discussions/x.md"}' | Out-Null
  $i9 = New-ApprovedItem 'ALP' 'Capped' $null
  Enqueue $i9.id
  $out = Run 'ok'
  Check "cap: the coding job stays queued" (@(Jobs | Where-Object ref -eq $i9.id)[0].status -eq 'queued' -and (StateOf 'ALP' $i9.sequence_id) -eq 'Approved')
  Check "cap: other jobs still run" (@(Jobs | Where-Object ref -eq 'Discussions/x.md')[0].status -eq 'done')
  Check "cap: the run says why" ($out -match 'daily cap reached')
  $j9id = [long]@(Jobs | Where-Object ref -eq $i9.id)[0].id
  Check "cap: the waiting job is remembered until midnight" (@((Get-Content -Raw (Join-Path $cfgDir 'state.json') | ConvertFrom-Json).waiting.ids) -contains $j9id)
  Check "lookup: the item's project is remembered" ((Get-Content -Raw (Join-Path $cfgDir 'state.json') | ConvertFrom-Json -AsHashtable).itemProjects["$($i9.id)"] -eq (Proj 'ALP').id)
  # A Plane job behind the waiting one that needs no Claude (here: an item that is gone) still runs.
  Enqueue 'no-such-item'
  $out = Run 'ok'
  Check "cap: a no-Claude Plane job behind a waiting one still runs" (@(Jobs | Where-Object ref -eq 'no-such-item')[0].status -eq 'done')
  Check "cap: the waiting job is not claimed again" ((@(Jobs | Where-Object ref -eq $i9.id)[0].attempts -eq 1) -and (StateOf 'ALP' $i9.sequence_id) -eq 'Approved')
  # Run now's "Start a Plane item": by key, past the cap, before older jobs.
  $i10 = New-ApprovedItem 'ALP' 'Started by hand' $null
  Invoke-RestMethod -Method Post "$($n8n.Url)/_enqueue" -ContentType 'application/json' -Body (@{ kind = 'plane-item'; ref = "ALP-$($i10.sequence_id)"; source = 'run-now' } | ConvertTo-Json) | Out-Null
  $out = Run 'ok'
  $j10 = @(Jobs | Where-Object ref -eq "ALP-$($i10.sequence_id)")[0]
  Check "run now: the item is coded past the cap" ($j10.status -eq 'done' -and $j10.detail -match 'pull/' -and (StateOf 'ALP' $i10.sequence_id) -eq 'In review')
  Check "run now: the capped job still waits" (@(Jobs | Where-Object ref -eq $i9.id)[0].status -eq 'queued')

  # --- the usage limit ---------------------------------------------------------------
  Set-Config 100
  Remove-Item (Join-Path $cfgDir 'state.json')   # forget today's count, keep the cap high
  $out = Run 'limit'
  $j9 = @(Jobs | Where-Object ref -eq $i9.id)[0]
  $st = Get-Content -Raw (Join-Path $cfgDir 'state.json') | ConvertFrom-Json
  Check "limit: job failed, says paused until" ($j9.status -eq 'failed' -and $j9.detail -match 'paused until')
  Check "limit: pause saved for the reset time" ([long]$st.pausedUntil -gt [DateTimeOffset]::UtcNow.ToUnixTimeSeconds())
  Check "limit: item back to Approved (to be re-queued by Plane)" ((StateOf 'ALP' $i9.sequence_id) -eq 'Approved')
  $lim = @(Captures | Where-Object { [uri]::UnescapeDataString($_.query) -match 'title=Coding paused' })
  Check "alert: coding paused" ($lim.Count -eq 1 -and $lim[0].body -match 'paused until')
  $lm = @(Captures | Where-Object { $_.path -eq '/vmA/api/v1/import/prometheus' -and $_.body -match 'outcome="limit"' })
  Check "metrics: a limit hit is counted" ($lm.Count -eq 1)
  Check "limit: a comment explains" (@((Item 'ALP' $i9.sequence_id).comments | Where-Object comment_html -match 'usage limit').Count -eq 1)
  Enqueue $i9.id
  $out = Run 'ok'
  Check "paused: coding waits, says why" (@(Jobs | Where-Object { $_.ref -eq $i9.id -and $_.status -eq 'queued' }).Count -eq 1 -and $out -match 'paused for the usage limit')

  # --- merging from Plane (coding is still paused: merges go through anyway) ---------
  function EnqueueMerge([string]$ref) {
    Invoke-RestMethod -Method Post "$($n8n.Url)/_enqueue" -ContentType 'application/json' -Body (@{ kind = 'plane-merge'; ref = $ref } | ConvertTo-Json) | Out-Null
  }
  function Set-State([string]$ident, $it, [string]$name) { Api PATCH "/projects/$((Proj $ident).id)/issues/$($it.id)/" @{ state = (StateId $ident $name) } | Out-Null }
  function Merges { @(Get-Content (Join-Path $dockerRoot 'merges.log') -ErrorAction SilentlyContinue | ForEach-Object { $_ | ConvertFrom-Json }) }
  function MergeItem([string]$name, [string]$prUrl, [string]$noteRef) {
    $it = New-ApprovedItem 'ALP' $name $noteRef
    if ($prUrl) { Api POST "/projects/$((Proj 'ALP').id)/issues/$($it.id)/links/" @{ title = 'Pull request'; url = $prUrl } | Out-Null }
    Set-State 'ALP' $it 'Merge'; EnqueueMerge $it.id
    return $it
  }
  function RunMerge([string]$scenario) { $env:FAKE_MERGE = $scenario; try { Run 'ok' } finally { Remove-Item Env:\FAKE_MERGE -ErrorAction SilentlyContinue } }

  Set-State 'ALP' $i1 'Merge'; EnqueueMerge $i1.id
  $out = RunMerge 'ok'
  $jm = @(Jobs | Where-Object { $_.ref -eq $i1.id -and $_.kind -eq 'plane-merge' })[0]
  Check "merge: job done, says squash and branch deleted" ($jm.status -eq 'done' -and $jm.detail -match 'merged \(squash\)' -and $jm.detail -match 'deleted branch loop/')
  Check "merge: runs while coding is paused (the coding job still waits)" (@(Jobs | Where-Object { $_.ref -eq $i9.id -and $_.status -eq 'queued' }).Count -eq 1)
  Check "merge: item moved to Done" ((StateOf 'ALP' 1) -eq 'Done')
  Check "merge: the item's PR, in the system's repo" (@(Merges)[-1].pr -eq 'https://github.com/o/alpha/pull/7' -and @(Merges)[-1].repo -eq 'o/alpha')
  Check "merge: a comment says so" (@((Item 'ALP' 1).comments | Where-Object comment_html -match 'merged \(squash\)').Count -eq 1)

  # --- a split's parent closes when its last sub-item merges -----------------------
  $bp = Proj 'BET'; $k1, $k2 = $script:splitKids; $sp = $script:splitParent
  Api PATCH "/projects/$($bp.id)/issues/$($k1.id)/" @{ state = (StateId 'BET' 'Merge') } | Out-Null; EnqueueMerge $k1.id
  $out = RunMerge 'ok'
  Check "split merge: first sub-item Done, PR in its own repo, parent still waits" ((StateOf 'BET' $k1.sequence_id) -eq 'Done' -and @(Merges)[-1].repo -eq 'o/b1' -and (StateOf 'BET' $sp.sequence_id) -eq 'Agent working')
  Api POST "/projects/$($bp.id)/issues/$($k2.id)/links/" @{ title = 'Pull request'; url = 'https://github.com/o/b2/pull/9' } | Out-Null
  Api PATCH "/projects/$($bp.id)/issues/$($k2.id)/" @{ state = (StateId 'BET' 'Merge') } | Out-Null; EnqueueMerge $k2.id
  $out = RunMerge 'ok'
  Check "split merge: last sub-item Done closes the parent" ((StateOf 'BET' $k2.sequence_id) -eq 'Done' -and (StateOf 'BET' $sp.sequence_id) -eq 'Done' -and @((Item 'BET' $sp.sequence_id).comments | Where-Object comment_html -match 'every per-repo sub-item is Done').Count -eq 1)
  # A PR outside the system's repos is still refused.
  $bad = Api POST "/projects/$($bp.id)/issues/" @{ name = 'Wrong repo'; state = (StateId 'BET' 'Merge') }
  Api POST "/projects/$($bp.id)/issues/$($bad.id)/links/" @{ title = 'Pull request'; url = 'https://github.com/o/other/pull/1' } | Out-Null
  EnqueueMerge $bad.id; $out = RunMerge 'ok'
  Check "merge: a PR outside the system's repos goes to Needs you" ((StateOf 'BET' $bad.sequence_id) -eq 'Needs you')
  $n = Note 'Improvements/Do it.md'
  Check "merge: note done with a Loop line" ($n -match '(?m)^status: done$' -and $n -match 'merged ALP-1')
  Check "alert: Merged, linked to the PR" (@(Captures | Where-Object { $q = [uri]::UnescapeDataString($_.query); $q -match 'title=Merged: ALP-1' -and $q -match 'click=https://github.com/o/alpha/pull/7' }).Count -eq 1)
  $mc = @(Calls | Where-Object step -eq 'merge')[-1]
  Check "keys: merge gets GitHub only, nothing on the command line" (($mc.env -contains 'GH_TOKEN') -and -not ($mc.env -contains 'CLAUDE_CODE_OAUTH_TOKEN') -and -not $mc.secretOnCmd)

  Write-Note 'Errors/Broken.md' "---`ntype: error`nstatus: in-review`nsystems: [alpha]`n---`n# Broken`n"
  $iE = MergeItem 'Broken' 'https://github.com/o/alpha/pull/9' 'Errors/Broken.md'
  $out = RunMerge 'already'
  Check "merge: already merged on GitHub -> Done" ((StateOf 'ALP' $iE.sequence_id) -eq 'Done' -and @(Jobs | Where-Object ref -eq $iE.id)[0].detail -match 'already merged')
  Check "merge: an error note ends as fixed" ((Note 'Errors/Broken.md') -match '(?m)^status: fixed$')

  # --- conflicts: the loop brings the PR up to date with its base, then merges it ---------
  function Updates { @(Get-Content (Join-Path $dockerRoot 'updates.log') -ErrorAction SilentlyContinue) }
  function StateJ { Get-Content -Raw (Join-Path $cfgDir 'state.json') | ConvertFrom-Json -AsHashtable }
  function Comments($it) { (@((Item 'ALP' $it.sequence_id).comments) | ForEach-Object { [System.Net.WebUtility]::HtmlDecode($_.comment_html) }) -join ' | ' }
  $ms = [System.IO.File]::ReadAllText((Join-Path $dockerRoot 'last-merge.sh'))
  Check "merge script: waits out GitHub's UNKNOWN, and its 'cannot be cleanly created' is a conflict" ($ms -match 'UNKNOWN' -and $ms -match 'exit 9' -and $ms -match 'cannot be cleanly created')

  $iC = MergeItem 'Conflicted' 'https://github.com/o/alpha/pull/10' $null
  $out = RunMerge 'conflict'
  Check "conflict, git merges the base cleanly: branch pushed, no Claude, stays in Merge as the owner's pending merge" (
    (StateOf 'ALP' $iC.sequence_id) -eq 'Merge' -and @(Updates)[-1] -eq 'loop/alp-1-x' -and -not @(Calls | Where-Object step -eq 'update-code').Count -and
    (StateJ).pendingMerges.ContainsKey($iC.id) -and @((StateJ).ownerMerges) -contains $iC.id -and (Comments $iC) -match 'git merged main into it cleanly')
  Check "alert: PR updated, not Needs you" (@(Captures | Where-Object { [uri]::UnescapeDataString($_.query) -match "title=PR updated: ALP-$($iC.sequence_id)" }).Count -eq 1 -and
    -not @(Captures | Where-Object { [uri]::UnescapeDataString($_.query) -match "title=Needs you: ALP-$($iC.sequence_id)" }).Count)
  $out = RunMerge 'ok'
  Check "conflict: the retry merges it with no auto-merge comment (you moved it to Merge), state cleared" (
    (StateOf 'ALP' $iC.sequence_id) -eq 'Done' -and -not (StateJ).pendingMerges.ContainsKey($iC.id) -and @((StateJ).ownerMerges) -notcontains $iC.id)

  $iR = MergeItem 'Needs a resolve' 'https://github.com/o/alpha/pull/12' $null
  $env:FAKE_UPDATE = 'conflict'
  $out = RunMerge 'conflict'
  $uc = @(Calls | Where-Object step -eq 'update-code')[-1]; $uf = @(Calls | Where-Object step -eq 'update-fetch')[-1]; $up = @(Calls | Where-Object step -eq 'update-push')[-1]
  $upr = [System.IO.File]::ReadAllText((Join-Path $dockerRoot 'last-update-prompt.md'))
  Check "conflict git can't merge: Claude resolves it, pushed, the comment names the files and the session" (
    (StateOf 'ALP' $iR.sequence_id) -eq 'Merge' -and (Comments $iR) -match 'Claude resolved the conflicts in HANDOVER.md \(session sess-resolve\)' -and
    $upr -match '- HANDOVER.md' -and $upr -match 'NEEDS YOU:' -and $upr -match 'Never push' -and $upr -match 'pull/12')
  Check "keys: the resolve step holds Claude only; the fetch and the push hold GitHub only" (
    $uc.env -contains 'CLAUDE_CODE_OAUTH_TOKEN' -and $uc.env -notcontains 'GH_TOKEN' -and $uf.env -contains 'GH_TOKEN' -and $uf.env -notcontains 'CLAUDE_CODE_OAUTH_TOKEN' -and
    $up.env -contains 'GH_TOKEN' -and $up.env -notcontains 'CLAUDE_CODE_OAUTH_TOKEN' -and -not ($uc.secretOnCmd -or $uf.secretOnCmd -or $up.secretOnCmd))
  $out = RunMerge 'conflict'
  $out = RunMerge 'conflict'
  Check "a conflict that keeps coming back: Needs you after 2 updates" ((StateOf 'ALP' $iR.sequence_id) -eq 'Needs you' -and
    (Comments $iR) -match 'still conflicts with its base after 2 update' -and -not (StateJ).pendingMerges.ContainsKey($iR.id))

  $pushes = @(Updates).Count
  $iQ = MergeItem 'Unclear conflict' 'https://github.com/o/alpha/pull/13' $null
  $env:FAKE_RESOLVE = 'needsyou'
  $out = RunMerge 'conflict'
  Remove-Item Env:\FAKE_RESOLVE
  Check "conflict Claude can't resolve without guessing: Needs you with its question, nothing pushed" ((StateOf 'ALP' $iQ.sequence_id) -eq 'Needs you' -and
    (Comments $iQ) -match 'which wins\?' -and @(Updates).Count -eq $pushes)
  $iM = MergeItem 'Markers left' 'https://github.com/o/alpha/pull/14' $null
  $env:FAKE_UPDATE_PUSH = 'markers'
  $out = RunMerge 'conflict'
  Remove-Item Env:\FAKE_UPDATE_PUSH
  Check "a conflict fix with markers left: Needs you, nothing pushed" ((StateOf 'ALP' $iM.sequence_id) -eq 'Needs you' -and
    (Comments $iM) -match 'not clean: conflict markers are left in: HANDOVER.md' -and @(Updates).Count -eq $pushes)
  $iF = MergeItem 'Not our branch' 'https://github.com/o/alpha/pull/15' $null
  $env:FAKE_UPDATE = 'fork'
  $out = RunMerge 'conflict'
  Check "a conflict on a branch that isn't the loop's: Needs you, nothing pushed, no Claude" ((StateOf 'ALP' $iF.sequence_id) -eq 'Needs you' -and
    (Comments $iF) -match 'not one of the loop' -and @(Updates).Count -eq $pushes)
  Remove-Item Env:\FAKE_UPDATE

  $iU = MergeItem 'Just merged next door' 'https://github.com/o/alpha/pull/16' $null
  $out = RunMerge 'unknown'
  Check "GitHub still working out mergeability: waits in Merge, not Needs you" ((StateOf 'ALP' $iU.sequence_id) -eq 'Merge' -and (StateJ).pendingMerges.ContainsKey($iU.id))
  $out = RunMerge 'ok'
  Check "...and the retry merges it" ((StateOf 'ALP' $iU.sequence_id) -eq 'Done')

  $iK = MergeItem 'Red checks' 'https://github.com/o/alpha/pull/11' $null
  $out = RunMerge 'checks'
  Check "failing checks: Needs you" ((StateOf 'ALP' $iK.sequence_id) -eq 'Needs you' -and @((Item 'ALP' $iK.sequence_id).comments | Where-Object comment_html -match 'check').Count -eq 1)

  $before = @(Merges).Count
  $iN = MergeItem 'No PR' $null $null
  $out = RunMerge 'ok'
  Check "no PR linked, no local checkout: Needs you, nothing merged" ((StateOf 'ALP' $iN.sequence_id) -eq 'Needs you' -and @(Merges).Count -eq $before -and
    @((Item 'ALP' $iN.sequence_id).comments | Where-Object comment_html -match 'no local checkout of o/alpha').Count -eq 1)

  # --- Merge with no PR pushes the PC's unpushed commits (a fast-forward, never forced) ---
  $remote = Join-Path $dir 'remotes/o/alpha.git'; $co = Join-Path $dir 'checkouts/alpha'; $other = Join-Path $dir 'other'
  function G([string]$path) { & git -C $path -c user.name=t -c user.email=t@t -c init.defaultBranch=main @args 2>&1 | Out-Null }
  New-Item -ItemType Directory -Force -Path $remote, (Join-Path $dir 'checkouts') | Out-Null
  G $remote init -q --bare -b main
  G (Join-Path $dir 'checkouts') clone -q $remote alpha
  G $co commit -q --allow-empty -m 'first'
  G $co push -q -u origin main
  G $co remote set-head origin -a
  G $co commit -q --allow-empty -m 'local fix'
  $localSha = (& git -C $co rev-parse main).Trim()
  Write-Note 'Housekeeping/Push it.md' "---`ntype: housekeeping`nstatus: queued`nsystems: [alpha]`n---`n# Push it`n"
  $iP = MergeItem 'Push the local fix' $null 'Housekeeping/Push it.md'
  $out = RunMerge 'ok'
  $remoteSha = (& git -C $remote rev-parse main).Trim()
  $cm = (@((Item 'ALP' $iP.sequence_id).comments) | ForEach-Object { [System.Net.WebUtility]::HtmlDecode($_.comment_html) }) -join ' '
  Check "merge, no PR, local commits: pushed to GitHub's main, item Done" ($remoteSha -eq $localSha -and (StateOf 'ALP' $iP.sequence_id) -eq 'Done' -and @(Merges).Count -eq $before)
  Check "merge, no PR, local commits: the comment lists them, the note is done, alert Pushed" ($cm -match 'pushed 1 local commit\(s\) from .*alpha to o/alpha main' -and
    $cm -match 'local fix' -and (Note 'Housekeeping/Push it.md') -match '(?m)^status: done$' -and
    @(Captures | Where-Object { [uri]::UnescapeDataString($_.query) -match "title=Pushed: ALP-$($iP.sequence_id)" }).Count -eq 1)
  Check "merge, no PR: no token in the log" (-not ((Get-ChildItem (Join-Path $cfgDir 'logs') | Get-Content -Raw) -match [regex]::Escape($ghToken)))

  $iZ = MergeItem 'Nothing to push' $null $null
  $out = RunMerge 'ok'
  Check "merge, no PR, nothing unpushed: Needs you, says so" ((StateOf 'ALP' $iZ.sequence_id) -eq 'Needs you' -and
    @((Item 'ALP' $iZ.sequence_id).comments | Where-Object comment_html -match 'nothing unpushed on main').Count -eq 1)

  G $dir clone -q $remote other
  G $other commit -q --allow-empty -m 'someone else'
  G $other push -q origin main
  G $co commit -q --allow-empty -m 'mine'
  $iD = MergeItem 'Diverged' $null $null
  $out = RunMerge 'ok'
  Check "merge, no PR, diverged: Needs you, nothing pushed (no force)" ((StateOf 'ALP' $iD.sequence_id) -eq 'Needs you' -and
    (& git -C $remote log --format=%s -1 main).Trim() -eq 'someone else' -and
    @((Item 'ALP' $iD.sequence_id).comments | Where-Object comment_html -match 'have diverged \(1 local, 1 on GitHub\)').Count -eq 1)
  $iX = MergeItem 'Other repo' 'https://github.com/someone/else/pull/1' $null
  $out = RunMerge 'ok'
  Check "PR in another repo: Needs you, nothing merged" ((StateOf 'ALP' $iX.sequence_id) -eq 'Needs you' -and @(Merges).Count -eq $before -and @((Item 'ALP' $iX.sequence_id).comments | Where-Object comment_html -match 'someone/else').Count -eq 1)
  $iW = New-ApprovedItem 'ALP' 'Still in review' $null; Set-State 'ALP' $iW 'In review'; EnqueueMerge $iW.id
  $out = RunMerge 'ok'
  Check "not in Merge: skipped, nothing merged" ((StateOf 'ALP' $iW.sequence_id) -eq 'In review' -and @(Merges).Count -eq $before -and @(Jobs | Where-Object ref -eq $iW.id)[0].detail -match 'not Merge')

  Write-Note 'Improvements/Down.md' "---`ntype: improvement`nstatus: in-review`nsystems: [alpha]`n---`n# Down`n"
  $iF2 = MergeItem 'GitHub down' 'https://github.com/o/alpha/pull/12' 'Improvements/Down.md'
  $out = RunMerge 'crash'
  $loop = @((((Note 'Improvements/Down.md') -split '(?m)^## Loop')[-1]) -split "`n" | Where-Object { $_.Trim() })
  Check "merge step fails: the note's Loop entry is one line" ($loop.Count -eq 1 -and $loop[0] -match 'bad gateway second line of the error third line')
  Check "merge step fails: job failed, Needs you with the error" (@(Jobs | Where-Object ref -eq $iF2.id)[0].status -eq 'failed' -and (StateOf 'ALP' $iF2.sequence_id) -eq 'Needs you' -and @((Item 'ALP' $iF2.sequence_id).comments | Where-Object comment_html -match 'bad gateway').Count -eq 1)

  # --- standards: requirements and checklists in every coding run ------------------
  $script:stdDir = Join-Path $dir 'Standards'
  New-Item -ItemType Directory -Force -Path (Join-Path $script:stdDir 'Systems') | Out-Null
  $mid = [char]0xB7
  [System.IO.File]::WriteAllText((Join-Path $script:stdDir 'Requirements.md'), (@"
# Requirements

## Observability

### OBS-01 Metrics
**Core** $mid applies: ``all`` $mid from #49, #60

Every service exposes /metrics.
Evidence: a scrape target is registered.

### OBS-02 Alerts
**Should** $mid applies: ``all`` $mid from #12

Alerts go to the phone.
"@ -replace "`r`n", "`n"), [System.Text.UTF8Encoding]::new($false))
  [System.IO.File]::WriteAllText((Join-Path $script:stdDir 'Release gate.md'), "---`ntags: [requirements, checklist, release]`n---`n# Release gate`n- [ ] backups tested`n", [System.Text.UTF8Encoding]::new($false))
  [System.IO.File]::WriteAllText((Join-Path $script:stdDir 'Notes.md'), "---`ntags: [misc]`n---`n# Not a checklist`n", [System.Text.UTF8Encoding]::new($false))
  $u8 = [System.Text.UTF8Encoding]::new($false)
  [System.IO.File]::WriteAllText((Join-Path $script:stdDir 'Test viewpoints.md'), "---`ntags:`n  - requirements`n  - checklist`n---`n# Test viewpoints`n", $u8)
  [System.IO.File]::WriteAllText((Join-Path $script:stdDir 'Scalar list.md'), "---`ntags: checklist`n---`n# Scalar`n", $u8)
  [System.IO.File]::WriteAllText((Join-Path $script:stdDir 'Block other.md'), "---`ntags:`n  - misc`n  - other`n---`n# Not a checklist`n", $u8)
  [System.IO.File]::WriteAllText((Join-Path $script:stdDir 'Systems\alpha.md'), "# alpha graded report`n", [System.Text.UTF8Encoding]::new($false))
  Set-Config 10
  # Older jobs may still be queued: run until the item's own job is handled.
  function RunUntilDone { for ($k = 0; $k -lt 6; $k++) { Remove-Item (Join-Path $cfgDir 'state.json') -ErrorAction SilentlyContinue; $script:out = Run 'ok'; if (@(Jobs | Where-Object { $_.ref -eq $script:cur.id -and $_.status -ne 'queued' }).Count) { break } } }
  $p = Proj 'ALP'
  $iS = Api POST "/projects/$($p.id)/issues/" @{ name = 'With standards'; description_html = '<p>Add the endpoint.</p><p>Requirements: OBS-01</p>'; state = (StateId 'ALP' 'Approved') }
  Enqueue $iS.id; $script:cur = $iS
  $nCalls = @(Calls).Count
  RunUntilDone
  $sCalls = @(Calls)[$nCalls..(@(Calls).Count - 1)] | Where-Object { $_.step -eq 'code' }
  $sd = Get-ChildItem (Join-Path $cfgDir 'sessions') -Directory | Where-Object Name -eq "ALP-$($iS.sequence_id)-job$((@(Jobs | Where-Object ref -eq $iS.id)[0]).id)"
  $sp = Get-Content -Raw (Join-Path $sd.FullName 'prompt.md')
  Check "standards: mounted read-only at /standards" ($sCalls.mounts -contains '/standards' -and @($sCalls.ro) -contains '/standards')
  Check "standards: prompt has OBS-01 and its text" ($sp -match 'OBS-01 Metrics' -and $sp -match 'Every service exposes /metrics' -and $sp -notmatch 'OBS-02')
  Check "standards: prompt lists Release gate.md as a checklist" ($sp -match 'Release gate\.md' -and $sp -notmatch 'Notes\.md' -and $sp -notmatch 'Block other')
  Check "standards: block-list and scalar tags are checklists too" ($sp -match 'Test viewpoints\.md' -and $sp -match 'Scalar list\.md')
  Check "standards: prompt names the system's graded report" ($sp -match '/standards/Systems/alpha\.md')
  Check "standards: prompt asks for a Requirements section in the summary" ($sp -match '(?m)Requirements' -and $sp -match 'result\.md' -and $sp -match 'met' -and $sp -match 'touched')
  # no Requirements: line: checklists and report, no requirement list
  $iT = Api POST "/projects/$($p.id)/issues/" @{ name = 'No req line'; description_html = '<p>Fix a typo.</p>'; state = (StateId 'ALP' 'Approved') }
  Enqueue $iT.id; $script:cur = $iT
  RunUntilDone
  $sd = Get-ChildItem (Join-Path $cfgDir 'sessions') -Directory | Where-Object Name -eq "ALP-$($iT.sequence_id)-job$((@(Jobs | Where-Object ref -eq $iT.id)[0]).id)"
  $tp = Get-Content -Raw (Join-Path $sd.FullName 'prompt.md')
  Check "standards: no Requirements line -> checklists and report, no requirement text" ($tp -match 'Release gate\.md' -and $tp -match 'Systems/alpha\.md' -and $tp -notmatch 'Every service exposes')
  # not configured
  $script:stdDir = $null; Set-Config 10
  $iU = Api POST "/projects/$($p.id)/issues/" @{ name = 'No standards'; description_html = '<p>Do it.</p>'; state = (StateId 'ALP' 'Approved') }
  Enqueue $iU.id; $script:cur = $iU
  $nCalls = @(Calls).Count
  RunUntilDone
  $uCalls = @(Calls)[$nCalls..(@(Calls).Count - 1)] | Where-Object { $_.step -eq 'code' }
  $sd = Get-ChildItem (Join-Path $cfgDir 'sessions') -Directory | Where-Object Name -eq "ALP-$($iU.sequence_id)-job$((@(Jobs | Where-Object ref -eq $iU.id)[0]).id)"
  Check "standards: no standards configured -> run still works, no mount" ((@(Jobs | Where-Object ref -eq $iU.id)[0].status -eq 'done') -and -not ($uCalls.mounts -contains '/standards') -and -not ((Get-Content -Raw (Join-Path $sd.FullName 'prompt.md')) -match '/standards'))
  # An item made from one ticked line of a "## Tickets" list: Loop lines and pr:, but the
  # note's status stays (it belongs to the whole list).
  Write-Note 'Improvements/List.md' "---`ntype: improvement`nstatus: queued`nsystems: [alpha]`n---`n# List`n`n## Tickets`n`n- [x] one`n- [ ] two`n"
  $iL = New-ApprovedItem 'ALP' 'one' 'Improvements/List.md' 'tabc'
  Enqueue $iL.id
  Set-Config 10; $s = Join-Path $cfgDir 'state.json'; if (Test-Path $s) { Remove-Item $s }
  $out = Run 'ok'
  $n = Note 'Improvements/List.md'
  Check "ticket line: PR noted in the list note, its status stays queued" ($n -match '(?m)^status: queued$' -and $n -match 'pr: \[https://github.com/o/alpha/pull/7\]' -and
    $n -match "move ALP-$($iL.sequence_id) to Merge")
} finally {
  foreach ($f in $plane, $n8n) { Stop-Process -Id $f.Proc.Id -Force -ErrorAction SilentlyContinue }
  Remove-Item Env:\FAKE_DOCKER_ROOT, Env:\FAKE_AGENT_SCENARIO -ErrorAction SilentlyContinue
  Remove-Item -Recurse -Force $dir -ErrorAction SilentlyContinue
}
Write-Host "coding: $pass passed, $fail failed"
exit $fail
