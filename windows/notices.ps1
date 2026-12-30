<#
.SYNOPSIS
Writes the notices of what is in the app for Windows, to .build\notices\. The ones of Java are in its own folder, "legal".
The same, for macOS, is in macos/notices.sh. After prepare.ps1 and a restore of Traco.csproj.
#>
[CmdletBinding()]
param([Parameter(Mandatory)][ValidateSet('x64', 'arm64')][string]$Architecture)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
. (Join-Path $PSScriptRoot 'downloads.ps1')

$root = Split-Path $PSScriptRoot
$manifest = Join-Path $PSScriptRoot 'Decoder\Cargo.toml'
$output = Join-Path $build "notices\$Architecture"
$work = Join-Path $build "work\notices-$Architecture"
Remove-Item $output, $work -Recurse -Force -ErrorAction Ignore
New-Item -ItemType Directory -Force $output, $work | Out-Null

$text = [Text.StringBuilder]::new()
# A file that is no longer there stops here: a new version cannot drop its notice in silence.
function Add-Section([string]$Title, [string]$File) {
    if (-not (Test-Path $File) -or -not (Get-Item $File).Length) { throw "$File is missing" }
    [void]$text.Append("$('=' * 80)`n$Title`n`n$((Get-Content $File -Raw).ReplaceLineEndings("`n").Trim())`n`n")
}

# The licenses accepted are the ones of the Linux app, for the crates of this system.
$target = if ($Architecture -eq 'arm64') { 'aarch64-pc-windows-msvc' } else { 'x86_64-pc-windows-msvc' }
$about = Get-Content (Join-Path $root 'packaging\licenses\about.toml') -Raw
if ($about -notmatch '(?m)^targets = .*$') { throw 'about.toml has no targets' }
Set-Content (Join-Path $work 'about.toml') ($about -replace '(?m)^targets = .*$', "targets = [`"$target`"]")
Invoke-Quietly $tar @('-xf', (Get-Source @cargoAbout), '-C', $work, '--strip-components', '1')
Invoke-Quietly (Join-Path $work 'cargo-about.exe') @('generate', '--locked', '--fail', '--manifest-path', $manifest, '--config', (Join-Path $work 'about.toml'),
    '--output-file', (Join-Path $work 'crates.txt'), (Join-Path $root 'packaging\licenses\about.hbs'))
$crates = Get-Content (Join-Path $work 'crates.txt') -Raw
if ($crates -match '<(year|owner|copyright holders?|name of author)>') { throw 'a license without the name of its author' }
[void]$text.Append($crates.ReplaceLineEndings("`n"))

$packages = (cargo metadata --format-version 1 --locked --manifest-path $manifest | ConvertFrom-Json).packages
foreach ($data in @(
        @('hayro-font', 'assets\LICENSE_FOXIT', 'Foxit fonts from PDFium, used for the standard PDF fonts'),
        @('hayro-cmap', 'assets\LICENSE.txt', 'Adobe CMap resources, used for CJK text'),
        @('hayro-interpret', 'assets\CGATS_LICENSE.txt', 'CGATS ICC profile, used for CMYK colors'))) {
    $crate, $file, $what = $data
    $package = $packages | Where-Object name -eq $crate
    if (-not $package) { throw "$crate is no longer a dependency" }
    Add-Section "$what (embedded in $crate $($package.version))" (Join-Path (Split-Path $package.manifest_path) $file)
}

foreach ($library in @(@('zlib', 'LICENSE'), @('bzip2', 'LICENSE'), @('xz', 'COPYING.0BSD'), @('libarchive', 'COPYING'))) {
    $name, $file = $library
    $url, $sha256 = $sources[$name]
    $folder = (Split-Path $url -Leaf) -replace '\.tar\.gz$'
    Invoke-Quietly $tar @('-xf', (Get-Source $url $sha256), '-C', $work, "$folder/$file")
    Add-Section "$folder ($url)" (Join-Path $work "$folder\$file")
}

# The packages of NuGet, in the versions of this build.
$assets = Get-Content (Join-Path $PSScriptRoot 'Traco\obj\project.assets.json') -Raw | ConvertFrom-Json -AsHashtable
$folders = $assets.packageFolders.Keys
function Get-Package([string]$Id) {
    $name = $assets.libraries.Keys | Where-Object { $_ -like "$Id/*" }
    if (-not $name) { throw "$Id is no longer a dependency" }
    $folder = $folders | ForEach-Object { Join-Path $_ $name.ToLowerInvariant() } | Where-Object { Test-Path $_ } | Select-Object -First 1
    if (-not $folder) { throw "$name was not restored" }
    [pscustomobject]@{ Name = $name.Replace('/', ' '); Folder = $folder }
}
$dotnet = Get-Package Microsoft.DotNet.ILCompiler
Add-Section ".NET ($($dotnet.Name), https://github.com/dotnet/runtime)" (Join-Path $PSScriptRoot 'licenses\dotnet.txt')
Add-Section '.NET: its third-party notices' (Join-Path $dotnet.Folder 'THIRD-PARTY-NOTICES.TXT')
Add-Section 'C#/WinRT (https://github.com/microsoft/CsWinRT)' (Join-Path $PSScriptRoot 'licenses\cswinrt.txt')
foreach ($id in 'Microsoft.WindowsAppSDK.WinUI', 'Microsoft.WindowsAppSDK.Base', 'Microsoft.WindowsAppSDK.Foundation', 'Microsoft.WindowsAppSDK.InteractiveExperiences', 'Microsoft.Web.WebView2') {
    $package = Get-Package $id
    Add-Section $package.Name (Join-Path $package.Folder 'license.txt')
    $notice = Join-Path $package.Folder 'NOTICE.txt'
    if (Test-Path $notice) { Add-Section "$($package.Name): its third-party notices" $notice }
}

[IO.File]::WriteAllText((Join-Path $output 'third-party.txt'), $text)
Copy-Item (Join-Path $root 'LICENSE'), (Join-Path $root 'NOTICE') $output
Remove-Item $work -Recurse -Force
