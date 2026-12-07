#Requires -Version 5.1
<#
.SYNOPSIS
    Find which processes are writing to your disks right now.

.DESCRIPTION
    A vendor-neutral companion to the NVIDIA DRS diagnostic. Samples per-process,
    per-physical-disk and per-volume write rates, then prints the top writers and
    cumulative bytes written since boot.

    Use this for any suspected write amplification / "SSD is being hammered" case:
    NVIDIA, AMD, Discord, Chrome, backups, telemetry, logging, etc.

.PARAMETER Seconds
    Sampling window in seconds. Default: 15.

.PARAMETER Top
    Number of rows to show per table. Default: 15.

.PARAMETER ThresholdMBps
    Highlight processes at or above this average write rate. Default: 1 MB/s.

.PARAMETER ExportCsv
    Optional folder or file path for CSV output. If a folder is given, a stamped
    filename is created inside it.

.EXAMPLE
    .\Measure-DiskWriters.ps1

.EXAMPLE
    .\Measure-DiskWriters.ps1 -Seconds 60 -ThresholdMBps 0.5 -ExportCsv .\reports

.NOTES
    Part of the nvidia-drs-write-loop project.
#>
[CmdletBinding()]
param(
    [ValidateRange(5, 900)][int]$Seconds = 15,
    [ValidateRange(1, 100)][int]$Top = 15,
    [ValidateRange(0.01, 1024)][double]$ThresholdMBps = 1.0,
    [string]$ExportCsv
)

$ErrorActionPreference = 'SilentlyContinue'
$ProgressPreference = 'SilentlyContinue'

function Write-Section {
    param([string]$Text)
    Write-Host ''
    Write-Host ('=== ' + $Text + ' ===') -ForegroundColor Cyan
}

function Get-AvgMBps {
    param($Sum, $Count)
    if ($Count -gt 0) {
        return [math]::Round(([double]$Sum / [double]$Count) / 1MB, 2)
    }
    return 0
}

$os        = Get-CimInstance Win32_OperatingSystem
$uptime    = (Get-Date) - $os.LastBootUpTime
$uptimeHrs = [math]::Max($uptime.TotalHours, 0.01)

Write-Host ''
Write-Host 'Disk write investigator' -ForegroundColor Green
Write-Host ("  {0}  |  uptime {1:N1}h  |  sampling {2}s" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $uptime.TotalHours, $Seconds)

# ---------------------------------------------------------------------------
# Sample
# ---------------------------------------------------------------------------

$procAcc = @{}
$diskAcc = @{}
$volAcc  = @{}

for ($i = 0; $i -lt $Seconds; $i++) {
    $procs = Get-CimInstance Win32_PerfFormattedData_PerfProc_Process -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -and $_.Name -notmatch '^_Total$|^Idle$' }

    foreach ($p in $procs) {
        $key = '{0}|{1}' -f $p.IDProcess, $p.Name
        if (-not $procAcc.ContainsKey($key)) {
            $procAcc[$key] = [pscustomobject]@{
                Name = $p.Name; PID = [int]$p.IDProcess
                SumWrite = 0.0; SumRead = 0.0; Count = 0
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
                Name = $d.Name; SumWrite = 0.0; SumRead = 0.0; Count = 0
            }
        }
        $diskAcc[$d.Name].SumWrite += [double]$d.DiskWriteBytesPersec
        $diskAcc[$d.Name].SumRead  += [double]$d.DiskReadBytesPersec
        $diskAcc[$d.Name].Count++
    }

    $vols = Get-CimInstance Win32_PerfFormattedData_PerfDisk_LogicalDisk -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -and $_.Name -ne '_Total' }

    foreach ($v in $vols) {
        if (-not $volAcc.ContainsKey($v.Name)) {
            $volAcc[$v.Name] = [pscustomobject]@{
                Name = $v.Name; SumWrite = 0.0; SumRead = 0.0; Count = 0
            }
        }
        $volAcc[$v.Name].SumWrite += [double]$v.DiskWriteBytesPersec
        $volAcc[$v.Name].SumRead  += [double]$v.DiskReadBytesPersec
        $volAcc[$v.Name].Count++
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

$volStats = @($volAcc.Values | ForEach-Object {
    [pscustomobject]@{
        Volume    = $_.Name
        WriteMBps = Get-AvgMBps $_.SumWrite $_.Count
        ReadMBps  = Get-AvgMBps $_.SumRead  $_.Count
    }
} | Sort-Object WriteMBps -Descending)

# ---------------------------------------------------------------------------
# Report
# ---------------------------------------------------------------------------

Write-Section 'Top processes by write rate'
$procStats | Select-Object -First $Top | Format-Table -AutoSize | Out-Host

Write-Section 'Physical disks by write rate'
$diskStats | Format-Table -AutoSize | Out-Host

Write-Section 'Volumes by write rate'
$volStats | Format-Table -AutoSize | Out-Host

Write-Section 'Cumulative writes since boot'
$cumulative = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
    Where-Object { $_.WriteTransferCount -gt 1048576 } |
    ForEach-Object {
        $gb = [double]$_.WriteTransferCount / 1GB
        [pscustomobject]@{
            Name              = $_.Name
            PID               = $_.ProcessId
            WrittenGB         = [math]::Round($gb, 2)
            GBperHour         = [math]::Round($gb / $uptimeHrs, 3)
            ProjectedGBperDay = [math]::Round(($gb / $uptimeHrs) * 24, 1)
        }
    } | Sort-Object WrittenGB -Descending | Select-Object -First $Top)

$cumulative | Format-Table -AutoSize | Out-Host

Write-Section 'Hot processes'
$hot = @($procStats | Where-Object { $_.WriteMBps -ge $ThresholdMBps })
if ($hot.Count -eq 0) {
    Write-Host ("  Nothing at or above {0} MB/s." -f $ThresholdMBps) -ForegroundColor Green
} else {
    $hot | Format-Table -AutoSize | Out-Host
    Write-Host ''
    Write-Host '  Investigate these with Resource Monitor (resmon) or Process Monitor.' -ForegroundColor Yellow
    Write-Host '  Resource Monitor: Disk tab -> sort by "Write (B/sec)".'
    Write-Host '  Process Monitor: filter Operation is WriteFile and Process Name is <name>.'
}

Write-Section 'Free space'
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
# CSV export
# ---------------------------------------------------------------------------

if ($ExportCsv) {
    try {
        $target = $ExportCsv
        if (Test-Path -LiteralPath $target -PathType Container) {
            $target = Join-Path $target ("disk-writers-{0}.csv" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
        } elseif (-not [System.IO.Path]::GetExtension($target)) {
            New-Item -ItemType Directory -Path $target -Force | Out-Null
            $target = Join-Path $target ("disk-writers-{0}.csv" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
        }

        $procStats | Export-Csv -Path $target -NoTypeInformation -Encoding UTF8
        Write-Host ("Exported: {0}" -f $target) -ForegroundColor Green
    } catch {
        Write-Host ("CSV export failed: {0}" -f $_.Exception.Message) -ForegroundColor Yellow
    }
}
