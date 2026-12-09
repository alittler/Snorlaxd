#!/usr/bin/env bash
# qBittorrent WebUI API authentication, download injection, monitor, and optimization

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

qbt_api_login() {
    local cookie_file="$1"
    if [ -z "${QBT_HOST:-}" ]; then
        fail "QBT_HOST is not set in config.env."
        return 1
    fi

    local qbt_url
    qbt_url=$(build_base_url "$QBT_HOST" "")
    local qbt_user="${QBT_USER:-}"
    local qbt_pass="${QBT_PASS:-}"

    local login_out login_code login_body
    login_out=$(curl -s -w "\n%{http_code}" -c "$cookie_file" -b "$cookie_file" \
        -H "Referer: ${qbt_url}" \
        -H "Origin: ${qbt_url}" \
        --data-urlencode "username=${qbt_user}" \
        --data-urlencode "password=${qbt_pass}" \
        "${qbt_url}/api/v2/auth/login")

    login_code="${login_out##*$'\n'}"
    login_body="${login_out%$'\n'*}"
    [[ "$login_body" == "$login_code" ]] && login_body=""

    if [[ "$login_code" != "200" && "$login_code" != "204" ]] || [[ -n "$login_body" && "$login_body" != "Ok." ]]; then
        fail "qBittorrent login failed at ${qbt_url} (HTTP ${login_code}, Response: '${login_body:-empty}'). Check QBT_USER / QBT_PASS in config.env."
        return 1
    fi
    return 0
}

qbt_api_get() {
    local cookie_file="$1"
    local endpoint="$2"
    local qbt_url
    qbt_url=$(build_base_url "${QBT_HOST:-http://localhost:8133}" "")

    local response
    response=$(curl -s -b "$cookie_file" "${qbt_url}${endpoint}")
    if ! echo "$response" | jq -e type >/dev/null 2>&1; then
        qbt_api_login "$cookie_file"
        response=$(curl -s -b "$cookie_file" "${qbt_url}${endpoint}")
    fi
    printf "%s" "$response"
}

monitor_qbittorrent_downloads() {
    local initial_response="$1"
    local target_url="$2"
    local cookie_jar="/tmp/qbt_cookie_$$.txt"

    if ! qbt_api_login "$cookie_jar"; then
        rm -f -- "$cookie_jar"
        pause
        return 1
    fi

    while true; do
        clear
        show_main_header
        divider
        echo -e "   ${WH}WIZARD  //  ADD TORRENT VIA API${N}"
        divider
        blank
        echo -e "   ${CY}[ INFO ]${N}  Using target: ${target_url}"
        blank
        echo -e "   ${CY}[ INFO ]${N}  Authenticating with qBittorrent..."
        echo -e "   ${CY}[ INFO ]${N}  Injecting download into qBittorrent..."
        echo -e "${initial_response}"
        echo -e "   ${GR}[  OK  ]${N}  Download successfully pushed to qBittorrent API!"
        blank

        echo "======================================================================"
        echo "  LIVE QBITTORRENT & INOTIFYWAIT MONITOR (Press Enter to return)"
        echo "======================================================================"
        echo "--- All Torrents ($(date +'%T')) ---"
        echo "----------------------------------------------------------------------"

        local response
        response=$(qbt_api_get "$cookie_jar" "/api/v2/torrents/info?filter=all")

        if [ -n "$response" ] && [ "$response" != "[]" ] && echo "$response" | jq -e type >/dev/null 2>&1; then
            local torrent_count
            torrent_count=$(echo "$response" | jq length)
            if [ "$torrent_count" -gt 0 ]; then
                echo "$response" | jq -r '.[]? | "[\((.progress // 0) * 100 | floor)%] \(.name // "Unknown")\n  State: \(.state // "unknown") | DL: \((((.dlspeed // 0) / 1024 / 1024) * 100 | round) / 100) MB/s | ETA: \(((.eta // 0) / 60) | floor) mins\n"'
            else
                echo "  [!] Torrent pending indexing in qBittorrent queue... waiting..."
            fi
        else
            echo "  [!] Connecting to qBittorrent API..."
        fi

        echo "----------------------------------------------------------------------"
        echo "  INOTIFYWAIT WATCHER ACTIVITY (${WATCHING_DIR:-${DEFAULT_TORRENT_DIR:-/mnt/Media/Torrents/finished}}):"

        if [ -f "$WATCHER_LOG" ]; then
            tail -n 4 "$WATCHER_LOG" | sed 's/^/    /'
        else
            echo -e "   ${DI}[ i ] No watcher log activity recorded yet at ${WATCHER_LOG}${N}"
        fi

        echo "----------------------------------------------------------------------"

        printf "   ${DI}Press Enter to return to the menu...${N}"
        if read -t 2 input; then
            echo -e "\nExiting monitor back to menu..."
            sleep 1
            rm -f "$cookie_jar"
            break
        else
            continue
        fi
    done
}

