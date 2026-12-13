' Launch the bili window-sync watcher with no visible window.
' Invoked by scheduled task "BiliWindowSync" at user logon.
Option Explicit
Dim sh, fso, ps1, exe, cmd
Set sh = CreateObject("WScript.Shell")
Set fso = CreateObject("Scripting.FileSystemObject")

ps1 = fso.BuildPath(fso.GetParentFolderName(WScript.ScriptFullName), "bili-window-sync-watch.ps1")
If Not fso.FileExists(ps1) Then WScript.Quit 1

exe = sh.ExpandEnvironmentStrings("%SystemRoot%") & "\System32\WindowsPowerShell\v1.0\powershell.exe"
cmd = """" & exe & """ -NoProfile -NonInteractive -ExecutionPolicy Bypass -File """ & ps1 & """"
sh.Run cmd, 0, False
