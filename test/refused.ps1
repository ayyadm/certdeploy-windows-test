#Requires -Version 5.1

# Runs certdeploy with one part replaced: it puts each new certificate in the store without its private key. IIS can't
# use one like that, so it refuses it, and the rest of certdeploy has to deal with that.
param([string] $Certdeploy)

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

exit (Invoke-Certdeploy @())
