#Requires -Version 5.1

# Takes the guide's pictures of Windows: it runs setup in a real PowerShell window, and opens IIS Manager and the rest.
# Each part goes on when another fails, and saves the whole screen too, to see what happened.

. (Join-Path $PSScriptRoot 'common.ps1')

$Out = Join-Path $env:RUNNER_TEMP 'pictures'
$null = New-Item -ItemType Directory -Force -Path $Out

Add-Type -AssemblyName System.Windows.Forms, System.Drawing, UIAutomationClient, UIAutomationTypes
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class Screen1 {
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Ansi)] public struct DEVMODE {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmDeviceName;
        public short dmSpecVersion, dmDriverVersion, dmSize, dmDriverExtra; public int dmFields;
        public int dmPositionX, dmPositionY, dmDisplayOrientation, dmDisplayFixedOutput;
        public short dmColor, dmDuplex, dmYResolution, dmTTOption, dmCollate;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmFormName;
        public short dmLogPixels; public int dmBitsPerPel, dmPelsWidth, dmPelsHeight, dmDisplayFlags, dmDisplayFrequency;
        public int a, b, c, d, e, f, g, h;
    }
    [DllImport("user32.dll", CharSet = CharSet.Ansi)] public static extern int EnumDisplaySettingsA(string name, int mode, ref DEVMODE result);
    [DllImport("user32.dll", CharSet = CharSet.Ansi)] public static extern int ChangeDisplaySettingsA(ref DEVMODE mode, int flags);
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr window);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool MoveWindow(IntPtr window, int x, int y, int width, int height, bool repaint);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr window, int command);
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] public static extern void mouse_event(uint flags, int x, int y, int data, IntPtr extra);
    [DllImport("user32.dll")] public static extern void keybd_event(byte key, byte scan, uint flags, IntPtr extra);
    [DllImport("dwmapi.dll")] public static extern int DwmGetWindowAttribute(IntPtr window, int attribute, out RECT value, int size);
    public static string Resize(int width, int height) {
        DEVMODE mode = new DEVMODE(); mode.dmSize = (short) Marshal.SizeOf(typeof(DEVMODE));
        EnumDisplaySettingsA(null, -1, ref mode);
        string before = mode.dmPelsWidth + "x" + mode.dmPelsHeight;
        mode.dmPelsWidth = width; mode.dmPelsHeight = height; mode.dmFields = 0x80000 | 0x100000;
        return before + ", result " + ChangeDisplaySettingsA(ref mode, 0);
    }
}
'@
$null = [Screen1]::SetProcessDPIAware()
$Automation = [System.Windows.Automation.AutomationElement]
$Scope = [System.Windows.Automation.TreeScope]

function Save-Area([string] $Name, $Area) {
    $bitmap = New-Object Drawing.Bitmap([int] $Area.Width, [int] $Area.Height)
    $graphics = [Drawing.Graphics]::FromImage($bitmap)
    $graphics.CopyFromScreen([int] $Area.X, [int] $Area.Y, 0, 0, $bitmap.Size)
    $bitmap.Save((Join-Path $Out "$Name.png"), [Drawing.Imaging.ImageFormat]::Png)
    $graphics.Dispose()
    $bitmap.Dispose()
}

function Save-Screen([string] $Name) {
    Save-Area "screen-$Name" ([Windows.Forms.SystemInformation]::VirtualScreen)
}

# A window without its shadow.
function Save-Window([string] $Name, [IntPtr] $Window) {
    $edge = New-Object Screen1+RECT
    $null = [Screen1]::DwmGetWindowAttribute($Window, 9, [ref] $edge, 16)
    Save-Area $Name (New-Object Drawing.Rectangle($edge.Left, $edge.Top, ($edge.Right - $edge.Left), ($edge.Bottom - $edge.Top)))
}

