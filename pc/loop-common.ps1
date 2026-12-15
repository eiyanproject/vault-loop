# Shared by pc\setup-plane.ps1 and pc\worker.ps1. Dot-source it:  . "$PSScriptRoot\loop-common.ps1"

# The owner's answer, in one comment, to "which repo?" for a system with several:
# @{ Repo = 'owner/name' } when it names exactly one of $repos (full name, or the short
# name as a whole word), @{ Split = $true } when it says split, else $null. Naming one
# repo beats 'split', so "split - no, just catalog-api" picks catalog-api. The bot's own
# question quotes every repo and the word split, so callers must skip bot comments.
function Get-RepoAnswer([string]$text, [string[]]$repos) {
  if (-not $text) { return $null }
  $named = @($repos | Where-Object {
    $short = ($_ -split '/')[-1]
    $text -match "(?i)(?<![\w./-])($([regex]::Escape($_))|$([regex]::Escape($short)))(?![\w/-])"
  })
  if ($named.Count -eq 1) { return @{ Repo = "$($named[0])" } }
  if ($text -match '(?i)\bsplit\b') { return @{ Split = $true } }
  return $null
}

function Read-Registry([string]$path) {
  if (-not (Test-Path -LiteralPath $path)) { throw "registry not found: $path" }
  $lines = Get-Content -LiteralPath $path -Encoding utf8
  $start = [array]::FindIndex($lines, [Predicate[string]]{ param($l) $l -match '^##\s+For the loop\s*$' })
  if ($start -lt 0) { throw "no '## For the loop' section in $path" }
  $rows = @()
  $col = $null   # column name -> index, from the header row
  for ($i = $start + 1; $i -lt $lines.Count; $i++) {
    $l = $lines[$i].Trim()
    if ($l -match '^##\s') { break }
    if (-not $l.StartsWith('|')) {
      if ($col -and $l -ne '') { break }   # first text after the table ends it
      continue
    }
    $cells = @($l.Trim('|').Split('|') | ForEach-Object { $_.Trim() })
    if (-not $col) {
      # Columns are found by their header, so their order and extra columns don't matter.
      $col = @{}
      for ($c = 0; $c -lt $cells.Count; $c++) { $col[$cells[$c].ToLower()] = $c }
      foreach ($need in 'system', 'plane project') {
        if (-not $col.ContainsKey($need)) { throw "the '## For the loop' table has no '$need' column" }
      }
      continue
    }
    if ($l -match '^\|[\s:|-]+\|$') { continue }   # separator row
    $cell = { param($n) if ($col.ContainsKey($n) -and $col[$n] -lt $cells.Count) { ($cells[$col[$n]] -replace '`', '').Trim() } else { '' } }
    $system = & $cell 'system'
    $m = [regex]::Match($cells[$col['plane project']], '`([A-Za-z0-9]{1,12})`')
    if (-not $system -or -not $m.Success) {
      Write-Host "  skip  row without a Plane identifier: $l"
      continue
    }
    # The project's name: the Name column when there is one, else the system id.
    # Plane refuses these characters in a name (Project.FORBIDDEN_IDENTIFIER_CHARS_PATTERN,
    # 1.5.0), so they become spaces. Projects are matched by identifier, never by name.
    $want = & $cell 'name'
    if (-not $want) { $want = $system }
    $name = (($want -replace '[&+,:;$^}{*=?@#|''<>.()%!\-]', ' ') -replace '\s+', ' ').Trim()
    # Optional columns: Repo (backticked owner/name entries; "-" or "?" = none yet)
    # and Vault (the system's own vault folder name; "-" = none).
    $repos = @()
    if ($col.ContainsKey('repo') -and $col['repo'] -lt $cells.Count) {
      $repos = @([regex]::Matches($cells[$col['repo']], '`([\w.-]+/[\w.-]+)`') | ForEach-Object { $_.Groups[1].Value })
    }
    $vault = & $cell 'vault'
    if ($vault -eq '-') { $vault = '' }
    $rows += [pscustomobject]@{ System = $system; Wanted = $want; Name = $name; Identifier = $m.Groups[1].Value.ToUpper()
                                Repos = $repos; Vault = $vault }
  }
  if (-not $rows.Count) { throw "the '## For the loop' table in $path has no rows with a Plane identifier" }
  return $rows
}

