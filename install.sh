#!/usr/bin/env bash
set -euo pipefail

if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    COLOR_RESET=$'\033[0m'
    COLOR_BOLD=$'\033[1m'
    COLOR_CYAN=$'\033[0;36m'
    COLOR_GREEN=$'\033[0;32m'
    COLOR_YELLOW=$'\033[0;33m'
else
    COLOR_RESET=""
    COLOR_BOLD=""
    COLOR_CYAN=""
    COLOR_GREEN=""
    COLOR_YELLOW=""
fi

readonly REPOSITORY="alittler/Snorlaxd"
readonly RELEASE_API_URL="https://api.github.com/repos/${REPOSITORY}/releases/latest"
readonly MAIN_ARCHIVE_URL="https://codeload.github.com/${REPOSITORY}/tar.gz/refs/heads/main"
readonly MAIN_VERSION_API_URL="https://api.github.com/repos/${REPOSITORY}/commits/main"

INSTALL_DIR="${SNORLAXD_INSTALL_DIR:-/opt/snorlaxd}"
STATE_DIR="${SNORLAXD_STATE_DIR:-/var/lib/snorlaxd}"
readonly BIN_DIR="/usr/local/bin"
SERVICE_USER="${SUDO_USER:-$(id -un)}"
INSTALL_SERVICE=1
SOURCE_DIR=""
TEMP_DIR=""
SOURCE_REF="${SNORLAXD_SOURCE_REF:-}"
SOURCE_VERSION="${SNORLAXD_SOURCE_VERSION:-}"

usage() {
    cat <<'USAGE'
Usage: install.sh [options]

Options:
  --install-dir DIR  Shared application files (default: /opt/snorlaxd)
  --state-dir DIR    Host-specific config and runtime data (default: /var/lib/snorlaxd)
  --user USER        Account that runs the service (default: invoking user)
  --no-service       Install files without creating/enabling a systemd unit
  --help             Show this help

Can be run from a clone or fetched directly with curl and piped to bash.
USAGE
}

while (($#)); do
    case "$1" in
        --install-dir|--state-dir|--user)
            if (($# < 2)) || [[ -z "$2" ]]; then
                echo "Missing value for $1" >&2
                exit 2
            fi
            case "$1" in
                --install-dir) INSTALL_DIR="$2" ;;
                --state-dir) STATE_DIR="$2" ;;
                --user) SERVICE_USER="$2" ;;
            esac
            shift 2
            ;;
        --no-service)
            INSTALL_SERVICE=0
            shift
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

cleanup() {
    if [[ -n "$TEMP_DIR" ]]; then
        rm -rf "$TEMP_DIR"
    fi
}
trap cleanup EXIT

if [[ -n "${BASH_SOURCE[0]:-}" ]]; then
    candidate_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd || true)"
    if [[ -n "$candidate_dir" && -f "$candidate_dir/bin/snorlaxd" ]]; then
        SOURCE_DIR="$candidate_dir"
    fi
fi

