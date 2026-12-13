#Requires -Version 5.1
<#
  bili-window-sync-watch.ps1
  ------------------------------------------------------------------
  Long-running guard: poll llama-server's /props every N seconds and, when the
  served model or its n_ctx changed, call bili-window-sync.ps1 to patch the
  bili config and hot-reload it.

  Why a watcher instead of a one-shot at logon:
  switching models or context in LocModel / LM Studio restarts llama-server
  (new process, new -c), so a single boot-time sync goes stale immediately.
  This converges on whatever /props actually reports, no matter who spawned it.

  Manual run: powershell -NoProfile -File bili-window-sync-watch.ps1
#>
[CmdletBinding()]
param(
    [int]$IntervalSeconds = 10,
    [int]$UpstreamPort = 8686,
    [int]$BiliPort = 18788,
    [string]$ConfigPath = (Join-Path $env:USERPROFILE '.config\billion-context\billion-context.json')
)

$syncScript = Join-Path $PSScriptRoot 'bili-window-sync.ps1'
if (-not (Test-Path -LiteralPath $syncScript)) { throw "missing $syncScript" }

# single instance: bail out if a watcher is already running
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
