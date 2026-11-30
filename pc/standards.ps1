# The owner's standards vault (docs/superpowers/specs/2026-11-30-p5-builds-and-planner-design.md,
# section 5b): Requirements.md, Systems/<system>.md and every note tagged `checklist`.
# Dot-sourced by worker.ps1; the plan and coding steps mount the folder read-only at /standards.

# One requirement from Requirements.md: "### <ID> <Title>", then a line like
# "**Core** · applies: `all` · from #49", then the text up to the next ## or ### heading.
function Get-Requirement([string]$standardsDir, [string]$id) {
  $file = Join-Path $standardsDir 'Requirements.md'
  if (-not $id -or -not (Test-Path -LiteralPath $file)) { return $null }
  $lines = [System.IO.File]::ReadAllText($file) -split "`r?`n"
  for ($i = 0; $i -lt $lines.Count; $i++) {
    if ($lines[$i] -notmatch '^###\s+(\S+)\s+(.*?)\s*$' -or $Matches[1] -ne $id) { continue }
    $title = $Matches[2]
    $end = $i + 1
    while ($end -lt $lines.Count -and $lines[$end] -notmatch '^#{2,3}\s') { $end++ }
    $body = @($lines[($i + 1)..($end - 1)])
    $priority = ''; $applies = ''
    if ($body.Count -and $body[0] -match '^\*\*([^*]+)\*\*') {
      $priority = $Matches[1]
      if ($body[0] -match 'applies:\s*`([^`]*)`') { $applies = $Matches[1] }
      $body = @($body | Select-Object -Skip 1)
    }
    return [pscustomobject]@{ Id = $id; Title = $title; Priority = $priority; Applies = $applies; Text = (($body -join "`n").Trim()) }
  }
  return $null
}

# Relative paths (with /) of the notes whose frontmatter tags contain "checklist".
function Get-Checklists([string]$standardsDir) {
  if (-not $standardsDir -or -not (Test-Path -LiteralPath $standardsDir)) { return @() }
  $root = (Resolve-Path -LiteralPath $standardsDir).Path
  $found = foreach ($f in Get-ChildItem -LiteralPath $root -Recurse -File -Filter '*.md') {
    $text = [System.IO.File]::ReadAllText($f.FullName)
    if ($text -notmatch '(?s)\A---\r?\n(.*?)\r?\n---') { continue }
    # tags as inline list, scalar, or Obsidian's block list ("tags:" then "  - x")
    $tags = @(); $inBlock = $false
    foreach ($ln in ($Matches[1] -split "`r?`n")) {
      if ($inBlock) {
        if ($ln -match '^\s*-\s*(.*?)\s*$') { $tags += $Matches[1].Trim("'", '"'); continue }
        $inBlock = $false
      }
      if ($ln -match '^tags:\s*(.*?)\s*$') {
        $v = $Matches[1]
        if ($v -eq '') { $inBlock = $true }
        elseif ($v -match '^\[(.*)\]$') { $tags = @($Matches[1] -split ',' | ForEach-Object { $_.Trim().Trim("'", '"') }) }
        else { $tags = @($v -split ',' | ForEach-Object { $_.Trim().Trim("'", '"') }) }
        if (-not $inBlock) { break }
      }
    }
    if ($tags -contains 'checklist') { $f.FullName.Substring($root.Length).Replace([string][char]92, '/').TrimStart('/') }
  }
  return @($found | Sort-Object)
}

# IDs from a line "Requirements: A-01, B-02" in an item's description.
function Get-ItemRequirementIds([string]$descriptionText) {
  $ids = foreach ($ln in ("$descriptionText" -split "`r?`n")) {
    if ($ln -match '^\s*Requirements:\s*(.+?)\s*$') { $Matches[1] -split '[,\s]+' | Where-Object { $_ } }
  }
  return @($ids | Select-Object -Unique)
}

# The prompt section for a coding run. $system is the registry's System value.
function Get-StandardsPrompt([string]$standardsDir, [string[]]$ids, [string]$system) {
  $sb = [System.Text.StringBuilder]::new()
  [void]$sb.AppendLine('# Standards')
  [void]$sb.AppendLine()
  [void]$sb.AppendLine('The owner''s requirements vault is mounted read-only at /standards.')
  $reqs = @($ids | ForEach-Object { Get-Requirement $standardsDir $_ } | Where-Object { $_ })
  if ($reqs.Count) {
    [void]$sb.AppendLine(); [void]$sb.AppendLine('## Requirements this item must meet'); [void]$sb.AppendLine()
    foreach ($r in $reqs) {
      [void]$sb.AppendLine("### $($r.Id) $($r.Title)")
      [void]$sb.AppendLine("$($r.Priority) - applies: $($r.Applies)")
      [void]$sb.AppendLine($r.Text); [void]$sb.AppendLine()
    }
  }
  if ($system -and (Test-Path -LiteralPath (Join-Path $standardsDir "Systems/$system.md"))) {
    [void]$sb.AppendLine(); [void]$sb.AppendLine("This system's last graded check: /standards/Systems/$system.md")
  }
  $lists = @(Get-Checklists $standardsDir)
  if ($lists.Count) {
    [void]$sb.AppendLine(); [void]$sb.AppendLine('Checklists (read the ones that apply):')
    foreach ($l in $lists) { [void]$sb.AppendLine("- /standards/$l") }
  }
  [void]$sb.AppendLine()
  [void]$sb.AppendLine('Rules for the standards:')
  [void]$sb.AppendLine('- Meet this item''s requirements, and leave evidence in the repository (tests, scripts, docs) that they are met.')
  [void]$sb.AppendLine('- Do not make any other requirement worse.')
  [void]$sb.AppendLine('- When writing tests, use the test viewpoints in the checklists that apply.')
  [void]$sb.AppendLine('- End /job/result.md with a "Requirements" section: the IDs met, the IDs touched, and anything knowingly left undone, with why.')
  return $sb.ToString().TrimEnd()
}
