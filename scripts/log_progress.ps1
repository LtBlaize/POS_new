<#
.SYNOPSIS
  Adds one row to the PROGRESS LOG in FLUXPOINT_ROADMAP.md and refreshes the
  "Last updated" line (and optionally the "Next up" line).

.DESCRIPTION
  Run this after every major code or database change. Claude gives you the
  ready-to-run command with the evidence filled in; you paste it into
  PowerShell from the repo root.

  - Preserves the file's UTF-8 encoding (BOM or no BOM) and line endings.
  - Replaces any '|' in the text with '/' so the table does not break.
  - Does NOT commit unless you pass -Commit. Without it, include the roadmap
    in the same commit as the fix.
  - Use -DryRun to see the row without writing anything.

  If Windows says the script "is not digitally signed", run it like this
  (affects only that one run):
    powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\log_progress.ps1 -Task ... -Status ... -Result ...

.EXAMPLE
  .\scripts\log_progress.ps1 -Task "1.1 Registration RPC (FP-047)" -Status PARTIAL `
    -Result "register_business live (anon false); open insert policies still true" `
    -Next "Drop businesses_insert and configs_insert after one signup test"

.PARAMETER File
  Path to the roadmap. Default: docs\FLUXPOINT_ROADMAP.md, else
  FLUXPOINT_ROADMAP.md, in the parent folder of this script (the repo root when
  the script lives in scripts\).
#>
param(
  [Parameter(Mandatory = $true)][string]$Task,
  [Parameter(Mandatory = $true)][string]$Status,
  [Parameter(Mandatory = $true)][string]$Result,
  [string]$Next,
  [string]$Date = (Get-Date -Format 'yyyy-MM-dd'),
  [string]$File,
  [switch]$Commit,
  [switch]$DryRun
)

$ErrorActionPreference = 'Stop'

function Clean([string]$s) {
  return (($s -replace '[\r\n]+', ' ') -replace '\|', '/').Trim()
}

if (-not $File) {
  # Default: <repo>\docs\FLUXPOINT_ROADMAP.md, else <repo>\FLUXPOINT_ROADMAP.md
  $root = Split-Path -Parent $PSScriptRoot
  $candidates = @(
    (Join-Path (Join-Path $root 'docs') 'FLUXPOINT_ROADMAP.md'),
    (Join-Path $root 'FLUXPOINT_ROADMAP.md')
  )
  foreach ($c in $candidates) {
    if (Test-Path -LiteralPath $c) { $File = $c; break }
  }
  if (-not $File) { $File = $candidates[0] }
}
if (-not (Test-Path -LiteralPath $File)) {
  throw "Roadmap not found: $File  (put the script in <repo>\scripts, or pass -File with the full path)"
}
$File = (Resolve-Path -LiteralPath $File).Path

# Read raw so encoding and line endings survive the round trip.
$bytes  = [System.IO.File]::ReadAllBytes($File)
$hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
$utf8   = New-Object System.Text.UTF8Encoding($hasBom)
$text   = $utf8.GetString($bytes)
if ($hasBom -and $text.Length -gt 0 -and $text[0] -eq [char]0xFEFF) { $text = $text.Substring(1) }

$nl = "`n"
if ($text.Contains("`r`n")) { $nl = "`r`n" }

$lines = New-Object System.Collections.Generic.List[string]
foreach ($l in ($text -split "\r?\n")) { $lines.Add($l) }

$taskC   = Clean $Task
$statusC = (Clean $Status).ToUpper()
$resultC = Clean $Result
$row     = "| $taskC | **$statusC** | $Date | $resultC |"

# 1) Append the row at the end of the progress table.
$header = -1
for ($i = 0; $i -lt $lines.Count; $i++) {
  if ($lines[$i] -match '^\|\s*Task\s*\|\s*Status\s*\|\s*Date\s*\|') { $header = $i; break }
}
if ($header -lt 0) { throw "Progress table header not found (expected '| Task | Status | Date | Result / evidence |')." }

$end = $header + 1
while ($end -lt $lines.Count -and $lines[$end].StartsWith('|')) { $end++ }
$lines.Insert($end, $row)

# 2) Refresh "Last updated".
$short = $taskC
if ($short.Length -gt 60) { $short = $short.Substring(0, 57) + '...' }
$lu = -1
for ($i = 0; $i -lt $lines.Count; $i++) {
  if ($lines[$i] -match '^\*\*Last updated:\*\*') { $lu = $i; break }
}
if ($lu -ge 0) {
  $lines[$lu] = "**Last updated:** $Date ($short, $statusC)"
} else {
  Write-Warning "No '**Last updated:**' line found; skipped."
}

# 3) Optional "Next up" line.
if ($Next) {
  $nextC = Clean $Next
  $nx = -1
  for ($i = 0; $i -lt $lines.Count; $i++) {
    if ($lines[$i] -match '^\*\*Next up:\*\*') { $nx = $i; break }
  }
  if ($nx -ge 0) {
    $lines[$nx] = "**Next up:** $nextC"
  } elseif ($lu -ge 0) {
    $lines.Insert($lu + 1, '')
    $lines.Insert($lu + 2, "**Next up:** $nextC")
  }
}

if ($DryRun) {
  Write-Host "DRY RUN - nothing written. Row would be:"
  Write-Host $row
  return
}

[System.IO.File]::WriteAllText($File, ($lines -join $nl), $utf8)
Write-Host "Logged in $File"
Write-Host $row

if ($Commit) {
  $root = Split-Path -Parent $File
  Push-Location $root
  try {
    git add -- $File
    git commit -m "Roadmap log: $taskC - $statusC" -- $File
  } finally {
    Pop-Location
  }
}