# Appends one row to the "## For the loop" table. $row maps header names (System, Name,
# Plane project, Repo, Vault ...) to cell text; columns it doesn't name stay empty.
# Refuses a System already in the table. Keeps the file's line endings, no BOM.
function Add-RegistryRow([string]$path, [hashtable]$row) {
  if (-not (Test-Path -LiteralPath $path)) { throw "registry not found: $path" }
  $text = [System.IO.File]::ReadAllText($path)
  $nl = if ($text.Contains("`r`n")) { "`r`n" } else { "`n" }
  $lines = [System.Collections.Generic.List[string]]($text -split "`r?`n")
  $start = -1
  for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i] -match '^##\s+For the loop\s*$') { $start = $i; break } }
  if ($start -lt 0) { throw "no '## For the loop' section in $path" }
  $header = $null; $last = -1
  for ($i = $start + 1; $i -lt $lines.Count; $i++) {
    $l = $lines[$i].Trim()
    if ($l -match '^##\s') { break }
    if (-not $l.StartsWith('|')) { if ($header -and $l -ne '') { break }; continue }
    $cells = @($l.Trim('|').Split('|') | ForEach-Object { $_.Trim() })
    if (-not $header) { $header = $cells; $last = $i; continue }
    $last = $i
    if ($l -match '^\|[\s:|-]+\|$') { continue }
    $at = [array]::FindIndex([string[]]$header, [Predicate[string]]{ param($h) $h -ieq 'System' })
    if ($at -ge 0 -and $at -lt $cells.Count -and ($cells[$at] -replace '`', '').Trim() -ieq "$($row['System'])") {
      throw "the registry already has a row for $($row['System'])"
    }
  }
  if (-not $header) { throw "the '## For the loop' section in $path has no table" }
  $out = foreach ($h in $header) { $k = @($row.Keys | Where-Object { $_ -ieq $h })[0]; if ($k) { "$($row[$k])" } else { '' } }
  $lines.Insert($last + 1, '| ' + ($out -join ' | ') + ' |')
  $tmp = "$path.vault-loop.tmp"
  [System.IO.File]::WriteAllText($tmp, ($lines -join $nl), [System.Text.UTF8Encoding]::new($false))
  Move-Item -Force $tmp $path
}

# Sets one cell of the registry row whose Plane project identifier is $identifier
# (e.g. Repo -> "`o/name`"). Keeps the file's line endings, no BOM; false if no such row/column.
function Set-RegistryCell([string]$path, [string]$identifier, [string]$column, [string]$value) {
  if (-not (Test-Path -LiteralPath $path)) { throw "registry not found: $path" }
  $text = [System.IO.File]::ReadAllText($path)
  $nl = if ($text.Contains("`r`n")) { "`r`n" } else { "`n" }
  $lines = [System.Collections.Generic.List[string]]($text -split "`r?`n")
  $start = -1
  for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i] -match '^##\s+For the loop\s*$') { $start = $i; break } }
  if ($start -lt 0) { throw "no '## For the loop' section in $path" }
  $header = $null
  for ($i = $start + 1; $i -lt $lines.Count; $i++) {
    $l = $lines[$i].Trim()
    if ($l -match '^##\s') { break }
    if (-not $l.StartsWith('|')) { if ($header -and $l -ne '') { break }; continue }
    $cells = @($l.Trim('|').Split('|') | ForEach-Object { $_.Trim() })
    if (-not $header) { $header = $cells; continue }
    if ($l -match '^\|[\s:|-]+\|$') { continue }
    $pi = [array]::FindIndex([string[]]$header, [Predicate[string]]{ param($h) $h -ieq 'Plane project' })
    $ci = [array]::FindIndex([string[]]$header, [Predicate[string]]{ param($h) $h -ieq $column })
    if ($pi -lt 0 -or $ci -lt 0 -or $pi -ge $cells.Count -or $ci -ge $cells.Count) { continue }
    if (($cells[$pi] -replace '`', '').Trim() -ieq $identifier) {
      $cells[$ci] = $value
      $lines[$i] = '| ' + ($cells -join ' | ') + ' |'
      $tmp = "$path.vault-loop.tmp"
      [System.IO.File]::WriteAllText($tmp, ($lines -join $nl), [System.Text.UTF8Encoding]::new($false))
      Move-Item -Force $tmp $path
      return $true
    }
  }
  return $false
}

# --- Plane API client ------------------------------------------------------------
# Set-PlaneClient once, then Invoke-Plane / Get-All. Plane limits each API token
# (API_KEY_RATE_LIMIT, 60/minute by default); on 429 Invoke-Plane waits as long as
# Plane says and retries.

