[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor 'Tls12'
New-Item -ItemType Directory -Force -Path 'C:\Program Files\certdeploy' | Out-Null
Invoke-WebRequest -UseBasicParsing -Uri 'https://ssl.redbit.net/v1/certdeploy.ps1' -OutFile 'C:\Program Files\certdeploy\certdeploy.ps1'
Unblock-File -Path 'C:\Program Files\certdeploy\certdeploy.ps1'
