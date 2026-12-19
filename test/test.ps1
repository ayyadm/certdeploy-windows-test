#Requires -Version 5.1

# Runs certdeploy.ps1 on this server, with real IIS, a real certificate store and a real Task Scheduler. Only the API it
# fetches certificates from is an imitation: api.py. After each step, it compares the certificate IIS serves over TLS
# with the one it should serve.

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

if ($env:GITHUB_ACTIONS -ne 'true') {
    throw "This changes IIS, the certificate store and Task Scheduler, and trusts a certificate authority of its own. So it runs only on GitHub's servers, which are thrown away afterwards."
}
if ($PSVersionTable.PSEdition -ne 'Desktop') {
    throw 'Run this in Windows PowerShell 5.1, which is what certdeploy uses.'
}

$Port = 8098
$Server = "http://127.0.0.1:$Port"
$FirstToken = 'ck_deploy_made-up-for-this-test-1'
$SecondToken = 'ck_deploy_made-up-for-this-test-2'
# Certificate 101 goes on a site that has an HTTPS binding for any name, and 102 on one that has no HTTPS binding.
$ExistingHost = 'existing.certdeploy.test'
$NewHost = 'new.certdeploy.test'

$Certdeploy = Join-Path (Split-Path -Parent $PSScriptRoot) 'certdeploy.ps1'
# The commands on https://ssl.redbit.net/deploy/iis, as they are there.
$Guide = Join-Path (Split-Path -Parent $PSScriptRoot) 'guide'
$InstalledScript = 'C:\Program Files\certdeploy\certdeploy.ps1'
$Configs = 'C:\ProgramData\certdeploy'
$System32 = Join-Path $env:windir 'System32'
$PowerShell = Join-Path $System32 'WindowsPowerShell\v1.0\powershell.exe'
$Python = (Get-Command 'python.exe' -CommandType Application | Select-Object -First 1).Source
$OpenSsl = 'C:\Program Files\OpenSSL\bin\openssl.exe'
if (-not (Test-Path -LiteralPath $OpenSsl)) {
    $OpenSsl = (Get-Command 'openssl.exe' -CommandType Application | Select-Object -First 1).Source
}
# certificates.py and api.py read it.
$env:OPENSSL = $OpenSsl

$Work = Join-Path $env:RUNNER_TEMP 'certdeploy-test'
$null = New-Item -ItemType Directory -Force -Path $Work

$Api = $null
$Scenario = ''
$LastEvent = [long] 0
$Results = New-Object Collections.ArrayList
# The thumbprint of each version, such as 101-1.
$Thumbprints = @{}

