#!/usr/bin/env bash
# ==============================================================================
# filebot-sort.sh — Modular Media Management & FileBot Pipeline Wizard
# Host: AndrewNAS (/mnt/Media/Torrents)
# ==============================================================================

set -u

SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]}")"
SCRIPT_DIR="$(dirname "$SCRIPT_PATH")"
SCRIPT_NAME="$(basename "$SCRIPT_PATH" .sh)"
SYS_DIR="${SCRIPT_DIR}/.${SCRIPT_NAME}"

ENV_FILE="${SYS_DIR}/config.env"
TEST_ENV_BACKUP="${SYS_DIR}/.config.env.test_bak"
CONFIG_MD5_FILE="${SYS_DIR}/config.md5"

EXCLUDE_LIST="${SYS_DIR}/exclude-list.txt"
FILEBOT_EXCLUDES="${SYS_DIR}/filebot-excludes.txt"
AMC_LOG="${SYS_DIR}/filebot_amc.log"
SORT_LOG="${SYS_DIR}/filebot-sort.log"
WATCHER_LOG="${SYS_DIR}/watcher.log"

MOUNTS_MODULE="${SYS_DIR}/mounts-module.sh"
QBT_MODULE="${SYS_DIR}/qbt-module.sh"
BACKUP_MODULE="${SYS_DIR}/backup-module.sh"
BACKUP_ENGINE="${SYS_DIR}/backup-engine.sh"
SUB_SCANNER="${SYS_DIR}/sub_scanner.py"
UNDO_SCRIPT="${SYS_DIR}/filebot-sort-undo_renames.sh"

# ==============================================================================
# COLORS & UI HELPERS
# ==============================================================================
N='\033[0m'
WH='\033[1;37m'
CY='\033[0;36m'
GR='\033[0;32m'
YE='\033[1;33m'
RE='\033[0;31m'
DI='\033[0;90m'

divider() {
    echo -e "${DI}══════════════════════════════════════════════════════════════════════════${N}"
}

blank() {
    echo ""
}

ok() {
    echo -e "   ${GR}[  OK  ]${N}  $1"
}

info() {
    echo -e "   ${CY}[ INFO ]${N}  $1"
}

warn() {
    echo -e "   ${YE}[ WARN ]${N}  $1"
}

fail() {
    echo -e "   ${RE}[ FAIL ]${N}  $1"
}

if ! declare -f section_header >/dev/null 2>&1; then
    section_header() {
        blank
        echo -e "   ${WH}$1${N}"
        divider
    }
fi

if ! declare -f thin >/dev/null 2>&1; then
    thin() {
        echo -e "   ${DI}──────────────────────────────────────────────────────────────────────${N}"
    }
fi

pause() {
    [ -t 0 ] || return 0
    blank
    read -rp "   Press Enter to continue..." _
}

build_base_url() {
    local host="$1"
    local port="${2:-}"
    host="${host%/}"
    if [[ -n "$port" && "$host" != *":${port}" ]]; then
        echo "${host}:${port}"
    else
        echo "$host"
    fi
}

# ==============================================================================
# ENVIRONMENT & MODULE LOADING
# ==============================================================================
mkdir -p "$SYS_DIR"

if [ -x "$BACKUP_ENGINE" ]; then
    "$BACKUP_ENGINE" "$SCRIPT_PATH" >/dev/null 2>&1 || true
fi

load_env() {
    if [ -f "$ENV_FILE" ]; then
        set -a
        # shellcheck disable=SC1090
        source "$ENV_FILE"
        set +a
    fi
}

load_env

WATCH_DIR="${DEFAULT_TORRENT_DIR:-${WATCHING_DIR:-/mnt/Media/Torrents/finished}}"
WATCHING_DIR="$WATCH_DIR"
BASE_OUT="${OUTPUT_DIR:-${DEFAULT_OUTPUT_BASE:-/mnt/Media}}"
MOVIES_OUT="${MOVIE_DIR:-/mnt/Media/Movies}"
TV_OUT="${SERIES_DIR:-/mnt/TV_Shows}"
ANIME_OUT="${ANIME_DIR:-/mnt/Media/Anime}"
MUSIC_OUT="${MUSIC_DIR:-/mnt/Media/Music}"

