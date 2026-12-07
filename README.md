# Audi MMI 3G+ (`K0942`) GPS Time Greyed-Out Fix (ANTARIS 4 Receiver Week-Window Rollover)

Fixes the **greyed-out / unavailable "Time source: GPS"** bug on **Audi MMI 3G+ (`HN+_EU_AU3G_K0942_3` / `MU9498`, HW 41)** vehicles (Audi A4/S4 B8.5, A5/S5, Q5, Q7) caused by the **u-blox ANTARIS 4 (`U500.gpb` FW 5.00) receiver firmware week-window rollover** (expired **November 23, 2025**) — without flashing `ifs-root` NOR flash or modifying GPS chip ROM.

> **Important Scope Distinction**: This is **not** the April 2019 (or November 2038) standard GPS broadcast rollover. It is a **receiver-specific 1,024-week pivot-date rollover** caused by u-blox ANTARIS 4 `U500.gpb` FW 5.00's **April 12, 2006** (GPS week `1370`) compile epoch. It affects HW 21/31/41 MMI 3G+ units using `U500.gpb` (currently restricted by safety gate to **HW 41 `D1` on K0942**), and does **not** apply to Porsche/Smart/other vehicles affected by the 2019 rollover.

---

## What Causes the Bug? (Short Version)

1. **HW 41 ANTARIS 4 Receiver Firmware Week-Window Rollover (Nov 23, 2025)**:
   In K0942 `metainfo2.txt`, HW variants `21/31/41` use the u-blox **ANTARIS 4** (`ATR062x`, `U500.gpb` FW 5.00) receiver compiled **April 12, 2006** (GPS Week `1370`), whereas HW `51/61/62` use the newer u-blox 6 (`EXT_G51_CHIPSET_XTAL_PATCHED_603.bin` v603, Oct 2009). Unlike u-blox 5/6, ANTARIS 4 does **not** support `UBX-CFG-NAVX5` (`wknRollover`). After **November 23, 2025** (`1,024 weeks` after Apr 12, 2006), ANTARIS 4 outputs dates **7,168 days (~19.62 years) in the past** (e.g., `2026-12-05` becomes `2007-04-21`).
2. **`MMI3GApplication` `BARRIER_YEAR = 2009` Trap**:
   `MMI3GApplication` (`VA 0x0837fea2`) rejects any GPS fix with `year <= 2008` (`isGPSSignalValid = 0`), and `modifyClockViewOptions` (`VA 0x0837a7ec`) only enables the `Time source` menu when `isGPSSignalValid() || currentClockSource == 3 (GPS)`.
   - Before a factory reset or reinstall, `currentClockSource` was already `3`, hiding the bug.
   - After a factory reset or reinstall, `currentClockSource` resets to `1` (`Manual`), permanently greying out **Time source: GPS** even though navigation / 3D GPS lock works fine.
3. **Optional Secondary Cause (`DataPST.db` Missing Offsets)**:
   If a factory reset/reinstall also cleared `TimeZoneOffset (331776)` or `DayLightSavingOffset (331777)` from `DataPST.db`, `MMI3GApplication`'s 5-indication persistency barrier blocks GPS time forever. This toolkit detects and safely repairs missing DB offsets via native `/HBpersistence/sqlite.xml` only when needed.

See [`TECHNICAL_ANALYSIS.md`](TECHNICAL_ANALYSIS.md) for the complete SH4 disassembly, exact virtual addresses, Harman-UBX packet structure, and boot-hook architecture.

---

## How the Fix Works & Effective Date Window

- **`vdev-flexgps_wnro` (`V8.2X`, POSIX `cksum 2207938543 344064`)**:
  A 372-byte SH4-LE hook inside K0942 HW 41 `vdev-flexgps` (`flexgps_read -> resmgr_msgwrite`) that intercepts Harman-UBX `UBX-NAV-TIMEUTC` (`+7,168 days` exact Gregorian calendar math when `2005 <= year < 2025`) and `UBX-NAV-SOL` (`+1,024 weeks` when `1300 <= week < 2348`), recalculates `ndr`'s exact UBX Fletcher-8 checksum (`CK_A/CK_B` at `r8[6..7]`), and forwards the corrected date straight to `ndr` → `MMI3GApplication`.
  - **Hard Date Limit (`2025-11-23` through `2044-08-16`)**: Because the hook shifts `2005 <= year < 2025` forward by `+7,168 days` (`+1,024 weeks`), it covers **`2025-11-23` through `2044-08-16`**. After **August 16, 2044**, the receiver's wrapped year reaches `2025` and the hook will stop adding `+1,024 weeks` (requiring an updated threshold/offset after August 2044).
  - Independently reproducible & verifiable via [`tools/patch_vdev_flexgps_wnro.py`](tools/patch_vdev_flexgps_wnro.py) (includes an SH4 CPU emulator verifying all **7,305 dates** from `2005-01-01` to `2024-12-31`).

