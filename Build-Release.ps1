[CmdletBinding()]
param([string]$OutputDirectory)

$ErrorActionPreference = 'Stop'
if (-not $OutputDirectory) { $OutputDirectory = Join-Path $PSScriptRoot 'dist' }
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
$files = @('AutoKeepAlive.ps1', 'Manage-iNodeKeeper.ps1', 'Install.cmd', 'Uninstall.cmd', 'README.md', 'CHANGELOG.md', 'LICENSE')
New-Item -ItemType Directory -Path $OutputDirectory -Force | Out-Null
$output = (Get-Item -LiteralPath $OutputDirectory).FullName
$zip = Join-Path $output 'iNodeKeeper-v1.0.0.zip'
$temporaryZip = "$zip.$([guid]::NewGuid()).tmp"
try {
    $archive = [IO.Compression.ZipFile]::Open($temporaryZip, [IO.Compression.ZipArchiveMode]::Create)
    try {
        foreach ($file in $files) {
            [IO.Compression.ZipFileExtensions]::CreateEntryFromFile($archive, (Join-Path $PSScriptRoot $file), $file) | Out-Null
        }
    } finally {
        $archive.Dispose()
    }
    Move-Item -LiteralPath $temporaryZip -Destination $zip -Force
} finally {
    if (Test-Path -LiteralPath $temporaryZip) { Remove-Item -LiteralPath $temporaryZip }
}
$hash = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLowerInvariant()
Set-Content -LiteralPath "$zip.sha256" -Value "$hash  iNodeKeeper-v1.0.0.zip" -Encoding ASCII
Write-Host "Created $zip"
