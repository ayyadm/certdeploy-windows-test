#Requires -Version 5.1

# Clicks through what the guide asks for in IIS Manager and certlm.msc, and takes a picture of each step.
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true') { throw "This runs only on GitHub's servers." }

Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, System.Windows.Forms, System.Drawing
Add-Type -Namespace Test -Name Mouse -MemberDefinition @'
[DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
[DllImport("user32.dll")] public static extern void mouse_event(uint flags, uint x, uint y, uint data, System.UIntPtr extra);
[DllImport("user32.dll")] public static extern bool SetForegroundWindow(System.IntPtr window);
'@
$Root = [Windows.Automation.AutomationElement]::RootElement
$Any = [Windows.Automation.Condition]::TrueCondition
$Log = New-Object Collections.ArrayList
$Pictures = Join-Path $env:RUNNER_TEMP 'pictures'
$null = New-Item -ItemType Directory -Force -Path $Pictures
$Number = 0

function Note([string] $Text) { $null = $Log.Add($Text); Write-Host $Text }

function Save-Picture([string] $Name) {
    $script:Number++
    $size = [Windows.Forms.SystemInformation]::VirtualScreen
    $bitmap = New-Object Drawing.Bitmap($size.Width, $size.Height)
    $graphics = [Drawing.Graphics]::FromImage($bitmap)
    $graphics.CopyFromScreen($size.Location, [Drawing.Point]::Empty, $size.Size)
    $file = '{0:00}-{1}.png' -f $script:Number, $Name
    $bitmap.Save((Join-Path $Pictures $file), [Drawing.Imaging.ImageFormat]::Png)
    Note "picture $file"
}

function Show-Tree($Element, [int] $Limit = 80) {
    $count = 0
    foreach ($item in $Element.FindAll('Descendants', $Any)) {
        if (-not $item.Current.Name) { continue }
        Note "   $($item.Current.ControlType.ProgrammaticName -replace '^ControlType\.', '') | $($item.Current.Name)"
        $count++
        if ($count -ge $Limit) { Note '   ...'; break }
    }
}

function Wait-Element($Parent, [string] $Name, [string] $Type = '', [int] $Seconds = 12) {
    for ($attempt = 0; $attempt -lt $Seconds; $attempt++) {
        foreach ($item in $Parent.FindAll('Descendants', $Any)) {
            if ($item.Current.Name -like $Name -and (-not $Type -or $item.Current.ControlType.ProgrammaticName -eq "ControlType.$Type")) { return $item }
        }
        Start-Sleep -Seconds 1
    }
    throw "there's no $Type `"$Name`""
}

function Click-At([int] $X, [int] $Y, [int] $Times = 1) {
    $null = [Test.Mouse]::SetCursorPos($X, $Y)
    for ($i = 0; $i -lt $Times; $i++) {
        [Test.Mouse]::mouse_event(2, 0, 0, 0, [UIntPtr]::Zero)
        [Test.Mouse]::mouse_event(4, 0, 0, 0, [UIntPtr]::Zero)
        Start-Sleep -Milliseconds 80
    }
    Start-Sleep -Seconds 2
}

function Click($Element, [int] $Times = 1) {
    $box = $Element.Current.BoundingRectangle
    Click-At ([int] ($box.X + [math]::Min($box.Width / 2, 60))) ([int] ($box.Y + $box.Height / 2)) $Times
}

function Send-Keys([string] $Keys, [int] $Wait = 1) {
    [Windows.Forms.SendKeys]::SendWait($Keys)
    Start-Sleep -Seconds $Wait
}

function Show-Store([string] $Name) {
    foreach ($item in Get-ChildItem -LiteralPath "Cert:\LocalMachine\$Name" | Where-Object { $_.Issuer -like '*certdeploy test*' }) {
        Note "   in ${Name}: $($item.Subject), from $($item.Issuer), key $($item.HasPrivateKey), called `"$($item.FriendlyName)`""
    }
}

function Clear-Stores {
    foreach ($name in 'My', 'CA') {
        Get-ChildItem -LiteralPath "Cert:\LocalMachine\$name" | Where-Object { $_.Issuer -like '*certdeploy test*' } | Remove-Item
    }
}

# Runs one part, and goes on with the next when it stops.
function Part([string] $Name, [scriptblock] $Steps) {
    Note "--- $Name"
    try { . $Steps } catch { Note "stopped: line $($_.InvocationInfo.ScriptLineNumber): $($_.Exception.Message)" }
    try { Save-Picture $Name } catch { Note "no picture: $($_.Exception.Message)" }
}

