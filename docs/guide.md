# Full guide

The [README](../README.md) has the short version and the fix. This page is for the details: how to check your own PC, what the DRS database actually does, what the write rate means for an SSD, and what to try if the writes come back.

## Does this sound like your PC?

People describe the same thing in different ways: NVIDIA SSD writes, `nvcontainer.exe` high disk usage, NVIDIA Container at 100% disk, or a DRS write loop. It often starts after a driver or NVIDIA App update.

## Check your PC

### Task Manager

Open Task Manager with `Ctrl + Shift + Esc`, go to **Processes**, and sort by **Disk**. If `NVIDIA Container` is at the top while the PC is idle, that is the pattern.

### Total written since the process started

```powershell
Get-CimInstance Win32_Process -Filter "Name='nvcontainer.exe'" |
  Select-Object Name, ProcessId,
    @{n='WrittenGB';e={[math]::Round($_.WriteTransferCount/1GB,2)}}
```

A few GB after a short uptime is worth a closer look.

### The two files

```powershell
Get-ChildItem 'C:\ProgramData\NVIDIA Corporation\Drs' -Force |
  Select-Object Name, Length, LastWriteTime
```

You should see `nvdrsdb0.bin` and `nvdrsdb1.bin`, both around 2.5 MB. If their timestamps keep changing, that is the loop.

Windows updates timestamps lazily for memory-mapped files, so a timestamp on its own is only a hint. The write counters in the diagnostic are the better test.

### Run the diagnostic

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Diagnose-NvidiaDrsWriteLoop.ps1 -Seconds 60
```

It prints a verdict (`LIKELY`, `POSSIBLE`, or `not detected`), the top writers, projected GB per day, and SMART data if you run it as Administrator.

If the execution policy blocks the script, run it through `powershell -ExecutionPolicy Bypass -File`, or allow scripts for the current window only:

```powershell
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
```

### Check SSD wear

```powershell
Get-PhysicalDisk | Get-StorageReliabilityCounter |
  Select-Object DeviceId, Wear, PowerOnHours, ReadErrorsTotal, WriteErrorsTotal, Temperature
```

This needs an elevated shell. If it says "Access to a CIM resource was not available", run it again as Administrator.

If your drive reports `Wear = 0` after years of use, don't take that at face value. Many budget SATA drives don't expose a real wear counter, so zero usually means "not reported". Check the raw values with CrystalDiskInfo or the drive vendor's tool before you trust the number.

## Get the files

```powershell
git clone https://github.com/omaiirr/nvidia-drs-write-loop.git
cd nvidia-drs-write-loop

# If you downloaded the ZIP instead:
Get-ChildItem *.ps1 | Unblock-File
```

## What is happening

`nvdrsdb0.bin` and `nvdrsdb1.bin` are the two copies of NVIDIA's DRS database. DRS is short for Driver Settings. It stores per-app 3D profiles and display settings, and it should only be written when something actually changes.

Here, it was being written constantly:

- both 2.58 MB files, about once a second
- 121 write operations per second at about 43 KB each, roughly 5.2 MB/s
- 190 to 270 GB a day while the PC was on

NVIDIA's own UXD log told the same story from the other side: constant display mode checks and display change handling. I never pinned it to one API call, but the file being written and the byte math left little doubt.

The raw measurements and log excerpts are in [case-study.md](case-study.md).

## Is your SSD okay?

Check the wear counter before you worry. A 512 GB SATA SSD is usually rated for 240 to 360 TB of writes. At 190 to 270 GB per day, this loop would have used 69 to 99 TB a year, or 3.5 to 5 years of the rating on a 360 TB drive.

That is a lot of writes, but it doesn't mean the drive is about to fail. Back up anything important if the wear is high or the error counts are climbing. Try to keep 10 to 15 percent of the drive free. Defragmenting won't undo wear, and TRIM doesn't reduce host writes. Stopping the writes is the only real fix.

## If the loop comes back

Try the database reset first. If the writes return after a reboot or a driver update, remove the NVIDIA App and install only the display driver:

1. Download the latest NVIDIA driver and [DDU](https://www.wagnardsoft.com/display-driver-uninstaller-DDU-).
2. Boot into Safe Mode.
3. Run DDU, choose GPU then NVIDIA, and click Clean and restart.
4. Install the driver with Custom or Advanced, keep Display Driver, and uncheck NVIDIA App and GeForce Experience.
5. Reboot and run the diagnostic again.

Without the NVIDIA App there is no `nvcontainer` and no DRS write loop. You keep the driver and the classic NVIDIA Control Panel. You lose the App overlay, game optimization, and the driver update UI.

If the installer won't let you skip the App, [NVCleanstall](https://www.techpowerup.com/nvcleanstall/) can strip it down to the display driver.

## Other apps and AMD

The same approach works for any process that is hammering a disk:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Measure-DiskWriters.ps1 -Seconds 30
```

