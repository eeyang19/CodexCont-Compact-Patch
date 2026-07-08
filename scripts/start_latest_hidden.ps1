param(
    [int]$Port = 0,
    [string]$HostAddress = "",
    [string]$RollbackRoot = "",
    [switch]$SyncConfig,
    [switch]$SkipCodexConfigCheck
)

$ErrorActionPreference = "Stop"

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$Root = Split-Path -Parent $ScriptDir
$RunPy = Join-Path $Root "run.py"
$ConfigPath = Join-Path $Root "config.toml"
$ExampleConfig = Join-Path $Root "config.example.toml"
$StateDir = Join-Path $Root ".codexcont-service"
$LogDir = Join-Path $StateDir "logs"
$StatePath = Join-Path $StateDir "service-state.json"

New-Item -ItemType Directory -Force -Path $StateDir, $LogDir | Out-Null

function Resolve-SiblingRollbackRoot {
    $parent = Split-Path -Parent $Root
    $candidate = Join-Path $parent "CodexCont"
    if (Test-Path -LiteralPath (Join-Path $candidate "run.py")) {
        return $candidate
    }
    return ""
}

if (-not $RollbackRoot) {
    $RollbackRoot = Resolve-SiblingRollbackRoot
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

function Resolve-Python {
    $candidates = @((Join-Path $Root ".venv\Scripts\python.exe"))
    if ($RollbackRoot) {
        $candidates += (Join-Path $RollbackRoot ".venv\Scripts\python.exe")
    }
    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }
    $cmd = Get-Command python.exe -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    throw "No python.exe found. Expected a venv under this repo or python.exe on PATH."
}

if (-not (Test-Path -LiteralPath $RunPy)) {
    throw "run.py not found: $RunPy"
}

$SourceConfig = if ($RollbackRoot) { Join-Path $RollbackRoot "config.toml" } else { "" }
if ($SyncConfig -or -not (Test-Path -LiteralPath $ConfigPath)) {
    if (Test-Path -LiteralPath $ConfigPath) {
        $backup = Join-Path $StateDir ("config.toml.backup." + (Get-Date -Format "yyyyMMdd-HHmmss"))
        Copy-Item -LiteralPath $ConfigPath -Destination $backup -Force
    }
    if ($SourceConfig -and (Test-Path -LiteralPath $SourceConfig)) {
        Copy-Item -LiteralPath $SourceConfig -Destination $ConfigPath -Force
        Write-Host "Using config.toml copied from $SourceConfig"
    } elseif (Test-Path -LiteralPath $ExampleConfig) {
        Copy-Item -LiteralPath $ExampleConfig -Destination $ConfigPath -Force
        Write-Host "Using config.toml copied from $ExampleConfig"
    } else {
        throw "config.toml is missing and no config source was found."
    }
}

