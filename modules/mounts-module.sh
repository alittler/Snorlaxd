#!/usr/bin/env bash
# Mount discovery, fstab/GRUB/ownership auditing, and first-install simulation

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

CONFIG_PATH_VARS=(
    DEFAULT_TORRENT_DIR
    WATCHING_DIR
    DEFAULT_OUTPUT_BASE
    MOVIE_DIR
    SERIES_DIR
    ANIME_DIR
    MUSIC_DIR
    EXTRA_MOUNT_DIRS
)

CONFIG_MOUNT_STATE_VARS=(
    DEFAULT_TORRENT_DIR
    WATCHING_DIR
    DEFAULT_OUTPUT_BASE
    MOVIE_DIR
    SERIES_DIR
    ANIME_DIR
    MUSIC_DIR
    EXTRA_MOUNT_DIRS
    TRACKED_MOUNTS
)

reset_and_reload_config_vars() {
    local v
    for v in "${CONFIG_MOUNT_STATE_VARS[@]}"; do
        unset "$v" 2>/dev/null || true
    done
    load_env
}

resolve_path_mount_point() {
    local target_path="$1"
    local root_mp="$2"
    local probe="$target_path"

    while [[ "$probe" != "/" && ! -e "$probe" ]]; do
        probe=$(dirname "$probe")
    done

    local mp
    mp=$(findmnt -n -o TARGET --target "$probe" 2>/dev/null | head -n 1 | tr -d '\r\n')
    if [[ -z "$mp" || "$mp" == "$root_mp" ]]; then
        return 1
    fi
    printf "%s" "$mp"
}

discover_configured_mounts() {
    local discovered=()
    local root_mp
    root_mp=$(findmnt -n -o TARGET --target / 2>/dev/null || echo "/")

    local dir
    for dir in "${DEFAULT_TORRENT_DIR:-}" "${WATCHING_DIR:-}" "${DEFAULT_OUTPUT_BASE:-}" \
               "${MOVIE_DIR:-}" "${SERIES_DIR:-}" "${ANIME_DIR:-}" "${MUSIC_DIR:-}" \
               ${EXTRA_MOUNT_DIRS:-}; do
        [ -z "$dir" ] && continue

        local mp
        mp=$(resolve_path_mount_point "$dir" "$root_mp" 2>/dev/null || true)
        if [[ -n "$mp" ]]; then
            local seen=0
            local item
            for item in "${discovered[@]}"; do
                [[ "$item" == "$mp" ]] && seen=1 && break
            done
            [ "$seen" -eq 0 ] && discovered+=("$mp")
        fi
    done

    echo "${discovered[*]}"
}

sync_tracked_mounts_baseline() {
    local live_mounts
    live_mounts=$(discover_configured_mounts)

    local merged=()
    local mp
    for mp in ${TRACKED_MOUNTS:-} $live_mounts; do
        [ -z "$mp" ] && continue
        local seen=0
        local item
        for item in "${merged[@]}"; do
            [[ "$item" == "$mp" ]] && seen=1 && break
        done
        [ "$seen" -eq 0 ] && merged+=("$mp")
    done

    local merged_str="${merged[*]}"
    if [[ -n "$merged_str" && "$merged_str" != "${TRACKED_MOUNTS:-}" ]]; then
        TRACKED_MOUNTS="$merged_str"
        if [ -f "$ENV_FILE" ]; then
            local tmp_env="${ENV_FILE}.mount_tmp.$$"
            grep -v '^TRACKED_MOUNTS=' "$ENV_FILE" > "$tmp_env"
            printf 'TRACKED_MOUNTS="%s"\n' "$TRACKED_MOUNTS" >> "$tmp_env"
            mv -f -- "$tmp_env" "$ENV_FILE"
        fi
    fi
}

inspect_mount_health_state() {
    local mp="$1"
    if ! ls -d "$mp" >/dev/null 2>&1; then
        echo "STALE_IO"
    elif ! mountpoint -q "$mp" 2>/dev/null; then
        echo "UNMOUNTED"
    else
        echo "OK"
    fi
}

