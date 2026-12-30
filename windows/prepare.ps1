<#
.SYNOPSIS
Prepares what the projects of this folder need, in .build\: the static libraries of the decoder and the Java of the server.
Run it once, and again when something here changes.

.EXAMPLE
.\prepare.ps1 x64, arm64
One run for each processor may go at the same time.

Needs Visual Studio 2026 with the C++ tools of each processor. The sources have a fixed version and
checksum, the ones of macos/downloads.sh; with BUILD_TEST_ROOT set, they are kept in its
shared\downloads and not downloaded again.
#>
[CmdletBinding()]
param(
    [ValidateSet('x64', 'arm64')]
    [string[]]$Architecture = 'x64'
)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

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

# The Java of the server. For arm64, the last stable one that there is for Windows.
$jdks = @{
    x64   = 'https://github.com/adoptium/temurin21-binaries/releases/download/jdk-21.0.13.1%2B2/OpenJDK21U-jdk_x64_windows_hotspot_21.0.13.1_2.zip',
            'bbebea1469996b276683c9299c227b294f85c847039c82633218186a4ad4fbf2'
    arm64 = 'https://github.com/adoptium/temurin21-binaries/releases/download/jdk-21.0.12.1%2B1/OpenJDK21U-jdk_aarch64_windows_hotspot_21.0.12.1_1.zip',
            'ccf2e51f527d542a70ba5794a600d3aac04b4e967950e227834c7566cb1bec7b'
}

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

function Build-Library([string]$Name, [string]$Architecture, [string[]]$Options) {
    $source = Join-Path $build "work\$Architecture\$Name-source"
    $work = Join-Path $build "work\$Architecture\$Name"
    $prefix = Join-Path $build "libraries\$Architecture"
    Remove-Item $source, $work -Recurse -Force -ErrorAction Ignore
    New-Item -ItemType Directory -Force $source | Out-Null
    $url, $sha256 = $sources[$Name]
    # The tar of Windows: another one in the PATH may take "C:" for the name of a computer.
    Invoke-Quietly "$env:SystemRoot\System32\tar.exe" @('-xf', (Get-Source $url $sha256), '-C', $source, '--strip-components', '1')
    if ($Name -eq 'bzip2') {
        # It comes without a project for CMake.
        Set-Content (Join-Path $source 'CMakeLists.txt') @'
cmake_minimum_required(VERSION 3.20)
project(bzip2 C)
add_library(bz2 STATIC blocksort.c huffman.c crctable.c randtable.c compress.c decompress.c bzlib.c)
target_compile_definitions(bz2 PRIVATE _CRT_SECURE_NO_WARNINGS)
install(TARGETS bz2 ARCHIVE DESTINATION lib)
install(FILES bzlib.h DESTINATION include)
'@
    }
    Invoke-Quietly $cmake (@('-S', $source, '-B', $work, '-G', 'Ninja', '-DCMAKE_BUILD_TYPE=Release', "-DCMAKE_INSTALL_PREFIX=$prefix",
        "-DCMAKE_PREFIX_PATH=$prefix", '-DCMAKE_POLICY_DEFAULT_CMP0091=NEW', '-DCMAKE_MSVC_RUNTIME_LIBRARY=MultiThreaded',
        '-DBUILD_SHARED_LIBS=OFF') + $Options)
    Invoke-Quietly $cmake @('--build', $work, '--target', 'install')
}

# The folder of a JDK, unpacked.
function Get-Jdk([string]$Architecture) {
    $url, $sha256 = $jdks[$Architecture]
    $folder = Join-Path $build "jdk\$sha256"
    if (-not (Test-Path $folder)) {
        # Another name until it is whole. Two runs may need the same one.
        $partial = "$folder.$PID.partial"
        New-Item -ItemType Directory -Force $partial | Out-Null
        Invoke-Quietly "$env:SystemRoot\System32\tar.exe" @('-xf', (Get-Source $url $sha256), '-C', $partial, '--strip-components', '1')
        try { Move-Item $partial $folder }
        catch {
            Remove-Item $partial -Recurse -Force
            if (-not (Test-Path $folder)) { throw }
        }
    }
    $folder
}

# Java without its tools, as in macos/prepare.sh: only java.exe is used.
function Build-Java([string]$Architecture) {
    $output = Join-Path $build "java\$Architecture"
    $own = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } else { 'x64' }
    Remove-Item $output -Recurse -Force -ErrorAction Ignore
    New-Item -ItemType Directory -Force (Split-Path $output) | Out-Null
    Invoke-Quietly (Join-Path (Get-Jdk $own) 'bin\jlink.exe') @('--module-path', (Join-Path (Get-Jdk $Architecture) 'jmods'), '--add-modules', 'ALL-MODULE-PATH',
        '--strip-debug', '--no-man-pages', '--no-header-files', '--compress=zip-6', '--output', $output)
    Get-ChildItem (Join-Path $output 'bin') -Filter *.exe | Where-Object Name -ne 'java.exe' | Remove-Item
}