[ -f "$MOUNTS_MODULE" ] && source "$MOUNTS_MODULE"
[ -f "$QBT_MODULE" ]    && source "$QBT_MODULE"
[ -f "$BACKUP_MODULE" ] && source "$BACKUP_MODULE"

# ==============================================================================
# HEADER & COMPACT STATUS BAR
# ==============================================================================
get_watcher_enabled_status() {
    if ! command -v systemctl >/dev/null 2>&1; then
        echo "NO_SYSTEMD"
        return
    fi
    local enabled
    enabled=$(systemctl is-enabled filebot-watcher.service 2>/dev/null || echo "DISABLED")
    case "${enabled^^}" in
        ENABLED*) echo "ENABLED" ;;
        DISABLED) echo "DISABLED" ;;
        MASKED)   echo "MASKED" ;;
        *)        echo "${enabled^^}" ;;
    esac
}

show_main_header() {
    clear
    local qbt_display="${QBT_HOST:-http://localhost:8133}"
    local media_avail tv_avail
    media_avail=$(df -h /mnt/Media 2>/dev/null | awk 'NR==2 {print $4 " available (" $5 " used)"}' || echo "unmounted")
    tv_avail=$(df -h /mnt/TV_Shows 2>/dev/null | awk 'NR==2 {print $4 " available (" $5 " used)"}' || echo "unmounted")

    echo -e "${DI} ┌────────────────────── MOUNTED DRIVES & PIPELINE ───────────────────────┐${N}"
    echo -e "${DI} │${N} ${WH}• Target Host:${N}        ${CY}${qbt_display}${N}"
    echo -e "${DI} │${N} ${WH}• /mnt/Media:${N}        ${GR}${media_avail}${N}"
    echo -e "${DI} │${N} ${WH}• /mnt/TV_Shows:${N}     ${GR}${tv_avail}${N}"
    echo -e "${DI} └────────────────────────────────────────────────────────────────────────┘${N}"
}

print_header() {
    show_main_header
    divider

    local script_last_run="Never"
    if [ -f "$SCRIPT_PATH" ]; then
        script_last_run=$(stat -c %y "$SCRIPT_PATH" 2>/dev/null | cut -d'.' -f1)
    fi

    local compact_ts="Never"
    if [[ "$script_last_run" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}[[:space:]][0-9]{2}:[0-9]{2} ]]; then
        compact_ts="${script_last_run:2:2}${script_last_run:5:2}${script_last_run:8:2}-${script_last_run:11:2}${script_last_run:14:2}"
    fi

    local cfg_short
    if [ -f "$ENV_FILE" ]; then
        if [ -f "$TEST_ENV_BACKUP" ]; then
            cfg_short="${YE}cfg:TEST${N}"
        else
            cfg_short="${GR}cfg:ACTIVE${N}"
        fi
    else
        cfg_short="${RE}cfg:NONE${N}"
    fi

    local chmod_short
    if [ -x "$SCRIPT_PATH" ]; then
        chmod_short="${GR}+x${N}"
    else
        chmod_short="${RE}-x${N}"
    fi

    local fb_short="${RE}fb:NO${N}"
    if [[ -n "${FILEBOT_PGP_LICENSE:-}" ]]; then
        fb_short="${GR}fb:LIC${N}"
    fi

    local inotify_short="${RE}inotify:OFF${N}"
    if ! command -v inotifywait &>/dev/null; then
        inotify_short="${RE}inotify:MISS${N}"
    elif pgrep -f "inotifywait.*-m.*${WATCH_DIR}" >/dev/null 2>&1; then
        inotify_short="${GR}inotify:ON${N}"
    fi

    local watcher_raw watcher_short
    watcher_raw=$(get_watcher_enabled_status)
    case "$watcher_raw" in
        ENABLED*) watcher_short="${GR}watch:EN${N}" ;;
        DISABLED) watcher_short="${RE}watch:DIS${N}" ;;
        MASKED)   watcher_short="${RE}watch:MSK${N}" ;;
        *)        watcher_short="${RE}watch:${watcher_raw}${N}" ;;
    esac

    local notify_short="${RE}ntfy:OFF${N}"
    if [[ -n "${NTFY_TOPIC:-}" || ( -n "${NOTIFICATION_EMAIL:-}" && -n "${SMTP_SENDER_USER:-}" && -n "${SMTP_APP_PASSWORD:-}" ) ]]; then
        notify_short="${GR}ntfy:ON${N}"
    fi

    echo -e "  ${WH}${compact_ts}${N} ${DI}|${N} ${cfg_short} ${DI}|${N} ${chmod_short} ${DI}|${N} ${fb_short} ${DI}|${N} ${inotify_short} ${DI}|${N} ${watcher_short} ${DI}|${N} ${notify_short}"
    divider
    blank
}