qbt_submit_torrent() {
    local target="$1"
    local qbt_url
    qbt_url=$(build_base_url "${QBT_HOST:-http://localhost:8133}" "")
    local cookie_jar="/tmp/qbt_cookie_$$.txt"

    if ! qbt_api_login "$cookie_jar"; then
        rm -f -- "$cookie_jar"
        pause
        return 1
    fi

    local add_output api_code api_response
    if ! add_output=$(curl -sS -w "\n%{http_code}" -b "$cookie_jar" \
        -H "Referer: ${qbt_url}" \
        --form-string "urls=${target}" \
        "${qbt_url}/api/v2/torrents/add"); then
        rm -f -- "$cookie_jar"
        fail "Could not submit the torrent to qBittorrent at ${qbt_url}."
        pause
        return 1
    fi

    api_code="${add_output##*$'\n'}"
    api_response="${add_output%$'\n'*}"
    rm -f -- "$cookie_jar"
    if [[ "$api_code" != "200" && "$api_code" != "204" ]] || [[ "$api_response" != "Ok." ]]; then
        fail "qBittorrent rejected the torrent (HTTP ${api_code}, response: ${api_response:-empty})."
        pause
        return 1
    fi
    monitor_qbittorrent_downloads "$api_response" "$target"
}

qbt_add_torrent_link() {
    local target=""
    printf "   Enter a torrent HTTP(S) URL or magnet link (blank cancels): "
    if ! IFS= read -r target; then
        fail "Could not read the torrent link."
        return 1
    fi
    [[ -n "$target" ]] || return 0
    case "$target" in
        http://*|https://*|magnet:\?*) ;;
        *)
            fail "Enter a link starting with http://, https://, or magnet:?."
            pause
            return 1
            ;;
    esac

    qbt_submit_torrent "$target"
}

qbt_add_download() {
    qbt_submit_torrent "https://webtorrent.io/torrents/big-buck-bunny.torrent"
}