- **Two Execution Modes**:
  1. **RAM-Only Live Mode (`live_antaris4_wnro.flag` — Default, Live-Tested on Real Car)**:
     The script itself writes **zero files to MMI flash** — it runs `/tmp/vdev-flexgps_wnro` purely in RAM (reverts to stock `vdev-flexgps` on reboot). Once **Time source: GPS** un-greys and you select **GPS** in the MMI menu, Instrument Cluster `17` persists `currentClockSource = 3` in Cluster `17` EEPROM as normal, which keeps the GPS option unlocked across reboots. *(However, without permanent auto-start, future cold boots revert to stock `vdev-flexgps`, so fresh GPS syncs/DST changes won't apply until the driver runs again.)*
  2. **Permanent Reversible Auto-Start (`install_wnro_permanent.flag` — Experimental / Not Yet Cold-Boot Tested on Vehicle)**:
     Installs 3 small files into writable `/HBpersistence/` using K0942's built-in `Proc[51]` background hook (`if-test -f /HBpersistence/ja_JP /HBpersistence/replacedialog.sh`) so every cold boot automatically swaps in `vdev-flexgps_wnro` from `/tmp` with checksum verification and stock fallback.
     - **Important caveats**: While verified statically against K0942 `mmi3g-srv-starter.cfg`, cold-boot execution and corrupted-file fallback have **not yet been live-tested** on a physical vehicle. Additionally, an Audi dealer update, firmware reinstall, or `efs-persist` reset may overwrite or conflict with `/HBpersistence/replacedialog.sh` — **always run `uninstall_wnro.flag` before any firmware update or dealer service**.

---

## Quick Start (SD Card)

> **CRITICAL SD CARD REQUIREMENT**: Audi MMI 3G+ runs QNX 6.3.2 (2006) and **only mounts MBR + FAT32** SD cards (≤ 32 GB recommended). **GPT-formatted or exFAT/NTFS SD cards are completely ignored by the car.**

### 1. Format SD Card as **MBR + FAT32**
On Windows, verify whether your SD card is MBR or GPT in **PowerShell (Administrator)**:
```powershell
Get-Disk | Select-Object Number, FriendlyName, BusType, PartitionStyle, Size
```
If `PartitionStyle` is `GPT`, convert it to `MBR` + `FAT32` via `diskpart` (or Rufus → Non-bootable → MBR → FAT32).

### 2. Copy Files to SD Card Root
Download the ZIP from [**Releases**](../../releases) (or copy everything inside [`sdcard/`](sdcard/)). Your SD card root must contain:
```text
D:\
├── copie_scr.sh
└── gps_fix\
    ├── run.sh
    ├── live_antaris4_wnro.flag   <-- default: RAM-only live mode (script writes 0 bytes to MMI flash)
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

### 3. Run in the Car (RAM-Only Live Mode — Recommended First Step)
1. Park **outdoors with clear sky view**, turn ignition ON, and wait **~60 seconds** until MMI 3G+ is fully booted (`proc_scriptlauncher` starts with `-i 30`).
2. Insert the SD card into **SD Slot 1** (Lock switch OFF).
3. Wait 5–15 seconds:
   - Dark-navy **`MMI 3G+ GPS TIME FIX`** appears while backing up `DataPST.db` + saving diagnostics to `SD/gps_fix_report/`.
   - Green **`WNRO LIVE TEST ACTIVE!`** appears once `vdev-flexgps_wnro` (`V8.2X`) is running in RAM.
4. **Remove the SD card (do NOT reboot yet)** and wait **1–2 minutes** outdoors for GPS lock.
5. Open **CAR → Setup MMI → Time/Date → Time source** → select **GPS**. The date/time will sync immediately and the satellite clock icon will appear on your dashboard.

### 4. (Optional / Experimental) Install Permanent Auto-Start Across Reboots
If you also want fresh GPS time syncs on every cold boot (e.g., for automatic DST transitions or after a battery disconnect):
1. Inside `SD/gps_fix/`, delete `live_antaris4_wnro.flag` and create an empty file named **`install_wnro_permanent.flag`**.
2. Insert the SD card into Slot 1, wait for **`PERMANENT FIX INSTALLED!`**, remove the SD card, and perform a **3-button MMI reboot** (`MENU + Center Knob + Upper-Right Soft Key`).
3. Wait ~1–2 minutes outdoors after reboot and verify navigation (`NAV`) and GPS time both work normally.
4. To remove cleanly at any time (or before a firmware update): delete `install_wnro_permanent.flag`, create empty **`uninstall_wnro.flag`**, and insert the SD card.

---

## All Flag Modes (`SD/gps_fix/`)

| Flag File | Status | What It Does | Persistent Writes |
| :--- | :--- | :--- | :--- |
| `live_antaris4_wnro.flag` *(default)* | **Live-verified (HW 41)** | Runs `vdev-flexgps_wnro` (`V8.2X`) purely in `/tmp` RAM + saves diagnostics & DB backup. Reverts to stock driver on reboot. | **None by script** *(selecting GPS in MMI menu afterward saves `currentClockSource = 3` in Cluster 17 EEPROM as normal)* |
| `install_wnro_permanent.flag` | **Experimental / untested cold-boot** | Installs reversible HW 41 ANTARIS 4 boot auto-start into `/HBpersistence/` (`Proc[51]` hook). | 3 files in `/HBpersistence/` only *(zero `ifs-root` / `efs-system` writes)* |
| `uninstall_wnro.flag` | **Experimental / untested on car** | Removes the 3 `/HBpersistence/` WNRO files and restores stock `/usr/bin/vdev-flexgps`. | Deletes only its 3 `/HBpersistence/` files |
| *(no flag)* | **Live-verified (zero-write path)** | Runs diagnostics + DB backup; queues `/HBpersistence/sqlite.xml` only if `331776`/`331777` DB offsets are missing. | None if offsets exist; native `sqlite.xml` only if missing |
| `diag_only.flag` | **Safe / read-only** | Forces 100% read-only diagnostics + DB backup to SD card. | **None** |
| `enable_gem.flag` | **Untested path** | Also queues Hidden Green Menu unlock (`4100 = 1`) via native `sqlite.xml`. | `DataPST.db` via `sqlite.xml` |
| `apply_wnro_test.flag` | **Experimental / untested on live HW 51/61/62** | RAM-only live test of `g5_wnro_2025.cfg` (`wknRollover = 2348`) for HW 51/61/62 u-blox G5/G6 units. | **None** |
| `restore.flag` | **Experimental / untested on car** | Checksum- & `PRAGMA integrity_check`-verified restore of `backup_original/DataPST.db` + `DataPST.crc`. | Restores `DataPST.db` + `DataPST.crc` |

---

## Evidence & Confirmed Vehicles

### Verified Live Vehicle Log Excerpt (2013 Audi A4 B8.5 TDI — HW 41)
Captured directly from `SD/gps_fix_report/` during live vehicle testing:
```text
SW Train        : HN+_EU_AU3G_K0942_3
Media mount     : /mnt/sdcard10t12
/etc/hwSample   : 1709128612 2 (ASCII "D1" = HW 41)
vdev-flexgps    : /usr/bin/vdev-flexgps -vv -c/dev/ser2 -d/hbsystem/multicore/navi/g

DataPST.db:
  TimeZoneOffset (ns=4, 331776)      : running=value 4 | boot=value 4
  DayLightSavingOffset (ns=4, 331777): running=value 1 | boot=value 1
  Hidden Green Menu (ns=4, 4100)     : running=value 1 | boot=value 1

sloginfo (after live swap):
  vdev-flexgps_wnro: process started PID=0x000FC022
  vdev-flexgps_wnro: Label: PL_qnx_vdev-flexgps_12504A ... Version: V8.2X
  vdev-flexgps_wnro: GPS firmware 500 detectet (0x1F4)
  vdev-flexgps_wnro: GPS config - use static version (Fw500)
  ndr: new GPS fix = 1
  ndr: new GPS fix = 3
```
**Observed vehicle result**: After ~1–2 minutes outdoors, **CAR → Setup MMI → Time/Date → Time source → GPS** became selectable, synced to the current 2026 date & time, illuminated the **satellite clock icon** on the instrument cluster, and persisted across a 5-hour parked sleep cycle.

### Confirmed Units (Community Reports Welcome!)
Only **one vehicle** has been live-tested so far. If you test this on another Audi MMI 3G+ unit (HW 41, or diagnostic reports from HW 21/31/51/61/62), please open a **GitHub Issue** with your `SD/gps_fix_report/run-*/summary.txt` (and optional dashboard/menu photos) so we can expand this table.

> **Privacy Notice Before Sharing Logs**: Only share `summary.txt` (not raw `sloginfo_full.txt` or `DataPST.db` backups), and review/scrub any text you post for personal or vehicle-identifying data such as **VIN**, **MMI/SD/device serial numbers**, **GPS coordinates**, **Bluetooth phone names/MAC addresses**, or **Wi-Fi SSIDs/credentials**.

| Vehicle | Software Train | HW Revision (`hwSample`) | Mode Tested | Result |
| :--- | :--- | :--- | :--- | :--- |
| 2013 Audi A4 B8.5 TDI | `HN+_EU_AU3G_K0942_3` | HW 41 (`D1`) | `live_antaris4_wnro.flag` (RAM-only) | Confirmed working (GPS Time un-greyed, synced, cluster icon ON, persisted after 5h parked) |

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
| `g5_wnro_2025.cfg` (experimental u-blox G5/G6 config) | `434325452 1725` |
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

This project is provided for educational and vehicle-preservation purposes under the MIT License (for original scripts, SH4 patcher, and documentation). It was specifically engineered and verified on **Audi MMI 3G+ `HN+_EU_AU3G_K0942_3` (HW 41)** and includes strict hardware (`hwSample = D1`) and checksum safety gates that abort cleanly on unsupported units. Always test in **RAM-only mode first** (`live_antaris4_wnro.flag`), and always uninstall any `/HBpersistence` hook (`uninstall_wnro.flag`) before performing a dealer service or firmware update. Use at your own risk.
