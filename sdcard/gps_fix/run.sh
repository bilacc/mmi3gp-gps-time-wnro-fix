#!/bin/ksh
# ==============================================================================
# Audi MMI 3G+ (HN+_EU_AU3G_K0942_3 / MU9498) GPS Time Fix & Diagnostic Script
# Target: 2013 Audi A4 B8.5 TDI (safe for HW 41 / 51 / 61 / 62)
#
# Hybrid hardened design (100% safe, reversible, with MMI visual feedback):
#   - Verifies exact K0942 POSIX cksum of sqlite3, showScreen, & MMI3GApplication
#   - Shows live 800x480 status screens on MMI display (Working / Queued / Diag / Error)
#   - Reads DataPST.db ONLY from verified /fs/tmpfs snapshots (PRAGMA integrity_check)
#     so it NEVER contends with live MMI3GApplication DB locks
#   - Preserves an untouched, checksum-verified backup in SD/gps_fix_report/backup_original/
#   - Saves full per-run diagnostics in SD/gps_fix_report/run-<pid>/ (never overwrites!)
#   - Automatically queues a minimal, atomic /HBpersistence/sqlite.xml ONLY IF
#     TimeZoneOffset (331776) or DayLightSavingOffset (331777) is missing
#     (leaves existing Green Menu / 4100 untouched unless enable_gem.flag is set!)
#   - Optional flag files in SD/gps_fix/:
#       diag_only.flag       : Force 100% read-only diagnostic mode (never write XML)
#       enable_gem.flag      : Also include Green Menu unlock (key 4100=1) if not set
#       apply_wnro_test.flag : Live-test patched g5_wnro_2025.cfg (wknRollover=2348)
#                              on HW 51/61/62 u-blox G5/G6 (temporary until reboot)
#       restore.flag         : Verify & restore backup_original DataPST.db + DataPST.crc
# ==============================================================================

PATH=/bin:/usr/bin:/sbin
LC_ALL=C
export PATH LC_ALL
umask 077

# ------------------------------------------------------------------------------
# 1. LOCATE AND REMOUNT SD / USB MEDIA READ-WRITE
#    On MMI 3G+ K0942, vdev-medialaunch mounts SD slots at /mnt/sdcard10t12,
#    /mnt/sdcard20t12, /mnt/sdcard10t11, /mnt/sdcard10t6, /mnt/umass*, etc.
#    and passes the exact mount path as $1 via proc_scriptlauncher.
# ------------------------------------------------------------------------------
SD=${1:-}
if [ -z "$SD" ] || [ ! -f "$SD/gps_fix/run.sh" ]; then
    SD=""
    for p in /mnt/sdcard10* /mnt/sdcard20* /mnt/umass* /fs/sd0 /fs/sd1 /fs/usb0 /fs/usb1; do
        if [ -f "$p/gps_fix/run.sh" ]; then
            SD="$p"
            break
        fi
    done
fi
[ -n "$SD" ] && [ -f "$SD/gps_fix/run.sh" ] || exit 1

KIT="$SD/gps_fix"
PERSIST="/HBpersistence"
LIVE_DB="/mnt/hmisql/DataPST.db"
FLASH_DB="$PERSIST/DataPST.db"
FLASH_CRC="$PERSIST/DataPST.crc"
IMPORT="$PERSIST/sqlite.xml"
APP="/mnt/ifs-root/usr/apps/MMI3GApplication"
if [ ! -f "$APP" ]; then
    APP="/usr/apps/MMI3GApplication"
fi
TMP="/fs/tmpfs"
if [ ! -d "$TMP" ]; then
    TMP="/tmp"
fi

mount -u "$SD" 2>/dev/null || mount -u -w "$SD" 2>/dev/null

# ------------------------------------------------------------------------------
# 2. CHECKSUM HELPER & VISUAL FEEDBACK (showScreen)
# ------------------------------------------------------------------------------
fingerprint() {
    sums=$(cksum < "$1") || return 1
    # QNX cksum pads columns; word-splitting normalizes to "<crc> <bytes>"
    set -- $sums
    [ "$#" -ge 2 ] || return 1
    echo "$1 $2"
}

same_file() {
    left_sum=$(fingerprint "$1") && right_sum=$(fingerprint "$2") && [ "$left_sum" = "$right_sum" ]
}

LOCK="$TMP/gps-time-fix.lock"
BASE="$TMP/gps-time-$$"
SQLITE="/tmp/gpsfix-sqlite-$$"
SHOWSCR="/tmp/gpsfix-showScreen-$$"
SCR_PNG="/tmp/gpsfix-screen-$$.png"
STAGED=""
SHOWSCR_PID=""
LOCK_HELD="no"

stop_screen() {
    if [ -n "$SHOWSCR_PID" ]; then
        kill "$SHOWSCR_PID" 2>/dev/null
        SHOWSCR_PID=""
    fi
    slay -f "gpsfix-showScreen-$$" 2>/dev/null
}

show_png() {
    stop_screen
    if [ -x "$SHOWSCR" ] && [ -f "$1" ]; then
        cp "$1" "$SCR_PNG" 2>/dev/null
        chmod 644 "$SCR_PNG" 2>/dev/null
        "$SHOWSCR" "$SCR_PNG" >/dev/null 2>&1 &
        SHOWSCR_PID=$!
    fi
}

cleanup() {
    stop_screen
    rm -f "$BASE.live" "$BASE.flash" "$BASE.crc" "$BASE.slog" "$BASE.pidin" \
          "$SQLITE" "$SHOWSCR" "$SCR_PNG" 2>/dev/null
    if [ "$LOCK_HELD" = "yes" ]; then
        rm -f "$LOCK" 2>/dev/null
    fi
    if [ -n "$STAGED" ]; then
        rm -f "$STAGED" 2>/dev/null
    fi
}

