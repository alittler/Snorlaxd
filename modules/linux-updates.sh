#!/usr/bin/env bash

LINUX_DISTRO_ID="unknown"
LINUX_DISTRO_NAME="Unknown Linux"
LINUX_PACKAGE_MANAGER=""

linux_detect_package_manager() {
    local release_file="${SNORLAXD_OS_RELEASE_FILE:-/etc/os-release}"
    local ID="unknown" ID_LIKE="" NAME="" PRETTY_NAME=""
    local identity

    if [[ -r "$release_file" ]]; then
        # shellcheck disable=SC1090
        source "$release_file"
    fi

    LINUX_DISTRO_ID="$(printf '%s' "$ID" | tr '[:upper:]' '[:lower:]')"
    LINUX_DISTRO_NAME="${PRETTY_NAME:-${NAME:-$LINUX_DISTRO_ID}}"
    identity=" ${LINUX_DISTRO_ID} $(printf '%s' "$ID_LIKE" | tr '[:upper:]' '[:lower:]') "
    LINUX_PACKAGE_MANAGER=""

    if [[ "$identity" == *" debian "* || "$identity" == *" ubuntu "* ]]; then
        command -v apt-get >/dev/null 2>&1 && LINUX_PACKAGE_MANAGER="apt"
    elif [[ "$identity" == *" fedora "* || "$identity" == *" rhel "* || "$identity" == *" centos "* || "$identity" == *" rocky "* || "$identity" == *" almalinux "* || "$identity" == *" ol "* || "$identity" == *" amzn "* ]]; then
        if command -v dnf >/dev/null 2>&1; then
            LINUX_PACKAGE_MANAGER="dnf"
        elif command -v yum >/dev/null 2>&1; then
            LINUX_PACKAGE_MANAGER="yum"
        fi
    elif [[ "$identity" == *" arch "* ]]; then
        command -v pacman >/dev/null 2>&1 && LINUX_PACKAGE_MANAGER="pacman"
    elif [[ "$identity" == *" alpine "* ]]; then
        command -v apk >/dev/null 2>&1 && LINUX_PACKAGE_MANAGER="apk"
    elif [[ "$identity" == *" suse "* || "$identity" == *opensuse* ]]; then
        command -v zypper >/dev/null 2>&1 && LINUX_PACKAGE_MANAGER="zypper"
    fi
}

linux_refresh_package_indexes() {
    case "$LINUX_PACKAGE_MANAGER" in
        apt) apt-get update ;;
        dnf) dnf makecache --refresh ;;
        yum) yum makecache ;;
        pacman) return 0 ;;
        apk) apk update ;;
        zypper) zypper refresh ;;
        *) echo "Unsupported Linux distribution: ${LINUX_DISTRO_NAME}." >&2; return 1 ;;
    esac
}

linux_count_available_updates() {
    local output rc

    case "$LINUX_PACKAGE_MANAGER" in
        apt)
            output=$(DEBIAN_FRONTEND=noninteractive apt-get -s upgrade 2>/dev/null) || return 1
            printf '%s\n' "$output" | awk '$1 == "Inst" { count++ } END { print count+0 }'
            ;;
        dnf|yum)
            if [[ "$LINUX_PACKAGE_MANAGER" == "dnf" ]]; then
                if output=$(dnf -q check-update 2>/dev/null); then rc=0; else rc=$?; fi
            else
                if output=$(yum -q check-update 2>/dev/null); then rc=0; else rc=$?; fi
            fi
            ((rc == 0 || rc == 100)) || return 1
            printf '%s\n' "$output" | awk 'NF >= 3 && $1 !~ /^(Last|Obsoleting|Available|Package)/ { count++ } END { print count+0 }'
            ;;
        pacman)
            if command -v checkupdates >/dev/null 2>&1; then
                if output=$(checkupdates 2>/dev/null); then rc=0; else rc=$?; fi
            else
                if output=$(pacman -Qu 2>/dev/null); then rc=0; else rc=$?; fi
            fi
            ((rc == 0 || rc == 1)) || return 1
            printf '%s\n' "$output" | awk 'NF >= 4 && $3 == "->" { count++ } END { print count+0 }'
            ;;
        apk)
            output=$(apk list -u 2>/dev/null) || return 1
            printf '%s\n' "$output" | awk 'NF > 0 { count++ } END { print count+0 }'
            ;;
        zypper)
            output=$(zypper --non-interactive list-updates 2>/dev/null) || return 1
            printf '%s\n' "$output" | awk -F'|' '$1 ~ /^[[:space:]]*v[[:space:]]*$/ { count++ } END { print count+0 }'
            ;;
        *) return 1 ;;
    esac
}

linux_install_package_updates() {
    case "$LINUX_PACKAGE_MANAGER" in
        apt) DEBIAN_FRONTEND=noninteractive apt-get upgrade -y ;;
        dnf) dnf upgrade -y ;;
        yum) yum upgrade -y ;;
        pacman) pacman -Syu --noconfirm ;;
        apk) apk upgrade ;;
        zypper) zypper --non-interactive update -y ;;
        *) echo "Unsupported Linux distribution: ${LINUX_DISTRO_NAME}." >&2; return 1 ;;
    esac
}