# ==============================================================================
# CORE PIPELINE & MEDIA SERVER ACTIONS
# ==============================================================================
ensure_filebot_license() {
    if [[ -z "${FILEBOT_PGP_LICENSE:-}" ]]; then
        return 0
    fi
    if ! filebot -version >/dev/null 2>&1; then
        warn "FileBot binary not found in PATH."
        return 1
    fi
    local tmp_lic
    tmp_lic=$(mktemp /tmp/filebot_lic.XXXXXX.psm)
    printf '%s\n' "$FILEBOT_PGP_LICENSE" > "$tmp_lic"
    filebot --license "$tmp_lic" >/dev/null 2>&1 || true
    rm -f "$tmp_lic"
}

run_sort() {
    local mode="${1:-live}" # dry | live | force
    local fb_action="${DEFAULT_ACTION:-move}"
    local fb_conflict="${DEFAULT_CONFLICT:-auto}"
    local exclude_args=()

    if [[ "$mode" == "dry" ]]; then
        fb_action="test"
        info "Running FileBot AMC in DRY-RUN mode..."
    elif [[ "$mode" == "force" ]]; then
        info "Running FileBot AMC in FORCE mode (skipping exclude list)..."
    else
        info "Running FileBot AMC in LIVE mode..."
    fi

    if [[ "$mode" != "force" ]]; then
        touch "$EXCLUDE_LIST"
        exclude_args=(--def "excludeList=${EXCLUDE_LIST}")
    fi

    ensure_filebot_license

    local plex_def=()
    if [[ -n "${PLEX_HOST:-}" && -n "${PLEX_TOKEN:-}" ]]; then
        local plex_clean="${PLEX_HOST#http://}"
        plex_clean="${plex_clean#https://}"
        plex_clean="${plex_clean%%:*}"
        plex_def=(--def "plex=${plex_clean}:${PLEX_TOKEN}")
    fi

    filebot -script fn:amc \
        --output "$BASE_OUT" \
        --action "$fb_action" \
        --conflict "$fb_conflict" \
        -non-strict \
        "$WATCH_DIR" \
        --log-file "$AMC_LOG" \
        "${exclude_args[@]}" \
        "${plex_def[@]}" \
        --def \
            unsorted=y \
            music=y \
            artwork=n \
            clean=y \
            deleteAfterExtract=y \
            "movieFormat=${MOVIES_OUT}/{ny} {tmdb-{tmdbid}}/{ny} {tmdb-{tmdbid}}" \
            "seriesFormat=${TV_OUT}/{ny} {tvdb-{tvdbid}}/Season {s.pad(2)}/{n} - {s00e00} - {t}" \
            "animeFormat=${ANIME_OUT}/{ny} {tvdb-{tvdbid}}/Season {s.pad(2)}/{n} - {s00e00} - {t}" \
            "musicFormat=${MUSIC_OUT}/{artist}/{album}/{pi.pad(2)} - {t}"

    local rc=$?
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] AMC run mode=${mode} exit=${rc}" >> "$SORT_LOG"

    if [ $rc -eq 0 ]; then
        ok "FileBot sort finished (mode: ${mode})."
        [[ "$mode" != "dry" ]] && refresh_jellyfin_library
    else
        warn "FileBot exited with code ${rc}. Check ${AMC_LOG}."
    fi
    pause
}