trap cleanup 0
trap 'exit 1' 1 2 15

# Stage and verify showScreen FIRST so user always gets visual feedback
if [ -f "$KIT/tools/showScreen" ]; then
    if cp "$KIT/tools/showScreen" "$SHOWSCR" 2>/dev/null &&
       [ "$(fingerprint "$SHOWSCR" 2>/dev/null)" = "3588528635 75502" ] &&
       chmod 700 "$SHOWSCR" 2>/dev/null; then
        show_png "$KIT/screens/working.png"
    else
        rm -f "$SHOWSCR" 2>/dev/null
    fi
fi

# Verify SD is writable and create unique per-run report directory
REPORT_ROOT="$SD/gps_fix_report"
mkdir -p "$REPORT_ROOT" 2>/dev/null
report="$REPORT_ROOT/run-$$"
while [ -d "$report" ]; do
    report="$report.1"
done
if ! mkdir "$report" 2>/dev/null; then
    show_png "$KIT/screens/error.png"
    sleep 10
    exit 1
fi

SUMMARY="$report/summary.txt"
LOG="$report/run.log"
ORIG_BKP="$REPORT_ROOT/backup_original"
: > "$LOG" 2>/dev/null || {
    show_png "$KIT/screens/error.png"
    sleep 10
    exit 1
}

log() {
    echo "$1" >> "$LOG"
}

finish() {
    # $1 = message, $2 = exit code, $3 = screen png (done / diag_ok / error)
    { echo ""; echo "RESULT: $1"; } >> "$SUMMARY" 2>/dev/null
    log "FINISH ($2): $1"
    show_png "$KIT/screens/$3.png"
    sleep 10
    exit "$2"
}

# Reserve single-instance lockfile
if ! (set -C; : > "$LOCK") 2>> "$LOG"; then
    echo "MMI 3G+ K0942 GPS Time Fix" > "$SUMMARY"
    finish "Another instance is running or lockfile stale ($LOCK). Reboot MMI and retry." 1 error
fi
LOCK_HELD="yes"

# ------------------------------------------------------------------------------
# 3. SYSTEM, FIRMWARE, & LIVE GPS / CLOCK DIAGNOSTICS
# ------------------------------------------------------------------------------
APP_FP=$(fingerprint "$APP" 2>> "$LOG")
APP_MATCH="no"
HW_BUILD="unknown"
case "$APP_FP" in
    "4292410397 10702848") APP_MATCH="yes"; HW_BUILD="K0942 HW 41 (9498)" ;;
    "1932895092 10702848") APP_MATCH="yes"; HW_BUILD="K0942 HW 61 (9498-F1/F2)" ;;
esac

SWTRAIN=""
if [ -r /dev/shmem/sw_trainname.txt ]; then
    SWTRAIN=$(cat /dev/shmem/sw_trainname.txt 2>/dev/null)
fi

