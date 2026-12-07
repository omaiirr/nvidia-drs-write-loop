<div align="center">

# NVIDIA App is writing ~190 GB/day to your SSD

**A measurable driver and App bug that rewrites `nvdrsdb0.bin` and `nvdrsdb1.bin` about once a second.**

![Windows](https://img.shields.io/badge/Windows-10%20%7C%2011-0078D6?logo=windows&logoColor=white)
![PowerShell](https://img.shields.io/badge/PowerShell-5.1%2B-5391FE?logo=powershell&logoColor=white)
![License](https://img.shields.io/badge/license-MIT-3fb950)
![Status](https://img.shields.io/badge/status-fixed-3fb950)

[The fix](#the-fix) | [Proof](#proof) | [Check your PC](#check-your-pc) | [Full guide](docs/guide.md)

</div>

If Task Manager shows **NVIDIA Container** at the top of the disk list while nothing is open, this is probably it. The NVIDIA App was rewriting two 2.5 MB driver settings files about once a second, about **190 to 270 GB per day**, enough to fill a 512 GB SSD every two days.

You may have found this while searching for `nvcontainer.exe` high disk usage, NVIDIA Container at 100% disk, `nvdrsdb0.bin` or `nvdrsdb1.bin` changing constantly, NVIDIA SSD writes at idle, or high disk usage after an NVIDIA driver update.

## The short version

| | |
|---|---|
| Symptom | `nvcontainer.exe` writing 2 to 7 MB/s while idle |
| Cause | The NVIDIA App rewrites the DRS database about once a second |
| Fix | Reset the DRS database, or install the driver without the NVIDIA App |
| Time | About 2 minutes plus a reboot |
| Risk | Low. The old database is backed up first |

## Get the files

```powershell
git clone https://github.com/omaiirr/nvidia-drs-write-loop.git
cd nvidia-drs-write-loop
```

If you downloaded the ZIP instead, unblock the scripts first:

```powershell
Get-ChildItem *.ps1 | Unblock-File
```

## The fix

> [!WARNING]
> This stops the NVIDIA services, so the screen can flicker, and it resets the settings database. The old files are backed up first and can be restored. Use it at your own risk. Not affiliated with NVIDIA.

From an Administrator PowerShell (`Win + X`, then Terminal (Admin)), in the repo folder:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Fix-NvidiaDrsWriteLoop.ps1
```

Type `Y`, then reboot.

The script backs up `nvdrsdb0.bin`, `nvdrsdb1.bin`, and `nvdrssel.bin` to `C:\ProgramData\NVIDIA-Drs-Backup\<timestamp>`, lets the driver rebuild them, and measures the write rate before and after. `-Restore` puts the old database back.

- Manual commands and locked files: [docs/manual-fix.md](docs/manual-fix.md)
- Stop the writes for now: `Stop-Service -Name 'NvContainerLocalSystem' -Force` (until the next reboot)

## Proof

| Metric | Before | After reboot |
|---|---:|---:|
| `nvcontainer` write rate | 6.83 MB/s | 0 MB/s |
| Written since boot | 22.3 GB in 2.2 h | 0.18 GB, flat across two samples |
| Diagnostic verdict | LIKELY | not detected |

![NVIDIA DRS write-loop diagnostic after the fix: 0 MB/s and not detected](docs/images/diagnostic-after.png)

![NVIDIA DRS database timestamps after the fix](docs/images/drs-after.png)

<sub>At 19:16 the DRS files had not been written since 18:52. `nvAppTimestamps` was still updating at 19:15, so the drive was active during the check.</sub>

<details>
<summary>Task Manager after the fix</summary>

![Task Manager sorted by Disk, with NVIDIA Container at 0.1 MB/s](docs/images/taskmanager-after.png)

</details>

The 0.18 GB was a one time startup burst. The full evidence and byte math are in [docs/case-study.md](docs/case-study.md).

## Check your PC

Open Task Manager (`Ctrl + Shift + Esc`), go to **Processes**, and sort by **Disk**. If NVIDIA Container is at the top while the PC is idle, run:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Diagnose-NvidiaDrsWriteLoop.ps1 -Seconds 120
```

It prints a verdict (`LIKELY`, `POSSIBLE`, or `not detected`), the top writers, projected GB per day, and SSD wear if elevated.

Manual checks, the full symptom list, SSD wear, DDU steps, and the AMD notes are in [docs/guide.md](docs/guide.md).

## FAQ

<details>
<summary><b>Why is nvcontainer.exe using so much disk?</b></summary>

Often the NVIDIA App rewriting the DRS database. It can also be shader cache, telemetry, or the overlay. Run the diagnostic first.

</details>

<details>
<summary><b>Is it normal for the NVIDIA driver to write to my SSD?</b></summary>

Some writes are normal: shader cache, logs, and settings. Writing megabytes per second for hours is not.

</details>

<details>
<summary><b>What is nvdrsdb0.bin, and can I delete it?</b></summary>

One of two copies of NVIDIA's driver settings database. Remove it while the NVIDIA services are stopped, and the driver builds a new one. Back it up first.

</details>

<details>
<summary><b>Will resetting the database break my games?</b></summary>

No. It resets per app 3D profiles and custom display settings. Games still run. You may need to recreate a custom profile.

</details>

<details>
<summary><b>Is this an official NVIDIA bug?</b></summary>

No official acknowledgement could be found. This is an independent measurement and fix. Your results may differ.

</details>

The rest, including driver-only installs, Windows Update, and SSD wear, is in [docs/guide.md](docs/guide.md#faq).

## Files

| Path | What it does |
|---|---|
| `Diagnose-NvidiaDrsWriteLoop.ps1` | Measures the write rate and prints a verdict |
| `Fix-NvidiaDrsWriteLoop.ps1` | Backs up and resets the DRS database, with a restore option |
| `Measure-DiskWriters.ps1` | Finds the top disk writers for any process |
| `docs/guide.md` | Full guide: checks, cause, SSD wear, DDU, AMD, all FAQ |
| `docs/case-study.md` | Evidence and raw measurements |
| `docs/manual-fix.md` | Manual commands and restore steps |

## Contributing

If you have the same problem on another driver, App version, or GPU, run the diagnostic with `-ExportCsv report.csv` and open an issue with your numbers. Remove your username, computer name, and personal file paths first.
