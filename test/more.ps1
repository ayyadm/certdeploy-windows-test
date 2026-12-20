#Requires -Version 5.1

# The less common servers: sites with other kinds of bindings, settings that certdeploy should leave alone, proxies,
# other languages, and runs that are cut short. It needs a server of its own, as test.ps1 does.

. (Join-Path $PSScriptRoot 'common.ps1')

$Netsh = Join-Path $System32 'netsh.exe'
$ProxyPort = 8097
$Token = $FirstToken
$Current = @{}

# Makes a version of these certificates, and has the API give them out. Each one is an ID, a key type and its names.
function Publish-More([int] $Number, [double] $DaysAgo, $List, [string] $As = $Token) {
    foreach ($item in $List) {
        $version = "$($item[0])-$Number"
        $result = Invoke-Python 'certificates.py' ('issue "{0}" {1} {2} {3} {4}' -f $Work, $version, $item[1], $DaysAgo.ToString([Globalization.CultureInfo]::InvariantCulture), $item[2])
        if ($result.ExitCode -ne 0) { throw "couldn't make certificate ${version}: $($result.Errors)" }
        $Thumbprints[$version] = [string] ($result.Output | ConvertFrom-Json).thumbprint
        $Current[[string] $item[0]] = $version
    }
    Publish-Current $As
}

function Publish-Current([string] $As = $Token, [string[]] $Only = @()) {
    $shown = @{}
    foreach ($id in $Current.Keys) { if ($Only.Count -eq 0 -or $Only -contains $id) { $shown[$id] = $Current[$id] } }
    [IO.File]::WriteAllText((Join-Path $Work 'state.json'), (@{ token = $As; certificates = $shown } | ConvertTo-Json))
}

# IIS's configuration without the certificates, which are all certdeploy may change in it.
function Get-Configuration {
    $text = Read-Text (Join-Path $System32 'inetsrv\config\applicationHost.config')

    return ($text -replace '\s+certificate(Hash|StoreName)="[^"]*"', '')
}

function Get-Setting([string] $HostName, [string] $Name) {
    $text = (Invoke-Program $Netsh "http show sslcert hostnameport=${HostName}:443").Output
    if ($text -match "(?m)^\s*$([regex]::Escape($Name))\s*:\s*(.*?)\s*$") { return $Matches[1] }

    return "nothing called $Name"
}

# Windows' settings for each address or host name, without the certificate. Windows lists them in no fixed order.
function Get-AllSettings {
    $all = @{}
    $text = (Invoke-Program $Netsh 'http show sslcert').Output -replace '(?m)^\s*Certificate (Hash|Store Name).*$', ''
    foreach ($part in ($text -split '(?m)^(?=\s+(?:IP:port|Hostname:port|Central Certificate Store)\s*:)')) {
        if ($part -match '^\s*(?:IP:port|Hostname:port|Central Certificate Store)\s*:\s*(\S+)') {
            $all[$Matches[1]] = (@($part -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ }) -join "`n")
        }
    }

    return $all
}

function Add-Site($Manager, [string] $Name, [string[]] $Bindings) {
    $site = $null
    foreach ($binding in $Bindings) {
        $protocol, $information, $flags, $store = $binding -split '\|'
        if ($null -eq $site) {
            $site = $Manager.Sites.Add($Name, $protocol, $information, $Folder)
            $added = $site.Bindings[0]
        } elseif ($protocol -eq 'https') {
            $added = $site.Bindings.Add($information, [byte[]] $placeholder.GetCertHash(), $(if ($store) { $store } else { 'My' }))
        } else {
            $added = $site.Bindings.Add($information, $protocol)
        }
        if ($flags) { $added.SetAttributeValue('sslFlags', [int] $flags) }
    }

    return $site
}

