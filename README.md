# Audi MMI 3G+ (`K0942`) GPS Time Greyed-Out & 2025 WNRO Fix

Fixes the **greyed-out / unavailable "Time source: GPS"** bug on **Audi MMI 3G+ (`HN+_EU_AU3G_K0942_3` / `MU9498`, HW 41)** vehicles (Audi A4/S4 B8.5, A5/S5, Q5, Q7) caused by the **November 23, 2025 GPS 1,024-Week Rollover (WNRO)** on the u-blox **ANTARIS 4 (`U500.gpb` FW 5.00)** receiver — without flashing `ifs-root` NOR flash or modifying GPS chip ROM.

Tested and confirmed working on a **2013 Audi A4 B8.5 TDI** (`HN+_EU_AU3G_K0942_3`, HW 41 `D1`): **Time source: GPS** un-greys, syncs the exact 2026 date & time, and lights up the satellite clock icon on the instrument cluster.

---

## What Causes the Bug? (Short Version)

1. **HW 41 ANTARIS 4 GPS Week Rollover (Nov 23, 2025)**:
   HW 41 MMI 3G+ units use a u-blox ANTARIS 4 (`ATR062x`, `U500.gpb` FW 5.00) receiver compiled **April 12, 2006** (GPS Week `1370`). Unlike newer u-blox 5/6 chips, ANTARIS 4 does not support `UBX-CFG-NAVX5` (`wknRollover`). After **November 23, 2025**, it outputs dates **1,024 weeks (7,168 days) in the past** (e.g., `2026-12-05` becomes `2007-04-21`).
2. **`MMI3GApplication` `BARRIER_YEAR = 2009` Trap**:
   `MMI3GApplication` (`VA 0x0837fea2`) rejects any GPS fix with `year <= 2008` (`isGPSSignalValid = 0`), and `modifyClockViewOptions` (`VA 0x0837a7ec`) only enables the `Time source` menu when `isGPSSignalValid() || currentClockSource == 3 (GPS)`.
   - Before a factory reset or reinstall, `currentClockSource` was already `3`, hiding the bug.
   - After a factory reset or reinstall, `currentClockSource` resets to `1` (`Manual`), permanently greying out **Time source: GPS** even though navigation / 3D GPS lock works fine.
3. **Optional Secondary Cause (`DataPST.db` Missing Offsets)**:
   If a factory reset/reinstall also cleared `TimeZoneOffset (331776)` or `DayLightSavingOffset (331777)` from `DataPST.db`, `MMI3GApplication`'s 5-indication persistency barrier blocks GPS time forever. This toolkit detects and safely repairs missing DB offsets via native `/HBpersistence/sqlite.xml` only when needed.

See [`TECHNICAL_ANALYSIS.md`](TECHNICAL_ANALYSIS.md) for the complete SH4 disassembly, exact virtual addresses, Harman-UBX packet structure, and boot-hook architecture.

---

## How the Fix Works

- **`vdev-flexgps_wnro` (`V8.2X`, POSIX `cksum 2207938543 344064`)**:
  A 372-byte SH4-LE hook inside K0942 HW 41 `vdev-flexgps` (`flexgps_read -> resmgr_msgwrite`) that intercepts Harman-UBX `UBX-NAV-TIMEUTC` (`+7,168 days` exact Gregorian calendar math when `2005 <= year < 2025`) and `UBX-NAV-SOL` (`+1,024 weeks` when `1300 <= week < 2348`), recalculates `ndr`'s exact UBX Fletcher-8 checksum (`CK_A/CK_B` at `r8[6..7]`), and forwards the corrected 2026–2044 date straight to `ndr` → `MMI3GApplication`.
  - Independently reproducible & verifiable via [`tools/patch_vdev_flexgps_wnro.py`](tools/patch_vdev_flexgps_wnro.py) (includes full SH4 emulator testing all **7,305 dates** from `2005-01-01` to `2024-12-31`).
