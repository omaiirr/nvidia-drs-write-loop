#Requires -Version 5.1
<#
.SYNOPSIS
    Fix the NVIDIA DRS database write loop by resetting nvdrsdb0.bin / nvdrsdb1.bin.

.DESCRIPTION
    Stops the NVIDIA container/display services and background apps, backs up the
    DRS settings database, removes it so the driver rebuilds a clean copy, then
    restarts the services and measures nvcontainer.exe write activity again.

    A reboot is recommended so the per-user NVIDIA container rebuilds the database
    from scratch.

.PARAMETER BackupRoot
    Parent folder for timestamped backups.
    Default: C:\ProgramData\NVIDIA-Drs-Backup

.PARAMETER Restore
    Restore the DRS database from a previous backup instead of resetting it.

.PARAMETER RestoreFrom
    Specific backup folder to restore from (used with -Restore).
    Defaults to the newest folder under BackupRoot.

.PARAMETER Force
    Skip the confirmation prompt (for unattended use).

.PARAMETER Reboot
    Reboot automatically 15 seconds after a successful fix.

.PARAMETER VerifySeconds
    Seconds to sample nvcontainer write activity after restarting services.
    Default: 15.

.EXAMPLE
    .\Fix-NvidiaDrsWriteLoop.ps1

.EXAMPLE
    .\Fix-NvidiaDrsWriteLoop.ps1 -Force -Reboot

.EXAMPLE
    .\Fix-NvidiaDrsWriteLoop.ps1 -Restore -RestoreFrom 'C:\ProgramData\NVIDIA-Drs-Backup\20261207-153000'

.NOTES
    Part of the nvidia-drs-write-loop project.
    Developed against Windows 11 26200, NVIDIA driver 582.78, NVIDIA App 11.0.5.420.
#>
[CmdletBinding()]
param(
    [string]$BackupRoot = (Join-Path $env:ProgramData 'NVIDIA-Drs-Backup'),
    [switch]$Restore,
    [string]$RestoreFrom,
    [switch]$Force,
    [switch]$Reboot,
    [ValidateRange(5, 120)][int]$VerifySeconds = 15
)

$ErrorActionPreference = 'SilentlyContinue'
$ProgressPreference = 'SilentlyContinue'

$DrsPath         = Join-Path $env:ProgramData 'NVIDIA Corporation\Drs'
$DrsFiles        = @('nvdrsdb0.bin', 'nvdrsdb1.bin', 'nvdrssel.bin')
$NvServices      = @('NVDisplay.ContainerLocalSystem', 'NvContainerLocalSystem', 'NvTelemetryContainer')
$NvProcessNames  = @('nvcontainer', 'NVDisplay.Container', 'NVIDIA App', 'NVIDIA Overlay')
$Stamp           = Get-Date -Format 'yyyyMMdd-HHmmss'

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

function Write-Step {
    param([string]$Text)
    Write-Host ''
    Write-Host ('>>> ' + $Text) -ForegroundColor Cyan
}

