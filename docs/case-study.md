# Case study: NVIDIA container rewriting the DRS database about once a second

**Date:** 2026-12-07
**My PC:** Windows 11 Pro 26200, Intel Core, GeForce GTX 1080, 16 GB RAM
**Driver:** NVIDIA 582.78 (`32.0.15.8278`)
**NVIDIA App:** 11.0.5.420
**What I was looking for:** whether a GPU driver or vendor app was writing to my SSDs nonstop

I measured this on my own PC. Usernames, the computer name, and personal paths are removed. The hardware details stayed because the write rates depend on them.

## 1. The first sign

My PC had been up for 2 hours and 12 minutes. I checked the total bytes written by each process:

```powershell
Get-CimInstance Win32_Process |
  Select-Object Name, ProcessId,
    @{n='WriteMB';e={[math]::Round($_.WriteTransferCount/1MB,1)}} |
  Sort-Object WriteMB -Descending |
  Select-Object -First 10
```

Result (abridged):

| Process | PID | Written |
|---|---:|---:|
| `nvcontainer.exe` | 5892 | **17,393.8 MB (17.4 GB)** |
| `chrome.exe` | 12548 | 1,053.8 MB |
| `Discord.exe` | 12316 | 953.3 MB |
| `nvcontainer.exe` | 5852 | 746.1 MB |
| `MsMpEng.exe` | 3360 | 305.6 MB |

`nvcontainer.exe` PID 5892 had written **17.4 GB in about 2.2 hours**. Nothing else came close.

## 2. Live write rate

I sampled per process I/O over 10 seconds:

```powershell
Get-CimInstance Win32_PerfFormattedData_PerfProc_Process |
  Where-Object { $_.Name -notmatch '^_Total$|^Idle$' -and $_.IOWriteBytesPersec -gt 10000 } |
  Sort-Object IOWriteBytesPersec -Descending |
  Select-Object Name, IDProcess,
    @{n='WriteKBps';e={[math]::Round($_.IOWriteBytesPersec/1KB,0)}}
```

Result:

| Process | PID | Write rate |
|---|---:|---:|
| `nvcontainer#2` | 5892 | **7,171 KB/s (about 7 MB/s)** |
| `chrome` | 12548 | 95 KB/s |
| `Discord#4` | 12316 | 39 KB/s |

A 60 second sample showed bursty but sustained activity:

```text
15:35:08  5.04 MB/s
15:35:13  4.57 MB/s
15:35:18  5.77 MB/s
15:35:23  3.52 MB/s
15:35:28  2.58 MB/s
15:35:33  5.41 MB/s
15:35:38  3.03 MB/s
15:35:43  0.69 MB/s
15:35:48  0.13 MB/s
15:35:53  2.38 MB/s
15:35:58  3.83 MB/s
15:36:03  0.86 MB/s
```

Average: about **3.15 MB/s** during the sample.

## 3. Which disk was taking it

I read the disk and process counters at the same time:

```text
\LogicalDisk(C:)\Disk Write Bytes/sec        avg = 6.14 MB/s
\Process(nvcontainer#2)\IO Write Bytes/sec   avg = 5.66 MB/s
```

And per physical disk:

```powershell
Get-CimInstance Win32_PerfFormattedData_PerfDisk_PhysicalDisk |
  Select-Object Name, @{n='WriteMBps';e={[math]::Round($_.DiskWriteBytesPersec/1MB,2)}}
```

Result:

```text
1 c:     5.04 MB/s
_total   5.04 MB/s
```

All of the writes landed on physical disk 1, which is my C: drive, a 512 GB SATA SSD. The NVIDIA process accounted for about 85 to 90 percent of total disk writes.

## 4. Finding the file

I scanned for files modified in the last 15 minutes and larger than 10 MB. That only found browser and cache activity. It missed the target because the file is only about 2.5 MB.

I widened the scan to everything recently modified under `C:\ProgramData\NVIDIA Corporation` and found:

| File | Size | Last write |
|---|---:|---|
| `Drs\nvdrsdb0.bin` | 2,583,364 bytes | current |
| `Drs\nvdrsdb1.bin` | 2,583,364 bytes | current |
| `Drs\nvdrssel.bin` | 1 byte | current |

The DRS folder:

```text
nvAppTimestamps   10964 bytes
nvdrsdb0.bin    2583364 bytes
nvdrsdb1.bin    2583364 bytes
nvdrssel.bin          1 byte
nvdrswr.lk            0 bytes
```

