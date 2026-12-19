#Requires -Version 5.1

# Finds out whether a script can click through IIS Manager and certlm.msc on this server, and what they look like.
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

function Note([string] $Text) { $null = $Log.Add($Text); Write-Host $Text }

function Send-Picture([string] $Name) {
    $size = [Windows.Forms.SystemInformation]::VirtualScreen
    $bitmap = New-Object Drawing.Bitmap($size.Width, $size.Height)
    $graphics = [Drawing.Graphics]::FromImage($bitmap)
    $graphics.CopyFromScreen($size.Location, [Drawing.Point]::Empty, $size.Size)
    $stream = New-Object IO.MemoryStream
    $codec = [Drawing.Imaging.ImageCodecInfo]::GetImageEncoders() | Where-Object { $_.MimeType -eq 'image/jpeg' }
    $options = New-Object Drawing.Imaging.EncoderParameters(1)
    $options.Param[0] = New-Object Drawing.Imaging.EncoderParameter([Drawing.Imaging.Encoder]::Quality, [long] 35)
    $bitmap.Save($stream, $codec, $options)
    $text = [Convert]::ToBase64String($stream.ToArray())
    Note "picture ${Name}: $($size.Width)x$($size.Height), $($text.Length) characters"
    for ($part = 0; $part * 40000 -lt $text.Length; $part++) {
        $length = [math]::Min(40000, $text.Length - $part * 40000)
        Write-Host "::warning title=picture $Name $part::$($text.Substring($part * 40000, $length))"
    }
}

function Get-Windows { @($Root.FindAll('Children', $Any) | Where-Object { $_.Current.Name }) }

function Show-Tree($Element, [int] $Limit = 150) {
    $count = 0
    foreach ($item in $Element.FindAll('Descendants', $Any)) {
        $type = $item.Current.ControlType.ProgrammaticName -replace '^ControlType\.', ''
        if (-not $item.Current.Name) { continue }
        Note "   $type | $($item.Current.Name) | $($item.Current.AutomationId)$(if ($item.Current.IsOffscreen) { ' | off screen' })"
        $count++
        if ($count -ge $Limit) { Note '   ...'; break }
    }
}

function Wait-Element($Parent, [string] $Name, [string] $Type = '', [int] $Seconds = 30) {
    for ($attempt = 0; $attempt -lt $Seconds; $attempt++) {
        foreach ($item in $Parent.FindAll('Descendants', $Any)) {
            if ($item.Current.Name -like $Name -and (-not $Type -or $item.Current.ControlType.ProgrammaticName -eq "ControlType.$Type")) { return $item }
        }
        Start-Sleep -Seconds 1
    }
    throw "there's no $Type `"$Name`""
}

function Click($Element, [int] $Times = 1) {
    $box = $Element.Current.BoundingRectangle
    $x = [int] ($box.X + [math]::Min($box.Width / 2, 60)); $y = [int] ($box.Y + $box.Height / 2)
    $null = [Test.Mouse]::SetCursorPos($x, $y)
    for ($i = 0; $i -lt $Times; $i++) {
        [Test.Mouse]::mouse_event(2, 0, 0, 0, [UIntPtr]::Zero); [Test.Mouse]::mouse_event(4, 0, 0, 0, [UIntPtr]::Zero)
        Start-Sleep -Milliseconds 80
    }
    Start-Sleep -Seconds 2
}

try {
    Note "session $([Diagnostics.Process]::GetCurrentProcess().SessionId), interactive $([Environment]::UserInteractive), as $([Environment]::UserName)"
    Import-Module WebAdministration
    $certificate = New-SelfSignedCertificate -DnsName 'example.com' -CertStoreLocation 'Cert:\LocalMachine\My' -FriendlyName 'example.com (certdeploy 12, until 2027-03-09)'
    New-WebBinding -Name 'Default Web Site' -Protocol https -Port 443
    (Get-WebBinding -Name 'Default Web Site' -Protocol https).AddSslCertificate($certificate.Thumbprint, 'My')

    Start-Process "$env:windir\System32\inetsrv\InetMgr.exe"
    Start-Sleep -Seconds 15
    foreach ($window in Get-Windows) { Note "window: $($window.Current.Name) | $($window.Current.ClassName)" }
    Send-Picture 'iis-1'
    $iis = Wait-Element $Root 'Internet Information Services*' 'Window'
    $null = [Test.Mouse]::SetForegroundWindow([IntPtr] $iis.Current.NativeWindowHandle)
    Show-Tree $iis
    $server = Wait-Element $iis "$env:COMPUTERNAME*" 'TreeItem'
    Click $server 2
    Start-Sleep -Seconds 3
    Note '--- after the server'
    Show-Tree $iis
    Send-Picture 'iis-2'
} catch {
    Note "stopped: line $($_.InvocationInfo.ScriptLineNumber): $($_.Exception.Message)"
    try { Send-Picture 'stopped' } catch { Note "no picture: $($_.Exception.Message)" }
}
try {
    Start-Process 'certlm.msc'
    Start-Sleep -Seconds 10
    $store = Wait-Element $Root '*Certificates*Local Computer*' 'Window'
    Note "--- $($store.Current.Name)"
    Show-Tree $store 60
    Send-Picture 'certlm'
} catch {
    Note "certlm stopped: line $($_.InvocationInfo.ScriptLineNumber): $($_.Exception.Message)"
}
$text = ($Log -join '%0A')
for ($part = 0; $part * 30000 -lt $text.Length; $part++) {
    Write-Host "::notice title=log $part::$($text.Substring($part * 30000, [math]::Min(30000, $text.Length - $part * 30000)))"
}
