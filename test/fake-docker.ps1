# A stand-in for `docker` when testing pc\worker.ps1's coding jobs. For tests only.
# It never runs a container: it reads the --label vault-loop.step=<step> the worker
# sets and acts that step out in folders under $env:FAKE_DOCKER_ROOT.
#
#   $env:FAKE_DOCKER_ROOT      where volumes live and calls.log is written
#   $env:FAKE_AGENT_SCENARIO   what the "code" step does: ok | needsyou | nochange | limit | error
#                              | slow (runs until `kill <name>`, 30 s at most)
#   $env:FAKE_FETCH_FAIL       set: the "fetch" step fails like a clone of a missing repo
#   $env:FAKE_MERGE            what the "merge" step does (see below)
#   $env:FAKE_REPO             what the "create-repo" step does: new | exists-ours | exists-other (exit 4); creations go to repos.log
#   $env:FAKE_PROPOSED         the "code" step copies this file to /job/proposed.json
#   $env:FAKE_PR_URL           the URL the "publish" step reports (default https://github.com/o/alpha/pull/7)
#   $env:FAKE_UPDATE           what "update-fetch" finds merging the base into a PR branch: clean (default) | conflict | fork | same
#   $env:FAKE_RESOLVE          what "update-code" (Claude resolving the conflict) does: ok (default) | needsyou | error
#   $env:FAKE_UPDATE_PUSH      what "update-push" finds: ok (default, pushes; logged in updates.log) | markers
#   $env:FAKE_PLAN             the "plan" step copies this roadmap file to /job/roadmap.json
#                              (and keeps /job/prompt.md and /job/idea.md in last-plan\)
#   $env:FAKE_PLANDAY          the "plan-day" step copies this file to /job/plan.json (nothing when unset: a failed run)
#                              (and keeps /job/snapshot.json and /job/prompt.md in last-planday\)
#
# calls.log gets one JSON line per call: the step, the -e names (never values),
# the mounts (ro: the ones mounted read-only), and whether any argument contained a secret's value.
$root = $env:FAKE_DOCKER_ROOT
New-Item -ItemType Directory -Force -Path (Join-Path $root 'vols') | Out-Null
function Vol([string]$name) { $d = Join-Path $root "vols\$name"; New-Item -ItemType Directory -Force -Path $d | Out-Null; $d }

if ($args[0] -eq 'volume') {
  $name = $args[-1]
  if ($args[1] -eq 'create') { Vol $name | Out-Null; Write-Output $name; exit 0 }
  if ($args[1] -eq 'rm') { Remove-Item -Recurse -Force (Join-Path $root "vols\$name") -ErrorAction SilentlyContinue; Add-Content (Join-Path $root 'calls.log') (@{ removed = $name } | ConvertTo-Json -Compress); exit 0 }
  exit 1
}
# `kill <name>`: the running "slow" code step sees the marker and exits like a killed container.
# $env:FAKE_KILL_FAIL set: `kill` fails like a container still being created, and
# only `rm -f <name>` stops it.
if ($args[0] -eq 'kill') {
  Add-Content (Join-Path $root 'calls.log') (@{ kill = "$($args[1])" } | ConvertTo-Json -Compress)
  if ($env:FAKE_KILL_FAIL) { Write-Output "Error response from daemon: container $($args[1]) is not running"; exit 1 }
  Set-Content (Join-Path $root 'killed') "$($args[1])"; exit 0
}
if ($args[0] -eq 'rm' -and $args[1] -eq '-f') {
  Add-Content (Join-Path $root 'calls.log') (@{ rm = "$($args[2])" } | ConvertTo-Json -Compress)
  Set-Content (Join-Path $root 'killed') "$($args[2])"; exit 0
}
if ($args[0] -ne 'run') { exit 1 }