function Invoke-OpenSsl([string] $Arguments) {
    $process = Start-Process -FilePath $env:OPENSSL -ArgumentList $Arguments -WorkingDirectory $Work -NoNewWindow -PassThru -Wait -RedirectStandardError "$Work\openssl.err"
    if ($process.ExitCode -ne 0) { throw "openssl $Arguments`: $([IO.File]::ReadAllText("$Work\openssl.err"))" }
}

# A site, its certificate, and the files a customer downloads. The chain has three certificates, as Let's Encrypt's has.
$env:OPENSSL = 'C:\Program Files\OpenSSL\bin\openssl.exe'
$env:OPENSSL_CONF = 'C:\certs\openssl.cnf'
$Work = 'C:\certs'
Part 'prepare' {
    Import-Module WebAdministration
    $bound = New-SelfSignedCertificate -DnsName 'example.com' -CertStoreLocation 'Cert:\LocalMachine\My' -FriendlyName 'example.com (certdeploy 12, until 2027-03-09)'
    $null = New-SelfSignedCertificate -DnsName 'other.example.com' -CertStoreLocation 'Cert:\LocalMachine\My' -FriendlyName 'other.example.com'
    New-WebBinding -Name 'Default Web Site' -Protocol https -Port 443
    (Get-WebBinding -Name 'Default Web Site' -Protocol https).AddSslCertificate($bound.Thumbprint, 'My')

    $python = (Get-Command python.exe | Select-Object -First 1).Source
    & $python "$PSScriptRoot\certificates.py" ca $Work
    Copy-Item "$Work\root.pem" "$Work\top.pem"
    Copy-Item "$Work\root.key" "$Work\top.key"
    foreach ($link in @(@('middle', 'top', 11), @('lower', 'middle', 12))) {
        Invoke-OpenSsl "genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out $($link[0]).key"
        Invoke-OpenSsl "req -new -key $($link[0]).key -subj `"/CN=certdeploy test $($link[0])`" -config openssl.cnf -out $($link[0]).csr"
        Invoke-OpenSsl "x509 -req -in $($link[0]).csr -CA $($link[1]).pem -CAkey $($link[1]).key -set_serial $($link[2]) -days 30 -extfile openssl.cnf -extensions root -out $($link[0]).pem"
    }
    # The issuing certificate again, now from the lowest of the three.
    Invoke-OpenSsl 'x509 -req -in intermediate.csr -CA lower.pem -CAkey lower.key -set_serial 13 -days 30 -extfile openssl.cnf -extensions intermediate -out intermediate.pem'
    $chain = (@('intermediate', 'lower', 'middle') | ForEach-Object { [IO.File]::ReadAllText("$Work\$_.pem") }) -join ''
    [IO.File]::WriteAllText("$Work\chain.pem", $chain)

    # A request IIS Manager can complete, and one for a key made with OpenSSL.
    [IO.File]::WriteAllText("$Work\own.inf", "[NewRequest]`r`nSubject = `"CN=example.com`"`r`nKeyLength = 2048`r`nKeySpec = 1`r`nKeyUsage = 0xa0`r`nMachineKeySet = TRUE`r`nRequestType = PKCS10`r`nProviderName = `"Microsoft RSA SChannel Cryptographic Provider`"`r`nProviderType = 12`r`n")
    Set-Location $Work
    & "$env:windir\System32\certreq.exe" -new -q -machine own.inf own.csr
    $null = & $python "$PSScriptRoot\certificates.py" sign $Work pem-1 own.csr 1 example.com
    Copy-Item "$Work\pem-1.pem" "$Work\cert.pem"
    $null = & $python "$PSScriptRoot\certificates.py" issue $Work pem-2 rsa 1 example.com
    [IO.File]::WriteAllText("$Work\fullchain.pem", [IO.File]::ReadAllText("$Work\pem-2.pem") + $chain)
    Copy-Item "$Work\pem-2.key" "$Work\example.com.key"
    # The guide's command, with the password it asks for.
    Invoke-OpenSsl 'pkcs12 -export -in fullchain.pem -inkey example.com.key -out example.com.pfx -passout pass:made-up-1'
    Note "   files: $(@(Get-ChildItem $Work -Filter '*.p*' | Select-Object -ExpandProperty Name) -join ', ')"
}

