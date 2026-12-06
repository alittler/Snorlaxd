#!/usr/bin/env bash
# Config test manipulation, restore, and encrypted/masked SMTP backup

break_config_vars_to_test() {
    if [ -z "${ENV_FILE:-}" ] || [ ! -f "$ENV_FILE" ]; then
        warn "No config.env found at ${ENV_FILE:-<unset>}"
        return 1
    fi

    if [ -z "${TEST_ENV_BACKUP:-}" ]; then
        fail "TEST_ENV_BACKUP path is empty."
        return 1
    fi

    if [ ! -f "$TEST_ENV_BACKUP" ]; then
        cp -- "$ENV_FILE" "$TEST_ENV_BACKUP" || return 1
        ok "Saved original config.env backup to $TEST_ENV_BACKUP"
    else
        info "Backup already exists at $TEST_ENV_BACKUP (keeping original backup intact)."
    fi

    local tmp_env="${ENV_FILE}.test_tmp.$$"
    : > "$tmp_env" || return 1

    local changed_keys=()
    local in_multiline=0
    local line
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"

        if [ "$in_multiline" -eq 1 ]; then
            if [[ "$line" == *'"'* ]]; then
                in_multiline=0
            fi
            continue
        fi

        if [[ "$line" =~ ^[[:space:]]*# ]] || [[ -z "${line// }" ]]; then
            printf '%s\n' "$line" >> "$tmp_env"
            continue
        fi

        if [[ "$line" =~ ^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]; then
            local key="${BASH_REMATCH[1]}"
            local val="${BASH_REMATCH[2]}"
            printf '%s="TEST_%s"\n' "$key" "$key" >> "$tmp_env"
            changed_keys+=("$key")

            # Detect multi-line double-quoted values (e.g., FILEBOT_PGP_LICENSE)
            if [[ "$val" == \"* ]]; then
                local stripped="${val#\"}"
                if [[ "$stripped" != *\"* ]]; then
                    in_multiline=1
                fi
            fi
        else
            printf '%s\n' "$line" >> "$tmp_env"
        fi
    done < "$ENV_FILE"

    if [ -s "$tmp_env" ]; then
        mv -f -- "$tmp_env" "$ENV_FILE"
    else
        rm -f -- "$tmp_env"
        fail "Temporary config file was empty; aborted overwrite."
        return 1
    fi

    if [ -n "${CONFIG_MD5_FILE:-}" ] && [ -f "$ENV_FILE" ]; then
        md5sum "$ENV_FILE" | awk '{print $1}' > "$CONFIG_MD5_FILE"
    fi

    reset_and_reload_config_vars

    if [ ${#changed_keys[@]} -gt 0 ]; then
        info "Variables changed (${#changed_keys[@]}):"
        local k
        for k in "${changed_keys[@]}"; do
            echo -e "      ${YE}• ${k}${N} -> TEST_${k}"
        done
    fi

    ok "All variables in config.env set to TEST_<VAR_NAME>. Anything not starting with TEST is outside config.env or hardcoded."
}

undo_test_config_vars() {
    if [ ! -f "$TEST_ENV_BACKUP" ]; then
        warn "No backup found at $TEST_ENV_BACKUP to restore."
        return 1
    fi

    local tmp_restore="${ENV_FILE}.restore_tmp.$$"
    cp -- "$TEST_ENV_BACKUP" "$tmp_restore" && mv -f -- "$tmp_restore" "$ENV_FILE"
    rm -f -- "$TEST_ENV_BACKUP"
    [ -f "$CONFIG_MD5_FILE" ] && md5sum "$ENV_FILE" | awk '{print $1}' > "$CONFIG_MD5_FILE"

    reset_and_reload_config_vars
    sync_tracked_mounts_baseline
    ok "Restored original config.env and re-synced tracked mounts!"
}

manage_test_config_vars() {
    section_header "WIZARD  //  BREAK CONFIG VARS (TEST) / UNDO / RE-RUN SETUP"

    echo -e "   ${CY}[1]${N} Break all config.env variables to TEST_<VAR> & run First-Install Simulation"
    echo -e "   ${CY}[2]${N} Break all config.env variables to TEST_<VAR> only (no simulation)"
    echo -e "   ${CY}[3]${N} Undo — Restore original config.env from backup"
    echo -e "   ${CY}[4]${N} Re-run First-Install Simulation with current variables"
    echo -e "   ${CY}[5]${N} Re-run Setup Sync (sync_tracked_mounts_baseline + repair_system_setup)"
    echo -e "   ${CY}[0]${N} Cancel / Back"
    blank
    printf "   ${WH}SELECT ACTION:${N} "
    exec < /dev/tty
    read -r sub_choice

    case "$sub_choice" in
        1)
            blank
            break_config_vars_to_test
            pause
            test_first_install
            ;;
        2)
            blank
            break_config_vars_to_test
            pause
            ;;
        3)
            blank
            undo_test_config_vars
            pause
            ;;
        4)
            test_first_install
            ;;
        5)
            repair_system_setup
            ;;
        0|"")
            return 0
            ;;
        *)
            warn "Invalid option."
            pause
            ;;
    esac
}

email_dual_config_backup() {
    local silent="${1:-false}"
    [ "$silent" != "true" ] && section_header "WIZARD  //  EMAIL DUAL CONFIG BACKUP"

    local email_dest="${NOTIFICATION_EMAIL:-}"
    local sender_user="${SMTP_SENDER_USER:-}"
    local sender_pass="${SMTP_APP_PASSWORD:-}"
    local pass_phrase="${GPG_PASSPHRASE:-}"

    if [ -z "$email_dest" ] || [ -z "$sender_user" ] || [ -z "$sender_pass" ]; then
        if [ "$silent" != "true" ]; then
            fail "Email notification/sender settings missing in config.env."
            info "Explanation: Set NOTIFICATION_EMAIL, SMTP_SENDER_USER, and SMTP_APP_PASSWORD in config.env."
            pause
        fi
        return 1
    fi

    if [ -z "$pass_phrase" ]; then
        [ "$silent" = "true" ] && return 1
        printf "   ${WH}Enter master passphrase for backup vault:${N} "
        exec < /dev/tty
        read -s pass_phrase
        echo ""
    fi

    if [ -z "$pass_phrase" ]; then
        fail "Encryption passphrase cannot be empty."
        pause
        return 1
    fi

    [ "$silent" != "true" ] && info "Generating encrypted vault and masked preview attachments..."

    local encrypted_vault="/tmp/config.env.$$.gpg"
    local masked_preview="/tmp/config-view.$$.txt"
    local mailer_script="${SYSTEM_DIR}/send_backup_email.py"

    gpg --symmetric --cipher-algo AES256 --batch --yes \
        --passphrase "$pass_phrase" \
        -o "$encrypted_vault" "$ENV_FILE" 2>/dev/null

    {
        echo "=== FileBot AMC Suite — Quick-Glance Readout ==="
        echo "Host: $(hostname)"
        echo "Date: $(date)"
        echo "--------------------------------------------------"
        local key value
        while IFS='=' read -r key value; do
            [[ "$key" =~ ^#.*$ ]] || [ -z "$key" ] && continue
            key=$(echo "$key" | xargs)
            if [[ "$key" =~ (TOKEN|KEY|PASS|SECRET) ]]; then
                echo "$key=\"[MASKED]\""
            else
                echo "$key=$value"
            fi
        done < "$ENV_FILE"
    } > "$masked_preview"

    [ "$silent" != "true" ] && info "Sending backup via Gmail SMTP to $email_dest..."

    local mail_status=1
    if [ -f "$mailer_script" ]; then
        python3 "$mailer_script" "$email_dest" "$encrypted_vault" "$masked_preview" "$(hostname)" "${sender_user}" "${sender_pass}"
        mail_status=$?
    else
        [ "$silent" != "true" ] && fail "Missing mail helper at $mailer_script"
    fi

    rm -f -- "$encrypted_vault" "$masked_preview"

    if [ "$silent" != "true" ]; then
        if [ "$mail_status" -eq 0 ]; then
            ok "Successfully emailed dual backup report to $email_dest!"
        else
            fail "Failed to transmit backup email via Gmail SMTP. Verify App Password in config.env."
        fi
        pause
    fi
}
