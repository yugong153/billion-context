#Requires -Version 5.1
<#
  install-task.ps1
  ------------------------------------------------------------------
  Wire the window-sync watcher to the "user logon" trigger.

    powershell -NoProfile -ExecutionPolicy Bypass -File install-task.ps1
    powershell -NoProfile -ExecutionPolicy Bypass -File install-task.ps1 -Uninstall
#>
[CmdletBinding()]
param([switch]$Uninstall)

$taskName = 'BiliWindowSync'
$vbs = Join-Path $PSScriptRoot 'start-watch.vbs'
$psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'

if (-not (Test-Path -LiteralPath $psExe)) { throw "system PowerShell not found: $psExe" }

if ($Uninstall) {
    $t = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    if ($t) {
        Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
        Write-Host "unregistered scheduled task $taskName"
    } else { Write-Host "scheduled task $taskName does not exist" }
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -like '*bili-window-sync-watch.ps1*' } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force; Write-Host "stopped watcher $($_.ProcessId)" }
    return
}

if (-not (Test-Path -LiteralPath $vbs)) { throw "missing $vbs" }

$user = "$env:USERDOMAIN\$env:USERNAME"
$action = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument "`"$vbs`""
$trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
    -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew `
    -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
$principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited

Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger `
    -Settings $settings -Principal $principal -Force `
    -Description 'Sync llama-server n_ctx into the billion-context config and hot-reload (avoids 413 / window overestimate)' | Out-Null

Write-Host "registered scheduled task $taskName (runs at logon, no window)"
Start-ScheduledTask -TaskName $taskName
Start-Sleep -Seconds 6

$alive = Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -like '*bili-window-sync-watch.ps1*' }
if ($alive) {
    $pids = ($alive | ForEach-Object { $_.ProcessId }) -join ','
    Write-Host "watcher is running, PID=$pids"
} else {
    Write-Host 'WARNING: watcher did not start; run start-watch.vbs by hand to see the error'
}

Get-ScheduledTask -TaskName $taskName | Select-Object TaskName, State | Format-Table -AutoSize