run_subtitle_audit() {
    if [ ! -f "$SUB_SCANNER" ]; then
        fail "Missing sub_scanner.py at ${SUB_SCANNER}"
        pause
        return 1
    fi
    info "Running retroactive subtitle audit via sub_scanner.py..."
    python3 "$SUB_SCANNER"
    pause
}

run_undo_renames() {
    if [ ! -f "$UNDO_SCRIPT" ]; then
        fail "Missing undo script at ${UNDO_SCRIPT}"
        pause
        return 1
    fi
    bash "$UNDO_SCRIPT"
    pause
}

refresh_jellyfin_library() {
    if [[ -z "${JELLYFIN_HOST:-}" || -z "${JELLYFIN_API_KEY:-}" ]]; then
        warn "Jellyfin host or API key not set in config.env; skipping Jellyfin refresh."
        return 1
    fi
    local jf_url
    jf_url=$(build_base_url "$JELLYFIN_HOST" "${JELLYFIN_PORT:-8096}")
    local code
    code=$(curl -s -o /dev/null -w "%{http_code}" -X POST \
        -H "X-Emby-Token: ${JELLYFIN_API_KEY}" \
        "${jf_url}/Library/Refresh")

    if [[ "$code" == "200" || "$code" == "204" ]]; then
        ok "Jellyfin library refresh triggered (HTTP ${code})."
    else
        fail "Jellyfin library refresh failed at ${jf_url}/Library/Refresh (HTTP ${code})."
    fi
}

refresh_plex_library() {
    if [[ -z "${PLEX_HOST:-}" || -z "${PLEX_TOKEN:-}" ]]; then
        warn "Plex host or token not set in config.env; skipping Plex refresh."
        return 1
    fi
    local plex_url
    plex_url=$(build_base_url "$PLEX_HOST" "${PLEX_PORT:-32400}")
    local code
    code=$(curl -s -o /dev/null -w "%{http_code}" \
        "${plex_url}/library/sections/all/refresh?X-Plex-Token=${PLEX_TOKEN}")

    if [[ "$code" == "200" || "$code" == "204" ]]; then
        ok "Plex library refresh triggered (HTTP ${code})."
    else
        fail "Plex library refresh failed at ${plex_url} (HTTP ${code})."
    fi
}

refresh_media_servers() {
    info "Triggering media server library scans..."
    refresh_plex_library
    refresh_jellyfin_library
    pause
}

# ==============================================================================
# DAEMON, LOG & CONFIG HELPERS
# ==============================================================================
watch_loop() {
    if ! command -v inotifywait >/dev/null 2>&1; then
        fail "inotifywait is not installed (install inotify-tools)."
        exit 1
    fi
    info "Watching ${WATCH_DIR} for completed downloads..."
    inotifywait -m -r -e MOVED_TO -e CLOSE_WRITE --format '%w%f' "$WATCH_DIR" 2>/dev/null | while read -r new_file; do
        [ -e "$new_file" ] || continue
        case "$new_file" in
            */.*|*.!qB|*.part|*.tmp|*.torrent) continue ;;
        esac
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] Detected: ${new_file}" >> "$WATCHER_LOG"
        sleep 5
        run_sort "live" </dev/null >> "$WATCHER_LOG" 2>&1
    done
}

restart_watcher() {
    info "Restarting filebot-watcher..."
    if systemctl list-unit-files | grep -q "filebot-watcher.service"; then
        sudo systemctl restart filebot-watcher.service && ok "Restarted filebot-watcher.service"
    else
        pkill -f "inotifywait.*-m.*${WATCH_DIR}" 2>/dev/null || true
        nohup bash "$SCRIPT_PATH" --watch >> "$WATCHER_LOG" 2>&1 &
        ok "Started background inotifywait watcher (PID $!)."
    fi
    pause
}