The header of `nvdrsdb0.bin`:

```text
...DVSReal r582_73 582.78 DVS-Applications...
```

That matched my installed driver, **582.78**. `nvdrsdb0.bin` and `nvdrsdb1.bin` are the A and B copies of NVIDIA's **DRS (Driver Settings) database**. It holds per-app 3D profiles and display settings.

The process doing the writing was the per user NVIDIA App container (PID 5892):

```text
"C:\Program Files\NVIDIA Corporation\NvContainer\nvcontainer.exe"
  -f "C:\ProgramData\NVIDIA Corporation\NVIDIA App\NvContainer\NvContainerUser%dSPUser.log"
  -d "C:\Program Files\NVIDIA Corporation\NvContainer\plugins\SPUser"
  -r -l 3 -p 30000
  -st "C:\Program Files\NVIDIA Corporation\NvContainer\NvContainerTelemetryApi.dll"
  -c
```

The `-l 3` flag enables debug level logging. The UXD log is a secondary write source, but it is only about 1.5 MB. The DRS rewrite was where the volume was going.

`LastWriteTime` looked frozen at first. Windows updates timestamps lazily for memory-mapped files, so the byte counters are the better signal.

## 5. The byte math

I also sampled the I/O operation counters:

```text
\Process(nvcontainer#2)\IO Write Operations/sec  avg = 121.2
\Process(nvcontainer#2)\IO Write Bytes/sec       avg = 5,267,786  (about 5.27 MB/s)
```

So:

```text
5,267,786 bytes/s / 121.2 ops/s = about 43,464 bytes per operation
43,464 bytes = about 42.4 KiB per write
```

Each DRS file is 2,583,364 bytes. Both copies:

```text
2 x 2,583,364 = 5,166,728 bytes = about 4.93 MiB
5,166,728 / 43,464 = about 118.9 operations
```

**121 write operations per second is about one rewrite of both database copies per second.** That is close enough to one full pass over both files per second. The process was cycling the whole database, not making the occasional small update.

At the observed average:

```text
8.0 GB/hour  -> 192 GB/day
3.15 MB/s    -> 272 GB/day (while active)
```

Range: about **190 to 270 GB per day**, depending on activity.

## 6. What the NVIDIA log showed

The NVIDIA UXD log (`C:\ProgramData\NVIDIA Corporation\NVIDIA App\UXD\Log.nvcontainer.exe.log1`) contained this in a 24 minute window:

| Marker | Occurrences |
|---|---:|
| `GetAvailableModes` | 600 |
| `FixGridExtendedMode` | 77 |
| `StartupFeatures` | 77 |
| `DisplayChangeHandler` | 77 |
| `SetSmartmaxFeatures` | 51 |

The log was dominated by repeated display mode enumeration and display change handling:

```text
[UXDriver.Persistence] ... GetAvailableModes : Mode 1920 X 1080, 32 is supported.
...
[UXDriver.Utility.SliUtil] ... FixGridExtendedMode : Entered.
...
[UXDriver.ApiX.Features.StartupFeatures] ... SetSmartmaxFeatures : Entered.
...
[UXDriver.Utility.SliUtil] ... Setting desktop colors on login..
```

That looks like a display or settings state loop in the NVIDIA App. I never isolated the trigger to one API call, but the file being written and the volume were not in doubt.

## 7. Disk and wear context

| Item | Value |
|---|---|
| C: physical disk | 512 GB SATA SSD |
| Rated TBW | about 240 to 360 TB depending on the spec sheet |
| Other SSDs | A second 512 GB SSD. Its D: partition is a Linux btrfs filesystem, so Windows shows it as RAW. That is expected, not a fault. |

At 190 to 270 GB per day:

```text
190 GB/day x 365 = 69.4 TB/year
270 GB/day x 365 = 98.6 TB/year
```

At 360 TB TBW, that is roughly **3.5 to 5 years** of rated writes from this loop alone.

SMART wear needs an elevated shell. If `Get-StorageReliabilityCounter` returns "Access to a CIM resource was not available", run it again as Administrator.

If your drive shows `Wear = 0` after years of use, treat that as "not reported" rather than "brand new". Many budget SATA drives do not expose a real wear counter. Check the raw values on your own drive, or use a tool like CrystalDiskInfo, instead of trusting one number.

To read the same values:

