<#
.SYNOPSIS
Makes the files of a release for Windows: a package (MSIX) for each processor, and the source code that the license of the
Java inside them asks for. After prepare.ps1. Nothing is published.

.PARAMETER Certificate
The thumbprint of a certificate of the user's store whose subject is the Publisher of Package.appxmanifest. Without it the
packages are not signed: the Microsoft Store signs what it takes, but Windows does not install them from anywhere else.

.EXAMPLE
.\release.ps1 -Output ..\dist -Architecture x64, arm64
check_release.ps1 checks what it made.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Output,
    [ValidateSet('x64', 'arm64')][string[]]$Architecture = 'x64',
    [string]$Certificate
)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
. (Join-Path $PSScriptRoot 'downloads.ps1')

$root = Split-Path $PSScriptRoot
$project = Join-Path $PSScriptRoot 'Traco\Traco.csproj'
$version = Get-Version
$Output = (New-Item -ItemType Directory -Force $Output).FullName
$work = Join-Path $build "work\release-$PID"
New-Item -ItemType Directory -Force $work | Out-Null
# The messages of the errors of Rust would have the folders of who built it.
$cargo = if ($env:CARGO_HOME) { $env:CARGO_HOME } else { Join-Path $HOME '.cargo' }
$env:CARGO_ENCODED_RUSTFLAGS = @("--remap-path-prefix=$cargo=cargo", "--remap-path-prefix=$root=traco", '-Ctarget-feature=+crt-static') -join [char]0x1f

# The .NET SDK is the one of global.json only from its folder.
Push-Location $PSScriptRoot
try {
    foreach ($arch in $Architecture) {
        if (-not (Test-Path (Join-Path $build "java\$arch"))) { throw "run prepare.ps1 $arch first" }
        $target = if ($arch -eq 'arm64') { 'aarch64-pc-windows-msvc' } else { 'x86_64-pc-windows-msvc' }
        Write-Host "${arch}: decoder"
        Invoke-Quietly cargo @('build', '--release', '--locked', '--target', $target, '--manifest-path', (Join-Path $PSScriptRoot 'Decoder\Cargo.toml'))
        Write-Host "${arch}: notices"
        Invoke-Quietly dotnet @('restore', $project, "-p:Platform=$arch")
        & (Join-Path $PSScriptRoot 'notices.ps1') $arch
        Write-Host "${arch}: app $version"
        $folder = Join-Path $work $arch
        Invoke-Quietly dotnet @('publish', $project, '-c', 'Release', "-p:Platform=$arch", '-p:GenerateAppxPackageOnBuild=true', '-p:AppxPackageSigningEnabled=false',
            '-p:AppxBundle=Never', "-p:AppxPackageDir=$folder\", '-v', 'q')
        $package = @(Get-ChildItem $folder -Recurse -Filter *.msix)
        if ($package.Count -ne 1) { throw "$($package.Count) packages for $arch" }
        $file = Join-Path $Output "traco-v$version-windows-$arch.msix"
        Move-Item $package[0].FullName $file -Force
        if ($Certificate) {
            Invoke-Quietly (Get-SdkTool signtool.exe) @('sign', '/fd', 'SHA256', '/sha1', $Certificate, '/tr', 'http://timestamp.acs.microsoft.com', '/td', 'SHA256', $file)
        }
    }

    # The other components only ask for their notices.
    Write-Host 'source code of Java'
    $name = "traco-v$version-windows-sources"
    $folder = (New-Item -ItemType Directory (Join-Path $work $name)).FullName
    $list = foreach ($arch in $Architecture) {
        $url, $sha256 = $jdkSources[$arch]
        $file = [uri]::UnescapeDataString((Split-Path $url -Leaf))
        Copy-Item (Get-Source $url $sha256) (Join-Path $folder $file)
        "$file`n    Eclipse Temurin, whole, as published by Adoptium with the JDK that was used for ${arch}:`n    $(Split-Path $jdks[$arch][0] -Leaf)`n    SHA-256 $($jdks[$arch][1])"
    }
    Copy-Item (Join-Path $PSScriptRoot 'prepare.ps1'), (Join-Path $PSScriptRoot 'downloads.ps1') $folder
    Set-Content (Join-Path $folder 'README.txt') @"
Source code of the Java in Traçô $version for Windows, as its license asks (GPL-2.0 with the Classpath Exception).

$($list -join "`n")
prepare.ps1, downloads.ps1
    How those JDKs were reduced with jlink: the function "Build-Java" of prepare.ps1.

It is not needed to use Traçô.
"@
    Invoke-Quietly $tar @('-cf', (Join-Path $Output "$name.tar"), '-C', $work, $name)
}
finally {
    Pop-Location
    Remove-Item $work -Recurse -Force
}
Get-ChildItem $Output -Filter "traco-v$version-windows-*" | ForEach-Object { '{0,8:n1} MB  {1}' -f ($_.Length / 1MB), $_.Name }
