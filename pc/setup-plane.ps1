<#
.SYNOPSIS
  Creates the loop's Plane projects, states and labels from the registry table.

.DESCRIPTION
  Reads the "## For the loop" table in the inbox vault's registry note (one row
  per system: System | Repo | Plane project) and makes sure each row has a Plane
  project with the loop's seven states and four labels (docs/PHASE1.md).

  Prints the plan and changes nothing unless -Apply is given. Safe to re-run: it
  only adds what is missing. It never deletes or renames a project, state or
  label; Plane's own default states are listed as "extra" and left alone.

  The API token is read from $env:PLANE_API_TOKEN, or asked for at a hidden
  prompt. It is never printed. Create it in Plane under Profile settings ->
  API tokens, and delete it afterwards if you like.

.EXAMPLE
  pwsh -File pc\setup-plane.ps1 -Registry "<vault>\Systems.md" -BaseUrl http://<plane-ip> -Workspace <slug>
  pwsh -File pc\setup-plane.ps1 -Registry "<vault>\Systems.md" -BaseUrl http://<plane-ip> -Workspace <slug> -Apply
#>
param(
  [Parameter(Mandatory)] [string]$Registry,
  [Parameter(Mandatory)] [string]$BaseUrl,
  [Parameter(Mandatory)] [string]$Workspace,
  # A workspace member (email or display name) to add to every project as a
  # project Member, e.g. the agent's bot account. Plane only lets project
  # members create work items there.
  [string]$Member,
  [switch]$Apply
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'loop-common.ps1')

# The loop's states. Names matter: n8n queues a coding job on exactly "Approved"
# and a merge job on exactly "Merge".
# Plane wants every state in a group; "Proposed" becomes each project's default.
$States = @(
  @{ name = 'Proposed';      group = 'backlog';   color = '#A3A3A3'; default = $true }
  @{ name = 'Approved';      group = 'unstarted'; color = '#3F76FF' }
  @{ name = 'Agent working'; group = 'started';   color = '#F59E0B' }
  @{ name = 'In review';     group = 'started';   color = '#8B5CF6' }
  @{ name = 'Merge';         group = 'started';   color = '#0EA5E9' }
  @{ name = 'Needs you';     group = 'started';   color = '#EF4444' }
  @{ name = 'Done';          group = 'completed'; color = '#16A34A' }
)
$Labels = @(
  @{ name = 'change';   color = '#3F76FF' }
  @{ name = 'project';  color = '#16A34A' }
  @{ name = 'incident'; color = '#EF4444' }
  @{ name = 'small';    color = '#A3A3A3' }
)

$token = $env:PLANE_API_TOKEN
if (-not $token) {
  $sec = Read-Host -AsSecureString 'Plane API token (input hidden)'
  $token = [System.Net.NetworkCredential]::new('', $sec).Password
}
if (-not $token) { throw 'no API token: set PLANE_API_TOKEN or type it at the prompt' }

Set-PlaneClient $BaseUrl $Workspace $token

$rows = Read-Registry $Registry
Write-Host ("Plane {0}  workspace {1}  {2}" -f $BaseUrl, $Workspace, $(if ($Apply) { 'APPLY' } else { 'plan only' }))
Write-Host ("Registry: {0} system(s)" -f $rows.Count)

$projects = Get-All '/projects/'
$changes = 0

$memberUser = $null
if ($Member) {
  $memberUser = Get-All '/members/' | Where-Object { $_.email -ieq $Member -or $_.display_name -ieq $Member } | Select-Object -First 1
  if (-not $memberUser) { throw "no workspace member '$Member' (email or display name) in workspace $Workspace - invite it to the workspace first" }
  Write-Host ("Member to add to every project: {0}" -f $memberUser.display_name)
}