if (-not $HostAddress) {
    $HostAddress = Read-TomlString -Path $ConfigPath -Key "host" -Default "127.0.0.1"
}
if ($Port -le 0) {
    $Port = Read-TomlInt -Path $ConfigPath -Key "port" -Default 8787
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

function Get-ProcessInfo([int]$ProcessId) {
    $info = [ordered]@{
        pid = $ProcessId
        commandLine = $null
        parentProcessId = $null
        capturedAt = (Get-Date).ToString("o")
    }
    try {
        $proc = Get-CimInstance Win32_Process -Filter "ProcessId=$ProcessId" -ErrorAction Stop
        if ($proc) {
            $info.commandLine = $proc.CommandLine
            $info.parentProcessId = $proc.ParentProcessId
        }
    } catch {
        $info.commandLineError = $_.Exception.Message
    }
    return $info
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

function Invoke-Preflight([string]$PythonPath) {
    Push-Location $Root
    try {
        & $PythonPath -c "from pathlib import Path; import middleware.app as appmod; from middleware.config import load_config; from middleware.app import create_app; cfg=load_config(Path('config.toml')); app=create_app(cfg); paths=[getattr(r,'path',None) for r in app.routes]; assert '/v1/responses' in paths, paths; assert '/v1/responses/compact' in paths, paths; assert '/backend-api/codex/responses/compact' in paths, paths; print('PRECHECK_OK', appmod.__file__, paths)"
        if ($LASTEXITCODE -ne 0) { throw "Python preflight failed with exit code $LASTEXITCODE." }
    } finally {
        Pop-Location
    }
}

function Test-CodexCliConfig {
    if ($SkipCodexConfigCheck) { return }

    $codexConfig = Join-Path $env:USERPROFILE ".codex\config.toml"
    if (-not (Test-Path -LiteralPath $codexConfig)) {
        Write-Host "Codex CLI config not found; skipping check: $codexConfig"
        return
    }

    $text = Get-Content -LiteralPath $codexConfig -Raw
    $expectedBase = "http://${HostAddress}:$Port/v1"
    $providerOk = $text -match '(?m)^\s*model_provider\s*=\s*"openai"\s*$'
    $baseOk = $text -match "(?m)^\s*openai_base_url\s*=\s*`"$([regex]::Escape($expectedBase))`"\s*$"

    if (-not $providerOk -or -not $baseOk) {
        throw @"
Codex CLI config is not pointing at this proxy as the built-in OpenAI provider.
Expected in ${codexConfig}:
  model_provider = "openai"
  openai_base_url = "$expectedBase"
"@
    }

    Write-Host "Verified Codex CLI config: model_provider=openai, openai_base_url=$expectedBase"
}

$python = Resolve-Python

Write-Host "Latest root: $Root"
if ($RollbackRoot) { Write-Host "Rollback root: $RollbackRoot" }
Write-Host "Listen: http://${HostAddress}:$Port"
Write-Host "Python: $python"
Write-Host "Run file: $RunPy"

Test-CodexCliConfig
Invoke-Preflight -PythonPath $python

$previous = $null
$old = Get-Listener
if ($old) {
    $previous = Get-ProcessInfo -ProcessId $old.OwningProcess
    Write-Host "Stopping current listener PID=$($old.OwningProcess)"
    Stop-Process -Id $old.OwningProcess -Force
    Wait-UntilPortFree
}

$state = [ordered]@{
    latestRoot = $Root
    rollbackRoot = $RollbackRoot
    hostAddress = $HostAddress
    port = $Port
    previous = $previous
    startedAt = (Get-Date).ToString("o")
}
$state | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $StatePath -Encoding UTF8

$stamp = Get-Date -Format "yyyyMMdd-HHmmss"
$stdout = Join-Path $LogDir "codexcont.latest.$stamp.stdout.log"
$stderr = Join-Path $LogDir "codexcont.latest.$stamp.stderr.log"

$proc = Start-Process -FilePath $python `
    -ArgumentList "`"$RunPy`"" `
    -WorkingDirectory $Root `
    -WindowStyle Hidden `
    -RedirectStandardOutput $stdout `
    -RedirectStandardError $stderr `
    -PassThru

$new = Wait-UntilListening
if (-not $new) {
    Write-Host "Startup failed. stderr tail:"
    if (Test-Path -LiteralPath $stderr) { Get-Content -LiteralPath $stderr -Tail 80 }
    throw "CodexCont latest service did not start on $HostAddress`:$Port. Process id was $($proc.Id)."
}

$responses = Test-Route "/v1/responses"
$compact = Test-Route "/v1/responses/compact"

if ($responses.status -ne 405 -or $responses.allow -notmatch "POST") {
    throw "/v1/responses probe failed: status=$($responses.status) allow=$($responses.allow)"
}
if ($compact.status -ne 405 -or $compact.allow -notmatch "POST") {
    throw "/v1/responses/compact probe failed: status=$($compact.status) allow=$($compact.allow)"
}

Write-Host "Started latest CodexCont hidden service."
Write-Host "PID: $($new.OwningProcess)"
Write-Host "Verified: /v1/responses -> 405 Allow: POST"
Write-Host "Verified: /v1/responses/compact -> 405 Allow: POST"
Write-Host "Logs:"
Write-Host "  $stdout"
Write-Host "  $stderr"
Write-Host "Rollback command: .\rollback_service.cmd"