```powershell
Get-PhysicalDisk | Get-StorageReliabilityCounter |
  Select-Object DeviceId, Wear, PowerOnHours, ReadErrorsTotal, WriteErrorsTotal, Temperature
```

## 8. Other processes were normal

For comparison, cumulative writes over the same 2.2 hour uptime:

| Process | Written | Projected GB/day |
|---|---:|---:|
| `nvcontainer.exe` (5892) | 18.1 GB | **192** |
| `chrome.exe` (12548) | 1.03 GB | 11 |
| `Discord.exe` (12316) | 0.97 GB | 10.3 |
| `nvcontainer.exe` (5852) | 0.78 GB | 8.3 |
| `sonora.exe` | 0.30 GB | 3.1 |
| `MsMpEng.exe` (Defender) | 0.30 GB | 3.2 |

Browser and Discord caches are expected. A short `svchost` burst (about 2.2 MB/s) came from Windows servicing and `CBS.log`, and it did not last.

I only had an NVIDIA GPU to test with, so the AMD side is untested.

## 9. Fix applied and verified

1. Stop the NVIDIA display and container services and the background apps.
2. Back up `nvdrsdb0.bin`, `nvdrsdb1.bin`, and `nvdrssel.bin`.
3. Remove them so the driver rebuilds a clean database.
4. Restart the services and reboot.
5. Measure the `nvcontainer` write rate again.

### Result (2026-12-07)

I applied the reset and rebooted. The DRS files were rebuilt with new creation timestamps. Two samples after the reboot showed:

| Metric | Before | After reboot |
|---|---:|---:|
| `nvcontainer` write rate (60 s, then 120 s sample) | 6.83 MB/s | 0.01 MB/s, then 0.00 MB/s |
| `nvcontainer` written since boot | 22.3 GB / 2.2 h | 0.18 GB, unchanged across two samples 4 min apart |
| `nvdrsdb0.bin` / `nvdrsdb1.bin` last write | about 1 per second | 5 or more minutes earlier |
| Diagnostic verdict | LIKELY | not detected |

The 0.18 GB was a one time burst while the NVIDIA App container and overlays started after login. Its cumulative counter did not increase between the two samples, so the 8 GB per hour rewrite had stopped.

I have not re-tested this across a driver or App update. If the loop returns, I will do a DDU clean install with the display driver only, no NVIDIA App.

See the root [`README.md`](../README.md) for the commands and scripts.

## 10. Limitations

- I inferred file level attribution from the process byte rate, the write operation size, the file sizes, and the timestamps. I did not capture the exact file handle with Process Monitor or ETW at the time.
- SMART total host writes and wear were not readable without Administrator rights during the first pass. I read them later.
- The NVIDIA UXD log shows a display change loop, but I did not isolate the precise trigger inside the App or driver.
- The 190 to 270 GB per day figure is an extrapolation from a 2.2 hour uptime and a 60 second sample, not a 24 hour measurement.

Even with those limits, the evidence points one way: a single process, one pair of files, byte math that matches, matching disk counters, and a log full of the same display calls.

## 11. Reproduction checklist

If you want to check your own PC:

```powershell
# 1. Is nvcontainer the top writer?
Get-CimInstance Win32_PerfFormattedData_PerfProc_Process |
  Sort-Object IOWriteBytesPersec -Descending |
  Select-Object -First 10 Name, IDProcess,
    @{n='WriteMBps';e={[math]::Round($_.IOWriteBytesPersec/1MB,2)}}

# 2. Are the DRS files present and about 2.5 MB each?
Get-ChildItem 'C:\ProgramData\NVIDIA Corporation\Drs' -Force |
  Select-Object Name, Length, LastWriteTime

# 3. Which physical disk is hot?
Get-CimInstance Win32_PerfFormattedData_PerfDisk_PhysicalDisk |
  Select-Object Name, @{n='WriteMBps';e={[math]::Round($_.DiskWriteBytesPersec/1MB,2)}}

# 4. Confirm the file level writes in Process Monitor, as Administrator:
#    Filter: Path contains nvdrsdb AND Operation is WriteFile
```

Expected signature:

- `nvcontainer.exe` at 1 MB/s or more, sustained while idle
- `nvdrsdb0.bin` and `nvdrsdb1.bin` both about 2.5 MB
- 100 to 130 write operations per second at about 40 to 45 KB each
- the hot physical disk matches the C: drive
