#Requires -Version 5.1
<#
.SYNOPSIS
    Diagnose the NVIDIA DRS database write loop (nvcontainer.exe / nvdrsdb*.bin).

.DESCRIPTION
    Samples per-process and per-physical-disk write rates, inspects the NVIDIA
    DRS settings database, and prints a verdict.

    Run as Administrator to include SMART / SSD wear data. The script also works
    without elevation, but SMART counters are usually blocked for non-admins.

.PARAMETER Seconds
    Sampling window in seconds. Default: 20.

.PARAMETER Top
    Number of processes / disks to show. Default: 15.

.PARAMETER ExportCsv
    Optional path to export the per-process write statistics as CSV.

.EXAMPLE
    .\Diagnose-NvidiaDrsWriteLoop.ps1

.EXAMPLE
    .\Diagnose-NvidiaDrsWriteLoop.ps1 -Seconds 60 -ExportCsv .\nvidia-writes.csv

.NOTES
    Part of the nvidia-drs-write-loop project.
#>
[CmdletBinding()]
param(
    [ValidateRange(5, 600)][int]$Seconds = 20,
    [ValidateRange(1, 100)][int]$Top = 15,
    [string]$ExportCsv
)

$ErrorActionPreference = 'SilentlyContinue'
$ProgressPreference = 'SilentlyContinue'

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

function Write-Section {
    param([string]$Text)
    Write-Host ''
    Write-Host ('=== ' + $Text + ' ===') -ForegroundColor Cyan
}

function Write-Item {
    param([string]$Key, $Value)
    Write-Host (('{0,-34} {1}' -f ($Key + ':'), $Value))
}

function Test-Admin {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-AvgMBps {
    param($Sum, $Count)
    if ($Count -gt 0) {
        return [math]::Round(([double]$Sum / [double]$Count) / 1MB, 2)
    }
    return 0
}

function Get-NvidiaVersionStrings {
    $keys = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )
    $items = Get-ItemProperty -Path $keys -ErrorAction SilentlyContinue |
        Where-Object { $_.DisplayName -match '^NVIDIA (Graphics Driver|App)' } |
        Sort-Object DisplayName -Unique

    if (-not $items) { return @() }
    return @($items | ForEach-Object {
        if ($_.DisplayName -match [regex]::Escape([string]$_.DisplayVersion)) {
            $_.DisplayName
        } else {
            '{0} {1}' -f $_.DisplayName, $_.DisplayVersion
        }
    })
}

# ---------------------------------------------------------------------------
# Header
# ---------------------------------------------------------------------------

$isAdmin   = Test-Admin
$os        = Get-CimInstance Win32_OperatingSystem
$bootTime  = $os.LastBootUpTime
$uptime    = (Get-Date) - $bootTime
$uptimeHrs = [math]::Max($uptime.TotalHours, 0.01)
$drsPath   = Join-Path $env:ProgramData 'NVIDIA Corporation\Drs'

Write-Host ''
Write-Host 'NVIDIA DRS write-loop diagnostic' -ForegroundColor Green
Write-Item 'Timestamp'  (Get-Date)
Write-Item 'Computer'   $env:COMPUTERNAME
Write-Item 'Windows'    ($os.Caption + ' ' + $os.Version)
Write-Item 'Uptime'     ('{0}h {1}m' -f [math]::Floor($uptime.TotalHours), $uptime.Minutes)
Write-Item 'Elevated'   $isAdmin

# ---------------------------------------------------------------------------
# NVIDIA software
# ---------------------------------------------------------------------------

Write-Section 'NVIDIA software'

$nvVersions = Get-NvidiaVersionStrings
if ($nvVersions.Count -gt 0) {
    $nvVersions | ForEach-Object { Write-Host ('  ' + $_) }
} else {
    Write-Host '  No NVIDIA uninstall entries found in the registry.'
}

$nvProcesses = Get-Process -Name 'nvcontainer','NVDisplay.Container','NVIDIA App','NVIDIA Overlay' -ErrorAction SilentlyContinue
if ($nvProcesses) {
    Write-Host ''
    Write-Host '  Running NVIDIA processes:'
    $nvProcesses |
        Select-Object Name, Id, @{n='RAM_MB';e={[math]::Round($_.WorkingSet64 / 1MB, 1)}}, StartTime |
        Sort-Object Name |
        Format-Table -AutoSize |
        Out-Host
} else {
    Write-Host '  No NVIDIA container / display processes are running.'
}

# ---------------------------------------------------------------------------
# DRS database
# ---------------------------------------------------------------------------

Write-Section 'NVIDIA DRS database'
Write-Host ("  Path: {0}" -f $drsPath)

