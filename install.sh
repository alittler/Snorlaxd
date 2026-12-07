#!/usr/bin/env bash
set -euo pipefail

readonly ARCHIVE_URL="https://codeload.github.com/alittler/Snorlaxd/tar.gz/refs/heads/main"

INSTALL_DIR="${SNORLAXD_INSTALL_DIR:-/opt/snorlaxd}"
STATE_DIR="${SNORLAXD_STATE_DIR:-/var/lib/snorlaxd}"
readonly BIN_DIR="/usr/local/bin"
SERVICE_USER="${SUDO_USER:-$(id -un)}"
INSTALL_SERVICE=1
SOURCE_DIR=""
TEMP_DIR=""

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
    echo "Downloading Snorlaxd source from GitHub..."
    curl -fsSL "$ARCHIVE_URL" -o "$TEMP_DIR/source.tar.gz"
    tar -xzf "$TEMP_DIR/source.tar.gz" --strip-components=1 -C "$TEMP_DIR/source"
    SOURCE_DIR="$TEMP_DIR/source"
fi

required_files=(bin/snorlaxd config.env.example)
if ((INSTALL_SERVICE)); then
    required_files+=(systemd/snorlaxd.service)
fi
for required_file in "${required_files[@]}"; do
    if [[ ! -f "$SOURCE_DIR/$required_file" ]]; then
        echo "Required source file is missing: $required_file" >&2
        exit 1
    fi
done

if [[ "$INSTALL_DIR" == "$STATE_DIR" ]]; then
    echo "Install and state directories must be separate." >&2
    exit 1
fi

[[ "$(uname -s)" == "Linux" ]] || { echo "Snorlaxd installation requires Linux." >&2; exit 1; }
for required_command in install id realpath; do
    command -v "$required_command" >/dev/null 2>&1 || {
        echo "Required command is missing: $required_command" >&2
        exit 1
    }
done

run_privileged() {
    if ((EUID == 0)); then
        "$@"
    else
        command -v sudo >/dev/null 2>&1 || {
            echo "sudo is required to install into the selected system directories." >&2
            return 1
        }
        sudo -A "$@"
    fi
}

if ((EUID != 0)); then
    command -v sudo >/dev/null 2>&1 || {
        echo "Run as root or install sudo to write system directories." >&2
        exit 1
    }
    sudo -A -v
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
for runtime_command in curl filebot jq python3 ffprobe; do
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

echo "Installing shared application files to $INSTALL_DIR"
echo "Keeping host-specific files in $STATE_DIR"
run_privileged install -d -m 0755 "$INSTALL_DIR/bin" "$INSTALL_DIR/modules" "$BIN_DIR"
run_privileged install -m 0755 "$SOURCE_DIR/bin/snorlaxd" "$INSTALL_DIR/bin/snorlaxd"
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
    echo "Created $STATE_DIR/config.env from the template."
else
    echo "Preserved existing $STATE_DIR/config.env"
fi
run_privileged chmod 0600 "$STATE_DIR/config.env"

wrapper_file="$(mktemp)"
printf '#!/usr/bin/env bash\nexport SNORLAXD_STATE_DIR=%q\nexec %q "$@"\n' \
    "$STATE_DIR" "$INSTALL_DIR/bin/snorlaxd" > "$wrapper_file"
run_privileged install -m 0755 "$wrapper_file" "$BIN_DIR/snorlaxd"
rm -f "$wrapper_file"

if ((INSTALL_SERVICE)); then
    service_file="$(mktemp)"
    sed -e "s/@SERVICE_USER@/$SERVICE_USER/g" \
        -e "s/@SERVICE_GROUP@/$SERVICE_GROUP/g" \
        "$SOURCE_DIR/systemd/snorlaxd.service" > "$service_file"
    run_privileged install -m 0644 "$service_file" /etc/systemd/system/snorlaxd.service
    rm -f "$service_file"
    run_privileged systemctl daemon-reload
    run_privileged systemctl enable snorlaxd.service
fi

echo
echo "Installation complete."
echo "Review the server-specific settings in $STATE_DIR/config.env before starting Snorlaxd."
if ((INSTALL_SERVICE)); then
    echo "Start or restart the service with: sudo systemctl restart snorlaxd.service"
else
    echo "Run with: $BIN_DIR/snorlaxd"
fi
