param(
  [string]$BackupDir = (Join-Path $env:USERPROFILE "fp_backups"),
  [int]$Keep = 14,
  [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot)
)
# Native commands write progress to stderr; do not let that abort the script.
$ErrorActionPreference = "Continue"
New-Item -ItemType Directory -Force -Path $BackupDir | Out-Null
$log = Join-Path $BackupDir "backup.log"
function Log($m) { ("{0}  {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $m) | Add-Content -Path $log }

$stamp   = Get-Date -Format "yyyyMMdd_HHmm"
$partial = Join-Path $BackupDir "public_data_$stamp.sql.partial"
$final   = Join-Path $BackupDir "public_data_$stamp.sql"

try {
  Set-Location $RepoRoot
  docker info --format "{{.ServerVersion}}" 2>&1 | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "Docker is not running" }

  npx --no-install supabase db dump --remote --data-only --use-copy -f $partial 2>&1 | Add-Content -Path $log
  if ($LASTEXITCODE -ne 0) { throw "dump command failed (exit $LASTEXITCODE)" }
  if (-not (Test-Path $partial)) { throw "dump file was not created" }

  $size = (Get-Item $partial).Length
  $tables = @{}; $cur = $null
  $r = New-Object System.IO.StreamReader($partial)
  try {
    while ($null -ne ($line = $r.ReadLine())) {
      if ($null -eq $cur) {
        if ($line -match '^COPY "?public"?\."?([a-z_0-9]+)"? ') { $cur = $Matches[1]; $tables[$cur] = 0 }
      } elseif ($line -eq '\.') { $cur = $null }
      else { $tables[$cur]++ }
    }
  } finally { $r.Dispose() }

  if ($size -lt 1MB)        { throw "dump too small: $size bytes" }
  if ($tables.Count -lt 40) { throw "only $($tables.Count) public tables in dump, expected 40 or more" }
  if (-not $tables.ContainsKey('orders') -or $tables['orders'] -lt 1) { throw "no order rows in dump" }

  Move-Item -Path $partial -Destination $final
  Log ("OK  {0}  {1:N0} bytes  tables={2}  orders={3}  order_items={4}" -f (Split-Path -Leaf $final), $size, $tables.Count, $tables['orders'], $tables['order_items'])

  Get-ChildItem $BackupDir -Filter "public_data_*.sql" |
    Sort-Object LastWriteTime -Descending | Select-Object -Skip $Keep |
    ForEach-Object { Remove-Item -Force $_.FullName; Log "rotated out $($_.Name)" }
  exit 0
}
catch {
  Log "FAILED: $_"
  if (Test-Path $partial) { Remove-Item -Force $partial }
  exit 1
}