It reports write rates per process, per physical disk, and per volume, plus total bytes since boot.

I only tested this on NVIDIA hardware. If an AMD process is the hot one, look under `C:\ProgramData\AMD` and `%LOCALAPPDATA%\AMD`, and use Process Monitor to see which file it is writing. A driver or vendor app has no good reason to write megabytes per second while the PC sits idle.

## FAQ

### Why is nvcontainer.exe using so much disk?

In the case documented here, the NVIDIA App was rewriting the DRS database. That is not the only possibility. Shader cache, telemetry, and the overlay can all write to disk. Run the diagnostic first so you are not guessing.

### Is it normal for the NVIDIA driver to write to my SSD?

The driver has to write some things: shader cache, logs, settings. What is not normal is several MB/s for hours while the PC is idle.

### How many GB per day is nvcontainer writing?

At the rate measured here, 190 to 270 GB per day. That comes from a short sample, so treat it as an estimate. The diagnostic projects it from your own machine.

### What is nvdrsdb0.bin, and can I delete it?

It is one of the two copies of the driver settings database. You can remove it while the NVIDIA services are stopped, and the driver will build a new one. Don't delete it with the services running, because it will be locked. Back it up first.

### NVIDIA container high disk usage after a driver update

That is what happened here. The update rebuilt the database, and the App got stuck rewriting it. Resetting the database stopped it. If another update brings it back, the driver-only install is the next thing to try.

### Is this an official NVIDIA bug?

I could not find an official acknowledgement. This is one measured case, not a vendor statement. Driver and App versions differ, so your numbers may not match mine. If you see the same thing, open an issue with your output.

### Will resetting the database break my games?

No. It clears per-app 3D profiles and custom display settings, so you may have to recreate a profile. The games themselves still run. The old database is in the backup folder.

### Can I just delete the files while Windows is running?

Usually not. The container keeps them open. Stop the services first, or use one of the methods in [manual-fix.md](manual-fix.md).

### Why does a 2.5 MB file matter?

On its own, it doesn't. It matters because it was being rewritten about once a second. Two files at 2.5 MB, 86,400 seconds a day, is hundreds of gigabytes.

### Does disabling telemetry fix it?

Not on its own. Telemetry is a separate write source. Measure before and after rather than assuming.

### Will Windows Update reinstall the NVIDIA App?

Usually not. Windows Update installs display drivers, not the App. If you go driver-only, check Settings, Windows Update, Advanced options, Optional updates, and skip any NVIDIA App package.

### My SSD is already at 90 percent wear. Is it dead?

Not necessarily, but back up your data and keep an eye on the SMART values. Wear is an estimate, not a failure date. Replace the drive if the health drops or errors show up.

## See also

- [README](../README.md) for the short version and the fix
- [case-study.md](case-study.md) for the raw evidence
- [manual-fix.md](manual-fix.md) for manual commands and restore steps