function Find-Element($Root, [string] $Name, [int] $Seconds = 15, [string] $Type = '') {
    for ($attempt = 0; $attempt -lt $Seconds * 2; $attempt++) {
        $found = @($Root.FindAll($Scope::Descendants, (New-Object System.Windows.Automation.PropertyCondition($Automation::NameProperty, $Name))) | Where-Object { -not $Type -or $_.Current.ControlType.ProgrammaticName -eq "ControlType.$Type" })
        if ($found.Count -gt 0) { return $found[0] }
        Start-Sleep -Milliseconds 500
    }
    throw "there's nothing called `"$Name`" on the screen."
}

function Invoke-Click($Element, [switch] $Right, [switch] $Double) {
    $area = $Element.Current.BoundingRectangle
    $null = [Screen1]::SetCursorPos([int] ($area.X + [math]::Min($area.Width / 2, 40)), [int] ($area.Y + $area.Height / 2))
    Start-Sleep -Milliseconds 200
    foreach ($time in 1..$(if ($Double) { 2 } else { 1 })) {
        [Screen1]::mouse_event($(if ($Right) { 8 } else { 2 }), 0, 0, 0, [IntPtr]::Zero)
        [Screen1]::mouse_event($(if ($Right) { 16 } else { 4 }), 0, 0, 0, [IntPtr]::Zero)
    }
    Start-Sleep -Seconds 1
}

function Send-Keys([string] $Keys, [int] $Wait = 1) {
    [Windows.Forms.SendKeys]::SendWait($Keys)
    Start-Sleep -Seconds $Wait
}

function Send-WindowsKey([int] $With = 0) {
    [Screen1]::keybd_event(0x5B, 0, 0, [IntPtr]::Zero)
    if ($With) { [Screen1]::keybd_event($With, 0, 0, [IntPtr]::Zero); [Screen1]::keybd_event($With, 0, 2, [IntPtr]::Zero) }
    [Screen1]::keybd_event(0x5B, 0, 2, [IntPtr]::Zero)
    Start-Sleep -Seconds 3
}

# The names and places of everything in a window, to find the way around it.
function Write-Tree($Element, [string] $Name) {
    $lines = @($Element.FindAll($Scope::Subtree, [System.Windows.Automation.Condition]::TrueCondition) | ForEach-Object {
        $area = $_.Current.BoundingRectangle
        '{0} "{1}" {2} {3} {4} {5}' -f $_.Current.ControlType.ProgrammaticName, $_.Current.Name, $area.X, $area.Y, $area.Width, $area.Height
    })
    [IO.File]::WriteAllLines((Join-Path $Out "tree-$Name.txt"), [string[]] $lines)
}

function Get-Window([string] $Name, [int] $Seconds = 20) {
    for ($attempt = 0; $attempt -lt $Seconds * 2; $attempt++) {
        $found = @($Automation::RootElement.FindAll($Scope::Children, [System.Windows.Automation.Condition]::TrueCondition) | Where-Object { $_.Current.Name -like $Name })
        if ($found.Count -gt 0) { return $found[0] }
        Start-Sleep -Milliseconds 500
    }
    $open = @($Automation::RootElement.FindAll($Scope::Children, [System.Windows.Automation.Condition]::TrueCondition) | ForEach-Object { $_.Current.Name }) -join ' / '
    throw "there's no window like `"$Name`". Open: $open"
}

function Get-ConsoleText($Window) {
    $text = $Window.FindFirst($Scope::Subtree, (New-Object System.Windows.Automation.PropertyCondition($Automation::IsTextPatternAvailableProperty, $true)))
    return $text.GetCurrentPattern([System.Windows.Automation.TextPattern]::Pattern).DocumentRange.GetText(-1)
}

function Invoke-Part([string] $Name, [scriptblock] $Steps) {
    Write-Host "`n=== $Name ($(Get-Date -Format 'HH:mm:ss'))"
    try {
        & $Steps
        Write-Host '  done'
    } catch {
        Write-Host "  WRONG line $($_.InvocationInfo.ScriptLineNumber): $($_.Exception.Message)"
        Save-Screen "wrong-$($Name -replace '\W+', '-')"
    }
}

$Windows1 = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion').ProductName

Invoke-Part 'screen' {
    Write-Host "  $Windows1. Session $([Diagnostics.Process]::GetCurrentProcess().SessionId), $env:USERNAME"
    Write-Host "  was $([Screen1]::Resize(1600, 1200))"
    Start-Sleep -Seconds 2
    Write-Host "  now $([Windows.Forms.SystemInformation]::VirtualScreen)"
    Get-Process | Where-Object { $_.MainWindowTitle } | ForEach-Object { Write-Host "  $($_.ProcessName): $($_.MainWindowTitle)"; $null = [Screen1]::ShowWindow($_.MainWindowHandle, 6) }
    Write-Host "  explorer: $(@(Get-Process explorer -ErrorAction SilentlyContinue).Count)"
    Start-Sleep -Seconds 1
    Save-Screen '1-start'
}