- **Two Safe Execution Modes**:
  1. **RAM-Only Live Test (`live_antaris4_wnro.flag` — enabled by default)**: Runs purely from `/tmp` with **zero writes to MMI flash**. Un-greys **Time source: GPS**, syncs your car's date & time, and sets `currentClockSource = 3` in Cluster 17 (which persists across reboots!). Reverts cleanly to stock `vdev-flexgps` on reboot.
  2. **Permanent Reversible Auto-Start (`install_wnro_permanent.flag`)**: Installs 3 small files into writable `/HBpersistence/` using K0942's built-in `Proc[51]` background hook (`if-test -f /HBpersistence/ja_JP /HBpersistence/replacedialog.sh`) so every cold boot & DST transition continues receiving fresh 2026–2044 GPS time automatically — **zero `ifs-root` / `efs-system` flash modified**, auto-verifies checksums, runs from `/tmp`, auto-falls back to stock on any error, and removes cleanly in 5 seconds via `uninstall_wnro.flag`.

---

## Quick Start (SD Card)

> **CRITICAL SD CARD REQUIREMENT**: Audi MMI 3G+ runs QNX 6.3.2 (2006) and **only mounts MBR + FAT32** SD cards (≤ 32 GB recommended). **GPT-formatted or exFAT/NTFS SD cards are completely ignored by the car.**

### 1. Format SD Card as **MBR + FAT32**
On Windows, if unsure whether your SD card is MBR or GPT, run in **PowerShell (Administrator)** (replace disk number if needed!):
```powershell
# Check which disk number is your USB/SD card first:
Get-Disk | Select-Object Number, FriendlyName, BusType, PartitionStyle, Size
```
If `PartitionStyle` is `GPT`, convert it to `MBR` + `FAT32` in `diskpart` (or Rufus → Non-bootable → MBR → FAT32).

### 2. Copy Files to SD Card Root
Download the latest ZIP from [**Releases**](../../releases) (or copy everything inside [`sdcard/`](sdcard/)). Your SD card root must look like:
```text
D:\
├── copie_scr.sh
└── gps_fix\
    ├── run.sh
    ├── live_antaris4_wnro.flag   <-- default: 100% RAM-only live test (zero flash writes!)
    ├── g5_wnro_2025.cfg
    ├── screens\
    │   ├── working.png
    │   ├── wnro_live.png
    │   ├── wnro_installed.png
    │   ├── wnro_uninstalled.png
    │   ├── done.png
    │   ├── diag_ok.png
    │   └── error.png
    └── tools\
        ├── showScreen
        ├── sqlite3
        └── vdev-flexgps_wnro
```

### 3. Run in the Car (RAM-Only Test — Zero Flash Writes)
1. Park **outdoors with clear sky view**, turn ignition ON, and wait **~60 seconds** until MMI 3G+ is fully booted (`proc_scriptlauncher` starts with `-i 30`).
2. Insert the SD card into **SD Slot 1** (Lock switch OFF).
3. Wait 5–15 seconds:
   - Dark-navy **`MMI 3G+ GPS TIME FIX`** appears while backing up `DataPST.db` + saving diagnostics to `SD/gps_fix_report/`.
   - Green **`WNRO LIVE TEST ACTIVE!`** appears once `vdev-flexgps_wnro` (`V8.2X`) is running in RAM.
4. **Remove the SD card (do NOT reboot yet)** and wait **1–2 minutes** outdoors for GPS lock.
5. Open **CAR → Setup MMI → Time/Date → Time source** → select **GPS**. The date/time will sync immediately and the satellite clock icon will appear on your dashboard!

