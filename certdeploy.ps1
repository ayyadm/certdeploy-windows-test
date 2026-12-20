#Requires -Version 5.1

<#
.SYNOPSIS
    certdeploy for Windows: installs certificates from ssl.redbit.net in IIS, with a deploy token.

.DESCRIPTION
    It comes as it is, without guarantees. The terms: https://ssl.redbit.net/terms

    To see its options, how to do things, and the settings in a config, run it with -Help.

    For each config, it asks whether the certificate has changed. When it has, it fetches it as a PFX with a deploy
    token, checks it, and imports it into the computer's Personal store with its intermediates. Then it moves every
    IIS HTTPS binding that used an earlier version to the new one, and puts it on the HTTPS bindings of the sites the
    config names, if they're for the certificate's names or for any name. If IIS refuses the change, it puts the
    previous certificate back on those bindings and removes the new one. Earlier versions stay until they expire, in
    case something else uses them, and then it removes them.

    A config file holds one certificate's settings, one per line:

        server=https://ssl.redbit.net
        token=ck_deploy_...          a deploy token that opens private keys
        certificate=12               the certificate's ID
        site=Default Web Site        optional, and can repeat: use it on this site's HTTPS bindings
        proxy=http://10.0.0.1:3128   optional: reach the server through this proxy

    The config holds your token, so only SYSTEM and Administrators may read it: certdeploy refuses one that other
    users can read or change.

    It writes what it installs, and any problem, to the Application event log as source certdeploy, and to the
    console. It exits with 0 when nothing is wrong, 1 when something is, and 2 when you give it an option that
    doesn't exist.

    It needs Windows Server 2019 or newer with IIS, and Windows PowerShell 5.1, which comes with Windows. Run it as
    an administrator, or as SYSTEM from Task Scheduler.

    Guide: https://ssl.redbit.net/deploy/iis

.PARAMETER Path
    Config files, or folders of *.conf files. Default: every *.conf file in C:\ProgramData\certdeploy.

.PARAMETER Setup
    Sets certdeploy up, or gives it a new token. It asks for your deploy token, checks it, and asks which IIS sites
    use each certificate. Once you agree to what it will do, it saves the configs, adds HTTPS bindings the sites need,
    installs the certificates, and runs certdeploy twice a day from Task Scheduler.

.PARAMETER Status
    Says whether each certificate is installed, current and in use, and whether Task Scheduler runs certdeploy. It
    changes nothing.

.PARAMETER Server
    With -Setup: the address certdeploy fetches certificates from. Default: https://ssl.redbit.net.

.PARAMETER Help
    Shows the options, how to do things, and the settings in a config.

.PARAMETER Version
    Shows certdeploy's version.

.EXAMPLE
    powershell.exe -ExecutionPolicy Bypass -File certdeploy.ps1 -Setup

    Sets this server up. Run it as an administrator.

.EXAMPLE
    powershell.exe -ExecutionPolicy Bypass -File certdeploy.ps1 -Status

    Says whether everything works.

.EXAMPLE
    powershell.exe -ExecutionPolicy Bypass -File certdeploy.ps1

    Installs new certificates now, as Task Scheduler does twice a day.
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0, ValueFromRemainingArguments = $true)]
    [string[]] $Path,

    [switch] $Setup,

    [switch] $Status,

    [string] $Server = '',

    [switch] $Help,

    [switch] $Version
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

