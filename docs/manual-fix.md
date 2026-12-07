# Manual fix (exact commands)

Use this if you prefer not to run [`Fix-NvidiaDrsWriteLoop.ps1`](../Fix-NvidiaDrsWriteLoop.ps1).
These commands reset NVIDIA's DRS settings database so the driver rebuilds a clean copy.

> **Run in an Administrator PowerShell.** The fix stops NVIDIA services, so the screen can flicker. Per-application NVIDIA 3D profiles and custom display and DRS settings will reset. The old database is copied to a backup folder first.

## 1. Stop NVIDIA and back up

```powershell
$drs    = 'C:\ProgramData\NVIDIA Corporation\Drs'
$stamp  = Get-Date -Format 'yyyyMMdd-HHmmss'
$backup = "C:\ProgramData\NVIDIA-Drs-Backup\$stamp"
New-Item -ItemType Directory -Path $backup -Force | Out-Null

# Stop the services
Stop-Service -Name 'NVDisplay.ContainerLocalSystem' -Force
Stop-Service -Name 'NvContainerLocalSystem' -Force
# Older installs may also have:
# Stop-Service -Name 'NvTelemetryContainer' -Force

# Stop leftover user-session containers, the App, and the overlay
Get-Process -Name 'nvcontainer','NVDisplay.Container','NVIDIA App','NVIDIA Overlay' -ErrorAction SilentlyContinue |
  Stop-Process -Force

# Give the file handles a moment to close
Start-Sleep -Seconds 3

# Back up the database
Copy-Item "$drs\nvdrsdb0.bin" $backup -Force
Copy-Item "$drs\nvdrsdb1.bin" $backup -Force
Copy-Item "$drs\nvdrssel.bin" $backup -Force
```

## 2. Remove the database and restart

```powershell
# Move the database out of the way
Move-Item "$drs\nvdrsdb0.bin" "$backup\removed-nvdrsdb0.bin" -Force
Move-Item "$drs\nvdrsdb1.bin" "$backup\removed-nvdrsdb1.bin" -Force
Move-Item "$drs\nvdrssel.bin" "$backup\removed-nvdrssel.bin" -Force

# Restart the services
Start-Service -Name 'NVDisplay.ContainerLocalSystem'
Start-Service -Name 'NvContainerLocalSystem'

# Reboot so the per-user container rebuilds the database
Restart-Computer
```

## 3. Verify after reboot

```powershell
# From the repo folder
powershell -NoProfile -ExecutionPolicy Bypass -File .\Diagnose-NvidiaDrsWriteLoop.ps1 -Seconds 60
```

Expected: `nvcontainer` near **0 MB/s**, verdict **not detected**.

## If a file is locked

### Option 1: Safe Mode

1. Reboot into **Safe Mode**.
2. Delete these three files:
   - `C:\ProgramData\NVIDIA Corporation\Drs\nvdrsdb0.bin`
   - `C:\ProgramData\NVIDIA Corporation\Drs\nvdrsdb1.bin`
   - `C:\ProgramData\NVIDIA Corporation\Drs\nvdrssel.bin`
3. Reboot normally.

### Option 2: schedule deletion on reboot

Run this in an elevated PowerShell. It writes the delete operations to `PendingFileRenameOperations`, so Windows removes the files before the NVIDIA services start on the next boot.

```powershell
Add-Type -Namespace Win32 -Name NativeMethods -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError=true, CharSet=System.Runtime.InteropServices.CharSet.Unicode)]
public static extern bool MoveFileEx(string lpExistingFileName, string lpNewFileName, int dwFlags);
'@

$drs = 'C:\ProgramData\NVIDIA Corporation\Drs'
[void][Win32.NativeMethods]::MoveFileEx("$drs\nvdrsdb0.bin", $null, 4)  # 4 = delete on reboot
[void][Win32.NativeMethods]::MoveFileEx("$drs\nvdrsdb1.bin", $null, 4)
[void][Win32.NativeMethods]::MoveFileEx("$drs\nvdrssel.bin", $null, 4)
Restart-Computer
```

## Restore the backup

If you need the old profiles back:

```powershell
# Elevated PowerShell; replace the timestamp with your backup folder
$backup = 'C:\ProgramData\NVIDIA-Drs-Backup\20261207-153000'
$drs    = 'C:\ProgramData\NVIDIA Corporation\Drs'

Stop-Service -Name 'NVDisplay.ContainerLocalSystem' -Force
Stop-Service -Name 'NvContainerLocalSystem' -Force
Get-Process -Name 'nvcontainer','NVDisplay.Container','NVIDIA App','NVIDIA Overlay' -ErrorAction SilentlyContinue |
  Stop-Process -Force
Start-Sleep -Seconds 3

Copy-Item "$backup\nvdrsdb0.bin" "$drs\nvdrsdb0.bin" -Force
Copy-Item "$backup\nvdrsdb1.bin" "$drs\nvdrsdb1.bin" -Force
Copy-Item "$backup\nvdrssel.bin" "$drs\nvdrssel.bin" -Force

Start-Service -Name 'NVDisplay.ContainerLocalSystem'
Start-Service -Name 'NvContainerLocalSystem'
Restart-Computer
```

Or use the script:

```powershell
.\Fix-NvidiaDrsWriteLoop.ps1 -Restore -RestoreFrom 'C:\ProgramData\NVIDIA-Drs-Backup\20261207-153000'
```

## Emergency stop (no reboot)

If you just need the writes to stop until you can do the full fix:

```powershell
Stop-Service -Name 'NvContainerLocalSystem' -Force
```

To keep it stopped across reboots:

```powershell
Set-Service -Name 'NvContainerLocalSystem' -StartupType Manual

# Revert later:
# Set-Service -Name 'NvContainerLocalSystem' -StartupType Automatic
# Start-Service -Name 'NvContainerLocalSystem'
```

This turns off the NVIDIA App, overlay, and ShadowPlay, but leaves the display driver and NVIDIA Control Panel alone.
