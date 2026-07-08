param(
    [int]$Port = 0,
    [string]$HostAddress = "",
    [string]$FallbackRollbackRoot = ""
)

$ErrorActionPreference = "Stop"

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$LatestRoot = Split-Path -Parent $ScriptDir
$StateDir = Join-Path $LatestRoot ".codexcont-service"
$LogDir = Join-Path $StateDir "logs"
$StatePath = Join-Path $StateDir "service-state.json"

New-Item -ItemType Directory -Force -Path $StateDir, $LogDir | Out-Null

function Resolve-SiblingRollbackRoot {
    $parent = Split-Path -Parent $LatestRoot
    $candidate = Join-Path $parent "CodexCont"
    if (Test-Path -LiteralPath (Join-Path $candidate "run.py")) {
        return $candidate
    }
    return ""
}

function Read-TomlString([string]$Path, [string]$Key, [string]$Default) {
    if (-not (Test-Path -LiteralPath $Path)) { return $Default }
    $pattern = "^\s*$([regex]::Escape($Key))\s*=\s*`"([^`"]*)`""
    foreach ($line in Get-Content -LiteralPath $Path) {
        if ($line -match $pattern) { return $Matches[1] }
    }
    return $Default
}

function Read-TomlInt([string]$Path, [string]$Key, [int]$Default) {
    if (-not (Test-Path -LiteralPath $Path)) { return $Default }
    $pattern = "^\s*$([regex]::Escape($Key))\s*=\s*(\d+)"
    foreach ($line in Get-Content -LiteralPath $Path) {
        if ($line -match $pattern) { return [int]$Matches[1] }
    }
    return $Default
}

$state = $null
if (Test-Path -LiteralPath $StatePath) {
    try {
        $state = Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json
    } catch {
        Write-Host "Could not read state file; using fallback rollback discovery."
    }
}

$rollbackRoot = $FallbackRollbackRoot
if (-not $rollbackRoot -and $state -and $state.rollbackRoot) {
    $rollbackRoot = [string]$state.rollbackRoot
}
if (-not $rollbackRoot) {
    $rollbackRoot = Resolve-SiblingRollbackRoot
}
if (-not $rollbackRoot) {
    throw "Rollback root is unknown. Pass -FallbackRollbackRoot <path-to-original-CodexCont>."
}

$runPy = Join-Path $rollbackRoot "run.py"
$rollbackConfig = Join-Path $rollbackRoot "config.toml"
if (-not (Test-Path -LiteralPath $runPy)) {
    throw "rollback run.py not found: $runPy"
}
if (-not (Test-Path -LiteralPath $rollbackConfig)) {
    throw "rollback config.toml not found under: $rollbackRoot"
}

if (-not $HostAddress) {
    if ($state -and $state.hostAddress) {
        $HostAddress = [string]$state.hostAddress
    } else {
        $HostAddress = Read-TomlString -Path $rollbackConfig -Key "host" -Default "127.0.0.1"
    }
}
if ($Port -le 0) {
    if ($state -and $state.port) {
        $Port = [int]$state.port
    } else {
        $Port = Read-TomlInt -Path $rollbackConfig -Key "port" -Default 8787
    }
}

function Get-Listener {
    Get-NetTCPConnection -LocalAddress $HostAddress -LocalPort $Port -State Listen -ErrorAction SilentlyContinue |
        Select-Object -First 1
}

function Wait-UntilPortFree {
    for ($i = 0; $i -lt 40; $i++) {
        if (-not (Get-Listener)) { return }
        Start-Sleep -Milliseconds 250
    }
    throw "Port $HostAddress`:$Port is still occupied."
}

function Wait-UntilListening {
    for ($i = 0; $i -lt 60; $i++) {
        $listener = Get-Listener
        if ($listener) { return $listener }
        Start-Sleep -Milliseconds 250
    }
    return $null
}

function Resolve-Python([string]$Root) {
    $candidates = @(
        (Join-Path $Root ".venv\Scripts\python.exe"),
        (Join-Path $LatestRoot ".venv\Scripts\python.exe")
    )
    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }
    $cmd = Get-Command python.exe -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    throw "No python.exe found. Expected a venv under $Root or python.exe on PATH."
}

function Show-ProcessInfo([int]$ProcessId) {
    try {
        Get-CimInstance Win32_Process -Filter "ProcessId=$ProcessId" -ErrorAction Stop |
            Select-Object ProcessId, ParentProcessId, CommandLine |
            Format-List
    } catch {
        Write-Host "Could not read process command line: $($_.Exception.Message)"
    }
}

function Test-Route([string]$Path) {
    $uri = "http://${HostAddress}:$Port$Path"
    try {
        $resp = Invoke-WebRequest -Uri $uri -Method GET -TimeoutSec 5 -ErrorAction Stop
        return [ordered]@{ path = $Path; status = [int]$resp.StatusCode; allow = ($resp.Headers["Allow"] -join ",") }
    } catch {
        $resp = $_.Exception.Response
        if (-not $resp) { throw "Probe failed for $uri`: $($_.Exception.Message)" }
        return [ordered]@{ path = $Path; status = [int]$resp.StatusCode; allow = ($resp.Headers["Allow"] -join ",") }
    }
}

$python = Resolve-Python -Root $rollbackRoot

Write-Host "Rollback root: $rollbackRoot"
Write-Host "Listen: http://${HostAddress}:$Port"
Write-Host "Python: $python"
Write-Host "Run file: $runPy"

$old = Get-Listener
if ($old) {
    Write-Host "Stopping current listener PID=$($old.OwningProcess)"
    Show-ProcessInfo -ProcessId $old.OwningProcess
    Stop-Process -Id $old.OwningProcess -Force
    Wait-UntilPortFree
}

$stamp = Get-Date -Format "yyyyMMdd-HHmmss"
$stdout = Join-Path $LogDir "codexcont.rollback.$stamp.stdout.log"
$stderr = Join-Path $LogDir "codexcont.rollback.$stamp.stderr.log"

$proc = Start-Process -FilePath $python `
    -ArgumentList "`"$runPy`"" `
    -WorkingDirectory $rollbackRoot `
    -WindowStyle Hidden `
    -RedirectStandardOutput $stdout `
    -RedirectStandardError $stderr `
    -PassThru

$new = Wait-UntilListening
if (-not $new) {
    Write-Host "Rollback startup failed. stderr tail:"
    if (Test-Path -LiteralPath $stderr) { Get-Content -LiteralPath $stderr -Tail 80 }
    throw "Rollback service did not start on $HostAddress`:$Port. Process id was $($proc.Id)."
}

$responses = Test-Route "/v1/responses"
if ($responses.status -ne 405 -or $responses.allow -notmatch "POST") {
    throw "/v1/responses probe failed after rollback: status=$($responses.status) allow=$($responses.allow)"
}

$compact = Test-Route "/v1/responses/compact"

Write-Host "Rolled back CodexCont hidden service."
Write-Host "PID: $($new.OwningProcess)"
Write-Host "Verified: /v1/responses -> 405 Allow: POST"
if ($compact.status -eq 405 -and $compact.allow -match "POST") {
    Write-Host "Verified: /v1/responses/compact -> 405 Allow: POST"
} else {
    Write-Host "Note: /v1/responses/compact probe returned status=$($compact.status) allow=$($compact.allow)"
}
Write-Host "Logs:"
Write-Host "  $stdout"
Write-Host "  $stderr"
Write-Host "Start latest command: .\start_latest_hidden.cmd"
