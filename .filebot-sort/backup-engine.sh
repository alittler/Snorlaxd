#!/usr/bin/env bash
# ============================================================
#   backup-engine.sh
#   Imported Backup & Version Control Prerequisite Module
# ============================================================

init_backup_system() {
    local script_path="$1"
    local script_name="$2"
    local system_dir="$3"
    
    # Visible backup folder inside the hidden system folder
    local backup_dir="${system_dir}/backup"
    mkdir -p "$system_dir" "$backup_dir"

    local backup_count
    backup_count=$(ls -1 "$backup_dir"/*.sh 2>/dev/null | wc -l)
    local next_ver_num=$(( backup_count + 1 ))
    
    local latest_backup
    latest_backup=$(ls -1 "$backup_dir"/*.sh 2>/dev/null | sort -V | tail -n 1)

    local needs_backup="false"
    if [ -z "$latest_backup" ]; then
        needs_backup="true"
    else
        if ! cmp -s "$script_path" "$latest_backup"; then
            needs_backup="true"
        fi
    fi

    if [ "$needs_backup" = "true" ]; then
        local timestamp
        timestamp=$(date +"%Y%m%d_%H%M%S")
        local backup_file="${backup_dir}/${script_name}_v${next_ver_num}_${timestamp}.sh"
        
        cp "$script_path" "$backup_file"
        echo "[Backup Engine] Created standalone script backup: ./${script_name}/backup/$(basename "$backup_file")"
        
        backup_count=$(ls -1 "$backup_dir"/*.sh 2>/dev/null | wc -l)
        BACKUP_ENGINE_CONNECTED="CONNECTED (v1.${backup_count}.0 )"
    else
        BACKUP_ENGINE_CONNECTED="CONNECTED (v1.${backup_count}.0 - Synced)"
    fi
}