if (Test-Path -LiteralPath $drsPath) {
    Get-ChildItem -LiteralPath $drsPath -Force |
        Select-Object Name, Length, LastWriteTime, CreationTime |
        Sort-Object Name |
        Format-Table -AutoSize |
        Out-Host

    Write-Host '  Note: Windows updates LastWriteTime lazily for memory-mapped files,'
    Write-Host '  so timestamps alone are not proof. The write-rate counters below are.'
} else {
    Write-Host '  Folder not found.' -ForegroundColor Yellow
}

# ---------------------------------------------------------------------------
# Sampling
# ---------------------------------------------------------------------------

Write-Section ("Sampling write activity for {0} seconds" -f $Seconds)
Write-Host '  (do not close this window; this takes a moment)' -ForegroundColor DarkGray

$procAcc = @{}
$diskAcc = @{}

for ($i = 0; $i -lt $Seconds; $i++) {
    $procs = Get-CimInstance Win32_PerfFormattedData_PerfProc_Process -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -and $_.Name -notmatch '^_Total$|^Idle$' }

    foreach ($p in $procs) {
        $key = '{0}|{1}' -f $p.IDProcess, $p.Name
        if (-not $procAcc.ContainsKey($key)) {
            $procAcc[$key] = [pscustomobject]@{
                Name     = $p.Name
                PID      = [int]$p.IDProcess
                SumWrite = 0.0
                SumRead  = 0.0
                Count    = 0
            }
        }
        $procAcc[$key].SumWrite += [double]$p.IOWriteBytesPersec
        $procAcc[$key].SumRead  += [double]$p.IOReadBytesPersec
        $procAcc[$key].Count++
    }

    $disks = Get-CimInstance Win32_PerfFormattedData_PerfDisk_PhysicalDisk -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -and $_.Name -ne '_Total' }

    foreach ($d in $disks) {
        if (-not $diskAcc.ContainsKey($d.Name)) {
            $diskAcc[$d.Name] = [pscustomobject]@{
                Name     = $d.Name
                SumWrite = 0.0
                SumRead  = 0.0
                Count    = 0
            }
        }
        $diskAcc[$d.Name].SumWrite += [double]$d.DiskWriteBytesPersec
        $diskAcc[$d.Name].SumRead  += [double]$d.DiskReadBytesPersec
        $diskAcc[$d.Name].Count++
    }

    Start-Sleep -Seconds 1
}

$procStats = @($procAcc.Values | ForEach-Object {
    [pscustomobject]@{
        Name      = $_.Name
        PID       = $_.PID
        WriteMBps = Get-AvgMBps $_.SumWrite $_.Count
        ReadMBps  = Get-AvgMBps $_.SumRead  $_.Count
    }
} | Sort-Object WriteMBps -Descending)

$diskStats = @($diskAcc.Values | ForEach-Object {
    [pscustomobject]@{
        Disk      = $_.Name
        WriteMBps = Get-AvgMBps $_.SumWrite $_.Count
        ReadMBps  = Get-AvgMBps $_.SumRead  $_.Count
    }
} | Sort-Object WriteMBps -Descending)

Write-Section ("Top processes by write rate (MB/s, averaged over {0}s)" -f $Seconds)
$procStats | Select-Object -First $Top | Format-Table -AutoSize | Out-Host

Write-Section 'Physical disks by write rate (MB/s)'
$diskStats | Format-Table -AutoSize | Out-Host

# ---------------------------------------------------------------------------
# Cumulative writes since boot
# ---------------------------------------------------------------------------

Write-Section 'Top processes by total bytes written since boot'
Write-Host ("  Uptime: {0:N2} hours" -f $uptime.TotalHours)

$cumulative = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
    Where-Object { $_.WriteTransferCount -gt 1048576 } |
    ForEach-Object {
        $gb = [double]$_.WriteTransferCount / 1GB
        [pscustomobject]@{
            Name             = $_.Name
            PID              = $_.ProcessId
            WrittenGB        = [math]::Round($gb, 2)
            GBperHour        = [math]::Round($gb / $uptimeHrs, 3)
            ProjectedGBperDay = [math]::Round(($gb / $uptimeHrs) * 24, 1)
        }
    } | Sort-Object WrittenGB -Descending | Select-Object -First $Top)

$cumulative | Format-Table -AutoSize | Out-Host

# ---------------------------------------------------------------------------
# Volumes
# ---------------------------------------------------------------------------

Write-Section 'Volumes'
Get-Volume -ErrorAction SilentlyContinue |
    Where-Object { $_.DriveLetter } |
    Select-Object DriveLetter, FileSystemLabel, FileSystem,
        @{n='FreeGB';e={[math]::Round($_.SizeRemaining / 1GB, 1)}},
        @{n='TotalGB';e={[math]::Round($_.Size / 1GB, 1)}},
        @{n='FreePct';e={ if ($_.Size -gt 0) { [math]::Round(100 * $_.SizeRemaining / $_.Size, 1) } else { 0 } }} |
    Sort-Object DriveLetter |
    Format-Table -AutoSize |
    Out-Host

