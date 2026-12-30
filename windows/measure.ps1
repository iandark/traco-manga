<#
.SYNOPSIS
Measures the app: time to the window and to the first page, memory of all its processes, processor use while
still, and late frames while a book scrolls. Opens windows; do not use the computer meanwhile.

.PARAMETER Program
Traco.exe, published.
.PARAMETER Cores
Processors that the app may use, to come close to a modest computer. 0: all.
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Program, [string]$File, [int]$Runs = 5, [int]$Cores = 0, [switch]$Scroll)
$ErrorActionPreference = 'Stop'
$log = [IO.Path]::GetTempFileName()
# Not the preferences of who uses the computer.
$data = Join-Path ([IO.Path]::GetTempPath()) "traco-measure-$PID"

function Get-Family([int]$Id) {
    @(Get-Process -Id $Id -ErrorAction Ignore) + @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$Id" |
        ForEach-Object { Get-Process -Id $_.ProcessId -ErrorAction Ignore })
}

function Start-App {
    Clear-Content $log
    $arguments = @{ FilePath = $Program; PassThru = $true }
    if ($File) { $arguments.ArgumentList = "`"$File`"" }
    $app = Start-Process @arguments
    if ($Cores) { $app.ProcessorAffinity = [IntPtr]((1 -shl $Cores) - 1) }
    $app
}

function Wait-Log([string]$Pattern, [int]$Seconds) {
    $end = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $end) {
        $line = Select-String $Pattern $log | Select-Object -First 1
        if ($line) { return $line.Line }
        Start-Sleep -Milliseconds 50
    }
    throw "'$Pattern' did not come: $(Get-Content $log -Raw)"
}

function Stop-App($App) {
    $null = $App.CloseMainWindow()
    if (-not $App.WaitForExit(5000)) { $App.Kill(); 'did not close by itself' }
}

$env:TRACO_MEASURE = $log
$env:TRACO_DATA = $data
try {
    $last = if ($File) { '^\d+ page$' } else { '^\d+ window$' }
    $times = foreach ($run in 1..$Runs) {
        $app = Start-App
        $null = Wait-Log $last 30
        [pscustomobject]@{
            Window = [int]((Wait-Log '^\d+ window$' 1) -split ' ')[0]
            Page   = if ($File) { [int]((Wait-Log '^\d+ page$' 1) -split ' ')[0] }
        }
        Stop-App $app
    }
    foreach ($name in 'Window', 'Page') {
        $values = @($times.$name | Where-Object { $null -ne $_ } | Sort-Object)
        if ($values) { "{0}: median {1} ms ({2})" -f $name.ToLower(), $values[[math]::Floor($values.Count / 2)], ($times.$name -join ', ') }
    }

    if ($Scroll) { $env:TRACO_MEASURE_SCROLL = 1 }
    # Each measurement starts at the first page.
    Remove-Item $data -Recurse -ErrorAction Ignore
    $app = Start-App
    $null = Wait-Log $last 30
    if ($Scroll) { Wait-Log 'scroll' 40 }
    Start-Sleep 3
    $family = Get-Family $app.Id
    $before = ($family | Measure-Object { $_.TotalProcessorTime.TotalMilliseconds } -Sum).Sum
    Start-Sleep 5
    $family.Refresh()
    'processor while still: {0:n2}%' -f ((($family | Measure-Object { $_.TotalProcessorTime.TotalMilliseconds } -Sum).Sum - $before) / 50)
    foreach ($process in $family) {
        '{0}: private {1:n0} MB (peak {2:n0}), working set {3:n0} MB (peak {4:n0})' -f $process.Name, ($process.PrivateMemorySize64 / 1MB),
            ($process.PeakPagedMemorySize64 / 1MB), ($process.WorkingSet64 / 1MB), ($process.PeakWorkingSet64 / 1MB)
    }
    # The names of the counters are in the language of Windows; those of the classes are not.
    $card = Get-CimInstance Win32_PerfFormattedData_GPUPerformanceCounters_GPUProcessMemory -Filter "Name LIKE 'pid_$($app.Id)_%'"
    'graphics card: {0:n0} MB of its own, {1:n0} MB of the computer' -f (($card | Measure-Object DedicatedUsage -Sum).Sum / 1MB),
        (($card | Measure-Object SharedUsage -Sum).Sum / 1MB)
    Stop-App $app
}
finally {
    Remove-Item env:TRACO_MEASURE, env:TRACO_MEASURE_SCROLL, env:TRACO_DATA -ErrorAction Ignore
    Remove-Item $log, $data -Recurse -ErrorAction Ignore
}
