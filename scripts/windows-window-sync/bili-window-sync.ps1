<#
  bili-window-sync.ps1   (PowerShell 5.1 / 7 compatible)

  Keeps billion-context's view of the local llama-server window in sync with
  what the server is actually running. Idempotent: writes only on real change.

  What it syncs:
    1) providers["http://127.0.0.1:<port>"].models["<gguf path>"].context  <- n_ctx
    2) providers[...].models["<gguf path>"].output                          <- output budget
    3) compress.modelContextLimit                                           <- n_ctx * scale
    4) compress.nudgeGrowthTokens / minPressureBenefitTokens                <- scaled with window
    5) reports (never edits) drift in DSH's cordis.patch.yml

  Why (4): those two are ABSOLUTE token counts, not percentages. When they were
  sized for a 131072 window they become unreachable if the window shrinks
  (e.g. 24K growth floor vs a 64K window). They are re-derived from the window
  at the same ratio they had when they were found to work (21.54% / 10.77%).

  Percent fields (maxContextLimit / emergencyThresholdPercent) are left alone:
  they already scale with modelContextLimit.

  Why (5): bili reads the window from ITS config; DSH reads it from
  cordis.patch.yml. If the two disagree the UI shows one number and the proxy
  enforces another. This script cannot safely rewrite YAML, so it only warns.

  Usage:
    powershell -NoProfile -ExecutionPolicy Bypass -File bili-window-sync.ps1
    powershell ... -WindowScalePct 85
    powershell ... -UpstreamPort 18080 -SkipDshCheck

  Env fallback: BILI_WINDOW_SCALE_PCT (default 100 when unset).
