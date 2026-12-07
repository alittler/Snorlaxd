#!/usr/bin/env bash

CONFIG_FILE="${SNORLAXD_STATE_DIR:-/var/lib/snorlaxd}/config.env"
if [[ ! -f "$CONFIG_FILE" ]]; then
    echo "Missing configuration file: $CONFIG_FILE" >&2
    exit 1
fi
# shellcheck disable=SC1090
source "$CONFIG_FILE"

QBT_HOST="${QBT_HOST:-}"
QBT_USER="${QBT_USER:-}"
QBT_PASS="${QBT_PASS:-}"
QBT_SAVE_PATH="${QBT_SAVE_PATH:-}"
if [[ -z "$QBT_HOST" || -z "$QBT_USER" || -z "$QBT_PASS" || -z "$QBT_SAVE_PATH" ]]; then
    echo "Set QBT_HOST, QBT_USER, QBT_PASS, and QBT_SAVE_PATH in $CONFIG_FILE." >&2
    exit 1
fi
COOKIE_JAR="/tmp/qbt_cookie_multi.txt"

echo "=== 1. Authenticating ==="
curl -s -c "$COOKIE_JAR" -b "$COOKIE_JAR" \
    -H "Referer: ${QBT_HOST}" \
    -H "Origin: ${QBT_HOST}" \
    --data-urlencode "username=${QBT_USER}" \
    --data-urlencode "password=${QBT_PASS}" \
    "${QBT_HOST}/api/v2/auth/login" > /dev/null

echo "=== 2. Values BEFORE update ==="
curl -s -b "$COOKIE_JAR" "${QBT_HOST}/api/v2/app/preferences" | jq '{
    dl_limit: .dl_limit,
    max_active_downloads: .max_active_downloads,
    save_path: .save_path,
    autorun_enabled: .autorun_enabled,
    autorun_program: .autorun_program
}'

echo -e "\n=== 3. Pushing mixed update payload via API ==="
# We are changing max_active_downloads to 7 (from 5) and testing autorun fields
JSON_PAYLOAD=$(jq -n --arg save_path "$QBT_SAVE_PATH" '{
    max_active_downloads: 7,
    save_path: $save_path,
    autorun_enabled: true,
    autorun_program: "/usr/local/bin/snorlaxd run \"%F\""
}')

http_code=$(curl -s -o /dev/null -w "%{http_code}" -b "$COOKIE_JAR" \
    -H "Referer: ${QBT_HOST}" \
    -H "Origin: ${QBT_HOST}" \
    -X POST "${QBT_HOST}/api/v2/app/setPreferences" \
    --data-urlencode "json=${JSON_PAYLOAD}")

echo "HTTP Status Code: $http_code"

echo -e "\n=== 4. Values AFTER update ==="
curl -s -b "$COOKIE_JAR" "${QBT_HOST}/api/v2/app/preferences" | jq '{
    dl_limit: .dl_limit,
    max_active_downloads: .max_active_downloads,
    save_path: .save_path,
    autorun_enabled: .autorun_enabled,
    autorun_program: .autorun_program
}'
