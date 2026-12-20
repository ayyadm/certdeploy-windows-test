#Requires -Version 5.1

# Runs certdeploy.ps1 on this server, with real IIS, a real certificate store and a real Task Scheduler. Only the API it
# fetches certificates from is an imitation: api.py. After each step, it compares the certificate IIS serves over TLS
# with the one it should serve.

. (Join-Path $PSScriptRoot 'common.ps1')

try {
    Test-Scenario 'Before certdeploy' {
        $made = Invoke-Python 'certificates.py' ('ca "{0}"' -f $Work)
        if ($made.ExitCode -ne 0) {
            throw $made.Errors
        }
        Add-Root
        # It's off by default, and says which account each task ran as.
        $log = Invoke-Program (Join-Path $System32 'wevtutil.exe') 'set-log Microsoft-Windows-TaskScheduler/Operational /enabled:true /quiet:true'
        if ($log.ExitCode -ne 0) {
            throw "couldn't turn on Task Scheduler's log: $($log.Errors)"
        }
        New-Sites
        Publish-Certificates 1 30 $FirstToken
        Start-Api
        Assert-Served $ExistingHost 'placeholder'
    }

    Test-Scenario 'Setup, on a site with an HTTPS binding and on one without' {
        # The token, the site by its name, Enter for the site that setup suggests, and yes.
        $result = Invoke-Script $Certdeploy "-Setup -Server $Server" @($FirstToken, 'Existing site', '', 'y')
        Assert-ExitCode $result 0
        Assert-Says $result.Output 'All done.'
        Assert-Served $ExistingHost '101-1'
        Assert-Served "www.$ExistingHost" '101-1'
        Assert-Served $NewHost '102-1'
        Assert-Stored '101-1'
        Assert-Stored '102-1'
        Assert-Events 1 2 'installed the new certificate'
        $shown = Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'certdeploy' } -MaxEvents 10 | Format-List TimeCreated, Id, Message | Out-String -Width 400
        Assert-That "the guide's command for events shows them" ($shown.Contains('installed the new certificate')) "It shows: $shown"

        $added = @(Get-Bindings | Where-Object { $_.Site -eq 'New site' -and $_.Protocol -eq 'https' })
        Assert-That 'New site has one HTTPS binding, for its host name, with SNI' ($added.Count -eq 1 -and $added[0].Information -eq "*:443:$NewHost" -and $added[0].SslFlags -eq 1) ($added | Out-String)
        Assert-That "the certificate that was on Existing site before is still in the store" (@(Get-StoredCertificate 'placeholder').Count -eq 1)
        $friendlyName = if (@(Get-StoredCertificate '101-1').Count -eq 1) { @(Get-StoredCertificate '101-1')[0].FriendlyName } else { '' }
        Assert-That 'the certificate has the name the guide shows' ($friendlyName -match "^$([regex]::Escape($ExistingHost)) \(certdeploy 101, until \d{4}-\d\d-\d\d\)$") "It's called: $friendlyName"
        Assert-That 'the intermediate is in Intermediate Certification Authorities' (@(Get-ChildItem -LiteralPath 'Cert:\LocalMachine\CA' | Where-Object { $_.Subject -eq 'CN=certdeploy test intermediate' }).Count -eq 1)

        foreach ($config in @(@($ExistingHost, '101', 'Existing site'), @($NewHost, '102', 'New site'))) {
            $file = Join-Path $Configs "$($config[0]).conf"
            $text = (Read-Text $file).Trim() -replace "`r`n", ' / '
            Assert-That "$($config[0]).conf has the settings" ($text -eq "server=$Server / token=$FirstToken / certificate=$($config[1]) / site=$($config[2])") "It has: $text"
            $sids = Get-AllowedSids $file
            Assert-That "only SYSTEM and Administrators can read $($config[0]).conf" ($sids -eq 'S-1-5-18, S-1-5-32-544') "These can: $sids"
        }
        $sids = Get-AllowedSids $Configs
        Assert-That 'only SYSTEM and Administrators can read the folder' ($sids -eq 'S-1-5-18, S-1-5-32-544') "These can: $sids"

        Assert-That 'setup copied the script to Program Files' ((Test-Path -LiteralPath $InstalledScript) -and (Get-FileHash -LiteralPath $InstalledScript).Hash -eq (Get-FileHash -LiteralPath $Certdeploy).Hash)
        $task = Get-ScheduledTask -TaskName 'certdeploy'
        Assert-That 'the task runs twice a day, as SYSTEM' (@($task.Triggers).Count -eq 2 -and $task.Principal.UserId -in 'SYSTEM', 'S-1-5-18') "It has $(@($task.Triggers).Count) triggers, and runs as $($task.Principal.UserId)."

        $status = Invoke-Script $InstalledScript '-Status'
        Assert-ExitCode $status 0
        Assert-Says $status.Output 'Task Scheduler runs certdeploy by itself.'
        Assert-NoEvents
    }

    Test-Scenario 'A renewal that Task Scheduler installs as SYSTEM' {
        Publish-Certificates 2 20 $FirstToken
        $task = Invoke-Task
        Assert-That 'the result is 0' ($task.Result -eq 0) "It's $($task.Result)."
        Assert-That 'Windows ran it as SYSTEM' (@($task.Accounts).Count -eq 1 -and $task.Accounts[0] -match '(^|\\)SYSTEM$|^S-1-5-18$') "It ran as: $(@($task.Accounts) -join ', ')"
        Assert-Served $ExistingHost '101-2'
        Assert-Served $NewHost '102-2'
        Assert-Events 1 2 'installed the new certificate'
        # Something else on the server can still use the one before, so it stays until it expires.
        Assert-Stored '101-1'
        Assert-Stored '102-1'
        Assert-KeyWorks '101-2'
        Assert-KeyWorks '102-2'
    }

    Test-Scenario 'A renewal installed by hand' {
        Publish-Certificates 3 10 $FirstToken
        $result = Invoke-Script $InstalledScript
        Assert-ExitCode $result 0
        Assert-Served $ExistingHost '101-3'
        Assert-Served $NewHost '102-3'
        Assert-Events 1 2 'installed the new certificate'
    }

    Test-Scenario 'A run with nothing new' {
        $result = Invoke-Script $InstalledScript
        Assert-ExitCode $result 0
        Assert-Served $ExistingHost '101-3' -Still
        Assert-Served $NewHost '102-3' -Still
        Assert-NoEvents
    }

    Test-Scenario "The new certificate's private key doesn't work" {
        Publish-Certificates 4 5 $FirstToken
        $result = Invoke-Script (Join-Path $PSScriptRoot 'refused.ps1') ('"{0}"' -f $InstalledScript)
        Assert-ExitCode $result 1
        Assert-Says $result.Errors "the new certificate's private key doesn't work on this server, so certdeploy left IIS as it is."
        Assert-Served $ExistingHost '101-3' -Still
        Assert-Served $NewHost '102-3' -Still
        Assert-That "the certificates without a key aren't in the store any more" (@(Get-StoredCertificate '101-4').Count -eq 0 -and @(Get-StoredCertificate '102-4').Count -eq 0)
        Assert-Events 2 2 "the new certificate's private key doesn't work"
    }

    Test-Scenario 'IIS refuses the new certificate' {
        $result = Invoke-Script (Join-Path $PSScriptRoot 'refused.ps1') ('"{0}" -SkipKeyCheck' -f $InstalledScript)
        Assert-ExitCode $result 1
        Assert-Says $result.Errors "IIS didn't take the new certificate, so its bindings are back on the previous one."
        Assert-Served $ExistingHost '101-3' -Still
        Assert-Served $NewHost '102-3' -Still
        Assert-That "the certificates IIS refused aren't in the store any more" (@(Get-StoredCertificate '101-4').Count -eq 0 -and @(Get-StoredCertificate '102-4').Count -eq 0)
        Assert-Events 2 2 "IIS didn't take the new certificate"
    }

    Test-Scenario 'IIS refuses it where certdeploy can only go through IIS' {
        $result = Invoke-Script (Join-Path $PSScriptRoot 'refused.ps1') ('"{0}" -SkipKeyCheck -ThroughIis' -f $InstalledScript)
        Assert-ExitCode $result 1
        Assert-Says $result.Errors "IIS didn't take the new certificate, so its bindings are back on the previous one."
        Assert-Served $ExistingHost '101-3' -Still
        Assert-Served $NewHost '102-3' -Still
        Assert-That "the certificates IIS refused aren't in the store any more" (@(Get-StoredCertificate '101-4').Count -eq 0 -and @(Get-StoredCertificate '102-4').Count -eq 0)
        Assert-Events 2 2 "IIS didn't take the new certificate"
    }

    Test-Scenario 'The run after that' {
        $result = Invoke-Script $InstalledScript
        Assert-ExitCode $result 0
        Assert-Served $ExistingHost '101-4'
        Assert-Served $NewHost '102-4'
        Assert-Events 1 2 'installed the new certificate'
    }

    Test-Scenario 'A site that lost its certificate' {
        $lost = Invoke-Program (Join-Path $System32 'netsh.exe') 'http delete sslcert ipport=0.0.0.0:443'
        Assert-ExitCode $lost 0
        $result = Invoke-Script $InstalledScript
        Assert-ExitCode $result 0
        Assert-Served $ExistingHost '101-4'
        Assert-Served $NewHost '102-4' -Still
        Assert-Events 1 1 'the certificate is now on Existing site'
    }

    Test-Scenario 'The token stops working' {
        Publish-Certificates 4 5 $SecondToken
        $result = Invoke-Script $InstalledScript
        Assert-ExitCode $result 1
        Assert-Says $result.Errors 'your deploy token stopped working'
        Assert-Served $ExistingHost '101-4' -Still
        Assert-Served $NewHost '102-4' -Still
        Assert-Events 2 2 'your deploy token stopped working'
        $status = Invoke-Script $InstalledScript '-Status'
        Assert-ExitCode $status 1
        Assert-NoEvents
    }

    Test-Scenario 'Setup again, with a new token' {
        # The token, Enter for the sites each certificate has now, and yes.
        $result = Invoke-Script $InstalledScript "-Setup -Server $Server" @($SecondToken, '', '', 'y')
        Assert-ExitCode $result 0
        $text = Read-Text (Join-Path $Configs "$NewHost.conf")
        Assert-That 'the config has the new token, and its site' ($text.Contains("token=$SecondToken") -and $text.Contains('site=New site') -and -not $text.Contains($FirstToken)) "It has: $text"
        Assert-That 'no binding was added' (@(Get-Bindings | Where-Object { $_.Protocol -eq 'https' }).Count -eq 2)
        Assert-Served $ExistingHost '101-4' -Still
        Assert-Served $NewHost '102-4' -Still
        Assert-NoEvents
    }

    Test-Scenario "The server can't be reached" {
        Stop-Api
        $result = Invoke-Script $InstalledScript
        Assert-ExitCode $result 1
        Assert-Says $result.Errors "couldn't reach $Server"
        Assert-Served $ExistingHost '101-4' -Still
        Assert-Served $NewHost '102-4' -Still
        Assert-Events 2 2 "couldn't reach $Server"
        Start-Api
        $result = Invoke-Script $InstalledScript
        Assert-ExitCode $result 0
    }

    Test-Scenario 'Removing certdeploy, as the guide says' {
        $remove = Join-Path $Work 'remove.ps1'
        [IO.File]::WriteAllText($remove, @'
Unregister-ScheduledTask -TaskName certdeploy -Confirm:$false
Set-Location C:\
Remove-Item -Recurse -Force 'C:\Program Files\certdeploy', 'C:\ProgramData\certdeploy'
'@)
        $result = Invoke-Script $remove
        Assert-That 'no command failed' ($result.ExitCode -eq 0 -and -not $result.Errors.Contains('FullyQualifiedErrorId')) $result.Errors
        Assert-That 'the task is gone' ($null -eq (Get-ScheduledTask -TaskName 'certdeploy' -ErrorAction SilentlyContinue))
        Assert-That 'the script and the configs are gone' (-not (Test-Path -LiteralPath (Split-Path -Parent $InstalledScript)) -and -not (Test-Path -LiteralPath $Configs))
        Restart-Service -Name 'W3SVC' -Force
        Assert-Served $ExistingHost '101-4'
        Assert-Served $NewHost '102-4'
        Assert-Stored '101-4'
        Assert-Stored '102-4'
    }

    # From here on, the parts of the guide that do without setup.
    Test-Scenario 'By hand: install certdeploy' {
        $null = Invoke-Guide 'install.ps1'
        Use-TestedScript
        Assert-That "Windows doesn't mark it as downloaded" ($null -eq (Get-Item -LiteralPath $InstalledScript -Stream 'Zone.Identifier' -ErrorAction SilentlyContinue))
        $version = Invoke-Guide 'version.ps1'
        Assert-ExitCode $version 0
        $null = (Read-Text $Certdeploy) -match "(?m)^\`$CertdeployVersion = '([\d.]+)'"
        Assert-Says $version.Output $Matches[1]
        Assert-ExitCode (Invoke-Script $InstalledScript '-Help') 0
    }

    Test-Scenario 'By hand: a config for each certificate' {
        $null = Get-NewEvents
        Publish-Certificates 5 2 $FirstToken
        $local = @{ 'https://ssl.redbit.net' = $Server }
        # Two wrong answers first. The second certificate has no site, as certdeploy knows the one before it.
        $saved = Invoke-Guide 'config.ps1' @('not-a-token', $FirstToken, 'twelve', '101', $ExistingHost, 'Existing site') $local
        Assert-Says $saved.Output 'A deploy token starts with ck_deploy_.'
        Assert-Says $saved.Output 'It is a number, such as 12.'
        Assert-Says $saved.Output "Saved $Configs\$ExistingHost.conf"
        $saved = Invoke-Guide 'config.ps1' @($FirstToken, '102', $NewHost, '') $local
        Assert-Says $saved.Output "Saved $Configs\$NewHost.conf"
        foreach ($item in $Configs, (Join-Path $Configs "$ExistingHost.conf"), (Join-Path $Configs "$NewHost.conf")) {
            $sids = Get-AllowedSids $item
            Assert-That "only SYSTEM and Administrators can read $(Split-Path -Leaf $item)" ($sids -eq 'S-1-5-18, S-1-5-32-544') "These can: $sids"
        }
        Assert-ExitCode (Invoke-Guide 'run.ps1') 0
        Assert-Served $ExistingHost '101-5'
        Assert-Served $NewHost '102-5'
        Assert-Events 1 2 'installed the new certificate'
    }

    Test-Scenario 'By hand: run it twice a day' {
        $null = Invoke-Guide 'schedule.ps1'
        $triggers = @((Get-ScheduledTask -TaskName 'certdeploy').Triggers)
        Assert-That 'the task has two times a day' ($triggers.Count -eq 2) "It has $($triggers.Count)."
        Publish-Certificates 6 1 $FirstToken
        $task = Invoke-Task
        Assert-That 'the result is 0' ($task.Result -eq 0) "It's $($task.Result)."
        Assert-That 'Windows ran it as SYSTEM' (@($task.Accounts).Count -eq 1 -and $task.Accounts[0] -match '(^|\\)SYSTEM$|^S-1-5-18$') "It ran as: $(@($task.Accounts) -join ', ')"
        Assert-Served $ExistingHost '101-6'
        Assert-Served $NewHost '102-6'
        Assert-Events 1 2 'installed the new certificate'
        $status = Invoke-Guide 'status.ps1'
        Assert-ExitCode $status 0
        Assert-Says $status.Output 'Task Scheduler runs certdeploy by itself.'
    }

    Test-Scenario 'Install a certificate again' {
        # As certlm.msc deletes it: its private key stays behind.
        Remove-Item -LiteralPath "Cert:\LocalMachine\My\$($Thumbprints['101-6'])"
        Assert-That 'the certificate is gone' (@(Get-StoredCertificate '101-6').Count -eq 0)
        Assert-ExitCode (Invoke-Guide 'run.ps1') 0
        Assert-Stored '101-6'
        Assert-Served $ExistingHost '101-6'
        Restart-Service -Name 'W3SVC' -Force
        Assert-Served $ExistingHost '101-6'
        $null = Get-NewEvents
    }

    Test-Scenario 'Pick another certificate in IIS, then add the site in the config' {
        Set-BindingByHand 'New site' 'placeholder'
        Assert-Served $NewHost 'placeholder'
        $status = Invoke-Guide 'status.ps1'
        Assert-Says ($status.Output + $status.Errors) 'No site uses it'
        $null = Invoke-Guide 'run.ps1'
        Assert-Served $NewHost 'placeholder' -Still
        Add-Content -LiteralPath (Join-Path $Configs "$NewHost.conf") 'site=New site'
        Assert-ExitCode (Invoke-Guide 'run.ps1') 0
        Assert-Served $NewHost '102-6'
        $null = Get-NewEvents
    }

    Test-Scenario 'Stop using a certificate' {
        Set-BindingByHand 'New site' 'placeholder'
        $null = Invoke-Guide 'stop.ps1' @() @{ 'example.com' = $NewHost }
        Publish-Certificates 7 1 $FirstToken
        Assert-ExitCode (Invoke-Guide 'run.ps1') 0
        Assert-Served $ExistingHost '101-7'
        Assert-Served $NewHost 'placeholder' -Still
        Assert-That "the one that isn't used any more wasn't installed" (@(Get-StoredCertificate '102-7').Count -eq 0)
        Assert-ExitCode (Invoke-Guide 'status.ps1') 0
        $null = Get-NewEvents
    }

    Test-Scenario 'Your own key: a CSR that Windows made, and its renewal' {
        $certreq = Join-Path $System32 'certreq.exe'
        $certutil = Join-Path $System32 'certutil.exe'
        # What IIS Manager asks Windows for.
        [IO.File]::WriteAllText((Join-Path $Work 'own.inf'), @"
[NewRequest]
Subject = "CN=$NewHost"
KeyLength = 2048
KeySpec = 1
KeyUsage = 0xa0
MachineKeySet = TRUE
Exportable = TRUE
RequestType = PKCS10
ProviderName = "Microsoft RSA SChannel Cryptographic Provider"
ProviderType = 12
"@)
        Assert-ExitCode (Invoke-Program $certreq '-new -q -machine own.inf own.csr') 0
        foreach ($version in '103-1', '103-2') {
            $signed = Invoke-Python 'certificates.py' ('sign "{0}" {1} own.csr {2} {3}' -f $Work, $version, $(if ($version -eq '103-1') { 20 } else { 1 }), $NewHost)
            if ($signed.ExitCode -ne 0) {
                throw $signed.Errors
            }
            $Thumbprints[$version] = [string] ($signed.Output | ConvertFrom-Json).thumbprint
        }
        # Complete Certificate Request.
        $accepted = Invoke-Program $certreq '-accept -q -machine 103-1.pem'
        Assert-That 'Windows takes the first certificate' ($accepted.ExitCode -eq 0) ($accepted.Output + $accepted.Errors)
        Assert-Stored '103-1'
        Set-BindingByHand 'New site' '103-1'
        Assert-Served $NewHost '103-1'

        # The renewal: import it under Personal, then the guide's command, with the serial number as our page shows it.
        $imported = Invoke-Program $certutil '-addstore My 103-2.pem'
        Assert-ExitCode $imported 0
        $hadKey = @(Get-StoredCertificate '103-2')[0].HasPrivateKey
        Write-Host "    before the command, it $(if ($hadKey) { 'has' } else { "doesn't have" }) its private key"
        $serial = (Read-Text (Join-Path $Work '103-2.json') | ConvertFrom-Json).serial
        Assert-ExitCode (Invoke-Guide 'repair.ps1' @() @{ 'SERIAL' = $serial }) 0
        Assert-Stored '103-2'
        Set-BindingByHand 'New site' '103-2'
        Assert-Served $NewHost '103-2'
    }

    Test-Scenario "The guide's first commands, on a server without certdeploy" {
        $null = Invoke-Guide 'remove.ps1'
        # It's one line, because several can arrive in a window in reverse. The last command in it is setup.
        $null = Invoke-Guide 'update.ps1'
        Use-TestedScript
        $setup = (Read-Text (Join-Path $Guide 'setup.ps1')).Trim()
        Assert-That 'setup is one line' ($setup -notmatch "[`r`n]")
        $lines = @($setup -split '; ')
        $first = (Read-Text (Join-Path $Guide 'update.ps1')).Trim()
        Assert-That 'the commands before setup are the ones that update it' ((@($lines[0..($lines.Count - 2)]) -join '; ') -eq $first)
        $program, $options = $lines[$lines.Count - 1] -split ' ', 2
        Assert-That 'the last command starts setup' ($program -eq 'powershell.exe' -and $options -match ' -Setup$') $lines[$lines.Count - 1]
        Publish-Certificates 8 1 $FirstToken
        # The token, the site by its name for each, as none has an older one of ours, and yes.
        $result = Invoke-Program $PowerShell "$options -Server $Server" "$FirstToken`r`nExisting site`r`nNew site`r`ny`r`n" (Split-Path -Parent $InstalledScript)
        Write-Indented ($result.Output + $result.Errors)
        Assert-ExitCode $result 0
        Assert-Says $result.Output 'All done.'
        Assert-Served $ExistingHost '101-8'
        Assert-Served $NewHost '102-8'
    }

    Test-Scenario 'Update certdeploy' {
        $null = Get-NewEvents
        $null = Invoke-Guide 'update.ps1'
        Use-TestedScript
        Assert-ExitCode (Invoke-Guide 'run.ps1') 0
        Assert-Served $ExistingHost '101-8' -Still
        Assert-Served $NewHost '102-8' -Still
        Assert-NoEvents
    }
} finally {
    $exitCode = Complete-Test
}
exit $exitCode