if [[ -z "$SOURCE_DIR" ]]; then
    command -v curl >/dev/null 2>&1 || { echo "curl is required to download Snorlaxd." >&2; exit 1; }
    command -v tar >/dev/null 2>&1 || { echo "tar is required to unpack Snorlaxd." >&2; exit 1; }
    TEMP_DIR="$(mktemp -d)"
    mkdir "$TEMP_DIR/source"
    if [[ -z "$SOURCE_REF" ]]; then
        release_metadata="${TEMP_DIR}/release.json"
        if ! release_status="$(curl -sS --retry 2 --connect-timeout 10 \
            -H "Accept: application/vnd.github+json" \
            -o "$release_metadata" -w "%{http_code}" "$RELEASE_API_URL")"; then
            echo "Could not check for the latest Snorlaxd release." >&2
            exit 1
        fi
        case "$release_status" in
            200)
                SOURCE_REF="$(sed -nE 's/^[[:space:]]*"tag_name":[[:space:]]*"([^"]+)",?$/\1/p' \
                    "$release_metadata" | head -n 1)"
                if [[ ! "$SOURCE_REF" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
                    echo "The latest Snorlaxd release has an invalid semantic version tag." >&2
                    exit 1
                fi
                SOURCE_VERSION="$SOURCE_REF"
                ;;
            404)
                SOURCE_REF="$(curl -fsSL --retry 2 --connect-timeout 10 \
                    -H "Accept: application/vnd.github+json" "$MAIN_VERSION_API_URL" |
                    sed -nE 's/^[[:space:]]*"sha": "([[:xdigit:]]{40})",?$/\1/p' |
                    head -n 1)"
                if [[ ! "$SOURCE_REF" =~ ^[[:xdigit:]]{40}$ ]]; then
                    echo "Could not read the latest Snorlaxd commit from GitHub." >&2
                    exit 1
                fi
                SOURCE_VERSION="dev-${SOURCE_REF:0:12}"
                ;;
            *)
                echo "GitHub returned HTTP ${release_status} while checking Snorlaxd releases." >&2
                exit 1
                ;;
        esac
    fi

    case "$SOURCE_REF" in
        main) source_archive_url="$MAIN_ARCHIVE_URL" ;;
        v[0-9]*)
            if [[ ! "$SOURCE_REF" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ||
                "$SOURCE_VERSION" != "$SOURCE_REF" ]]; then
                echo "Invalid Snorlaxd release source version." >&2
                exit 1
            fi
            source_archive_url="https://codeload.github.com/${REPOSITORY}/tar.gz/refs/tags/${SOURCE_REF}"
            ;;
        [[:xdigit:]]*)
            if [[ ! "$SOURCE_REF" =~ ^[[:xdigit:]]{40}$ ||
                "$SOURCE_VERSION" != "dev-${SOURCE_REF:0:12}" ]]; then
                echo "Invalid Snorlaxd development source reference." >&2
                exit 1
            fi
            source_archive_url="https://codeload.github.com/${REPOSITORY}/tar.gz/${SOURCE_REF}"
            ;;
        *)
            echo "Invalid Snorlaxd source reference: ${SOURCE_REF}" >&2
            exit 1
            ;;
    esac
    printf '%sDownloading Snorlaxd %s from GitHub...%s\n' \
        "$COLOR_CYAN" "$SOURCE_VERSION" "$COLOR_RESET"
    curl -fsSL --retry 2 --connect-timeout 10 "$source_archive_url" -o "$TEMP_DIR/source.tar.gz"
    tar -xzf "$TEMP_DIR/source.tar.gz" --strip-components=1 -C "$TEMP_DIR/source"
    SOURCE_DIR="$TEMP_DIR/source"
fi

required_files=(bin/snorlaxd bin/snorlaxd-update bin/snorlaxd-backup config.env.example)
if ((INSTALL_SERVICE)); then
    required_files+=(systemd/snorlaxd.service systemd/snorlaxd-update.service systemd/snorlaxd-update.timer systemd/snorlaxd-update-check.service systemd/snorlaxd-health-check.service systemd/snorlaxd-health-check.timer systemd/snorlaxd-backup.service systemd/snorlaxd-backup.timer)
fi
for required_file in "${required_files[@]}"; do
    if [[ ! -f "$SOURCE_DIR/$required_file" ]]; then
        echo "Required source file is missing: $required_file" >&2
        exit 1
    fi
done

[[ "$(uname -s)" == "Linux" ]] || { echo "Snorlaxd installation requires Linux." >&2; exit 1; }
for required_command in install id realpath curl; do
    command -v "$required_command" >/dev/null 2>&1 || {
        echo "Required command is missing: $required_command" >&2
        exit 1
    }
done