$T = 'certdeploy.test'
$Folder = Join-Path $env:SystemDrive 'inetpub\certdeploy-test'
$OddName = "B$([char] 0xFC)cher [1] 100% Co's"
$Umlaut = "b$([char] 0xFC)cher.$T"
$Punycode = "xn--bcher-kva.$T"
$List = @(
    @(201, 'rsa4096', "settings.$T"),
    @(202, 'rsa3072', "any.$T"),
    @(203, 'ec', "port.$T"),
    @(204, 'ec', $Punycode),
    @(205, 'rsa', "address.$T"),
    @(206, 'ec', "stopped.$T"),
    @(207, 'rsa', "hosting.$T"),
    @(208, 'ec', "*.wild.$T"),
    @(209, 'rsa', "one.two.$T"),
    @(210, 'ec', "two.two.$T"),
    @(211, 'ec', "one.shared.$T two.shared.$T")
)

# Enough for the later parts.
$Few = @($List[0], $List[2], $List[9])

try {
    Test-Scenario 'Before certdeploy' {
        $made = Invoke-Python 'certificates.py' ('ca "{0}"' -f $Work)
        if ($made.ExitCode -ne 0) { throw $made.Errors }
        Add-Root
        $null = [Reflection.Assembly]::LoadFrom((Join-Path $System32 'inetsrv\Microsoft.Web.Administration.dll'))
        $null = New-Item -ItemType Directory -Force -Path $Folder
        [IO.File]::WriteAllText((Join-Path $Folder 'index.html'), 'certdeploy test')
        $script:placeholder = New-SelfSignedCertificate -DnsName "placeholder.$T" -CertStoreLocation 'Cert:\LocalMachine\My'
        $Thumbprints['placeholder'] = $placeholder.Thumbprint
        $hosting = New-Object Security.Cryptography.X509Certificates.X509Store('WebHosting', 'LocalMachine')
        $hosting.Open('ReadWrite')
        $hosting.Add($placeholder)
        $hosting.Close()

        $manager = New-Object Microsoft.Web.Administration.ServerManager
        # No HTTP/2, no OCSP stapling, no TLS 1.3, with SNI.
        $null = Add-Site $manager 'Settings' @("http|*:80:settings.$T", "https|*:443:settings.$T|45")
        $null = Add-Site $manager 'Any name' @("http|*:80:any.$T", 'https|*:443:')
        $null = Add-Site $manager 'Other port' @("http|*:80:port.$T", "https|*:8443:port.$T|1")
        $null = Add-Site $manager $OddName @("http|*:80:$Umlaut")
        $null = Add-Site $manager 'Addresses' @("http|*:80:address.$T", 'https|127.0.0.2:443:', 'https|[::1]:443:')
        $stopped = Add-Site $manager 'Stopped' @("http|*:80:stopped.$T", "https|*:443:stopped.$T|1")
        $stopped.ServerAutoStart = $false
        $null = Add-Site $manager 'Hosting' @("http|*:80:hosting.$T", "https|*:443:hosting.$T|1|WebHosting")
        $null = Add-Site $manager 'Wild' @("http|*:80:a.wild.$T", "http|*:80:b.wild.$T", "http|*:80:far.b.wild.$T")
        $null = Add-Site $manager 'Two' @("http|*:80:one.two.$T", "http|*:80:two.two.$T")
        # Without SNI, Windows keeps one certificate for both.
        $null = Add-Site $manager 'Shared 1' @("http|*:80:one.shared.$T", "https|*:9443:one.shared.$T")
        $null = Add-Site $manager 'Shared 2' @("http|*:80:two.shared.$T", "https|*:9443:two.shared.$T")
        $null = Add-Site $manager 'Files' @('ftp|*:21:')
        $manager.CommitChanges()
        $manager.Dispose()

        $hash = $placeholder.Thumbprint
        $id = '{4dc3e181-e14b-4a21-b022-59fc669b0914}'
        $null = Invoke-Program $Netsh "http delete sslcert hostnameport=settings.${T}:443"
        $set = Invoke-Program $Netsh "http add sslcert hostnameport=settings.${T}:443 certhash=$hash appid=$id certstorename=MY clientcertnegotiation=enable verifyclientcertrevocation=disable disablehttp2=enable disableocspstapling=enable disabletls13=enable"
        Write-Indented ($set.Output + $set.Errors + (Invoke-Program $Netsh "http show sslcert hostnameport=settings.${T}:443").Output)
        Publish-More 1 30 $List
        Publish-More 1 1 @(, @(900, 'ec', "api.$T"))
        $Current.Remove('900')
        Publish-Current
        Start-Api $ProxyPort
        Assert-Served "settings.$T" 'placeholder'
        Assert-Served "port.$T" 'placeholder' -OnPort 8443
        Assert-Served '_address' 'placeholder' -Address '127.0.0.2'
        Assert-Served '_address' 'placeholder' -Address '::1'
    }
    if (@($Results | Where-Object { -not $_.Passed }).Count -gt 0) {
        throw 'The sites are not as they should be, so there is nothing to test.'
    }

    Test-Scenario 'Setup, with every kind of site' {
        $before = Get-Bindings
        # Enter for the sites that setup suggests, by their names.
        $result = Invoke-Script $Certdeploy "-Setup -Server $Server" (@($Token) + @($List | ForEach-Object { '' }) + @('y'))
        Assert-ExitCode $result 0
        Assert-Says $result.Output 'All done.'
        Assert-That "it doesn't offer the FTP site" ($result.Output -notmatch '(?m)^\s*\d+\. Files\b')
        Write-Indented (Get-Bindings | Format-Table -AutoSize | Out-String -Width 200)
        Assert-Served "settings.$T" '201-1'
        Assert-Served '_any' '202-1'
        Assert-Served "port.$T" '203-1' -OnPort 8443
        Assert-That 'the site with HTTPS on port 8443 got no binding on 443' (@(Get-Bindings | Where-Object { $_.Site -eq 'Other port' -and $_.Protocol -eq 'https' }).Count -eq 1)
        Assert-Served $Punycode '204-1'
        Assert-Served '_address' '205-1' -Address '127.0.0.2'
        Assert-Served '_address' '205-1' -Address '::1'
        Assert-Served "hosting.$T" '207-1'
        Assert-Served "a.wild.$T" '208-1'
        Assert-Served "b.wild.$T" '208-1'
        Assert-That "the wildcard isn't on the name it doesn't cover" (@(Get-Bindings | Where-Object { $_.Information -like '*far.b.wild*' -and $_.Protocol -eq 'https' }).Count -eq 0)
        Assert-Served "one.two.$T" '209-1'
        Assert-Served "two.two.$T" '210-1'
        Assert-Served "one.shared.$T" '211-1' -OnPort 9443
        $manager = New-Object Microsoft.Web.Administration.ServerManager
        $states = @($manager.Sites | Where-Object { $_.Name -notin 'Files', 'Stopped' } | Where-Object { [string] $_.State -ne 'Started' } | ForEach-Object { "$($_.Name): $($_.State)" })
        Assert-That 'every site still runs' ($states.Count -eq 0) ($states -join ', ')
        $null = $manager.Sites['Stopped'].Start()
        $manager.Dispose()
        Assert-Served "stopped.$T" '206-1'
    }

    Test-Scenario "The settings around the certificates" {
        foreach ($pair in @(@('Negotiate Client Certificate', 'Enabled'), @('Verify Client Certificate Revocation', 'Disabled'), @('Disable HTTP2', 'Set'), @('Disable OCSP Stapling', 'Set'), @('Disable TLS1.3', 'Set'))) {
            $now = Get-Setting "settings.$T" $pair[0]
            Assert-That "`"$($pair[0])`" is still $($pair[1]) after setup" ($now -eq $pair[1]) "It's $now."
        }
        $flags = @(Get-Bindings | Where-Object { $_.Site -eq 'Settings' -and $_.Protocol -eq 'https' })[0].SslFlags
        Assert-That 'sslFlags is still 45' ($flags -eq 45) "It's $flags."
    }

    Test-Scenario 'A renewal changes nothing else in IIS' {
        $null = Invoke-Program (Join-Path $System32 'curl.exe') "-s -o NUL -H `"Host: settings.$T`" http://127.0.0.1/"
        $workers = @(Get-Process w3wp -ErrorAction SilentlyContinue | ForEach-Object { $_.Id }) -join ', '
        $configuration = Get-Configuration
        $settings = Get-AllSettings
        Publish-More 2 20 $List
        $result = Invoke-Script $InstalledScript
        Assert-ExitCode $result 0
        foreach ($item in @(@("settings.$T", '201-2'), @('_any', '202-2'), @($Punycode, '204-2'), @("stopped.$T", '206-2'), @("hosting.$T", '207-2'), @("a.wild.$T", '208-2'), @("b.wild.$T", '208-2'), @("one.two.$T", '209-2'), @("two.two.$T", '210-2'))) {
            Assert-Served $item[0] $item[1]
        }
        Assert-Served "port.$T" '203-2' -OnPort 8443
        Assert-Served "two.shared.$T" '211-2' -OnPort 9443
        Assert-Served '_address' '205-2' -Address '127.0.0.2'
        Assert-Served '_address' '205-2' -Address '::1'
        Assert-That "applicationHost.config has the same settings" ((Get-Configuration) -eq $configuration)
        $now = Get-AllSettings
        $changed = @(@($settings.Keys) + @($now.Keys) | Sort-Object -Unique | Where-Object { $settings[$_] -cne $now[$_] })
        Write-Host "    Windows has settings for: $(@($now.Keys | Sort-Object) -join ', ')"
        Assert-That "Windows' own TLS settings are the same for each site" ($now.Count -ge 10 -and $changed.Count -eq 0) "There are $($now.Count). Changed: $($changed -join ', ')."
        Assert-That "a setting that isn't the usual one is still there after a renewal" ($now["settings.${T}:443"] -match 'Negotiate Client Certificate\s*: Enabled' -and $now["two.two.${T}:443"] -match 'Negotiate Client Certificate\s*: Disabled')
        $after = @(Get-Process w3wp -ErrorAction SilentlyContinue | ForEach-Object { $_.Id }) -join ', '
        Assert-That "no application pool restarted" ($workers -ne '' -and $after -eq $workers) "Before: $workers. After: $after."
    }

    Test-Scenario 'A client that knows only the older root' {
        foreach ($name in "settings.$T", "two.two.$T") {
            $served = Get-Served $name 443 '127.0.0.1' 'old-root.pem'
            Write-Host "    ${name}: $($served.Trust)"
        }
    }

    Test-Scenario 'Two runs at the same time' {
        Publish-More 3 15 $Few
        $options = "-NoProfile -ExecutionPolicy Bypass -File `"$InstalledScript`""
        $both = @(1, 2 | ForEach-Object { Start-Process $PowerShell $options -PassThru -NoNewWindow -RedirectStandardOutput (Join-Path $Work "both-$_.out") -RedirectStandardError (Join-Path $Work "both-$_.err") })
        $null = $both | ForEach-Object { $_.Handle }
        $null = $both | ForEach-Object { $_.WaitForExit(300000) }
        foreach ($number in 1, 2) { Write-Indented "$number`: $(Read-Text (Join-Path $Work "both-$number.out")) $(Read-Text (Join-Path $Work "both-$number.err"))" }
        Assert-That 'both end well' ($both[0].ExitCode -eq 0 -and $both[1].ExitCode -eq 0) "They ended with $($both[0].ExitCode) and $($both[1].ExitCode)."
        Assert-Served "settings.$T" '201-3'
        Assert-Served "two.two.$T" '210-3'
        foreach ($id in '201', '210') {
            $copies = @(Get-ChildItem 'Cert:\LocalMachine\My' | Where-Object { $_.Thumbprint -eq $Thumbprints["$id-3"] }).Count
            Assert-That "certificate $id-3 is in the store once" ($copies -eq 1) "It's there $copies times."
        }
    }

    Test-Scenario 'Runs that are cut short' {
        $number = 3
        foreach ($milliseconds in 1500, 2500, 3500, 5000, 7000) {
            $number++
            Publish-More $number 10 $Few
            $process = Start-Process $PowerShell "-NoProfile -ExecutionPolicy Bypass -File `"$InstalledScript`"" -PassThru -NoNewWindow -RedirectStandardOutput (Join-Path $Work 'cut.out') -RedirectStandardError (Join-Path $Work 'cut.err')
            Start-Sleep -Milliseconds $milliseconds
            if (-not $process.HasExited) { Stop-Process -Id $process.Id -Force }
            Start-Sleep -Milliseconds 500
            Write-Host "    after $milliseconds ms, it had written: $((Read-Text (Join-Path $Work 'cut.out')).Trim() -replace "`r?`n", ' / ')"
            $answers = @("settings.$T", "two.two.$T" | ForEach-Object { (Get-Served $_).Trust })
            Assert-That "after $milliseconds ms, the sites still answer with a certificate" (@($answers | Where-Object { $_ -ne 'trusted' }).Count -eq 0) ($answers -join ', ')
            $result = Invoke-Script $InstalledScript
            Assert-ExitCode $result 0
            Assert-Served "settings.$T" "201-$number"
            Assert-Served "port.$T" "203-$number" -OnPort 8443
            Assert-Served "two.two.$T" "210-$number"
        }
        $left = @(Get-ChildItem -LiteralPath $Configs | Where-Object { $_.Extension -ne '.conf' } | ForEach-Object { $_.Name })
        Assert-That 'nothing is left next to the configs' ($left.Count -eq 0) ($left -join ', ')
        $script:Number = $number
    }

    Test-Scenario 'A certificate that expired is cleaned up' {
        # It has two and a half minutes left.
        $one = @(, @(201, 'rsa', "settings.$T"))
        Publish-More 20 (90 - 150 / 86400) $one
        $null = Invoke-Script $InstalledScript
        Assert-Served "settings.$T" '201-20'
        Start-Sleep -Seconds 160
        $status = Invoke-Script $InstalledScript '-Status'
        Assert-ExitCode $status 1
        Publish-More 21 1 $one
        Assert-ExitCode (Invoke-Script $InstalledScript) 0
        Assert-Served "settings.$T" '201-21'
        Assert-That 'the expired one is gone from the store' (@(Get-StoredCertificate '201-20').Count -eq 0)
        Assert-That "the one before it, which hasn't expired, is still there" (@(Get-StoredCertificate "201-$Number").Count -eq 1)
    }

    Test-Scenario 'Other languages' {
        foreach ($culture in 'ar-SA', 'de-DE', 'th-TH') {
            Set-Culture $culture
            $script:Number++
            Publish-More $Number 5 $Few
            $result = Invoke-Script $InstalledScript
            Assert-ExitCode $result 0
            Assert-Served "settings.$T" "201-$Number"
            $name = [string] @(Get-StoredCertificate "201-$Number")[0].FriendlyName
            Assert-That "in $culture, the certificate's name has an ordinary date" ($name -match 'until 202[67]-\d\d-\d\d\)$') "It's $name"
            $status = Invoke-Script $InstalledScript '-Status'
            Assert-ExitCode $status 0
            Assert-That "in $culture, the status has ordinary dates" ($status.Output -match 'valid until 202[67]-\d\d-\d\d' -and $status.Output -match 'next run is at 202[67]-') $status.Output
        }
        Set-Culture 'en-US'
    }

    Test-Scenario 'PowerShell 7, the 32-bit one, and FIPS' {
        $pwsh = (Get-Command pwsh.exe -ErrorAction SilentlyContinue | Select-Object -First 1)
        if ($pwsh) {
            $direct = Invoke-Program $pwsh.Source "-NoProfile -ExecutionPolicy Bypass -File `"$InstalledScript`" -Status"
            Write-Indented ($direct.Output + $direct.Errors)
            Assert-That 'PowerShell 7 runs it, or says what to use' ($direct.ExitCode -eq 0 -or $direct.Errors -match 'powershell\.exe|Windows PowerShell') "It ended with $($direct.ExitCode)."
            $script:Number++
            Publish-More $Number 5 $Few
            # The guide's command, typed in PowerShell 7.
            $through = Invoke-Program $pwsh.Source "-NoProfile -Command `"& { powershell.exe -ExecutionPolicy Bypass -File '$InstalledScript'; exit `$LASTEXITCODE }`""
            Write-Indented ($through.Output + $through.Errors)
            Assert-ExitCode $through 0
            Assert-Served "settings.$T" "201-$Number"
        }
        $small = Invoke-Program (Join-Path $env:windir 'SysWOW64\WindowsPowerShell\v1.0\powershell.exe') "-NoProfile -ExecutionPolicy Bypass -File `"$InstalledScript`""
        Assert-ExitCode $small 1
        Assert-Says $small.Errors 'this is the 32-bit PowerShell'

        $fips = 'HKLM:\SYSTEM\CurrentControlSet\Control\Lsa\FipsAlgorithmPolicy'
        Set-ItemProperty -LiteralPath $fips -Name Enabled -Value 1
        try {
            $script:Number++
            Publish-More $Number 5 $Few
            $result = Invoke-Script $InstalledScript
            Assert-ExitCode $result 0
            Assert-Served "settings.$T" "201-$Number"
            $setup = Invoke-Script $InstalledScript "-Setup -Server $Server" (@($Token) + @($List | ForEach-Object { '' }) + @('y'))
            Assert-ExitCode $setup 0
        } finally {
            Set-ItemProperty -LiteralPath $fips -Name Enabled -Value 0
        }
    }

    Test-Scenario 'Configs saved by other editors' {
        $file = Join-Path $Configs "$Punycode.conf"
        $text = Read-Text $file
        Assert-That 'the config has the site with an odd name' ($text.Contains("site=$OddName")) $text
        foreach ($encoding in 'UTF8 with a mark', 'Unicode', 'ANSI') {
            $way = switch ($encoding) { 'UTF8 with a mark' { New-Object Text.UTF8Encoding($true) } 'Unicode' { [Text.Encoding]::Unicode } 'ANSI' { [Text.Encoding]::Default } }
            [IO.File]::WriteAllText($file, $text, $way)
            $result = Invoke-Script $InstalledScript
            Assert-That "$encoding works" ($result.ExitCode -eq 0) "$($result.Output) $($result.Errors)"
        }
        [IO.File]::WriteAllText($file, $text)
    }

    Test-Scenario 'Through a proxy' {
        $null = Get-NewEvents
        $null = Invoke-Guide 'remove.ps1'
        $away = "https://api.$T"
        Publish-Current $Token @('201', '202')
        # Without the proxy, nobody knows the name.
        $result = Invoke-Script $Certdeploy "-Setup -Server $away" @($Token, '', '', 'y')
        Assert-ExitCode $result 1
        Assert-Says $result.Errors "couldn't reach $away"

        # This account's proxy settings, which SYSTEM doesn't have.
        $settings = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
        Set-ItemProperty -LiteralPath $settings -Name ProxyServer -Value "127.0.0.1:$ProxyPort"
        Set-ItemProperty -LiteralPath $settings -Name ProxyEnable -Value 1
        $result = Invoke-Script $Certdeploy "-Setup -Server $away" @($Token, '', '', 'y')
        Assert-ExitCode $result 0
        Assert-Says $result.Output "through your proxy, http://127.0.0.1:$ProxyPort"
        $text = Read-Text (Join-Path $Configs "settings.$T.conf")
        Assert-That 'the config has the proxy' ($text.Contains("proxy=http://127.0.0.1:$ProxyPort")) $text
        Set-ItemProperty -LiteralPath $settings -Name ProxyEnable -Value 0

        $script:Number++
        Publish-More $Number 5 @($List[0], $List[1])
        Publish-Current $Token @('201', '202')
        $task = Invoke-Task
        Assert-That 'the task gets a renewal through it' ($task.Result -eq 0) "The result is $($task.Result)."
        Assert-Served "settings.$T" "201-$Number"
        # Setup again, in a session without the proxy: the configs have it.
        Publish-Current $SecondToken @('201', '202')
        $result = Invoke-Script $InstalledScript "-Setup -Server $away" @($SecondToken, '', '', 'y')
        Assert-ExitCode $result 0
        $text = Read-Text (Join-Path $Configs "settings.$T.conf")
        Assert-That 'the config has the new token and the proxy, once each' ($text.Contains("token=$SecondToken") -and ([regex]::Matches($text, 'proxy=')).Count -eq 1) $text
        $null = Invoke-Guide 'remove.ps1'
    }

    Test-Scenario 'Hundreds of bindings' {
        $null = Get-NewEvents
        $long = 'a-name-that-is-as-long-as-some-customers-have-them'
        $manager = New-Object Microsoft.Web.Administration.ServerManager
        $site = $manager.Sites.Add('Many', 'http', "*:80:many.$T", $Folder)
        foreach ($index in 1..400) {
            $binding = $site.Bindings.Add("*:443:$long-$index.many.$T", [byte[]] $placeholder.GetCertHash(), 'My')
            $binding.SetAttributeValue('sslFlags', 1)
        }
        $manager.CommitChanges()
        $manager.Dispose()
        Publish-More 1 5 @(, @(220, 'ec', "*.many.$T many.$T"))
        Publish-Current $Token @('220')
        $watch = [Diagnostics.Stopwatch]::StartNew()
        $result = Invoke-Program $PowerShell ('-NoProfile -ExecutionPolicy Bypass -File "{0}" -Setup -Server {1}' -f $Certdeploy, $Server) "$Token`r`nMany`r`ny`r`n"
        $seconds = [int] $watch.Elapsed.TotalSeconds
        Write-Host "    setup took $seconds seconds, and wrote $($result.Output.Length) characters"
        Assert-That 'setup takes less than 5 minutes' ($seconds -lt 300) "It took $seconds seconds."
        Assert-That 'setup works' ($result.ExitCode -eq 0) "$($result.Errors)"
        Assert-Served "$long-1.many.$T" '220-1'
        Assert-Served "$long-400.many.$T" '220-1'
        Assert-That 'the event log has it' (@(Get-NewEvents | Where-Object { $_.Id -eq 1 }).Count -gt 0)
        $null = Invoke-Guide 'remove.ps1'
        $manager = New-Object Microsoft.Web.Administration.ServerManager
        $manager.Sites.Remove($manager.Sites['Many'])
        $manager.CommitChanges()
        $manager.Dispose()
    }

    Test-Scenario "Port 443 is another program's" {
        Stop-Service W3SVC, WAS -Force
        $manager = New-Object Microsoft.Web.Administration.ServerManager
        foreach ($name in @($manager.Sites | ForEach-Object { $_.Name })) { $manager.Sites.Remove($manager.Sites[$name]) }
        $null = $manager.Sites.Add('Plain', 'http', "*:80:plain.$T", $Folder)
        $manager.CommitChanges()
        $manager.Dispose()
        $other = Start-Process $Python '-c "import socket,time; s=socket.socket(); s.bind((\"0.0.0.0\",443)); s.listen(); time.sleep(600)"' -PassThru -NoNewWindow
        Start-Sleep -Seconds 3
        try {
            Start-Service W3SVC
            Publish-More 1 5 @(, @(230, 'ec', "plain.$T"))
            Publish-Current $Token @('230')
            $result = Invoke-Script $Certdeploy "-Setup -Server $Server" @($Token, '', 'y')
            Start-Sleep -Seconds 3
            $manager = New-Object Microsoft.Web.Administration.ServerManager
            $state = [string] $manager.Sites['Plain'].State
            $manager.Dispose()
            Assert-That 'the site still runs' ($state -eq 'Started') "It's $state."
            Assert-Says $result.Errors 'port 443'
            Assert-ExitCode $result 1
        } finally {
            Stop-Process -Id $other.Id -Force
        }
    }

    Test-Scenario 'Your own key, and the other certificates in the chain' {
        $stores = 'My', 'CA'
        foreach ($name in $stores) {
            Get-ChildItem "Cert:\LocalMachine\$name" | Where-Object { $_.Issuer -like '*certdeploy test*' } | Remove-Item
        }
        Restart-Service W3SVC -Force
        $null = Invoke-Python 'certificates.py' ('issue "{0}" 240-1 rsa 1 plain.{1}' -f $Work, $T)
        $Thumbprints['240-1'] = [string] (Read-Text (Join-Path $Work '240-1.json') | ConvertFrom-Json).thumbprint
        Copy-Item (Join-Path $Work '240-1.key') (Join-Path $Work 'example.com.key')
        [IO.File]::WriteAllText((Join-Path $Work 'fullchain.pem'), (Read-Text (Join-Path $Work '240-1.pem')) + (Read-Text (Join-Path $Work 'chain.pem')))
        $null = Invoke-Program $OpenSsl 'pkcs12 -export -in fullchain.pem -inkey example.com.key -out example.com.pfx -passout pass:made-up-1'
        $password = ConvertTo-SecureString 'made-up-1' -AsPlainText -Force
        $null = Import-PfxCertificate -FilePath (Join-Path $Work 'example.com.pfx') -CertStoreLocation 'Cert:\LocalMachine\My' -Password $password
        $names = @(Get-ChildItem 'Cert:\LocalMachine\CA' | Where-Object { $_.Issuer -like '*certdeploy test*' } | ForEach-Object { $_.Subject })
        Write-Host "    after Import-PfxCertificate, Intermediate Certification Authorities has: $($names -join ', ')"
        Get-ChildItem 'Cert:\LocalMachine\CA', 'Cert:\LocalMachine\My' | Where-Object { $_.Issuer -like '*certdeploy test*' -and -not $_.HasPrivateKey } | Remove-Item

        $result = Invoke-Guide 'chain.ps1' @() @{ 'C:\chain.pem' = (Join-Path $Work 'chain.pem') }
        Assert-That 'the command works' ($result.ExitCode -eq 0) $result.Errors
        $names = @(Get-ChildItem 'Cert:\LocalMachine\CA' | Where-Object { $_.Issuer -like '*certdeploy test*' } | ForEach-Object { $_.Subject })
        Assert-That 'all three certificates are there' ($names.Count -eq 3) ($names -join ', ')
        $manager = New-Object Microsoft.Web.Administration.ServerManager
        $binding = $manager.Sites['Plain'].Bindings.Add("*:443:plain.$T", [byte[]] @(Get-StoredCertificate '240-1')[0].GetCertHash(), 'My')
        $binding.SetAttributeValue('sslFlags', 1)
        $manager.CommitChanges()
        $manager.Dispose()
        Assert-Served "plain.$T" '240-1'
    }
} finally {
    $exitCode = Complete-Test
}
exit $exitCode
