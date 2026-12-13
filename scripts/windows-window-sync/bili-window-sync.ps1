#Requires -Version 5.1
<#
  bili-window-sync.ps1   (PowerShell 5.1 / 7 通用)
  ------------------------------------------------------------------
  把本地 llama-server 的真实 n_ctx 同步进 billion-context 配置：
    1) providers["http://127.0.0.1:<port>"].models 里声明当前模型
    2) compress.modelContextLimit 对齐真实 n_ctx
    3) 只在真正变化时备份 + 写盘 + 热重载（幂等）

  只做「改数字 / 插一条模型条目」的文本级编辑，不整体重写 JSON，
  因此不会破坏格式、不会把 ["read"] 这种单元素数组写成字符串。

  用法：powershell -NoProfile -ExecutionPolicy Bypass -File bili-window-sync.ps1
#>
[CmdletBinding()]
param(
    [int]$UpstreamPort = 8686,
    [int]$BiliPort = 18788,
    [string]$ConfigPath = (Join-Path $env:USERPROFILE '.config\billion-context\billion-context.json'),
    [int]$MaxOutputTokens = 16384,
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'
$LogPath = Join-Path $env:USERPROFILE '.local\state\billion-context\window-sync.log'
$script:Utf8 = New-Object System.Text.UTF8Encoding($false)

function Write-SyncLog {
    param([string]$Message, [string]$Level = 'info')
    # debug = 心跳（如「已同步」）：Quiet 模式下不打印也不落盘，避免刷爆日志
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

    # ---------- 1. 探测本地推理服务 ----------
    $base = "http://127.0.0.1:$UpstreamPort"
    try { $props = Invoke-RestMethod -Uri "$base/props" -TimeoutSec 5 }
    catch { Write-SyncLog "上游 $base 不可达，跳过（不改配置）" 'debug'; return }

    $nCtx = 0
    $dg = $props.default_generation_settings
    if ($dg -and $dg.n_ctx) { $nCtx = [int]$dg.n_ctx }
    $modelPath = ''
    if ($props.model_path) { $modelPath = [string]$props.model_path }

    if ($nCtx -le 0 -or [string]::IsNullOrWhiteSpace($modelPath)) {
        Write-SyncLog "上游 $base 未返回有效 n_ctx / model_path，跳过" 'warn'; return
    }

    if (-not (Test-Path -LiteralPath $ConfigPath)) {
        Write-SyncLog "配置文件不存在：$ConfigPath" 'error'; return
    }

    $raw = [System.IO.File]::ReadAllText($ConfigPath, [System.Text.Encoding]::UTF8)
    $original = $raw

    $keyLit = '"http://127.0.0.1:' + $UpstreamPort + '"'
    $escModel = $modelPath.Replace('\', '\\')
    $modelKeyLit = '"' + $escModel + '"'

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
        Write-SyncLog "配置里没有 provider 键 $keyLit，请先在 bili 配置页加一次该地址" 'warn'; return
    }
    if ($blk.ModelsClose -lt 0 -or $blk.CompressClose -lt 0) {
        Write-SyncLog "provider 块缺少 models 或 compress 段，请先在配置页补一次" 'warn'; return
    }

    # ---------- 2. compress.modelContextLimit 对齐 ----------
    $curLimit = $null
    $compressBody = $raw.Substring($blk.CompressOpen, $blk.CompressClose - $blk.CompressOpen + 1)
    $limitMatch = [regex]::Match($compressBody, '"modelContextLimit"\s*:\s*(\d+)')
    if ($limitMatch.Success) {
        $curLimit = [int]$limitMatch.Groups[1].Value
        if ("$curLimit" -ne "$nCtx") {
            $newBody = [regex]::Replace($compressBody, '"modelContextLimit"\s*:\s*\d+', ('"modelContextLimit": ' + $nCtx), 1)
            $raw = $raw.Remove($blk.CompressOpen, $compressBody.Length).Insert($blk.CompressOpen, $newBody)
            [void]$changes.Add("modelContextLimit $curLimit -> $nCtx")
            $blk = Get-ProviderBlock -Text $raw
        }
    } else {
        Write-SyncLog "compress 段里没有 modelContextLimit 键，跳过该项（不会自动插入）" 'warn'
    }

    # ---------- 3. 模型声明 / context 对齐 ----------
    $modelsBody = $raw.Substring($blk.ModelsOpen, $blk.ModelsClose - $blk.ModelsOpen + 1)
    $mPos = $modelsBody.IndexOf($modelKeyLit)

    if ($mPos -lt 0) {
        # 未声明：插一条
        $indent = Get-LineIndent -Text $raw -AfterIndex $blk.ModelsOpen -Fallback '        '
        $entry = '"' + $escModel + '": { "context": ' + $nCtx + ', "output": ' + $outTok + ' }'
        $inner = $raw.Substring($blk.ModelsOpen + 1, $blk.ModelsClose - $blk.ModelsOpen - 1)
        if ($inner.Trim().Length -eq 0) {
            $snippet = "`r`n" + $indent + $entry + "`r`n" + $indent.Substring(0, [Math]::Max(0, $indent.Length - 2))
        } else {
            $snippet = "`r`n" + $indent + $entry + ','
        }
        $raw = $raw.Insert($blk.ModelsOpen + 1, $snippet)
        [void]$changes.Add("声明模型 $(Split-Path -Leaf $modelPath)（context=$nCtx, output=$outTok）")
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
            [void]$changes.Add("补 context = $nCtx")
        }
        if ($newObj -ne $obj) {
            $absOpen = $blk.ModelsOpen + $objOpen
            $raw = $raw.Remove($absOpen, $obj.Length).Insert($absOpen, $newObj)
        }
    }

    if ($raw -eq $original) {
        Write-SyncLog ("已同步（" + (Split-Path -Leaf $modelPath) + ", n_ctx=$nCtx）") 'debug'
        return
    }

    # ---------- 4. 校验 → 备份 → 写盘 ----------
    try { $null = $raw | ConvertFrom-Json }
    catch {
        Write-SyncLog "生成的 JSON 校验失败，已放弃写入：$($_.Exception.Message)" 'error'; return
    }

    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    try { Copy-Item -LiteralPath $ConfigPath -Destination "$ConfigPath.bak-$stamp" -Force }
    catch { Write-SyncLog "备份失败，放弃写入：$($_.Exception.Message)" 'error'; return }

    [System.IO.File]::WriteAllText($ConfigPath, $raw, $script:Utf8)
    Write-SyncLog ('配置已更新：' + ($changes -join '；'))

    # ---------- 5. 热重载 ----------
    try {
        $r = Invoke-RestMethod -Method Post -Uri "http://127.0.0.1:$BiliPort/__bili/config/reload" -TimeoutSec 10
        Write-SyncLog ('热重载 ok：' + ($r | ConvertTo-Json -Compress -Depth 4))
    } catch {
        Write-SyncLog "热重载失败（bili 可能未启动，配置已落盘，下次启动生效）：$($_.Exception.Message)" 'warn'
    }
}

Invoke-WindowSync
