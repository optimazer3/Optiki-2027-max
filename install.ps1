param(
    [Parameter(Mandatory = $true)]
    [ValidatePattern('^([0-9]{1,3}\.){3}[0-9]{1,3}$')]
    [string] $ServerIp,
    [Parameter(Mandatory = $true)]
    [ValidatePattern('^([a-zA-Z0-9][a-zA-Z0-9-]*\.)+[a-zA-Z]{2,}$')]
    [string] $WebhookHost
)

$ErrorActionPreference = 'Stop'
$server = 'root@' + $serverIp
$remoteDir = '/root/optiki-max-upload-' + [Guid]::NewGuid().ToString('N')
$files = @('max_bot.py', 'max-api-ca.pem', 'optiki-max.service', 'install-server.sh')
$ssh = (Get-Command ssh.exe -ErrorAction Stop).Source
$scp = (Get-Command scp.exe -ErrorAction Stop).Source

$addresses = @(Resolve-DnsName -Name $webhookHost -Type A -DnsOnly -ErrorAction Stop |
    Where-Object Type -EQ 'A' | Select-Object -ExpandProperty IPAddress -Unique)
if ($addresses.Count -ne 1 -or $addresses[0] -ne $serverIp) {
    throw "The domain $webhookHost must point to $serverIp. DNS returned: $($addresses -join ', ')"
}

foreach ($file in $files) {
    if (-not (Test-Path -LiteralPath (Join-Path $PSScriptRoot $file) -PathType Leaf)) {
        throw "File missing: $file. Unpack the whole archive first."
    }
}

& $ssh -o ConnectTimeout=10 -o StrictHostKeyChecking=ask $server "install -d -m 0700 $remoteDir"
if ($LASTEXITCODE -ne 0) { throw 'SSH connection to the VPS failed.' }

Push-Location -LiteralPath $PSScriptRoot
try {
    & $scp -o ConnectTimeout=10 -o StrictHostKeyChecking=yes @files "${server}:${remoteDir}/"
    if ($LASTEXITCODE -ne 0) { throw 'File upload to the VPS failed.' }
}
finally {
    Pop-Location
}

& $ssh -t -o ConnectTimeout=10 -o StrictHostKeyChecking=yes $server "cd $remoteDir && bash ./install-server.sh $webhookHost $serverIp && rm -- max_bot.py max-api-ca.pem optiki-max.service install-server.sh && cd /root && rmdir -- $remoteDir"
if ($LASTEXITCODE -ne 0) {
    throw "Installation stopped. See the server message above. Files copied to $remoteDir remain on the VPS."
}
