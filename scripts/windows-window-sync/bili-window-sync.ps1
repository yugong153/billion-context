#Requires -Version 5.1
<#
  bili-window-sync.ps1   (PowerShell 5.1 / 7)
  ------------------------------------------------------------------
  Push the real n_ctx of a local llama-server into billion-context:
    1) declare the served model under providers["http://127.0.0.1:<port>"].models
    2) line compress.modelContextLimit up with that n_ctx (optionally scaled)
    3) only on a real change: backup + write + hot reload (idempotent)

  Edits are textual (digits replaced, one model entry inserted); the JSON is
  never re-serialised, so a single-element array such as ["read"] stays an
  array and key order is preserved.

  Kept pure ASCII on purpose: Windows PowerShell 5.1 decodes BOM-less UTF-8 as
  ANSI, so any non-ASCII byte in this file would break parsing on a stock box.

  Usage:
    powershell -NoProfile -ExecutionPolicy Bypass -File bili-window-sync.ps1
    powershell ... -UpstreamPort 8080 -BiliPort 18787 -WindowScalePct 85
#>
[CmdletBinding()]
param(
    [int]$UpstreamPort = 8686,
    [int]$BiliPort = 18788,
    [string]$ConfigPath = (Join-Path $env:USERPROFILE '.config\billion-context\billion-context.json'),
    [int]$MaxOutputTokens = 16384,
    # bili estimates tokens well below what llama-server actually counts (measured:
    # ~103k estimated outbound vs 135.6k n_ctx reported for the same request, i.e.
    # ~31% low), so judge against a scaled-down window. Only
    # compress.modelContextLimit is scaled; models.<m>.context keeps the real
    # n_ctx. Override the default with env var BILI_WINDOW_SCALE_PCT.
    [int]$WindowScalePct = $(if ($env:BILI_WINDOW_SCALE_PCT) { [int]$env:BILI_WINDOW_SCALE_PCT } else { 100 }),
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'
$LogPath = Join-Path $env:USERPROFILE '.local\state\billion-context\window-sync.log'
$script:Utf8 = New-Object System.Text.UTF8Encoding($false)

function Write-SyncLog {
    param([string]$Message, [string]$Level = 'info')
    # debug = heartbeat (e.g. "in sync"): never printed and never logged in Quiet mode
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

function Invoke-WindowSync {

    # ---------- 1. probe the local inference server ----------
    $base = "http://127.0.0.1:$UpstreamPort"
    try { $props = Invoke-RestMethod -Uri "$base/props" -TimeoutSec 5 }
    catch { Write-SyncLog "upstream $base unreachable, nothing to do" 'debug'; return }

    $nCtx = 0
    $dg = $props.default_generation_settings
    if ($dg -and $dg.n_ctx) { $nCtx = [int]$dg.n_ctx }
    $modelPath = ''
    if ($props.model_path) { $modelPath = [string]$props.model_path }

    if ($nCtx -le 0 -or [string]::IsNullOrWhiteSpace($modelPath)) {
        Write-SyncLog "upstream $base returned no usable n_ctx / model_path, skip" 'warn'; return
    }

    if (-not (Test-Path -LiteralPath $ConfigPath)) {
        Write-SyncLog "config not found: $ConfigPath" 'error'; return
    }

    $raw = [System.IO.File]::ReadAllText($ConfigPath, [System.Text.Encoding]::UTF8)
    $original = $raw

    $keyLit = '"http://127.0.0.1:' + $UpstreamPort + '"'
    $escModel = $modelPath.Replace('\', '\\')
    $modelKeyLit = '"' + $escModel + '"'

    # the number bili judges "too big yet?" against, shrunk to absorb its undercount
    $limit = [int][Math]::Round($nCtx * $WindowScalePct / 100)
    $outTok = [Math]::Min($MaxOutputTokens, [Math]::Max(1024, [int][Math]::Floor($nCtx / 4)))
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
        Write-SyncLog "no provider key $keyLit in config; add that baseUrl once in the bili config page first" 'warn'; return
    }
    if ($blk.ModelsClose -lt 0 -or $blk.CompressClose -lt 0) {
        Write-SyncLog "provider block lacks a models or compress section; add it once in the config page first" 'warn'; return
    }

    # ---------- 2. line up compress.modelContextLimit ----------
    $curLimit = $null
    $compressBody = $raw.Substring($blk.CompressOpen, $blk.CompressClose - $blk.CompressOpen + 1)
    $limitMatch = [regex]::Match($compressBody, '"modelContextLimit"\s*:\s*(\d+)')
    if ($limitMatch.Success) {
        $curLimit = [int]$limitMatch.Groups[1].Value
        if ("$curLimit" -ne "$limit") {
            $newBody = [regex]::Replace($compressBody, '"modelContextLimit"\s*:\s*\d+', ('"modelContextLimit": ' + $limit), 1)
            $raw = $raw.Remove($blk.CompressOpen, $compressBody.Length).Insert($blk.CompressOpen, $newBody)
            [void]$changes.Add("modelContextLimit $curLimit -> $limit (n_ctx=$nCtx, scale=$WindowScalePct%)")
            $blk = Get-ProviderBlock -Text $raw
        }
    } else {
        Write-SyncLog "compress section has no modelContextLimit key, skipping that item (never inserted)" 'warn'
    }

    # ---------- 3. model declaration / context ----------
    $modelsBody = $raw.Substring($blk.ModelsOpen, $blk.ModelsClose - $blk.ModelsOpen + 1)
    $mPos = $modelsBody.IndexOf($modelKeyLit)

    if ($mPos -lt 0) {
        # not declared yet: insert one entry
        $indent = Get-LineIndent -Text $raw -AfterIndex $blk.ModelsOpen -Fallback '        '
        $entry = '"' + $escModel + '": { "context": ' + $nCtx + ', "output": ' + $outTok + ' }'
        $inner = $raw.Substring($blk.ModelsOpen + 1, $blk.ModelsClose - $blk.ModelsOpen - 1)
        if ($inner.Trim().Length -eq 0) {
            $snippet = "`r`n" + $indent + $entry + "`r`n" + $indent.Substring(0, [Math]::Max(0, $indent.Length - 2))
        } else {
            $snippet = "`r`n" + $indent + $entry + ','
        }
        $raw = $raw.Insert($blk.ModelsOpen + 1, $snippet)
        [void]$changes.Add("declared $(Split-Path -Leaf $modelPath) (context=$nCtx, output=$outTok)")
    } else {
        $objOpen = $modelsBody.IndexOf('{', $mPos)
        $objClose = Find-MatchingBrace -Text $modelsBody -OpenIndex $objOpen
        $obj = $modelsBody.Substring($objOpen, $objClose - $objOpen + 1)
        $newObj = $obj
        $ctxMatch = [regex]::Match($obj, '"context"\s*:\s*(\d+)')
        if ($ctxMatch.Success) {
            $curCtx = [int]$ctxMatch.Groups[1].Value
            if ("$curCtx" -ne "$nCtx") {
                $newObj = [regex]::Replace($obj, '"context"\s*:\s*\d+', ('"context": ' + $nCtx), 1)
                [void]$changes.Add("context $curCtx -> $nCtx")
            }
        } else {
            $newObj = $obj.Insert(1, ' "context": ' + $nCtx + ',')
            [void]$changes.Add("added context = $nCtx")
        }
        if ($newObj -ne $obj) {
            $absOpen = $blk.ModelsOpen + $objOpen
            $raw = $raw.Remove($absOpen, $obj.Length).Insert($absOpen, $newObj)
        }
    }

    if ($raw -eq $original) {
        Write-SyncLog ("in sync (" + (Split-Path -Leaf $modelPath) + ", n_ctx=$nCtx, limit=$limit)") 'debug'
        return
    }

    # ---------- 4. validate -> backup -> write ----------
    try { $null = $raw | ConvertFrom-Json }
    catch {
        Write-SyncLog "generated JSON failed validation, write aborted: $($_.Exception.Message)" 'error'; return
    }

    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    try { Copy-Item -LiteralPath $ConfigPath -Destination "$ConfigPath.bak-$stamp" -Force }
    catch { Write-SyncLog "backup failed, write aborted: $($_.Exception.Message)" 'error'; return }

    [System.IO.File]::WriteAllText($ConfigPath, $raw, $script:Utf8)
    Write-SyncLog ('config updated: ' + ($changes -join '; '))

    # ---------- 5. hot reload ----------
    try {
        $r = Invoke-RestMethod -Method Post -Uri "http://127.0.0.1:$BiliPort/__bili/config/reload" -TimeoutSec 10
        Write-SyncLog ('reload ok: ' + ($r | ConvertTo-Json -Compress -Depth 4))
    } catch {
        Write-SyncLog "reload failed (bili may be down; config is on disk and applies on next start): $($_.Exception.Message)" 'warn'
    }
}

Invoke-WindowSync
