# Installs PhoneLink Call Recorder for the current user (no admin rights) and starts it now.
# Two independent ways to start, so it survives reboots and crashes:
#   1) Task Scheduler: at logon (+1 min) and a check every 10 minutes (a second copy exits at once);
#   2) the classic Run key in the registry.
$vbs  = Join-Path $PSScriptRoot 'Start-CallRecorder.vbs'
$task = 'PhoneLink Call Recorder'
$user = "$env:USERDOMAIN\$env:USERNAME"

$action   = @(New-ScheduledTaskAction -Execute 'wscript.exe' -Argument "`"$vbs`"")
# Optional transcription (needs TranscribeHost in config.json); exits at once when not configured
$tvbs = Join-Path $PSScriptRoot 'Start-Transcriber.vbs'
if (Test-Path $tvbs) { $action += New-ScheduledTaskAction -Execute 'wscript.exe' -Argument "`"$tvbs`"" }
$atLogon  = New-ScheduledTaskTrigger -AtLogOn -User $user; $atLogon.Delay = 'PT1M'
$every10  = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 10)
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
            -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew
$principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
Register-ScheduledTask -TaskName $task -Action $action -Trigger $atLogon, $every10 -Settings $settings -Principal $principal `
  -Description 'Records Phone Link calls: starts at logon and checks every 10 minutes' -Force | Out-Null

Set-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -Name 'CallRecorder' -Value "wscript.exe `"$vbs`""

Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object CommandLine -like '*CallRecorder.ps1*' |
  ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
Start-ScheduledTask -TaskName $task
Write-Host "Installed: task '$task' (at logon + every 10 min) and Run key. Running now. Log: CallRecorder.log"