install_watcher_service() {
    local svc_file="/etc/systemd/system/filebot-watcher.service"
    info "Installing systemd unit at ${svc_file}..."
    sudo tee "$svc_file" >/dev/null <<EOF
[Unit]
Description=FileBot Automated Media Watcher
After=network-online.target local-fs.target

install_watcher_service() {
    local svc_file="/etc/systemd/system/filebot-watcher.service"
    local svc_user="${WATCHER_USER:-$(id -un)}"

    info "Installing systemd unit at ${svc_file} for user ${svc_user}..."
    sudo tee "$svc_file" >/dev/null <<EOF
[Unit]
Description=FileBot Automated Media Watcher
After=network-online.target local-fs.target

[Service]
Type=simple
User=${svc_user}
ExecStart=/usr/bin/env bash "${SCRIPT_PATH}" --watch
Restart=always
RestartSec=5
TimeoutStopSec=5
KillMode=control-group

[Install]
WantedBy=multi-user.target
EOF
    sudo systemctl daemon-reload
    sudo systemctl enable --now filebot-watcher.service
    ok "Enabled and started filebot-watcher.service."
    pause
}

view_logs() {
    print_header
    echo -e "  ${WH}SELECT LOG FILE TO VIEW${N}"
    divider
    echo -e "   ${CY}[1]${N} FileBot AMC Log (${AMC_LOG})"
    echo -e "   ${CY}[2]${N} Watcher Daemon Log (${WATCHER_LOG})"
    echo -e "   ${CY}[3]${N} Sort History Log (${SORT_LOG})"
    echo -e "   ${DI}[0] Back${N}"
    divider
    printf "   ${WH}SELECT OPTION:${N} "
    read -r log_choice
    blank

    case "$log_choice" in
        1) [ -f "$AMC_LOG" ] && tail -n 40 "$AMC_LOG" || warn "No AMC log found." ; pause ;;
        2) [ -f "$WATCHER_LOG" ] && tail -n 40 "$WATCHER_LOG" || warn "No watcher log found." ; pause ;;
        3) [ -f "$SORT_LOG" ] && tail -n 40 "$SORT_LOG" || warn "No sort log found." ; pause ;;
        *) return 0 ;;
    esac
}

edit_config() {
    "${EDITOR:-nano}" "$ENV_FILE"
    load_env
    if [ -f "$ENV_FILE" ]; then
        md5sum "$ENV_FILE" | awk '{print $1}' > "$CONFIG_MD5_FILE"
    fi
}

edit_excludes() {
    print_header
    echo -e "  ${WH}EDIT EXCLUDE LISTS${N}"
    divider
    echo -e "   ${CY}[1]${N} Processed History Exclude List (${EXCLUDE_LIST})"
    echo -e "   ${CY}[2]${N} Custom Pattern Excludes (${FILEBOT_EXCLUDES})"
    echo -e "   ${DI}[0] Back${N}"
    divider
    printf "   ${WH}SELECT OPTION:${N} "
    read -r ex_choice
    case "$ex_choice" in
        1) "${EDITOR:-nano}" "$EXCLUDE_LIST" ;;
        2) "${EDITOR:-nano}" "$FILEBOT_EXCLUDES" ;;
        *) return 0 ;;
    esac
}