### 4. (Optional) Install Permanent Auto-Start Across Reboots
Once you've confirmed the RAM-only test works on your car:
1. On your SD card inside `gps_fix\`, delete `live_antaris4_wnro.flag` and create an empty file named **`install_wnro_permanent.flag`**.
2. Insert the SD card into Slot 1, wait for the green **`PERMANENT FIX INSTALLED!`** screen, remove the SD card, and perform a **3-button MMI reboot** (`MENU + Center Knob + Upper-Right Soft Key`).
3. Wait ~1–2 minutes outdoors after reboot — GPS time syncs automatically on every cold boot.

---

## All Flag Modes (`SD/gps_fix/`)

Create or remove empty flag files inside `SD/gps_fix/` to select the mode:

| Flag File | What It Does | Modifies Flash? |
| :--- | :--- | :--- |
| `live_antaris4_wnro.flag` *(default)* | Runs `vdev-flexgps_wnro` (`V8.2X`) purely in RAM (`/tmp`) + saves full diagnostics & DB backup. Reverts on reboot. | **No** |
| `install_wnro_permanent.flag` | Installs reversible HW 41 ANTARIS 4 boot auto-start into `/HBpersistence/` (`Proc[51]` hook). | `/HBpersistence` only (3 files) |
| `uninstall_wnro.flag` | Removes all 3 `/HBpersistence/` WNRO files and restores stock `/usr/bin/vdev-flexgps`. | Removes only its 3 files |
| *(no flag)* | Runs full diagnostics + DB backup; only queues `/HBpersistence/sqlite.xml` if `331776`/`331777` DB offsets are missing (zero writes if present). | Only if DB offsets missing |
| `diag_only.flag` | Forces 100% read-only diagnostics + DB backup. | **No** |
| `enable_gem.flag` | Also queues Hidden Green Menu unlock (`4100 = 1`) if not already enabled. | Via native `sqlite.xml` |
| `apply_wnro_test.flag` | RAM-only live test of `g5_wnro_2025.cfg` (`wknRollover = 2348`) for HW 51/61/62 u-blox G5/G6 units. | **No** |
| `restore.flag` | Checksum- & `PRAGMA integrity_check`-verified restore of `backup_original/DataPST.db` + `DataPST.crc`. | Restores original DB |

---

## MMI Visual Status Screens (`800×480` via K0942 `showScreen`)

| Screen | Color | Meaning |
| :--- | :--- | :--- |
| `working.png` | Dark Navy | Verifying K0942 checksums, snapshotting DB, collecting GPS logs — do not remove SD. |
| `wnro_live.png` | Green | ANTARIS 4 `+1024-week` fix active in RAM (`V8.2X`). Remove SD (do not reboot) and select GPS Time. |
| `wnro_installed.png` | Green | Permanent `/HBpersistence` auto-start installed cleanly. Remove SD and 3-button reboot. |
| `wnro_uninstalled.png` | Blue | Removed `/HBpersistence` auto-start files and restored stock `vdev-flexgps`. |
| `done.png` | Green | Missing `DataPST.db` offsets queued via native `/HBpersistence/sqlite.xml`. Remove SD and 3-button reboot. |
| `diag_ok.png` | Blue | Diagnostics complete — zero flash writes needed. Inspect `SD/gps_fix_report/run-*/summary.txt`. |
| `error.png` | Red | Safety gate triggered (HW mismatch, checksum mismatch, busy DB, read-only SD). **No flash changes made.** |

---

## Verified K0942 POSIX `cksum` Values

Every binary executed by `run.sh` is verified against its exact QNX 6.3.2 POSIX `cksum`:

| File | Exact POSIX `cksum` (`crc bytes`) |
| :--- | :--- |
| `tools/vdev-flexgps_wnro` (`V8.2X`, HW 41) | `2207938543 344064` |
| `tools/showScreen` (K0942 `MU9498`) | `3588528635 75502` |
| `tools/sqlite3` (K0942 `MU9498`) | `2566838270 447303` |
| `g5_wnro_2025.cfg` (u-blox G5/G6 WNRO test) | `434325452 1725` |
| `/etc/hwSample` (HW 41 `D1`) | `1709128612 2` |

---

## Reproducing the Patch From Source

You can independently audit and run the SH4 emulator across all 7,305 dates (`2005-01-01` → `2024-12-31`), or patch your own extracted K0942 HW 41 `vdev-flexgps`:
```bash
python tools/patch_vdev_flexgps_wnro.py --self-test
python tools/patch_vdev_flexgps_wnro.py path/to/stock/vdev-flexgps vdev-flexgps_wnro
```

To inspect or re-encode `copie_scr.sh` (`seed = 0x001BE3AC`):
```bash
python tools/encode_copie_scr.py sdcard/copie_scr.sh decoded_copie_scr.sh
```

---

## Disclaimer

This project is provided for educational and vehicle-preservation purposes under the MIT License (for original scripts, SH4 patcher, and documentation). It was specifically engineered and verified on **Audi MMI 3G+ `HN+_EU_AU3G_K0942_3` (HW 41)** and includes strict hardware (`hwSample = D1`) and checksum safety gates that abort cleanly on unsupported units. Always test in **RAM-only mode first** (`live_antaris4_wnro.flag`) before enabling permanent auto-start. Use at your own risk.