if [[ -z "$SOURCE_VERSION" ]]; then
    if command -v git >/dev/null 2>&1 &&
        source_commit="$(git -C "$SOURCE_DIR" rev-parse --verify HEAD 2>/dev/null)"; then
        source_short="${source_commit:0:12}"
        if [[ -z "$(git -C "$SOURCE_DIR" status --porcelain)" ]] &&
            source_tag="$(git -C "$SOURCE_DIR" describe --tags --exact-match HEAD 2>/dev/null)" &&
            [[ "$source_tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            SOURCE_VERSION="$source_tag"
        else
            SOURCE_VERSION="dev-${source_short}"
            [[ -z "$(git -C "$SOURCE_DIR" status --porcelain)" ]] ||
                SOURCE_VERSION+="-dirty"
        fi
    else
        SOURCE_VERSION="dev-unknown"
    fi
fi
if [[ ! "$SOURCE_VERSION" =~ ^(v[0-9]+\.[0-9]+\.[0-9]+|dev-[[:xdigit:]]{12}(-dirty)?|dev-unknown)$ ]]; then
    echo "Could not determine a valid Snorlaxd release or development version." >&2
    exit 1
fi

if [[ "$INSTALL_DIR" == "$STATE_DIR" ]]; then
    echo "Install and state directories must be separate." >&2
    exit 1
fi

run_privileged() {
    if ((EUID == 0)); then
        "$@"
    else
        command -v sudo >/dev/null 2>&1 || {
            echo "sudo is required to install into the selected system directories." >&2
            return 1
        }
        sudo "$@"
    fi
}

if ((EUID != 0)); then
    command -v sudo >/dev/null 2>&1 || {
        echo "Run as root or install sudo to write system directories." >&2
        exit 1
    }
    sudo -v
fi

if ((INSTALL_SERVICE)); then
    command -v systemctl >/dev/null 2>&1 || {
        echo "systemctl is required; use --no-service to install files only." >&2
        exit 1
    }
    if ! command -v inotifywait >/dev/null 2>&1; then
        command -v apt-get >/dev/null 2>&1 || {
            echo "inotifywait is required by the watcher. Install inotify-tools with your package manager and rerun." >&2
            exit 1
        }
        echo "inotifywait is missing; installing inotify-tools with apt-get..."
        run_privileged apt-get update
        run_privileged apt-get install -y inotify-tools
        command -v inotifywait >/dev/null 2>&1 || {
            echo "inotify-tools installation completed, but inotifywait is still unavailable." >&2
            exit 1
        }
    fi
fi
missing_runtime=()
for runtime_command in curl filebot jq python3 ffprobe smartctl; do
    command -v "$runtime_command" >/dev/null 2>&1 || missing_runtime+=("$runtime_command")
done
if ((${#missing_runtime[@]})); then
    echo "Warning: optional features need these commands: ${missing_runtime[*]}"
fi

INSTALL_PATH="$(realpath -m -- "$INSTALL_DIR")"
STATE_PATH="$(realpath -m -- "$STATE_DIR")"
if [[ "$INSTALL_PATH" == "/" || "$STATE_PATH" == "/" ]]; then
    echo "Install and state directories cannot be the filesystem root." >&2
    exit 1
fi
case "$STATE_PATH/" in
    "$INSTALL_PATH/"*)
        echo "State directory must not be inside the application install directory." >&2
        exit 1
        ;;
esac
case "$INSTALL_PATH/" in
    "$STATE_PATH/"*)
        echo "Application install directory must not be inside the state directory." >&2
        exit 1
        ;;
esac

if ! id "$SERVICE_USER" >/dev/null 2>&1; then
    echo "Service user does not exist: $SERVICE_USER" >&2
    exit 1
fi
SERVICE_GROUP="$(id -gn "$SERVICE_USER")"

printf '%sInstalling shared application files to %s%s\n' \
    "$COLOR_CYAN" "$INSTALL_DIR" "$COLOR_RESET"
printf '%sKeeping host-specific files in %s%s\n' \
    "$COLOR_CYAN" "$STATE_DIR" "$COLOR_RESET"
run_privileged install -d -m 0755 "$INSTALL_DIR/bin" "$INSTALL_DIR/modules" "$BIN_DIR"
run_privileged install -m 0755 "$SOURCE_DIR/bin/snorlaxd" "$INSTALL_DIR/bin/snorlaxd"
run_privileged install -m 0755 "$SOURCE_DIR/bin/snorlaxd-update" "$INSTALL_DIR/bin/snorlaxd-update"
run_privileged install -m 0755 "$SOURCE_DIR/bin/snorlaxd-backup" "$INSTALL_DIR/bin/snorlaxd-backup"
for source_file in "$SOURCE_DIR"/modules/*.sh "$SOURCE_DIR"/modules/*.py; do
    [[ -f "$source_file" ]] || continue
    mode=0644
    [[ "$source_file" == *.sh ]] && mode=0755
    run_privileged install -m "$mode" "$source_file" "$INSTALL_DIR/modules/$(basename "$source_file")"
done

run_privileged install -d -m 0750 -o "$SERVICE_USER" -g "$SERVICE_GROUP" "$STATE_DIR"
if run_privileged test -L "$STATE_DIR/config.env"; then
    echo "Refusing to use a symlink for $STATE_DIR/config.env." >&2
    exit 1
fi
run_privileged chown -R "$SERVICE_USER:$SERVICE_GROUP" "$STATE_DIR"
if ! run_privileged test -f "$STATE_DIR/config.env"; then
    run_privileged install -m 0600 -o "$SERVICE_USER" -g "$SERVICE_GROUP" \
        "$SOURCE_DIR/config.env.example" "$STATE_DIR/config.env"
    printf '%sCreated %s/config.env from the template.%s\n' \
        "$COLOR_GREEN" "$STATE_DIR" "$COLOR_RESET"
else
    printf '%sPreserved existing %s/config.env%s\n' \
        "$COLOR_CYAN" "$STATE_DIR" "$COLOR_RESET"
fi
run_privileged chmod 0600 "$STATE_DIR/config.env"
if ! run_privileged grep -q '^SNORLAXD_AUTO_UPDATE=' "$STATE_DIR/config.env"; then
    printf '\nSNORLAXD_AUTO_UPDATE="true"\n' | run_privileged tee -a "$STATE_DIR/config.env" >/dev/null
fi
run_privileged chmod 0600 "$STATE_DIR/config.env"

version_file="$(mktemp)"
printf '%s\n' "$SOURCE_VERSION" > "$version_file"
run_privileged install -m 0644 "$version_file" "$INSTALL_DIR/VERSION"
rm -f "$version_file"

wrapper_file="$(mktemp)"
printf '#!/usr/bin/env bash\nexport SNORLAXD_STATE_DIR=%q\nexec %q "$@"\n' \
    "$STATE_DIR" "$INSTALL_DIR/bin/snorlaxd" > "$wrapper_file"
run_privileged install -m 0755 "$wrapper_file" "$BIN_DIR/snorlaxd"
rm -f "$wrapper_file"

update_wrapper="$(mktemp)"
printf '#!/usr/bin/env bash\nexport SNORLAXD_STATE_DIR=%q\nexport SNORLAXD_INSTALL_DIR=%q\nexec %q "$@"\n' \
    "$STATE_DIR" "$INSTALL_DIR" "$INSTALL_DIR/bin/snorlaxd-update" > "$update_wrapper"
run_privileged install -m 0755 "$update_wrapper" "$BIN_DIR/snorlaxd-update"
rm -f "$update_wrapper"

backup_wrapper="$(mktemp)"
printf '#!/usr/bin/env bash\nexport SNORLAXD_STATE_DIR=%q\nexec %q "$@"\n' \
    "$STATE_DIR" "$INSTALL_DIR/bin/snorlaxd-backup" > "$backup_wrapper"
run_privileged install -m 0755 "$backup_wrapper" "$BIN_DIR/snorlaxd-backup"
rm -f "$backup_wrapper"

if ((INSTALL_SERVICE)); then
    service_file="$(mktemp)"
    sed -e "s/@SERVICE_USER@/$SERVICE_USER/g" \
        -e "s/@SERVICE_GROUP@/$SERVICE_GROUP/g" \
        "$SOURCE_DIR/systemd/snorlaxd.service" > "$service_file"
    run_privileged install -m 0644 "$service_file" /etc/systemd/system/snorlaxd.service
    rm -f "$service_file"
    run_privileged install -m 0644 "$SOURCE_DIR/systemd/snorlaxd-update.service" \
        /etc/systemd/system/snorlaxd-update.service
    run_privileged install -m 0644 "$SOURCE_DIR/systemd/snorlaxd-update.timer" \
        /etc/systemd/system/snorlaxd-update.timer
    run_privileged install -m 0644 "$SOURCE_DIR/systemd/snorlaxd-update-check.service" \
        /etc/systemd/system/snorlaxd-update-check.service
    health_check_service_file="$(mktemp)"
    sed -e "s/@SERVICE_USER@/$SERVICE_USER/g" \
        -e "s/@SERVICE_GROUP@/$SERVICE_GROUP/g" \
        "$SOURCE_DIR/systemd/snorlaxd-health-check.service" > "$health_check_service_file"
    run_privileged install -m 0644 "$health_check_service_file" /etc/systemd/system/snorlaxd-health-check.service
    rm -f "$health_check_service_file"
    run_privileged install -m 0644 "$SOURCE_DIR/systemd/snorlaxd-health-check.timer" \
        /etc/systemd/system/snorlaxd-health-check.timer
    run_privileged install -m 0644 "$SOURCE_DIR/systemd/snorlaxd-backup.service" \
        /etc/systemd/system/snorlaxd-backup.service
    run_privileged install -m 0644 "$SOURCE_DIR/systemd/snorlaxd-backup.timer" \
        /etc/systemd/system/snorlaxd-backup.timer
    run_privileged systemctl daemon-reload
    run_privileged systemctl enable snorlaxd.service
    run_privileged systemctl enable snorlaxd-update-check.service
    run_privileged systemctl enable --now snorlaxd-health-check.timer
    run_privileged systemctl enable --now snorlaxd-backup.timer
    auto_update_value="$(sed -n 's/^[[:space:]]*SNORLAXD_AUTO_UPDATE[[:space:]]*=[[:space:]]*//p' "$STATE_DIR/config.env" | tail -n 1)"
    auto_update_value="${auto_update_value%\"}"
    auto_update_value="${auto_update_value#\"}"
    auto_update_value="${auto_update_value%\'}"
    auto_update_value="${auto_update_value#\'}"
    auto_update_value="$(printf '%s' "$auto_update_value" | tr '[:upper:]' '[:lower:]')"
    case "$auto_update_value" in
        true|yes|1) run_privileged systemctl enable --now snorlaxd-update.timer ;;
        *) run_privileged systemctl disable --now snorlaxd-update.timer ;;
    esac
fi

echo
printf '%s%sInstallation complete.%s\n' "$COLOR_BOLD" "$COLOR_GREEN" "$COLOR_RESET"
printf '%sInstalled Snorlaxd version: %s%s%s\n' \
    "$COLOR_BOLD" "$COLOR_GREEN" "$SOURCE_VERSION" "$COLOR_RESET"
printf '%s%sReview the server-specific settings in %s/config.env before starting Snorlaxd.%s\n' \
    "$COLOR_BOLD" "$COLOR_YELLOW" "$STATE_DIR" "$COLOR_RESET"
if ((INSTALL_SERVICE)); then
    echo "Daily Snorlaxd updates follow SNORLAXD_AUTO_UPDATE in $STATE_DIR/config.env."
    echo "Read-only storage and pipeline checks run every 15 minutes via snorlaxd-health-check.timer."
    echo "Daily root-only GFS backups run via snorlaxd-backup.timer."
    printf '%sStart or restart the service with: sudo systemctl restart snorlaxd.service%s\n' \
        "$COLOR_BOLD" "$COLOR_YELLOW" "$COLOR_RESET"
else
    echo "Run with: $BIN_DIR/snorlaxd"
fi
