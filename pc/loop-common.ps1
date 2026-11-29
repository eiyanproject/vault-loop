# Shared by pc\setup-plane.ps1 and pc\worker.ps1. Dot-source it:  . "$PSScriptRoot\loop-common.ps1"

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

# --- Plane API client ------------------------------------------------------------
# Set-PlaneClient once, then Invoke-Plane / Get-All. Plane limits each API token
# (API_KEY_RATE_LIMIT, 60/minute by default); on 429 Invoke-Plane waits as long as
# Plane says and retries.

function Set-PlaneClient([string]$BaseUrl, [string]$Workspace, [string]$Token) {
  $script:api = $BaseUrl.TrimEnd('/') + "/api/v1/workspaces/$Workspace"
  $script:headers = @{ 'X-Api-Key' = $Token; 'Accept' = 'application/json' }
}

function Invoke-Plane([string]$method, [string]$path, $body = $null, [int[]]$Allow = @()) {
  # -Allow: HTTP codes to hand back as @{ HttpAllowed = <code>; Body } instead of throwing (e.g. 409).
  $p = @{ Method = $method; Uri = "$api$path"; Headers = $headers; SkipHttpErrorCheck = $true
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
  $all = @(); $cursor = $null
  do {
    $q = '?per_page=1000' + ($(if ($cursor) { "&cursor=$cursor" } else { '' }))
    $r = Invoke-Plane GET "$path$q"
    if ($r.PSObject.Properties.Name -contains 'results') { $all += @($r.results) } else { $all += @($r) }
    $more = ($r.PSObject.Properties.Name -contains 'next_page_results') -and $r.next_page_results
    $cursor = if ($more) { $r.next_cursor } else { $null }
  } while ($cursor)
  return $all
}