# Goes up with every change we publish. The copy on a server stays as it is until you download certdeploy again, and
# our API keeps answering older ones. The first number is the one in its address, /v1: every 1.x works with the configs
# you have, and updating never moves you to a 2.x. Before 1.4, it was one number: 4 was the last.
$CertdeployVersion = '1.8'
$DefaultServer = 'https://ssl.redbit.net'
$Guide = "$DefaultServer/deploy/iis"
$OnWindows = [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT
$DefaultConfigDirectory = if ($env:ProgramData) { Join-Path $env:ProgramData 'certdeploy' } else { '' }
$WindowsInstallPath = if ($env:ProgramFiles) { Join-Path $env:ProgramFiles 'certdeploy\certdeploy.ps1' } else { '' }
$SystemSid = 'S-1-5-18'
$AdministratorsSid = 'S-1-5-32-544'
$EventSource = 'certdeploy'
# How to run this copy again, for the messages: the whole command, as PowerShell doesn't find a script by its name.
$RunCommand = 'powershell.exe -ExecutionPolicy Bypass -File "{0}"' -f $(if ($PSCommandPath) { $PSCommandPath } else { 'certdeploy.ps1' })
$Interactive = [Environment]::UserInteractive -and -not [Console]::IsOutputRedirected
# Set by -Status, which leaves the event log alone.
$ConsoleOnly = $false
# How long a run waits for another one that's installing the same certificate.
$LockSeconds = 60
# What each token can do, so -Status asks once for configs with the same one.
$TokenLists = @{}
# A certificate in these states has a working version to install.
$IssuedStatuses = 'active', 'renewing', 'renewal_failed', 'dns_removed'

# A config problem: reported as it is, with the config's path.
class CertdeployConfigError : Exception {
    CertdeployConfigError([string] $Message) : base($Message) {}
}

function Show-Help {
    [Console]::Out.WriteLine(@'
certdeploy installs your certificates from ssl.redbit.net in IIS on this
server, and every renewal after that.

Open PowerShell as an administrator, and go to certdeploy's folder first:

  cd 'C:\Program Files\certdeploy'

Usage:
  powershell.exe -ExecutionPolicy Bypass -File certdeploy.ps1 [OPTION]

Options:
  -Setup        set this server up, or give it a new token
  -Status       is it all working? Checks, and changes nothing
  (none)        install new certificates now. Task Scheduler runs this
  FILE ...      only these configs, or folders of them. Goes with -Status too.
                Without one, certdeploy uses every .conf file in its folder
  -Server URL   with -Setup: get certificates from this address, not from
                https://ssl.redbit.net
  -Help         show this help
  -Version      show the version

How to:
  Add a certificate    Make a deploy token for every certificate this server
                       uses, and run -Setup.
  Use a new token      Run -Setup, and paste the new token.
  Use it on more sites Run -Setup again, and pick the sites.
  Install one again    Delete it in certlm.msc, under Personal, and run
                       certdeploy straight away.
  Stop one             Pick another certificate for its sites in IIS Manager.
                       Then delete its config.
  Update or remove certdeploy: see https://ssl.redbit.net/deploy/iis#later

Files (NAME is the certificate's first name, such as example.com):
  C:\ProgramData\certdeploy\NAME.conf   its config, with your deploy token
  The certificates go in the computer's Personal store: see certlm.msc.

Settings in a config, one on each line:
  token=ck_deploy_...   your deploy token
  certificate=12        the certificate's ID: the number at the end of its
                        page's address
  site=NAME             an IIS site that uses it. Can repeat. certdeploy puts
                        it on the HTTPS bindings that are for its names, and
                        on those without a host name
  proxy=http://IP:PORT  a proxy to reach us through
  server=URL            where certificates come from, if not from
                        https://ssl.redbit.net

  If IIS refuses a new certificate, the previous one goes back.

Its messages are in Event Viewer too: under Windows Logs, Application, with
certdeploy as the source.

Exit codes:
  0   nothing is wrong
  1   something is wrong: the message says what
  2   there's no such option, and nothing was done

Guide: https://ssl.redbit.net/deploy/iis
'@)
}

function Write-EventRecord([string] $Message, [string] $Type, [int] $EventId) {
    if (-not $OnWindows -or $ConsoleOnly) {
        return
    }
    try {
        if (-not [Diagnostics.EventLog]::SourceExists($EventSource)) {
            [Diagnostics.EventLog]::CreateEventSource($EventSource, 'Application')
        }
        # Windows refuses an event of more than 31,839 characters, such as one that names hundreds of bindings.
        if ($Message.Length -gt 30000) {
            $Message = $Message.Substring(0, 30000) + '...'
        }
        [Diagnostics.EventLog]::WriteEntry($EventSource, $Message, [Diagnostics.EventLogEntryType] $Type, $EventId)
    } catch {
        # Without the event log, the message still goes to the console.
    }
}

function Write-Message([string] $Message) {
    [Console]::Out.WriteLine("certdeploy: $Message")
}

function Write-Installed([string] $Message) {
    Write-Message $Message
    Write-EventRecord $Message 'Information' 1
}

function Write-Problem([string] $Message) {
    [Console]::Error.WriteLine("certdeploy: $Message")
    Write-EventRecord "$Message`r`n`r`nGuide: $Guide" 'Error' 2
}

# A problem with what you typed, or in setup, where you're watching: only on the console.
function Write-SetupProblem([string] $Message) {
    [Console]::Error.WriteLine("certdeploy: $Message")
}

function Format-Date([datetime] $Date) {
    # Some languages count years from another date, such as 2570 for 2027 in Thai.
    return $Date.ToUniversalTime().ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
}

# Refuses a config that anyone but SYSTEM and Administrators can read or change: it holds a token.
function Assert-PrivateConfig([string] $File) {
    # A file's owner can always change who can read it.
    $owner = (Get-Acl -LiteralPath $File).GetOwner([Security.Principal.SecurityIdentifier]).Value
    if (-not (Test-TrustedOwner $owner)) {
        throw [CertdeployConfigError]::new("${File}: it belongs to $(Get-AccountName $owner), who isn't an administrator here, so they can read or change it. If what's in it is right, run: icacls `"$File`" /setowner *$AdministratorsSid")
    }
    # Read Data, Write Data, Append Data, Delete, Change Permissions, Take Ownership, and Generic All, Write and Read.
    $rights = 0x1L -bor 0x2L -bor 0x4L -bor 0x10000L -bor 0x40000L -bor 0x80000L -bor 0x10000000L -bor 0x40000000L -bor 0x80000000L
    foreach ($rule in (Get-Acl -LiteralPath $File).Access) {
        if ($rule.AccessControlType -ne [Security.AccessControl.AccessControlType]::Allow) {
            continue
        }
        try {
            $sid = $rule.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value
        } catch {
            $sid = $rule.IdentityReference.Value
        }
        if ($sid -eq $SystemSid -or $sid -eq $AdministratorsSid) {
            continue
        }
        if (([long] $rule.FileSystemRights -band $rights) -ne 0) {
            throw [CertdeployConfigError]::new("${File}: $($rule.IdentityReference) can read or change it, and it holds your token. Run: icacls `"$File`" /inheritance:r /grant:r *S-1-5-18:F *S-1-5-32-544:F /remove:g *$sid")
        }
    }
}

# Whether an account that owns a file can be trusted with it: SYSTEM, the administrators, or one of them.
function Test-TrustedOwner([string] $Sid) {
    if ($Sid -in $SystemSid, $AdministratorsSid, [Security.Principal.WindowsIdentity]::GetCurrent().User.Value) {
        return $true
    }
    try {
        return @(Get-LocalGroupMember -SID $AdministratorsSid -ErrorAction Stop | ForEach-Object { [string] $_.SID }) -contains $Sid
    } catch {
        return $false
    }
}

function Get-AccountName([string] $Sid) {
    try {
        return (New-Object Security.Principal.SecurityIdentifier($Sid)).Translate([Security.Principal.NTAccount]).Value
    } catch {
        return $Sid
    }
}

# A config's lines. Notepad and Windows PowerShell can save it in the computer's own character set, which matters for a
# site's name, so anything that isn't UTF-8 is read as that.
function Read-ConfigLines([string] $File) {
    try {
        $text = [IO.File]::ReadAllText($File, (New-Object Text.UTF8Encoding($false, $true)))
    } catch [Text.DecoderFallbackException] {
        $text = [IO.File]::ReadAllText($File, [Text.Encoding]::Default)
    }

    return $text -split "`r?`n"
}

function Read-Config([string] $File) {
    if ($OnWindows) {
        Assert-PrivateConfig $File
    }

    $config = @{ server = $DefaultServer; token = ''; certificate = ''; site = @(); proxy = '' }
    $lineNumber = 0
    foreach ($rawLine in @(Read-ConfigLines $File)) {
        $lineNumber++
        $line = $rawLine.Trim()
        if ($line -eq '' -or $line.StartsWith('#')) {
            continue
        }
        $equals = $line.IndexOf('=')
        if ($equals -lt 1) {
            throw [CertdeployConfigError]::new("$File, line ${lineNumber}: expected setting=value.")
        }
        $setting = $line.Substring(0, $equals).Trim()
        $value = $line.Substring($equals + 1).Trim()
        switch ($setting) {
            'server' { $config.server = $value.TrimEnd('/') }
            'token' { $config.token = $value }
            'certificate' { $config.certificate = $value }
            'site' { $config.site += $value }
            'proxy' { $config.proxy = $value.TrimEnd('/') }
            'own_key' { throw [CertdeployConfigError]::new("$File, line ${lineNumber}: own_key= is for certdeploy on Linux. In IIS, certdeploy can't install a certificate whose key you made yourself: see $Guide#own-key") }
            default { throw [CertdeployConfigError]::new("$File, line ${lineNumber}: there's no setting called `"$setting`".") }
        }
    }

    if (-not (Test-ServerAddress $config.server)) {
        throw [CertdeployConfigError]::new("${File}: server must be an https:// address.")
    }
    if ($config.token -eq '') {
        throw [CertdeployConfigError]::new("${File}: set token= to a deploy token.")
    }
    if ($config.token -notmatch '^ck_') {
        throw [CertdeployConfigError]::new("${File}: tokens start with ck_. Copy it again.")
    }
    if ($config.token -notmatch '^ck_[A-Za-z0-9_-]+$') {
        throw [CertdeployConfigError]::new("${File}: the token isn't complete. Copy it again.")
    }
    if ($config.certificate -notmatch '^\d+$') {
        throw [CertdeployConfigError]::new("${File}: set certificate= to the certificate's ID, a number.")
    }
    if ($config.proxy -and $config.proxy -notmatch '^http://[^/]+$') {
        throw [CertdeployConfigError]::new("${File}: proxy must be an address like http://10.0.0.1:3128.")
    }

    return $config
}

# Plain HTTP is only for this computer.
function Test-ServerAddress([string] $Address) {
    return $Address -match '^https://.' -or $Address -match '^http://(localhost|127\.0\.0\.1)(:\d+)?$'
}

# The configs in a folder, with the certificate and sites each is for. It skips what it can't read: installing that
# config says what's wrong with it.
function Get-ConfigSummaries([string] $Directory) {
    if (-not $Directory -or -not (Test-Path -LiteralPath $Directory -PathType Container)) {
        return
    }
    foreach ($file in @(Get-ChildItem -LiteralPath $Directory -Filter '*.conf' -File | Sort-Object Name)) {
        try {
            $lines = @(Read-ConfigLines $file.FullName)
        } catch {
            continue
        }
        $settings = @{ server = ''; token = ''; certificate = ''; site = @(); proxy = '' }
        foreach ($line in $lines) {
            if ($line -match '^\s*(server|token|certificate|site|proxy)\s*=\s*(.*?)\s*$') {
                if ($Matches[1] -eq 'site') {
                    $settings.site += $Matches[2]
                } else {
                    $settings[$Matches[1]] = $Matches[2]
                }
            }
        }
        [pscustomobject] @{ File = $file.FullName; Name = $file.BaseName; Id = $settings.certificate; Sites = $settings.site; Server = $settings.server; Token = $settings.token; Proxy = $settings.proxy; Lines = $lines }
    }
}

# Calls the API, and returns the status and the body. Any status is an answer. When there's none, the status is 0, with
# the reason. A failure that can pass gets two more tries.
function Invoke-Api([string] $Url, [string] $Token, [string] $Accept, [hashtable] $Headers = @{}, [string] $Proxy = '') {
    $answer = $null
    foreach ($delay in 0, 2, 5) {
        Start-Sleep -Seconds $delay
        $answer = Send-ApiRequest $Url $Token $Accept $Headers $Proxy
        if ($answer.Status -ne 0 -and $answer.Status -lt 500) {
            break
        }
    }

    return $answer
}

function Send-ApiRequest([string] $Url, [string] $Token, [string] $Accept, [hashtable] $Headers, [string] $Proxy) {
    $request = [Net.HttpWebRequest]::Create($Url)
    $request.Method = 'GET'
    $request.Timeout = 60000
    $request.ReadWriteTimeout = 60000
    $request.AllowAutoRedirect = $false
    $request.UserAgent = "certdeploy-windows/$CertdeployVersion"
    $request.Accept = $Accept
    $request.Headers.Add('Authorization', 'Bearer ' + $Token)
    foreach ($header in $Headers.GetEnumerator()) {
        $request.Headers.Add($header.Key, $header.Value)
    }
    if ($Proxy) {
        $webProxy = New-Object Net.WebProxy($Proxy)
        $webProxy.UseDefaultCredentials = $true
        $request.Proxy = $webProxy
    } elseif ($null -ne $request.Proxy) {
        # The proxy in Windows' own settings can want you to sign in too.
        $request.Proxy.Credentials = [Net.CredentialCache]::DefaultCredentials
    }

    try {
        $response = $request.GetResponse()
    } catch {
        $webError = $_.Exception
        while ($null -ne $webError -and -not ($webError -is [Net.WebException])) {
            $webError = $webError.InnerException
        }
        if ($null -eq $webError) {
            throw
        }
        if ($null -eq $webError.Response) {
            return @{ Status = 0; Body = [byte[]] @(); Reason = $webError.Message }
        }
        $response = $webError.Response
    }

    try {
        $body = New-Object IO.MemoryStream
        $response.GetResponseStream().CopyTo($body)

        return @{ Status = [int] $response.StatusCode; Body = $body.ToArray() }
    } catch {
        return @{ Status = 0; Body = [byte[]] @(); Reason = (Get-Reason $_) }
    } finally {
        $response.Close()
    }
}

# Fetches one of a certificate's files.
function Invoke-CertificateApi([hashtable] $Config, [string] $File, [string] $ETag, [string] $PfxPassword) {
    $headers = @{}
    if ($ETag) {
        $headers['If-None-Match'] = $ETag
    }
    if ($PfxPassword) {
        $headers['X-Pfx-Password'] = $PfxPassword
    }

    return Invoke-Api ('{0}/api/v1/certificates/{1}/latest/{2}' -f $Config.server, $Config.certificate, $File) $Config.token 'application/json' $headers $Config.proxy
}

# The API's error code, its message for people, and the address it saw. All are empty when the answer isn't one of ours.
function Get-ApiError([hashtable] $Answer) {
    $result = @{ Code = ''; Message = ''; Address = '' }
    try {
        $apiError = ([Text.Encoding]::UTF8.GetString($Answer.Body) | ConvertFrom-Json).error
        $result.Message = [string] $apiError.message
        $result.Code = [string] $apiError.code
        $result.Address = [string] $apiError.details.address
    } catch {
        # Not our JSON, or no address in it.
    }

    return $result
}

function Get-NewTokenAdvice([string] $Server, [string] $File) {
    return "Make a new one on $Server/api-tokens, then put it in $File, or run setup again and paste it: $RunCommand -Setup"
}

# What's wrong when we didn't send what certdeploy asked for, and what to do about it.
function Get-ApiProblem([hashtable] $Answer, [string] $Server, [string] $File, [string] $CertificateId) {
    $newToken = Get-NewTokenAdvice $Server $File
    $apiError = Get-ApiError $Answer
    $address = if ($apiError.Address) { ", $($apiError.Address)" } else { '' }
    switch ($apiError.Code) {
        '' { break }
        'unauthenticated' { return "your deploy token stopped working: it was revoked, or it has expired. $newToken" }
        'address_not_allowed' { return "your deploy token doesn't allow this server's address$address. $newToken" }
        'missing_scope' { return "your deploy token can't open private keys. $newToken Leave `"Let it open private keys on our side`" ticked." }
        'token_cannot_open_keys' { return "your deploy token can't open private keys. $newToken Leave `"Let it open private keys on our side`" ticked." }
        'not_found' { return "your deploy token can't get certificate $CertificateId. If you deleted that certificate on our site, it was revoked too, so browsers may refuse it: use another one, and delete $File. If not, the token is for other certificates. $newToken" }
        'private_key_not_held' { return "we never had its private key: you made it yourself, and gave us a CSR. So certdeploy can't install it in IIS. See $Guide#own-key" }
        'rate_limited' { return "$Server got too many requests. certdeploy tries again on its next run." }
        default { return "$($apiError.Message) ($($apiError.Code), HTTP $($Answer.Status))" }
    }
    if ($Answer.Status -eq 0) {
        return "couldn't reach ${Server}: $(([string] $Answer.Reason).TrimEnd('.')). Check this server's internet connection, its proxy if it needs one, and that its firewall allows HTTPS. certdeploy tries again on its next run."
    }
    if ($Answer.Status -eq 407) {
        return "your proxy refused this account (HTTP 407). Let this server through it without signing in, or set proxy= in $File to a proxy that does."
    }
    if ($Answer.Status -ge 500) {
        return "$Server has a problem right now (HTTP $($Answer.Status)). certdeploy tries again on its next run."
    }

    return "$Server answered HTTP $($Answer.Status). Check server= in $File."
}

# The first certificate in a PEM file, or $null.
function ConvertFrom-PemCertificate([byte[]] $Bytes) {
    $match = [regex]::Match([Text.Encoding]::ASCII.GetString($Bytes), '-----BEGIN CERTIFICATE-----([A-Za-z0-9+/=\s]+)-----END CERTIFICATE-----')
    if (-not $match.Success) {
        return $null
    }

    return New-Object Security.Cryptography.X509Certificates.X509Certificate2 -ArgumentList (, [Convert]::FromBase64String(($match.Groups[1].Value -replace '\s', '')))
}

# A serial number as our ETags have it: lowercase hex, without the leading zero byte DER adds to some.
function Get-SerialHex([Security.Cryptography.X509Certificates.X509Certificate2] $Certificate) {
    $hex = $Certificate.SerialNumber.ToLowerInvariant()
    while ($hex.Length -gt 2 -and $hex.StartsWith('00')) {
        $hex = $hex.Substring(2)
    }

    return $hex
}

# The innermost message of an error, without PowerShell's "Exception calling ..." around it.
function Get-Reason($ErrorRecord) {
    $exception = $ErrorRecord.Exception
    while ($null -ne $exception.InnerException) {
        $exception = $exception.InnerException
    }

    return $exception.Message
}

function ConvertTo-Hex([byte[]] $Bytes) {
    if ($null -eq $Bytes -or $Bytes.Length -eq 0) {
        return ''
    }

    return [BitConverter]::ToString($Bytes).Replace('-', '')
}

function ConvertFrom-Hex([string] $Hex) {
    $bytes = New-Object byte[] ($Hex.Length / 2)
    for ($index = 0; $index -lt $bytes.Length; $index++) {
        $bytes[$index] = [Convert]::ToByte($Hex.Substring($index * 2, 2), 16)
    }

    return , $bytes
}

function New-PfxPassword {
    $bytes = New-Object byte[] 24
    $random = [Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $random.GetBytes($bytes)
    } finally {
        $random.Dispose()
    }

    return [Convert]::ToBase64String($bytes)
}

# The host names a certificate is for. Windows shows that part of a certificate in its own language, so this reads the
# bytes: a list of names, each with a type, a length and a value. Type 0x82 is a host name.
function Get-CertificateNames([Security.Cryptography.X509Certificates.X509Certificate2] $Certificate) {
    foreach ($extension in $Certificate.Extensions) {
        if ($extension.Oid.Value -ne '2.5.29.17') {
            continue
        }
        $bytes = $extension.RawData
        $position = 0
        while ($position + 1 -lt $bytes.Length) {
            $type = $bytes[$position]
            $length = [int] $bytes[$position + 1]
            $position += 2
            if ($length -gt 127) {
                $lengthBytes = $length - 128
                $length = 0
                for ($index = 0; $index -lt $lengthBytes; $index++) {
                    $length = $length * 256 + $bytes[$position]
                    $position++
                }
            }
            if ($type -eq 0x30) {
                # The list itself: go on with what's in it.
                continue
            }
            if ($type -eq 0x82) {
                [Text.Encoding]::ASCII.GetString($bytes, $position, $length)
            }
            $position += $length
        }
    }
}

# What certdeploy needs to know about a certificate.
function Get-CertificateInfo([Security.Cryptography.X509Certificates.X509Certificate2] $Certificate) {
    return @{
        Serial = Get-SerialHex $Certificate
        Thumbprint = $Certificate.Thumbprint
        NotBefore = $Certificate.NotBefore
        NotAfter = $Certificate.NotAfter
        Names = @(Get-CertificateNames $Certificate)
    }
}

function Test-Expired([hashtable] $Certificate) {
    return $Certificate.NotAfter -le (Get-Date)
}

# Whether a certificate should have been renewed by now: it has under 14 days left, or under a sixth of its lifetime
# when that's shorter.
function Test-EndsSoon([hashtable] $Certificate) {
    $limit = [math]::Min(14, ($Certificate.NotAfter - $Certificate.NotBefore).TotalDays / 6)

    return ($Certificate.NotAfter - (Get-Date)).TotalDays -lt $limit
}

# What a certificate is called in the store, so certdeploy can find the ones it installed for a config.
function Get-FriendlyName([string] $Name, [string] $CertificateId, [datetime] $NotAfter) {
    return '{0} (certdeploy {1}, until {2})' -f $Name, $CertificateId, (Format-Date $NotAfter)
}

# The certificates certdeploy installed for this certificate ID, newest first. IIS can't use one without its private key.
function Get-OurCertificates([string] $CertificateId) {
    $store = New-Object Security.Cryptography.X509Certificates.X509Store('My', 'LocalMachine')
    $store.Open('ReadOnly')
    try {
        return @($store.Certificates | Where-Object { $_.FriendlyName -like "* (certdeploy $CertificateId, *" -and $_.HasPrivateKey } | Sort-Object NotBefore, NotAfter -Descending)
    } finally {
        $store.Close()
    }
}

function Test-InStore([string] $Thumbprint) {
    $store = New-Object Security.Cryptography.X509Certificates.X509Store('My', 'LocalMachine')
    $store.Open('ReadOnly')
    try {
        return $store.Certificates.Find('FindByThumbprint', $Thumbprint, $false).Count -gt 0
    } finally {
        $store.Close()
    }
}

# Opens the PFX in memory, without storing its key, and returns what's in it. Throws when it isn't usable.
function Read-Pfx([byte[]] $Bytes, [string] $Password) {
    $flags = [Security.Cryptography.X509Certificates.X509KeyStorageFlags]::EphemeralKeySet
    $collection = New-Object Security.Cryptography.X509Certificates.X509Certificate2Collection
    $collection.Import($Bytes, $Password, $flags)
    try {
        $leaves = @($collection | Where-Object { $_.HasPrivateKey })
        if ($leaves.Count -ne 1) {
            throw "the PFX we got has no private key. Nothing was changed."
        }
        $pfx = Get-CertificateInfo $leaves[0]
        if ($pfx.Names.Count -eq 0) {
            $pfx.Names = @($leaves[0].GetNameInfo([Security.Cryptography.X509Certificates.X509NameType]::DnsName, $false))
        }
        $pfx.Name = $pfx.Names[0]

        return $pfx
    } finally {
        foreach ($certificate in $collection) {
            $certificate.Reset()
        }
    }
}

# Imports the PFX for the computer: the certificate and its key into Personal, the intermediates into Intermediate
# Certification Authorities.
function Install-Pfx([byte[]] $Bytes, [string] $Password, [string] $FriendlyName) {
    $flags = [Security.Cryptography.X509Certificates.X509KeyStorageFlags] 'MachineKeySet, PersistKeySet'
    $collection = New-Object Security.Cryptography.X509Certificates.X509Certificate2Collection
    $collection.Import($Bytes, $Password, $flags)

    $personal = New-Object Security.Cryptography.X509Certificates.X509Store('My', 'LocalMachine')
    $intermediates = New-Object Security.Cryptography.X509Certificates.X509Store('CA', 'LocalMachine')
    $personal.Open('ReadWrite')
    $intermediates.Open('ReadWrite')
    try {
        foreach ($certificate in $collection) {
            if ($certificate.HasPrivateKey) {
                $certificate.FriendlyName = $FriendlyName
                $personal.Add($certificate)
            } elseif ($certificate.Subject -ne $certificate.Issuer) {
                $intermediates.Add($certificate)
            }
        }
    } finally {
        $personal.Close()
        $intermediates.Close()
    }
}

# When SYSTEM imports an RSA key, such as from Task Scheduler, Windows lets only SYSTEM use it. An administrator who then
# runs certdeploy can't: Windows says there's no such key. So this gives Administrators access, as Windows itself does with
# every other key imported for the computer. IIS doesn't need it, so the certificate is installed without it too.
function Grant-KeyToAdministrators([string] $Thumbprint) {
    if ([Security.Principal.WindowsIdentity]::GetCurrent().User.Value -ne $SystemSid) {
        return
    }
    try {
        $key = (Get-Item -LiteralPath "Cert:\LocalMachine\My\$Thumbprint").PrivateKey
    } catch {
        # An ECDSA key: .NET can't open it this way, and Administrators have access already.
        return
    }
    if ($key -isnot [Security.Cryptography.RSACryptoServiceProvider]) {
        return
    }
    try {
        $container = $key.CspKeyContainerInfo
        $administrators = New-Object Security.Principal.SecurityIdentifier($AdministratorsSid)
        $access = $container.CryptoKeySecurity
        if (@($access.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) | Where-Object { $_.IdentityReference -eq $administrators }).Count -gt 0) {
            return
        }
        $access.AddAccessRule((New-Object Security.AccessControl.CryptoKeyAccessRule($administrators, 'FullControl', 'Allow')))
        $parameters = New-Object Security.Cryptography.CspParameters($container.ProviderType, $container.ProviderName, $container.KeyContainerName)
        $parameters.Flags = 'UseMachineKeyStore, UseExistingKey'
        $parameters.KeyNumber = [int] $container.KeyNumber
        $parameters.CryptoKeySecurity = $access
        # Opening the key with these parameters is what saves the new access.
        (New-Object Security.Cryptography.RSACryptoServiceProvider($parameters)).Dispose()
    } catch {
        Write-Message "couldn't let administrators use the new private key, so only Task Scheduler can put it on another site: $(Get-Reason $_)"
    }
}

# Signs something with a certificate's private key, as IIS will, and throws when that doesn't work. When IIS refuses a
# certificate, it takes the one it had off the binding too, so this comes before any binding is changed.
function Confirm-PrivateKey([string] $Thumbprint) {
    $certificate = Get-Item -LiteralPath "Cert:\LocalMachine\My\$Thumbprint"
    $data = [Text.Encoding]::ASCII.GetBytes('certdeploy')
    $sha256 = [Security.Cryptography.HashAlgorithmName]::SHA256
    $rsa = [Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($certificate)
    if ($rsa) {
        $null = $rsa.SignData($data, $sha256, [Security.Cryptography.RSASignaturePadding]::Pkcs1)
        return
    }
    $ecdsa = [Security.Cryptography.X509Certificates.ECDsaCertificateExtensions]::GetECDsaPrivateKey($certificate)
    if (-not $ecdsa) {
        throw "it isn't in the certificate store."
    }
    $null = $ecdsa.SignData($data, $sha256)
}

function Remove-OurCertificate([string] $Thumbprint) {
    Remove-Item -LiteralPath "Cert:\LocalMachine\My\$Thumbprint" -DeleteKey
}

function Get-ServerManager {
    if (-not ('Microsoft.Web.Administration.ServerManager' -as [type])) {
        $library = Join-Path $env:windir 'System32\inetsrv\Microsoft.Web.Administration.dll'
        if (-not (Test-Path -LiteralPath $library)) {
            throw "IIS isn't installed here: there's no $library."
        }
        $null = [Reflection.Assembly]::LoadFrom($library)
    }

    return New-Object Microsoft.Web.Administration.ServerManager
}

# Every HTTPS binding with a certificate from a store, with its site. Bindings that use the Central Certificate
# Store are left alone.
function Get-HttpsBindings($Manager) {
    foreach ($site in $Manager.Sites) {
        foreach ($binding in $site.Bindings) {
            $flags = if ($binding.Protocol -eq 'https') { [int] $binding.GetAttributeValue('sslFlags') } else { 0 }
            if ($binding.Protocol -ne 'https' -or ($flags -band 2) -ne 0) {
                continue
            }
            # It's written as address:port:host name.
            $information = [string] $binding.BindingInformation
            $colon = $information.LastIndexOf(':')
            [pscustomobject] @{
                Site = [string] $site.Name
                Information = $information
                Endpoint = $information.Substring(0, $colon)
                HostName = $information.Substring($colon + 1)
                UsesSni = ($flags -band 1) -ne 0
                Thumbprint = ConvertTo-Hex $binding.CertificateHash
                Store = $binding.CertificateStoreName
                Binding = $binding
                Change = $false
            }
        }
    }
}

# A site's HTTPS bindings that use the Central Certificate Store.
function Get-CentralBindings($Site) {
    foreach ($binding in $Site.Bindings) {
        if ($binding.Protocol -eq 'https' -and ([int] $binding.GetAttributeValue('sslFlags') -band 2) -ne 0) {
            [string] $binding.BindingInformation
        }
    }
}

# Whether one of a certificate's names covers a host name: the same name, or a wildcard one level up.
function Test-NameCovers([string[]] $Names, [string] $HostName) {
    if ($HostName -match '[^\x00-\x7F]') {
        try {
            $HostName = (New-Object Globalization.IdnMapping).GetAscii($HostName)
        } catch {
            return $false
        }
    }
    foreach ($name in $Names) {
        if ($HostName -eq $name) {
            return $true
        }
        $dot = $HostName.IndexOf('.')
        if ($name.StartsWith('*.') -and $dot -gt 0 -and $HostName.Substring($dot + 1) -eq $name.Substring(2)) {
            return $true
        }
    }

    return $false
}

# The name of another config that's for a binding's site too, and whose certificate is on that binding and good for it.
# Otherwise, two configs for one site would take its bindings from each other on every run.
function Get-BindingOwner($Entry, $OtherConfigs) {
    foreach ($other in $OtherConfigs) {
        if ($other.Sites -notcontains $Entry.Site) {
            continue
        }
        foreach ($certificate in @(Get-OurCertificates $other.Id)) {
            if ($certificate.Thumbprint -eq $Entry.Thumbprint -and $certificate.NotAfter -gt (Get-Date) -and
                ($Entry.HostName -eq '' -or (Test-NameCovers @(Get-CertificateNames $certificate) $Entry.HostName))) {
                return $other.Name
            }
        }
    }

    return ''
}

# Which bindings should move to a certificate: the ones that use an earlier version of it, and the HTTPS bindings of the
# config's sites that are for its names, or for any name. Returns those that don't use it yet, and what's wrong with
# sites that can't.
function Get-BindingPlan($Manager, [string] $File, [hashtable] $Config, [hashtable] $Certificate) {
    $bindings = @(Get-HttpsBindings $Manager)
    $problems = @()
    $earlier = @{}
    foreach ($installed in @(Get-OurCertificates $Config.certificate)) {
        if ($installed.Thumbprint -ne $Certificate.Thumbprint) {
            $earlier[$installed.Thumbprint] = Get-CertificateInfo $installed
        }
    }
    foreach ($entry in $bindings) {
        if (-not $entry.Thumbprint -or -not $earlier.ContainsKey($entry.Thumbprint)) {
            continue
        }
        $entry.Change = $true
        $previous = $earlier[$entry.Thumbprint]
        if ($entry.HostName -eq '' -or (Test-NameCovers $Certificate.Names $entry.HostName) -or
            (Test-Expired $previous) -or -not (Test-NameCovers $previous.Names $entry.HostName)) {
            continue
        }
        # Its name was taken out of the certificate. The earlier version still has it, so that's the better one for this
        # binding, unless the binding shares its certificate with one that needs the new version.
        $sharing = @($bindings | Where-Object {
            -not $entry.UsesSni -and -not $_.UsesSni -and $_.Endpoint -eq $entry.Endpoint -and
            ($_.HostName -eq '' -or (Test-NameCovers $Certificate.Names $_.HostName))
        })
        $noLonger = "the new certificate isn't for $($entry.HostName) any more"
        if ($sharing.Count -eq 0) {
            $entry.Change = $false
            $problems += "$noLonger, so the binding $($entry.Information) of `"$($entry.Site)`" keeps the previous one, which expires on $(Format-Date $previous.NotAfter). Give it another certificate in IIS Manager before then."
        } else {
            $problems += "$noLonger, but the binding $($entry.Information) of `"$($entry.Site)`" shares its certificate with $(Get-BindingList $sharing). In IIS Manager, tick `"Require Server Name Indication`" on them, and give it another certificate."
        }
    }

    $otherConfigs = @()
    if ($Config.site.Count -gt 0) {
        $otherConfigs = @(Get-ConfigSummaries (Split-Path -Parent $File) | Where-Object { $_.Id -ne $Config.certificate })
    }
    foreach ($siteName in $Config.site) {
        if (@($Manager.Sites | Where-Object { $_.Name -eq $siteName }).Count -eq 0) {
            $problems += "there's no IIS site called `"$siteName`". Correct site= in $File, or run setup again and pick its sites: $RunCommand -Setup"
            continue
        }
        $siteBindings = @($bindings | Where-Object { $_.Site -eq $siteName })
        $central = @(Get-CentralBindings @($Manager.Sites | Where-Object { $_.Name -eq $siteName })[0])
        if ($siteBindings.Count -eq 0 -and $central.Count -gt 0) {
            $problems += "the HTTPS binding $($central -join ', ') of `"$siteName`" uses the Central Certificate Store, which certdeploy leaves alone. Take the site out of $File, or turn that store off for the binding in IIS Manager."
            continue
        }
        $usable = @($bindings | Where-Object { $_.Site -eq $siteName -and ($_.HostName -eq '' -or (Test-NameCovers $Certificate.Names $_.HostName)) })
        if ($usable.Count -eq 0) {
            $problem = "the site `"$siteName`" has no HTTPS binding for $($Certificate.Names -join ', ')."
            $elsewhere = @($bindings | Where-Object { $_.HostName -ne '' -and (Test-NameCovers $Certificate.Names $_.HostName) })
            if ($elsewhere.Count -gt 0) {
                $problems += "$problem Another site has it: $(Get-BindingList $elsewhere). If `"$siteName`" doesn't need this certificate, take it out of $File."
            } else {
                $problems += "$problem Add one in IIS Manager, or run setup again, which adds it: $RunCommand -Setup"
            }
            continue
        }

        $isUsed = $false
        $obstacle = ''
        foreach ($entry in $usable) {
            if ($entry.Change -or $entry.Thumbprint -eq $Certificate.Thumbprint) {
                $isUsed = $true
                continue
            }
            $owner = Get-BindingOwner $entry $otherConfigs
            if ($owner) {
                $obstacle = "the binding $($entry.Information) of `"$siteName`" uses the certificate of $owner, so this one isn't used there. Add an HTTPS binding for $($Certificate.Names[0]) in IIS Manager, with its host name."
                continue
            }
            # Without SNI, Windows keeps one certificate for an address and port, whatever the host name.
            $sharing = @()
            if (-not $entry.UsesSni -and $entry.Thumbprint) {
                $sharing = @($bindings | Where-Object {
                    -not $_.UsesSni -and $_.Endpoint -eq $entry.Endpoint -and $_.Information -ne $entry.Information -and
                    ($_.HostName -eq '' -or -not (Test-NameCovers $Certificate.Names $_.HostName))
                })
            }
            if ($sharing.Count -gt 0) {
                $obstacle = "the binding $($entry.Information) of `"$siteName`" shares its certificate with $(Get-BindingList $sharing), so certdeploy left it alone. In IIS Manager, tick `"Require Server Name Indication`" on both bindings."
                continue
            }
            $entry.Change = $true
            $isUsed = $true
        }
        if (-not $isUsed) {
            $problems += $obstacle
        }
    }

    return @{
        Changes = @($bindings | Where-Object { $_.Change })
        Using = @($bindings | Where-Object { $_.Thumbprint -eq $Certificate.Thumbprint })
        Problems = $problems
    }
}

# Puts a certificate on the bindings that should use it. When IIS refuses, it puts the previous ones back, and says so
# in Refusal. KeepNew is set when a binding may still need the new certificate.
function Set-BindingCertificates([string] $File, [hashtable] $Config, [hashtable] $Certificate) {
    $plan = Get-BindingPlan (Get-ServerManager) $File $Config $Certificate
    $result = @{ Changes = $plan.Changes; Using = $plan.Using; Problems = $plan.Problems; Refusal = ''; KeepNew = $false }
    if ($plan.Changes.Count -eq 0) {
        return $result
    }

    try {
        Confirm-PrivateKey $Certificate.Thumbprint
    } catch {
        $result.Refusal = "the new certificate's private key doesn't work on this server, so certdeploy left IIS as it is. Run certdeploy again. If it says this again, look for problems with the server's disk or its keys. Windows said: $(Get-Reason $_)"

        return $result
    }

    try {
        Set-NewCertificate $plan.Changes $Certificate.Thumbprint
        Confirm-BindingCertificates $plan.Changes $Certificate.Thumbprint
    } catch {
        $reason = Get-Reason $_
        $hadNone = @($plan.Changes | Where-Object { -not $_.Thumbprint }).Count -gt 0
        $result.KeepNew = $hadNone
        $result.Refusal = "IIS didn't take the new certificate, so its bindings are back on the previous one. Fix what IIS says, then run certdeploy again. IIS said: $reason"
        if ($hadNone) {
            $result.Refusal = "IIS didn't take the new certificate. Check the HTTPS bindings of $(Get-BindingList $plan.Changes) in IIS Manager, then run certdeploy again. IIS said: $reason"
        }
        try {
            Restore-BindingCertificates $plan.Changes
        } catch {
            $result.KeepNew = $true
            $result.Refusal = "IIS didn't take the new certificate, and certdeploy couldn't put the previous one back on every binding, so it kept both. Check the HTTPS bindings in IIS Manager. IIS said: $reason Then: $(Get-Reason $_)"
        }
    }

    return $result
}

# Windows keeps the certificate of an address and port, or of a host name and port, in an entry of its own, together with
# settings such as whether to ask visitors for a certificate. IIS changes a certificate by deleting the entry and adding
# another, without those settings. This changes only the certificate in it, in one step: when Windows refuses the new one,
# the entry keeps the one it had.
$WindowsEntryCode = @'
using System;
using System.ComponentModel;
using System.Net;
using System.Runtime.InteropServices;

public static class CertdeployWindowsEntry
{
    [StructLayout(LayoutKind.Sequential)]
    private struct Settings
    {
        public int HashLength;
        public IntPtr Hash;
        public Guid AppId;
        public IntPtr StoreName;
        public int CheckMode;
        public int RevocationFreshnessTime;
        public int RevocationRetrievalTimeout;
        public IntPtr ListIdentifier;
        public IntPtr ListStoreName;
        public int Flags;
    }

    [DllImport("httpapi.dll")]
    private static extern int HttpInitialize(int version, int flags, IntPtr reserved);

    [DllImport("httpapi.dll")]
    private static extern int HttpTerminate(int flags, IntPtr reserved);

    [DllImport("httpapi.dll")]
    private static extern int HttpQueryServiceConfiguration(IntPtr service, int kind, IntPtr query, int queryLength, IntPtr entry, int entryLength, out int neededLength, IntPtr overlapped);

    [DllImport("httpapi.dll")]
    private static extern int HttpUpdateServiceConfiguration(IntPtr service, int kind, IntPtr entry, int entryLength, IntPtr overlapped);

    // False when Windows has no such entry. The host name is empty for an entry of an address and port.
    public static bool SetCertificate(IPEndPoint endpoint, string hostName, byte[] hash, string storeName)
    {
        const int Configuration = 2, NotFound = 2, BufferTooSmall = 122, AddressLength = 128;
        bool hasName = !String.IsNullOrEmpty(hostName);
        int kind = hasName ? 5 : 1;
        int keyLength = hasName ? AddressLength + 8 : 8;
        int queryLength = 8 + keyLength + 8;
        IntPtr query = Marshal.AllocHGlobal(queryLength), address = Marshal.AllocHGlobal(AddressLength);
        IntPtr name = Marshal.StringToHGlobalUni(hostName), store = Marshal.StringToHGlobalUni(storeName);
        IntPtr newHash = Marshal.AllocHGlobal(hash.Length), entry = IntPtr.Zero;
        bool isInitialized = false;
        try
        {
            Check(HttpInitialize(1, Configuration, IntPtr.Zero));
            isInitialized = true;
            Marshal.Copy(new byte[queryLength], 0, query, queryLength);
            Marshal.Copy(new byte[AddressLength], 0, address, AddressLength);
            Marshal.Copy(hash, 0, newHash, hash.Length);
            SocketAddress bytes = new IPEndPoint(hasName ? IPAddress.Any : endpoint.Address, endpoint.Port).Serialize();
            for (int index = 0; index < bytes.Size; index++)
            {
                Marshal.WriteByte(hasName ? IntPtr.Add(query, 8) : address, index, bytes[index]);
            }
            Marshal.WriteIntPtr(query, hasName ? 8 + AddressLength : 8, hasName ? name : address);

            int length;
            int result = HttpQueryServiceConfiguration(IntPtr.Zero, kind, query, queryLength, IntPtr.Zero, 0, out length, IntPtr.Zero);
            if (result == NotFound)
            {
                return false;
            }
            if (result != BufferTooSmall)
            {
                Check(result);
            }
            entry = Marshal.AllocHGlobal(length);
            Check(HttpQueryServiceConfiguration(IntPtr.Zero, kind, query, queryLength, entry, length, out length, IntPtr.Zero));

            IntPtr place = IntPtr.Add(entry, keyLength);
            Settings settings = (Settings) Marshal.PtrToStructure(place, typeof(Settings));
            settings.HashLength = hash.Length;
            settings.Hash = newHash;
            settings.StoreName = store;
            Marshal.StructureToPtr(settings, place, false);
            Check(HttpUpdateServiceConfiguration(IntPtr.Zero, kind, entry, keyLength + Marshal.SizeOf(typeof(Settings)), IntPtr.Zero));

            return true;
        }
        finally
        {
            if (isInitialized)
            {
                HttpTerminate(Configuration, IntPtr.Zero);
            }
            foreach (IntPtr memory in new IntPtr[] { query, address, name, store, newHash, entry })
            {
                Marshal.FreeHGlobal(memory);
            }
        }
    }

    private static void Check(int result)
    {
        if (result != 0)
        {
            throw new Win32Exception(result);
        }
    }
}
'@

# Changes the certificate in Windows' entry for a binding, and nothing else. Returns false when that can't be done here,
# such as when a policy keeps PowerShell from compiling code: then IIS has to do it.
function Set-WindowsEntry($Entry, [string] $Thumbprint, [string] $Store) {
    if (-not ('CertdeployWindowsEntry' -as [type])) {
        try {
            Add-Type -TypeDefinition $WindowsEntryCode
        } catch {
            return $false
        }
    }
    $name = if ($Entry.UsesSni) { $Entry.HostName } else { '' }

    return [CertdeployWindowsEntry]::SetCertificate($Entry.Binding.EndPoint, $name, (ConvertFrom-Hex $Thumbprint), $Store)
}

# Gives bindings a new certificate. The ones IIS has to change do so in one go: a server can have hundreds of them, and
# reading IIS again for each takes minutes.
function Set-NewCertificate($Changes, [string] $Thumbprint) {
    $wanted = @{}
    foreach ($change in $Changes) {
        $wanted["$($change.Site)|$($change.Information)"] = $change
    }
    $manager = Get-ServerManager
    $hasChanged = $false
    foreach ($entry in @(Get-HttpsBindings $manager)) {
        if ($entry.Thumbprint -and $entry.Thumbprint -ne $Thumbprint -and $wanted.ContainsKey("$($entry.Site)|$($entry.Information)")) {
            if (Set-WindowsEntry $entry $Thumbprint 'My') {
                continue
            }
            $entry.Binding.CertificateHash = ConvertFrom-Hex $Thumbprint
            $entry.Binding.CertificateStoreName = 'My'
            $hasChanged = $true
        }
    }
    if ($hasChanged) {
        $manager.CommitChanges()
    }
    foreach ($change in @($Changes | Where-Object { -not $_.Thumbprint })) {
        Set-BindingCertificate $change.Site $change.Information $Thumbprint 'My'
    }
}

# Gives one binding a certificate, unless it has it already. The binding is read again first, as bindings that share an
# address and port share its certificate too.
function Set-BindingCertificate([string] $Site, [string] $Information, [string] $Thumbprint, [string] $Store) {
    $manager = Get-ServerManager
    foreach ($entry in @(Get-HttpsBindings $manager)) {
        if ($entry.Site -ne $Site -or $entry.Information -ne $Information -or $entry.Thumbprint -eq $Thumbprint) {
            continue
        }
        if ($entry.Thumbprint) {
            if (Set-WindowsEntry $entry $Thumbprint $Store) {
                continue
            }
            $entry.Binding.CertificateHash = ConvertFrom-Hex $Thumbprint
            $entry.Binding.CertificateStoreName = $Store
            $manager.CommitChanges()
            continue
        }
        # Once IIS has refused a certificate, the binding has none, and IIS ignores a new CertificateHash on it without
        # an error. This works, and on a binding that never had one too.
        $method = $entry.Binding.Methods['AddSslCertificate'].CreateInstance()
        $method.Input.SetAttributeValue('certificateHash', $Thumbprint)
        $method.Input.SetAttributeValue('certificateStoreName', $Store)
        $null = $method.Execute()
    }
}

# Reads the bindings again, as IIS has them now, and throws unless each one has the given certificate or, without one,
# the certificate it had before.
function Confirm-BindingCertificates($Changes, [string] $Thumbprint = '') {
    $bindings = @(Get-HttpsBindings (Get-ServerManager))
    foreach ($change in $Changes) {
        $expected = if ($Thumbprint) { $Thumbprint } else { $change.Thumbprint }
        $now = @($bindings | Where-Object { $_.Site -eq $change.Site -and $_.Information -eq $change.Information })
        if ($now.Count -eq 0 -or $now[0].Thumbprint -ne $expected) {
            throw "the binding $($change.Information) of $($change.Site) doesn't have the certificate it was given."
        }
    }
}

# Puts back the certificates bindings had before, and checks that they're there. One binding that fails doesn't stop the
# others. Ones that had none are left as they are.
function Restore-BindingCertificates($Changes) {
    $before = @($Changes | Where-Object { $_.Thumbprint })
    $failure = $null
    foreach ($change in $before) {
        try {
            Set-BindingCertificate $change.Site $change.Information $change.Thumbprint $change.Store
        } catch {
            $failure = $_
        }
    }
    if ($failure) {
        throw $failure
    }
    Confirm-BindingCertificates $before
}

function Get-BindingList($Bindings) {
    return (@($Bindings | ForEach-Object { '{0} {1}' -f $_.Site, $_.Information }) -join ', ')
}

# Removes certificates this config installed before, once they've expired and no binding uses them.
function Remove-ExpiredCertificates([string] $CertificateId, [string] $Current) {
    $bound = @(Get-HttpsBindings (Get-ServerManager) | ForEach-Object { $_.Thumbprint })
    foreach ($certificate in @(Get-OurCertificates $CertificateId)) {
        if ($certificate.Thumbprint -ne $Current -and $certificate.NotAfter -lt (Get-Date) -and $bound -notcontains $certificate.Thumbprint) {
            Remove-OurCertificate $certificate.Thumbprint
        }
    }
}

# Asks for the certificate, and compares it with the ones that are installed. Returns the installed one, and a state:
# "same" when there's nothing newer, "new", "waiting" when it isn't issued yet, "revoked", or "failed" with the problem.
function Get-LatestState([hashtable] $Config, [string] $File) {
    $ours = @(Get-OurCertificates $Config.certificate)
    $installed = if ($ours.Count -gt 0) { Get-CertificateInfo $ours[0] } else { $null }
    $etag = if ($installed) { '"{0}-fullchain.pem-pem"' -f $installed.Serial } else { '' }

    $answer = Invoke-CertificateApi $Config 'fullchain.pem' $etag ''
    $result = @{ State = 'failed'; Installed = $installed; Newest = $null; Message = '' }
    if ($answer.Status -eq 304) {
        $result.State = 'same'
    } elseif ($answer.Status -eq 200) {
        $latest = ConvertFrom-PemCertificate $answer.Body
        if ($null -eq $latest) {
            $result.Message = "$($Config.server) didn't send a certificate. Check server= in $File."
        } else {
            $serial = Get-SerialHex $latest
            $result.Newest = Get-CertificateInfo $latest
            $same = @($ours | Where-Object { (Get-SerialHex $_) -eq $serial })
            $result.State = 'new'
            if ($same.Count -gt 0) {
                $result.State = 'same'
                $result.Installed = Get-CertificateInfo $same[0]
            }
        }
    } else {
        $apiError = Get-ApiError $answer
        switch ($apiError.Code) {
            'not_issued' { $result.State = 'waiting' }
            'revoked' {
                $result.State = 'revoked'
                $result.Message = $apiError.Message
            }
            default { $result.Message = Get-ApiProblem $answer $Config.server $File $Config.certificate }
        }
    }

    return $result
}

# When there's nothing newer to install: what's wrong with the installed certificate, if anything.
function Get-InstalledProblem([hashtable] $Config, [string] $File, [hashtable] $Latest) {
    $installed = $Latest.Installed
    if ($null -eq $installed) {
        return ''
    }
    $page = "$($Config.server)/certificates/$($Config.certificate)"
    if ($Latest.State -eq 'revoked') {
        return "$($Latest.Message) Browsers may refuse the one that's installed. Its page: $page If this server doesn't use it any more, delete $File."
    }
    if (Test-Expired $installed) {
        return "the certificate expired on $(Format-Date $installed.NotAfter), and there's no newer one yet. Its page says why: $page"
    }
    if (Test-EndsSoon $installed) {
        return "the certificate expires on $(Format-Date $installed.NotAfter), and there's no newer one yet. Its page says why: $page"
    }

    return ''
}

# After a problem: how long the certificate that's installed has left.
function Get-InstalledNote($Installed) {
    if ($null -eq $Installed) {
        return ''
    }
    if (Test-Expired $Installed) {
        return " The certificate that's installed expired on $(Format-Date $Installed.NotAfter)."
    }

    return " The certificate that's installed expires on $(Format-Date $Installed.NotAfter)."
}

# One certdeploy at a time per config. The lock is an open file next to the config, where only administrators can get at
# it. Windows closes it when certdeploy stops, however it stops.
function Enter-ConfigLock([string] $File) {
    $deadline = (Get-Date).AddSeconds($LockSeconds)
    while ($true) {
        try {
            return (New-Object IO.FileStream("$File.lock", [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None, 1, [IO.FileOptions]::DeleteOnClose))
        } catch {
            if ((Get-Date) -ge $deadline) {
                throw "another certdeploy is installing it, and wasn't done after $LockSeconds seconds, so this one skipped it. If that one is stuck, such as in a PowerShell window, close it. Windows said: $(Get-Reason $_)"
            }
        }
        Start-Sleep -Seconds 1
    }
}

# Installs one config's certificate if it changed. Returns $true when nothing is wrong.
function Install-Certificate([string] $File) {
    $name = [IO.Path]::GetFileNameWithoutExtension($File)
    $config = Read-Config $File

    $lock = Enter-ConfigLock $File
    try {
        $latest = Get-LatestState $config $File
        if ($latest.State -eq 'failed') {
            Write-Problem "${name}: $($latest.Message)$(Get-InstalledNote $latest.Installed)"
            return $false
        }
        if ($latest.State -ne 'new') {
            return (Update-InstalledCertificate $name $config $File $latest)
        }

        $password = New-PfxPassword
        $answer = Invoke-CertificateApi $config 'certificate.pfx' '' $password
        if ($answer.Status -ne 200) {
            Write-Problem "${name}: $(Get-ApiProblem $answer $config.server $File $config.certificate)$(Get-InstalledNote $latest.Installed)"
            return $false
        }
        try {
            $pfx = Read-Pfx $answer.Body $password
        } catch {
            Write-Problem "${name}: $(Get-Reason $_)"
            return $false
        }
        if (Test-Expired $pfx) {
            Write-Problem "${name}: the certificate we got has expired. Nothing was changed. Its page says why: $($config.server)/certificates/$($config.certificate)"
            return $false
        }

        # When IIS can't be read, this stops here, before the new certificate is stored.
        $null = Get-ServerManager
        $wasInStore = Test-InStore $pfx.Thumbprint
        Install-Pfx $answer.Body $password (Get-FriendlyName $pfx.Name $config.certificate $pfx.NotAfter)
        Grant-KeyToAdministrators $pfx.Thumbprint

        $result = Set-BindingCertificates $File $config $pfx
        if ($result.Refusal) {
            if (-not $wasInStore -and -not $result.KeepNew -and $result.Using.Count -eq 0) {
                Remove-OurCertificate $pfx.Thumbprint
            }
            Write-Problem "${name}: $($result.Refusal)"
            return $false
        }

        $message = "${name}: installed the new certificate, valid until $(Format-Date $pfx.NotAfter)"
        if ($result.Changes.Count -gt 0) {
            $message += ", on $(Get-BindingList $result.Changes)"
        } elseif ($result.Using.Count -eq 0 -and $result.Problems.Count -eq 0) {
            $message += '. No site uses it yet: run setup again and pick its sites, or pick it in IIS Manager'
        }
        Write-Installed "$message. Its serial number: $($pfx.Serial)"
        foreach ($problem in $result.Problems) {
            Write-Problem "${name}: $problem"
        }

        try {
            Remove-ExpiredCertificates $config.certificate $pfx.Thumbprint
        } catch {
            Write-Message "${name}: couldn't remove an expired certificate from the store, so it's still there: $(Get-Reason $_)"
        }

        return $result.Problems.Count -eq 0
    } finally {
        $lock.Dispose()
    }
}

# With nothing newer to install: checks the installed certificate, and puts it on bindings that should use it, such as
# one that was added since, or one a run that was cut short didn't get to.
function Update-InstalledCertificate([string] $Name, [hashtable] $Config, [string] $File, [hashtable] $Latest) {
    $isFine = $true
    $problem = Get-InstalledProblem $Config $File $Latest
    if ($problem) {
        Write-Problem "${Name}: $problem"
        $isFine = $false
    } elseif ($Interactive) {
        switch ($Latest.State) {
            'same' { Write-Message "${Name}: up to date, valid until $(Format-Date $Latest.Installed.NotAfter)." }
            'waiting' { Write-Message "${Name}: certificate $($Config.certificate) hasn't been issued yet. certdeploy installs it once it is." }
            'revoked' { Write-Message "${Name}: $($Latest.Message) Nothing to install." }
        }
    }
    if ($Latest.State -ne 'same' -or (Test-Expired $Latest.Installed)) {
        return $isFine
    }

    Grant-KeyToAdministrators $Latest.Installed.Thumbprint
    $result = Set-BindingCertificates $File $Config $Latest.Installed
    if ($result.Refusal) {
        Write-Problem "${Name}: $($result.Refusal)"
        return $false
    }
    if ($result.Changes.Count -gt 0) {
        Write-Installed "${Name}: the certificate is now on $(Get-BindingList $result.Changes)."
    }
    foreach ($problem in $result.Problems) {
        Write-Problem "${Name}: $problem"
        $isFine = $false
    }

    return $isFine
}

# Says how one config's certificate is doing, without changing anything. Returns $true when nothing is wrong.
function Show-CertificateStatus([string] $File) {
    $name = [IO.Path]::GetFileNameWithoutExtension($File)
    $config = Read-Config $File
    if (-not (Show-InstalledStatus $name $config $File)) {
        return $false
    }
    $problem = Get-TokenProblem $config $File
    if ($problem) {
        Write-Problem "${name}: but $problem"
        return $false
    }

    return $true
}

# What stops a token from installing a certificate's next version, if anything.
function Get-TokenProblem([hashtable] $Config, [string] $File) {
    $key = "$($Config.server) $($Config.token)"
    if (-not $TokenLists.ContainsKey($key)) {
        $answer = Invoke-Api "$($Config.server)/api/v1/certificates" $Config.token 'text/plain' @{} $Config.proxy
        $TokenLists[$key] = if ($answer.Status -eq 200) { ConvertFrom-CertificateList ([Text.Encoding]::UTF8.GetString($answer.Body)) } else { $null }
    }
    $list = $TokenLists[$key]
    if ($null -eq $list) {
        return ''
    }
    if (@($list.Certificates | Where-Object { $_.Id -eq $Config.certificate -and $_.HasOwnKey }).Count -gt 0) {
        return "we don't have its private key: you made it yourself, and gave us a CSR. So certdeploy can't install the next one in IIS. See $Guide#own-key"
    }
    if ($list.PrivateKeys -in 'sealed', 'none') {
        return "your deploy token can't open private keys, so certdeploy can't install the next one. $(Get-NewTokenAdvice $Config.server $File) Leave `"Let it open private keys on our side`" ticked."
    }

    return ''
}

function Show-InstalledStatus([string] $Name, [hashtable] $Config, [string] $File) {
    $latest = Get-LatestState $Config $File
    if ($latest.State -eq 'failed') {
        Write-Problem "${Name}: $($latest.Message)$(Get-InstalledNote $latest.Installed)"
        return $false
    }
    if ($latest.State -eq 'new') {
        if ($null -eq $latest.Installed) {
            [Console]::Out.WriteLine("${Name}: not installed here yet. To install it, run: $RunCommand")
            return $false
        }
        if (Test-Expired $latest.Installed) {
            [Console]::Out.WriteLine("${Name}: expired on $(Format-Date $latest.Installed.NotAfter). There's a new one. To install it, run: $RunCommand")
            return $false
        }
        # certdeploy runs twice a day, so one that has been there for longer didn't install.
        if ($latest.Newest.NotBefore -lt (Get-Date).AddDays(-1) -or (Test-EndsSoon $latest.Installed)) {
            Write-Problem "${Name}: valid until $(Format-Date $latest.Installed.NotAfter). There's a new one from $(Format-Date $latest.Newest.NotBefore), and certdeploy hasn't installed it. To see why, run: $RunCommand"
            return $false
        }
        [Console]::Out.WriteLine("${Name}: valid until $(Format-Date $latest.Installed.NotAfter). There's a new one, which certdeploy installs on its next run.")
        return $true
    }
    $problem = Get-InstalledProblem $Config $File $latest
    if ($problem) {
        Write-Problem "${Name}: $problem"
        return $false
    }
    if ($latest.State -eq 'waiting') {
        [Console]::Out.WriteLine("${Name}: not issued yet. certdeploy installs it once it is.")
        return $true
    }
    if ($latest.State -eq 'revoked') {
        [Console]::Out.WriteLine("${Name}: $($latest.Message) Nothing to install.")
        return $true
    }

    $plan = Get-BindingPlan (Get-ServerManager) $File $Config $latest.Installed
    $line = "${Name}: up to date, valid until $(Format-Date $latest.Installed.NotAfter)"
    if ($plan.Using.Count -gt 0) {
        $line += ", on $(Get-BindingList $plan.Using)"
    } elseif ($plan.Changes.Count -eq 0 -and $plan.Problems.Count -eq 0) {
        $line += ". No site uses it. Pick it in IIS Manager, or run setup again and pick its sites: $RunCommand -Setup"
    }
    [Console]::Out.WriteLine("$line.")
    if ($plan.Changes.Count -gt 0) {
        [Console]::Out.WriteLine("${Name}: on its next run, certdeploy puts it on $(Get-BindingList $plan.Changes).")
    }
    foreach ($problem in $plan.Problems) {
        Write-Problem "${Name}: $problem"
    }

    return $plan.Problems.Count -eq 0
}

# Says whether Task Scheduler runs certdeploy. Returns $false when it doesn't. $IsFine is whether the certificates are.
function Show-TaskStatus([bool] $IsFine) {
    try {
        $task = Get-ScheduledTask -TaskName 'certdeploy' -ErrorAction Stop
        $info = Get-ScheduledTaskInfo -TaskName 'certdeploy' -ErrorAction Stop
    } catch {
        Write-Problem "Task Scheduler doesn't run certdeploy here, so renewals won't install themselves. Run setup again: $RunCommand -Setup"
        return $false
    }
    if ([string] $task.State -eq 'Disabled') {
        Write-Problem "certdeploy is disabled in Task Scheduler, so renewals won't install themselves. Enable it there."
        return $false
    }
    # 0 is a run where nothing was wrong, and 1 one that found a problem, which the lines above name if it's still there.
    # The others mean that it's running, hasn't run yet, or is about to.
    if ($info.LastTaskResult -notin 0, 1, 267009, 267011, 267045) {
        Write-Problem "Task Scheduler couldn't run certdeploy the last time (result $($info.LastTaskResult)). Run setup again: $RunCommand -Setup"
        return $false
    }
    $next = if ($info.NextRunTime) { " Its next run is at $($info.NextRunTime.ToString('yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture))." } else { '' }
    [Console]::Out.WriteLine("Task Scheduler runs certdeploy by itself.$next")
    if ($IsFine -and $info.LastTaskResult -eq 1) {
        [Console]::Out.WriteLine('Its last run found a problem that may be gone now. To see it, open Event Viewer, and look under Windows Logs, Application, for certdeploy.')
    }

    return $true
}

# Whether certdeploy can run here: as an administrator, on Windows Server 2019 or newer. It also turns on TLS 1.2,
# which Windows PowerShell 5.1 may leave off.
function Test-CanRun {
    if ($PSVersionTable.PSEdition -eq 'Desktop') {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    }
    if (-not $OnWindows) {
        return $true
    }
    $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        Write-Problem 'run it as an administrator: open PowerShell with "Run as administrator".'
        return $false
    }
    # In the 32-bit one, Program Files is another folder.
    if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) {
        Write-Problem 'this is the 32-bit PowerShell. Run it in the one called "Windows PowerShell", without "(x86)".'
        return $false
    }
    # Windows Server 2019 is build 17763. Older Windows can't open AES-256 PFX files.
    if ([Environment]::OSVersion.Version.Build -lt 17763) {
        Write-Problem "it needs Windows Server 2019 or newer: older Windows can't open the PFX files we send."
        return $false
    }

    return $true
}

# Runs Install-Certificate or Show-CertificateStatus on each config, and returns the exit code.
function Invoke-ForConfigs([string[]] $Paths, [string] $Action) {
    $result = 0
    foreach ($item in $Paths) {
        if ($item -eq $DefaultConfigDirectory -and @(Get-ConfigSummaries $item).Count -eq 0) {
            Write-Problem "nothing is set up here yet. Run: $RunCommand -Setup"
            $result = 1
            continue
        }
        if (Test-Path -LiteralPath $item -PathType Container) {
            $files = @(Get-ChildItem -LiteralPath $item -Filter '*.conf' -File | Sort-Object Name)
            if ($files.Count -eq 0) {
                Write-Problem "$item has no .conf files."
                $result = 1
                continue
            }
        } elseif (Test-Path -LiteralPath $item -PathType Leaf) {
            $files = @(Get-Item -LiteralPath $item)
        } else {
            Write-Problem "${item}: there's no such file or folder."
            $result = 1
            continue
        }

        foreach ($file in $files) {
            try {
                if (-not (& $Action $file.FullName)) {
                    $result = 1
                }
            } catch [CertdeployConfigError] {
                Write-Problem $_.Exception.Message
                $result = 1
            } catch {
                Write-Problem "$($file.BaseName): $(Get-Reason $_)"
                $result = 1
            }
        }
    }

    return $result
}

function Invoke-Certdeploy([string[]] $Paths) {
    if (-not (Test-CanRun)) {
        return 1
    }
    if (-not $Paths) {
        $Paths = @($DefaultConfigDirectory)
    }

    return Invoke-ForConfigs $Paths 'Install-Certificate'
}

function Invoke-Status([string[]] $Paths) {
    # The functions this calls see this one, and leave the event log alone.
    $ConsoleOnly = $true
    if (-not (Test-CanRun)) {
        return 1
    }
    $isDefault = -not $Paths
    if ($isDefault) {
        $Paths = @($DefaultConfigDirectory)
    }
    $result = Invoke-ForConfigs $Paths 'Show-CertificateStatus'
    if ($isDefault -and @(Get-ConfigSummaries $DefaultConfigDirectory).Count -gt 0 -and -not (Show-TaskStatus ($result -eq 0))) {
        $result = 1
    }

    return $result
}

# Asks a question, and returns the answer, or the default for an empty one. It reads standard input when that isn't
# a console, so setup can be scripted. With nothing left to read there, it returns $null.
function Read-Answer([string] $Prompt, [string] $Default = '', [switch] $Secret) {
    if ([Console]::IsInputRedirected) {
        [Console]::Out.Write("${Prompt}: ")
        $answer = [Console]::In.ReadLine()
        [Console]::Out.WriteLine($(if ($Secret) { '' } else { $answer }))
        if ($null -eq $answer) {
            return $null
        }
    } elseif ($Secret) {
        $secure = Read-Host -Prompt $Prompt -AsSecureString
        $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
        try {
            $answer = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer)
        } finally {
            [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer)
        }
    } else {
        $answer = Read-Host -Prompt $Prompt
    }
    $answer = ([string] $answer).Trim()
    if ($answer -eq '') {
        return $Default
    }

    return $answer
}

# Asks a yes or no question, with what Enter means. No answer at all is a no: nobody agreed.
function Read-Agreement([string] $Prompt, [string] $Default) {
    return (Read-Answer $Prompt $Default) -match '^(y|yes)$'
}

# The API's plain-text list of a token's certificates: what it can do with private keys, each certificate, and which
# ones you made the key for yourself.
function ConvertFrom-CertificateList([string] $Text) {
    $list = @{ PrivateKeys = ''; Certificates = @() }
    $ownKeys = @()
    foreach ($line in ($Text -split "`n")) {
        $words = @($line.Trim() -split ' ' | Where-Object { $_ })
        if ($words.Count -eq 2 -and $words[0] -eq 'private-keys') {
            $list.PrivateKeys = $words[1]
        } elseif ($words.Count -eq 2 -and $words[0] -eq 'own-key') {
            $ownKeys += $words[1]
        } elseif ($words.Count -ge 4 -and $words[0] -eq 'certificate') {
            $list.Certificates += [pscustomobject] @{ Id = $words[1]; Status = $words[2]; Names = @($words[3..($words.Count - 1)]); HasOwnKey = $false; File = ''; Configs = @(); Sites = @() }
        }
    }
    foreach ($certificate in $list.Certificates) {
        $certificate.HasOwnKey = $ownKeys -contains $certificate.Id
    }

    return $list
}

# Asks for a deploy token until one works, three times at most. Returns it with its list of certificates, or $null.
function Read-DeployToken([string] $Server, [string] $Proxy) {
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        $token = (Read-Answer "Paste your deploy token (right-click pastes it, and you'll see only stars), then press Enter" -Secret) -replace '\s', ''
        $problem = ''
        if ($token -eq '') {
            $problem = "you didn't paste a token."
        } elseif ($token -notmatch '^ck_') {
            $problem = "that isn't a token: tokens start with ck_."
        } elseif ($token -notmatch '^ck_[A-Za-z0-9_-]+$') {
            $problem = "that isn't a whole token. Copy it again."
        } else {
            $answer = Invoke-Api "$Server/api/v1/certificates" $token 'text/plain' @{} $Proxy
            if ($answer.Status -eq 200) {
                return @{ Token = $token; List = ConvertFrom-CertificateList ([Text.Encoding]::UTF8.GetString($answer.Body)) }
            }
            if ($answer.Status -eq 0) {
                Write-SetupProblem "couldn't reach ${Server}: $(([string] $answer.Reason).TrimEnd('.')). Check this server's internet connection, and that its firewall allows HTTPS."
                return $null
            }
            $apiError = Get-ApiError $answer
            $address = if ($apiError.Address) { ", $($apiError.Address)" } else { '' }
            if ($apiError.Code -eq 'unauthenticated') {
                $problem = "that token doesn't work: it was revoked, has expired, or wasn't copied whole."
            } elseif ($apiError.Code -eq 'address_not_allowed') {
                $problem = "that token doesn't allow this server's address$address. Make one that does."
            } elseif ($apiError.Code) {
                $problem = "$($apiError.Message) ($($apiError.Code), HTTP $($answer.Status))"
            } elseif ($answer.Status -eq 407) {
                Write-SetupProblem 'your proxy refused this account (HTTP 407). Let this server through it without signing in, then run setup again.'
                return $null
            } elseif ($answer.Status -ge 500) {
                $problem = "$Server has a problem right now (HTTP $($answer.Status)). Try again later."
            } else {
                $problem = "$Server answered HTTP $($answer.Status). Is it the right address?"
            }
        }
        Write-SetupProblem $problem
    }
    Write-SetupProblem 'nothing was changed. Run setup again when you have the token.'

    return $null
}

# IIS's sites, with the HTTPS bindings certdeploy can use, the ones on the Central Certificate Store, and the host
# names of all their bindings.
function Get-SiteList($Manager) {
    $https = @(Get-HttpsBindings $Manager)
    foreach ($site in $Manager.Sites) {
        $hostNames = @()
        $webBindings = @($site.Bindings | Where-Object { $_.Protocol -in 'http', 'https' })
        # IIS lists FTP sites too, and an HTTPS binding would put their files on the web.
        if ($webBindings.Count -eq 0 -and @($site.Bindings).Count -gt 0) {
            continue
        }
        foreach ($binding in $webBindings) {
            if ([string] $binding.BindingInformation -match '^.*:\d+:(.+)$') {
                $hostNames += $Matches[1]
            }
        }
        [pscustomobject] @{
            Name = [string] $site.Name
            Https = @($https | Where-Object { $_.Site -eq $site.Name })
            Central = @(Get-CentralBindings $site)
            Hosts = @($hostNames | Select-Object -Unique)
        }
    }
}

# The numbers of the sites that probably use a certificate: the ones in its config, and the ones that use it now. Or the
# ones with a binding for one of its names. Or the only site there is, unless it has a certificate for something else.
function Get-SiteSuggestion($Sites, $Certificate) {
    $numbers = @(1..$Sites.Count)
    if ($Certificate.Configs.Count -gt 0) {
        $config = $Certificate.Configs[0]
        $thumbprints = @(Get-OurCertificates $config.Id | ForEach-Object { $_.Thumbprint })

        return @($numbers | Where-Object {
            $site = $Sites[$_ - 1]
            $config.Sites -contains $site.Name -or @($site.Https | Where-Object { $thumbprints -contains $_.Thumbprint }).Count -gt 0
        })
    }
    $matching = @($numbers | Where-Object { @($Sites[$_ - 1].Hosts | Where-Object { Test-NameCovers $Certificate.Names $_ }).Count -gt 0 })
    if ($matching.Count -eq 0 -and $Sites.Count -eq 1) {
        foreach ($binding in $Sites[0].Https) {
            $other = Get-StoredCertificate $binding.Thumbprint $binding.Store
            if ($null -ne $other -and -not (Test-Expired $other) -and -not $other.IsSelfSigned -and
                @($Certificate.Names | Where-Object { Test-NameCovers $other.Names $_ }).Count -eq 0) {
                return
            }
        }

        return @(1)
    }

    return $matching
}

# A certificate that a binding uses now, whoever put it there, or $null.
function Get-StoredCertificate([string] $Thumbprint, [string] $StoreName) {
    if (-not $Thumbprint) {
        return $null
    }
    $store = New-Object Security.Cryptography.X509Certificates.X509Store($(if ($StoreName) { $StoreName } else { 'My' }), 'LocalMachine')
    $store.Open('ReadOnly')
    try {
        $found = @($store.Certificates | Where-Object { $_.Thumbprint -eq $Thumbprint })
        if ($found.Count -eq 0) {
            return $null
        }
        $info = Get-CertificateInfo $found[0]
        $info.IsSelfSigned = $found[0].Subject -eq $found[0].Issuer
        if ($info.Names.Count -eq 0) {
            $info.Names = @($found[0].GetNameInfo([Security.Cryptography.X509Certificates.X509NameType]::SimpleName, $false))
        }

        return $info
    } finally {
        $store.Close()
    }
}

# The bindings where a certificate goes in place of one that certdeploy didn't install, with what that one is for.
function Get-ReplacedList($Manager, $Certificate) {
    $config = @{ certificate = $Certificate.Id; site = $Certificate.Sites }
    $plan = Get-BindingPlan $Manager $Certificate.File $config @{ Thumbprint = 'new'; Names = $Certificate.Names }
    $ours = @(Get-OurCertificates $Certificate.Id | ForEach-Object { $_.Thumbprint })
    foreach ($entry in $plan.Changes) {
        if (-not $entry.Thumbprint -or $ours -contains $entry.Thumbprint) {
            continue
        }
        $other = Get-StoredCertificate $entry.Thumbprint $entry.Store
        $what = if ($null -eq $other) { 'another certificate' } else { "the certificate for $(@($other.Names | Select-Object -First 3) -join ', '), valid until $(Format-Date $other.NotAfter)" }
        "in place of ${what}: $(Get-BindingList @($entry))"
    }
}

# Asks which sites use a certificate, by number or by name.
function Read-SiteChoice($Sites, $Certificate) {
    $suggested = @(Get-SiteSuggestion $Sites $Certificate)
    $default = if ($suggested.Count -gt 0) { $suggested -join ', ' } else { '0' }
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        $choice = if ($suggested.Count -gt 0) { "Press Enter to pick $default, or type other numbers, or 0 for none" } else { 'Type their numbers, or press Enter for none' }
        $answer = Read-Answer "Which sites use $($Certificate.Names -join ', ')? $choice" $default
        if ($null -eq $answer) {
            break
        }
        # Names can have spaces in them, and numbers can be apart by just a space.
        $words = @($answer -split $(if ($answer -match '^[\d\s,]+$') { '[,\s]+' } else { '\s*,\s*' }) | Where-Object { $_ })
        $picked = @()
        $wrong = @()
        foreach ($word in $words) {
            $named = @($Sites | Where-Object { $_.Name -eq $word })
            if ($named.Count -gt 0) {
                $picked += $named[0].Name
            } elseif ($word -match '^\d{1,6}$' -and [int] $word -le $Sites.Count) {
                if ([int] $word -gt 0) {
                    $picked += $Sites[[int] $word - 1].Name
                }
            } else {
                $wrong += $word
            }
        }
        if ($words.Count -gt 0 -and $wrong.Count -eq 0) {
            return @($picked | Select-Object -Unique)
        }
        Write-SetupProblem "there's no site $($wrong -join ', '). Type numbers from the list, like 1 or 1, 3, or 0 for none."
    }

    throw 'no sites were picked, so nothing was changed.'
}

# The HTTPS bindings a site needs before it can use a certificate: one for each of the site's host names that the
# certificate covers. A site without any gets one for each of the certificate's names. A binding for any name is enough,
# unless the site has another certificate too. So is one on another port: something else may have port 443.
function Get-MissingBindings($Site, $Certificate, [string[]] $Taken, [bool] $HasOther) {
    if (-not $HasOther -and @($Site.Https | Where-Object { $_.HostName -eq '' }).Count -gt 0) {
        return
    }
    $usable = @($Site.Https | Where-Object { $_.HostName -ne '' -and (Test-NameCovers $Certificate.Names $_.HostName) })
    if ($usable.Count -gt 0 -and @($usable | Where-Object { $_.Endpoint.EndsWith(':443') }).Count -eq 0) {
        return
    }
    $hostNames = @($Site.Hosts | Where-Object { Test-NameCovers $Certificate.Names $_ })
    if ($hostNames.Count -eq 0) {
        $hostNames = @($Certificate.Names | Where-Object { -not $_.StartsWith('*') })
    }
    if ($hostNames.Count -eq 0) {
        # Only a wildcard, and no host name to use it for: a binding for any name, if there's none on this server.
        $hostNames = @('')
    }
    foreach ($hostName in $hostNames) {
        if (@($Taken | Where-Object { $_.EndsWith(":443:$hostName", [StringComparison]::OrdinalIgnoreCase) }).Count -eq 0) {
            [pscustomobject] @{ Site = $Site.Name; Information = "*:443:$hostName"; HostName = $hostName }
        }
    }
}

# The program that has port 443 on every address, when it isn't Windows, which has it for IIS. Or nothing.
function Get-PortOwner {
    try {
        foreach ($listener in @(Get-NetTCPConnection -State Listen -LocalPort 443 -ErrorAction Stop)) {
            # Windows itself is process 4.
            if ($listener.OwningProcess -ne 4 -and $listener.LocalAddress -in '0.0.0.0', '::') {
                return [string] (Get-Process -Id $listener.OwningProcess -ErrorAction Stop).Name
            }
        }
    } catch {
        # Nothing listens on it, or Windows doesn't say what does.
    }

    return ''
}

# Adds an HTTPS binding on port 443. With a host name, it uses SNI. certdeploy puts the certificate on it.
function Add-HttpsBinding($Manager, [string] $SiteName, [string] $HostName) {
    $site = @($Manager.Sites | Where-Object { $_.Name -eq $SiteName })[0]
    $binding = $site.Bindings.Add("*:443:$HostName", 'https')
    if ($HostName) {
        $binding.SetAttributeValue('sslFlags', 1)
    }
}

# Any user can make folders in C:\ProgramData, and the owner of one can always get at what's in it. So setup doesn't put
# a token in a folder or a config that someone else made.
function Assert-TrustedOwner([string] $Item) {
    if (-not $OnWindows -or -not (Test-Path -LiteralPath $Item)) {
        return
    }
    $owner = (Get-Acl -LiteralPath $Item).GetOwner([Security.Principal.SecurityIdentifier]).Value
    if (-not (Test-TrustedOwner $owner)) {
        throw "$Item belongs to $(Get-AccountName $owner), who isn't an administrator here, so they can read or change it. Look at what's in it, delete it, then run setup again."
    }
}

# Makes the config folder, where only SYSTEM and Administrators can read or change what's in it.
function New-ConfigDirectory([string] $Directory) {
    $null = New-Item -ItemType Directory -Force -Path $Directory
    if (-not $OnWindows) {
        return
    }
    Assert-TrustedOwner $Directory
    Invoke-Icacls $Directory '/setowner', "*$AdministratorsSid"
    Invoke-Icacls $Directory '/inheritance:r', '/grant:r', "*${SystemSid}:(OI)(CI)F", "*${AdministratorsSid}:(OI)(CI)F"
    foreach ($rule in (Get-Acl -LiteralPath $Directory).Access) {
        $sid = $rule.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value
        if ($sid -ne $SystemSid -and $sid -ne $AdministratorsSid) {
            Invoke-Icacls $Directory '/remove', "*$sid"
        }
    }
    Assert-PrivateConfig $Directory
}

function Invoke-Icacls([string] $Item, [string[]] $Options) {
    $output = & icacls.exe $Item @Options 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "couldn't limit who can read ${Item}: $output"
    }
}

# The proxy this session reaches the server through, or nothing. Task Scheduler runs certdeploy as SYSTEM, which doesn't
# have your proxy settings, so setup puts it in the configs.
function Get-SessionProxy([string] $Server) {
    try {
        $address = [Uri] $Server
        $proxy = [Net.WebRequest]::DefaultWebProxy
        if ($null -eq $proxy -or $proxy.IsBypassed($address)) {
            return ''
        }
        $proxyAddress = $proxy.GetProxy($address)
        if ($null -eq $proxyAddress -or $proxyAddress -eq $address) {
            return ''
        }

        return 'http://' + $proxyAddress.Authority
    } catch {
        return ''
    }
}

# Saves a config. One that's here already keeps its other lines.
function Write-Config([string] $File, [string] $Server, [string] $Token, [string] $CertificateId, [string[]] $Sites, [string] $Proxy, $Existing) {
    $kept = @()
    if ($Existing) {
        $kept = @($Existing.Lines | Where-Object { $_.Trim() -ne '' -and $_ -notmatch '^\s*(server|token|certificate|site)\s*=' })
    }
    if ($Proxy -and @($kept | Where-Object { $_ -match '^\s*proxy\s*=' }).Count -eq 0) {
        $kept += "proxy=$Proxy"
    }
    $lines = @("server=$Server", "token=$Token", "certificate=$CertificateId") + $kept + @($Sites | Where-Object { $_ } | ForEach-Object { "site=$_" })
    [IO.File]::WriteAllText($File, (($lines -join "`r`n") + "`r`n"))
}

# Whether a config's token still gets its certificate.
function Test-ConfigWorks($Existing) {
    if (-not (Test-ServerAddress $Existing.Server) -or $Existing.Token -notmatch '^ck_[A-Za-z0-9_-]+$' -or $Existing.Id -notmatch '^\d+$') {
        return $false
    }
    $answer = Invoke-CertificateApi @{ server = $Existing.Server.TrimEnd('/'); token = $Existing.Token; certificate = $Existing.Id; proxy = $Existing.Proxy } 'fullchain.pem' '' ''

    return (Get-ApiError $answer).Code -notin 'not_found', 'unauthenticated'
}

# Finds the configs that are here for each certificate, or picks a name for a new one.
function Set-ConfigFiles($Certificates, $Existing) {
    $ids = @($Certificates | ForEach-Object { $_.Id })
    $usedFiles = @($Existing | ForEach-Object { $_.File })
    foreach ($certificate in $Certificates) {
        $certificate.Configs = @($Existing | Where-Object { $_.Id -eq $certificate.Id })
        if ($certificate.Configs.Count -gt 0) {
            $certificate.File = $certificate.Configs[0].File
            continue
        }
        $folder = $certificate.Names[0] -replace '^\*', 'wildcard'
        # Windows keeps these names for devices, whatever comes after the dot.
        if ($folder -match '^(con|prn|aux|nul|com\d|lpt\d)(\.|$)') {
            $folder = "_$folder"
        }
        $file = Join-Path $DefaultConfigDirectory "$folder.conf"
        # The same name with another ID: often a certificate that was deleted and made again.
        $sameName = @($Existing | Where-Object { $_.File -eq $file -and $_.Id -notin $ids })
        if ($sameName.Count -gt 0 -and -not (Test-ConfigWorks $sameName[0]) -and
            (Read-Agreement "$file is for certificate $($sameName[0].Id), which its token can't get any more. Is certificate $($certificate.Id) the new one for it? [Y/n]" 'y')) {
            $certificate.Configs = $sameName
            $certificate.File = $file
            $ids += $sameName[0].Id
            continue
        }
        if ($usedFiles -contains $file) {
            $file = Join-Path $DefaultConfigDirectory "$folder-$($certificate.Id).conf"
        }
        $certificate.File = $file
        $usedFiles += $file
    }
}

# Puts this script where only administrators can change it, since Task Scheduler runs it as SYSTEM.
function Install-Script {
    if ($PSCommandPath -ne $WindowsInstallPath) {
        $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $WindowsInstallPath)
        Copy-Item -LiteralPath $PSCommandPath -Destination $WindowsInstallPath -Force
        Write-Message "copied itself to $WindowsInstallPath, which is the one Task Scheduler runs."
    }
}

# Runs certdeploy twice a day as SYSTEM, at a time picked from the token so servers don't all call at once. A run that
# was missed, because the server was off, starts once it's on again.
function Register-CertdeployTask([string] $Script, [int] $Hour, [int] $Minute) {
    $arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}"' -f $Script
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arguments -ErrorAction Stop
    $triggers = @(
        (New-ScheduledTaskTrigger -Daily -At ('{0:D2}:{1:D2}' -f $Hour, $Minute) -ErrorAction Stop),
        (New-ScheduledTaskTrigger -Daily -At ('{0:D2}:{1:D2}' -f ($Hour + 12), $Minute) -ErrorAction Stop)
    )
    $principal = New-ScheduledTaskPrincipal -UserId $SystemSid -LogonType ServiceAccount -RunLevel Highest -ErrorAction Stop
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Hours 1) -ErrorAction Stop
    $null = Register-ScheduledTask -TaskName 'certdeploy' -Action $action -Trigger $triggers -Principal $principal -Settings $settings -Force -ErrorAction Stop
}

