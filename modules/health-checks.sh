#!/usr/bin/env bash

health_check_report_ok() {
    printf '   %b[  OK  ]%b %s\n' "$GR" "$N" "$1"
}

health_check_report_info() {
    printf '   %b[ INFO ]%b %s\n' "$CY" "$N" "$1"
}

health_check_report_issue() {
    HEALTH_CHECK_ISSUES=$((HEALTH_CHECK_ISSUES + 1))
    HEALTH_CHECK_ISSUE_SUMMARY+="${1}"$'\n'
    if [[ "${ACTION_TRACKING:-0}" == "1" ]]; then
        ACTION_WARNING_COUNT=$((ACTION_WARNING_COUNT + 1))
    fi
    printf '   %b[ WARN ]%b %s\n' "$YE" "$N" "$1"
}

health_check_http_status() {
    local url="$1"
    shift
    curl -sS --max-time 10 -o /dev/null -w '%{http_code}' "$@" "$url"
}

health_check_store_storage_sample() {
    local mount_point="$1"
    local timestamp="$2"
    local total_kib="$3"
    local used_kib="$4"
    local available_kib="$5"
    local history_file="${SYS_DIR}/storage-history.tsv"
    local temp_file cutoff

    temp_file="$(mktemp "${history_file}.tmp.XXXXXX")" || return 1
    cutoff=$((timestamp - 30 * 86400))
    if [[ -f "$history_file" ]] &&
        ! awk -F '\t' -v cutoff="$cutoff" '$1 >= cutoff' "$history_file" > "$temp_file"; then
        rm -f -- "$temp_file"
        return 1
    fi
    if ! printf '%s\t%s\t%s\t%s\t%s\n' "$timestamp" "$mount_point" "$total_kib" "$used_kib" "$available_kib" >> "$temp_file" ||
        ! mv -f -- "$temp_file" "$history_file"; then
        rm -f -- "$temp_file"
        return 1
    fi
}

health_check_report_storage_trend() {
    local mount_point="$1"
    local label="$2"
    local history_file="${SYS_DIR}/storage-history.tsv"
    local sample_time sample_mount sample_total sample_used sample_available
    local first_time="" first_total="" first_used="" last_time="" last_total="" last_used=""
    local sample_count=0 days_remaining

    if [[ -r "$history_file" ]]; then
        while IFS=$'\t' read -r sample_time sample_mount sample_total sample_used sample_available; do
            [[ "$sample_mount" == "$mount_point" && "$sample_time" =~ ^[0-9]+$ &&
                "$sample_total" =~ ^[0-9]+$ && "$sample_used" =~ ^[0-9]+$ ]] || continue
            if [[ -z "$first_time" || "$sample_time" -lt "$first_time" ]]; then
                first_time="$sample_time"
                first_total="$sample_total"
                first_used="$sample_used"
            fi
            if [[ -z "$last_time" || "$sample_time" -ge "$last_time" ]]; then
                last_time="$sample_time"
                last_total="$sample_total"
                last_used="$sample_used"
            fi
            sample_count=$((sample_count + 1))
        done < "$history_file"
    fi

    if ((sample_count < 2)) || ((last_time - first_time < 86400)) || ((first_total != last_total)); then
        health_check_report_info "${label} fill estimate is building; another daily sample is needed."
        return
    fi
    if ((last_total == 0 || last_used <= first_used || last_used >= last_total)); then
        health_check_report_info "${label} is not trending toward full at the moment."
        return
    fi

    days_remaining="$(awk -v total="$last_total" -v first="$first_used" -v last="$last_used" \
        -v elapsed="$((last_time - first_time))" \
        'BEGIN { rate = (last - first) / elapsed; if (rate > 0) printf "%.1f", (total - last) / rate / 86400 }')"
    if [[ -n "$days_remaining" ]]; then
        health_check_report_info "${label} estimated time to full at the recent usage rate: about ${days_remaining} days."
    else
        health_check_report_info "${label} fill estimate is unavailable."
    fi
}