$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
$studio = if (Test-Path $vswhere) { & $vswhere -latest -version '[18,)' -products * -property installationPath }
if (-not $studio) { throw 'Visual Studio 2026 not found' }
$cmake = Join-Path $studio 'Common7\IDE\CommonExtensions\Microsoft\CMake\CMake\bin\cmake.exe'
$ninja = Join-Path $studio 'Common7\IDE\CommonExtensions\Microsoft\CMake\Ninja'
if (-not (Test-Path $cmake)) { throw 'Visual Studio is missing "C++ CMake tools for Windows"' }

# The environment of the compiler for a processor. Ninja takes it from there, and is several times
# faster than MSBuild in the hundreds of small checks of libarchive.
function Use-Compiler([string]$Architecture) {
    $tools = if ($Architecture -eq 'arm64') { 'x64_arm64' } else { 'x64' }
    $variables = cmd /d /c "`"$studio\VC\Auxiliary\Build\vcvarsall.bat`" $tools >nul && set"
    if ($LASTEXITCODE) { throw "Visual Studio is missing the C++ tools for $Architecture" }
    foreach ($line in $variables) {
        $name, $value = $line -split '=', 2
        if ($name) { Set-Item -LiteralPath "env:$name" $value }
    }
    $env:Path = "$ninja;$env:Path"
}

# vcvarsall.bat looks for vswhere in the PATH.
$path = "$(Split-Path $vswhere);$env:Path"
# What was built by this same script is not built again.
$version = (Get-FileHash $PSCommandPath -Algorithm SHA256).Hash
foreach ($arch in $Architecture) {
    $stamp = Join-Path $build "libraries\$arch\version"
    if ((Get-Content $stamp -ErrorAction Ignore) -eq $version) { continue }
    $env:Path = $path
    Use-Compiler $arch
    Write-Host "${arch}: zlib, bzip2, xz and libarchive"
    Remove-Item (Join-Path $build "libraries\$arch") -Recurse -Force -ErrorAction Ignore
    Build-Library zlib $arch @('-DZLIB_BUILD_SHARED=OFF', '-DZLIB_BUILD_TESTING=OFF')
    Build-Library bzip2 $arch @()
    # Only what reads: no programs, no compressors.
    Build-Library xz $arch @('-DXZ_TOOL_XZ=OFF', '-DXZ_TOOL_XZDEC=OFF', '-DXZ_TOOL_LZMADEC=OFF', '-DXZ_TOOL_LZMAINFO=OFF',
        '-DXZ_NLS=OFF', '-DXZ_DOC=OFF', '-DBUILD_TESTING=OFF')
    # Without the other formats, encryption, or the libraries for them.
    $off = 'OPENSSL', 'LIBB2', 'LZ4', 'ZSTD', 'LIBXML2', 'EXPAT', 'WIN32_XMLLITE', 'BSDXML', 'PCREPOSIX', 'PCRE2POSIX', 'CNG',
        'ICONV', 'ACL', 'XATTR', 'TAR', 'CPIO', 'CAT', 'UNZIP', 'TEST'
    # CMake does not know this name of the zlib, and libarchive would go on without it.
    $zlib = (Join-Path $build "libraries\$arch").Replace('\', '/')
    Build-Library libarchive $arch (@('-DMSVC_USE_STATIC_CRT=ON', "-DZLIB_LIBRARY=$zlib/lib/libzs.lib", "-DZLIB_INCLUDE_DIR=$zlib/include") + ($off | ForEach-Object { "-DENABLE_$_=OFF" }))
    Remove-Item (Join-Path $build "work\$arch") -Recurse -Force -ErrorAction Ignore
    Write-Host "${arch}: Java"
    Build-Java $arch
    Set-Content $stamp $version
}

Write-Host 'test files'
$python = Get-Command py, python3, python -All -ErrorAction Ignore |
    Where-Object { & $_ -c 'import sys; sys.exit(sys.version_info < (3, 11))' 2>$null; $LASTEXITCODE -eq 0 } | Select-Object -First 1
if (-not $python) { throw 'Python 3.11 or later not found' }
Invoke-Quietly $python.Source @('-B', (Join-Path $PSScriptRoot 'Traco.Tests\make_corpus.py'), (Join-Path $build 'corpus'))
