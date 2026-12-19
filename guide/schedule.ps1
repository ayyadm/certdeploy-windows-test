$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\certdeploy\certdeploy.ps1"'
$triggers = (New-ScheduledTaskTrigger -Daily -At '03:17'), (New-ScheduledTaskTrigger -Daily -At '15:17')
$principal = New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -LogonType ServiceAccount -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable
Register-ScheduledTask -TaskName 'certdeploy' -Action $action -Trigger $triggers -Principal $principal -Settings $settings -Force