function Test-Admin {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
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

function Measure-NvWriteMBps {
    param([int]$Seconds = 10)

    $sum = 0.0
    $count = 0

    for ($i = 0; $i -lt $Seconds; $i++) {
        $procs = Get-CimInstance -ClassName Win32_PerfFormattedData_PerfProc_Process `
            -Filter "Name LIKE 'nvcontainer%'" -ErrorAction SilentlyContinue

        foreach ($p in @($procs)) {
            $sum += [double]$p.IOWriteBytesPersec
            $count++
        }
        Start-Sleep -Seconds 1
    }

    if ($count -eq 0) { return $null }
    return [math]::Round(($sum / $count) / 1MB, 2)
}

function Stop-NvStack {
    foreach ($name in $NvServices) {
        $svc = Get-Service -Name $name -ErrorAction SilentlyContinue
        if ($svc -and $svc.Status -ne 'Stopped') {
            Write-Host ("  Stopping service: {0}" -f $name)
            Stop-Service -Name $name -Force -ErrorAction SilentlyContinue
        }
    }

    # Wait up to 20 seconds for the services to stop.
    $deadline = (Get-Date).AddSeconds(20)
    while ((Get-Date) -lt $deadline) {
        $alive = @(Get-Service -Name $NvServices -ErrorAction SilentlyContinue |
            Where-Object { $_.Status -ne 'Stopped' })
        if ($alive.Count -eq 0) { break }
        Start-Sleep -Milliseconds 500
    }

    # User-session containers and the App/Overlay can also hold the DB open.
    for ($i = 0; $i -lt 3; $i++) {
        $procs = @(Get-Process -Name $NvProcessNames -ErrorAction SilentlyContinue)
        if ($procs.Count -eq 0) { break }
        foreach ($p in $procs) {
            Write-Host ("  Stopping process: {0} (PID {1})" -f $p.Name, $p.Id)
            Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
        }
        Start-Sleep -Seconds 1
    }
}

function Start-NvStack {
    foreach ($name in @('NVDisplay.ContainerLocalSystem', 'NvContainerLocalSystem')) {
        $svc = Get-Service -Name $name -ErrorAction SilentlyContinue
        if ($svc -and $svc.Status -ne 'Running') {
            Write-Host ("  Starting service: {0}" -f $name)
            Start-Service -Name $name -ErrorAction SilentlyContinue
        }
    }
    Start-Sleep -Seconds 5
}

function New-DrsBackup {
    param(
        [string]$Root,
        [string]$Stamp
    )

    $dir = Join-Path $Root $Stamp
    New-Item -ItemType Directory -Path $dir -Force | Out-Null

    $copied = @()
    foreach ($file in $DrsFiles) {
        $src = Join-Path $DrsPath $file
        if (Test-Path -LiteralPath $src) {
            try {
                Copy-Item -LiteralPath $src -Destination (Join-Path $dir $file) -Force -ErrorAction Stop
                $copied += $file
            } catch {
                Write-Host ("  WARNING: could not back up {0}: {1}" -f $file, $_.Exception.Message) -ForegroundColor Yellow
            }
        }
    }

    $manifest = @(
        'NVIDIA DRS database backup'
        ('Created:  ' + (Get-Date -Format o))
        ('Computer: ' + $env:COMPUTERNAME)
        ('User:     ' + $env:USERNAME)
        ('Source:   ' + $DrsPath)
        ('Files:    ' + ($copied -join ', '))
        ''
        'NVIDIA software:'
    )
    $manifest += Get-NvidiaVersionStrings
    $manifest | Set-Content -Path (Join-Path $dir 'manifest.txt') -Encoding UTF8

    return [pscustomobject]@{
        Directory = $dir
        Files     = $copied
    }
}

function Resolve-RestoreSource {
    param([string]$Path)

    if (-not $Path) {
        $latest = Get-ChildItem -Path $BackupRoot -Directory -ErrorAction SilentlyContinue |
            Sort-Object Name -Descending |
            Select-Object -First 1
        if (-not $latest) { throw "No backups found under $BackupRoot. Use -RestoreFrom." }
        $Path = $latest.FullName
    }

    if (-not (Test-Path -LiteralPath $Path)) {
        throw "Backup folder not found: $Path"
    }

    $candidates = @($Path, (Join-Path $Path 'removed'))
    foreach ($candidate in $candidates) {
        if (Get-ChildItem -LiteralPath $candidate -Filter 'nvdrsdb*.bin' -ErrorAction SilentlyContinue) {
            return $candidate
        }
    }

    return $Path
}

# ---------------------------------------------------------------------------
# Elevation
# ---------------------------------------------------------------------------

if (-not (Test-Admin)) {
    Write-Host 'This script must run as Administrator.' -ForegroundColor Yellow

    if (-not $Force) {
        $answer = Read-Host 'Relaunch elevated now? [y/N]'
        if ($answer -match '^(y|yes)$') {
            $argList = @(
                '-NoProfile'
                '-ExecutionPolicy', 'Bypass'
                '-File', ('"' + $PSCommandPath + '"')
            )
            if ($Restore)    { $argList += '-Restore' }
            if ($RestoreFrom){ $argList += @('-RestoreFrom', ('"' + $RestoreFrom + '"')) }
            if ($Force)      { $argList += '-Force' }
            if ($Reboot)     { $argList += '-Reboot' }
            if ($VerifySeconds -ne 15) { $argList += @('-VerifySeconds', $VerifySeconds) }
            if ($BackupRoot -ne (Join-Path $env:ProgramData 'NVIDIA-Drs-Backup')) {
                $argList += @('-BackupRoot', ('"' + $BackupRoot + '"'))
            }

            Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList $argList
            Write-Host 'An elevated window should open. Follow the prompts there.'
        }
    }

    exit 1
}

# ---------------------------------------------------------------------------
# Banner
# ---------------------------------------------------------------------------

Write-Host ''
Write-Host 'NVIDIA DRS write-loop fix' -ForegroundColor Green
Write-Host ("  DRS path:    {0}" -f $DrsPath)
Write-Host ("  Backup root: {0}" -f $BackupRoot)

$versions = Get-NvidiaVersionStrings
if ($versions.Count -gt 0) {
    Write-Host '  Detected software:'
    $versions | ForEach-Object { Write-Host ('    ' + $_) }
}

if (-not (Test-Path -LiteralPath $DrsPath)) {
    Write-Host ("DRS folder not found: {0}" -f $DrsPath) -ForegroundColor Red
    Write-Host 'This does not look like a system with the NVIDIA driver installed.'
    exit 1
}

# ---------------------------------------------------------------------------
# Restore mode
# ---------------------------------------------------------------------------

if ($Restore) {
    $source = Resolve-RestoreSource -Path $RestoreFrom

    Write-Step ("Restoring DRS database from: {0}" -f $source)

    $available = @(Get-ChildItem -LiteralPath $source -File -ErrorAction SilentlyContinue |
        Where-Object { $DrsFiles -contains $_.Name })

    if ($available.Count -eq 0) {
        Write-Host 'No DRS database files were found in that backup.' -ForegroundColor Red
        exit 1
    }

    if (-not $Force) {
        Write-Host ''
        Write-Host 'This will overwrite the current DRS database with the backup.' -ForegroundColor Yellow
        $answer = Read-Host 'Continue? [y/N]'
        if ($answer -notmatch '^(y|yes)$') {
            Write-Host 'Aborted.'
            exit 0
        }
    }

    Write-Step 'Stopping NVIDIA services and processes'
    Stop-NvStack

    Write-Step 'Copying files back'
    foreach ($file in $DrsFiles) {
        $src = Join-Path $source $file
        if (Test-Path -LiteralPath $src) {
            try {
                Copy-Item -LiteralPath $src -Destination (Join-Path $DrsPath $file) -Force -ErrorAction Stop
                Write-Host ("  Restored: {0}" -f $file)
            } catch {
                Write-Host ("  FAILED to restore {0}: {1}" -f $file, $_.Exception.Message) -ForegroundColor Red
            }
        }
    }

    Write-Step 'Restarting NVIDIA services'
    Start-NvStack

    Write-Host ''
    Write-Host 'Restore complete. Reboot to load the restored database cleanly.' -ForegroundColor Green
    exit 0
}

# ---------------------------------------------------------------------------
# Baseline measurement
# ---------------------------------------------------------------------------

Write-Step 'Measuring current nvcontainer write rate (10 seconds)'
$before = Measure-NvWriteMBps -Seconds 10

if ($null -eq $before) {
    Write-Host '  nvcontainer is not running right now.'
} else {
    Write-Host ("  Current nvcontainer write rate: {0} MB/s" -f $before)
}

# ---------------------------------------------------------------------------
# Confirmation
# ---------------------------------------------------------------------------

if (-not $Force) {
    Write-Host ''
    Write-Host 'This will:' -ForegroundColor Yellow
    Write-Host '  1. Stop the NVIDIA container/display services and background apps'
    Write-Host '  2. Back up nvdrsdb0.bin, nvdrsdb1.bin and nvdrssel.bin'
    Write-Host '  3. Remove them so the driver rebuilds a clean settings database'
    Write-Host '  4. Restart the NVIDIA services'
    Write-Host ''
    Write-Host 'Per-application NVIDIA 3D profiles and custom display settings will reset.' -ForegroundColor Yellow
    Write-Host ('A copy of the old database is kept in: {0}' -f $BackupRoot)
    Write-Host ''

    $answer = Read-Host 'Continue? [y/N]'
    if ($answer -notmatch '^(y|yes)$') {
        Write-Host 'Aborted. Nothing was changed.'
        exit 0
    }
}

# ---------------------------------------------------------------------------
# Stop, back up, quarantine, restart
# ---------------------------------------------------------------------------

Write-Step 'Stopping NVIDIA services and processes'
Stop-NvStack

Write-Step 'Backing up DRS database'
$backup = New-DrsBackup -Root $BackupRoot -Stamp $Stamp

if ($backup.Files.Count -eq 0) {
    Write-Host 'No DRS database files were found to back up.' -ForegroundColor Red
    Write-Host 'Restarting the NVIDIA services; nothing was changed.'
    Start-NvStack
    exit 1
}

Write-Host ("  Backup folder: {0}" -f $backup.Directory)
Write-Host ("  Files: {0}" -f ($backup.Files -join ', '))

Write-Step 'Removing DRS database files'
$quarantine = Join-Path $backup.Directory 'removed'
New-Item -ItemType Directory -Path $quarantine -Force | Out-Null

$deferred = @()

foreach ($file in $DrsFiles) {
    $src = Join-Path $DrsPath $file

    if (-not (Test-Path -LiteralPath $src)) {
        Write-Host ("  Not present: {0}" -f $file)
        continue
    }

    try {
        Move-Item -LiteralPath $src -Destination (Join-Path $quarantine $file) -Force -ErrorAction Stop
        Write-Host ("  Moved out of the way: {0}" -f $file)
        continue
    } catch {
        # Fall through to rename / delayed delete.
    }

    try {
        $newName = $file + '.old-' + $Stamp
        Rename-Item -LiteralPath $src -NewName $newName -Force -ErrorAction Stop
        Write-Host ("  Locked; renamed: {0} -> {1}" -f $file, $newName)
        continue
    } catch {
        # Fall through to delayed delete.
    }

    # Last resort: delete on next reboot via PendingFileRenameOperations.
    if (-not ('Win32.NativeMethods' -as [type])) {
        Add-Type -Namespace Win32 -Name NativeMethods -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError=true, CharSet=System.Runtime.InteropServices.CharSet.Unicode)]
public static extern bool MoveFileEx(string lpExistingFileName, string lpNewFileName, int dwFlags);
'@ -ErrorAction SilentlyContinue
    }

    if ('Win32.NativeMethods' -as [type]) {
        [void][Win32.NativeMethods]::MoveFileEx($src, $null, 4)
        $deferred += $file
        Write-Host ("  Locked; scheduled for deletion on reboot: {0}" -f $file) -ForegroundColor Yellow
    } else {
        Write-Host ("  Could not remove {0}. Reboot into Safe Mode and delete it manually." -f $file) -ForegroundColor Red
    }
}

Write-Step 'Restarting NVIDIA services'
Start-NvStack

# ---------------------------------------------------------------------------
# Verify
# ---------------------------------------------------------------------------

Write-Step ("Verifying for {0} seconds" -f $VerifySeconds)
Start-Sleep -Seconds 5

$after = Measure-NvWriteMBps -Seconds $VerifySeconds

if ($null -eq $after) {
    Write-Host '  No user-session nvcontainer is running yet.'
    Write-Host '  Reboot, then run Diagnose-NvidiaDrsWriteLoop.ps1 to verify.'
} else {
    Write-Host ("  nvcontainer write rate now: {0} MB/s" -f $after)

    if ($after -le 0.2) {
        Write-Host '  Result: writes are near idle. Likely fixed.' -ForegroundColor Green
    } elseif ($null -ne $before -and $before -gt 0 -and $after -lt ($before * 0.2)) {
        Write-Host '  Result: writes dropped sharply. Likely fixed.' -ForegroundColor Green
    } else {
        Write-Host '  Result: still writing heavily.' -ForegroundColor Yellow
        Write-Host '  Reboot and re-check. If it persists, do a driver-only clean install with DDU.'
        Write-Host '  See the README section "If the loop comes back".'
    }
}

Write-Host ''
Write-Host 'DRS folder now:'
Get-ChildItem -LiteralPath $DrsPath -Force -ErrorAction SilentlyContinue |
    Select-Object Name, Length, LastWriteTime |
    Sort-Object Name |
    Format-Table -AutoSize |
    Out-Host

if ($deferred.Count -gt 0) {
    Write-Host ''
    Write-Host ('Locked files scheduled for deletion on reboot: ' + ($deferred -join ', ')) -ForegroundColor Yellow
}

# ---------------------------------------------------------------------------
# Reboot
# ---------------------------------------------------------------------------

if ($Reboot) {
    Write-Host ''
    Write-Host 'Rebooting in 15 seconds. Press Ctrl+C to cancel.' -ForegroundColor Yellow
    shutdown.exe /r /t 15 /c "NVIDIA DRS write-loop fix applied" | Out-Null
} else {
    Write-Host ''
    Write-Host 'Recommended: reboot now so the per-user NVIDIA container rebuilds the database.' -ForegroundColor Yellow
    Write-Host 'After reboot, run: .\Diagnose-NvidiaDrsWriteLoop.ps1'
    Write-Host ''
    Write-Host 'If the writes return, see the README for the driver-only (DDU) fix.'
}