Invoke-Part 'sites' {
    $result = Invoke-Python 'certificates.py' "ca `"$Work`""
    if ($result.ExitCode -ne 0) { throw $result.Errors }
    Add-Root
    $result = Invoke-Python 'certificates.py' "issue `"$Work`" 12-1 ec 0 example.com www.example.com"
    if ($result.ExitCode -ne 0) { throw $result.Errors }
    [IO.File]::WriteAllText((Join-Path $Work 'state.json'), (@{ token = $FirstToken; certificates = @{ '12' = '12-1' } } | ConvertTo-Json))
    Start-Api
    $null = [Reflection.Assembly]::LoadFrom((Join-Path $System32 'inetsrv\Microsoft.Web.Administration.dll'))
    $folder = 'C:\inetpub\mywebsite'
    $null = New-Item -ItemType Directory -Force -Path $folder
    [IO.File]::WriteAllText((Join-Path $folder 'index.html'), 'My website')
    $manager = New-Object Microsoft.Web.Administration.ServerManager
    Write-Host "  sites: $(@($manager.Sites | ForEach-Object { $_.Name }) -join ', ')"
    $site = $manager.Sites.Add('My website', 'http', '*:80:example.com', $folder)
    $null = $site.Bindings.Add('*:80:www.example.com', 'http')
    $manager.CommitChanges()
    $manager.Dispose()
    Add-Content -LiteralPath (Join-Path $System32 'drivers\etc\hosts') -Value "`r`n127.0.0.1 example.com www.example.com"
}

Invoke-Part 'start menu' {
    # GitHub's servers start with a message about their paging file.
    $note = @($Automation::RootElement.FindAll($Scope::Children, [System.Windows.Automation.Condition]::TrueCondition) | Where-Object { $_.Current.Name -eq 'System Properties' })
    foreach ($window in $note) { $window.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).Close() }
    Send-WindowsKey 0x58
    foreach ($item in @($Automation::RootElement.FindAll($Scope::Descendants, [System.Windows.Automation.Condition]::TrueCondition) | Where-Object { $_.Current.Name -match '^(Windows PowerShell|Terminal) \(Admin\)' })) {
        $area = $item.Current.BoundingRectangle
        Write-Host "  $($item.Current.Name): $area"
        $null = [Screen1]::SetCursorPos([int] ($area.X + $area.Width / 2), [int] ($area.Y + $area.Height / 2))
    }
    Start-Sleep -Seconds 1
    Save-Screen '2-right-click-start'
    Send-Keys '{ENTER}' 1
    Send-Keys '{ESC}' 1
}

function Open-PowerShell {
    Start-Process -FilePath $PowerShell -ArgumentList '-NoProfile -NoExit -Command "Set-Location C:\Windows\system32; Clear-Host"'
    Start-Sleep -Seconds 4
    $window = Get-Window '*Windows PowerShell*'
    $null = [Screen1]::SetForegroundWindow([IntPtr] $window.Current.NativeWindowHandle)
    Start-Sleep -Seconds 1
    Write-Host "  $($window.Current.Name), $($window.Current.ClassName)"

    return $window
}

