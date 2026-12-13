#Requires -Version 5.1
<#
  bili-window-sync-watch.ps1
  ------------------------------------------------------------------
  常驻守护：每 N 秒探测一次 llama-server 的 /props，一旦模型或 n_ctx 变了
  就调用 bili-window-sync.ps1 同步配置并热重载 bili。

  为什么需要常驻而不是只挂一次启动：
  LocModel 里切模型 / 改上下文，会重启 llama-server（新进程、新 -c），
  只在开机跑一次同步会立刻失配。这里按「实际 /props」收敛，跟谁拉起进程无关。

  手动跑：powershell -NoProfile -File bili-window-sync-watch.ps1
#>
[CmdletBinding()]
param(
    [int]$IntervalSeconds = 10,
    [int]$UpstreamPort = 8686,
    [int]$BiliPort = 18788,
    [string]$ConfigPath = (Join-Path $env:USERPROFILE '.config\billion-context\billion-context.json')
)

$syncScript = Join-Path $PSScriptRoot 'bili-window-sync.ps1'
if (-not (Test-Path -LiteralPath $syncScript)) { throw "缺少 $syncScript" }

# 单实例：已有一个守护在跑就直接退出
$created = $false
$mutex = [System.Threading.Mutex]::new($true, 'BiliWindowSyncWatcher', [ref]$created)
if (-not $created) { return }

try {
    while ($true) {
        try {
            & $syncScript -UpstreamPort $UpstreamPort -BiliPort $BiliPort -ConfigPath $ConfigPath -Quiet
        } catch { }
        Start-Sleep -Seconds $IntervalSeconds
    }
} finally {
    $mutex.ReleaseMutex()
    $mutex.Dispose()
}
