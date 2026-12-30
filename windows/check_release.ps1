<#
.SYNOPSIS
Checks the files that release.ps1 made. The package of this computer's processor is left unpacked in .build\layout, for the
tests of Traco.E2E.

.PARAMETER Signed
Also that Windows trusts their signature.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Folder,
    [ValidateSet('x64', 'arm64')][string[]]$Architecture = 'x64',
    [switch]$Signed
)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
. (Join-Path $PSScriptRoot 'downloads.ps1')

$version = Get-Version
$makeappx = Get-SdkTool makeappx.exe
$failures = [Collections.Generic.List[string]]::new()
function Assert([bool]$IsSo, [string]$What) { if (-not $IsSo) { $failures.Add($What) } }

# The processor in the header of a program.
function Get-Machine([string]$File) {
    $bytes = [IO.File]::ReadAllBytes($File)
    $header = [BitConverter]::ToInt32($bytes, 0x3c)
    switch ([BitConverter]::ToUInt16($bytes, $header + 4)) { 0x8664 { 'x64' } 0xAA64 { 'arm64' } default { 'another' } }
}

foreach ($arch in $Architecture) {
    $package = Join-Path $Folder "traco-v$version-windows-$arch.msix"
    if (-not (Test-Path $package)) { $failures.Add("$package is missing"); continue }
    $own = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } else { 'x64' }
    $layout = Join-Path $build $(if ($arch -eq $own) { 'layout' } else { "work\layout-$arch" })
    Remove-Item $layout -Recurse -Force -ErrorAction Ignore
    Invoke-Quietly $makeappx @('unpack', '/p', $package, '/d', $layout, '/o')
    # What Windows does when it installs a package: who has the capability "packageContents", as the decoder, may read it.
    Invoke-Quietly icacls @((Join-Path $layout 'TracoDecoder.exe'), '/grant',
        '*S-1-15-3-1024-3635283841-2530182609-996808640-1887759898-3848208603-3313616867-983405619-2501854204:(RX)')

    [xml]$manifest = Get-Content (Join-Path $layout 'AppxManifest.xml') -Raw
    $identity = $manifest.Package.Identity
    Assert ($identity.Version -eq "$version.0") "${arch}: version $($identity.Version)"
    Assert ($identity.ProcessorArchitecture -eq $arch) "${arch}: package for $($identity.ProcessorArchitecture)"
    foreach ($file in 'Traco.exe', 'TracoDecoder.exe', 'Microsoft.ui.xaml.dll', 'java\bin\java.exe', 'java\bin\server\jvm.dll') {
        $path = Join-Path $layout $file
        if (Test-Path $path) { Assert ((Get-Machine $path) -eq $arch) "${arch}: $file is for another processor" } else { $failures.Add("${arch}: no $file") }
    }
    Assert (@(Get-ChildItem (Join-Path $layout 'java\bin') -Filter *.exe).Count -eq 1) "${arch}: Java has more programs than java.exe"
    Assert (-not (Get-ChildItem $layout -Recurse -Include *.pdb, Suwayomi*.jar)) "${arch}: symbols or a server inside"

    $notices = Join-Path $layout 'Licenses\third-party.txt'
    $text = if (Test-Path $notices) { Get-Content $notices -Raw } else { '' }
    foreach ($component in 'hayro', 'Foxit fonts', 'zlib-', 'bzip2-', 'xz-', 'libarchive-', '.NET (', 'C#/WinRT', 'Microsoft.WindowsAppSDK.WinUI', 'Microsoft.Web.WebView2') {
        Assert $text.Contains($component) "${arch}: no notice of $component"
    }
    foreach ($file in 'Licenses\LICENSE', 'Licenses\NOTICE', 'java\legal\java.base\LICENSE') { Assert (Test-Path (Join-Path $layout $file)) "${arch}: no $file" }

    # The folders of who built it.
    foreach ($program in 'Traco.exe', 'TracoDecoder.exe') {
        $bytes = [IO.File]::ReadAllBytes((Join-Path $layout $program))
        foreach ($encoding in [Text.Encoding]::Latin1, [Text.Encoding]::Unicode) {
            Assert (-not $encoding.GetString($bytes).Contains($HOME, [StringComparison]::OrdinalIgnoreCase)) "${arch}: $program has the folder of who built it"
        }
    }
    if ($Signed) { Assert ((Get-AuthenticodeSignature $package).Status -eq 'Valid') "${arch}: the signature is not trusted" }
}

$sources = & $tar -tf (Join-Path $Folder "traco-v$version-windows-sources.tar")
foreach ($name in @($Architecture | ForEach-Object { [uri]::UnescapeDataString((Split-Path $jdkSources[$_][0] -Leaf)) }) + 'README.txt', 'prepare.ps1', 'downloads.ps1') {
    Assert ($sources -contains "traco-v$version-windows-sources/$name") "sources: no $name"
}
if ($failures) { $failures | ForEach-Object { Write-Host "FAILED  $_" }; exit 1 }
Write-Host "ok: $version for $($Architecture -join ', ')"
