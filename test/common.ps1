# What the tests share: running certdeploy and the guide's commands, checking what IIS serves, and noting the results.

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
    Write-Host "`n=== $Name ($(Get-Date -Format 'HH:mm:ss'))"
    try {
        & $Steps
    } catch {
        Assert-That 'the test got to its end' $false "Line $($_.InvocationInfo.ScriptLineNumber): $($_.Exception.Message)"
    }
}

function Start-Api([string] $ProxyPort = '') {
    $arguments = '"{0}" "{1}" {2} {3}' -f (Join-Path $PSScriptRoot 'api.py'), $Work, $Port, $ProxyPort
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
function Get-Served([string] $HostName, [int] $OnPort = 443, [string] $Address = '127.0.0.1', [string] $Root = 'root.pem') {
    $result = Invoke-Python 'served.py' ('{0} "{1}" {2} {3}' -f $HostName, (Join-Path $Work $Root), $OnPort, $Address)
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
function Assert-Served([string] $HostName, [string] $Version, [switch] $Still, [int] $OnPort = 443, [string] $Address = '127.0.0.1') {
    $attempts = if ($Still) { 1 } else { 15 }
    for ($attempt = 1; $attempt -le $attempts; $attempt++) {
        Start-Sleep -Seconds 1
        $served = Get-Served $HostName $OnPort $Address
        if ($served.Thumbprint -eq $Thumbprints[$Version]) {
            break
        }
    }
    $word = if ($Still) { 'still serves' } else { 'serves' }
    $where = if ($OnPort -ne 443 -or $Address -ne '127.0.0.1') { "$HostName, on $Address port $OnPort," } else { $HostName }
    Assert-That "$where $word certificate $Version" ($served.Thumbprint -eq $Thumbprints[$Version]) "It serves $($served.Name)."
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

# Real certificate authorities' roots are ones Windows trusts, so these are too.
function Add-Root {
    $store = New-Object Security.Cryptography.X509Certificates.X509Store('Root', 'LocalMachine')
    $store.Open('ReadWrite')
    try {
        foreach ($file in 'old-root.pem', 'root.pem') {
            $store.Add((New-Object Security.Cryptography.X509Certificates.X509Certificate2((Join-Path $Work $file))))
        }
    } finally {
        $store.Close()
    }
}

# Shows what failed, and everything that could explain it, and returns the exit code.
function Complete-Test {
    $failed = @($Results | Where-Object { -not $_.Passed })
    if ($failed.Count -gt 0 -or $Results.Count -eq 0) {
        Show-Details
    }
    Stop-Api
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
    if ($Results.Count -eq 0) { return 1 }

    return $(if ($failed.Count -gt 0) { 1 } else { 0 })
}

$windows = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
Write-Host "$($windows.ProductName), build $([Environment]::OSVersion.Version), PowerShell $($PSVersionTable.PSVersion)"
Write-Host "$(Invoke-Program $OpenSsl 'version' | ForEach-Object { $_.Output.Trim() }), from $OpenSsl"
