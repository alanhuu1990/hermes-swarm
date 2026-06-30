#Requires -Version 7.0
<#
.SYNOPSIS
  Restart the Hermes Swarm server (Docker Compose or local hermes-swarm).

.DESCRIPTION
  Auto-detects whether the swarm runs in Docker or as a local process,
  stops it cleanly, starts it again, and waits for GET /health to succeed.
#>
[CmdletBinding()]
param(
    [int]$HealthTimeoutSec = 30
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path

function Write-Step([string]$Message) {
    Write-Host "● $Message"
}

function Import-DotEnv([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return }
    foreach ($line in Get-Content -LiteralPath $Path -Encoding utf8) {
        $trimmed = $line.Trim()
        if (-not $trimmed -or $trimmed.StartsWith('#') -or $trimmed -notmatch '=') { continue }
        $name, $value = $trimmed -split '=', 2
        $name = $name.Trim()
        $value = $value.Trim().Trim('"').Trim("'")
        if ($name -and -not (Get-Item -Path "Env:$name" -ErrorAction SilentlyContinue)) {
            Set-Item -Path "Env:$name" -Value $value
        }
    }
}

function Get-HealthHost([string]$BindHost) {
    if ($BindHost -in @('0.0.0.0', '', '::')) { return '127.0.0.1' }
    return $BindHost
}

function Test-HealthEndpoint([string]$BindHost, [int]$Port) {
    $healthHost = Get-HealthHost $BindHost
    $url = "http://${healthHost}:${Port}/health"
    try {
        $response = Invoke-WebRequest -Uri $url -TimeoutSec 2 -UseBasicParsing
        return $response.StatusCode -eq 200
    } catch {
        return $false
    }
}

function Wait-HealthEndpoint {
    param(
        [string]$BindHost,
        [int]$Port,
        [int]$TimeoutSec
    )
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        if (Test-HealthEndpoint -BindHost $BindHost -Port $Port) { return $true }
        Start-Sleep -Milliseconds 500
    }
    return $false
}

function Resolve-HermesSwarmCli([string]$Root) {
    $candidates = @(
        (Join-Path $Root '.venv\Scripts\hermes-swarm.exe'),
        (Join-Path $Root '.venv\bin\hermes-swarm')
    )
    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }
    $onPath = Get-Command hermes-swarm -ErrorAction SilentlyContinue
    if ($onPath) { return $onPath.Source }
    return $null
}

function Invoke-HermesSwarmCli {
    param(
        [string]$Root,
        [string[]]$Args
    )
    $cli = Resolve-HermesSwarmCli $Root
    if ($cli) {
        & $cli @Args
        return $LASTEXITCODE
    }
    Push-Location $Root
    try {
        python -m swarm_server.cli @Args
        return $LASTEXITCODE
    } finally {
        Pop-Location
    }
}

function Test-DockerSwarmRunning([string]$Root) {
    if (-not (Get-Command docker -ErrorAction SilentlyContinue)) { return $false }
    if (-not (Test-Path -LiteralPath (Join-Path $Root 'docker-compose.yml'))) { return $false }
    Push-Location $Root
    try {
        $ids = docker compose ps swarm --status running -q 2>$null
        return [bool]($ids -and ($ids | Where-Object { $_ }))
    } catch {
        return $false
    } finally {
        Pop-Location
    }
}

function Stop-ListenerOnPort([int]$Port) {
    if (-not (Get-Command Get-NetTCPConnection -ErrorAction SilentlyContinue)) { return }
    $pids = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue |
        Select-Object -ExpandProperty OwningProcess -Unique
    foreach ($procId in $pids) {
        if ($procId -and $procId -ne 0) {
            Write-Step "Stopping process $procId listening on port $Port"
            Stop-Process -Id $procId -Force -ErrorAction SilentlyContinue
        }
    }
}