Part 'iis-start' {
    Start-Process "$env:windir\System32\inetsrv\InetMgr.exe"
    $script:iis = Wait-Element $Root 'Internet Information Services*' 'Window' 60
    Start-Sleep -Seconds 8
    $null = [Test.Mouse]::SetForegroundWindow([IntPtr] $iis.Current.NativeWindowHandle)
    $iis.GetCurrentPattern([Windows.Automation.WindowPattern]::Pattern).SetWindowVisualState('Maximized')
    Start-Sleep -Seconds 2
    foreach ($item in $iis.FindAll('Descendants', $Any)) {
        if ($item.Current.ClassName -match 'Tree|List|Link|Edit') { Note "   $($item.Current.ClassName) | $($item.Current.Name) | $($item.Current.BoundingRectangle)" }
    }
}
Part 'iis-server' {
    $script:tree = @($iis.FindAll('Descendants', $Any) | Where-Object { $_.Current.ClassName -match 'Tree' })[0]
    $box = $tree.Current.BoundingRectangle
    Click-At ([int] $box.X + 60) ([int] $box.Y + 10)
    Send-Keys '{HOME}{DOWN}' 6
    Show-Tree $iis 100
}
Part 'iis-server-certificates' {
    Click (Wait-Element $iis 'Server Certificates') 2
    Start-Sleep -Seconds 4
    Show-Tree $iis 100
}
Part 'iis-complete-request' {
    Click (Wait-Element $iis 'Complete Certificate Request*')
    Show-Tree $iis 50
}
Part 'iis-complete-request-filled' {
    Send-Keys 'C:\certs\cert.pem{TAB}{TAB}example.com by hand' 1
}
Part 'iis-complete-request-done' {
    Send-Keys '{ENTER}' 5
    Show-Store 'My'
}
Part 'iis-import' {
    Send-Keys '{ESC}' 1
    Click (Wait-Element $iis 'Import*')
    Show-Tree $iis 50
}
Part 'iis-import-filled' {
    Send-Keys 'C:\certs\example.com.pfx{TAB}{TAB}made-up-1' 1
}
Part 'iis-import-done' {
    Send-Keys '{ENTER}' 5
    Show-Store 'My'
    Show-Store 'CA'
}
Part 'iis-site' {
    Send-Keys '{ESC}' 1
    $box = $tree.Current.BoundingRectangle
    Click-At ([int] $box.X + 60) ([int] $box.Y + 10)
    Send-Keys '{HOME}{DOWN}{RIGHT}' 3
    Send-Keys '{DOWN}{DOWN}{RIGHT}' 3
    Send-Keys '{DOWN}' 6
    Show-Tree $iis 100
}
Part 'iis-bindings' {
    Click (Wait-Element $iis 'Bindings*')
    Start-Sleep -Seconds 2
    Show-Tree $iis 60
}
Part 'iis-edit-binding' {
    try { Click (Wait-Element $iis 'https*' '' 5) } catch { Note "   $($_.Exception.Message)" }
    Click (Wait-Element $iis 'Edit*')
    Start-Sleep -Seconds 2
    Show-Tree $iis 60
}
Part 'iis-edit-binding-list' {
    Click (Wait-Element $iis '*SSL certificate*' 'ComboBox' 5)
    Send-Keys '%{DOWN}' 1
}
Part 'iis-closed' {
    Get-Process InetMgr | Stop-Process -Force
}

Clear-Stores
Part 'certlm' {
    Start-Process 'certlm.msc'
    $script:store = Wait-Element $Root '*Certificates*Local Computer*' 'Window' 60
    Start-Sleep -Seconds 4
    $null = [Test.Mouse]::SetForegroundWindow([IntPtr] $store.Current.NativeWindowHandle)
    Click (Wait-Element $store 'Personal' 'TreeItem') 2
    Show-Tree $store 60
}
Part 'certlm-menu' {
    Click (Wait-Element $store 'Intermediate Certification Authorities' 'TreeItem')
    Send-Keys '+{F10}' 1
    Send-Keys 'k' 1
}
Part 'certlm-wizard' { Send-Keys 'i' 3 }
Part 'certlm-wizard-file' { Send-Keys '%n' 2 }
Part 'certlm-wizard-browse' { Send-Keys '%r' 3 }
Part 'certlm-wizard-filled' {
    Send-Keys '{ESC}' 2
    Send-Keys '%f' 1
    Send-Keys 'C:\certs\chain.pem' 1
}
Part 'certlm-wizard-store' { Send-Keys '%n' 2 }
Part 'certlm-wizard-ready' { Send-Keys '%n' 2 }
Part 'certlm-wizard-done' {
    Send-Keys '%f' 5
    Show-Store 'CA'
}

Part 'other-ways-to-import' {
    Get-Process mmc -ErrorAction SilentlyContinue | Stop-Process -Force
    Clear-Stores
    Note 'certutil -addstore CA chain.pem'
    $null = & "$env:windir\System32\certutil.exe" -addstore CA "$Work\chain.pem"
    Show-Store 'CA'
    Clear-Stores
    Note 'Import-Certificate'
    $null = Import-Certificate -FilePath "$Work\chain.pem" -CertStoreLocation 'Cert:\LocalMachine\CA'
    Show-Store 'CA'
    Clear-Stores
}

[IO.File]::WriteAllLines((Join-Path $Pictures 'log.txt'), [string[]] $Log)
