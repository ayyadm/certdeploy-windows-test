Unregister-ScheduledTask -TaskName certdeploy -Confirm:$false; Set-Location C:\; Remove-Item -Recurse -Force 'C:\Program Files\certdeploy', 'C:\ProgramData\certdeploy'