function Set-PlaneClient([string]$BaseUrl, [string]$Workspace, [string]$Token) {
  $script:apiRoot = $BaseUrl.TrimEnd('/') + '/api/v1'
  $script:api = "$script:apiRoot/workspaces/$Workspace"
  $script:headers = @{ 'X-Api-Key' = $Token; 'Accept' = 'application/json' }
  $script:planeMe = $null
  $script:planeReads = @{}
}

# Get-All remembers each list it read for this many seconds. One run read the same
# states, labels and issues several times over (Get-Builds, Get-ItemIndex, each item's
# own lookups), and Plane stores a log row for every API request: ~30,000 a day filled
# its disk (2026-12-15). Any write through Invoke-Plane forgets everything, so the bot
# always sees its own changes; the age limit bounds what a long run can miss from others.
# Comments are never cached: the owner's auto-merge comment is re-checked right before a
# merge, and that check must see a comment removed a moment ago.
$script:planeReadSeconds = 60

function Invoke-Plane([string]$method, [string]$path, $body = $null, [int[]]$Allow = @(), [string]$Root = $null) {
  # -Allow: HTTP codes to hand back as @{ HttpAllowed = <code>; Body } instead of throwing (e.g. 409).
  # -Root: the URL $path is under (default: the workspace's API).
  if ($method -ne 'GET') { $script:planeReads = @{} }
  $base = if ($Root) { $Root } else { $api }
  $p = @{ Method = $method; Uri = "$base$path"; Headers = $headers; SkipHttpErrorCheck = $true
          StatusCodeVariable = 'code'; ResponseHeadersVariable = 'rh' }
  if ($null -ne $body) { $p.Body = ($body | ConvertTo-Json -Depth 5); $p.ContentType = 'application/json' }
  # Plane limits each API token (API_KEY_RATE_LIMIT, 60/minute by default) and a
  # full setup needs more than that. On 429, wait as long as Plane says, then retry.
  for ($attempt = 1; ; $attempt++) {
    $r = Invoke-RestMethod @p
    if ($code -ne 429 -or $attempt -gt 10) { break }
    $wait = 60
    if ($rh -and $rh['Retry-After']) { [int]::TryParse(@($rh['Retry-After'])[0], [ref]$wait) | Out-Null }
    $wait = [Math]::Max(1, $wait)
    Write-Host "         (Plane's rate limit: waiting $wait s, then retrying)"
    Start-Sleep -Seconds $wait
  }
  if ($Allow -contains $code) { return [pscustomobject]@{ HttpAllowed = [int]$code; Body = $r } }
  if ($code -eq 401 -or $code -eq 403) { throw "Plane refused the token (HTTP $code) for $method $path" }
  if ($code -ge 400) {
    $detail = if ($r -is [string]) { $r } else { $r | ConvertTo-Json -Compress -Depth 5 }
    throw "Plane answered HTTP $code for $method ${path}: $detail"
  }
  return $r
}

function Get-All([string]$path) {
  if ($null -eq $script:planeReads) { $script:planeReads = @{} }
  $key = if ($path -match '/comments/$') { $null } else { "$api$path" }
  $hit = if ($key) { $script:planeReads[$key] }
  if ($hit -and ([DateTime]::UtcNow - $hit.At).TotalSeconds -lt $script:planeReadSeconds) { return $hit.Items }
  $all = @(); $cursor = $null
  do {
    $q = '?per_page=1000' + ($(if ($cursor) { "&cursor=$cursor" } else { '' }))
    $r = Invoke-Plane GET "$path$q"
    if ($r.PSObject.Properties.Name -contains 'results') { $all += @($r.results) } else { $all += @($r) }
    $more = ($r.PSObject.Properties.Name -contains 'next_page_results') -and $r.next_page_results
    $cursor = if ($more) { $r.next_cursor } else { $null }
  } while ($cursor)
  if ($key) { $script:planeReads[$key] = @{ At = [DateTime]::UtcNow; Items = $all } }
  return $all
}