ensure_systemd_service() {
    local service_file="/etc/systemd/system/filebot-watcher.service"
    local target_dir="${DEFAULT_TORRENT_DIR:-}"
    local work_dir
    work_dir="$(dirname "$SCRIPT_PATH")"

    command -v systemctl &>/dev/null || return 0
    [ -z "$target_dir" ] && return 0

    local expected_unit="[Unit]
Description=FileBot Media Automation Watcher
After=network-online.target local-fs.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
SuccessExitStatus=100
User=$(id -un)
Group=$(id -gn)
WorkingDirectory=${work_dir}
ExecStart=${SCRIPT_PATH} run ${target_dir}

[Install]
WantedBy=multi-user.target"

    if [[ ! -f "$service_file" ]] || ! grep -q "SuccessExitStatus=100" "$service_file" 2>/dev/null; then
        if sudo -n true 2>/dev/null; then
            printf '%s\n' "$expected_unit" | sudo tee "$service_file" >/dev/null
            sudo systemctl daemon-reload
            sudo systemctl enable filebot-watcher.service >/dev/null 2>&1
            info "Installed and enabled filebot-watcher.service for automatic boot startup."
        else
            warn "filebot-watcher.service is missing or outdated. Run with sudo privileges or interactively to install boot service."
        fi
    elif ! systemctl is-enabled --quiet filebot-watcher.service 2>/dev/null; then
        if sudo -n true 2>/dev/null; then
            sudo systemctl enable filebot-watcher.service >/dev/null 2>&1
            info "Enabled filebot-watcher.service on boot."
        else
            warn "filebot-watcher.service is disabled. Enable via: sudo systemctl enable filebot-watcher.service"
        fi
    fi
}

