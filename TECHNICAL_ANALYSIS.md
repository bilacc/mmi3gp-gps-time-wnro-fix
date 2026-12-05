# Technical Root-Cause Analysis: Audi MMI 3G+ (`K0942`) GPS Time Greyed-Out & ANTARIS 4 Receiver Week-Window Rollover

This document summarizes the SH4 QNX 6.3.2 reverse-engineering findings from `HN+_EU_AU3G_K0942_3` (`8R0906961FC`, `MU9498`) and live vehicle validation on a **2013 Audi A4 B8.5 TDI (HW 41)**.

> Note: This issue is a **u-blox ANTARIS 4 firmware pivot-date week-window rollover** (1,024 weeks after `U500.gpb`'s April 12, 2006 / week `1370` compile epoch → expired **November 23, 2025**), distinct from the standard GPS broadcast epoch rollovers (April 2019 / November 2038). The `+7,168`-day (`+1,024`-week) hook in `vdev-flexgps_wnro` covers **`2025-11-23` through `2044-08-16`** (the upper `year < 2025` guard).

---

## 1. Why "Time source: GPS" Worked Before Reset — Then Permanently Greyed Out

Reverse-engineering `MMI3GApplication` (`ifs-root/41` and `ifs-root/61`) uncovered a two-part trap:

### A. The Menu Lockout Trap (`modifyClockViewOptions`, VA `0x0837a7ec`)
`MMI3GApplication` sets the `Time source` selector (`VO ClkSource`) enabled (`selectable = true`) **if and only if**:
```c
selectable = isGPSSignalValid() || (currentClockSource == 3 /* CLOCKSOURCE_GPS_CLOCK */);
```
- Before a factory reset or firmware reinstall, `currentClockSource` in Instrument Cluster (`17`) EEPROM was already `3` (`GPS`), which kept the menu option selectable even after `isGPSSignalValid()` dropped to `0`.
- A factory reset or reinstall reverts `currentClockSource` to `1` (`Quarz` / Manual). Once `currentClockSource != 3`, the option stays **permanently greyed out** until `isGPSSignalValid()` transitions to `1`.

### B. The `BARRIER_YEAR = 2009` Rejection (`VA 0x0837fea2`) & Nov 23, 2025 ANTARIS 4 WNRO
Inside `MMI3GApplication`'s `[Car][Clock]` handler for `Ndr::Sensors::GPS::DATE_TIME_FIX` (`0x00020674`):
```c
if (year <= 2008) { // BARRIER_YEAR = 2009
    setGPSSignalIsValid(0);
    return;
}
```
Meanwhile, MMI 3G+ hardware revisions ship with two different u-blox GPS receivers:

| Hardware Revision | GPS Receiver & Firmware | Firmware Compile Date (GPS Week) | 1024-Week Rollover Date | Supports `CFG-NAVX5` (`wknRollover`)? |
| :--- | :--- | :--- | :--- | :--- |
| **HW 31 / HW 41** (`hwSample = D1`) | u-blox **ANTARIS 4** (`ATR062x`, `U500.gpb` FW `5.00` / `0x1F4`) | **Apr 12, 2006** (Week `1370`) | **Nov 23, 2025** | **No** (ANTARIS 4 lacks `UBX-CFG-NAVX5`) |
| **HW 51 / HW 61 / HW 62** | u-blox **6** (`EXT_G51_CHIPSET_XTAL_PATCHED_603.bin`) | **Oct 15, 2009** (Week `1553`) | **May 2029** | **Yes** (`/etc/g5_1.7.cfg`) |

Because HW 41 ANTARIS 4 receivers rolled over on **November 23, 2025**:
- Positioning (`latitude/longitude`, `ndr: new GPS fix = 3`) continues to work normally.
- However, `UBX-NAV-TIMEUTC` outputs a date **1,024 weeks (7,168 days / ~19.62 years) in the past** — e.g., **December 5, 2026** becomes **April 21, 2007**.
- Because `2007 <= 2008`, `MMI3GApplication` rejects every `DATE_TIME_FIX` packet and keeps `isGPSSignalValid = 0` — locking out **Time source: GPS** permanently after any reset/reinstall. *(Even in late 2028 when the rolled-over year reaches `2009`, it would still set the car's calendar 19.6 years in the past.)*

### C. Secondary Cause: The 5-Indication Persistency Barrier (`VA 0x0837ff4e` & `0x08381a0c..0x08381bb4`)
Even with a valid `>= 2009` GPS date, `[Car][Clock]` requires **all 5 startup indications** in its barrier object (`this + 0x00d4`) before processing `DATE_TIME_FIX`:
1. `ID 0` — `per 3 0x0014001F`: Module `5F` / Green Menu `car -> system -> summer time`
2. `ID 1` — `per 4 0x00051000` (`331776`): `DataPST.db` `TimeZoneOffset`
3. `ID 2` — `per 4 0x00051001` (`331777`): `DataPST.db` `DayLightSavingOffset`
4. `ID 3` — Instrument Cluster `17` BAP/CDEF Clock status (must advertise GPS clock capability; otherwise logs `has NO GPS`)
5. `ID 4` — `per 3 0x00110001`: Module `5F` Coding Byte 16 `InternalModules` (`NAVI (Off)` bit 1 MUST be `0`)

If a factory reset/reinstall wipes `331776` or `331777` from `DataPST.db`, `MMI3GApplication` retries 5 times (`0x0838098a`) and gives up without setting the barrier bit. Our SD script automatically inspects both live (`/mnt/hmisql/DataPST.db`) and boot (`/HBpersistence/DataPST.db`) databases via verified `/fs/tmpfs` snapshots and only queues a native `/HBpersistence/sqlite.xml` import (`CDBXmlImport` with `Status="valid"`) if either row is actually missing.

---

## 2. The Exact QNX Driver Pipeline (`vdev-flexgps` → `/dev/flexgps` → `ndr`)

On HW 41 K0942, `mmi3g-srv-starter.cfg` launches:
```text
Proc[59]: /usr/bin/vdev-flexgps -vv -c/dev/ser2 -d/hbsystem/multicore/navi/g
Proc[53]: /usr/bin/ndr -hfs=/etc/hfs.cfg -e=lvm -e=disChina
```
Disassembling `vdev-flexgps` (`0x0804b720`, `0x08058500..0x080586d0`) and `ndr` (`0x0805cc80..0x0805cda0`, `0x0808ce80`, `0x0808d704`, `0x0808c62c`) revealed three crucial architectural facts:

1. **`ndr` automatically reconnects to `/dev/flexgps` every 1,000 ms** (`0x08066364..0x08066424`) if `vdev-flexgps` is restarted — meaning `vdev-flexgps` can be swapped live in RAM without touching or restarting `ndr` or `MMI3GApplication`.
2. **`vdev-flexgps` uses a single `resmgr_msgwrite` call** (`0x080585aa..0x080585b4`, literal pool `0x080586d0 = 0x0806af80`) to deliver every `FlexGpsDrvBody` telegram to `ndr`.
3. **Harman's proprietary `FlexGpsDrvBody.Daten` UBX layout** (proven from `ndr`'s checksum verifier at `0x0808d704` and `UbxNavTIMEUTC::parse` at `0x0808c62c`):
   ```c
   struct FlexGpsDrvBody {
       uint32_t AnzahlNutzdaten; // offset 0  (28 for TIMEUTC, 60 for SOL)
       uint16_t Typ;             // offset 4  (1 = NMEA, 2 = UBX)
       uint16_t SubTyp;          // offset 6
       uint32_t Checksumme;      // offset 8  (unused by ndr)
       uint32_t Timestamp;       // offset 12
       // Harman-UBX frame starts at offset 16 (r8):
       uint16_t seq_timestamp;   // r8 + 0..1 (raw 0xB5 0x62 sync bytes are stripped!)
       uint8_t  ubx_class;       // r8 + 2    (0x01 = NAV)
       uint8_t  ubx_id;          // r8 + 3    (0x21 = TIMEUTC, 0x06 = SOL)
       uint16_t ubx_len;         // r8 + 4..5 (20 or 52)
       uint8_t  ck_a;            // r8 + 6    (UBX Fletcher-8 CK_A)
       uint8_t  ck_b;            // r8 + 7    (UBX Fletcher-8 CK_B)
       uint8_t  payload[];       // r8 + 8..  (UBX payload bytes)
   };
   ```
   `ndr 0x0808d704` computes Fletcher-8 over `r8[2..5]` (`cls, id, lenL, lenH`) followed by `r8[8 .. 8+ubx_len-1]` (`payload`) and verifies it against `r8[6]` (`CK_A`) and `r8[7]` (`CK_B`).

---

## 3. The 372-Byte SH4-LE WNRO Hook (`vdev-flexgps_wnro`, Version `V8.2X`)

`tools/patch_vdev_flexgps_wnro.py` builds a reproducible, zero-segment-shift patch of stock K0942 HW 41 `vdev-flexgps` (344,064 bytes):

- **Cave location**: `0x0804b940..0x0804bac0` (384 bytes — formerly debug-only `FlexGPS_Telegramm_Show`, verified zero interior xrefs).
  - `0x0804b940`: 4-byte stub (`rts; mov #0, r0`) so both debug callers return `0` safely.
  - `0x0804b944..0x0804bab4`: 372-byte `wnro_hook(r4=ctp, r5=buf, r6=len, r7=0)`.
- **Single call-site redirect**: `0x080586d0` (`0x0806af80` → `0x0804b944`). `wnro_hook` preserves `r4..r15` and `pr`, then tail-jumps to `0x0806af80` (`resmgr_msgwrite`).
- **Exact transformations**:
  - `UBX-NAV-TIMEUTC` (`01 21`, `len == 20`): when `(valid & 7) != 0` and `2005 <= year < 2025`, adds exact Gregorian **`+7,168 days` (`+1,024 weeks`)** using a leap-year-aware month loop (exact for every year `2001..2099`) and recalculates `CK_A/CK_B` at `r8[6..7]`.
  - `UBX-NAV-SOL` (`01 06`, `len == 52`): when `1300 <= week < 2348`, adds **`+1,024` weeks** and recalculates `CK_A/CK_B`.
  - Already-valid dates (`year >= 2025`), invalid fixes, NMEA packets, and non-matching frames pass through 100% unmodified.
- **Exhaustive SH4 Emulation**: Every single date from `2005-01-01` through `2024-12-31` (**7,305 consecutive days**) is executed through the assembled SH4 machine code in Python and verified against `datetime.timedelta(weeks=1024)` + `ndr 0x0808d704` checksum + full register preservation.

---

## 4. Safe, Reversible Boot Persistence (`/HBpersistence` Only — Zero `ifs-root` Modification)

K0942 `mmi3g-srv-starter.cfg` includes a built-in background boot hook (`Proc[51]`):
```xml
<Process>
  <Number>51</Number>
  <Name>if-test</Name>
  <Args>-f /HBpersistence/ja_JP  /HBpersistence/replacedialog.sh</Args>
  <StartParam>BACKGROUND</StartParam>
  <OnTerminate>IGNORE_ALL</OnTerminate>
  <ProvidesInterface>54</ProvidesInterface>
</Process>
```
Zero system processes depend on Interface `54`. When `install_wnro_permanent.flag` is used:
1. Only 3 files are written to writable `/HBpersistence/` (`/HBpersistence/vdev-flexgps_wnro`, `/HBpersistence/replacedialog.sh`, and empty trigger `/HBpersistence/ja_JP` — unused on EU units).
2. `replacedialog.sh` immediately forks a background helper and returns `0` in <10 ms (zero boot delay).
3. After 25 seconds, the helper verifies `/etc/hwSample` (`1709128612 2` = HW 41 `D1`) and the exact POSIX `cksum` (`2207938543 344064`), copies `vdev-flexgps_wnro` into `/tmp` (so `/HBpersistence` is never held locked), swaps out stock `vdev-flexgps`, and automatically restores stock `/usr/bin/vdev-flexgps` if startup fails.

---

## 5. SD Card Auto-Run & `proc_scriptlauncher` Notes

- K0942 runs `/bin/proc_scriptlauncher -i 30 -p /dev/shmem/copie_scr.sh` using the standard Harman/Becker PRNG XOR (`seed = 0x001BE3AC`, first step `0xFF1CF1E3`).
- `vdev-medialaunch` mounts SD cards **read-only** at `/mnt/sdcard10t12` / `/mnt/sdcard20t12` (or `t11`/`t6`) and **requires an MBR partition table + FAT32**. GPT-formatted SD cards are ignored by QNX 6.3.2 (`fs-dos` only sees protective MBR `0xEE`).