# --- The loop's states and labels ---------------------------------------------------
# Names matter: n8n queues a coding job on exactly "Approved" and a merge job on
# exactly "Merge". Plane wants every state in a group; "Proposed" becomes each
# project's default.
$LoopStates = @(
  @{ name = 'Proposed';      group = 'backlog';   color = '#A3A3A3'; default = $true }
  @{ name = 'Approved';      group = 'unstarted'; color = '#3F76FF' }
  @{ name = 'Agent working'; group = 'started';   color = '#F59E0B' }
  @{ name = 'In review';     group = 'started';   color = '#8B5CF6' }
  @{ name = 'Merge';         group = 'started';   color = '#0EA5E9' }
  @{ name = 'Needs you';     group = 'started';   color = '#EF4444' }
  @{ name = 'Done';          group = 'completed'; color = '#16A34A' }
)
$LoopLabels = @(
  @{ name = 'change';     color = '#3F76FF' }
  @{ name = 'project';    color = '#16A34A' }
  @{ name = 'incident';   color = '#EF4444' }
  @{ name = 'small';      color = '#A3A3A3' }
  @{ name = 'build-plan'; color = '#0EA5E9' }
  @{ name = 'decision';   color = '#F59E0B' }
  @{ name = 'planner';    color = '#8B5CF6' }
  @{ name = 'release-gate'; color = '#64748B' }
)

# The token's own user (the worker's bot id): through Invoke-Plane's 429 wait, read once
# per Set-PlaneClient (a worker run) and cached.
function Get-Me() {
  if (-not $script:planeMe) { $script:planeMe = Invoke-Plane GET '/users/me/' -Root $apiRoot }
  return $script:planeMe
}

# --- The owner: items that wait on them are assigned to them ---------------------------
# Config "owner" is the owner's Plane display name (or email, or full name). An item the loop creates in,
# or moves to, one of $OwnerStates gets the owner as its assignee; the owner is made a
# project member first, as Plane assigns only members. No "owner" -> nobody is assigned.
# Assigning never stops the loop: a failure is logged and the item goes on unassigned.
$OwnerStates = @('Proposed', 'Needs you', 'In review')
function Get-OwnerAssignees([string]$projectId, [string]$stateName) {
  if ($stateName -notin $OwnerStates) { return $null }
  $want = if ($cfg -and $cfg.PSObject.Properties.Name -contains 'owner') { "$($cfg.owner)".Trim() } else { '' }
  if (-not $want -or -not $projectId) { return $null }
  try {
    if (-not $script:ownerId) {
      $m = @(Get-All '/members/') | ForEach-Object { if ($_.PSObject.Properties.Name -contains 'member' -and $_.member) { $_.member } else { $_ } } |
        Where-Object { "$($_.display_name)" -eq $want -or "$($_.email)" -eq $want -or "$($_.first_name) $($_.last_name)".Trim() -eq $want } | Select-Object -First 1
      if (-not $m) { throw "no workspace member is named $want" }
      $script:ownerId = "$($m.id)"
    }
    if (-not $script:ownerIn) { $script:ownerIn = @{} }
    if (-not $script:ownerIn[$projectId]) {
      if (-not (@(Get-All "/projects/$projectId/project-members/") | Where-Object { "$($_.id)" -eq $script:ownerId -or "$($_.member)" -eq $script:ownerId })) {
        Invoke-Plane POST "/projects/$projectId/project-members/" @{ member = $script:ownerId; role = 20 } | Out-Null
      }
      $script:ownerIn[$projectId] = $true
    }
    return ,@($script:ownerId)
  } catch {
    if (Get-Command Log -ErrorAction SilentlyContinue) { Log "  (could not assign the owner ${want}: $($_.Exception.Message))" }
    return $null
  }
}

# Makes sure one project has the loop's states and labels. Applies directly (no plan
# mode; setup-plane.ps1 is the plan-first path). Reuses Plane's own "Done", makes
# "Proposed" the default. Idempotent; returns what it created, e.g. 'state Approved'.
function Initialize-LoopProject([string]$projectId) {
  $made = @()
  $states = @(Get-All "/projects/$projectId/states/")
  foreach ($s in $LoopStates) {
    $have = $states | Where-Object { $_.name -ieq $s.name } | Select-Object -First 1
    if ($have) {
      if ($s.default -and -not $have.default) {
        Invoke-Plane PATCH "/projects/$projectId/states/$($have.id)/" @{ default = $true } | Out-Null
        $made += "state $($s.name) (default)"
      }
    } else {
      $body = @{ name = $s.name; group = $s.group; color = $s.color }
      if ($s.default) { $body.default = $true }
      Invoke-Plane POST "/projects/$projectId/states/" $body | Out-Null
      $made += "state $($s.name)"
    }
  }
  $labels = @(Get-All "/projects/$projectId/labels/")
  foreach ($l in $LoopLabels) {
    if (-not ($labels | Where-Object { $_.name -ieq $l.name })) {
      Invoke-Plane POST "/projects/$projectId/labels/" @{ name = $l.name; color = $l.color } | Out-Null
      $made += "label $($l.name)"
    }
  }
  return $made
}
