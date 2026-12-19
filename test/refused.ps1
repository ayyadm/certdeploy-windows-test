#Requires -Version 5.1

# Runs certdeploy with one part replaced: it puts each new certificate in the store without its private key. certdeploy
# should notice that before it changes IIS. With -SkipKeyCheck, it doesn't look, so IIS gets the certificate, refuses it,
# and takes the one it had off the binding too. certdeploy has to put that one back.
param([string] $Certdeploy, [switch] $SkipKeyCheck)

. $Certdeploy

function Install-Pfx([byte[]] $Bytes, [string] $Password, [string] $FriendlyName) {
    $flags = [Security.Cryptography.X509Certificates.X509KeyStorageFlags]::EphemeralKeySet
    $collection = New-Object Security.Cryptography.X509Certificates.X509Certificate2Collection
    $collection.Import($Bytes, $Password, $flags)
    $leaf = @($collection | Where-Object { $_.HasPrivateKey })[0]
    $withoutKey = New-Object Security.Cryptography.X509Certificates.X509Certificate2 -ArgumentList (, $leaf.RawData)
    $withoutKey.FriendlyName = $FriendlyName

    $store = New-Object Security.Cryptography.X509Certificates.X509Store('My', 'LocalMachine')
    $store.Open('ReadWrite')
    try {
        $store.Add($withoutKey)
    } finally {
        $store.Close()
    }
}

if ($SkipKeyCheck) {
    function Confirm-PrivateKey([string] $Thumbprint) {
    }
}

exit (Invoke-Certdeploy @())