foreach ($row in $rows) {
  $proj = $projects | Where-Object { $_.identifier -eq $row.Identifier } | Select-Object -First 1
  Write-Host ""
  if ($proj) {
    # Never renames: a different name is reported, for you to change in Plane if you want.
    $diff = if ($proj.name -ine $row.Name) { "  (named '$($proj.name)', registry says '$($row.Name)' - rename it in Plane if you like)" } else { '' }
    Write-Host ("{0,-6} {1}: project exists{2}" -f $row.Identifier, $row.System, $diff)
  } else {
    $changes++
    $as = if ($row.Name -cne $row.Wanted) { " '$($row.Name)' (Plane allows no special characters)" } else { " '$($row.Name)'" }
    Write-Host ("{0,-6} {1}: create project{2}" -f $row.Identifier, $row.System, $as)
    if ($Apply) {
      $proj = Invoke-Plane POST '/projects/' @{ name = $row.Name; identifier = $row.Identifier }
    }
  }

  # A project that does not exist yet (plan mode) has Plane's defaults once created,
  # which include "Done" (completed). Show the plan against those.
  $existingStates = if ($proj) { @(Get-All "/projects/$($proj.id)/states/") } else {
    @([pscustomobject]@{ name = 'Done'; group = 'completed'; default = $false })
  }
  foreach ($s in $States) {
    $have = $existingStates | Where-Object { $_.name -ieq $s.name } | Select-Object -First 1
    if ($have) {
      $note = if ($have.group -ne $s.group) { "  (group is '$($have.group)', expected '$($s.group)' - left as is)" } else { '' }
      if ($s.default -and -not $have.default) {
        $changes++
        Write-Host ("         state {0,-14} make default{1}" -f $s.name, $note)
        if ($Apply) { Invoke-Plane PATCH "/projects/$($proj.id)/states/$($have.id)/" @{ default = $true } | Out-Null }
      } else {
        Write-Host ("         state {0,-14} ok{1}" -f $s.name, $note)
      }
    } else {
      $changes++
      Write-Host ("         state {0,-14} create ({1}{2})" -f $s.name, $s.group, $(if ($s.default) { ', default' } else { '' }))
      if ($Apply) {
        $body = @{ name = $s.name; group = $s.group; color = $s.color }
        if ($s.default) { $body.default = $true }
        Invoke-Plane POST "/projects/$($proj.id)/states/" $body | Out-Null
      }
    }
  }
  $ours = $States | ForEach-Object { $_.name }
  foreach ($x in $existingStates | Where-Object { $ours -notcontains $_.name }) {
    if ($proj) { Write-Host ("         state {0,-14} extra (Plane default), left alone" -f $x.name) }
  }

  $existingLabels = if ($proj) { @(Get-All "/projects/$($proj.id)/labels/") } else { @() }
  foreach ($lab in $Labels) {
    if ($existingLabels | Where-Object { $_.name -ieq $lab.name }) {
      Write-Host ("         label {0,-14} ok" -f $lab.name)
    } else {
      $changes++
      Write-Host ("         label {0,-14} create" -f $lab.name)
      if ($Apply) { Invoke-Plane POST "/projects/$($proj.id)/labels/" @{ name = $lab.name; color = $lab.color } | Out-Null }
    }
  }

  if ($memberUser) {
    $members = if ($proj) { @(Get-All "/projects/$($proj.id)/project-members/") } else { @() }
    if ($members | Where-Object { $_.id -eq $memberUser.id }) {
      Write-Host ("         member {0,-13} ok" -f $memberUser.display_name)
    } else {
      $changes++
      Write-Host ("         member {0,-13} add (role Member)" -f $memberUser.display_name)
      # role 15 = Member in Plane (20 Admin, 5 Guest)
      if ($Apply) { Invoke-Plane POST "/projects/$($proj.id)/project-members/" @{ member = $memberUser.id; role = 15 } | Out-Null }
    }
  }
}

Write-Host ""
if ($changes -eq 0) {
  Write-Host 'Nothing to do: every system has its project, states and labels.'
} elseif ($Apply) {
  Write-Host "Done: $changes change(s) made. Run again without -Apply to check."
} else {
  Write-Host "$changes change(s) to make. Re-run with -Apply to make them."
}
