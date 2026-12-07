<#
.SYNOPSIS
  Starts or stops steady traffic to the vehicle: the `loadgen` compose service (profile "load"), 20 requests/s to
  /work from inside the compose network. Watch it with `docker compose logs -f loadgen`.
  Tested in Windows PowerShell 5.1; written to run in PowerShell 7 too (untested).
.EXAMPLE
  .\scripts\load.ps1          # start
  .\scripts\load.ps1 -Stop    # stop
#>
param([switch]$Stop)
$ErrorActionPreference = "Continue"   # docker compose writes progress to stderr
Set-Location (Join-Path $PSScriptRoot "..")
if ($Stop) {
    docker compose --profile load stop loadgen 2>&1 | Out-Null
    Write-Host "Load generator stopped."
} else {
    docker compose --profile load up -d --build loadgen 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "docker compose up loadgen failed; is the stack running (docker compose up -d)?" }
    Write-Host "Load generator running: 20 requests/s to /work. Stop with .\scripts\load.ps1 -Stop"
}
