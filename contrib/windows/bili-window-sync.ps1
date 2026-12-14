<#
  bili-window-sync.ps1   (PowerShell 5.1 / 7 compatible)

  DSH-driven sync for billion-context. DSH's cordis.patch.yml is the source
  of truth for which local providers/models exist, their baseURL, model id,
  contextWindow and maxTokens. The local engine is NOT probed for values:
  engines change ports/backends and /props may return a model_path that is not
  the request model id (e.g. Strata's .strata path).

  For every LOCAL provider in DSH's llm-pi-ai block this script writes:
    providers["http://host:port"].models["<DSH model id>"] = {
      context: <contextWindow>, output: <maxTokens>
    }
    providers[...].compress.modelContextLimit = contextWindow * scale
    providers[...].compress.nudgeGrowthTokens / minPressureBenefitTokens
    providers[...].compress.maxContextLimit / emergencyThresholdPercent
    providers[...].compress.preserveRecent* (only when missing)

  Missing provider blocks are created from a template, so a new port/model in
  DSH becomes a working bili route without manual JSON editing.

  Scale policy (WindowScalePct=0 means auto):
    - explicit -WindowScalePct wins;
    - a percentage string in bili (e.g. "85%") is preserved;
    - otherwise, an existing modelContextLimit / DSH contextWindow ratio in
      50%..100% is preserved (so an existing 85% margin stays 85%);
    - otherwise 85%.
  maxContextLimit / emergencyThresholdPercent are percentages and scale with
  modelContextLimit automatically.

  The bili config is read and written as a JSON tree (ConvertFrom-Json /
  ConvertTo-Json) so creating a new provider block is comma/indent safe. A
  backup is written and bili is hot-reloaded only when the tree really changed.

  Usage:
    powershell -NoProfile -ExecutionPolicy Bypass -File bili-window-sync.ps1
    powershell ... -WindowScalePct 85
    powershell ... -Provider qwen41208
    powershell ... -CheckReachable -Strict
    powershell ... -SkipOutput -SkipRatios -Quiet

  Env fallback: BILI_WINDOW_SCALE_PCT (0 = auto).
#>
[CmdletBinding()]
param(
    [int]$BiliPort = 18788,
    [string]$ConfigPath = (Join-Path $env:USERPROFILE '.config\billion-context\billion-context.json'),
    [string]$DshPatchPath = (Join-Path $env:USERPROFILE '.dsh\profiles\desktop\cordis.patch.yml'),
    # 0 = auto; 1..100 = explicit effective-window percentage.
    [int]$WindowScalePct = $(if ($env:BILI_WINDOW_SCALE_PCT) { [int]$env:BILI_WINDOW_SCALE_PCT } else { 0 }),
    # Ratios observed to behave correctly on a 111411 window (24000 / 12000).
    [double]$GrowthRatio = (24000.0 / 111411.0),
    [double]$BenefitRatio = (12000.0 / 111411.0),
    [string]$Provider = '',
    [switch]$SkipOutput,
    [switch]$SkipRatios,
    [switch]$CheckReachable,
    [switch]$Strict,
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'
$LogPath = Join-Path $env:USERPROFILE '.local\state\billion-context\window-sync.log'
$script:Utf8 = New-Object System.Text.UTF8Encoding($false)
$script:HadWarning = $false

function Write-SyncLog {
    param([string]$Message, [string]$Level = 'info')
    if ($Level -eq 'debug') {
        if (-not $Quiet) { Write-Host ('{0} [debug] {1}' -f (Get-Date -Format 'HH:mm:ss'), $Message) }
        return
    }
    if ($Level -eq 'warn' -or $Level -eq 'error') { $script:HadWarning = $true }
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-ddTHH:mm:ss'), $Level, $Message
    if (-not $Quiet) { Write-Host $line }
    try {
        $dir = Split-Path -Parent $LogPath
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        if ((Test-Path -LiteralPath $LogPath) -and (Get-Item -LiteralPath $LogPath).Length -gt 1MB) {
            Move-Item -LiteralPath $LogPath -Destination ($LogPath + '.1') -Force
        }
        [System.IO.File]::AppendAllText($LogPath, $line + "`r`n", $script:Utf8)
    } catch { }
}

function Get-ObjProperty {
    param($Object, [string]$Name)
    if ($null -ne $Object -and $null -ne $Object.PSObject.Properties[$Name]) { return $Object.$Name }
    return $null
}

function Set-ObjProperty {
    param($Object, [string]$Name, $Value)
    if ($null -ne $Object.PSObject.Properties[$Name]) {
        $Object.$Name = $Value
    } else {
        $Object | Add-Member -NotePropertyName $Name -NotePropertyValue $Value
    }
}

function New-CompressTemplate {
    return [pscustomobject]@{
        modelContextLimit         = $null
        maxContextLimit           = '74%'
        emergencyThresholdPercent = '94%'
        nudgeGrowthTokens         = $null
        minPressureBenefitTokens  = $null
        preserveRecentMessages    = 6
        preserveRecentTokens      = 10000
        minCompressRangeChars     = 8000
        preserveRecentTools       = @('read')
    }
}

function Get-DshData {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { throw "DSH patch not found: $Path" }

    $node = $null
    $cmd = Get-Command node -ErrorAction SilentlyContinue
    if ($cmd) { $node = $cmd.Source }
    if (-not $node) {
        $candidate = 'C:\Program Files\nodejs\node.exe'
        if (Test-Path -LiteralPath $candidate) { $node = $candidate }
    }
    if (-not $node -or -not (Test-Path -LiteralPath $node)) { throw 'node.exe not found (needed to parse DSH YAML via js-yaml)' }

    $jsPath = Join-Path $env:TEMP ('bili-dsh-read-' + [guid]::NewGuid().ToString('N') + '.cjs')
    $js = @'
const fs = require('fs');
const path = require('path');
const { createRequire } = require('module');
const dshPatch = process.argv[2];
const profileDir = path.dirname(dshPatch);
const req = createRequire(path.join(profileDir, 'package.json'));
const YAML = req('js-yaml');
const doc = YAML.load(fs.readFileSync(dshPatch, 'utf8'));
const entries = Array.isArray(doc) ? doc : [];
const entry = entries.find(e => e && e.id === 'llm-pi-ai');
const providers = (entry && entry.config && entry.config.providers) || {};
const out = [];
for (const [id, p] of Object.entries(providers)) {
  out.push({
    id,
    baseURL: p && p.baseURL,
    models: ((p && p.models) || []).map(m => ({
      id: m && m.id,
      name: m && m.name,
      contextWindow: m && m.contextWindow,
      maxTokens: m && m.maxTokens
    }))
  });
}
const def = entries.find(e => e && e.id === 'agent-default-model');
console.log(JSON.stringify({
  providers: out,
  defaultProvider: def && def.config && def.config.provider,
  defaultModel: def && def.config && def.config.model
}));
'@
    try {
        [System.IO.File]::WriteAllText($jsPath, $js, $script:Utf8)
        $raw = & $node $jsPath $Path 2>&1
        if ($LASTEXITCODE -ne 0) { throw ('node/js-yaml failed: ' + ($raw -join ' ')) }
        return (($raw -join "`n") | ConvertFrom-Json)
    } finally {
        if (Test-Path -LiteralPath $jsPath) { Remove-Item -LiteralPath $jsPath -Force -ErrorAction SilentlyContinue }
    }
}

function Test-LocalBaseUrl {
    param([string]$BaseURL)
    if ([string]::IsNullOrWhiteSpace($BaseURL)) { return $false }
    try { $u = [Uri]$BaseURL } catch { return $false }
    if ($u.Scheme -ne 'http' -and $u.Scheme -ne 'https') { return $false }
    return ($u.IsLoopback -or $u.Host -in @('127.0.0.1', 'localhost', '::1'))
}

function Get-Origin {
    param([string]$BaseURL)
    $u = [Uri]$BaseURL
    return $u.GetLeftPart([UriPartial]::Authority)
}

function Invoke-Sync {
    if ($BiliPort -lt 1 -or $BiliPort -gt 65535) { Write-SyncLog "BiliPort out of range: $BiliPort" 'error'; return }
    if ($WindowScalePct -lt 0 -or $WindowScalePct -gt 100) { Write-SyncLog "WindowScalePct must be 0 (auto) or 1..100; got $WindowScalePct" 'error'; return }
    if ($GrowthRatio -le 0 -or $GrowthRatio -gt 1) { Write-SyncLog "GrowthRatio must be in (0,1]; got $GrowthRatio" 'error'; return }
    if ($BenefitRatio -le 0 -or $BenefitRatio -gt 1) { Write-SyncLog "BenefitRatio must be in (0,1]; got $BenefitRatio" 'error'; return }
    if (-not (Test-Path -LiteralPath $ConfigPath)) { Write-SyncLog "bili config not found: $ConfigPath" 'error'; return }

    try { $dsh = Get-DshData -Path $DshPatchPath }
    catch { Write-SyncLog ("cannot read DSH config: " + $_.Exception.Message) 'error'; return }
    if ($null -eq $dsh -or $null -eq $dsh.providers) { Write-SyncLog 'DSH config has no llm-pi-ai providers' 'error'; return }

    Write-SyncLog ('DSH default: ' + $dsh.defaultProvider + '/' + $dsh.defaultModel) 'debug'

    $raw = [System.IO.File]::ReadAllText($ConfigPath, [System.Text.Encoding]::UTF8)
    try { $cfg = $raw | ConvertFrom-Json } catch { Write-SyncLog ("bili config JSON invalid: " + $_.Exception.Message) 'error'; return }
    if ($null -eq $cfg.providers) { Write-SyncLog 'bili config has no providers object' 'error'; return }

    $before = $cfg | ConvertTo-Json -Depth 50 -Compress
    $changes = New-Object System.Collections.ArrayList

    $localProviders = @($dsh.providers | Where-Object { $_.baseURL -and (Test-LocalBaseUrl $_.baseURL) })
    if (-not [string]::IsNullOrWhiteSpace($Provider)) {
        $localProviders = @($localProviders | Where-Object { $_.id -ieq $Provider })
    }
    if ($localProviders.Count -eq 0) {
        Write-SyncLog ('no matching local DSH provider found' + $(if ($Provider) { " (Provider=$Provider)" } else { '' })) 'warn'
        return
    }

    foreach ($prov in $localProviders) {
        $origin = Get-Origin $prov.baseURL
        $models = @($prov.models | Where-Object { $_.id -and $_.contextWindow -and [int]$_.contextWindow -gt 0 })
        if ($models.Count -eq 0) {
            Write-SyncLog ("provider $($prov.id) has no model with a usable contextWindow; skipped") 'warn'
            continue
        }
        if ($models.Count -gt 1) {
            Write-SyncLog ("provider $($prov.id) has $($models.Count) models; modelContextLimit uses the default/first model") 'debug'
        }

        $primary = $models[0]
        if ($dsh.defaultProvider -eq $prov.id -and $dsh.defaultModel) {
            $m = @($models | Where-Object { $_.id -eq $dsh.defaultModel })
            if ($m.Count -gt 0) { $primary = $m[0] }
        }
        $ctx = [int]$primary.contextWindow

        $p = Get-ObjProperty $cfg.providers $origin
        if ($null -eq $p) {
            $p = [pscustomobject]@{
                models   = [pscustomobject]@{}
                compress = New-CompressTemplate
            }
            Set-ObjProperty $cfg.providers $origin $p
            [void]$changes.Add("created provider $origin")
            Write-SyncLog "created bili provider block $origin" 'info'
        }
        $pModels = Get-ObjProperty $p 'models'
        if ($null -eq $pModels) { $pModels = [pscustomobject]@{}; Set-ObjProperty $p 'models' $pModels }
        $compress = Get-ObjProperty $p 'compress'
        if ($null -eq $compress) { $compress = New-CompressTemplate; Set-ObjProperty $p 'compress' $compress }

        # ---- effective window / scale ----
        $curLimit = Get-ObjProperty $compress 'modelContextLimit'
        $scale = 0
        $preservePercent = $false
        if ($WindowScalePct -gt 0) {
            $scale = $WindowScalePct
            if ($curLimit -is [string] -and $curLimit -match '^\s*(\d+(?:\.\d+)?)%\s*$') {
                Write-SyncLog "-WindowScalePct=$WindowScalePct overrides modelContextLimit='$curLimit' for $origin" 'warn'
            }
        } elseif ($curLimit -is [string] -and $curLimit -match '^\s*(\d+(?:\.\d+)?)%\s*$') {
            $scale = [double]$Matches[1]
            $preservePercent = $true
            Write-SyncLog "$origin modelContextLimit is percentage '$curLimit'; preserving it" 'debug'
        } elseif ($null -ne $curLimit -and $curLimit -isnot [string] -and [double]$curLimit -gt 0 -and $ctx -gt 0) {
            $ratio = [double]$curLimit / [double]$ctx
            if ($ratio -ge 0.5 -and $ratio -lt 1.0) {
                $scale = [int][Math]::Round($ratio * 100)
            } else {
                $scale = 85
                if ($ratio -eq 1.0) {
                    Write-SyncLog "$origin existing limit equals DSH context (100%); using 85% margin (pass -WindowScalePct 100 to keep 100%)" 'debug'
                } else {
                    Write-SyncLog "$origin existing limit $curLimit vs DSH context $ctx is outside 50%-100%; using 85%" 'warn'
                }
            }
        } else {
            $scale = 85
        }
        if ($scale -le 0) { $scale = 85 }
        if ($scale -gt 100) { Write-SyncLog "$origin scale $scale% > 100%; capped at 100%" 'warn'; $scale = 100 }
        $limit = [int][Math]::Round($ctx * $scale / 100)

        if ($preservePercent) {
            Write-SyncLog "$origin effective limit $limit (preserved percentage)" 'debug'
        } else {
            $oldLimit = $curLimit
            if ($null -eq $oldLimit -or [double]$oldLimit -ne $limit) {
                Set-ObjProperty $compress 'modelContextLimit' $limit
                [void]$changes.Add("$origin modelContextLimit -> $limit (context=$ctx, scale=$scale%)")
            }
        }

        # ---- percentages / preserve fields (defaults only when missing) ----
        foreach ($field in @('maxContextLimit', 'emergencyThresholdPercent')) {
            $v = Get-ObjProperty $compress $field
            if ($null -eq $v) {
                $default = if ($field -eq 'maxContextLimit') { '74%' } else { '94%' }
                Set-ObjProperty $compress $field $default
                [void]$changes.Add("$origin $field -> $default (default)")
            } elseif ($v -isnot [string] -and [double]$v -gt 1) {
                Write-SyncLog "$origin $field is numeric ($v); expected a percentage string" 'warn'
            }
        }
        $preserveDefaults = @{ preserveRecentMessages = 6; preserveRecentTokens = 10000; minCompressRangeChars = 8000 }
        foreach ($k in $preserveDefaults.Keys) {
            if ($null -eq (Get-ObjProperty $compress $k)) {
                Set-ObjProperty $compress $k $preserveDefaults[$k]
                [void]$changes.Add("$origin $k -> $($preserveDefaults[$k]) (default)")
            }
        }
        if ($null -eq (Get-ObjProperty $compress 'preserveRecentTools')) {
            Set-ObjProperty $compress 'preserveRecentTools' @('read')
            [void]$changes.Add("$origin preserveRecentTools -> ['read'] (default)")
        }

        # ---- nudge ratios ----
        $targetGrowth = [int][Math]::Round($limit * $GrowthRatio)
        $targetBenefit = [int][Math]::Round($limit * $BenefitRatio)
        foreach ($pair in @(@('nudgeGrowthTokens', $targetGrowth), @('minPressureBenefitTokens', $targetBenefit))) {
            $field = $pair[0]
            $target = $pair[1]
            $old = Get-ObjProperty $compress $field
            if (-not $SkipRatios -or $null -eq $old) {
                if ($null -eq $old -or [double]$old -ne $target) {
                    Set-ObjProperty $compress $field $target
                    [void]$changes.Add("$origin $field -> $target")
                }
            }
        }
        if ($SkipRatios) { Write-SyncLog "$origin ratio sync skipped for existing values (-SkipRatios)" 'debug' }

        # ---- models ----
        foreach ($model in $models) {
            $mid = [string]$model.id
            $mCtx = [int]$model.contextWindow
            $mOut = if ($model.maxTokens) { [int]$model.maxTokens } else { 16384 }
            $m = Get-ObjProperty $pModels $mid
            if ($null -eq $m) {
                $m = [pscustomobject]@{ context = $mCtx; output = $mOut }
                Set-ObjProperty $pModels $mid $m
                [void]$changes.Add("$origin models[$mid] created (context=$mCtx, output=$mOut)")
            } else {
                $oldCtx = Get-ObjProperty $m 'context'
                if ($null -eq $oldCtx -or [double]$oldCtx -ne $mCtx) {
                    Set-ObjProperty $m 'context' $mCtx
                    [void]$changes.Add("$origin models[$mid].context $oldCtx -> $mCtx")
                }
                if (-not $SkipOutput) {
                    $oldOut = Get-ObjProperty $m 'output'
                    if ($null -eq $oldOut -or [double]$oldOut -ne $mOut) {
                        Set-ObjProperty $m 'output' $mOut
                        [void]$changes.Add("$origin models[$mid].output $oldOut -> $mOut")
                    }
                }
            }
        }

        if ($CheckReachable) {
            try {
                $null = Invoke-RestMethod -Uri ($prov.baseURL.TrimEnd('/') + '/models') -TimeoutSec 3
                Write-SyncLog "$origin reachable" 'debug'
            } catch {
                Write-SyncLog "$origin not reachable (DSH config still synced): $($_.Exception.Message)" 'warn'
            }
        }
    }

    $after = $cfg | ConvertTo-Json -Depth 50 -Compress
    if ($after -eq $before) {
        Write-SyncLog ("in sync ($($localProviders.Count) local provider(s))") 'debug'
        return
    }

    $json = $cfg | ConvertTo-Json -Depth 50
    try { $null = $json | ConvertFrom-Json } catch { Write-SyncLog "generated JSON failed validation, nothing written: $($_.Exception.Message)" 'error'; return }

    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    try { Copy-Item -LiteralPath $ConfigPath -Destination "$ConfigPath.bak-$stamp" -Force }
    catch { Write-SyncLog "backup failed, nothing written: $($_.Exception.Message)" 'error'; return }

    [System.IO.File]::WriteAllText($ConfigPath, $json + "`r`n", $script:Utf8)
    Write-SyncLog ('config updated: ' + ($changes -join '; '))
    try {
        $r = Invoke-RestMethod -Method Post -Uri "http://127.0.0.1:$BiliPort/__bili/config/reload" -TimeoutSec 10
        Write-SyncLog ('reload ok: ' + ($r | ConvertTo-Json -Compress -Depth 4))
    } catch {
        Write-SyncLog "reload failed (bili down? config is on disk and applies next start): $($_.Exception.Message)" 'warn'
    }
}

Invoke-Sync
if ($Strict -and $script:HadWarning) { exit 1 }