$step = ''; $name = ''; $mounts = @{}; $ro = @{}; $envNames = @(); $secretOnCmd = $false
$secrets = @($env:GH_TOKEN, $env:CLAUDE_CODE_OAUTH_TOKEN) | Where-Object { $_ }
for ($i = 1; $i -lt $args.Count; $i++) {
  $a = "$($args[$i])"
  foreach ($sv in $secrets) { if ($a.Contains($sv)) { $secretOnCmd = $true } }
  switch ($a) {
    '--label' { $i++; if ("$($args[$i])" -match '^vault-loop\.step=(.+)$') { $step = $Matches[1] } }
    '-v' { $i++; $m = [regex]::Match("$($args[$i])", '^(.*):(/[^:]*)(:ro)?$'); $mounts[$m.Groups[2].Value] = $m.Groups[1].Value; if ($m.Groups[3].Success) { $ro[$m.Groups[2].Value] = $true } }
    '-e' { $i++; $envNames += "$($args[$i])" }
    '--name' { $i++; $name = "$($args[$i])" }
  }
}
Add-Content (Join-Path $root 'calls.log') (@{ step = $step; name = $name; env = $envNames; mounts = @($mounts.Keys | Sort-Object); ro = @($ro.Keys | Sort-Object); secretOnCmd = $secretOnCmd; repo = "$env:REPO" } | ConvertTo-Json -Compress)
# Real bash fails on a script with Windows line endings (`set: -\r: invalid option`).
if ("$($args[-1])".Contains("`r")) { Write-Output "bash: line 1: set: -`r: invalid option"; exit 2 }

function HostPath([string]$containerPath) {
  $vol = $mounts['/work']
  if ($containerPath -like '/job/*') { return Join-Path $mounts['/job'] ($containerPath.Substring(5)) }
  if ($containerPath -like '/work/*') { $d = if ($vol -notmatch '[\\/]') { Vol $vol } else { $vol }; return Join-Path $d ($containerPath.Substring(6)) }
}
function Put([string]$p, [string]$text) { [System.IO.File]::WriteAllText((HostPath $p), $text) }

