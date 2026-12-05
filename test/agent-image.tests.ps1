# Checks the real vault-loop-agent image keeps the exit codes the worker's step
# scripts return. The other suites use test/fake-docker.ps1, which never runs bash,
# so they can't catch a shell that changes exit codes (a login shell did: its
# ~/.bash_logout turned every `exit N` under `set -e` into 1).
#
#   pwsh -File test/agent-image.tests.ps1
#
# Needs Docker and the image (docker build -t vault-loop-agent agent). Without them
# it says SKIP and exits 0. Runs no Claude, needs no token, touches nothing.
$ErrorActionPreference = 'Stop'
$image = 'vault-loop-agent'
$fails = 0
function Check([string]$name, [bool]$ok) {
  if ($ok) { Write-Host "ok   $name" } else { Write-Host "FAIL $name"; $script:fails++ }
}

$docker = Get-Command docker -ErrorAction SilentlyContinue
if (-not $docker) { Write-Host 'SKIP: docker is not on PATH'; exit 0 }
& docker image inspect $image *> $null
if ($LASTEXITCODE -ne 0) { Write-Host "SKIP: no $image image (docker build -t $image agent)"; exit 0 }

# The shell the worker starts each step with, read from Invoke-Agent itself.
$src = Get-Content -Raw (Join-Path $PSScriptRoot '..\pc\worker.ps1')
$m = [regex]::Match($src, '\$a \+= @\(\$image, (''[^'']+''(?:, ''[^'']+'')*), \(\$script')
Check 'found the step shell in pc/worker.ps1' $m.Success
if (-not $m.Success) { exit 1 }
$shell = @([regex]::Matches($m.Groups[1].Value, "'([^']+)'") | ForEach-Object { $_.Groups[1].Value })
Write-Host "step shell: $($shell -join ' ')"

# Shaped like the step scripts: `set -e`, an explicit exit, here-string line breaks.
$cases = [ordered]@{
  'set -e, exit 0 (update-fetch merged cleanly)' = @("set -e`necho merged`nexit 0", 0)
  'set -e, exit 3 (publish: no commits)'         = @("set -e`n[ 0 -gt 0 ] || exit 3", 3)
  'set -e, exit 5 inside if (merge: conflicts)'  = @("set -e`nif [ a = a ]; then echo conflicts; exit 5; fi", 5)
  'set -e, exit 8 (merge: checks running)'       = @("set -e`necho running; exit 8", 8)
  'set -e, exit 10 (update-fetch: conflicts)'    = @("set -e`nexit 10", 10)
  'set -e, falls off the end'                    = @("set -e`necho done", 0)
  'set -e, a failing command'                    = @("set -e`nfalse`necho never", 1)
}
foreach ($k in $cases.Keys) {
  $script, $want = $cases[$k]
  $out = & docker run --rm $image @shell $script 2>&1 | Out-String
  $code = $LASTEXITCODE
  Check "$k -> $want (got $code)" ($code -eq $want)
}

# The tools the steps call must resolve in that shell.
$out = & docker run --rm $image @shell 'command -v claude gh git jq pwsh' 2>&1 | Out-String
Check "claude, gh, git, jq and pwsh are on PATH (got: $(($out.Trim() -split "`n").Count) of 5)" ($LASTEXITCODE -eq 0)

if ($fails) { Write-Host "`n$fails failed"; exit 1 }
Write-Host "`nall passed"