function Restart-DockerSwarm {
    param(
        [string]$Root,
        [string]$BindHost,
        [int]$Port,
        [int]$TimeoutSec
    )
    Push-Location $Root
    try {
        Write-Step 'Docker swarm container detected — restarting via compose'
        docker compose restart swarm
        if ($LASTEXITCODE -ne 0) {
            Write-Step 'compose restart failed — trying down + up -d'
            docker compose down
            docker compose up -d
            if ($LASTEXITCODE -ne 0) { throw 'docker compose up -d failed' }
        }
    } finally {
        Pop-Location
    }

    Write-Step "Waiting for health at http://$(Get-HealthHost $BindHost):$Port/health"
    if (-not (Wait-HealthEndpoint -BindHost $BindHost -Port $Port -TimeoutSec $TimeoutSec)) {
        Push-Location $Root
        try { docker compose logs --tail 50 swarm } finally { Pop-Location }
        throw "Health check failed after ${TimeoutSec}s (Docker)"
    }
}

function Restart-LocalSwarm {
    param(
        [string]$Root,
        [string]$BindHost,
        [int]$Port,
        [int]$TimeoutSec
    )
    Write-Step 'Local hermes-swarm install detected'
    $null = Invoke-HermesSwarmCli -Root $Root -Args @('status')
    $downCode = Invoke-HermesSwarmCli -Root $Root -Args @('down')
    if ($downCode -ne 0) {
        Write-Host "  (down exited $downCode — may already be stopped)"
    }

    if (Test-HealthEndpoint -BindHost $BindHost -Port $Port) {
        Write-Step "Port $Port still bound — stopping listener"
        Stop-ListenerOnPort -Port $Port
        Start-Sleep -Seconds 1
    }

    $cli = Resolve-HermesSwarmCli $Root
    $logPath = Join-Path $Root 'data\swarm.log'
    $dataDir = Join-Path $Root 'data'
    if (-not (Test-Path -LiteralPath $dataDir)) {
        New-Item -ItemType Directory -Path $dataDir -Force | Out-Null
    }

    Write-Step 'Starting hermes-swarm up in a new process'
    if ($cli) {
        $startArgs = @(
            '-NoProfile',
            '-Command',
            "Set-Location -LiteralPath '$Root'; & '$cli' up *>> '$logPath'"
        )
        Start-Process -FilePath 'pwsh' -ArgumentList $startArgs -WindowStyle Hidden | Out-Null
    } else {
        $startArgs = @(
            '-NoProfile',
            '-Command',
            "Set-Location -LiteralPath '$Root'; python -m swarm_server.cli up *>> '$logPath'"
        )
        Start-Process -FilePath 'pwsh' -ArgumentList $startArgs -WindowStyle Hidden | Out-Null
    }

    Write-Step "Waiting for health at http://$(Get-HealthHost $BindHost):$Port/health"
    if (-not (Wait-HealthEndpoint -BindHost $BindHost -Port $Port -TimeoutSec $TimeoutSec)) {
        if (Test-Path -LiteralPath $logPath) {
            Write-Host "`n--- tail of $logPath ---"
            Get-Content -LiteralPath $logPath -Tail 50
        }
        throw "Health check failed after ${TimeoutSec}s (local)"
    }

    $null = Invoke-HermesSwarmCli -Root $Root -Args @('status')
}

# --- main ---
Import-DotEnv -Path (Join-Path $RepoRoot '.env')
$bindHost = if ($env:SWARM_HOST) { $env:SWARM_HOST } else { '127.0.0.1' }
$port = if ($env:SWARM_PORT) { [int]$env:SWARM_PORT } else { 8000 }

Write-Step "Hermes Swarm restart (repo: $RepoRoot)"

if (Test-DockerSwarmRunning -Root $RepoRoot) {
    Restart-DockerSwarm -Root $RepoRoot -BindHost $bindHost -Port $port -TimeoutSec $HealthTimeoutSec
} else {
    Restart-LocalSwarm -Root $RepoRoot -BindHost $bindHost -Port $port -TimeoutSec $HealthTimeoutSec
}

$dashboardHost = Get-HealthHost $bindHost
Write-Host ""
Write-Host "✓ Swarm server is up — dashboard: http://${dashboardHost}:${port}/"
exit 0
