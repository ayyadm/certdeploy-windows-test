$file = 'C:\chain.pem'
$store = Get-Item 'Cert:\LocalMachine\CA'
$store.Open('ReadWrite')
foreach ($part in [regex]::Matches([IO.File]::ReadAllText($file), '-----BEGIN CERTIFICATE-----([^-]+)')) {
    $store.Add([Security.Cryptography.X509Certificates.X509Certificate2] [Convert]::FromBase64String($part.Groups[1].Value))
}
$store.Close()
