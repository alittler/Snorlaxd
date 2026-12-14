#!/usr/bin/env bash
set -euo pipefail

readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
readonly PREVIEW_STATE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/snorlaxd-preview.XXXXXX")"
trap 'rm -rf -- "$PREVIEW_STATE_DIR"' EXIT

if ! command -v git >/dev/null 2>&1; then
    echo "Git is required to identify the local preview source." >&2
    exit 1
fi

if ! PREVIEW_SOURCE_VERSION="$(git -C "$SCRIPT_DIR" rev-parse --verify HEAD)"; then
    echo "Could not determine the preview source commit." >&2
    exit 1
fi
if [[ ! "$PREVIEW_SOURCE_VERSION" =~ ^[[:xdigit:]]{40}$ ]]; then
    echo "Could not determine the preview source commit." >&2
    exit 1
fi
if ! PREVIEW_COMMIT_COUNT="$(git -C "$SCRIPT_DIR" rev-list --count HEAD)"; then
    echo "Could not determine the preview commit count." >&2
    exit 1
fi
if [[ ! "$PREVIEW_COMMIT_COUNT" =~ ^[0-9]+$ ]]; then
    echo "Could not determine the preview commit count." >&2
    exit 1
fi

preview_files=(
    bin/snorlaxd
    bin/snorlaxd-update
    bin/snorlaxd-backup
    install.sh
    modules/mounts-module.sh
    modules/linux-updates.sh
    modules/qbt-module.sh
    modules/health-checks.sh
    modules/duplicate_scanner.py
)
if ! PREVIEW_SOURCE_FINGERPRINT="$(
    for preview_file in "${preview_files[@]}"; do
        printf '%s\t' "$preview_file"
        git -C "$SCRIPT_DIR" hash-object "$SCRIPT_DIR/$preview_file"
    done | git -C "$SCRIPT_DIR" hash-object --stdin
)"; then
    echo "Could not calculate the preview source fingerprint." >&2
    exit 1
fi
if [[ ! "$PREVIEW_SOURCE_FINGERPRINT" =~ ^[[:xdigit:]]{40}$ ]]; then
    echo "Could not calculate the preview source fingerprint." >&2
    exit 1
fi

PREVIEW_VERSION="${PREVIEW_COMMIT_COUNT}+${PREVIEW_SOURCE_FINGERPRINT:0:12}"
PREVIEW_SOURCE_DIRTY=false
if [[ -n "$(git -C "$SCRIPT_DIR" status --porcelain -- "${preview_files[@]}")" ]]; then
    PREVIEW_SOURCE_DIRTY=true
fi

echo "Preview version: ${PREVIEW_VERSION} (commit count + source fingerprint)"
if [[ "$PREVIEW_SOURCE_DIRTY" == "true" ]]; then
    echo "Preview source: ${PREVIEW_SOURCE_VERSION:0:12} (local edits)"
else
    echo "Preview source: ${PREVIEW_SOURCE_VERSION:0:12}"
fi
echo "Launching the local menu. State is temporary; menu actions may affect this Mac."

export SNORLAXD_PREVIEW_MODE=true
export SNORLAXD_PREVIEW_VERSION="$PREVIEW_VERSION"
export SNORLAXD_PREVIEW_SOURCE_VERSION="$PREVIEW_SOURCE_VERSION"
export SNORLAXD_PREVIEW_SOURCE_DIRTY="$PREVIEW_SOURCE_DIRTY"
export SNORLAXD_STATE_DIR="$PREVIEW_STATE_DIR"
export SNORLAXD_AUTO_UPDATE=false

while true; do
    if "$SCRIPT_DIR/bin/snorlaxd"; then
        exit 0
    else
        preview_status=$?
    fi

    if ((preview_status == 75)); then
        echo "Restarting the local preview."
        continue
    fi
    exit "$preview_status"
done