test_first_install() {
    section_header "WIZARD  //  FIRST-INSTALL & MOUNT DISCOVERY SIMULATION (READ-ONLY)"

    local target_user="${SUDO_USER:-$(id -un)}"
    local target_uid
    target_uid=$(id -u "$target_user" 2>/dev/null || echo "1000")
    local target_gid
    target_gid=$(id -g "$target_user" 2>/dev/null || echo "1000")
    local root_mp
    root_mp=$(findmnt -n -o TARGET --target / 2>/dev/null || echo "/")
    local root_dev
    root_dev=$(findmnt -n -o SOURCE --target / 2>/dev/null)

    info "Running dry-run simulation (NO files, /etc/fstab, GRUB, or permissions will be altered)."
    blank

    echo -e "   ${WH}[1/5] Evaluating Configured Path Variables (config.env):${N}"
    thin

    local vname
    for vname in "${CONFIG_PATH_VARS[@]}"; do
        local vval="${!vname:-}"
        if [ -z "$vval" ]; then
            echo -e "   ${DI}• ${vname}: (unset)${N}"
            continue
        fi

        local single_path
        for single_path in $vval; do
            local resolved_mp
            resolved_mp=$(resolve_path_mount_point "$single_path" "$root_mp" 2>/dev/null || true)

            if [[ -z "$resolved_mp" ]]; then
                warn "${vname}=\"${single_path}\" -> resolves to root FS (${root_mp}) — NOT a dedicated drive mount"
            else
                ok "${vname}=\"${single_path}\" -> resolves to mount point ${WH}${resolved_mp}${N}"
            fi
        done
    done
    blank

    echo -e "   ${WH}[2/5] Simulated First-Install TRACKED_MOUNTS Baseline:${N}"
    thin

    local fresh_discovered
    fresh_discovered=$(discover_configured_mounts)
    echo -e "   ${CY}Live Discovered Mounts:${N}   ${WH}${fresh_discovered:-None}${N}"
    echo -e "   ${CY}Saved in config.env:${N}      ${WH}${TRACKED_MOUNTS:-Not saved yet}${N}"
    if [ -n "$fresh_discovered" ]; then
        ok "On a fresh install, config.env would lock in: TRACKED_MOUNTS=\"${fresh_discovered}\""
    else
        warn "No dedicated mounts discovered from current config.env variables."
    fi
    blank

    echo -e "   ${WH}[3/5] Per-Drive Alignment, fstab & Ownership Preview:${N}"
    thin

    local combined_mounts=()
    local mp
    for mp in $fresh_discovered ${TRACKED_MOUNTS:-}; do
        [ -z "$mp" ] && continue
        local seen=0
        local item
        for item in "${combined_mounts[@]}"; do [[ "$item" == "$mp" ]] && seen=1 && break; done
        [ "$seen" -eq 0 ] && combined_mounts+=("$mp")
    done

    if [ ${#combined_mounts[@]} -eq 0 ]; then
        warn "No drives to inspect."
    else
        for mp in "${combined_mounts[@]}"; do
            local label
            label=$(basename "$mp")
            local media_auto="/media/${target_user}/${label}"

            echo -e "   ${CY}Mount Point:${N} ${WH}${mp}${N}"

            if [[ "$(inspect_mount_health_state "$mp")" == "STALE_IO" ]]; then
                fail "  Status: Stale ghost mount (Input/output error) — Option [07] would run 'umount -lf' & 'mount -a'"
                continue
            fi

            if mountpoint -q "$media_auto" 2>/dev/null; then
                warn "  Auto-Mount Conflict: Also mounted at ${media_auto} — Option [07] would unmount ${media_auto}"
            fi

            local full_dev uuid fstype owner_group perms
            full_dev=$(findmnt -n -o SOURCE --target "$mp" 2>/dev/null | head -n 1 | tr -d '\r\n')
            owner_group=$(stat -c "%U:%G" "$mp" 2>/dev/null)
            perms=$(stat -c "%A" "$mp" 2>/dev/null)

            if [[ -n "$full_dev" && "$full_dev" != "$root_dev" && "$full_dev" =~ ^/dev/ ]]; then
                uuid=$(blkid -s UUID -o value "$full_dev" 2>/dev/null)
                fstype=$(blkid -s TYPE -o value "$full_dev" 2>/dev/null)
                echo -e "     Device: ${full_dev} | Type: ${fstype:-unknown} | UUID: ${uuid:-unavailable (needs sudo)}"
            else
                warn "  Device: Not mounted on a dedicated block device (currently on ${full_dev:-root})"
            fi

            if grep -qE "[[:space:]]${mp}[[:space:]]" /etc/fstab 2>/dev/null; then
                local fstab_line fs_in_tab opts_in_tab
                fstab_line=$(grep -E "[[:space:]]${mp}[[:space:]]" /etc/fstab | grep -v '^[[:space:]]*#' | head -n 1)
                fs_in_tab=$(echo "$fstab_line" | awk '{print $3}')
                opts_in_tab=$(echo "$fstab_line" | awk '{print $4}')

                if [[ "$fs_in_tab" == ntfs* ]] && [[ "$opts_in_tab" != *"uid=${target_uid}"* ]]; then
                    warn "  /etc/fstab: Present (${fs_in_tab}), but MISSING uid=${target_uid},gid=${target_gid} — Option [07] would patch & remount"
                else
                    ok "  /etc/fstab: Aligned (${fs_in_tab} -> ${opts_in_tab})"
                fi
            else
                warn "  /etc/fstab: MISSING entry — Option [07] would append UUID line with 'nofail'"
            fi

            if [[ "$owner_group" == "timemachine:"* ]]; then
                ok "  Ownership: ${owner_group} (${perms}) [Time Machine ACLs recognized — protected]"
            elif [[ "$owner_group" == "${target_user}:${target_user}" ]]; then
                ok "  Ownership: ${owner_group} (${perms}) [Matches ${target_user}]"
            else
                warn "  Ownership: ${owner_group} (${perms}) — Option [07] would offer 'chown -R ${target_user}:${target_user}'"
            fi
            blank
        done
    fi

    echo -e "   ${WH}[4/5] USB Autosuspend Power-Saving Preview:${N}"
    thin

    local runtime_usb="unknown"
    [ -f /sys/module/usbcore/parameters/autosuspend ] && runtime_usb=$(cat /sys/module/usbcore/parameters/autosuspend 2>/dev/null)

    if grep -q "usbcore.autosuspend=-1" /etc/default/grub 2>/dev/null; then
        if [ "$runtime_usb" = "-1" ]; then
            ok "GRUB has usbcore.autosuspend=-1 and active kernel is -1."
        else
            warn "GRUB has usbcore.autosuspend=-1, but active kernel is '${runtime_usb}' (reboot pending)."
        fi
    else
        warn "GRUB lacks usbcore.autosuspend=-1 (active kernel: ${runtime_usb}) — Option [07] would patch GRUB & run update-grub."
    fi
    blank

    echo -e "   ${WH}[5/5] CLI Tools & Systemd Boot Service Preview:${N}"
    thin

    local missing_test=()
    local cmd
    for cmd in filebot bc curl wget python3 jq gpg inotifywait udisksctl; do
        command -v "$cmd" &>/dev/null || missing_test+=("$cmd")
    done

    if [ ${#missing_test[@]} -eq 0 ]; then
        ok "All required CLI packages are installed."
    else
        warn "Missing CLI commands: ${missing_test[*]}"
    fi

    local service_file="/etc/systemd/system/filebot-watcher.service"
    if [[ -f "$service_file" ]] && systemctl is-enabled --quiet filebot-watcher.service 2>/dev/null; then
        ok "filebot-watcher.service is installed and enabled on boot."
    else
        warn "filebot-watcher.service would be created/enabled on first sudo run (target: ${DEFAULT_TORRENT_DIR:-unset})."
    fi

    blank
    divider
    ok "First-Install & Mount Simulation finished (0 system changes made)."
    pause
}

audit_media_drives_fstab() {
    section_header "WIZARD  //  DRIVE MOUNT, fstab & PERMISSIONS AUDITOR"

    sync_tracked_mounts_baseline

    local target_user="${SUDO_USER:-$(id -un)}"
    local target_uid
    target_uid=$(id -u "$target_user" 2>/dev/null || echo "1000")
    local target_gid
    target_gid=$(id -g "$target_user" 2>/dev/null || echo "1000")

    local fstab_modified=0
    local backup_created=0

    backup_fstab_once() {
        if [ "$backup_created" -eq 0 ]; then
            local bak_file="/etc/fstab.bak.$(date +%Y%m%d_%H%M%S)"
            sudo cp /etc/fstab "$bak_file"
            ok "Backed up /etc/fstab to $bak_file"
            backup_created=1
        fi
    }

    local mount_points=()
    local m
    for m in ${TRACKED_MOUNTS:-}; do
        [ -n "$m" ] && mount_points+=("$m")
    done

    if [ ${#mount_points[@]} -eq 0 ]; then
        warn "No dedicated drive mount points could be resolved from config.env."
        info "Ensure MOVIE_DIR, SERIES_DIR, or DEFAULT_OUTPUT_BASE are set on mounted drives in config.env."
        pause
        return 1
    fi

    info "Auditing established mount points: ${mount_points[*]}"
    blank

    echo -e "   ${WH}[1/4] Checking for Stale Ghost Mounts & Stray /media/ Mounts...${N}"
    thin

    local stale_found=0
    local mp
    for mp in "${mount_points[@]}"; do
        local label
        label=$(basename "$mp")
        local media_auto="/media/${target_user}/${label}"

        if [[ "$(inspect_mount_health_state "$mp")" == "STALE_IO" ]]; then
            warn "Stale/disconnected ghost mount detected on ${mp} (Input/output error)!"
            stale_found=1
        fi

        if mountpoint -q "$media_auto" 2>/dev/null; then
            warn "Drive '${label}' is auto-mounted at ${media_auto} instead of ${mp}!"
            stale_found=1
        fi
    done

    if [ "$stale_found" -eq 1 ]; then
        printf "   ${WH}--> Clear stale mounts, unmount /media/ duplicates, and run 'mount -a'? (y/n):${N} "
        exec < /dev/tty
        read -r fix_stale
        if [[ "$fix_stale" =~ ^[Yy]$ ]]; then
            for mp in "${mount_points[@]}"; do
                local label
                label=$(basename "$mp")
                local media_auto="/media/${target_user}/${label}"
                sudo umount -lf "$mp" 2>/dev/null
                sudo umount "$media_auto" 2>/dev/null
                sudo mkdir -p "$mp" 2>/dev/null
            done
            sudo systemctl daemon-reload
            if sudo mount -a; then
                ok "Stale mounts cleared and /etc/fstab mounts re-established cleanly!"
            else
                fail "'sudo mount -a' reported an error. Check physical drive connections or /etc/fstab."
            fi
        fi
    else
        ok "No stale I/O ghost mounts or stray /media/ auto-mounts detected."
    fi
    blank

    echo -e "   ${WH}[2/4] Auditing /etc/fstab Entries & NTFS Mount Options...${N}"
    thin

    local root_dev
    root_dev=$(findmnt -n -o SOURCE --target / 2>/dev/null)

    for mp in "${mount_points[@]}"; do
        sudo mkdir -p "$mp" 2>/dev/null
        local full_dev
        full_dev=$(findmnt -n -o SOURCE --target "$mp" 2>/dev/null | head -n 1 | tr -d '\r\n')

        local uuid="" fstype=""
        if [[ -n "$full_dev" && "$full_dev" != "$root_dev" && "$full_dev" =~ ^/dev/ ]]; then
            uuid=$(sudo blkid -s UUID -o value "$full_dev" 2>/dev/null)
            fstype=$(sudo blkid -s TYPE -o value "$full_dev" 2>/dev/null)
        fi

        if grep -qE "[[:space:]]${mp}[[:space:]]" /etc/fstab; then
            local fstab_line
            fstab_line=$(grep -E "[[:space:]]${mp}[[:space:]]" /etc/fstab | grep -v '^[[:space:]]*#' | head -n 1)
            local fs_in_tab
            fs_in_tab=$(echo "$fstab_line" | awk '{print $3}')
            local opts_in_tab
            opts_in_tab=$(echo "$fstab_line" | awk '{print $4}')

            if [[ "$fs_in_tab" == ntfs* ]] && [[ "$opts_in_tab" != *"uid=${target_uid}"* ]]; then
                warn "${mp} (${fs_in_tab}) in /etc/fstab lacks uid=${target_uid},gid=${target_gid} (currently mounts as root)."
                printf "   ${WH}--> Append uid=${target_uid},gid=${target_gid} to ${mp} in /etc/fstab and remount? (y/n):${N} "
                exec < /dev/tty
                read -r fix_ntfs
                if [[ "$fix_ntfs" =~ ^[Yy]$ ]]; then
                    backup_fstab_once
                    local tmp_fstab="/tmp/fstab.edit.$$"
                    sudo awk -v mp="$mp" -v uid="$target_uid" -v gid="$target_gid" '
                        $0 !~ /^[[:space:]]*#/ && $2 == mp {
                            $4 = $4 ",uid=" uid ",gid=" gid
                        }
                        { print }
                    ' /etc/fstab > "$tmp_fstab" && sudo mv -f -- "$tmp_fstab" /etc/fstab
                    fstab_modified=1
                    sudo systemctl daemon-reload
                    sudo umount "$mp" 2>/dev/null
                    sudo mount -a
                    ok "Updated ${mp} in /etc/fstab with uid=${target_uid},gid=${target_gid} and remounted!"
                fi
            else
                ok "${mp} is properly configured in /etc/fstab (${fs_in_tab})."
            fi
        elif [[ -n "$uuid" ]]; then
            warn "${mp} (${full_dev}, UUID=${uuid}, ${fstype}) is mounted but MISSING from /etc/fstab!"
            printf "   ${WH}--> Add ${mp} to /etc/fstab with 'nofail' so it persists across reboots? (y/n):${N} "
            exec < /dev/tty
            read -r add_fstab
            if [[ "$add_fstab" =~ ^[Yy]$ ]]; then
                backup_fstab_once
                if [[ "$fstype" == ntfs* ]]; then
                    echo "UUID=${uuid}  ${mp}  ntfs  nosuid,nodev,nofail,x-gvfs-show,uid=${target_uid},gid=${target_gid}  0  0" | sudo tee -a /etc/fstab >/dev/null
                else
                    echo "UUID=${uuid}  ${mp}  ${fstype}  defaults,nofail  0  2" | sudo tee -a /etc/fstab >/dev/null
                fi
                fstab_modified=1
                sudo systemctl daemon-reload
                ok "Added ${mp} (UUID=${uuid}) to /etc/fstab!"
            fi
        else
            warn "${mp} is not mounted to a dedicated block device and has no /etc/fstab entry."
        fi
    done
    blank

    echo -e "   ${WH}[3/4] Auditing Folder Permissions & Ownership...${N}"
    thin

    for mp in "${mount_points[@]}"; do
        if [[ "$(inspect_mount_health_state "$mp")" != "OK" ]]; then
            info "Skipping ownership check for unavailable path: ${mp}"
            continue
        fi

        local owner_group
        owner_group=$(stat -c "%U:%G" "$mp" 2>/dev/null)
        local perms
        perms=$(stat -c "%A" "$mp" 2>/dev/null)

        if [[ "$owner_group" == "timemachine:"* ]]; then
            ok "${mp} -> ${owner_group} (${perms}) [Time Machine ACL protected — left untouched]"
        elif [[ "$owner_group" == "${target_user}:${target_user}" ]]; then
            ok "${mp} -> ${owner_group} (${perms})"
        else
            warn "${mp} is owned by ${owner_group} (${perms}) instead of ${target_user}:${target_user}."
            printf "   ${WH}--> Run 'sudo chown -R ${target_user}:${target_user} ${mp}'? (y/n):${N} "
            exec < /dev/tty
            read -r fix_chown
            if [[ "$fix_chown" =~ ^[Yy]$ ]]; then
                sudo chown -R "${target_user}:${target_user}" "$mp"
                ok "Updated ownership of ${mp} to ${target_user}:${target_user}."
            fi
        fi
    done
    blank

    echo -e "   ${WH}[4/4] Checking USB Autosuspend Power-Saving Configuration...${N}"
    thin

    local runtime_usb="unknown"
    [ -f /sys/module/usbcore/parameters/autosuspend ] && runtime_usb=$(cat /sys/module/usbcore/parameters/autosuspend 2>/dev/null)

    if grep -q "usbcore.autosuspend=-1" /etc/default/grub 2>/dev/null; then
        if [ "$runtime_usb" = "-1" ]; then
            ok "USB autosuspend is disabled both in GRUB and in the active kernel (-1)."
        else
            warn "usbcore.autosuspend=-1 is set in /etc/default/grub, but active kernel value is '${runtime_usb}' (reboot required to activate)."
        fi
    else
        warn "USB autosuspend is NOT disabled in /etc/default/grub (active kernel value: ${runtime_usb})."
        info "Disabling USB autosuspend prevents external enclosures/docks from sleeping and dropping mid-session."
        printf "   ${WH}--> Add 'usbcore.autosuspend=-1' to GRUB and run update-grub? (y/n):${N} "
        exec < /dev/tty
        read -r fix_grub
        if [[ "$fix_grub" =~ ^[Yy]$ ]]; then
            sudo cp /etc/default/grub "/etc/default/grub.bak.$(date +%Y%m%d_%H%M%S)"
            local tmp_grub="/tmp/grub.edit.$$"
            sed 's/^\(GRUB_CMDLINE_LINUX_DEFAULT="[^"]*\)"/\1 usbcore.autosuspend=-1"/' /etc/default/grub > "$tmp_grub"
            sudo mv -f -- "$tmp_grub" /etc/default/grub
            sudo update-grub
            ok "Added usbcore.autosuspend=-1 to /etc/default/grub and updated GRUB (takes effect after next reboot)."
        fi
    fi

    blank
    divider
    if [ "$fstab_modified" -eq 1 ]; then
        info "Changes were written to /etc/fstab. Running final 'sudo mount -a' verification..."
        sudo mount -a && ok "All /etc/fstab entries verified cleanly!"
    fi
    ok "Drive mount, fstab, permissions, and USB power audit complete."
    pause
}