switch ($step) {
  'fetch' {
    if ($env:FAKE_FETCH_FAIL) { Write-Output 'fatal: repository not found'; exit 1 }
    Put '/work/commits' '0'; Put '/job/base.txt' 'base0'
    exit 0
  }
  'code' {
    $sid = 'sess-' + $env:FAKE_AGENT_SCENARIO
    switch ($env:FAKE_AGENT_SCENARIO) {
      'ok' {
        Put '/work/commits' '1'
        Put '/job/result.md' "Changed the thing.`n`nTests: pc tests passed.`nVault notes edited: none."
        # Shaped like Claude Code's result: per-model usage, turns, token expiry (10 days away)
        Put '/job/claude.json' (@{ type = 'result'; subtype = 'success'; is_error = $false; result = 'done'; session_id = $sid; num_turns = 12
          usage = @{ input_tokens = 100; output_tokens = 50; cache_read_input_tokens = 900; cache_creation_input_tokens = 40 }
          modelUsage = @{ 'claude-opus-5-5' = @{ inputTokens = 1200; outputTokens = 3400; cacheReadInputTokens = 56000; cacheCreationInputTokens = 7800 }
                          'claude-haiku-5-5' = @{ inputTokens = 300; outputTokens = 90; cacheReadInputTokens = 0; cacheCreationInputTokens = 0 } }
          credential_expires_at = [DateTimeOffset]::UtcNow.AddDays(10).ToUnixTimeSeconds() } | ConvertTo-Json -Depth 4)
      }
      'needsyou' {
        Put '/job/result.md' "NEEDS YOU: Which config file should change?"
        Put '/job/claude.json' (@{ type = 'result'; subtype = 'success'; is_error = $false; result = 'asked'; session_id = $sid } | ConvertTo-Json)
      }
      'nochange' {
        Put '/job/result.md' 'Looked into it; nothing to change.'
        Put '/job/claude.json' (@{ type = 'result'; subtype = 'success'; is_error = $false; result = 'nothing'; session_id = $sid } | ConvertTo-Json)
      }
      'limit' {
        Put '/job/claude.json' (@{ type = 'result'; subtype = 'error_during_execution'; is_error = $true; result = "You've hit your session limit · resets 3:45pm"; session_id = $sid } | ConvertTo-Json)
      }
      'error' {
        Put '/job/claude.json' (@{ type = 'result'; subtype = 'error_during_execution'; is_error = $true; result = 'boom'; session_id = $sid } | ConvertTo-Json)
      }
      'slow' {
        $marker = Join-Path $root 'killed'
        for ($t = 0; $t -lt 300 -and -not (Test-Path $marker); $t++) { Start-Sleep -Milliseconds 100 }
        if (Test-Path $marker) { Remove-Item $marker; exit 137 }
      }
    }
    if ($env:FAKE_PROPOSED) { Copy-Item $env:FAKE_PROPOSED (HostPath '/job/proposed.json') -Force }
    if ($mounts['/home/node/.claude']) { [System.IO.File]::WriteAllText((Join-Path $mounts['/home/node/.claude'] "$sid.jsonl"), '{}') }
    exit 0
  }
  'merge' {
    # $env:FAKE_MERGE: ok (default) | already | conflict | unknown | checks | running | closed | crash
    #   | nochecks (no check registered yet, the repo has workflows: exit 8 when $env:AUTO is set, else merged)
    # The script is kept in last-merge.sh, so tests can check what it would run.
    $sc = if ($env:FAKE_MERGE) { $env:FAKE_MERGE } else { 'ok' }
    Add-Content (Join-Path $root 'merges.log') (@{ pr = $env:PR; repo = $env:REPO; scenario = $sc; auto = "$env:AUTO" } | ConvertTo-Json -Compress)
    [System.IO.File]::WriteAllText((Join-Path $root 'last-merge.sh'), "$($args[-1])")
    switch ($sc) {
      'ok'       { Write-Output 'merged'; Write-Output 'deleted branch loop/alp-1-x'; exit 0 }
      'already'  { Write-Output 'already merged'; Write-Output 'branch loop/alp-1-x was already gone'; exit 0 }
      'conflict' { Write-Output 'the PR has conflicts with its base branch'; exit 5 }
      'unknown'  { Write-Output 'GitHub has not worked out yet whether the PR can merge'; exit 9 }
      'checks'   { Write-Output '1 check(s) failed on the PR'; exit 6 }
      'running'  { Write-Output '1 check(s) still running: move it to Merge again when they finish'; exit 8 }
      'nochecks' { if ($env:AUTO) { Write-Output 'no checks have registered yet: waiting for CI'; exit 8 }
                   Write-Output 'merged'; Write-Output 'deleted branch loop/alp-1-x'; exit 0 }
      'closed'   { Write-Output 'the PR was closed without merging'; exit 7 }
      default    { Write-Output "HTTP 502: bad gateway`nsecond line of the error`n  third line"; exit 1 }
    }
  }
  'update-fetch' {
    $sc = if ($env:FAKE_UPDATE) { $env:FAKE_UPDATE } else { 'clean' }
    if ($sc -eq 'fork') { Write-Output "the PR's branch feature/x is not one of the loop's: resolve the conflict on GitHub"; exit 11 }
    Put '/job/head.txt' 'loop/alp-1-x'; Put '/job/base-branch.txt' 'main'; Put '/job/before.txt' 'b0'
    if ($sc -eq 'same') { Put '/work/update' 'same'; exit 0 }
    if ($sc -eq 'conflict') { Put '/job/conflicts.txt' "HANDOVER.md`n"; Put '/work/update' 'conflict'; exit 10 }
    Put '/work/update' 'clean'; Write-Output 'merged main cleanly'; exit 0
  }
  'update-code' {
    [System.IO.File]::WriteAllText((Join-Path $root 'last-update-prompt.md'), [System.IO.File]::ReadAllText((HostPath '/job/prompt.md')))
    switch ($(if ($env:FAKE_RESOLVE) { $env:FAKE_RESOLVE } else { 'ok' })) {
      'ok'       { Put '/job/result.md' 'Kept both HANDOVER.md entries. Tests: none could run.'
                   Put '/job/claude.json' (@{ type = 'result'; is_error = $false; result = 'resolved'; session_id = 'sess-resolve' } | ConvertTo-Json) }
      'needsyou' { Put '/job/result.md' 'NEEDS YOU: Both PRs rewrote the same paragraph differently; which wins?'
                   Put '/job/claude.json' (@{ type = 'result'; is_error = $false; result = 'asked'; session_id = 'sess-resolve' } | ConvertTo-Json) }
      'error'    { Put '/job/claude.json' (@{ type = 'result'; is_error = $true; result = 'boom'; session_id = 'sess-resolve' } | ConvertTo-Json) }
    }
    exit 0
  }
  'update-push' {
    if ($env:FAKE_UPDATE_PUSH -eq 'markers') { Write-Output 'conflict markers are left in: HANDOVER.md'; exit 12 }
    if ((Get-Content -Raw (HostPath '/work/update')).Trim() -eq 'same') { Write-Output 'the branch already has main'; exit 13 }
    Add-Content (Join-Path $root 'updates.log') ((Get-Content -Raw (HostPath '/job/head.txt')).Trim())
    Write-Output 'pushed'; exit 0
  }
  'plan' {
    $keep = Join-Path $root 'last-plan'
    New-Item -ItemType Directory -Force -Path $keep | Out-Null
    foreach ($f in 'prompt.md', 'idea.md') { if (Test-Path (HostPath "/job/$f")) { Copy-Item (HostPath "/job/$f") (Join-Path $keep $f) -Force } }
    if ($env:FAKE_PLAN) { Copy-Item $env:FAKE_PLAN (HostPath '/job/roadmap.json') -Force }
    Put '/job/claude.json' (@{ type = 'result'; subtype = 'success'; is_error = $false; result = 'planned'; session_id = 'sess-plan' } | ConvertTo-Json)
    exit 0
  }
  'plan-day' {
    $keep = Join-Path $root 'last-planday'
    New-Item -ItemType Directory -Force -Path $keep | Out-Null
    foreach ($f in 'prompt.md', 'snapshot.json') { if (Test-Path (HostPath "/job/$f")) { Copy-Item (HostPath "/job/$f") (Join-Path $keep $f) -Force } }
    if ($env:FAKE_PLANDAY) { Copy-Item $env:FAKE_PLANDAY (HostPath '/job/plan.json') -Force }
    Put '/job/claude.json' (@{ type = 'result'; subtype = 'success'; is_error = $false; result = 'planned the day'; session_id = 'sess-planday' } | ConvertTo-Json)
    exit 0
  }
  'create-repo' {
    # $env:FAKE_REPO: new (default) creates it | exists-ours | exists-other: `gh repo view`
    # finds it, exit 4. Whether it is "ours" is the worker's call, made before the step runs.
    if ($env:FAKE_REPO -in 'exists-ours', 'exists-other') { Write-Output "the repo $($env:REPO) already exists"; exit 4 }
    Add-Content (Join-Path $root 'repos.log') "$($env:REPO) $($env:VIS)"
    Write-Output "created $($env:REPO)"
    exit 0
  }
  'publish' {
    if ((Get-Content -Raw (HostPath '/work/commits')).Trim() -eq '0') { exit 3 }
    Copy-Item (HostPath '/job/pr.md') (Join-Path $root 'last-pr.md') -Force
    Put '/job/pr-url.txt' $(if ($env:FAKE_PR_URL) { $env:FAKE_PR_URL } else { 'https://github.com/o/alpha/pull/7' })
    exit 0
  }
}
exit 2