optimize_qbittorrent() {
    section_header "WIZARD  //  QBITTORRENT API OPTIMIZATION"

    local qbt_url
    qbt_url=$(build_base_url "${QBT_HOST:-http://localhost:8133}" "")
    local cookie_jar="/tmp/qbt_cookie_$$.txt"

    local save_dir="${QBT_CONTAINER_FINISHED:-/torrents/finished}"
    local temp_path="${QBT_CONTAINER_TEMP:-/torrents/temp}"
    local temp_en="${QBT_TEMP_PATH_ENABLED:-true}"
    local max_dl="${QBT_MAX_DOWNLOADS:-5}"
    local max_ul="${QBT_MAX_UPLOADS:-5}"
    local max_tor="${QBT_MAX_TORRENTS:-10}"
    local up_lim="${SPEEDTEST_UP_LIMIT:-1324098}"
    local dl_lim="${SPEEDTEST_DL_LIMIT:-7066736}"
    local encryption="${QBT_ENCRYPTION:-2}"
    local autorun_en="${AUTORUN_ENABLED:-false}"
    local autorun_prog="${AUTORUN_PROGRAM:-${SCRIPT_DIR}/${SCRIPT_NAME}.sh run \"%F\"}"

    local seed_time_en="${QBT_MAX_SEEDING_TIME_ENABLED:-true}"
    local seed_time="${QBT_MAX_SEEDING_TIME:-1440}"
    local seed_act="${QBT_MAX_RATIO_ACT:-3}"
    local add_tr_url_en="${QBT_ADD_TRACKERS_FROM_URL_ENABLED:-true}"
    local tr_url="${QBT_ADD_TRACKERS_URL:-https://raw.githubusercontent.com/ngosang/trackerslist/master/trackers_best.txt}"
    local merge_tr="${QBT_MERGE_TRACKERS:-true}"

    info "Applying the following configuration to qBittorrent:"
    thin
    echo -e "   • Save Path:             ${CY}${save_dir}${N}"
    echo -e "   • Temp Path:             ${CY}${temp_path} (Enabled: ${temp_en})${N}"
    echo -e "   • Max Active Downloads:  ${CY}${max_dl}${N}"
    echo -e "   • Max Active Uploads:    ${CY}${max_ul}${N}"
    echo -e "   • Max Active Torrents:   ${CY}${max_tor}${N}"
    echo -e "   • Upload Limit (B/s):    ${CY}${up_lim}${N}"
    echo -e "   • Download Limit (B/s):  ${CY}${dl_lim}${N}"
    echo -e "   • Encryption Mode:       ${CY}${encryption}${N}"
    echo -e "   • Seeding Time Limit:    ${CY}${seed_time} mins (Action Code: ${seed_act})${N}"
    echo -e "   • Auto-Add Trackers:     ${CY}${add_tr_url_en}${N}"
    echo -e "   • Merge Trackers:        ${CY}${merge_tr}${N}"
    echo -e "   • AutoRun Enabled:       ${CY}${autorun_en}${N}"
    echo -e "   • AutoRun Program:       ${CY}${autorun_prog}${N}"
    thin
    blank

info "Authenticating with qBittorrent at ${qbt_url}..."
    if ! qbt_api_login "$cookie_jar"; then
        rm -f "$cookie_jar"
        pause
        return 1
    fi

    local json_payload
    json_payload=$(jq -n \
        --arg sd "$save_dir" \
        --arg tp "$temp_path" \
        --arg te "$temp_en" \
        --arg md "$max_dl" \
        --arg mu "$max_ul" \
        --arg mt "$max_tor" \
        --arg enc "$encryption" \
        --arg ul "$up_lim" \
        --arg dl "$dl_lim" \
        --arg ae "$autorun_en" \
        --arg ap "$autorun_prog" \
        --arg seed_time_en "$seed_time_en" \
        --arg seed_time "$seed_time" \
        --arg seed_act "$seed_act" \
        --arg add_tr_url_en "$add_tr_url_en" \
        --arg tr_url "$tr_url" \
        --arg merge_tr "$merge_tr" \
        '{
            max_active_downloads: ($md | tonumber),
            max_active_uploads: ($mu | tonumber),
            max_active_torrents: ($mt | tonumber),
            save_path: $sd,
            temp_path: $tp,
            temp_path_enabled: ($te == "true"),
            encryption: ($enc | tonumber),
            up_limit: ($ul | tonumber),
            dl_limit: ($dl | tonumber),
            autorun_enabled: ($ae == "true"),
            autorun_program: $ap,
            max_seeding_time_enabled: ($seed_time_en == "true"),
            max_seeding_time: ($seed_time | tonumber),
            max_ratio_act: ($seed_act | tonumber),
            add_trackers_from_url_enabled: ($add_tr_url_en == "true"),
            add_trackers_url: $tr_url,
            merge_trackers: ($merge_tr == "true"),
            rss_processing_enabled: true,
            rss_auto_downloading_enabled: true
        }' 2>/dev/null)

    if [ -z "$json_payload" ]; then
        fail "Failed to build valid JSON payload — check numeric/boolean QBT_* values in config.env."
        rm -f "$cookie_jar"
        pause
        return 1
    fi
    
    local http_code
    http_code=$(curl -s -o /dev/null -w "%{http_code}" -b "$cookie_jar" \
        -H "Referer: ${qbt_url}" \
        -H "Origin: ${qbt_url}" \
        -X POST "${qbt_url}/api/v2/app/setPreferences" \
        --data-urlencode "json=${json_payload}")

    blank
    if [[ "$http_code" == "200" || "$http_code" == "204" ]]; then
        ok "API Update Successful (HTTP Status: ${http_code})"
    else
        fail "WARNING: Received HTTP Status: ${http_code}"
        info "Explanation: HTTP 000 = qBittorrent unreachable; HTTP 403 = invalid QBT_USER/QBT_PASS or banned IP."
    fi

    rm -f "$cookie_jar"
    pause
}
