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
  at the same ratio they had when they were found to work (24000/111411 and
  12000/111411, ~21.54% / 10.77%). Use -SkipRatios to leave them hand-tuned.

  Percent fields (maxContextLimit / emergencyThresholdPercent) are left alone:
  they already scale with modelContextLimit.

  Why (5): bili reads the window from ITS config; DSH reads it from
  cordis.patch.yml. If the two disagree the UI shows one number and the proxy
  enforces another. This script cannot safely rewrite YAML, so it only warns.

  Usage:
    powershell -NoProfile -ExecutionPolicy Bypass -File bili-window-sync.ps1
    powershell ... -WindowScalePct 85
    powershell ... -UpstreamPort 18080 -SkipDshCheck
    powershell ... -SkipOutput -SkipRatios -Strict

  WindowScalePct: 0 = auto (inherit modelContextLimit / n_ctx from the
  current config; falls back to 100 when no current limit exists).
  Env fallback: BILI_WINDOW_SCALE_PCT (0 = auto).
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
    # the true n_ctx. 0 = auto: inherit the current config ratio.
    [int]$WindowScalePct = $(if ($env:BILI_WINDOW_SCALE_PCT) { [int]$env:BILI_WINDOW_SCALE_PCT } else { 0 }),
    # Ratios observed to behave correctly on a 111411 window (24000 / 12000).
    # Use exact fractions; 0.2154 / 0.1077 truncate to 23998 / 11999.
    [double]$GrowthRatio = (24000.0 / 111411.0),
    [double]$BenefitRatio = (12000.0 / 111411.0),
    [switch]$SkipOutput,
    [switch]$SkipRatios,
    [switch]$SkipDshCheck,
    [switch]$Strict,
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'
$LogPath = Join-Path $env:USERPROFILE '.local\state\billion-context\window-sync.log'
$script:Utf8 = New-Object System.Text.UTF8Encoding($false)
$script:HadWarning = $false