uname -a > "$report/sysinfo.txt" 2>> "$LOG"
echo "--- SW Train ---" >> "$report/sysinfo.txt"
echo "${SWTRAIN:-unknown}" >> "$report/sysinfo.txt"
echo "--- Media Mount ---" >> "$report/sysinfo.txt"
echo "$SD" >> "$report/sysinfo.txt"
mount >> "$report/sysinfo.txt" 2>> "$LOG"
echo "--- QNX Date ---" >> "$report/sysinfo.txt"
date >> "$report/sysinfo.txt" 2>> "$LOG"
echo "--- MMI3GApplication cksum ---" >> "$report/sysinfo.txt"
echo "$APP_FP ($HW_BUILD)" >> "$report/sysinfo.txt"
echo "--- /etc/version & /etc/imageInfo ---" >> "$report/sysinfo.txt"
for vf in /etc/version /etc/version/* /etc/imageInfo /etc/imageInfo/*; do
    if [ -f "$vf" ]; then
        echo "[$vf]" >> "$report/sysinfo.txt"
        cat "$vf" >> "$report/sysinfo.txt" 2>> "$LOG"
        echo "" >> "$report/sysinfo.txt"
    fi
done
if [ -r /etc/hwSample ]; then
    echo "--- /etc/hwSample ---" >> "$report/sysinfo.txt"
    ls -l /etc/hwSample >> "$report/sysinfo.txt" 2>> "$LOG"
    cksum /etc/hwSample >> "$report/sysinfo.txt" 2>> "$LOG"
    cp /etc/hwSample "$report/hwSample.bin" 2>> "$LOG"
fi

GPS_PROC=""
if pidin arg > "$report/pidin_arg.txt" 2>> "$LOG"; then
    grep "vdev-flexgps" "$report/pidin_arg.txt" > "$report/gps_driver.txt" 2>/dev/null
    GPS_PROC=$(cat "$report/gps_driver.txt" 2>/dev/null)
fi

if sloginfo > "$report/sloginfo_full.txt" 2>> "$LOG"; then
    grep -Ei '\[Car\]\[Clock\]|BARRIER_YEAR|DATE_TIME_FIX|TIMEUTC|FlexGPS|CDBXmlImport|CCarDeviceList|CIOCPresCtrlPersistence|PPC:|Kombi|ClockSource|CDEF|Ndr' \
        "$report/sloginfo_full.txt" > "$report/sloginfo_clock_gps.txt" 2>/dev/null
fi

for prev_imp in "$PERSIST"/syslog/sqlite_import_*; do
    if [ -f "$prev_imp" ]; then
        cp "$prev_imp" "$report/" 2>> "$LOG"
    fi
done

BARRIER_HITS=$(grep -c "BARRIER_YEAR" "$report/sloginfo_clock_gps.txt" 2>/dev/null)
PERS_ERR_HITS=$(grep -c "received persistency error" "$report/sloginfo_clock_gps.txt" 2>/dev/null)
NO_GPS_HITS=$(grep -c "has NO GPS" "$report/sloginfo_clock_gps.txt" 2>/dev/null)
XML_PENDING="no"
if [ -e "$IMPORT" ] || [ -L "$IMPORT" ]; then
    XML_PENDING="yes"
fi

{
    echo "======================================================================"
    echo "Audi MMI 3G+ K0942 GPS Time Fix & Diagnostic Report"
    echo "======================================================================"
    echo "MMI system time : $(date 2>/dev/null)"
    echo "SW Train        : ${SWTRAIN:-unknown}"
    echo "Media mount     : $SD"
    echo "Firmware match  : $APP_MATCH ($HW_BUILD)"
    echo "XML pending     : $XML_PENDING"
    echo ""
    echo "1. GPS DRIVER & SLOGINFO CLUES"
    echo "------------------------------"
    echo "vdev-flexgps    : $GPS_PROC"
    echo "  (-g/etc/g5_1.7.cfg present -> HW 51/61/62 u-blox G5/G6)"
    echo "  (no -g flag                -> HW 31/41 ANTARIS 4 U500.gpb)"
    echo "BARRIER_YEAR (<2009) hits      : ${BARRIER_HITS:-0}"
    echo "Persistency error hits         : ${PERS_ERR_HITS:-0}"
    echo "has NO GPS (Cluster 17) hits   : ${NO_GPS_HITS:-0}"
} > "$SUMMARY" || finish "Could not write summary.txt." 1 error

# ------------------------------------------------------------------------------
# 4. VERIFY AND STAGE GENUINE K0942 SQLITE3 BINARY
# ------------------------------------------------------------------------------
if ! cp "$KIT/tools/sqlite3" "$SQLITE" 2>> "$LOG" ||
   [ "$(fingerprint "$SQLITE" 2>> "$LOG")" != "2566838270 447303" ] ||
   ! chmod 700 "$SQLITE" 2>> "$LOG"; then
    finish "K0942 sqlite3 checksum verification failed. No changes were made." 1 error
fi

# ------------------------------------------------------------------------------
# 5. OPTIONAL MODE: SAFE RESTORE (if SD/gps_fix/restore.flag exists)
# ------------------------------------------------------------------------------
if [ -f "$KIT/restore.flag" ]; then
    log "RESTORE MODE requested via restore.flag"
    if [ ! -s "$ORIG_BKP/DataPST.db" ] || [ ! -s "$ORIG_BKP/DataPST.crc" ]; then
        finish "Backup files missing in $ORIG_BKP. Cannot restore." 1 error
    fi
    chk=$("$SQLITE" -batch -noheader -init /dev/null "$ORIG_BKP/DataPST.db" "PRAGMA integrity_check;" 2>> "$LOG")
    if [ "$chk" != "ok" ]; then
        finish "Backup DataPST.db failed PRAGMA integrity_check ($chk). Restore aborted." 1 error
    fi
    rm -f "$IMPORT" /HBpersistence/g5_wnro_2025.cfg 2>> "$LOG"
    if cp "$ORIG_BKP/DataPST.db" "$PERSIST/.restore-db-$$" 2>> "$LOG" &&
       same_file "$ORIG_BKP/DataPST.db" "$PERSIST/.restore-db-$$" &&
       cp "$ORIG_BKP/DataPST.crc" "$PERSIST/.restore-crc-$$" 2>> "$LOG" &&
       same_file "$ORIG_BKP/DataPST.crc" "$PERSIST/.restore-crc-$$"; then
        chmod 644 "$PERSIST/.restore-db-$$" "$PERSIST/.restore-crc-$$" 2>/dev/null
        mv -f "$PERSIST/.restore-db-$$" "$FLASH_DB" 2>> "$LOG"
        mv -f "$PERSIST/.restore-crc-$$" "$FLASH_CRC" 2>> "$LOG"
        finish "RESTORE COMPLETE. Remove restore.flag, eject SD, and 3-button reboot MMI." 0 done
    else
        rm -f "$PERSIST/.restore-db-$$" "$PERSIST/.restore-crc-$$" 2>/dev/null
        finish "Restore copy verification failed. Check run.log." 1 error
    fi
fi

# ------------------------------------------------------------------------------
# 6. SAFE SNAPSHOT & INTEGRITY CHECK OF BOTH DATAPST DATABASES
# ------------------------------------------------------------------------------
snapshot_db() {
    src=$1
    dst=$2
    [ -s "$src" ] && [ ! -s "$src-journal" ] && [ ! -s "$src-wal" ] || return 1
    before=$(fingerprint "$src") && cp "$src" "$dst" || return 1
    after=$(fingerprint "$src") && copied=$(fingerprint "$dst") || return 1
    [ "$before" = "$after" ] && [ "$before" = "$copied" ] &&
        [ ! -s "$src-journal" ] && [ ! -s "$src-wal" ]
}

read_int_key() {
    "$SQLITE" -batch -noheader -init /dev/null "$1" \
        "SELECT CASE WHEN count(*)=0 THEN 'missing' WHEN count(*)=1 AND typeof(max(pst_value))='integer' THEN 'value ' || max(pst_value) ELSE 'invalid' END FROM tb_intvalues WHERE pst_namespace=$2 AND pst_key=$3;"
}

inspect_db() {
    snapshot_db "$1" "$2" || return 1
    checked=$("$SQLITE" -batch -noheader -init /dev/null "$2" "PRAGMA integrity_check;") || return 1
    [ "$checked" = "ok" ] || return 1
    tz=$(read_int_key "$2" 4 331776) &&
    dst=$(read_int_key "$2" 4 331777) &&
    gem=$(read_int_key "$2" 4 4100) || return 1
    case "$tz" in missing|"value "*) ;; *) return 1 ;; esac
    case "$dst" in missing|"value "*) ;; *) return 1 ;; esac
}

live_tz="unknown"; live_dst="unknown"; live_gem="unknown"
flash_tz="unknown"; flash_dst="unknown"; flash_gem="unknown"

if inspect_db "$LIVE_DB" "$BASE.live" 2>> "$LOG"; then
    live_tz="$tz"; live_dst="$dst"; live_gem="$gem"
    "$SQLITE" -batch -noheader -init /dev/null "$BASE.live" \
        "SELECT pst_namespace, pst_key, pst_value FROM tb_intvalues WHERE (pst_namespace=4 AND pst_key IN (4100,4103,331776,331777)) OR pst_namespace=3 ORDER BY pst_namespace, pst_key;" \
        > "$report/datapst_live_keys.txt" 2>> "$LOG"
else
    log "WARNING: Could not capture stable snapshot of $LIVE_DB"
fi

if inspect_db "$FLASH_DB" "$BASE.flash" 2>> "$LOG"; then
    flash_tz="$tz"; flash_dst="$dst"; flash_gem="$gem"
    "$SQLITE" -batch -noheader -init /dev/null "$BASE.flash" \
        "SELECT pst_namespace, pst_key, pst_value FROM tb_intvalues WHERE (pst_namespace=4 AND pst_key IN (4100,4103,331776,331777)) OR pst_namespace=3 ORDER BY pst_namespace, pst_key;" \
        > "$report/datapst_flash_keys.txt" 2>> "$LOG"
else
    log "WARNING: Could not capture stable snapshot of $FLASH_DB"
fi

# Always preserve untouched checksum-verified backup of boot DataPST.db + DataPST.crc (written once!)
if [ ! -f "$ORIG_BKP/DataPST.db" ] && [ -s "$BASE.flash" ] && [ -s "$FLASH_CRC" ]; then
    if mkdir -p "$ORIG_BKP" 2>> "$LOG" &&
       cp "$FLASH_CRC" "$BASE.crc" 2>> "$LOG" &&
       same_file "$FLASH_CRC" "$BASE.crc" &&
       same_file "$FLASH_DB" "$BASE.flash" &&
       cp "$BASE.flash" "$ORIG_BKP/DataPST.db" 2>> "$LOG" &&
       cp "$BASE.crc" "$ORIG_BKP/DataPST.crc" 2>> "$LOG" &&
       same_file "$BASE.flash" "$ORIG_BKP/DataPST.db" &&
       same_file "$BASE.crc" "$ORIG_BKP/DataPST.crc"; then
        log "Verified original backup saved to $ORIG_BKP"
    else
        rm -f "$ORIG_BKP/DataPST.db" "$ORIG_BKP/DataPST.crc" 2>/dev/null
        log "WARNING: Could not verify original backup copy"
    fi
fi

{
    echo ""
    echo "2. DATAPST.DB CLOCK & GREEN MENU STATE"
    echo "--------------------------------------"
    echo "TimeZoneOffset (ns=4, 331776)      : running=$live_tz | boot=$flash_tz"
    echo "DayLightSavingOffset (ns=4, 331777): running=$live_dst | boot=$flash_dst"
    echo "Hidden Green Menu (ns=4, 4100)     : running=$live_gem | boot=$flash_gem"
} >> "$SUMMARY"

# ------------------------------------------------------------------------------
# 7A0. OPTIONAL MODE: UNINSTALL PERMANENT ANTARIS 4 WNRO AUTO-START
#      (uninstall_wnro.flag)
# ------------------------------------------------------------------------------
if [ -f "$KIT/uninstall_wnro.flag" ]; then
    log "UNINSTALL MODE requested via uninstall_wnro.flag"
    rm -f "$PERSIST/ja_JP" "$PERSIST/vdev-flexgps_wnro" "$PERSIST/.vdev-flexgps_wnro."* 2>> "$LOG"
    if [ -f "$PERSIST/replacedialog.sh" ]; then
        if grep "MMI3GP_WNRO_BOOT_HOOK" "$PERSIST/replacedialog.sh" >/dev/null 2>&1; then
            rm -f "$PERSIST/replacedialog.sh" 2>> "$LOG"
            log "Removed our /HBpersistence/replacedialog.sh"
        else
            log "Left existing non-WNRO /HBpersistence/replacedialog.sh untouched"
        fi
    fi
    slay -f vdev-flexgps_wnro 2>/dev/null
    rm -f /tmp/vdev-flexgps_wnro 2>/dev/null
    sleep 1
    if [ "$(pidin arg 2>/dev/null | grep -c '/usr/bin/vdev-flexgps')" = "0" ]; then
        /usr/bin/vdev-flexgps -vv -c/dev/ser2 -d/hbsystem/multicore/navi/g </dev/null >/dev/null 2>&1 &
    fi
    finish "PERMANENT WNRO FIX UNINSTALLED. Removed /HBpersistence auto-start files and restored stock vdev-flexgps." 0 wnro_uninstalled
fi

# ------------------------------------------------------------------------------
# 7A1. OPTIONAL MODE: PERMANENT REVERSIBLE ANTARIS 4 (+1024-WK) AUTO-START
#      (install_wnro_permanent.flag)
#      - Zero ifs-root / efs-system / DataPST.db modification!
#      - Installs 3 small files in writable /HBpersistence/ using K0942's native
#        Proc[51] hook: if-test -f /HBpersistence/ja_JP /HBpersistence/replacedialog.sh
#      - Auto-verifies cksum on every boot, runs from /tmp (never locks flash),
#        and auto-restarts stock vdev-flexgps if anything ever fails.
#      - 100% removable via SD/gps_fix/uninstall_wnro.flag.
# ------------------------------------------------------------------------------
if [ -f "$KIT/install_wnro_permanent.flag" ]; then
    log "PERMANENT ANTARIS 4 WNRO INSTALL requested via install_wnro_permanent.flag"
    HAS_G5_P=$(echo "$GPS_PROC" | grep -c "g5_1.7.cfg")
    HW_FP=$(fingerprint /etc/hwSample 2>> "$LOG")
    if [ "$HAS_G5_P" != "0" ]; then
        finish "Permanent ANTARIS 4 install aborted: car uses g5_1.7.cfg (u-blox 5/6), not ANTARIS 4." 1 error
    fi
    if [ "$HW_FP" != "1709128612 2" ]; then
        finish "Permanent ANTARIS 4 install safety stop: /etc/hwSample ($HW_FP) is not HW 41 (D1)." 1 error
    fi
    if [ ! -f "$KIT/tools/vdev-flexgps_wnro" ] ||
       [ "$(fingerprint "$KIT/tools/vdev-flexgps_wnro" 2>> "$LOG")" != "2207938543 344064" ]; then
        finish "SD vdev-flexgps_wnro checksum mismatch. Install aborted safely." 1 error
    fi
    # Check if an unrelated replacedialog.sh already exists; if so, back it up and abort safely
    if [ -f "$PERSIST/replacedialog.sh" ]; then
        if ! grep "MMI3GP_WNRO_BOOT_HOOK" "$PERSIST/replacedialog.sh" >/dev/null 2>&1; then
            mkdir -p "$ORIG_BKP" 2>/dev/null
            cp "$PERSIST/replacedialog.sh" "$ORIG_BKP/replacedialog.sh.orig" 2>> "$LOG"
            finish "Found an existing non-WNRO /HBpersistence/replacedialog.sh (backed up to backup_original/). Install aborted safely." 1 error
        fi
    fi
    # 1. Stage and checksum-verify /HBpersistence/vdev-flexgps_wnro
    P_BIN_TMP="$PERSIST/.vdev-flexgps_wnro.$$"
    P_BIN="$PERSIST/vdev-flexgps_wnro"
    rm -f "$P_BIN_TMP" 2>/dev/null
    if ! cp "$KIT/tools/vdev-flexgps_wnro" "$P_BIN_TMP" 2>> "$LOG" ||
       [ "$(fingerprint "$P_BIN_TMP" 2>> "$LOG")" != "2207938543 344064" ] ||
       ! chmod 755 "$P_BIN_TMP" 2>> "$LOG" ||
       ! mv -f "$P_BIN_TMP" "$P_BIN" 2>> "$LOG" ||
       [ "$(fingerprint "$P_BIN" 2>> "$LOG")" != "2207938543 344064" ]; then
        rm -f "$P_BIN_TMP" 2>/dev/null
        finish "Failed to verify /HBpersistence/vdev-flexgps_wnro copy. Install aborted safely." 1 error
    fi
    # 2. Stage and verify /HBpersistence/replacedialog.sh (exits 0 immediately; swaps driver after 25s in bg)
    P_HOOK_TMP="$PERSIST/.replacedialog.$$"
    P_HOOK="$PERSIST/replacedialog.sh"
    cat <<'HOOK_EOF' > "$P_HOOK_TMP"
#!/bin/ksh
# MMI3GP_WNRO_BOOT_HOOK - Audi MMI 3G+ K0942 HW41 ANTARIS 4 (+1024-week) WNRO auto-start
# Safe, self-verifying, runs from /tmp so /HBpersistence is never locked, auto-fallback to stock.
PATH=/bin:/usr/bin:/sbin:/usr/sbin
export PATH

(
    trap '' 1
    sleep 25
    BIN="/HBpersistence/vdev-flexgps_wnro"
    TMPBIN="/tmp/vdev-flexgps_wnro"
    [ -f "$BIN" ] || exit 0
    set -- $(cksum < /etc/hwSample 2>/dev/null)
    [ "$1 $2" = "1709128612 2" ] || exit 0
    set -- $(cksum < "$BIN" 2>/dev/null)
    [ "$1 $2" = "2207938543 344064" ] || exit 0
    if [ "$(pidin arg 2>/dev/null | grep -c 'vdev-flexgps_wnro')" != "0" ]; then
        exit 0
    fi
    rm -f "$TMPBIN" 2>/dev/null
    cp "$BIN" "$TMPBIN" 2>/dev/null || exit 0
    set -- $(cksum < "$TMPBIN" 2>/dev/null)
    if [ "$1 $2" != "2207938543 344064" ]; then
        rm -f "$TMPBIN" 2>/dev/null
        exit 0
    fi
    chmod 755 "$TMPBIN" 2>/dev/null || exit 0
    slay -f vdev-flexgps 2>/dev/null
    sleep 1
    "$TMPBIN" -vv -c/dev/ser2 -d/hbsystem/multicore/navi/g </dev/null >/dev/null 2>&1 &
    sleep 6
    if [ "$(pidin arg 2>/dev/null | grep -c 'vdev-flexgps_wnro')" = "0" ]; then
        rm -f "$TMPBIN" 2>/dev/null
        /usr/bin/vdev-flexgps -vv -c/dev/ser2 -d/hbsystem/multicore/navi/g </dev/null >/dev/null 2>&1 &
    fi
) </dev/null >/dev/null 2>&1 &
exit 0
HOOK_EOF
    if [ ! -s "$P_HOOK_TMP" ] || ! chmod 755 "$P_HOOK_TMP" 2>> "$LOG" ||
       ! mv -f "$P_HOOK_TMP" "$P_HOOK" 2>> "$LOG" || [ ! -x "$P_HOOK" ]; then
        rm -f "$P_HOOK_TMP" "$P_BIN" 2>/dev/null
        finish "Failed to stage /HBpersistence/replacedialog.sh. Rolled back cleanly." 1 error
    fi
    # 3. Create Proc[51] trigger marker /HBpersistence/ja_JP (unused on EU units)
    if ! (echo "MMI3GP_WNRO_BOOT_HOOK" > "$PERSIST/ja_JP") 2>> "$LOG" ||
       ! chmod 644 "$PERSIST/ja_JP" 2>> "$LOG"; then
        rm -f "$PERSIST/ja_JP" "$P_HOOK" "$P_BIN" 2>/dev/null
        finish "Failed to create /HBpersistence/ja_JP trigger. Rolled back cleanly." 1 error
    fi
    # 4. Also activate live right now if not already running V8.2X
    if [ "$(pidin arg 2>/dev/null | grep -c 'vdev-flexgps_wnro')" = "0" ]; then
        rm -f /tmp/vdev-flexgps_wnro 2>/dev/null
        cp "$P_BIN" /tmp/vdev-flexgps_wnro 2>> "$LOG"
        chmod 755 /tmp/vdev-flexgps_wnro 2>/dev/null
        slay -f vdev-flexgps 2>/dev/null
        sleep 1
        /tmp/vdev-flexgps_wnro -vv -c/dev/ser2 -d/hbsystem/multicore/navi/g </dev/null >/dev/null 2>&1 &
        sleep 5
    fi
    ls -l "$P_BIN" "$P_HOOK" "$PERSIST/ja_JP" > "$report/permanent_install_files.txt" 2>> "$LOG"
    {
        echo ""
        echo "4. PERMANENT ANTARIS 4 (+1024-WEEK) AUTO-START INSTALLED"
        echo "--------------------------------------------------------"
        echo "Binary          : $P_BIN (cksum 2207938543 344064)"
        echo "Boot hook       : $P_HOOK (Proc[51] if-test -f /HBpersistence/ja_JP)"
        echo "Trigger file    : $PERSIST/ja_JP"
        echo "System flash    : UNTOUCHED (zero ifs-root / efs-system / DataPST changes)"
        echo "Uninstall       : Place empty SD/gps_fix/uninstall_wnro.flag and insert SD."
    } >> "$SUMMARY"
    finish "PERMANENT WNRO AUTO-START INSTALLED SAFELY IN /HBpersistence! Remove SD card and do a 3-button MMI reboot to verify automatic GPS Time sync." 0 wnro_installed
fi

# ------------------------------------------------------------------------------
# 7A2. OPTIONAL MODE: LIVE RAM-ONLY ANTARIS 4 (+1024-WEEK) WNRO FIX TEST
#     (live_antaris4_wnro.flag)
#     - Runs strictly from /tmp/vdev-flexgps_wnro in RAM (ZERO flash writes!)
#     - Patches UBX-NAV-TIMEUTC (+7168 days) & UBX-NAV-SOL (+1024 weeks) on the
#       fly for HW 41 ANTARIS 4 FW 5.00 (2007-04-21 -> 2026-12-05).
#     - ndr automatically reopens /dev/flexgps within 1000ms.
#     - Reverts 100% automatically to stock /usr/bin/vdev-flexgps on reboot.
# ------------------------------------------------------------------------------
if [ -f "$KIT/live_antaris4_wnro.flag" ]; then
    log "LIVE ANTARIS 4 WNRO TEST requested via live_antaris4_wnro.flag"
    HAS_G5_A4=$(echo "$GPS_PROC" | grep -c "g5_1.7.cfg")
    HW_FP=$(fingerprint /etc/hwSample 2>> "$LOG")
    if [ "$HAS_G5_A4" != "0" ]; then
        finish "live_antaris4_wnro.flag skipped: car is using g5_1.7.cfg (u-blox 5/6), not ANTARIS 4." 1 error
    fi
    if [ "$HW_FP" != "1709128612 2" ]; then
        finish "live_antaris4_wnro.flag safety stop: /etc/hwSample ($HW_FP) is not HW 41 (D1)." 1 error
    fi
    if [ ! -f "$KIT/tools/vdev-flexgps_wnro" ]; then
        finish "vdev-flexgps_wnro missing from SD/gps_fix/tools/." 1 error
    fi
    WNRO_STAGE="/tmp/vdev-flexgps_wnro_$$"
    WNRO_BIN="/tmp/vdev-flexgps_wnro"
    rm -f "$WNRO_STAGE" 2>/dev/null
    if ! cp "$KIT/tools/vdev-flexgps_wnro" "$WNRO_STAGE" 2>> "$LOG" ||
       [ "$(fingerprint "$WNRO_STAGE" 2>> "$LOG")" != "2207938543 344064" ] ||
       ! chmod 755 "$WNRO_STAGE" 2>> "$LOG"; then
        rm -f "$WNRO_STAGE" 2>/dev/null
        finish "vdev-flexgps_wnro checksum verification failed. No changes made." 1 error
    fi
    log "Verified $WNRO_STAGE (2207938543 344064), restarting GPS driver in RAM..."
    slay -f vdev-flexgps 2>/dev/null
    slay -f vdev-flexgps_wnro 2>/dev/null
    sleep 1
    rm -f "$WNRO_BIN" 2>/dev/null
    mv -f "$WNRO_STAGE" "$WNRO_BIN" 2>> "$LOG"
    "$WNRO_BIN" -vv -c/dev/ser2 -d/hbsystem/multicore/navi/g </dev/null >/dev/null 2>&1 &
    sleep 6
    pidin arg > "$report/pidin_after_wnro.txt" 2>> "$LOG"
    sloginfo > "$report/sloginfo_after_wnro.txt" 2>> "$LOG"
    WNRO_UP=$(grep -c "vdev-flexgps_wnro" "$report/pidin_after_wnro.txt" 2>/dev/null)
    V82W_UP=$(grep -c "V8.2X" "$report/sloginfo_after_wnro.txt" 2>/dev/null)
    {
        echo ""
        echo "4. ANTARIS 4 (+1024-WEEK) RAM-ONLY LIVE TEST (v2 Harman-UBX)"
        echo "------------------------------------------------------------"
        echo "Binary staged   : $WNRO_BIN (cksum 2207938543 344064)"
        echo "Driver running  : ${WNRO_UP:-0} | V8.2X banner hits: ${V82W_UP:-0}"
        echo "Flash modified  : NO (100% RAM-only; reboot reverts to stock)"
        echo "Next step       : Remove SD card (DO NOT reboot!), wait 1-2 min outdoors,"
        echo "                  then open CAR -> Setup MMI -> Time/Date -> Time source: GPS."
    } >> "$SUMMARY"
    if [ "${WNRO_UP:-0}" != "0" ] && [ "${V82W_UP:-0}" != "0" ]; then
        finish "ANTARIS 4 WNRO LIVE TEST v2 ACTIVE IN RAM (V8.2X running, zero flash writes). Remove SD card, wait 1-2 min outdoors, and check Time source: GPS!" 0 wnro_live
    else
        # Safety rollback: restore stock vdev-flexgps immediately if patched driver failed to start
        slay -f vdev-flexgps_wnro 2>/dev/null
        rm -f "$WNRO_BIN" 2>/dev/null
        /usr/bin/vdev-flexgps -vv -c/dev/ser2 -d/hbsystem/multicore/navi/g </dev/null >/dev/null 2>&1 &
        finish "vdev-flexgps_wnro did not confirm V8.2X startup; automatically restarted stock vdev-flexgps. Check sloginfo_after_wnro.txt." 1 error
    fi
fi

# ------------------------------------------------------------------------------
# 7B. OPTIONAL MODE: LIVE U-BLOX G5/G6 WNRO TEST (apply_wnro_test.flag)
#    Temporary live restart of vdev-flexgps (zero flash modification!)
# ------------------------------------------------------------------------------
if [ -f "$KIT/apply_wnro_test.flag" ]; then
    HAS_G5=$(echo "$GPS_PROC" | grep -c "g5_1.7.cfg")
    if [ "$HAS_G5" != "0" ] && [ -f "$KIT/g5_wnro_2025.cfg" ] &&
       [ "$(fingerprint "$KIT/g5_wnro_2025.cfg" 2>> "$LOG")" = "434325452 1725" ]; then
        cp "$KIT/g5_wnro_2025.cfg" /tmp/g5_wnro_2025.cfg 2>> "$LOG"
        chmod 644 /tmp/g5_wnro_2025.cfg 2>/dev/null
        slay -f vdev-flexgps 2>/dev/null
        sleep 1
        if [ -e /dev/sysregs/GpsReset ]; then
            echo 0x00000001 > /dev/sysregs/GpsReset 2>/dev/null
            sleep 1
            echo 0x00000000 > /dev/sysregs/GpsReset 2>/dev/null
        fi
        /usr/bin/vdev-flexgps -vv -c/dev/ser2 -d/hbsystem/multicore/navi/g -b9600 -C115200 -R -L1 -r1 -g/tmp/g5_wnro_2025.cfg >/dev/null 2>&1 &
        sleep 3
        sloginfo > "$report/sloginfo_after_wnro.txt" 2>/dev/null
        echo "" >> "$SUMMARY"
        echo "WNRO LIVE TEST: Restarted vdev-flexgps with g5_wnro_2025.cfg (wknRollover=2348)." >> "$SUMMARY"
        log "WNRO live test applied via /tmp/g5_wnro_2025.cfg (reverts on reboot)"
    else
        echo "" >> "$SUMMARY"
        echo "WNRO LIVE TEST: Skipped (not using g5_1.7.cfg or config checksum mismatch)." >> "$SUMMARY"
        log "WNRO live test skipped"
    fi
fi

# ------------------------------------------------------------------------------
# 8. DECIDE WHETHER NATIVE /HBpersistence/sqlite.xml REPAIR IS NEEDED
# ------------------------------------------------------------------------------
if [ -f "$KIT/diag_only.flag" ]; then
    finish "DIAGNOSTICS ONLY (diag_only.flag present). Review summary.txt and sloginfo_clock_gps.txt." 0 diag_ok
fi

NEED_TZ="no"
NEED_DST="no"
NEED_GEM="no"
[ "$flash_tz" = "missing" ] && NEED_TZ="yes"
[ "$flash_dst" = "missing" ] && NEED_DST="yes"
if [ -f "$KIT/enable_gem.flag" ] && [ "$flash_gem" != "value 1" ]; then
    NEED_GEM="yes"
fi

# Append Green Menu + VCDS 5F / 17 checklist to summary.txt
cat <<'EOF' >> "$SUMMARY"

3. CHECKLIST FOR YOUR 2013 AUDI A4 B8.5 TDI (GREEN MENU / 5F / 17)
------------------------------------------------------------------
Open Hidden Green Menu (hold CAR + MENU ~5 sec) and verify:
  - car -> cardevicelist      -> Clock = [X] (checked)
  - car -> carmenuoperation   -> Clock = 5
  - car -> carbusassignment   -> Clock = CAN Dashboard (1)
  - car -> carprotocollswitch -> Clock (verify matches cluster BAP/CDEF)
  - car -> system             -> summer time = MESZ algorithms (2)
  - diagnose -> coding -> internal_modules_1+2 -> NAVI (Off) = [ ] (UNCHECKED!)
If you change any setting in Green Menu, perform a 3-button MMI reboot.

If sloginfo_clock_gps.txt shows "has NO GPS":
  - Check Module 17 (Instruments) -> Adaptation -> Time Sync Source (Ch. 19)
    with VCDS/OBDeleven so Cluster 17 advertises GPS clock to MMI.
EOF

# If no DB rows are missing (and enable_gem.flag not requested), ZERO writes needed!
if [ "$NEED_TZ" = "no" ] && [ "$NEED_DST" = "no" ] && [ "$NEED_GEM" = "no" ]; then
    case "$live_tz $live_dst $flash_tz $flash_dst" in
        *unknown*)
            finish "Could not inspect DataPST.db cleanly (see run.log). No changes made." 1 error
            ;;
    esac
    finish "Both Clock offsets already exist in DataPST.db (zero writes needed). Check summary.txt, sloginfo_clock_gps.txt, and Green Menu / 5F / 17." 0 diag_ok
fi

# ------------------------------------------------------------------------------
# 9. STRICT PRE-WRITE SAFETY GATES BEFORE QUEUING /HBpersistence/sqlite.xml
# ------------------------------------------------------------------------------
if [ "$APP_MATCH" != "yes" ]; then
    finish "MMI3GApplication checksum ($APP_FP) does not match K0942 HW41/HW61. Repair aborted safely." 1 error
fi
case "$live_tz $live_dst $flash_tz $flash_dst" in
    *unknown*)
        finish "Could not verify both live and boot DataPST.db snapshots. Retry with MMI idle." 1 error
        ;;
esac
if [ "$live_tz" != "$flash_tz" ] || [ "$live_dst" != "$flash_dst" ]; then
    finish "Live and boot DataPST.db clock offsets disagree. Reboot MMI once and retry." 1 error
fi
if [ -e "$IMPORT" ] || [ -L "$IMPORT" ]; then
    finish "Another /HBpersistence/sqlite.xml is already pending. Reboot MMI first, then retry." 1 error
fi
if [ ! -s "$ORIG_BKP/DataPST.db" ] || [ ! -s "$ORIG_BKP/DataPST.crc" ]; then
    finish "Verified original backup not present on SD. Repair aborted safely." 1 error
fi

# ------------------------------------------------------------------------------
# 10. BUILD & ATOMICALLY STAGE MINIMAL /HBpersistence/sqlite.xml
#     (Processed natively by MMI3GApplication CDBXmlImport on next reboot,
#      updating DataPST.db + DataPST.crc cleanly and self-deleting sqlite.xml!)
# ------------------------------------------------------------------------------
write_row() {
    echo '    <int_row Status="valid">'
    echo "      <key>$1</key>"
    echo "      <value>$2</value>"
    echo '      <namespace>4</namespace>'
    echo '    </int_row>'
}

XML="$report/applied_sqlite.xml"
if ! (
    echo '<?xml version="1.0" encoding="UTF-8"?>
<tables>
  <tb_integer>' || exit 1
    if [ "$NEED_TZ" = "yes" ]; then write_row 331776 4 || exit 1; fi
    if [ "$NEED_DST" = "yes" ]; then write_row 331777 0 || exit 1; fi
    if [ "$NEED_GEM" = "yes" ]; then write_row 4100 1 || exit 1; fi
    echo '  </tb_integer>
</tables>'
) > "$XML"; then
    finish "Could not write applied_sqlite.xml to SD. No changes made." 1 error
fi

staging_file="$PERSIST/.gps-time-$$.xml"
if ! (set -C; : > "$staging_file") 2>> "$LOG"; then
    finish "Could not reserve staging file in $PERSIST. No changes made." 1 error
fi
STAGED="$staging_file"

if ! cp "$XML" "$STAGED" 2>> "$LOG" || ! same_file "$XML" "$STAGED" 2>> "$LOG"; then
    finish "Staged XML checksum verification failed. No changes made." 1 error
fi
chmod 644 "$STAGED" 2>/dev/null

# Verify boot flash DB & CRC stayed unchanged during staging and no sqlite.xml appeared
if ! same_file "$FLASH_DB" "$BASE.flash" 2>> "$LOG" ||
   [ -s "$FLASH_DB-journal" ] || [ -s "$FLASH_DB-wal" ]; then
    finish "Boot DataPST.db changed during staging. Repair aborted safely." 1 error
fi
if [ -e "$IMPORT" ] || [ -L "$IMPORT" ]; then
    finish "Another sqlite.xml appeared during staging. Repair aborted safely." 1 error
fi

# Atomic same-filesystem publish (mv -i with /dev/null declines any overwrite)
if mv -i "$STAGED" "$IMPORT" < /dev/null 2>> "$LOG" &&
   [ ! -e "$STAGED" ] && same_file "$XML" "$IMPORT" 2>> "$LOG"; then
    STAGED=""
    finish "REPAIR QUEUED via native /HBpersistence/sqlite.xml (TZ=$NEED_TZ, DST=$NEED_DST, GEM=$NEED_GEM). Remove SD card and perform 3-button MMI reboot!" 0 done
fi

finish "Could not confirm atomic publish of /HBpersistence/sqlite.xml. Check run.log." 1 error
