# What the scripts of this folder download, each with a fixed version and checksum. For them only.

$build = Join-Path $PSScriptRoot '.build'
$downloads = if ($env:BUILD_TEST_ROOT) { Join-Path $env:BUILD_TEST_ROOT 'shared\downloads' } else { Join-Path $build 'downloads' }
$sources = [ordered]@{
    zlib       = 'https://github.com/madler/zlib/releases/download/v1.4/zlib-1.4.tar.gz',
                 '02dd159783677a749c04adbdd02b55b8a2bcc7e054f51b76b549199a916ad584'
    bzip2      = 'https://sourceware.org/pub/bzip2/bzip2-1.0.8.tar.gz',
                 'ab5a03176ee106d3f0fa90e381da478ddae405918153cca248e682cd0c4a2269'
    xz         = 'https://github.com/tukaani-project/xz/releases/download/v5.8.5/xz-5.8.5.tar.gz',
                 '7393bd41ebac79c9817547f27b599a55db5574978f5902453f5a9e6665fec789'
    libarchive = 'https://github.com/libarchive/libarchive/releases/download/v3.8.12/libarchive-3.8.12.tar.gz',
                 '6f7a14d9988277aa115ef9b6c83a4aaae8e0ff0aa5861ed1e743dbd81f4d7454'
}

# The Java of the server, and its source code, which its license asks for. For arm64, the last stable one
# that there is for Windows.
$jdks = @{
    x64   = 'https://github.com/adoptium/temurin21-binaries/releases/download/jdk-21.0.13.1%2B2/OpenJDK21U-jdk_x64_windows_hotspot_21.0.13.1_2.zip',
            'bbebea1469996b276683c9299c227b294f85c847039c82633218186a4ad4fbf2'
    arm64 = 'https://github.com/adoptium/temurin21-binaries/releases/download/jdk-21.0.12.1%2B1/OpenJDK21U-jdk_aarch64_windows_hotspot_21.0.12.1_1.zip',
            'ccf2e51f527d542a70ba5794a600d3aac04b4e967950e227834c7566cb1bec7b'
}
$jdkSources = @{
    x64   = 'https://github.com/adoptium/temurin21-binaries/releases/download/jdk-21.0.13.1%2B2/OpenJDK21U-jdk-sources_21.0.13.1_2.tar.gz',
            '427e3eaec042f61c93258b5a42c86f3ddbad45a2ba95132dd4a3e3c07414bc8c'
    arm64 = 'https://github.com/adoptium/temurin21-binaries/releases/download/jdk-21.0.12.1%2B1/OpenJDK21U-jdk-sources_21.0.12.1_1.tar.gz',
            '573057d03584ae793fb7ec9a14c76d826d9187a53efeefd99da47403a5308234'
}

# It writes the notices of the Rust crates.
$cargoAbout = 'https://github.com/EmbarkStudios/cargo-about/releases/download/0.9.3/cargo-about-0.9.3-x86_64-pc-windows-msvc.tar.gz',
              '9e2942533ef1c592c4a70bdb384cae1550a3f5fc9ae40379b6662e3d2f16fe02'

# The path of the file with this checksum, downloading it if needed.
function Get-Source([string]$Url, [string]$Sha256) {
    $file = Join-Path $downloads $Sha256
    if ((Test-Path $file) -and (Get-FileHash $file -Algorithm SHA256).Hash -eq $Sha256) { return $file }
    New-Item -ItemType Directory -Force $downloads | Out-Null
    $partial = "$file.$PID.partial"
    try {
        Invoke-WebRequest $Url -OutFile $partial -MaximumRetryCount 3 -RetryIntervalSec 2
        if ((Get-FileHash $partial -Algorithm SHA256).Hash -ne $Sha256) { throw "wrong checksum: $Url" }
        # Another run may have finished the same download, and be reading it.
        try { Move-Item $partial $file -Force }
        catch { if ((Get-FileHash $file -Algorithm SHA256).Hash -ne $Sha256) { throw } }
    }
    finally { Remove-Item $partial -ErrorAction Ignore }
    $file
}

# Runs a program, and shows its output only when it fails.
function Invoke-Quietly([string]$Program, [string[]]$Arguments) {
    $output = & $Program @Arguments 2>&1
    if ($LASTEXITCODE) {
        $output | Select-Object -Last 40 | Out-Host
        throw "$Program failed ($LASTEXITCODE)"
    }
}

# The tar of Windows: another one in the PATH may take "C:" for the name of a computer.
$tar = "$env:SystemRoot\System32\tar.exe"

# The version of the app, which is the one of the Linux app.
function Get-Version {
    $cargo = Get-Content (Join-Path (Split-Path $PSScriptRoot) 'linux\Cargo.toml') -Raw
    if ($cargo -notmatch '(?m)^version = "(\d+\.\d+\.\d+)"') { throw 'linux\Cargo.toml has no version' }
    $version = $Matches[1]
    [xml]$manifest = Get-Content (Join-Path $PSScriptRoot 'Traco\Package.appxmanifest') -Raw
    if ($manifest.Package.Identity.Version -ne "$version.0") { throw "Package.appxmanifest is not of version $version" }
    [xml]$project = Get-Content (Join-Path $PSScriptRoot 'Traco\Traco.csproj') -Raw
    if ($project.SelectSingleNode('//Version').InnerText -ne $version) { throw "Traco.csproj is not of version $version" }
    $version
}

# A tool of the Windows SDK, of the package that the app is built with.
function Get-SdkTool([string]$Name) {
    $packages = if ($env:NUGET_PACKAGES) { $env:NUGET_PACKAGES } else { Join-Path $HOME '.nuget\packages' }
    [xml]$project = Get-Content (Join-Path $PSScriptRoot 'Traco\Traco.csproj') -Raw
    $version = $project.SelectSingleNode("//PackageReference[@Include='Microsoft.Windows.SDK.BuildTools']").Version
    $own = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } else { 'x64' }
    (Get-Item (Join-Path $packages "microsoft.windows.sdk.buildtools\$version\bin\*\$own\$Name") -ErrorAction Stop).FullName
}
