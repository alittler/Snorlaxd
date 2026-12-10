#!/usr/bin/env bash
set -euo pipefail

readonly PREVIEW_HOST="alittler@AndrewNAS"
readonly PREVIEW_DIR="/tmp/snorlaxd-preview"
readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

for command_name in git rsync ssh; do
    if ! command -v "$command_name" >/dev/null 2>&1; then
        echo "Required command is missing: $command_name" >&2
        exit 1
    fi
done

while true; do
    PREVIEW_SOURCE_VERSION="$(git -C "$SCRIPT_DIR" rev-parse --verify HEAD)"
    if [[ ! "$PREVIEW_SOURCE_VERSION" =~ ^[[:xdigit:]]{40}$ ]]; then
        echo "Could not determine the preview source commit." >&2
        exit 1
    fi
    PREVIEW_COMMIT_COUNT="$(git -C "$SCRIPT_DIR" rev-list --count HEAD)"
    if [[ ! "$PREVIEW_COMMIT_COUNT" =~ ^[0-9]+$ ]]; then
        echo "Could not determine the preview commit count." >&2
        exit 1
    fi
    preview_files=(
        bin/snorlaxd
        bin/snorlaxd-update
        bin/snorlaxd-backup
        modules/mounts-module.sh
        modules/linux-updates.sh
        modules/qbt-module.sh
        modules/health-checks.sh
    )
    PREVIEW_SOURCE_FINGERPRINT="$(
        for preview_file in "${preview_files[@]}"; do
            printf '%s\t' "$preview_file"
            git -C "$SCRIPT_DIR" hash-object "$SCRIPT_DIR/$preview_file"
        done | git -C "$SCRIPT_DIR" hash-object --stdin
    )"
    if [[ ! "$PREVIEW_SOURCE_FINGERPRINT" =~ ^[[:xdigit:]]{40}$ ]]; then
        echo "Could not calculate the preview source fingerprint." >&2
        exit 1
    fi
    PREVIEW_VERSION="${PREVIEW_COMMIT_COUNT}+${PREVIEW_SOURCE_FINGERPRINT:0:12}"
    PREVIEW_SOURCE_DIRTY=false
    if [[ -n "$(git -C "$SCRIPT_DIR" status --porcelain -- "${preview_files[@]}")" ]]; then
        PREVIEW_SOURCE_DIRTY=true
    fi

    echo "With password-based SSH, expect two password prompts: one to sync the files and one to launch the preview."
    printf '%s\0' "${preview_files[@]}" |
        rsync -az --from0 --files-from=- \
        --rsync-path="mkdir -p ${PREVIEW_DIR}/bin ${PREVIEW_DIR}/modules && rsync" \
        "$SCRIPT_DIR/" \
        "$PREVIEW_HOST:$PREVIEW_DIR/"

    echo "Preview synced to ${PREVIEW_HOST}:${PREVIEW_DIR}. The next password prompt launches it."
    echo "Preview version: ${PREVIEW_VERSION} (commit count + source fingerprint)"
    if [[ "$PREVIEW_SOURCE_DIRTY" == "true" ]]; then
        echo "Preview source commit: ${PREVIEW_SOURCE_VERSION:0:12} (local edits)"
    else
        echo "Preview source commit: ${PREVIEW_SOURCE_VERSION:0:12}"
    fi

    remote_command="SNORLAXD_PREVIEW_MODE=true SNORLAXD_PREVIEW_GIT_HELPER=true SNORLAXD_PREVIEW_VERSION=${PREVIEW_VERSION} SNORLAXD_PREVIEW_SOURCE_VERSION=${PREVIEW_SOURCE_VERSION} SNORLAXD_PREVIEW_SOURCE_DIRTY=${PREVIEW_SOURCE_DIRTY} SNORLAXD_STATE_DIR=/var/lib/snorlaxd SNORLAXD_AUTO_UPDATE=false SNORLAXD_UPDATE_COMMAND=${PREVIEW_DIR}/bin/snorlaxd-update bash ${PREVIEW_DIR}/bin/snorlaxd"
    if ssh -t "$PREVIEW_HOST" "$remote_command"; then
        exit 0
    else
        preview_status=$?
    fi

    if ((preview_status == 75)); then
        echo "Preview restart requested; resyncing and relaunching."
        continue
    fi
    if ((preview_status == 76)); then
        if [[ -n "$(git -C "$SCRIPT_DIR" status --porcelain)" ]]; then
            echo "Local changes to review before pushing:"
            git -C "$SCRIPT_DIR" status --short
            printf 'Stage and commit all listed changes before pushing? (y/N): '
            if ! IFS= read -r commit_confirm || [[ ! "$commit_confirm" =~ ^[Yy]$ ]]; then
                echo "Push cancelled. No changes were committed or pushed."
                exit 1
            fi
            printf 'Commit message: '
            if ! IFS= read -r commit_message || [[ -z "$commit_message" ]]; then
                echo "Push cancelled. A non-empty commit message is required." >&2
                exit 1
            fi
            if ! git -C "$SCRIPT_DIR" add -A; then
                echo "Could not stage local changes; nothing was pushed." >&2
                exit 1
            fi
            if git -C "$SCRIPT_DIR" commit -m "$commit_message"; then
                echo "Local changes committed."
            else
                commit_status=$?
                echo "Commit failed; nothing was pushed." >&2
                exit "$commit_status"
            fi
        fi
        echo "Pushing committed changes on the current branch to its configured upstream..."
        if git -C "$SCRIPT_DIR" push; then
            echo "Git push completed. Resyncing and relaunching the preview."
            continue
        else
            push_status=$?
            echo "Git push failed; resolve the Git error and retry from the preview." >&2
            exit "$push_status"
        fi
    fi
    exit "$preview_status"
done