# The guide's own commands, pasted as a customer does, up to the question about the token.
Invoke-Part 'the guide''s commands' {
    Get-Process | Where-Object { $_.MainWindowTitle -like '*PowerShell*' -and $_.Id -ne $PID } | ForEach-Object { Write-Host "  open already: $($_.ProcessName) $($_.MainWindowTitle)" }
    $script:window = Open-PowerShell
    $handle = [IntPtr] $window.Current.NativeWindowHandle
    Save-Window 'powershell-1-empty' $handle
    [Windows.Forms.Clipboard]::SetText((Read-Text (Join-Path $Guide 'setup.ps1')).TrimEnd())
    $box = $window.Current.BoundingRectangle
    $null = [Screen1]::SetCursorPos([int] ($box.X + 300), [int] ($box.Y + 300))
    [Screen1]::mouse_event(8, 0, 0, 0, [IntPtr]::Zero)
    [Screen1]::mouse_event(16, 0, 0, 0, [IntPtr]::Zero)
    Start-Sleep -Seconds 3
    Save-Screen '3-pasted'
    Save-Window 'powershell-2-pasted' $handle
    Send-Keys '{ENTER}' 12
    Save-Window 'powershell-3-token' $handle
    Send-Keys 'ck_deploy_made-up-for-this-picture-of-a-long-token-123' 1
    Save-Window 'powershell-4-stars' $handle
    [IO.File]::WriteAllText((Join-Path $Out 'commands.txt'), (Get-ConsoleText $window))
    # What happens when they paste the commands again, in place of the token.
    Send-Keys '{ENTER}' 4
    $null = [Screen1]::SetCursorPos([int] ($box.X + 300), [int] ($box.Y + 300))
    [Screen1]::mouse_event(8, 0, 0, 0, [IntPtr]::Zero)
    [Screen1]::mouse_event(16, 0, 0, 0, [IntPtr]::Zero)
    Start-Sleep -Seconds 3
    Send-Keys '{ENTER}' 8
    Save-Window 'powershell-5-wrong-paste' $handle
    [IO.File]::WriteAllText((Join-Path $Out 'wrong-paste.txt'), (Get-ConsoleText $window))
    $window.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).Close()
    Start-Sleep -Seconds 2
}

Invoke-Part 'setup' {
    $null = New-Item -ItemType Directory -Force 'C:\Program Files\certdeploy'
    Copy-Item -LiteralPath $Certdeploy -Destination $InstalledScript -Force
    $window = Open-PowerShell
    $handle = [IntPtr] $window.Current.NativeWindowHandle
    Send-Keys "cd 'C:\Program Files\certdeploy'; cls{ENTER}" 2
    Send-Keys "powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\certdeploy.ps1 -Setup -Server $Server{ENTER}" 10
    Send-Keys ($FirstToken + '{ENTER}') 8
    Send-Keys '{ENTER}' 5
    Send-Keys '{ENTER}' 45
    Save-Window 'powershell-6-done' $handle
    [IO.File]::WriteAllText((Join-Path $Out 'setup.txt'), (Get-ConsoleText $window))
    Send-Keys 'cls{ENTER}' 2
    Send-Keys 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\Program Files\certdeploy\certdeploy.ps1" -Status{ENTER}' 12
    [IO.File]::WriteAllText((Join-Path $Out 'status.txt'), (Get-ConsoleText $window))
    Send-Keys 'cls{ENTER}' 2
    # The short way to write it, as certdeploy's own messages do.
    Send-Keys 'certdeploy.ps1 -Setup{ENTER}' 4
    [IO.File]::WriteAllText((Join-Path $Out 'short.txt'), (Get-ConsoleText $window))
    $window.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).Close()
    Get-Bindings | Where-Object { $_.Site -eq 'My website' } | Format-Table -AutoSize | Out-String | Write-Host
}

Invoke-Part 'back up' {
    $appcmd = Join-Path $System32 'inetsrv\appcmd.exe'
    Write-Host "  $(& $appcmd add backup before-certdeploy)"
    Write-Host "  $(& $appcmd list backup)"
    Write-Host "  $(& $appcmd restore backup before-certdeploy)"
    Start-Sleep -Seconds 5
    Write-Host "  W3SVC: $((Get-Service W3SVC).Status)"
}