# ==============================================================================
# MAINTENANCE STATUS PAGE
# ==============================================================================
show_status_page() {
    print_header
    echo -e "  ${WH}SYSTEM & PIPELINE STATUS${N}"
    divider

    local script_last_run="Never"
    if [ -f "$SCRIPT_PATH" ]; then
        script_last_run=$(stat -c %y "$SCRIPT_PATH" 2>/dev/null | cut -d'.' -f1)
    fi

    local cfg_status="${RE}Missing (${ENV_FILE})${N}"
    if [ -f "$ENV_FILE" ]; then
        if [ -f "$TEST_ENV_BACKUP" ]; then
            cfg_status="${YE}TEST MODE (backup active)${N}"
        else
            cfg_status="${GR}ACTIVE${N}"
        fi
    fi

    local exec_status="${RE}Not executable (-x)${N}"
    if [ -x "$SCRIPT_PATH" ]; then
        exec_status="${GR}Executable (+x)${N}"
    fi

    local fb_status="${RE}Not configured${N}"
    if [[ -n "${FILEBOT_PGP_LICENSE:-}" ]]; then
        fb_status="${GR}Licensed (PGP key loaded)${N}"
    fi

    local inotify_status="${RE}OFF${N}"
    if ! command -v inotifywait &>/dev/null; then
        inotify_status="${RE}MISSING (inotifywait not installed)${N}"
    elif pgrep -f "inotifywait.*-m.*${WATCH_DIR}" >/dev/null 2>&1; then
        inotify_status="${GR}RUNNING${N}"
    fi

    local watcher_svc_status
    watcher_svc_status=$(get_watcher_enabled_status)

    local notify_status="${RE}OFF${N}"
    if [[ -n "${NTFY_TOPIC:-}" ]]; then
        notify_status="${GR}ON (ntfy: ${NTFY_TOPIC})${N}"
    elif [[ -n "${NOTIFICATION_EMAIL:-}" && -n "${SMTP_SENDER_USER:-}" && -n "${SMTP_APP_PASSWORD:-}" ]]; then
        notify_status="${GR}ON (Email: ${NOTIFICATION_EMAIL})${N}"
    fi

    echo -e "   • Last Script Update : ${WH}${script_last_run}${N}"
    echo -e "   • Config State       : ${cfg_status}"
    echo -e "   • Script Permissions : ${exec_status}"
    echo -e "   • FileBot License    : ${fb_status}"
    echo -e "   • inotify Watcher    : ${inotify_status}"
    echo -e "   • Watcher Service    : ${CY}${watcher_svc_status}${N}"
    echo -e "   • Notifications      : ${notify_status}"
    divider
    pause
}

# ==============================================================================
# SUB-MENUS (GROUPS 3, 4, 5)
# ==============================================================================
menu_services_mounts() {
    while true; do
        print_header
        echo -e "  ${WH}3. SERVICES, MOUNTS & DAEMONS (ENABLE / REPAIR)${N}"
        divider
        echo -e "   ${CY}[1]${N} Start / Restart inotifywait Folder Watcher"
        echo -e "   ${CY}[2]${N} Install / Enable filebot-watcher.service on Boot"
        echo -e "   ${CY}[3]${N} Audit & Repair Media Drives (/etc/fstab & Ownership)"
        echo -e "   ${CY}[4]${N} Sync TRACKED_MOUNTS Baseline & System Setup"
        echo -e "   ${CY}[5]${N} View Full Status & Notifications"
        echo -e "   ${DI}[0] Back to Main Menu${N}"
        divider
        printf "   ${WH}SELECT OPTION:${N} "
        read -r sub_choice
        blank

        case "$sub_choice" in
            1) restart_watcher ;;
            2) install_watcher_service ;;
            3)
                if declare -F audit_media_drives_fstab >/dev/null 2>&1; then
                    audit_media_drives_fstab
                else
                    fail "audit_media_drives_fstab not loaded from mounts-module.sh."
                    pause
                fi
                ;;
            4)
                if declare -F sync_tracked_mounts_baseline >/dev/null 2>&1; then
                    sync_tracked_mounts_baseline
                    declare -F repair_system_setup >/dev/null 2>&1 && repair_system_setup
                else
                    fail "sync_tracked_mounts_baseline not loaded from mounts-module.sh."
                    pause
                fi
                ;;
            5) show_status_page ;;
            0|"") return 0 ;;
            *) warn "Invalid selection." ; sleep 1 ;;
        esac
    done
}