# Runs the task once, and returns its result: SYSTEM may not reach what an administrator can.
function Test-CertdeployTask {
    Start-ScheduledTask -TaskName 'certdeploy' -ErrorAction Stop
    $deadline = (Get-Date).AddSeconds(90)
    do {
        Start-Sleep -Seconds 2
        $state = [string] (Get-ScheduledTask -TaskName 'certdeploy' -ErrorAction Stop).State
    } while ($state -in 'Running', 'Queued' -and (Get-Date) -lt $deadline)

    return [long] (Get-ScheduledTaskInfo -TaskName 'certdeploy' -ErrorAction Stop).LastTaskResult
}

function Invoke-Setup([string] $Server) {
    $Server = $(if ($Server) { $Server } else { $DefaultServer }).TrimEnd('/')
    if (-not (Test-ServerAddress $Server)) {
        Write-SetupProblem '-Server must be an https:// address.'
        return 2
    }
    if (-not (Test-CanRun)) {
        return 1
    }
    if (-not $PSCommandPath) {
        Write-SetupProblem "save certdeploy.ps1 as a file first, so Task Scheduler can run it too: see $Guide"
        return 1
    }
    $manager = Get-ServerManager
    Assert-TrustedOwner $DefaultConfigDirectory
    $existing = @(Get-ConfigSummaries $DefaultConfigDirectory)
    foreach ($config in $existing) {
        Assert-TrustedOwner $config.File
    }

    # A config has it when this session doesn't, as with a proxy you added yourself.
    $proxy = Get-SessionProxy $Server
    if (-not $proxy) {
        $proxy = [string] @($existing | Where-Object { $_.Proxy -and $_.Server.TrimEnd('/') -eq $Server } | ForEach-Object { $_.Proxy })[0]
    }

    $deployToken = Read-DeployToken $Server $proxy
    if ($null -eq $deployToken) {
        return 1
    }
    $token = $deployToken.Token
    if ($deployToken.List.PrivateKeys -notin 'open', 'sealed', 'none') {
        Write-SetupProblem "$Server didn't answer as expected. Is it the right address?"
        return 1
    }
    if ($deployToken.List.Certificates.Count -eq 0) {
        Write-SetupProblem 'this token has no certificates. Make a deploy token for the certificates this server uses.'
        return 1
    }

    [Console]::Out.WriteLine("`nThis token installs:")
    $certificates = @()
    foreach ($certificate in $deployToken.List.Certificates) {
        $names = $certificate.Names -join ', '
        # These become file names, so anything else in them is a mistake.
        if ($certificate.Id -notmatch '^\d+$' -or $certificate.Names[0] -notmatch '^(\*\.)?[A-Za-z0-9_][A-Za-z0-9._-]*$' -or $certificate.Names[0].Contains('..')) {
            Write-SetupProblem "skipped a certificate with the name `"$($certificate.Names[0])`"."
            continue
        }
        if ($certificate.HasOwnKey) {
            [Console]::Out.WriteLine("    $names (skipped: you made its private key yourself, so certdeploy can't install it in IIS. See $Guide#own-key)")
            continue
        }
        $certificates += $certificate
        $note = if ($certificate.Status -in $IssuedStatuses) {
            ''
        } elseif ($certificate.Status -in 'revoked', 'expired') {
            " ($($certificate.Status): order it again on its page, and certdeploy installs the new one)"
        } else {
            ' (not issued yet: certdeploy installs it once it is)'
        }
        [Console]::Out.WriteLine("    $names$note")
    }
    if ($certificates.Count -eq 0) {
        Write-SetupProblem 'so there is nothing certdeploy can install here, and nothing was changed.'
        return 1
    }
    if ($deployToken.List.PrivateKeys -eq 'sealed') {
        Write-SetupProblem 'this token gets private keys only sealed, so certdeploy can''t install them. Make a deploy token with "Let it open private keys on our side" ticked.'
        return 1
    }
    if ($deployToken.List.PrivateKeys -eq 'none') {
        Write-SetupProblem 'this token can''t download private keys. Make a deploy token for this server.'
        return 1
    }

    [Console]::Out.WriteLine('')
    Set-ConfigFiles $certificates $existing
    $sites = @(Get-SiteList $manager)
    $taken = @($sites | ForEach-Object { @($_.Https | ForEach-Object { $_.Information }) + $_.Central })
    $newBindings = @()
    if ($sites.Count -eq 0) {
        [Console]::Out.WriteLine('IIS has no sites yet. Add one, then run setup again to pick it.')
    } else {
        [Console]::Out.WriteLine('IIS sites here:')
        for ($number = 1; $number -le $sites.Count; $number++) {
            $site = $sites[$number - 1]
            $https = if ($site.Https.Count -gt 0) {
                'HTTPS on ' + (@($site.Https | ForEach-Object { $_.Information }) -join ', ')
            } elseif ($site.Central.Count -gt 0) {
                'HTTPS from the Central Certificate Store, which certdeploy leaves alone'
            } else {
                'no HTTPS binding yet'
            }
            [Console]::Out.WriteLine("    $number. $($site.Name) ($https)")
        }
        foreach ($certificate in $certificates) {
            $certificate.Sites = @(Read-SiteChoice $sites $certificate)
        }
        # A certificate that isn't issued yet gets no new bindings: one without a certificate could send that host to
        # this site with another site's certificate.
        foreach ($certificate in $certificates) {
            if ($certificate.Status -notin $IssuedStatuses) {
                continue
            }
            foreach ($siteName in $certificate.Sites) {
                $site = @($sites | Where-Object { $_.Name -eq $siteName })[0]
                $others = @($certificates | Where-Object { $_.Id -ne $certificate.Id }) + @($existing | Where-Object { $_.Id -notin @($certificates | ForEach-Object { $_.Id }) })
                $hasOther = @($others | Where-Object { $_.Sites -contains $siteName }).Count -gt 0
                foreach ($binding in @(Get-MissingBindings $site $certificate $taken $hasOther)) {
                    $newBindings += $binding
                    $taken += $binding.Information
                }
            }
        }
    }

    $program = if (@($newBindings).Count -gt 0) { Get-PortOwner } else { '' }
    if ($program) {
        Write-SetupProblem "$program uses port 443 here, so IIS can't: a site with a new HTTPS binding would stop. Nothing was changed. Stop $program, or give the site an HTTPS binding on another port in IIS Manager. Then run setup again."
        return 1
    }

    $updated = @($certificates | Where-Object { $_.Configs.Count -gt 0 })
    $added = @($certificates | Where-Object { $_.Configs.Count -eq 0 })
    [Console]::Out.WriteLine("`nOn this server, certdeploy will:")
    if ($updated.Count -gt 0) {
        $files = @($updated | ForEach-Object { $_.Configs } | ForEach-Object { Split-Path -Leaf $_.File })
        [Console]::Out.WriteLine("    use this token in the configs that are here already: $($files -join ', ')")
    }
    if ($added.Count -gt 0) {
        [Console]::Out.WriteLine("    save a config for each new certificate in $DefaultConfigDirectory, which only SYSTEM and Administrators can read")
    }
    [Console]::Out.WriteLine("    install the certificates in the computer's Personal store")
    foreach ($binding in $newBindings) {
        $hostName = if ($binding.HostName) { $binding.HostName } else { 'any name' }
        [Console]::Out.WriteLine("    add an HTTPS binding for $hostName to $($binding.Site)")
    }
    foreach ($certificate in $certificates) {
        $names = $certificate.Names -join ', '
        if ($certificate.Sites.Count -gt 0) {
            [Console]::Out.WriteLine("    put $names on $($certificate.Sites -join ', ')")
            foreach ($line in @(Get-ReplacedList $manager $certificate)) {
                [Console]::Out.WriteLine("        $line")
            }
        } else {
            [Console]::Out.WriteLine("    not put $names on any site: you picked none")
        }
    }
    if ($proxy) {
        [Console]::Out.WriteLine("    reach $Server through your proxy, $proxy")
    }
    [Console]::Out.WriteLine("    check for new certificates twice a day, from Task Scheduler")
    # Windows looks for a binding for the address first, and only then for one for the host name.
    $forAddress = @($sites | ForEach-Object { $_.Https } | Where-Object { -not $_.UsesSni -and $_.Thumbprint -and $_.Endpoint -match '^(?!\*|0\.0\.0\.0|\[::\]).+:443$' })
    if ($forAddress.Count -gt 0 -and @($newBindings | Where-Object { $_.HostName }).Count -gt 0) {
        [Console]::Out.WriteLine("`
Whoever reaches this server on $(@($forAddress | ForEach-Object { $_.Endpoint -replace ':443$', '' } | Select-Object -Unique) -join ', ') still gets the certificate of $(Get-BindingList $forAddress), not the new ones. To change that, tick `"Require Server Name Indication`" on that binding in IIS Manager, and give it a host name.")
    }
    [Console]::Out.WriteLine('')
    if (-not (Read-Agreement 'Go ahead? Press Enter for yes, or type n for no' 'y')) {
        Write-Message 'nothing was changed.'
        return 1
    }

    New-ConfigDirectory $DefaultConfigDirectory
    foreach ($certificate in $certificates) {
        $first = if ($certificate.Configs.Count -gt 0) { $certificate.Configs[0] } else { $null }
        Write-Config $certificate.File $Server $token $certificate.Id $certificate.Sites $proxy $first
        foreach ($config in @($certificate.Configs | Select-Object -Skip 1)) {
            Write-Config $config.File $Server $token $certificate.Id $config.Sites $proxy $config
        }
    }

    if ($newBindings.Count -gt 0) {
        $manager = Get-ServerManager
        foreach ($binding in $newBindings) {
            Add-HttpsBinding $manager $binding.Site $binding.HostName
        }
        $manager.CommitChanges()
        foreach ($binding in $newBindings) {
            Write-Message "added the HTTPS binding $($binding.Information) to $($binding.Site)."
        }
    }

    [Console]::Out.WriteLine('')
    $configs = @($certificates | ForEach-Object { $_.File; $_.Configs | Select-Object -Skip 1 | ForEach-Object { $_.File } })
    $result = Invoke-Certdeploy $configs

    $hash = [Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::ASCII.GetBytes($token))
    $number = [BitConverter]::ToUInt32($hash, 0)
    $minute = [int] ($number % 60)
    $hour = [int] ([math]::Floor($number / 60) % 12)
    try {
        Install-Script
        Register-CertdeployTask $WindowsInstallPath $hour $minute
        Write-Message ('Task Scheduler runs it at {0:D2}:{1:D2} and {2:D2}:{1:D2} every day.' -f $hour, $minute, ($hour + 12))
        if ($result -eq 0) {
            $taskResult = Test-CertdeployTask
            if ($taskResult -notin 0, 267009, 267011, 267045) {
                Write-SetupProblem "but when Task Scheduler ran it just now, something was wrong (result $taskResult). It runs every config in $DefaultConfigDirectory, as SYSTEM, which may not have your proxy settings. Event Viewer says what it was: look under Windows Logs, Application, for events from certdeploy."
                $result = 1
            }
        }
    } catch {
        Write-SetupProblem "Task Scheduler doesn't run certdeploy yet, so renewals won't install themselves: $(Get-Reason $_) Fix that, then run setup again."
        $result = 1
    }

    # The run above already named sites with no HTTPS binding for issued certificates.
    $bound = @(Get-HttpsBindings (Get-ServerManager) | ForEach-Object { $_.Thumbprint })
    $usedIds = @($certificates | ForEach-Object { $_.Id } | Where-Object { @(Get-OurCertificates $_ | Where-Object { $bound -contains $_.Thumbprint }).Count -gt 0 })
    foreach ($certificate in $certificates) {
        $names = $certificate.Names -join ', '
        $later = "on the HTTPS bindings of $($certificate.Sites -join ', '). If a site has none for it yet, run setup again then."
        if ($certificate.Sites.Count -eq 0 -and $certificate.Id -notin $usedIds) {
            [Console]::Out.WriteLine("`nNo site uses $names yet. To use it, run setup again and pick its sites. Or pick it in a site's HTTPS binding in IIS Manager: certdeploy keeps it there on each renewal.")
        } elseif ($certificate.Sites.Count -eq 0) {
            continue
        } elseif ($certificate.Status -in 'revoked', 'expired') {
            [Console]::Out.WriteLine("`n$names is $($certificate.Status). Once you order it again on its page, certdeploy installs the new one $later")
        } elseif ($certificate.Status -notin $IssuedStatuses) {
            [Console]::Out.WriteLine("`n$names isn't issued yet. certdeploy installs it once it is, $later")
        }
    }
    $check = 'powershell.exe -ExecutionPolicy Bypass -File "{0}" -Status' -f $WindowsInstallPath
    if ($result -eq 0) {
        [Console]::Out.WriteLine("`nAll done. To see later whether everything works, run:`n$check")
    } else {
        [Console]::Out.WriteLine("`nNot everything worked: see the messages above. Fix what they say, then check again with:`n$check")
    }

    return $result
}

# What to do, from the switches or the same words as on Linux. Anything certdeploy doesn't know is a mistake, so it
# stops before anything runs.
function Resolve-Action([string[]] $Words, [string[]] $Switches, [string] $Server) {
    $actions = @($Switches)
    $paths = @()
    $problem = ''
    foreach ($word in @($Words | Where-Object { $_ })) {
        switch -Regex ($word) {
            '^(help|--?help|-h|/\?|/h|/help)$' { $actions += 'help'; break }
            '^(version|--?version)$' { $actions += 'version'; break }
            '^(setup|--setup)$' { $actions += 'setup'; break }
            '^(status|--status)$' { $actions += 'status'; break }
            '^-' { if (-not $problem) { $problem = "there's no option $word." }; break }
            '[\\/:]|\.conf$' { $paths += $word; break }
            default {
                if (Test-Path -LiteralPath $word) {
                    $paths += $word
                } elseif (-not $problem) {
                    $problem = "there's no option `"$word`"."
                }
            }
        }
    }
    $actions = @($actions | Select-Object -Unique)
    if ($actions -contains 'help') {
        return @{ Name = 'help'; Paths = @(); Problem = '' }
    }
    if (-not $problem) {
        if ($actions.Count -gt 1) {
            $problem = "use one option at a time: $($actions -join ' or ')."
        } elseif ($actions -contains 'setup' -and $paths.Count -gt 0) {
            $problem = "setup doesn't take $($paths[0]): it looks at this server's IIS sites, and asks you the rest."
        } elseif ($Server -and $actions -notcontains 'setup') {
            $problem = '-Server only goes with -Setup. For a config, set server= in it.'
        }
    }
    if ($problem) {
        $problem += " To see them all, run: $RunCommand -Help"
    }

    return @{ Name = $(if ($actions.Count -gt 0) { $actions[0] } else { 'install' }); Paths = $paths; Problem = $problem }
}

# Dot-sourcing the script loads its functions without running it.
if ($MyInvocation.InvocationName -ne '.') {
    $switches = @(
        if ($Setup) { 'setup' }
        if ($Status) { 'status' }
        if ($Help) { 'help' }
        if ($Version) { 'version' }
    )
    $action = Resolve-Action $Path $switches $Server
    if ($action.Problem) {
        Write-SetupProblem $action.Problem
        exit 2
    }
    try {
        switch ($action.Name) {
            'help' { Show-Help; exit 0 }
            'version' { [Console]::Out.WriteLine("certdeploy $CertdeployVersion"); exit 0 }
            'setup' { exit (Invoke-Setup $Server) }
            'status' { exit (Invoke-Status $action.Paths) }
            default { exit (Invoke-Certdeploy $action.Paths) }
        }
    } catch {
        Write-Problem (Get-Reason $_)
        exit 1
    }
}