#>
[CmdletBinding()]
param(
    [int]$UpstreamPort = 8686,
    [int]$BiliPort = 18788,
    [string]$ConfigPath = (Join-Path $env:USERPROFILE '.config\billion-context\billion-context.json'),
    [string]$DshPatchPath = (Join-Path $env:USERPROFILE '.dsh\profiles\desktop\cordis.patch.yml'),
    [int]$MaxOutputTokens = 16384,
    # bili's token estimate runs below llama-server's real count (measured ~103k
    # estimated vs ~135k billed), so the judging window is scaled down to leave
    # margin. Only compress.modelContextLimit is scaled; models[].context keeps
    # the true n_ctx.
    [int]$WindowScalePct = $(if ($env:BILI_WINDOW_SCALE_PCT) { [int]$env:BILI_WINDOW_SCALE_PCT } else { 100 }),
    # Ratios observed to behave correctly on a 111411 window (24000 / 12000).
    [double]$GrowthRatio = 0.2154,
    [double]$BenefitRatio = 0.1077,
    [switch]$SkipDshCheck,
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'
$LogPath = Join-Path $env:USERPROFILE '.local\state\billion-context\window-sync.log'
$script:Utf8 = New-Object System.Text.UTF8Encoding($false)

function Write-SyncLog {
    param([string]$Message, [string]$Level = 'info')
    # debug = heartbeat ("already in sync"): suppressed in Quiet mode
    if ($Level -eq 'debug') {
        if (-not $Quiet) { Write-Host ('{0} [debug] {1}' -f (Get-Date -Format 'HH:mm:ss'), $Message) }
        return
    }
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

function Find-MatchingBrace {
    param([string]$Text, [int]$OpenIndex)
    if ($OpenIndex -lt 0 -or $OpenIndex -ge $Text.Length) { return -1 }
    $depth = 0; $i = $OpenIndex
    while ($i -lt $Text.Length) {
        $c = $Text[$i]
        if ($c -eq '"') {
            $i++
            while ($i -lt $Text.Length) {
                $ch = $Text[$i]
                if ($ch -eq '\') { $i += 2; continue }
                if ($ch -eq '"') { break }
                $i++
            }
        } elseif ($c -eq '{') { $depth++ }
        elseif ($c -eq '}') {
            $depth--
            if ($depth -eq 0) { return $i }
        }
        $i++
    }
    return -1
}

function Get-LineIndent {
    param([string]$Text, [int]$AfterIndex, [string]$Fallback = '          ')
    $m = [regex]::Match($Text.Substring($AfterIndex), "\r?\n([ \t]+)\S")
    if ($m.Success) { return $m.Groups[1].Value }
    return $Fallback
}

# Replaces a numeric JSON field inside a block, returns the new block text and
# appends a change note when the value actually moved.
function Set-BlockNumber {
    param(
        [string]$Body,
        [string]$Field,
        [int]$Target,
        [int]$ToleranceAbs,
        [double]$ToleranceRatio,
        [System.Collections.ArrayList]$Changes,
        [string]$Label
    )
    $m = [regex]::Match($Body, '"' + [regex]::Escape($Field) + '"\s*:\s*(\d+)')
    if (-not $m.Success) { return $Body }
    $cur = [int]$m.Groups[1].Value
    $tol = [Math]::Max($ToleranceAbs, [int][Math]::Round($Target * $ToleranceRatio))
    if ([Math]::Abs($cur - $Target) -le $tol) { return $Body }
    $note = '{0} {1} -> {2}' -f $Label, $cur, $Target
    [void]$Changes.Add($note)
    return [regex]::Replace($Body, '"' + [regex]::Escape($Field) + '"\s*:\s*\d+', ('"' + $Field + '": ' + $Target), 1)
}

function Invoke-WindowSync {

    # ---------- 1. probe the local inference server ----------
    $base = "http://127.0.0.1:$UpstreamPort"
    try { $props = Invoke-RestMethod -Uri "$base/props" -TimeoutSec 5 }
    catch { Write-SyncLog "upstream $base unreachable, skipped (config untouched)" 'debug'; return }

    $nCtx = 0
    $dg = $props.default_generation_settings
    if ($dg -and $dg.n_ctx) { $nCtx = [int]$dg.n_ctx }
    $modelPath = ''
    if ($props.model_path) { $modelPath = [string]$props.model_path }

    if ($nCtx -le 0 -or [string]::IsNullOrWhiteSpace($modelPath)) {
        Write-SyncLog "upstream $base returned no usable n_ctx / model_path, skipped" 'warn'; return
    }

    if (-not (Test-Path -LiteralPath $ConfigPath)) {
        Write-SyncLog "config not found: $ConfigPath" 'error'; return
    }

    $raw = [System.IO.File]::ReadAllText($ConfigPath, [System.Text.Encoding]::UTF8)
    $original = $raw

    $keyLit = '"http://127.0.0.1:' + $UpstreamPort + '"'
    $escModel = $modelPath.Replace('\', '\\')
    $modelKeyLit = '"' + $escModel + '"'

    $limit = [int][Math]::Round($nCtx * $WindowScalePct / 100)
    $outTok = [Math]::Min($MaxOutputTokens, [Math]::Max(1024, [int][Math]::Floor($nCtx / 4)))
    $targetGrowth = [int][Math]::Round($limit * $GrowthRatio)
    $targetBenefit = [int][Math]::Round($limit * $BenefitRatio)
    $changes = New-Object System.Collections.ArrayList

    function Get-ProviderBlock {
        param([string]$Text)
        $keyPos = $Text.IndexOf($keyLit)
        if ($keyPos -lt 0) { return $null }
        $nextKey = $Text.IndexOf('"http', $keyPos + $keyLit.Length)
        $blockEnd = if ($nextKey -gt 0) { $nextKey } else { $Text.Length }

        $modelsPos = $Text.IndexOf('"models"', $keyPos)
        if ($modelsPos -lt 0 -or $modelsPos -gt $blockEnd) { $modelsPos = -1 }
        $compressPos = $Text.IndexOf('"compress"', $keyPos)
        if ($compressPos -lt 0 -or $compressPos -gt $blockEnd) { $compressPos = -1 }

        $modelsOpen = -1; $modelsClose = -1; $compressOpen = -1; $compressClose = -1
        if ($modelsPos -ge 0) {
            $modelsOpen = $Text.IndexOf('{', $modelsPos)
            if ($modelsOpen -ge 0) { $modelsClose = Find-MatchingBrace -Text $Text -OpenIndex $modelsOpen }
        }
        if ($compressPos -ge 0) {
            $compressOpen = $Text.IndexOf('{', $compressPos)
            if ($compressOpen -ge 0) { $compressClose = Find-MatchingBrace -Text $Text -OpenIndex $compressOpen }
        }
        return [pscustomobject]@{
            KeyPos = $keyPos; BlockEnd = $blockEnd
            ModelsOpen = $modelsOpen; ModelsClose = $modelsClose
            CompressOpen = $compressOpen; CompressClose = $compressClose
        }
    }

    $blk = Get-ProviderBlock -Text $raw
    if ($null -eq $blk) {
        Write-SyncLog "no provider key $keyLit in config; add the address once in the bili UI first" 'warn'; return
    }
    if ($blk.ModelsClose -lt 0 -or $blk.CompressClose -lt 0) {
        Write-SyncLog "provider block lacks models or compress section; seed it once in the bili UI" 'warn'; return
    }

    # ---------- 2. compress.* (single pass, one write-back) ----------
    $compressBody = $raw.Substring($blk.CompressOpen, $blk.CompressClose - $blk.CompressOpen + 1)
    $newCompress = $compressBody

    if ($newCompress -match '"modelContextLimit"\s*:\s*\d+') {
        $curLimit = [int]([regex]::Match($newCompress, '"modelContextLimit"\s*:\s*(\d+)').Groups[1].Value)
        if ($curLimit -ne $limit) {
            $newCompress = [regex]::Replace($newCompress, '"modelContextLimit"\s*:\s*\d+', ('"modelContextLimit": ' + $limit), 1)
            [void]$changes.Add("modelContextLimit $curLimit -> $limit (n_ctx=$nCtx, scale=$WindowScalePct%)")
        }
    } else {
        Write-SyncLog "compress has no modelContextLimit key, skipped (not auto-inserted)" 'warn'
    }

    $newCompress = Set-BlockNumber -Body $newCompress -Field 'nudgeGrowthTokens' -Target $targetGrowth `
        -ToleranceAbs 100 -ToleranceRatio 0.02 -Changes $changes -Label 'nudgeGrowthTokens'
    $newCompress = Set-BlockNumber -Body $newCompress -Field 'minPressureBenefitTokens' -Target $targetBenefit `
        -ToleranceAbs 100 -ToleranceRatio 0.02 -Changes $changes -Label 'minPressureBenefitTokens'

    if ($newCompress -ne $compressBody) {
        $raw = $raw.Remove($blk.CompressOpen, $compressBody.Length).Insert($blk.CompressOpen, $newCompress)
        $blk = Get-ProviderBlock -Text $raw
    }

    # ---------- 3. models entry: declare / context / output ----------
    $modelsBody = $raw.Substring($blk.ModelsOpen, $blk.ModelsClose - $blk.ModelsOpen + 1)
    $mPos = $modelsBody.IndexOf($modelKeyLit)

    if ($mPos -lt 0) {
        # not declared yet: insert an entry
        $indent = Get-LineIndent -Text $raw -AfterIndex $blk.ModelsOpen -Fallback '        '
        $entry = '"' + $escModel + '": { "context": ' + $nCtx + ', "output": ' + $outTok + ' }'
        $inner = $raw.Substring($blk.ModelsOpen + 1, $blk.ModelsClose - $blk.ModelsOpen - 1)
        if ($inner.Trim().Length -eq 0) {
            $snippet = "`r`n" + $indent + $entry + "`r`n" + $indent.Substring(0, [Math]::Max(0, $indent.Length - 2))
        } else {
            $snippet = "`r`n" + $indent + $entry + ','
        }
        $raw = $raw.Insert($blk.ModelsOpen + 1, $snippet)
        [void]$changes.Add("declared model $(Split-Path -Leaf $modelPath) (context=$nCtx, output=$outTok)")
    } else {
        $objOpen = $modelsBody.IndexOf('{', $mPos)
        $objClose = Find-MatchingBrace -Text $modelsBody -OpenIndex $objOpen
        $obj = $modelsBody.Substring($objOpen, $objClose - $objOpen + 1)
        $newObj = $obj

        $ctxMatch = [regex]::Match($newObj, '"context"\s*:\s*(\d+)')
        if ($ctxMatch.Success) {
            $curCtx = [int]$ctxMatch.Groups[1].Value
            if ($curCtx -ne $nCtx) {
                $newObj = [regex]::Replace($newObj, '"context"\s*:\s*\d+', ('"context": ' + $nCtx), 1)
                [void]$changes.Add("context $curCtx -> $nCtx")
            }
        } else {
            $newObj = $newObj.Insert(1, ' "context": ' + $nCtx + ',')
            [void]$changes.Add("added context = $nCtx")
        }

        $outMatch = [regex]::Match($newObj, '"output"\s*:\s*(\d+)')
        if ($outMatch.Success) {
            $curOut = [int]$outMatch.Groups[1].Value
            if ($curOut -ne $outTok) {
                $newObj = [regex]::Replace($newObj, '"output"\s*:\s*\d+', ('"output": ' + $outTok), 1)
                [void]$changes.Add("output $curOut -> $outTok")
            }
        } else {
            $newObj = $newObj.Insert(1, ' "output": ' + $outTok + ',')
            [void]$changes.Add("added output = $outTok")
        }

        if ($newObj -ne $obj) {
            $absOpen = $blk.ModelsOpen + $objOpen
            $raw = $raw.Remove($absOpen, $obj.Length).Insert($absOpen, $newObj)
        }
    }

    # ---------- 4. write only on real change ----------
    if ($raw -eq $original) {
        Write-SyncLog ("in sync (" + (Split-Path -Leaf $modelPath) + ", n_ctx=$nCtx, limit=$limit, growth=$targetGrowth, benefit=$targetBenefit)") 'debug'
    } else {
        try { $null = $raw | ConvertFrom-Json }
        catch {
            Write-SyncLog "generated JSON failed validation, nothing written: $($_.Exception.Message)" 'error'
            return
        }

        $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
        try { Copy-Item -LiteralPath $ConfigPath -Destination "$ConfigPath.bak-$stamp" -Force }
        catch { Write-SyncLog "backup failed, nothing written: $($_.Exception.Message)" 'error'; return }

        [System.IO.File]::WriteAllText($ConfigPath, $raw, $script:Utf8)
        Write-SyncLog ('config updated: ' + ($changes -join '; '))

        try {
            $r = Invoke-RestMethod -Method Post -Uri "http://127.0.0.1:$BiliPort/__bili/config/reload" -TimeoutSec 10
            Write-SyncLog ('reload ok: ' + ($r | ConvertTo-Json -Compress -Depth 4))
        } catch {
            Write-SyncLog "reload failed (bili down? config is on disk and applies next start): $($_.Exception.Message)" 'warn'
        }
    }

    # ---------- 5. DSH side: report drift, never edit YAML ----------
    if ($SkipDshCheck) { return }
    if (-not (Test-Path -LiteralPath $DshPatchPath)) {
        Write-SyncLog "DSH patch not found at $DshPatchPath, drift check skipped" 'debug'
        return
    }
    $dsh = [System.IO.File]::ReadAllText($DshPatchPath, [System.Text.Encoding]::UTF8)
    $idx = $dsh.IndexOf($modelPath)
    if ($idx -lt 0) {
        Write-SyncLog ("DSH patch does not mention " + (Split-Path -Leaf $modelPath) + " - add the model id there or the UI will not list it") 'warn'
        return
    }
    # baseURL sits a few lines ABOVE the model id, contextWindow/maxTokens below
    $start = [Math]::Max(0, $idx - 400)
    $win = $dsh.Substring($start, [Math]::Min(1100, $dsh.Length - $start))
    $issues = @()
    if ($win -notmatch ('contextWindow:\s*' + $nCtx)) { $issues += "contextWindow != $nCtx" }
    if ($win -notmatch ('maxTokens:\s*' + $outTok)) { $issues += "maxTokens != $outTok" }
    if ($win -notmatch ('baseURL:\s*http://127\.0\.0\.1:' + $UpstreamPort)) { $issues += "baseURL != port $UpstreamPort" }
    if ($issues.Count -gt 0) {
        Write-SyncLog ("DSH patch drift: " + ($issues -join ', ') + " - edit cordis.patch.yml, then restart DSH (patch reload)") 'warn'
    } else {
        Write-SyncLog "DSH patch in sync" 'debug'
    }

    # subagent-model-selection-settings.allowedModels holds its own copy of the
    # model id. A stale .gguf there keeps the old model selectable in the
    # subagent picker after a swap, and is easy to miss when only llm-pi-ai is
    # updated.
    $amIdx = $dsh.IndexOf('allowedModels:')
    if ($amIdx -ge 0) {
        $amLen = [Math]::Min(1500, $dsh.Length - $amIdx)
        $am = $dsh.Substring($amIdx, $amLen)
        $stale = @()
        foreach ($m in [regex]::Matches($am, 'model:\s*([^\r\n]+\.gguf)')) {
            $v = $m.Groups[1].Value.Trim()
            if ($v -ne $modelPath) { $stale += $v }
        }
        if ($stale.Count -gt 0) {
            Write-SyncLog ("DSH allowedModels still lists stale model(s): " + ($stale -join ', ') + " - update subagent-model-selection-settings.allowedModels too") 'warn'
        } elseif ($am.IndexOf($modelPath) -lt 0) {
            Write-SyncLog "DSH allowedModels does not list this model - subagents cannot pick it" 'warn'
        } else {
            Write-SyncLog "DSH allowedModels in sync" 'debug'
        }
    }
}

Invoke-WindowSync
