#!/usr/bin/env bash
set -euo pipefail

readonly PREVIEW_HOST="alittler@AndrewNAS"
readonly PREVIEW_DIR="/tmp/snorlaxd-preview"
readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

for command_name in rsync ssh; do
    if ! command -v "$command_name" >/dev/null 2>&1; then
        echo "Required command is missing: $command_name" >&2
        exit 1
    fi
done

echo "With password-based SSH, expect two password prompts: one to sync the file and one to launch the preview."
printf 'bin/snorlaxd\0bin/snorlaxd-update\0modules/mounts-module.sh\0modules/linux-updates.sh\0modules/qbt-module.sh\0' |
    rsync -az --from0 --files-from=- \
    --rsync-path="mkdir -p ${PREVIEW_DIR}/bin ${PREVIEW_DIR}/modules && rsync" \
    "$SCRIPT_DIR/" \
    "$PREVIEW_HOST:$PREVIEW_DIR/"

echo "Preview synced to ${PREVIEW_HOST}:${PREVIEW_DIR}. The next password prompt launches it."
exec ssh -t "$PREVIEW_HOST" \
    'SNORLAXD_STATE_DIR=/var/lib/snorlaxd SNORLAXD_AUTO_UPDATE=false SNORLAXD_UPDATE_COMMAND=/tmp/snorlaxd-preview/bin/snorlaxd-update bash /tmp/snorlaxd-preview/bin/snorlaxd'