health_check_send_notification() {
    local title="$1"
    local message="$2"
    local ntfy_server="${NTFY_SERVER:-https://ntfy.sh}"

    command -v curl >/dev/null 2>&1 || return 1
    curl -fsS --max-time 15 -H "Title: ${title}" \
        --data-binary "$message" \
        "${ntfy_server%/}/${NTFY_TOPIC}" >/dev/null
}

health_check_write_alert_state() {
    local state="$1"
    local notified_at="$2"
    local severity="${3:-}"
    local state_file="${SYS_DIR}/health-alert-state"
    local temp_file

    temp_file="$(mktemp "${state_file}.tmp.XXXXXX")" || return 1
    if ! printf '%s\t%s\t%s\n' "$state" "$notified_at" "$severity" > "$temp_file" ||
        ! mv -f -- "$temp_file" "$state_file"; then
        rm -f -- "$temp_file"
        return 1
    fi
}

health_check_handle_alerts() {
    [[ -n "${NTFY_TOPIC:-}" ]] || return 0

    local cooldown_hours="${SNORLAXD_HEALTH_ALERT_COOLDOWN_HOURS:-24}"
    local state_file="${SYS_DIR}/health-alert-state"
    local previous_state="" previous_notification="" previous_severity=""
    local current_severity="issue" now should_notify=0

    if [[ ! "$cooldown_hours" =~ ^[0-9]+$ ]]; then
        cooldown_hours=24
    else
        cooldown_hours=$((10#$cooldown_hours))
        if ((cooldown_hours < 1 || cooldown_hours > 87600)); then
            cooldown_hours=24
        fi
    fi
    if [[ -r "$state_file" ]]; then
        IFS=$'\t' read -r previous_state previous_notification previous_severity < "$state_file" || true
    fi
    now="$(date +%s)"

    if ((HEALTH_CHECK_ISSUES)); then
        if ((HEALTH_CHECK_ROOT_CRITICAL)); then
            current_severity="root-critical"
        fi
        if [[ "$previous_state" != "issue" || ! "$previous_notification" =~ ^[0-9]+$ ]] ||
            ((now >= previous_notification + cooldown_hours * 3600)); then
            should_notify=1
        fi
        if [[ "$current_severity" == "root-critical" && "$previous_severity" != "root-critical" ]]; then
            should_notify=1
        fi
        if ((should_notify)); then
            local title="Snorlaxd health alert"
            if [[ "$current_severity" == "root-critical" ]]; then
                title="Snorlaxd critical storage alert"
            fi
            if ! health_check_send_notification "$title" \
                "Health check found ${HEALTH_CHECK_ISSUES} issue(s):"$'\n'"${HEALTH_CHECK_ISSUE_SUMMARY}"; then
                printf '   %b[ WARN ]%b Could not send the health alert to NTFY.\n' "$YE" "$N" >&2
                return 1
            fi
            if ! health_check_write_alert_state issue "$now" "$current_severity"; then
                printf '   %b[ WARN ]%b Could not save health alert cooldown state.\n' "$YE" "$N" >&2
                return 1
            fi
            health_check_report_info "Health alert sent to the configured NTFY topic."
        else
            if ! health_check_write_alert_state issue "$previous_notification" "$current_severity"; then
                printf '   %b[ WARN ]%b Could not save health alert state.\n' "$YE" "$N" >&2
                return 1
            fi
            health_check_report_info "Repeat health alert suppressed by the ${cooldown_hours}-hour cooldown."
        fi
    elif [[ "$previous_state" == "issue" ]]; then
        if ! health_check_send_notification "Snorlaxd health recovered" \
            "The latest health check found no monitored issues."; then
            printf '   %b[ WARN ]%b Could not send the recovery alert to NTFY.\n' "$YE" "$N" >&2
            return 1
        fi
        if ! health_check_write_alert_state clear "$now"; then
            printf '   %b[ WARN ]%b Could not save recovered health alert state.\n' "$YE" "$N" >&2
            return 1
        fi
        health_check_report_info "Recovery alert sent to the configured NTFY topic."
    fi
    return 0
}

health_check_storage() {
    local warning_percent="${SNORLAXD_STORAGE_WARN_PERCENT:-85}"
    local critical_percent="${SNORLAXD_STORAGE_CRITICAL_PERCENT:-95}"
    local mount_point label disk_status used_percent device output
    local capacity_data="" total_kib="" used_kib="" available_kib="" sample_time
    local root_min_free_gib="${SNORLAXD_ROOT_MIN_FREE_GIB:-5}"
    local -a paths=("/") tracked_mounts=()

    if [[ ! "$warning_percent" =~ ^[0-9]+$ || ! "$critical_percent" =~ ^[0-9]+$ ]]; then
        health_check_report_issue "Storage thresholds are invalid; set warning < critical between 1 and 100."
        return
    fi
    warning_percent=$((10#$warning_percent))
    critical_percent=$((10#$critical_percent))
    if ((warning_percent < 1 || critical_percent > 100 || warning_percent >= critical_percent)); then
        health_check_report_issue "Storage thresholds are invalid; set warning < critical between 1 and 100."
        return
    fi
    if [[ ! "$root_min_free_gib" =~ ^[0-9]+$ ]]; then
        health_check_report_issue "SNORLAXD_ROOT_MIN_FREE_GIB must be a positive whole number."
        return
    fi
    root_min_free_gib=$((10#$root_min_free_gib))
    if ((root_min_free_gib < 1 || root_min_free_gib > 1000000)); then
        health_check_report_issue "SNORLAXD_ROOT_MIN_FREE_GIB must be between 1 and 1000000."
        return
    fi
    sample_time="$(date +%s)"

    for mount_point in ${TRACKED_MOUNTS:-}; do
        [[ -n "$mount_point" ]] && tracked_mounts+=("$mount_point")
    done
    if declare -F discover_configured_mounts >/dev/null 2>&1; then
        local discovered_mounts
        discovered_mounts="$(discover_configured_mounts)"
        for mount_point in $discovered_mounts; do
            paths+=("$mount_point")
        done
    fi
    if ((${#tracked_mounts[@]})); then
        paths+=("${tracked_mounts[@]}")
    fi

    local -a seen_paths=()
    for mount_point in "${paths[@]}"; do
        [[ -n "$mount_point" ]] || continue
        local seen=0 existing_path
        if ((${#seen_paths[@]})); then
            for existing_path in "${seen_paths[@]}"; do
                [[ "$existing_path" == "$mount_point" ]] && seen=1 && break
            done
        fi
        ((seen)) && continue
        seen_paths+=("$mount_point")

        if [[ "$mount_point" != "/" ]] && ! mountpoint -q "$mount_point" 2>/dev/null; then
            health_check_report_issue "Expected mount is not mounted: ${mount_point}."
            continue
        fi

        label="Root"
        [[ "$mount_point" != "/" ]] && label="$mount_point"
        disk_status="$(df -hP "$mount_point" 2>/dev/null | awk 'NR == 2 {print $4 " available (" $5 " used)"}')"
        capacity_data="$(df -Pk "$mount_point" 2>/dev/null | awk 'NR == 2 {gsub(/%/, "", $5); print $2 "\t" $3 "\t" $4 "\t" $5}')"
        read -r total_kib used_kib available_kib used_percent <<< "$capacity_data"
        if [[ -z "$disk_status" || ! "$used_percent" =~ ^[0-9]+$ ||
            ! "$total_kib" =~ ^[0-9]+$ || ! "$used_kib" =~ ^[0-9]+$ ||
            ! "$available_kib" =~ ^[0-9]+$ ]]; then
            health_check_report_issue "Could not read filesystem capacity for ${label}."
        else
            if ((used_percent >= critical_percent)); then
                health_check_report_issue "${label} is critically full: ${disk_status}."
                if [[ "$mount_point" == "/" ]]; then
                    HEALTH_CHECK_ROOT_CRITICAL=1
                fi
            elif ((used_percent >= warning_percent)); then
                health_check_report_issue "${label} is running low: ${disk_status}."
            else
                health_check_report_ok "${label}: ${disk_status}."
            fi
            if [[ "$mount_point" == "/" ]] && ((available_kib < root_min_free_gib * 1024 * 1024)); then
                health_check_report_issue "Root has less than ${root_min_free_gib} GiB available; Snorlaxd live sorting is paused."
            fi
            if ! health_check_store_storage_sample "$mount_point" "$sample_time" "$total_kib" "$used_kib" "$available_kib"; then
                health_check_report_issue "Could not save storage history for ${label}."
            else
                health_check_report_storage_trend "$mount_point" "$label"
            fi
        fi
    done

    if ! command -v smartctl >/dev/null 2>&1 || ! command -v lsblk >/dev/null 2>&1; then
        health_check_report_info "SMART health not checked; install smartmontools to enable it."
    else
        local smart_devices=0
        while IFS= read -r device; do
            [[ -n "$device" ]] || continue
            smart_devices=$((smart_devices + 1))
            output="$(smartctl -H -- "$device" 2>&1 || true)"
            if grep -qi 'overall-health.*PASSED\|SMART Health Status: OK' <<< "$output"; then
                health_check_report_ok "SMART health passed: ${device}."
            elif grep -qi 'overall-health.*FAILED\|SMART Health Status:.*FAILED' <<< "$output"; then
                health_check_report_issue "SMART reports a failing device: ${device}."
            else
                health_check_report_info "SMART status unavailable for ${device}; check device support and permissions."
            fi
        done < <(lsblk -dnpo NAME,TYPE 2>/dev/null | awk '$2 == "disk" {print $1}')
        ((smart_devices)) || health_check_report_info "No disk devices found for SMART checks."
    fi

    if command -v btrfs >/dev/null 2>&1 && command -v findmnt >/dev/null 2>&1; then
        local btrfs_mount
        while IFS= read -r btrfs_mount; do
            [[ -n "$btrfs_mount" ]] || continue
            output="$(btrfs scrub status "$btrfs_mount" 2>&1 || true)"
            if grep -Eqi 'read.*errors:[[:space:]]*[1-9]|csum.*errors:[[:space:]]*[1-9]|uncorrectable.*[1-9]|Error summary:.*=[[:space:]]*[1-9]' <<< "$output"; then
                health_check_report_issue "Btrfs scrub reports errors on ${btrfs_mount}."
            elif grep -Eqi 'scrub started|scrub finished|scrub status' <<< "$output"; then
                health_check_report_ok "Btrfs scrub status checked: ${btrfs_mount}."
            else
                health_check_report_info "No readable Btrfs scrub history for ${btrfs_mount}."
            fi
        done < <(findmnt -rn -t btrfs -o TARGET 2>/dev/null)
    fi

    if command -v zpool >/dev/null 2>&1; then
        output="$(zpool status 2>&1 || true)"
        if grep -Eqi 'state:[[:space:]]*(DEGRADED|FAULTED|UNAVAIL)|scan: scrub repaired .* with [1-9][0-9]* errors|errors:.*[1-9][0-9]* data errors' <<< "$output"; then
            health_check_report_issue "ZFS reports a pool or device health problem."
        elif grep -Eqi 'scan: scrub repaired .* with 0 errors' <<< "$output"; then
            health_check_report_ok "ZFS scrub completed without errors."
        elif grep -qi 'state:[[:space:]]*ONLINE' <<< "$output" &&
            grep -qi 'errors: No known data errors' <<< "$output"; then
            health_check_report_ok "ZFS pools are online; no data errors are reported."
            if grep -qi 'scan: none requested' <<< "$output" || ! grep -qi 'scan: scrub' <<< "$output"; then
                health_check_report_info "No completed ZFS scrub result is available."
            fi
        else
            health_check_report_info "ZFS pool status unavailable or no pools are configured."
        fi
    fi
}

health_check_qbittorrent() {
    local cookie_file response stalled_json stalled_count
    if [[ -z "${QBT_HOST:-}" ]]; then
        health_check_report_info "qBittorrent check skipped; QBT_HOST is not configured."
        return
    fi
    if ! command -v curl >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1 ||
        ! declare -F qbt_api_login >/dev/null 2>&1 || ! declare -F qbt_api_get >/dev/null 2>&1; then
        health_check_report_issue "qBittorrent check unavailable; curl, jq, or the qBittorrent API module is missing."
        return
    fi

    cookie_file="$(mktemp "${TMPDIR:-/tmp}/snorlaxd-health-qbt.XXXXXX")" || {
        health_check_report_issue "Could not create a temporary qBittorrent API cookie file."
        return
    }
    if ! qbt_api_login "$cookie_file"; then
        rm -f -- "$cookie_file"
        health_check_report_issue "qBittorrent API authentication failed."
        return
    fi
    response="$(qbt_api_get "$cookie_file" "/api/v2/torrents/info?filter=all")"
    rm -f -- "$cookie_file"
    if ! jq -e 'type == "array"' <<< "$response" >/dev/null 2>&1; then
        health_check_report_issue "qBittorrent API returned an invalid torrent status response."
        return
    fi
    stalled_json="$(jq -r '[.[] | select(.state == "stalledDL" and (.dlspeed // 0) == 0) | .name] | .[]' <<< "$response")"
    if [[ -n "$stalled_json" ]]; then
        stalled_count="$(printf '%s\n' "$stalled_json" | wc -l | tr -d ' ')"
        health_check_report_issue "${stalled_count} qBittorrent download(s) are stalled: $(printf '%s' "$stalled_json" | head -n 3 | paste -sd ', ' -)."
    else
        health_check_report_ok "qBittorrent API is healthy; no stalled downloads."
    fi
}

health_check_media_apis() {
    local url code
    if [[ -n "${PLEX_HOST:-}" && -n "${PLEX_TOKEN:-}" && "$PLEX_TOKEN" != "your_plex_token" ]]; then
        url="$(build_base_url "$PLEX_HOST" "${PLEX_PORT:-32400}")/identity?X-Plex-Token=${PLEX_TOKEN}"
        code="$(health_check_http_status "$url" 2>/dev/null || true)"
        if [[ "$code" == "200" ]]; then
            health_check_report_ok "Plex API is responding."
        else
            health_check_report_issue "Plex API check failed (HTTP ${code:-unavailable})."
        fi
    else
        health_check_report_info "Plex API check skipped; host or token is not configured."
    fi

    if [[ -n "${JELLYFIN_HOST:-}" && -n "${JELLYFIN_API_KEY:-}" && "$JELLYFIN_API_KEY" != "your_jellyfin_api_key" ]]; then
        url="$(build_base_url "$JELLYFIN_HOST" "${JELLYFIN_PORT:-8096}")/System/Info/Public"
        code="$(health_check_http_status "$url" -H "X-Emby-Token: ${JELLYFIN_API_KEY}" 2>/dev/null || true)"
        if [[ "$code" == "200" ]]; then
            health_check_report_ok "Jellyfin API is responding."
        else
            health_check_report_issue "Jellyfin API check failed (HTTP ${code:-unavailable})."
        fi
    else
        health_check_report_info "Jellyfin API check skipped; host or API key is not configured."
    fi
}

health_check_sort_log() {
    local latest_sort
    if [[ ! -r "$SORT_LOG" ]]; then
        health_check_report_info "No readable sort log is available."
        return
    fi
    latest_sort="$(grep 'AMC run mode=' "$SORT_LOG" | tail -n 1 || true)"
    if [[ -z "$latest_sort" ]]; then
        health_check_report_info "No completed FileBot sort is recorded yet."
    elif [[ "$latest_sort" =~ exit=([0-9]+) ]] && ((BASH_REMATCH[1] == 0)); then
        health_check_report_ok "Latest FileBot sort completed successfully."
    else
        health_check_report_issue "Latest FileBot sort failed; review ${AMC_LOG}."
    fi
}

health_check_run() {
    local notification_status=0
    HEALTH_CHECK_ISSUES=0
    HEALTH_CHECK_ISSUE_SUMMARY=""
    HEALTH_CHECK_ROOT_CRITICAL=0
    printf '  %bSTORAGE & PIPELINE HEALTH CHECK%b\n' "$WH" "$N"
    divider

    health_check_storage
    health_check_qbittorrent
    health_check_media_apis
    health_check_sort_log

    health_check_handle_alerts || notification_status=1
    if ((HEALTH_CHECK_ISSUES)); then
        printf '   %b%d issue(s) found.%b\n' "$YE" "$HEALTH_CHECK_ISSUES" "$N"
        return 1
    fi
    printf '   %bNo issues found.%b\n' "$GR" "$N"
    return "$notification_status"
}