function Find-Any($Root, [string] $Name, [int] $Seconds = 12) {
    for ($attempt = 0; $attempt -lt $Seconds; $attempt++) {
        foreach ($item in $Root.FindAll($Scope::Descendants, [System.Windows.Automation.Condition]::TrueCondition)) {
            if ($item.Current.Name -like $Name) { return $item }
        }
        Start-Sleep -Seconds 1
    }
    throw "there's nothing called `"$Name`"."
}

$IisArea = $null
Invoke-Part 'IIS Manager' {
    Start-Process (Join-Path $System32 'inetsrv\InetMgr.exe')
    $script:iis = Get-Window 'Internet Information Services*' 60
    $script:IisHandle = [IntPtr] $iis.Current.NativeWindowHandle
    Start-Sleep -Seconds 8
    $null = [Screen1]::ShowWindow($IisHandle, 9)
    $null = [Screen1]::MoveWindow($IisHandle, 60, 60, 940, 600, $true)
    $null = [Screen1]::SetForegroundWindow($IisHandle)
    Start-Sleep -Seconds 2
    $tree = @($iis.FindAll($Scope::Descendants, [System.Windows.Automation.Condition]::TrueCondition) | Where-Object { $_.Current.ClassName -match 'Tree' })[0]
    $box = $tree.Current.BoundingRectangle
    $null = [Screen1]::SetCursorPos([int] $box.X + 60, [int] $box.Y + 10)
    [Screen1]::mouse_event(2, 0, 0, 0, [IntPtr]::Zero)
    [Screen1]::mouse_event(4, 0, 0, 0, [IntPtr]::Zero)
    Start-Sleep -Seconds 1
    Send-Keys '{HOME}{DOWN}{RIGHT}' 5
    Send-Keys '{DOWN}{DOWN}{RIGHT}' 4
    # Default Web Site, and then My website.
    Send-Keys '{DOWN}{DOWN}' 6
    $null = [Screen1]::SetCursorPos(1500, 100)
    Start-Sleep -Seconds 1
    Save-Window 'iis-1-site' $IisHandle
    Write-Tree $iis 'iis-site'
}

Invoke-Part 'bindings' {
    Invoke-Click (Find-Any $iis 'Bindings*')
    Start-Sleep -Seconds 3
    $null = [Screen1]::SetCursorPos(1500, 100)
    Save-Screen '4-bindings'
    $script:BindingsHandle = [Screen1]::GetForegroundWindow()
    Save-Window 'iis-2-bindings' $BindingsHandle
    Write-Tree $iis 'iis-bindings'
    # The list's rows have no names here. The third one is https, for example.com: each is 19 high, below a header of 24.
    $list = @($iis.FindAll($Scope::Descendants, [System.Windows.Automation.Condition]::TrueCondition) | Where-Object { $_.Current.BoundingRectangle.Width -gt 400 -and $_.Current.BoundingRectangle.Height -eq 24 -and $_.Current.Name -eq '' })[0].Current.BoundingRectangle
    $null = [Screen1]::SetCursorPos([int] $list.X + 60, [int] $list.Y + 72)
    [Screen1]::mouse_event(2, 0, 0, 0, [IntPtr]::Zero)
    [Screen1]::mouse_event(4, 0, 0, 0, [IntPtr]::Zero)
    Start-Sleep -Seconds 1
    Invoke-Click (Find-Any $iis 'Edit...')
    Start-Sleep -Seconds 3
    $null = [Screen1]::SetCursorPos(1500, 100)
    Save-Screen '5-edit-binding'
    Save-Window 'iis-3-edit-binding' ([Screen1]::GetForegroundWindow())
    Write-Tree $iis 'iis-edit-binding'
}

# Closes the dialogs, and makes the window tall enough for the actions at the end of the list.
Invoke-Part 'taller' {
    foreach ($time in 1..3) { Send-Keys '{ESC}' 1 }
    $null = [Screen1]::MoveWindow($IisHandle, 60, 20, 1150, 1050, $true)
    Start-Sleep -Seconds 3
    Save-Window 'iis-1-site-tall' $IisHandle
}

function Show-Redirect {
    foreach ($address in 'http://example.com/', 'https://example.com/') {
        $request = [Net.HttpWebRequest]::Create($address)
        $request.AllowAutoRedirect = $false
        $answer = $request.GetResponse()
        Write-Host "  $address answers $([int] $answer.StatusCode), Location $($answer.Headers['Location']), HSTS $($answer.Headers['Strict-Transport-Security'])"
        $answer.Close()
    }
}

Invoke-Part 'HSTS' {
    [Net.ServicePointManager]::SecurityProtocol = 'Tls12'
    Show-Redirect
    Invoke-Click (Find-Any $iis 'HSTS...')
    Start-Sleep -Seconds 3
    Save-Window 'iis-4-hsts' ([Screen1]::GetForegroundWindow())
    Write-Tree $iis 'iis-hsts'
    Invoke-Click (Find-Any $iis 'Enable' 5)
    Start-Sleep -Seconds 1
    Invoke-Click (Find-Any $iis 'Redirect*' 5)
    $null = [Screen1]::SetCursorPos(1500, 100)
    Save-Window 'iis-5-hsts-filled' ([Screen1]::GetForegroundWindow())
    Invoke-Click (Find-Any $iis 'OK' 5)
    Start-Sleep -Seconds 5
    Save-Screen '6-after-hsts'
    Show-Redirect
}
Get-Process InetMgr -ErrorAction SilentlyContinue | Stop-Process -Force

# What the two browsers call things, for the steps in the guide.
foreach ($browser in @(
    @{ Name = 'edge'; File = "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe" },
    @{ Name = 'chrome'; File = "$env:ProgramFiles\Google\Chrome\Application\chrome.exe" }
)) {
    Invoke-Part $browser.Name {
        Start-Process $browser.File -ArgumentList '--no-first-run --no-default-browser-check --force-renderer-accessibility --window-size=900,700 --window-position=60,60 https://example.com/'
        Start-Sleep -Seconds 12
        Save-Screen "7-$($browser.Name)"
        $window = Get-Window '*example.com*' 10
        Write-Tree $window "$($browser.Name)-1"
        $icon = @($window.FindAll($Scope::Descendants, [System.Windows.Automation.Condition]::TrueCondition) | Where-Object { $_.Current.Name -match '^(View site information|View site info)' })[0]
        Write-Host "  the icon: $($icon.Current.Name)"
        Invoke-Click $icon
        Start-Sleep -Seconds 2
        Save-Screen "8-$($browser.Name)-icon"
        $secure = Find-Any $Automation::RootElement '*onnection is secure*' 6
        Write-Host "  then: $($secure.Current.Name)"
        Invoke-Click $secure
        Start-Sleep -Seconds 2
        Save-Screen "9-$($browser.Name)-secure"
        Write-Tree $Automation::RootElement "$($browser.Name)-2"
        Get-Process msedge, chrome -ErrorAction SilentlyContinue | Stop-Process -Force
    }
}

# What a browser here leaves on the clipboard, when a page's button copies several lines.
foreach ($copyPage in 'C:\inetpub\mywebsite\copy.html', 'C:\inetpub\wwwroot\copy.html') { [IO.File]::WriteAllText($copyPage, '<title>Copying</title><button style="position:fixed;inset:0;width:100%;height:100%" onclick="navigator.clipboard.writeText(`one\ntwo`).then(() => this.textContent = `copied`)">copy</button>') }
foreach ($browser in @(
    @{ Name = 'edge'; File = "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe"; Options = '--no-first-run --no-default-browser-check --window-size=900,700 --window-position=60,60' },
    @{ Name = 'chrome'; File = "$env:ProgramFiles\Google\Chrome\Application\chrome.exe"; Options = '--no-first-run --no-default-browser-check --window-size=900,700 --window-position=60,60' },
    @{ Name = 'firefox'; File = "$env:ProgramFiles\Mozilla Firefox\firefox.exe"; Options = '-width 900 -height 700' }
)) {
    Invoke-Part "copy with $($browser.Name)" {
        [Windows.Forms.Clipboard]::SetText('before')
        # Firefox has its own list of certificate authorities, so it gets the page as a file.
        $address = if ($browser.Name -eq 'firefox') { 'http://localhost/copy.html' } else { 'https://example.com/copy.html' }
        Start-Process $browser.File -ArgumentList "$($browser.Options) $address"
        Start-Sleep -Seconds 15
        $window = Get-Window 'Copying*' 10
        $box = $window.Current.BoundingRectangle
        $null = [Screen1]::SetForegroundWindow([IntPtr] $window.Current.NativeWindowHandle)
        $null = [Screen1]::SetCursorPos([int] ($box.X + $box.Width / 2), [int] ($box.Y + $box.Height * 0.7))
        [Screen1]::mouse_event(2, 0, 0, 0, [IntPtr]::Zero)
        [Screen1]::mouse_event(4, 0, 0, 0, [IntPtr]::Zero)
        Start-Sleep -Seconds 3
        Save-Screen "10-copy-$($browser.Name)"
        Write-Host "  the clipboard: $([Windows.Forms.Clipboard]::GetText() -replace "`r", '<CR>' -replace "`n", '<LF>')"
        Get-Process msedge, chrome, firefox -ErrorAction SilentlyContinue | Stop-Process -Force
    }
}

Stop-Api
