#Requires -Version 5.1
<#
  install-task.ps1
  ------------------------------------------------------------------
  把 bili 窗口同步守护挂到「用户登录」触发点上。

    powershell -NoProfile -ExecutionPolicy Bypass -File install-task.ps1
    powershell -NoProfile -ExecutionPolicy Bypass -File install-task.ps1 -Uninstall
#>
[CmdletBinding()]
param([switch]$Uninstall)

$taskName = 'BiliWindowSync'
$vbs = Join-Path $PSScriptRoot 'start-watch.vbs'
$psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'

if (-not (Test-Path -LiteralPath $psExe)) { throw "找不到系统 PowerShell：$psExe" }

if ($Uninstall) {
    $t = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    if ($t) {
        Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
        Write-Host "已卸载计划任务 $taskName"
    } else { Write-Host "计划任务 $taskName 不存在" }
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -like '*bili-window-sync-watch.ps1*' } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force; Write-Host "已停止守护进程 $($_.ProcessId)" }
    return
}

if (-not (Test-Path -LiteralPath $vbs)) { throw "缺少 $vbs" }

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
    -Description '把 llama-server 实际 n_ctx 同步进 billion-context 配置并热重载（消除 413/窗口高估）' | Out-Null

Write-Host "已注册计划任务 $taskName（登录时启动，无窗口）"
Start-ScheduledTask -TaskName $taskName
Start-Sleep -Seconds 6

$alive = Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -like '*bili-window-sync-watch.ps1*' }
if ($alive) {
    $pids = ($alive | ForEach-Object { $_.ProcessId }) -join ','
    Write-Host "守护进程在跑，PID=$pids"
} else {
    Write-Host '警告：守护进程没起来，手动跑 vbs 看报错'
}

Get-ScheduledTask -TaskName $taskName | Select-Object TaskName, State | Format-Table -AutoSize
