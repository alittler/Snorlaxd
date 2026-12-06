#!/usr/bin/env bash

QBT_HOST="http://192.168.0.42:8133"
QBT_USER="alittler"
QBT_PASS="d020370abe"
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
JSON_PAYLOAD='{"max_active_downloads":7,"save_path":"/mnt/Media/Torrents/finished","autorun_enabled":true,"autorun_program":"/mnt/Media/Torrents/filebot-sort.sh run \"%F\""}'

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
