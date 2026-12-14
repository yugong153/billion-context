<#
  bili-window-sync-watch.ps1
  ------------------------------------------------------------------
  Watches DSH's profile configuration and keeps billion-context in sync.

  DSH's cordis.patch.yml is the source of truth for local providers:
  baseURL, model id, contextWindow and maxTokens. The sync script mirrors
  every local provider into bili (creating missing provider blocks), so a
  port/model change in DSH is picked up without touching the engine API.

  Runs every N seconds. Single instance via the BiliWindowSync mutex.

  Manual run: pwsh -File bili-window-sync-watch.ps1
#>
[CmdletBinding()]
param(
    [int]$IntervalSeconds = 10,
    [int]$BiliPort = 18788,
    [string]$ConfigPath = (Join-Path $env:USERPROFILE '.config\billion-context\billion-context.json'),
    [string]$DshPatchPath = (Join-Path $env:USERPROFILE '.dsh\profiles\desktop\cordis.patch.yml')
)

$syncScript = Join-Path $PSScriptRoot 'bili-window-sync.ps1'
if (-not (Test-Path -LiteralPath $syncScript)) { throw "missing $syncScript" }

# Single instance: if a watcher is already running, exit.
$created = $false
$mutex = [System.Threading.Mutex]::new($true, 'BiliWindowSync', [ref]$created)
if (-not $created) { return }

try {
    while ($true) {
        try {
            & $syncScript -BiliPort $BiliPort -ConfigPath $ConfigPath -DshPatchPath $DshPatchPath -Quiet
        } catch { }
        Start-Sleep -Seconds $IntervalSeconds
    }
} finally {
    $mutex.ReleaseMutex()
    $mutex.Dispose()
}
