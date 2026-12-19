[Net.ServicePointManager]::SecurityProtocol = 'Tls12'
New-Item -ItemType Directory -Force 'C:\Program Files\certdeploy' | Out-Null
Set-Location 'C:\Program Files\certdeploy'
Invoke-WebRequest https://ssl.redbit.net/v1/certdeploy.ps1 -UseBasicParsing -OutFile certdeploy.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\certdeploy.ps1 -Setup