function Read-Text([string] $File) {
    $stream = New-Object IO.FileStream($File, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    $reader = New-Object IO.StreamReader($stream)
    try {
        return $reader.ReadToEnd()
    } finally {
        $reader.Dispose()
    }
}

# Runs a program with files as its input and output, and returns its exit code and what it wrote.
function Invoke-Program([string] $Program, [string] $Arguments, [string] $InputText = '', [string] $Folder = $Work) {
    $inputFile = Join-Path $Work 'program.in'
    $outputFile = Join-Path $Work 'program.out'
    $errorFile = Join-Path $Work 'program.err'
    [IO.File]::WriteAllText($inputFile, $InputText)
    $process = Start-Process -FilePath $Program -ArgumentList $Arguments -WorkingDirectory $Folder -NoNewWindow -PassThru -RedirectStandardInput $inputFile -RedirectStandardOutput $outputFile -RedirectStandardError $errorFile
    # Without this, Windows PowerShell forgets the exit code.
    $null = $process.Handle
    if (-not $process.WaitForExit(300000)) {
        Stop-Process -Id $process.Id -Force
        throw "$Program $Arguments wasn't done after 5 minutes. It wrote: $(Read-Text $outputFile) $(Read-Text $errorFile)"
    }
    $process.WaitForExit()

    return [pscustomobject] @{ ExitCode = $process.ExitCode; Output = (Read-Text $outputFile); Errors = (Read-Text $errorFile) }
}

function Write-Indented([string] $Text) {
    foreach ($line in ($Text.TrimEnd() -split "`r?`n")) {
        Write-Host "    | $line"
    }
}

# Runs a script in Windows PowerShell 5.1, as the guide says to, with an answer for each question it asks.
function Invoke-Script([string] $Script, [string] $Options = '', [string[]] $Answers = @()) {
    Write-Host "  > $(Split-Path -Leaf $Script) $Options"
    $inputText = (@($Answers) | ForEach-Object { "$_`r`n" }) -join ''
    $result = Invoke-Program $PowerShell ('-NoProfile -ExecutionPolicy Bypass -File "{0}" {1}' -f $Script, $Options) $inputText
    Write-Indented $result.Output
    if ($result.Errors.Trim()) {
        Write-Indented $result.Errors
    }
    Write-Host "    exit code $($result.ExitCode)"

    return $result
}

# Runs commands from the guide in a PowerShell of their own. Replace has the parts a customer changes in them. Read-Host
# gets its answers from here, as it reads a hidden answer only from a real keyboard.
function Invoke-Guide([string] $File, [string[]] $Answers = @(), [hashtable] $Replace = @{}) {
    $commands = Read-Text (Join-Path $Guide $File)
    foreach ($part in $Replace.Keys) {
        if (-not $commands.Contains($part)) {
            throw "guide/$File doesn't have `"$part`"."
        }
        $commands = $commands.Replace($part, $Replace[$part])
    }
    $list = (@($Answers) | ForEach-Object { "'$($_.Replace("'", "''"))'" }) -join ', '
    $start = @'
$TestAnswers = New-Object Collections.Queue
foreach ($answer in @(ANSWERS)) { $TestAnswers.Enqueue($answer) }
function Read-Host($Prompt, [switch] $AsSecureString) {
    $answer = [string] $TestAnswers.Dequeue()
    Write-Host "${Prompt}: $answer"
    if ($AsSecureString) { return (New-Object Net.NetworkCredential('', $answer)).SecurePassword }
    return $answer
}
'@
    $script = Join-Path $Work "guide-$File"
    [IO.File]::WriteAllText($script, $start.Replace('ANSWERS', $list) + "`r`n" + $commands + "`r`nexit `$LASTEXITCODE`r`n")
    $result = Invoke-Script $script
    Assert-That "no command in guide/$File failed" (-not $result.Errors.Contains('FullyQualifiedErrorId')) $result.Errors

    return $result
}

# A download gets the script that's live. When that isn't the one tested here, such as before a release, use this one.
function Use-TestedScript {
    if ((Get-FileHash -LiteralPath $InstalledScript).Hash -eq (Get-FileHash -LiteralPath $Certdeploy).Hash) {
        Assert-That "the download has the checksum in the guide" ((Get-FileHash -LiteralPath $InstalledScript).Hash -eq (Read-Text (Join-Path $Guide 'checksum.txt')).Trim())
    } else {
        Write-Host '::warning::The live certdeploy.ps1 is another one than this repository has, so the test goes on with this one.'
        Copy-Item -LiteralPath $Certdeploy -Destination $InstalledScript -Force
    }
}

function Invoke-Python([string] $Script, [string] $Arguments) {
    return Invoke-Program $Python ('"{0}" {1}' -f (Join-Path $PSScriptRoot $Script), $Arguments)
}

# Notes whether something is as it should be. The test goes on after a failure, so one run shows everything.
function Assert-That([string] $What, [bool] $IsTrue, [string] $Found = '') {
    $null = $Results.Add([pscustomobject] @{ Scenario = $script:Scenario; What = $What; Passed = $IsTrue; Found = $Found })
    if ($IsTrue) {
        Write-Host "  ok    $What"
    } else {
        Write-Host "  WRONG $What. $Found"
        Write-Host "::error::${script:Scenario}: $What. $($Found -replace '\s+', ' ')"
    }
}

function Assert-ExitCode($Result, [int] $Expected) {
    Assert-That "the exit code is $Expected" ($Result.ExitCode -eq $Expected) "It's $($Result.ExitCode). It wrote: $($Result.Output) $($Result.Errors)"
}

function Assert-Says([string] $Text, [string] $Expected) {
    Assert-That "it says `"$Expected`"" ($Text.Contains($Expected)) "It said: $Text"
}

function Test-Scenario([string] $Name, [scriptblock] $Steps) {
    $script:Scenario = $Name
    Write-Host "`n=== $Name"
    try {
        & $Steps
    } catch {
        Assert-That 'the test got to its end' $false "Line $($_.InvocationInfo.ScriptLineNumber): $($_.Exception.Message)"
    }
}

function Start-Api {
    $arguments = '"{0}" "{1}" {2}' -f (Join-Path $PSScriptRoot 'api.py'), $Work, $Port
    $script:Api = Start-Process -FilePath $Python -ArgumentList $arguments -NoNewWindow -PassThru -RedirectStandardOutput (Join-Path $Work 'api.out') -RedirectStandardError (Join-Path $Work 'api.err')
    for ($attempt = 1; $attempt -le 30; $attempt++) {
        $client = New-Object Net.Sockets.TcpClient
        try {
            $client.Connect('127.0.0.1', $Port)
            return
        } catch {
            Start-Sleep -Seconds 1
        } finally {
            $client.Close()
        }
    }
    throw "the imitation API didn't start: $(Read-Text (Join-Path $Work 'api.err'))"
}

function Stop-Api {
    if ($null -ne $script:Api -and -not $script:Api.HasExited) {
        Stop-Process -Id $script:Api.Id -Force
        $script:Api.WaitForExit()
    }
    $script:Api = $null
}

# Makes a version of both certificates, and has the API give them out to this token.
function Publish-Certificates([int] $Number, [int] $DaysAgo, [string] $Token) {
    $wanted = @(
        @{ Version = "101-$Number"; Key = 'ec'; Names = "$ExistingHost www.$ExistingHost" },
        @{ Version = "102-$Number"; Key = 'rsa'; Names = $NewHost }
    )
    foreach ($certificate in $wanted) {
        if ($Thumbprints.ContainsKey($certificate.Version)) {
            continue
        }
        $result = Invoke-Python 'certificates.py' ('issue "{0}" {1} {2} {3} {4}' -f $Work, $certificate.Version, $certificate.Key, $DaysAgo, $certificate.Names)
        if ($result.ExitCode -ne 0) {
            throw "couldn't make certificate $($certificate.Version): $($result.Errors)"
        }
        $Thumbprints[$certificate.Version] = [string] ($result.Output | ConvertFrom-Json).thumbprint
    }
    $state = @{ token = $Token; certificates = @{ '101' = "101-$Number"; '102' = "102-$Number" } }
    [IO.File]::WriteAllText((Join-Path $Work 'state.json'), ($state | ConvertTo-Json))
}

# The certificate IIS sends for a host name, from a new connection.
function Get-Served([string] $HostName) {
    $result = Invoke-Python 'served.py' ('{0} "{1}"' -f $HostName, (Join-Path $Work 'root.pem'))
    if ($result.ExitCode -ne 0) {
        $lines = @($result.Errors.Trim() -split "`r?`n")
        return [pscustomobject] @{ Thumbprint = ''; Trust = ''; Name = "nothing: $($lines[$lines.Count - 1])" }
    }
    $served = $result.Output | ConvertFrom-Json
    $names = @($Thumbprints.Keys | Where-Object { $Thumbprints[$_] -eq $served.thumbprint })
    $name = if ($names.Count -gt 0) { $names[0] } else { "one this test didn't make, $($served.thumbprint)" }

    return [pscustomobject] @{ Thumbprint = [string] $served.thumbprint; Trust = [string] $served.trust; Name = $name }
}

# Compares the certificate IIS serves with a version. IIS gets 15 seconds to start using a new one. With -Still, nothing
# should have changed, so it looks once.
function Assert-Served([string] $HostName, [string] $Version, [switch] $Still) {
    $attempts = if ($Still) { 1 } else { 15 }
    for ($attempt = 1; $attempt -le $attempts; $attempt++) {
        Start-Sleep -Seconds 1
        $served = Get-Served $HostName
        if ($served.Thumbprint -eq $Thumbprints[$Version]) {
            break
        }
    }
    $word = if ($Still) { 'still serves' } else { 'serves' }
    Assert-That "$HostName $word certificate $Version" ($served.Thumbprint -eq $Thumbprints[$Version]) "It serves $($served.Name)."
    if ($Version -ne 'placeholder') {
        Assert-That "$HostName sends the intermediate too" ($served.Trust -eq 'trusted') "A client that trusts only the root says: $($served.Trust)"
    }
}

function Get-StoredCertificate([string] $Version) {
    return @(Get-ChildItem -LiteralPath 'Cert:\LocalMachine\My' | Where-Object { $_.Thumbprint -eq $Thumbprints[$Version] })
}

function Assert-Stored([string] $Version) {
    $stored = @(Get-StoredCertificate $Version)
    Assert-That "certificate $Version is in the store, with its private key" ($stored.Count -eq 1 -and $stored[0].HasPrivateKey) "The store has $($stored.Count)."
}

# Signs with a certificate's private key, as this administrator.
function Assert-KeyWorks([string] $Version) {
    $found = ''
    try {
        $certificate = @(Get-StoredCertificate $Version)[0]
        $data = [byte[]] (1, 2, 3)
        $rsa = [Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($certificate)
        if ($rsa) {
            $null = $rsa.SignData($data, 'SHA256', [Security.Cryptography.RSASignaturePadding]::Pkcs1)
        } else {
            $null = [Security.Cryptography.X509Certificates.ECDsaCertificateExtensions]::GetECDsaPrivateKey($certificate).SignData($data, 'SHA256')
        }
    } catch {
        $found = $_.Exception.Message
    }
    Assert-That "an administrator can use the private key of certificate $Version" ($found -eq '') "Windows said: $found"
}

# What certdeploy wrote to the event log since the last time this was called.
function Get-NewEvents {
    Start-Sleep -Seconds 1
    $found = @(Get-WinEvent -LogName 'Application' -MaxEvents 300 | Where-Object { $_.ProviderName -eq 'certdeploy' -and $_.RecordId -gt $script:LastEvent })
    foreach ($record in $found) {
        $script:LastEvent = [math]::Max($script:LastEvent, [long] $record.RecordId)
        [pscustomobject] @{ Id = [int] $record.Id; Text = [string] $record.Properties[0].Value }
    }
}

function Assert-Events([int] $Id, [int] $Count, [string] $Expected) {
    $events = @(Get-NewEvents)
    $right = @($events | Where-Object { $_.Id -eq $Id -and $_.Text.Contains($Expected) })
    $list = @($events | ForEach-Object { "$($_.Id): $($_.Text)" }) -join ' / '
    Assert-That "the event log has $Count new events, with ID $Id and `"$Expected`"" ($right.Count -eq $Count -and $events.Count -eq $Count) "It has $($events.Count): $list"
}

function Assert-NoEvents {
    $events = @(Get-NewEvents)
    Assert-That 'the event log has nothing new' ($events.Count -eq 0) "It has $($events.Count): $(@($events | ForEach-Object { $_.Text }) -join ' / ')"
}

# Starts the task, waits for it, and returns its result and the account Windows ran it as.
function Invoke-Task {
    $started = Get-Date
    Start-ScheduledTask -TaskName 'certdeploy'
    for ($attempt = 1; $attempt -le 150; $attempt++) {
        Start-Sleep -Seconds 2
        if ([string] (Get-ScheduledTask -TaskName 'certdeploy').State -eq 'Ready') {
            break
        }
    }
    $accounts = @()
    foreach ($record in @(Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-TaskScheduler/Operational'; Id = 100; StartTime = $started } -ErrorAction SilentlyContinue)) {
        $data = @{}
        foreach ($item in ([xml] $record.ToXml()).GetElementsByTagName('Data')) {
            $data[$item.GetAttribute('Name')] = $item.InnerText
        }
        if ($data['TaskName'] -eq '\certdeploy') {
            $accounts += $data['UserContext']
        }
    }
    $result = [long] (Get-ScheduledTaskInfo -TaskName 'certdeploy').LastTaskResult
    Write-Host "  > Task Scheduler ran certdeploy as $($accounts -join ', '), with result $result"

    return [pscustomobject] @{ Result = $result; Accounts = $accounts }
}

# Picks a certificate for a site's HTTPS binding, as someone does in IIS Manager.
function Set-BindingByHand([string] $Site, [string] $Version) {
    $manager = New-Object Microsoft.Web.Administration.ServerManager
    try {
        $binding = @($manager.Sites[$Site].Bindings | Where-Object { $_.Protocol -eq 'https' })[0]
        $binding.CertificateHash = [byte[]] @(Get-StoredCertificate $Version)[0].GetCertHash()
        $binding.CertificateStoreName = 'My'
        $manager.CommitChanges()
    } finally {
        $manager.Dispose()
    }
}

function Get-Bindings {
    $manager = New-Object Microsoft.Web.Administration.ServerManager
    try {
        foreach ($site in $manager.Sites) {
            foreach ($binding in $site.Bindings) {
                $hash = if ($binding.Protocol -eq 'https' -and $null -ne $binding.CertificateHash) { [BitConverter]::ToString($binding.CertificateHash).Replace('-', '') } else { '' }
                $flags = if ($binding.Protocol -eq 'https') { [int] $binding.GetAttributeValue('sslFlags') } else { 0 }
                [pscustomobject] @{ Site = $site.Name; Protocol = $binding.Protocol; Information = $binding.BindingInformation; SslFlags = $flags; Certificate = $hash }
            }
        }
    } finally {
        $manager.Dispose()
    }
}

# The accounts that can do anything with a file or folder, as SIDs.
function Get-AllowedSids([string] $Item) {
    return (@((Get-Acl -LiteralPath $Item).Access | ForEach-Object { $_.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value } | Sort-Object -Unique) -join ', ')
}

function Show-Part([string] $Title, [scriptblock] $Part) {
    Write-Host "`n--- $Title"
    try {
        Write-Indented ((& $Part | Out-String -Width 400).Trim())
    } catch {
        Write-Indented "couldn't read it: $($_.Exception.Message)"
    }
}

# What to look at when something is wrong.
function Show-Details {
    Show-Part "certdeploy's events" { Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'certdeploy' } -MaxEvents 40 | Format-List TimeCreated, Id, Message }
    Show-Part 'IIS bindings' { Get-Bindings | Format-Table -AutoSize }
    Show-Part 'Windows bindings' { (Invoke-Program (Join-Path $System32 'netsh.exe') 'http show sslcert').Output }
    Show-Part 'Versions' { $Thumbprints.GetEnumerator() | Sort-Object Name | Format-Table -AutoSize }
    Show-Part "The computer's Personal store" { Get-ChildItem -LiteralPath 'Cert:\LocalMachine\My' | Format-Table Thumbprint, HasPrivateKey, NotBefore, NotAfter, FriendlyName -AutoSize }
    Show-Part 'The scheduled task' { Get-ScheduledTaskInfo -TaskName 'certdeploy' | Format-List LastRunTime, LastTaskResult, NextRunTime }
    Show-Part 'Requests to the API' { Read-Text (Join-Path $Work 'requests.log') }
    Show-Part 'Problems the API had' { Read-Text (Join-Path $Work 'api.err') }
    Show-Part "Windows' own TLS and HTTP events" { Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Schannel', 'Microsoft-Windows-HttpEvent' } -MaxEvents 15 | Format-List TimeCreated, Id, Message }
}

# Two sites: one that serves HTTPS already, and one that doesn't.
function New-Sites {
    foreach ($listener in @(Get-NetTCPConnection -State Listen -LocalPort 80, 443 -ErrorAction SilentlyContinue)) {
        # 4 is Windows itself, which listens for IIS.
        if ($listener.OwningProcess -ne 4) {
            throw "$((Get-Process -Id $listener.OwningProcess).Name) has port $($listener.LocalPort) already."
        }
    }
    $null = [Reflection.Assembly]::LoadFrom((Join-Path $System32 'inetsrv\Microsoft.Web.Administration.dll'))
    $folder = Join-Path $env:SystemDrive 'inetpub\certdeploy-test'
    $null = New-Item -ItemType Directory -Force -Path $folder
    [IO.File]::WriteAllText((Join-Path $folder 'index.html'), 'certdeploy test')

    $placeholder = New-SelfSignedCertificate -DnsName 'placeholder.certdeploy.test' -CertStoreLocation 'Cert:\LocalMachine\My'
    $Thumbprints['placeholder'] = $placeholder.Thumbprint

    $manager = New-Object Microsoft.Web.Administration.ServerManager
    $existingSite = $manager.Sites.Add('Existing site', 'http', "*:80:$ExistingHost", $folder)
    $null = $existingSite.Bindings.Add('*:443:', [byte[]] $placeholder.GetCertHash(), 'My')
    $null = $manager.Sites.Add('New site', 'http', "*:80:$NewHost", $folder)
    $manager.CommitChanges()
    $manager.Dispose()
}

# A real certificate authority's root is one Windows trusts, so this one is too.
function Add-Root {
    $root = New-Object Security.Cryptography.X509Certificates.X509Certificate2((Join-Path $Work 'root.pem'))
    $store = New-Object Security.Cryptography.X509Certificates.X509Store('Root', 'LocalMachine')
    $store.Open('ReadWrite')
    try {
        $store.Add($root)
    } finally {
        $store.Close()
    }
}

$windows = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
Write-Host "$($windows.ProductName), build $([Environment]::OSVersion.Version), PowerShell $($PSVersionTable.PSVersion)"
Write-Host "$(Invoke-Program $OpenSsl 'version' | ForEach-Object { $_.Output.Trim() }), from $OpenSsl"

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
        # All but the last line, which is setup.
        $null = Invoke-Guide 'update.ps1'
        Use-TestedScript
        $lines = @((Read-Text (Join-Path $Guide 'setup.ps1')).Trim() -split "`r?`n")
        $first = (Read-Text (Join-Path $Guide 'update.ps1')).Trim() -replace "`r`n", "`n"
        Assert-That 'the lines before setup are the ones that update it' ((@($lines[0..($lines.Count - 2)]) -join "`n") -eq $first)
        $program, $options = $lines[$lines.Count - 1] -split ' ', 2
        Assert-That 'the last line starts setup' ($program -eq 'powershell.exe' -and $options -match ' -Setup$') $lines[$lines.Count - 1]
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
    $failed = @($Results | Where-Object { -not $_.Passed })
    if ($failed.Count -gt 0 -or $Results.Count -eq 0) {
        Show-Details
    }
    Stop-Api
}

$summary = @("### $($windows.ProductName): $($Results.Count - $failed.Count) of $($Results.Count) checks passed", '')
foreach ($name in @($Results | Select-Object -ExpandProperty Scenario -Unique)) {
    $wrong = @($failed | Where-Object { $_.Scenario -eq $name })
    $summary += "- $(if ($wrong.Count -eq 0) { 'Passed' } else { '**Failed**' }): $name"
    foreach ($check in $wrong) {
        $summary += "    - Not true: $($check.What). $($check.Found -replace '\s+', ' ')"
    }
}
$text = ($summary -join "`n") + "`n"
Write-Host "`n$text"
if ($env:GITHUB_STEP_SUMMARY) {
    [IO.File]::AppendAllText($env:GITHUB_STEP_SUMMARY, $text)
}
exit $(if ($failed.Count -gt 0) { 1 } else { 0 })