function Write-SyncLog {
    param([string]$Message, [string]$Level = 'info')
    # debug = heartbeat ("already in sync"): suppressed in Quiet mode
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

    if ($UpstreamPort -lt 1 -or $UpstreamPort -gt 65535) { Write-SyncLog "UpstreamPort out of range: $UpstreamPort" 'error'; return }
    if ($BiliPort -lt 1 -or $BiliPort -gt 65535) { Write-SyncLog "BiliPort out of range: $BiliPort" 'error'; return }
    if ($WindowScalePct -lt 0 -or $WindowScalePct -gt 100) { Write-SyncLog "WindowScalePct must be 0 (auto) or 1..100; got $WindowScalePct" 'error'; return }
    if ($MaxOutputTokens -le 0) { Write-SyncLog "MaxOutputTokens must be > 0; got $MaxOutputTokens" 'error'; return }
    if ($GrowthRatio -le 0 -or $GrowthRatio -gt 1) { Write-SyncLog "GrowthRatio must be in (0,1]; got $GrowthRatio" 'error'; return }
    if ($BenefitRatio -le 0 -or $BenefitRatio -gt 1) { Write-SyncLog "BenefitRatio must be in (0,1]; got $BenefitRatio" 'error'; return }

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
        $open = $Text.IndexOf('{', $keyPos + $keyLit.Length)
        if ($open -lt 0) { return $null }
        $close = Find-MatchingBrace -Text $Text -OpenIndex $open
        if ($close -lt 0) { return $null }
        $blockEnd = $close + 1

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

    # Resolve 0 = auto: inherit the current config's modelContextLimit / old n_ctx
    # ratio. This keeps an existing 85% headroom when -WindowScalePct is omitted.
    # A new model path has no old ratio, so auto falls back to 100% and warns.
    if ($WindowScalePct -eq 0) {
        $curLimitForScale = $null
        $curCompressForScale = $raw.Substring($blk.CompressOpen, $blk.CompressClose - $blk.CompressOpen + 1)
        $mNum = [regex]::Match($curCompressForScale, '"modelContextLimit"\s*:\s*(\d+)')
        $mPct = [regex]::Match($curCompressForScale, '"modelContextLimit"\s*:\s*"(\d+(?:\.\d+)?)%"')
        if ($mNum.Success) { $curLimitForScale = [int]$mNum.Groups[1].Value }
        elseif ($mPct.Success) { $WindowScalePct = [int][Math]::Round([double]$mPct.Groups[1].Value) }

        if ($null -ne $curLimitForScale -and $nCtx -gt 0) {
            $oldCtx = $null
            $modelsSlice = $raw.Substring($blk.ModelsOpen, $blk.ModelsClose - $blk.ModelsOpen + 1)
            $oldPos = $modelsSlice.IndexOf($modelKeyLit)
            if ($oldPos -ge 0) {
                $oldOpen = $modelsSlice.IndexOf('{', $oldPos)
                $oldClose = Find-MatchingBrace -Text $modelsSlice -OpenIndex $oldOpen
                if ($oldOpen -ge 0 -and $oldClose -gt $oldOpen) {
                    $oldObj = $modelsSlice.Substring($oldOpen, $oldClose - $oldOpen + 1)
                    $oldCtxMatch = [regex]::Match($oldObj, '"context"\s*:\s*(\d+)')
                    if ($oldCtxMatch.Success) { $oldCtx = [int]$oldCtxMatch.Groups[1].Value }
                }
            }
            if ($null -ne $oldCtx -and $oldCtx -gt 0) {
                $WindowScalePct = [int][Math]::Round($curLimitForScale / $oldCtx * 100)
                if ($WindowScalePct -gt 100) {
                    Write-SyncLog "auto scale $WindowScalePct% > 100% (old context $oldCtx, limit $curLimitForScale); capped at 100%" 'warn'
                    $WindowScalePct = 100
                }
            } else {
                Write-SyncLog "new model path; auto scale defaults to 100% - pass -WindowScalePct to keep a margin" 'warn'
                $WindowScalePct = 100
            }
        }
        if ($WindowScalePct -le 0) { $WindowScalePct = 100 }
        $limit = [int][Math]::Round($nCtx * $WindowScalePct / 100)
        $targetGrowth = [int][Math]::Round($limit * $GrowthRatio)
        $targetBenefit = [int][Math]::Round($limit * $BenefitRatio)
        Write-SyncLog ("window scale auto: $WindowScalePct% (limit=$limit)") 'debug'
    }

    # ---------- 2. compress.* (single pass, one write-back) ----------
    $compressBody = $raw.Substring($blk.CompressOpen, $blk.CompressClose - $blk.CompressOpen + 1)
    $newCompress = $compressBody
    $ratioLimit = $null

    if ($newCompress -match '"modelContextLimit"\s*:\s*(\d+)') {
        $curLimit = [int]$Matches[1]
        $ratioLimit = $limit
        if ($curLimit -ne $limit) {
            $newCompress = [regex]::Replace($newCompress, '"modelContextLimit"\s*:\s*\d+', ('"modelContextLimit": ' + $limit), 1)
            [void]$changes.Add("modelContextLimit $curLimit -> $limit (n_ctx=$nCtx, scale=$WindowScalePct%)")
        }
    } elseif ($newCompress -match '"modelContextLimit"\s*:\s*"(\d+(?:\.\d+)?)%"') {
        $pct = [double]$Matches[1]
        if ($pct -le 0 -or $pct -gt 100) {
            Write-SyncLog "modelContextLimit percentage out of range: $pct%" 'warn'
        } else {
            $ratioLimit = [int][Math]::Round($nCtx * $pct / 100)
            Write-SyncLog ("modelContextLimit is a percentage ($pct%); left unchanged, ratios use effective limit $ratioLimit") 'debug'
            if ($WindowScalePct -gt 0 -and [Math]::Abs($WindowScalePct - $pct) -gt 0.5) {
                Write-SyncLog ("-WindowScalePct=$WindowScalePct% conflicts with config $pct%; percentage wins for ratios") 'warn'
            }
        }
    } else {
        Write-SyncLog "compress has no numeric/percentage modelContextLimit key; ratios not recalculated" 'warn'
    }

    if (-not $SkipRatios -and $null -ne $ratioLimit) {
        $targetGrowth = [int][Math]::Round($ratioLimit * $GrowthRatio)
        $targetBenefit = [int][Math]::Round($ratioLimit * $BenefitRatio)
        $newCompress = Set-BlockNumber -Body $newCompress -Field 'nudgeGrowthTokens' -Target $targetGrowth `
            -ToleranceAbs 100 -ToleranceRatio 0.02 -Changes $changes -Label 'nudgeGrowthTokens'
        $newCompress = Set-BlockNumber -Body $newCompress -Field 'minPressureBenefitTokens' -Target $targetBenefit `
            -ToleranceAbs 100 -ToleranceRatio 0.02 -Changes $changes -Label 'minPressureBenefitTokens'
    } elseif ($SkipRatios) {
        Write-SyncLog "ratio sync skipped (-SkipRatios)" 'debug'
    }

    # These two are absolute too; they do not scale with the window. Warn (do not
    # rewrite) when they look oversized for a smaller model window.
    if ($null -ne $ratioLimit -and $ratioLimit -gt 0) {
        $preserveMatch = [regex]::Match($newCompress, '"preserveRecentTokens"\s*:\s*(\d+)')
        if ($preserveMatch.Success) {
            $preserve = [int]$preserveMatch.Groups[1].Value
            if ($preserve -gt ($ratioLimit * 0.25)) {
                Write-SyncLog "preserveRecentTokens=$preserve is >25% of effective window $ratioLimit; consider lowering it for this window" 'warn'
            }
        }
        $minRangeMatch = [regex]::Match($newCompress, '"minCompressRangeChars"\s*:\s*(\d+)')
        if ($minRangeMatch.Success) {
            $minChars = [int]$minRangeMatch.Groups[1].Value
            if (($minChars / 4) -gt ($ratioLimit * 0.15)) {
                Write-SyncLog ("minCompressRangeChars=$minChars (~" + [int]($minChars / 4) + " tok) is >15% of effective window $ratioLimit; consider lowering it") 'warn'
            }
        }
    }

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
            $childIndent = $indent + '  '
            $snippet = "`r`n" + $childIndent + $entry + "`r`n" + $indent
        } else {
            $snippet = "`r`n" + $indent + $entry + ','
        }
        $raw = $raw.Insert($blk.ModelsOpen + 1, $snippet)
        [void]$changes.Add("declared model $(Split-Path -Leaf $modelPath) (context=$nCtx, output=$outTok)")
    } else {
        $objOpen = $modelsBody.IndexOf('{', $mPos)
        $objClose = Find-MatchingBrace -Text $modelsBody -OpenIndex $objOpen
        if ($objOpen -lt 0 -or $objClose -lt 0 -or $objClose -le $objOpen) {
            Write-SyncLog "models entry for $modelKeyLit is malformed; skipped" 'error'
            return
        }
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
            $objInner = $newObj.Substring(1, $newObj.Length - 2)
            if ([string]::IsNullOrWhiteSpace($objInner)) {
                $newObj = '{ "context": ' + $nCtx + ' }'
            } else {
                $newObj = $newObj.Insert(1, ' "context": ' + $nCtx + ',')
            }
            [void]$changes.Add("added context = $nCtx")
        }

        if ($SkipOutput) {
            Write-SyncLog "output sync skipped (-SkipOutput)" 'debug'
        } else {
            $outMatch = [regex]::Match($newObj, '"output"\s*:\s*(\d+)')
            if ($outMatch.Success) {
                $curOut = [int]$outMatch.Groups[1].Value
                if ($curOut -ne $outTok) {
                    $newObj = [regex]::Replace($newObj, '"output"\s*:\s*\d+', ('"output": ' + $outTok), 1)
                    [void]$changes.Add("output $curOut -> $outTok")
                }
            } else {
                $objInner = $newObj.Substring(1, $newObj.Length - 2)
                if ([string]::IsNullOrWhiteSpace($objInner)) {
                    $newObj = '{ "output": ' + $outTok + ' }'
                } else {
                    $newObj = $newObj.Insert(1, ' "output": ' + $outTok + ',')
                }
                [void]$changes.Add("added output = $outTok")
            }
        }

        if ($newObj -ne $obj) {
            $absOpen = $blk.ModelsOpen + $objOpen
            $raw = $raw.Remove($absOpen, $obj.Length).Insert($absOpen, $newObj)
        }
    }

    # ---------- 4. write only on real change ----------
    if ($raw -eq $original) {
        $shownLimit = if ($null -ne $ratioLimit) { $ratioLimit } else { $limit }
        Write-SyncLog ("in sync (" + (Split-Path -Leaf $modelPath) + ", n_ctx=$nCtx, limit=$shownLimit, growth=$targetGrowth, benefit=$targetBenefit)") 'debug'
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
    # Prefer the llm-pi-ai entry (it owns the model list); fall back to a local window.
    $anchor = $dsh.LastIndexOf('- id: llm-pi-ai', $idx)
    $start = if ($anchor -ge 0) { $anchor } else { [Math]::Max(0, $idx - 400) }
    $win = $dsh.Substring($start, [Math]::Min(6000, $dsh.Length - $start))
    $issues = @()
    if ($win -notmatch ('contextWindow:\s*' + $nCtx + '(?=\s|$)')) { $issues += "contextWindow != $nCtx" }
    if (-not $SkipOutput) {
        if ($win -notmatch ('maxTokens:\s*' + $outTok + '(?=\s|$)')) { $issues += "maxTokens != $outTok" }
    }
    if ($win -notmatch ('baseURL:\s*http://127\.0\.0\.1:' + $UpstreamPort + '(?=[:/\s]|$)')) { $issues += "baseURL != port $UpstreamPort" }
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
        $amLen = [Math]::Min(4000, $dsh.Length - $amIdx)
        $am = $dsh.Substring($amIdx, $amLen)
        $amNorm = $am.Replace('/', '\')
        $stale = @()
        foreach ($m in [regex]::Matches($am, 'model:\s*([^\r\n]+\.gguf)')) {
            $v = $m.Groups[1].Value.Trim().Trim([char[]]@('"', "'"))
            if ($v.Replace('/', '\') -ne $modelPath) { $stale += $v }
        }
        if ($stale.Count -gt 0) {
            Write-SyncLog ("DSH allowedModels still lists stale model(s): " + ($stale -join ', ') + " - update subagent-model-selection-settings.allowedModels too") 'warn'
        } elseif ($amNorm.IndexOf($modelPath) -lt 0) {
            Write-SyncLog "DSH allowedModels does not list this model - subagents cannot pick it" 'warn'
        } else {
            Write-SyncLog "DSH allowedModels in sync" 'debug'
        }
    }
}

Invoke-WindowSync
if ($Strict -and $script:HadWarning) { exit 1 }