menu_diagnostics_tests() {
    while true; do
        print_header
        echo -e "  ${WH}4. DIAGNOSTICS, SIMULATIONS & TEST SUITE${N}"
        divider
        echo -e "   ${CY}[1]${N} Run First-Install & Mount Discovery Simulation"
        echo -e "   ${CY}[2]${N} Break config.env Vars to TEST_<VAR> / Undo"
        echo -e "   ${CY}[3]${N} Check USB Device Runtime Power States"
        echo -e "   ${CY}[4]${N} View Pipeline Logs"
        echo -e "   ${DI}[0] Back to Main Menu${N}"
        divider
        printf "   ${WH}SELECT OPTION:${N} "
        read -r sub_choice
        blank

        case "$sub_choice" in
            1)
                if declare -F test_first_install >/dev/null 2>&1; then
                    test_first_install
                else
                    fail "test_first_install not loaded from mounts-module.sh."
                    pause
                fi
                ;;
            2)
                if declare -F manage_test_config_vars >/dev/null 2>&1; then
                    manage_test_config_vars
                else
                    fail "manage_test_config_vars not loaded from backup-module.sh."
                    pause
                fi
                ;;
            3)
                if declare -F check_usb_runtime_power >/dev/null 2>&1; then
                    check_usb_runtime_power
                else
                    for dev in /sys/bus/usb/devices/*; do
                        [ -f "$dev/power/runtime_status" ] || continue
                        printf "   %-8s | status=%-9s | control=%-4s | %s\n" \
                            "$(basename "$dev")" \
                            "$(cat "$dev/power/runtime_status" 2>/dev/null)" \
                            "$(cat "$dev/power/control" 2>/dev/null)" \
                            "$(cat "$dev/product" 2>/dev/null || echo "USB Device")"
                    done
                fi
                pause
                ;;
            4) view_logs ;;
            0|"") return 0 ;;
            *) warn "Invalid selection." ; sleep 1 ;;
        esac
    done
}

menu_config_backups() {
    while true; do
        print_header
        echo -e "  ${WH}5. CONFIGURATION & BACKUPS${N}"
        divider
        echo -e "   ${CY}[1]${N} Edit config.env"
        echo -e "   ${CY}[2]${N} Edit Exclude Lists"
        echo -e "   ${CY}[3]${N} Run Encrypted Config Backup & Dual Email"
        echo -e "   ${CY}[4]${N} Restore config.env from Backup"
        echo -e "   ${DI}[0] Back to Main Menu${N}"
        divider
        printf "   ${WH}SELECT OPTION:${N} "
        read -r sub_choice
        blank

        case "$sub_choice" in
            1) edit_config ;;
            2) edit_excludes ;;
            3)
                if declare -F email_dual_config_backup >/dev/null 2>&1; then
                    email_dual_config_backup
                else
                    fail "email_dual_config_backup not loaded from backup-module.sh."
                    pause
                fi
                ;;
            4)
                if declare -F restore_config_from_backup >/dev/null 2>&1; then
                    restore_config_from_backup
                elif [ -f "$TEST_ENV_BACKUP" ]; then
                    cp -- "$TEST_ENV_BACKUP" "$ENV_FILE"
                    rm -f -- "$TEST_ENV_BACKUP"
                    load_env
                    ok "Restored config.env from test backup."
                    pause
                else
                    fail "No backup handler or .config.env.test_bak found."
                    pause
                fi
                ;;
            0|"") return 0 ;;
            *) warn "Invalid selection." ; sleep 1 ;;
        esac
    done
}

# ==============================================================================
# MAIN MENU & CLI ENTRYPOINT
# ==============================================================================
main_menu() {
    while true; do
        print_header
        echo -e "  ${WH}MEDIA SORTING & LIBRARY MAINTENANCE${N}"
        echo -e "   ${CY}[01]${N} Run Dry-Run Sort (safe preview without moving files)"
        echo -e "   ${CY}[02]${N} Run Live Sort (standard sort respecting excludes)"
        echo -e "   ${CY}[03]${N} Run Live Sort (Force / Skip Excludes)"
        echo -e "   ${CY}[04]${N} Audit & Fetch Missing Subtitles (runs sub_scanner.py)"
        echo -e "   ${CY}[05]${N} Undo Previous FileBot Rename (runs filebot-sort-undo_renames.sh)"
        blank
        echo -e "  ${WH}QBITTORRENT & MEDIA SERVER CONTROLS${N}"
        echo -e "   ${CY}[06]${N} Monitor Active qBittorrent Downloads"
        echo -e "   ${CY}[07]${N} Add Torrent / Magnet Link to qBittorrent"
        echo -e "   ${CY}[08]${N} Optimize qBittorrent API Settings"
        echo -e "   ${CY}[09]${N} Trigger Plex & Jellyfin Library Refresh"
        divider
        echo -e "   ${CY}[10]${N} Services, Mounts & Daemons (Enable / Repair) ${YE}>>${N}"
        echo -e "   ${CY}[11]${N} Diagnostics, Simulations & Test Suite ${YE}>>${N}"
        echo -e "   ${CY}[12]${N} Configuration & Backups ${YE}>>${N}"
        divider
        echo -e "   ${DI}[00] Exit${N}   ${CY}[RR] Restart${N}"
        blank
        printf "   ${WH}SELECT OPTION:${N} "
        read -r choice
        blank

        case "$choice" in
            1|01) run_sort "dry" ;;
            2|02) run_sort "live" ;;
            3|03) run_sort "force" ;;
            4|04) run_subtitle_audit ;;
            5|05) run_undo_renames ;;
            6|06)
                if declare -F monitor_qbittorrent_downloads >/dev/null 2>&1; then
                    monitor_qbittorrent_downloads
                else
                    fail "monitor_qbittorrent_downloads not loaded from qbt-module.sh."
                    pause
                fi
                ;;
            7|07)
                if declare -F qbt_add_download >/dev/null 2>&1; then
                    qbt_add_download
                else
                    fail "qbt_add_download not loaded from qbt-module.sh."
                    pause
                fi
                ;;
            8|08)
                if declare -F optimize_qbittorrent >/dev/null 2>&1; then
                    optimize_qbittorrent
                else
                    fail "optimize_qbittorrent not loaded from qbt-module.sh."
                    pause
                fi
                ;;
            9|09) refresh_media_servers ;;
            10)   menu_services_mounts ;;
            11)   menu_diagnostics_tests ;;
            12)   menu_config_backups ;;
            r|R|rr|RR)
                ok "Restarting FileBot Media Pipeline Wizard..."
                exec bash "$SCRIPT_PATH"
                ;;
            0|00|q|Q)
                ok "Exiting."
                exit 0
                ;;
            *)
                warn "Invalid option: $choice"
                sleep 1
                ;;
        esac
    done
}

ensure_background_watcher() {
    command -v inotifywait >/dev/null 2>&1 || return 0
    if ! pgrep -f "^inotifywait -m.*${WATCH_DIR}" >/dev/null 2>&1; then
        nohup bash -c '
            w_dir="$1"
            t_script="$2"
            l_file="$3"
            inotifywait -m -r -e MOVED_TO -e CLOSE_WRITE --format "%w%f" "$w_dir" 2>/dev/null | while read -r new_file; do
                [ -e "$new_file" ] || continue
                case "$new_file" in
                    */.*|*.!qB|*.part|*.tmp|*.torrent) continue ;;
                esac
                sleep 5
                echo "[$(date)] Detected completed activity: $new_file. Triggering sort..." >> "$l_file"
                "$t_script" run "$w_dir" </dev/null >> "$l_file" 2>&1
                echo "[$(date)] Finished processing queue." >> "$l_file"
            done
        ' _ "$WATCH_DIR" "$SCRIPT_PATH" "$WATCHER_LOG" >/dev/null 2>&1 &
    fi
}

case "${1:-}" in
    run)
        [ -n "${2:-}" ] && WATCH_DIR="$2"
        ensure_background_watcher
        run_sort "live" </dev/null
        ;;
    --watch)  watch_loop ;;
    --sort)   run_sort "live" </dev/null ;;
    --dry)    run_sort "dry" </dev/null ;;
    --force)  run_sort "force" </dev/null ;;
    *)        main_menu ;;
esac