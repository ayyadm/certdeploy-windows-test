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
    Send-WindowsKey 0x58
    Save-Screen '2-right-click-start'
    Write-Tree $Automation::RootElement 'right-click-start'
    Send-Keys '{ESC}'
    Send-WindowsKey
    Save-Screen '3-start-menu'
    Send-Keys 'powershell' 4
    Save-Screen '4-search'
    Send-Keys '{ESC}{ESC}'
}

Invoke-Part 'setup' {
    $null = New-Item -ItemType Directory -Force 'C:\Program Files\certdeploy'
    Copy-Item -LiteralPath $Certdeploy -Destination $InstalledScript -Force
    $before = @(Get-Process powershell | ForEach-Object { $_.Id })
    Start-Process -FilePath $PowerShell -ArgumentList '-NoProfile -NoExit -Command "Set-Location ''C:\Program Files\certdeploy''; Clear-Host"'
    $window = Get-Window '*Windows PowerShell*'
    $handle = [IntPtr] $window.Current.NativeWindowHandle
    Start-Sleep -Seconds 3
    $null = [Screen1]::SetForegroundWindow($handle)
    Save-Window 'powershell-1-empty' $handle
    Send-Keys "powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\certdeploy.ps1 -Setup -Server $Server{ENTER}" 10
    Save-Window 'powershell-2-token' $handle
    [Windows.Forms.Clipboard]::SetText($FirstToken)
    Send-Keys ($FirstToken + '{ENTER}') 8
    Save-Window 'powershell-3-sites' $handle
    Send-Keys '{ENTER}' 5
    Save-Window 'powershell-4-agree' $handle
    Send-Keys '{ENTER}' 45
    Save-Window 'powershell-5-done' $handle
    [IO.File]::WriteAllText((Join-Path $Out 'setup.txt'), (Get-ConsoleText $window))
    Send-Keys 'cls{ENTER}' 2
    Send-Keys 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\Program Files\certdeploy\certdeploy.ps1" -Status{ENTER}' 12
    Save-Window 'powershell-6-status' $handle
    [IO.File]::WriteAllText((Join-Path $Out 'status.txt'), (Get-ConsoleText $window))
    Save-Screen '5-powershell'
    $null = [Screen1]::ShowWindow($handle, 6)
    Get-Bindings | Format-Table -AutoSize | Out-String | Write-Host
}

Invoke-Part 'IIS Manager' {
    Start-Process (Join-Path $System32 'inetsrv\InetMgr.exe')
    $window = Get-Window 'Internet Information Services*' 60
    $handle = [IntPtr] $window.Current.NativeWindowHandle
    Start-Sleep -Seconds 5
    $null = [Screen1]::ShowWindow($handle, 9)
    $null = [Screen1]::MoveWindow($handle, 40, 40, 1180, 720, $true)
    $null = [Screen1]::SetForegroundWindow($handle)
    Start-Sleep -Seconds 2
    Save-Screen '6-iis'
    Write-Tree $window 'iis-1'
    Send-Keys '{RIGHT}' 2
    Send-Keys '{RIGHT}' 1
    Save-Screen '7-iis-open'
    Write-Tree $window 'iis-2'
    Invoke-Click (Find-Element $window 'Sites' 5) -Double
    Start-Sleep -Seconds 2
    Invoke-Click (Find-Element $window 'My website' 5)
    Start-Sleep -Seconds 3
    Save-Window 'iis-1-site' $handle
    Write-Tree $window 'iis-3'
    Invoke-Click (Find-Element $window 'Bindings...' 5)
    Start-Sleep -Seconds 3
    Save-Screen '8-bindings'
    Save-Window 'iis-2-bindings' ([Screen1]::GetForegroundWindow())
    Write-Tree $Automation::RootElement 'iis-4'
    Send-Keys '{TAB}' 1
    $dialog = $Automation::FromHandle([Screen1]::GetForegroundWindow())
    $rows = @($dialog.FindAll($Scope::Descendants, [System.Windows.Automation.Condition]::TrueCondition) | Where-Object { $_.Current.Name -eq 'https' })
    Write-Host "  https rows: $($rows.Count)"
    Invoke-Click $rows[0]
    Invoke-Click (Find-Element $dialog 'Edit...' 5)
    Start-Sleep -Seconds 3
    Save-Screen '9-edit-binding'
    Save-Window 'iis-3-edit-binding' ([Screen1]::GetForegroundWindow())
    Write-Tree $Automation::RootElement 'iis-5'
    Send-Keys '{ESC}' 1
    Send-Keys '{ESC}' 1
    $null = [Screen1]::ShowWindow($handle, 6)
}

foreach ($tool in @(
    @{ Name = 'certificates'; File = 'certlm.msc'; Title = '*Certificates*' },
    @{ Name = 'task-scheduler'; File = 'taskschd.msc'; Title = '*Task Scheduler*' },
    @{ Name = 'event-viewer'; File = 'eventvwr.msc'; Title = '*Event Viewer*' }
)) {
    Invoke-Part $tool.Name {
        Start-Process (Join-Path $System32 'mmc.exe') -ArgumentList (Join-Path $System32 $tool.File)
        $window = Get-Window $tool.Title 40
        $handle = [IntPtr] $window.Current.NativeWindowHandle
        Start-Sleep -Seconds 6
        $null = [Screen1]::ShowWindow($handle, 9)
        $null = [Screen1]::MoveWindow($handle, 40, 40, 1180, 720, $true)
        $null = [Screen1]::SetForegroundWindow($handle)
        Start-Sleep -Seconds 2
        if ($tool.Name -eq 'certificates') {
            Invoke-Click (Find-Element $window 'Personal' 5 'TreeItem') -Double
            Invoke-Click (Find-Element $window 'Certificates' 5 'TreeItem')
        } elseif ($tool.Name -eq 'event-viewer') {
            Invoke-Click (Find-Element $window 'Windows Logs' 5 'TreeItem') -Double
            Invoke-Click (Find-Element $window 'Application' 5 'TreeItem')
        } else {
            Invoke-Click (Find-Element $window 'Task Scheduler Library' 5 'TreeItem')
        }
        Start-Sleep -Seconds 4
        Save-Window $tool.Name $handle
        Write-Tree $window $tool.Name
        $null = [Screen1]::ShowWindow($handle, 6)
    }
}

Stop-Api
