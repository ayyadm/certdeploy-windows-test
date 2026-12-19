& {
  $ErrorActionPreference = 'Stop'
  function Ask($Question, $Pattern, $Hint, [switch] $Hidden) {
    while ($true) {
      $answer = Read-Host $Question -AsSecureString:$Hidden
      if ($Hidden) { $answer = (New-Object Net.NetworkCredential('', $answer)).Password }
      if ($answer.Trim() -match $Pattern) { return $answer.Trim() }
      Write-Host $Hint
    }
  }
  $token = Ask 'Your deploy token (right-click pastes, and it stays hidden)' '^ck_deploy_\S+$' 'A deploy token starts with ck_deploy_.' -Hidden
  $certificate = Ask 'The certificate ID: the last number in its page address, such as 12 in /certificates/12' '^[0-9]+$' 'It is a number, such as 12.'
  $name = Ask 'A name for it, such as example.com' '^[A-Za-z0-9][A-Za-z0-9._-]*$' 'Use letters, numbers, dots and hyphens.'
  $site = Ask 'The IIS site that uses it, as IIS Manager shows it, or Enter for none' '' ''
  $settings = 'server=https://ssl.redbit.net', "token=$token", "certificate=$certificate"
  if ($site) { $settings += "site=$site" }
  $null = New-Item -ItemType Directory -Force 'C:\ProgramData\certdeploy'
  $null = icacls 'C:\ProgramData\certdeploy' /setowner '*S-1-5-32-544'
  if ($LASTEXITCODE -eq 0) { $null = icacls 'C:\ProgramData\certdeploy' /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' }
  if ($LASTEXITCODE -ne 0) { throw 'icacls could not protect the folder, so nothing was saved.' }
  Set-Content -Encoding UTF8 "C:\ProgramData\certdeploy\$name.conf" $settings
  Write-Host "Saved C:\ProgramData\certdeploy\$name.conf"
}
