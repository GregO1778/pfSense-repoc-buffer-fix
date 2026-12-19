# Run from Windows PowerShell or PowerShell 7.
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9.-]*$')]
    [string] $FirewallHost,
    [string] $SshUser = 'admin',
    [switch] $Rollback,
    [string] $BuildDirectory,
    [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._,+-]{0,79}$')]
    [string] $BuildId
)

$ErrorActionPreference = 'Stop'
$target = "${SshUser}@${FirewallHost}"
$source = $PSScriptRoot
$manifest = $null
if ($BuildDirectory) {
    if ($Rollback -or $BuildId) {
        throw '-BuildDirectory is for installation. Use -Rollback -BuildId VERSION to restore.'
    }
    $source = (Resolve-Path -LiteralPath $BuildDirectory).Path
    $manifest = Join-Path $source 'repoc-build.manifest'
    $lines = @(Get-Content -LiteralPath $manifest)
    if ($lines.Count -ne 6 -or $lines[0] -cne 'repoc-buffer-patch-v1' -or
        $lines[1] -cnotmatch '^[A-Za-z0-9][A-Za-z0-9._,+-]{0,79}$' -or
        @($lines[2..5] | Where-Object { $_ -cnotmatch '^[a-f0-9]{64}$' }).Count -ne 0) {
        throw 'Invalid repoc-build.manifest.'
    }
    $BuildId = $lines[1]
} elseif ($BuildId -and -not $Rollback) {
    throw 'Use -BuildDirectory to install a future build.'
}
if (-not $BuildId) { $BuildId = '20261119.174039' }

$files = @((Join-Path $PSScriptRoot 'repoc-patch.sh'))
if (-not $Rollback) {
    $names = 'pfSense-repoc.1MiB-form64K', 'pfSense-repoc-static.1MiB-form64K'
    $files += foreach ($name in $names) { Join-Path $source $name }
    if ($manifest) { $files += $manifest }
}
foreach ($path in $files) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw "Missing upload file: $path"
    }
}
if ($manifest) {
    for ($i = 0; $i -lt $names.Count; $i++) {
        if ((Get-FileHash -LiteralPath (Join-Path $source $names[$i])).Hash -ne $lines[4 + $i]) {
            throw "Patched binary hash mismatch: $($names[$i])"
        }
    }
}

Get-Command scp.exe, ssh.exe -ErrorAction Stop | Out-Null

$remoteDir = & ssh.exe $target 'mktemp -d /tmp/repoc-install.XXXXXXXX'
if ($LASTEXITCODE -ne 0 -or $remoteDir -isnot [string] -or
    $remoteDir -cnotmatch '^/tmp/repoc-install[.][A-Za-z0-9]+$') {
    throw 'Could not create a private upload directory on pfSense.'
}

try {
    Write-Host "Uploading build $BuildId files to ${target}:$remoteDir/"
    & scp.exe -O @files "${target}:$remoteDir/"
    $status = $LASTEXITCODE
    if ($status -eq 0) {
        $operation = if ($Rollback) { 'rollback' } else { 'install' }
        & ssh.exe $target "/bin/sh $remoteDir/repoc-patch.sh $operation $BuildId"
        $status = $LASTEXITCODE
    }
} finally {
    $remoteFiles = 'repoc-patch.sh', 'repoc-build.manifest',
        'pfSense-repoc.1MiB-form64K', 'pfSense-repoc-static.1MiB-form64K'
    $cleanup = ($remoteFiles | ForEach-Object { "$remoteDir/$_" }) -join ' '
    & ssh.exe $target "rm -f $cleanup && rmdir $remoteDir"
}
Write-Host "Operation exit status = $status"
exit $status
