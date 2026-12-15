# Tests for pc\new-vault.ps1 and pc\check-pc.ps1. Uses a temp folder only.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("vault-loop-test-" + [guid]::NewGuid())
$pass = 0; $fail = 0
function Check([string]$name, [bool]$cond) {
  if ($cond) { Write-Host "PASS  $name"; $script:pass++ } else { Write-Host "FAIL  $name" -ForegroundColor Red; $script:fail++ }
}
try {
  & pwsh -NoProfile -File (Join-Path $root 'pc\new-vault.ps1') -Path $tmp | Out-Null
  foreach ($f in 'Inbox','Idea','Project','Incident','Task','Learned','Systems','Templates','_agent') {
    Check "creates $f" (Test-Path (Join-Path $tmp $f))
  }
  $bytes = [System.IO.File]::ReadAllBytes((Join-Path $tmp '.stignore'))
  Check ".stignore has no BOM" (-not ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB))
  Check ".stignore includes the shared list" ((Get-Content (Join-Path $tmp '.stignore') -Raw) -match '^#include \.stignore-shared')
  Check ".stignore-shared has LF endings" (-not ((Get-Content (Join-Path $tmp '.stignore-shared') -Raw) -match "`r"))

  Set-Content -Path (Join-Path $tmp 'Inbox\README.md') -Value 'mine'
  $out = & pwsh -NoProfile -File (Join-Path $root 'pc\new-vault.ps1') -Path $tmp
  Check "second run creates nothing" (($out -join "`n") -match 'Nothing to do')
  Check "never overwrites a file" ((Get-Content (Join-Path $tmp 'Inbox\README.md') -Raw).Trim() -eq 'mine')

  $out = & pwsh -NoProfile -File (Join-Path $root 'pc\check-pc.ps1') -Vault $tmp
  Check "check-pc sees the test vault" (($out -join "`n") -match 'OK\s+Vault')
  $out = & pwsh -NoProfile -File (Join-Path $root 'pc\check-pc.ps1') -Vault (Join-Path $tmp 'nope')
  Check "check-pc reports a missing vault" (($out -join "`n") -match 'MISSING\s+Vault')
  Check "check-pc exit code counts missing items" ($LASTEXITCODE -ge 1)
} finally {
  Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

# --- pc\setup-plane.ps1, against test\fake-plane.py (needs python on PATH) ---
$py = Get-Command python -ErrorAction SilentlyContinue
if (-not $py) {
  Write-Host "SKIP  setup-plane: python not found"
} else {
  $dir = Join-Path ([System.IO.Path]::GetTempPath()) ("vault-loop-plane-" + [guid]::NewGuid())
  New-Item -ItemType Directory -Path $dir | Out-Null
  $token = 'tk-test-' + [guid]::NewGuid().ToString('N')
  $portFile = Join-Path $dir 'port.txt'
  $srv = Start-Process -FilePath $py.Source -ArgumentList '-I', (Join-Path $root 'test\fake-plane.py'), $token `
           -RedirectStandardOutput $portFile -PassThru -WindowStyle Hidden
  try {
    for ($i = 0; $i -lt 50 -and -not ((Test-Path $portFile) -and (Get-Content $portFile -Raw)); $i++) { Start-Sleep -Milliseconds 100 }
    $base = "http://127.0.0.1:$((Get-Content $portFile -Raw).Trim())"
    $reg = Join-Path $dir 'Systems.md'
    Set-Content -Path $reg -Encoding utf8 -Value @'
# Systems

## For the loop

| System | Name | Repo | Plane project |
|---|---|---|---|
| alpha | Alpha Service | `o/alpha` | `ALP` (to create) |
| beta-two | | - (planned) | `BET` |
| nolabel | No Label | ? | ? |

Text after the table.

## Something else

| gamma | `o/gamma` | `GAM` |
'@
    $run = {
      param([switch]$Apply, [string]$Tok = $token)
      $env:PLANE_API_TOKEN = $Tok
      $a = @('-NoProfile', '-File', (Join-Path $root 'pc\setup-plane.ps1'), '-Registry', $reg, '-BaseUrl', $base, '-Workspace', 'ws')
      if ($Apply) { $a += '-Apply' }
      $o = & pwsh @a 2>&1 | Out-String
      Remove-Item Env:\PLANE_API_TOKEN
      return $o
    }
    $writes = { (Invoke-RestMethod "$base/_count").writes }

    $out = & $run
    Check "plan lists both projects to create" (([regex]::Matches($out, 'create project')).Count -eq 2)
    Check "plan reuses Plane's own Done state" ($out -notmatch 'state Done\s+create')
    # per project: create it, 6 states (Done is Plane's own), 8 labels
    Check "setup-plane: plan counts 3 more changes per project" ($out -match '30 change\(s\) to make')
    Check "plan skips a row without an identifier" ($out -match 'skip\s+row without a Plane identifier')
    Check "plan ignores tables outside its section" ($out -notmatch 'GAM')
    Check "plan makes no writes" ((& $writes) -eq 0)
    Check "token is never printed" ($out -notmatch [regex]::Escape($token))

    $out = & $run -Apply
    $store = Invoke-RestMethod "$base/_dump"
    Check "apply creates exactly the two projects" ((@($store.projects | ForEach-Object identifier) -join ',') -eq 'ALP,BET')
    Check "a hyphen in a system name becomes a space" ((@($store.projects | Where-Object identifier -eq 'BET')[0].name) -eq 'beta two')
    Check "the Name column names the project" ((@($store.projects | Where-Object identifier -eq 'ALP')[0].name) -eq 'Alpha Service')
    Check "apply says when it had to change a name" ($out -match "create project 'beta two' \(Plane allows no special characters\)")
    foreach ($p in $store.projects) {
      $names = @($p.states | ForEach-Object name)
      Check "$($p.identifier) has all seven loop states" (@('Proposed','Approved','Agent working','In review','Merge','Needs you','Done' | Where-Object { $names -notcontains $_ }).Count -eq 0)
      Check "$($p.identifier) has one Done" (@($names | Where-Object { $_ -eq 'Done' }).Count -eq 1)
      $defaults = @($p.states | Where-Object default)
      Check "$($p.identifier) default state is Proposed, only" ($defaults.Count -eq 1 -and $defaults[0].name -eq 'Proposed')
      Check "$($p.identifier) has the eight labels" ((@($p.labels | ForEach-Object name | Sort-Object) -join ',') -eq 'build-plan,change,decision,incident,planner,project,release-gate,small')
      Check "setup-plane: build-plan, decision, planner labels exist after -Apply ($($p.identifier))" ((@('build-plan','decision','planner') | Where-Object { @($p.labels | ForEach-Object name) -notcontains $_ }).Count -eq 0)
      Check "$($p.identifier) keeps Plane's extra states" ($names -contains 'Backlog')
    }

    $before = & $writes
    $out = & $run
    Check "second plan has nothing to do" ($out -match 'Nothing to do')
    $out = & $run -Apply
    Check "second apply writes nothing" ((& $writes) -eq $before)

    # Initialize-LoopProject / Get-Me (the worker's own new projects)
    . (Join-Path $root 'pc\loop-common.ps1')
    Set-PlaneClient $base 'ws' $token
    Check "Get-Me returns the token's user" ((Get-Me).id -eq 'u-bot')

    # Get-RepoAnswer: the owner's reply to "which repo?"
    $rs = @('eiyanproject/catalog-api', 'eiyanproject/catalog-ui')
    Check "repo answer: short name picks it" ((Get-RepoAnswer 'do it in catalog-ui please' $rs).Repo -eq 'eiyanproject/catalog-ui')
    Check "repo answer: full name picks it" ((Get-RepoAnswer 'eiyanproject/catalog-api' $rs).Repo -eq 'eiyanproject/catalog-api')
    Check "repo answer: 'Split the item per repo.' splits" ((Get-RepoAnswer 'Split the item per repo.' $rs).Split)
    Check "repo answer: one named repo beats split" ((Get-RepoAnswer 'no split, just catalog-api' $rs).Repo -eq 'eiyanproject/catalog-api')
    Check "repo answer: both named, no split: no answer" ($null -eq (Get-RepoAnswer 'catalog-api and catalog-ui' $rs))
    Check "repo answer: both named with split: split" ((Get-RepoAnswer 'split: catalog-api and catalog-ui' $rs).Split)
    Check "repo answer: unrelated text: no answer" ($null -eq (Get-RepoAnswer 'the github token should live in the command center' $rs))
    Check "repo answer: a longer name is not the short one" ($null -eq (Get-RepoAnswer 'see catalog-api-v2' $rs))
    Check "repo answer: 'splitting' is not split" ($null -eq (Get-RepoAnswer 'stop splitting hairs' $rs))
    $r0 = (Invoke-RestMethod "$base/_count").requests
    $null = Get-Me; $null = Get-Me
    Check "Get-Me: cached for the run (no second request)" (((Invoke-RestMethod "$base/_count").requests - $r0) -eq 0)
    $r0 = (Invoke-RestMethod "$base/_count").requests
    $l1 = @(Get-All '/projects/'); $l2 = @(Get-All '/projects/')
    Check "Get-All: a repeat read within a minute sends no request" (((Invoke-RestMethod "$base/_count").requests - $r0) -eq 1 -and $l1.Count -eq $l2.Count)
    $null = Invoke-Plane POST '/projects/' @{ name = 'Cache Buster'; identifier = 'CBX' }
    $r0 = (Invoke-RestMethod "$base/_count").requests
    $l3 = @(Get-All '/projects/')
    Check "Get-All: a write forgets the cache, so the bot sees its own change" (((Invoke-RestMethod "$base/_count").requests - $r0) -eq 1 -and $l3.Count -eq $l1.Count + 1)
    $script:planeReadSeconds = 0
    $r0 = (Invoke-RestMethod "$base/_count").requests
    $null = Get-All '/projects/'
    Check "Get-All: an expired entry is read again" (((Invoke-RestMethod "$base/_count").requests - $r0) -eq 1)
    $script:planeReadSeconds = 60
    $np = Invoke-Plane POST '/projects/' @{ name = 'Fresh One'; identifier = 'FRS' }
    $made = @(Initialize-LoopProject $np.id)
    Check "Initialize-LoopProject: first call creates states and labels" ($made.Count -eq 14)
    $fs = Invoke-RestMethod "$base/_dump"
    $fp = @($fs.projects | Where-Object identifier -eq 'FRS')[0]
    Check "Initialize-LoopProject: Proposed is the only default, one Done" (@($fp.states | Where-Object default).Count -eq 1 -and @($fp.states | Where-Object default)[0].name -eq 'Proposed' -and @($fp.states | Where-Object name -eq 'Done').Count -eq 1)
    $before = & $writes
    $again = @(Initialize-LoopProject $np.id)
    Check "Initialize-LoopProject: second call creates nothing" ($again.Count -eq 0 -and (& $writes) -eq $before)

    # fake Plane: modules, module issues, comment authors, dates and labels on PATCH
    Invoke-Plane POST "/projects/$($np.id)/project-members/" @{ member = 'u-bot'; role = 15 } | Out-Null
    $iss = Invoke-Plane POST "/projects/$($np.id)/issues/" @{ name = 'x' }
    $mod = Invoke-Plane POST "/projects/$($np.id)/modules/" @{ name = 'Build 1' }
    Invoke-Plane POST "/projects/$($np.id)/modules/$($mod.id)/module-issues/" @{ issues = @($iss.id) } | Out-Null
    Check "fake Plane: module lists its issues" (@(Get-All "/projects/$($np.id)/modules/$($mod.id)/module-issues/").Count -eq 1 -and @(Get-All "/projects/$($np.id)/modules/").Count -eq 1)
    Invoke-Plane POST "/projects/$($np.id)/issues/$($iss.id)/comments/" @{ comment_html = '<p>hi</p>' } | Out-Null
    Invoke-RestMethod -Method Post -Uri "$base/_comment" -ContentType 'application/json' -Body (@{ project = $np.id; issue = $iss.id; comment_html = '<p>yo</p>'; created_by = 'u-owner' } | ConvertTo-Json) | Out-Null
    $cm = @(Get-All "/projects/$($np.id)/issues/$($iss.id)/comments/")
    Check "fake Plane: comments carry their author" ($cm.Count -eq 2 -and $cm[0].created_by -eq 'u-bot' -and $cm[1].created_by -eq 'u-owner')
    $pt = Invoke-Plane PATCH "/projects/$($np.id)/issues/$($iss.id)/" @{ start_date = '2026-12-01'; target_date = '2026-12-05'; labels = @('l1') }
    Check "fake Plane: PATCH takes dates and labels" ($pt.start_date -eq '2026-12-01' -and $pt.target_date -eq '2026-12-05' -and $pt.labels -contains 'l1')

    # A project that already exists under another name is reported, never renamed.
    $h = @{ 'X-Api-Key' = $token }
    Invoke-RestMethod -Method Post -Uri "$base/api/v1/workspaces/ws/projects/" -Headers $h -ContentType 'application/json' -Body '{"name":"Old Name","identifier":"OLD"}' | Out-Null
    $lines = [System.Collections.Generic.List[string]](Get-Content $reg)
    $at = $lines.FindIndex([Predicate[string]]{ param($l) $l -like '| nolabel*' })
    $lines.Insert($at + 1, '| omega | Omega Tool | - | `OLD` |')
    Set-Content -Path $reg -Encoding utf8 -Value $lines
    $before = & $writes
    $out = & $run -Apply
    Check "an existing name that differs is reported" ($out -match "named 'Old Name', registry says 'Omega Tool'")
    Check "and the project is not renamed" ((@((Invoke-RestMethod "$base/_dump").projects | Where-Object identifier -eq 'OLD')[0].name) -eq 'Old Name')

    $out = & $run -Tok 'wrong-token'
    Check "a wrong token is reported" ($out -match 'refused the token \(HTTP 401\)')

    # A second fake that allows only 10 requests a second, like Plane's per-token limit.
    $portFile2 = Join-Path $dir 'port2.txt'
    $srv2 = Start-Process -FilePath $py.Source -ArgumentList '-I', (Join-Path $root 'test\fake-plane.py'), $token, '10', '1' `
              -RedirectStandardOutput $portFile2 -PassThru -WindowStyle Hidden
    try {
      for ($i = 0; $i -lt 50 -and -not ((Test-Path $portFile2) -and (Get-Content $portFile2 -Raw)); $i++) { Start-Sleep -Milliseconds 100 }
      $base = "http://127.0.0.1:$((Get-Content $portFile2 -Raw).Trim())"
      $out = & $run -Apply
      $c = Invoke-RestMethod "$base/_count"
      $store = Invoke-RestMethod "$base/_dump"
      Check "rate limit: Plane said 429 at least once" ($c.limited -ge 1)
      Check "rate limit: the script waited and said so" ($out -match "rate limit: waiting 1 s")
      Check "rate limit: setup still finished" ($out -match 'Done: \d+ change\(s\) made' -and @($store.projects).Count -eq 3)
      Check "rate limit: every project got its labels" (@($store.projects | Where-Object { @($_.labels).Count -ne 8 }).Count -eq 0)
      # Get-Me goes through the same 429 wait: use up this second's 10 requests, then ask.
      Set-PlaneClient $base 'ws' $token
      $lim0 = (Invoke-RestMethod "$base/_count").limited
      1..12 | ForEach-Object { Invoke-RestMethod "$base/api/v1/workspaces/ws/projects/" -Headers @{ 'X-Api-Key' = $token } -SkipHttpErrorCheck | Out-Null }
      $me = try { (Get-Me).id } catch { "error: $($_.Exception.Message)" }
      Check "rate limit: Get-Me waits on 429 and retries" ($me -eq 'u-bot' -and (Invoke-RestMethod "$base/_count").limited -gt $lim0 + 2)
    } finally {
      Stop-Process -Id $srv2.Id -Force -ErrorAction SilentlyContinue
    }
  } finally {
    Stop-Process -Id $srv.Id -Force -ErrorAction SilentlyContinue
    Remove-Item -Recurse -Force $dir -ErrorAction SilentlyContinue
  }
}
Write-Host "pc: $pass passed, $fail failed"
exit $fail