# ---------------------------------------------------------------------------
# SMART / wear
# ---------------------------------------------------------------------------

Write-Section 'SMART / SSD wear'
if (-not $isAdmin) {
    Write-Host '  Not elevated - SMART wear counters are usually blocked.' -ForegroundColor Yellow
    Write-Host '  Re-run this script as Administrator, or use CrystalDiskInfo:'
    Write-Host '  https://crystalmark.info/en/software/crystaldiskinfo/'
} else {
    $rows = @()
    foreach ($disk in (Get-PhysicalDisk -ErrorAction SilentlyContinue)) {
        try {
            $r = Get-StorageReliabilityCounter -PhysicalDisk $disk -ErrorAction Stop
            $rows += [pscustomobject]@{
                Disk           = $disk.FriendlyName
                Media          = $disk.MediaType
                WearPct        = $r.Wear
                PowerOnHours   = $r.PowerOnHours
                ReadErrors     = $r.ReadErrorsTotal
                WriteErrors    = $r.WriteErrorsTotal
                TemperatureC   = $r.Temperature
            }
        } catch {
            $rows += [pscustomobject]@{
                Disk           = $disk.FriendlyName
                Media          = $disk.MediaType
                WearPct        = 'n/a'
                PowerOnHours   = 'n/a'
                ReadErrors     = 'n/a'
                WriteErrors    = 'n/a'
                TemperatureC   = 'n/a'
            }
        }
    }
    $rows | Format-Table -AutoSize | Out-Host
}

# ---------------------------------------------------------------------------
# Verdict
# ---------------------------------------------------------------------------

$nvWriteMBps = 0.0
$nvSum = ($procStats | Where-Object { $_.Name -like 'nvcontainer*' } | Measure-Object WriteMBps -Sum).Sum
if ($null -ne $nvSum) { $nvWriteMBps = [double]$nvSum }

$nvCumGB = 0.0
$cumSum = ($cumulative | Where-Object { $_.Name -like 'nvcontainer*' } | Measure-Object WrittenGB -Sum).Sum
if ($null -ne $cumSum) { $nvCumGB = [double]$cumSum }

$drsExists = (Test-Path -LiteralPath $drsPath) -and
             ((Get-ChildItem -LiteralPath $drsPath -Filter 'nvdrsdb*.bin' -ErrorAction SilentlyContinue | Measure-Object).Count -gt 0)

Write-Section 'Verdict'
Write-Item 'nvcontainer write rate' ('{0} MB/s' -f [math]::Round($nvWriteMBps, 2))
Write-Item 'nvcontainer written since boot' ('{0} GB' -f [math]::Round($nvCumGB, 2))
Write-Item 'DRS database present' $drsExists

$likely = ($nvWriteMBps -ge 1.0) -or ($drsExists -and $nvCumGB -ge 5.0)
$possible = (-not $likely) -and (($nvWriteMBps -ge 0.2) -or ($nvCumGB -ge 2.0))

if ($likely) {
    Write-Host ''
    Write-Host '  LIKELY: NVIDIA DRS write loop detected.' -ForegroundColor Red
    Write-Host '  nvcontainer.exe is continuously rewriting the driver settings database.'
    Write-Host ''
    Write-Host '  Next step:'
    Write-Host '    1. Run Fix-NvidiaDrsWriteLoop.ps1 as Administrator.'
    Write-Host '    2. Reboot.'
    Write-Host '    3. Run this diagnostic again to confirm the writes are gone.'
    Write-Host ''
    Write-Host '  If the loop returns, do a driver-only clean install with DDU (see README).'
} elseif ($possible) {
    Write-Host ''
    Write-Host '  POSSIBLE: nvcontainer is writing more than expected, but the 20s sample' -ForegroundColor Yellow
    Write-Host '  was not high enough to be conclusive. Run again with -Seconds 60.'
} else {
    Write-Host ''
    Write-Host '  Not detected: nvcontainer is not writing heavily right now.' -ForegroundColor Green
    Write-Host '  If you suspect an intermittent loop, run with -Seconds 120 and check Resource Monitor.'
}

if ($ExportCsv) {
    try {
        $procStats | Export-Csv -Path $ExportCsv -NoTypeInformation -Encoding UTF8
        Write-Host ''
        Write-Host ("Exported process stats to: {0}" -f $ExportCsv) -ForegroundColor Green
    } catch {
        Write-Host ("Could not export CSV: {0}" -f $_.Exception.Message) -ForegroundColor Yellow
    }
}
