#!/usr/bin/env bash
# shellcheck shell=bash
# Shared GPU configuration, manifest, locking, and atomic state helpers.
# Strictly forbids sourcing or evaling any config, state, or manifest file.

if [[ "${DS_GPU_COMMON_LOADED:-false}" == true ]]; then
    return 0 2>/dev/null || true
fi
DS_GPU_COMMON_LOADED=true

gpu_cfg_policy_file() { printf '%s' "${DROIDSPACES_GPU_POLICY_FILE:-/etc/droidspaces/gpu.conf}"; }
gpu_cfg_selected_file() { printf '%s' "${DROIDSPACES_GPU_SELECTED_FILE:-/var/lib/droidspaces-gpu/selected.conf}"; }
gpu_cfg_manifest_dir() { printf '%s' "${DROIDSPACES_GPU_MANIFEST_DIR:-/usr/share/droidspaces/gpu}"; }
gpu_cfg_runtime_dir() { printf '%s' "${DROIDSPACES_GPU_RUNTIME_DIR:-/run/droidspaces-gpu}"; }
gpu_cfg_prefix_root() { printf '%s' "${DROIDSPACES_GPU_PREFIX_ROOT:-/opt/droidspaces/gpu}"; }
gpu_cfg_dev_root() { printf '%s' "${DROIDSPACES_GPU_DEV_ROOT:-/dev}"; }
gpu_cfg_sysfs_root() { printf '%s' "${DROIDSPACES_GPU_SYSFS_ROOT:-/sys}"; }
gpu_cfg_install_mode_file() { printf '%s' "${DROIDSPACES_GPU_INSTALL_MODE_FILE:-/etc/droidspaces/gpu-install-mode}"; }

# Persistent image install mode. Absence means a legacy overlay image; a
# present marker must be exactly "universal" or "legacy" (fail closed).
gpu_install_mode() {
    local file content
    file="$(gpu_cfg_install_mode_file)"
    if [[ ! -e "$file" && ! -L "$file" ]]; then
        printf 'legacy'
        return 0
    fi
    [[ -f "$file" && ! -L "$file" && -r "$file" ]] || return 1
    content="$(cat -- "$file")" || return 1
    content="${content//$'\r'/}"
    content="${content//$'\n'/}"
    case "$content" in
        universal|legacy) printf '%s' "$content" ;;
        *) return 1 ;;
    esac
}

gpu_has_unsafe_chars() {
    local value="$1"
    [[ "$value" == *'$('* || "$value" == *'`'* || "$value" == *';'* || \
       "$value" == *'|'* || "$value" == *'&'* || "$value" == *'<'* || \
       "$value" == *'>'* || "$value" == *'$'* || "$value" == *'\'* || \
       "$value" == *'..'* || "$value" == *$'\n'* || "$value" == *$'\r'* ]]
}

gpu_safe_abs_path() {
    local path="$1"
    [[ "$path" == /* ]] || return 1
    gpu_has_unsafe_chars "$path" && return 1
    [[ "$path" != */./* && "$path" != */. && "$path" != *//* ]]
}

gpu_dev_map() {
    local dev_root="$1" logical="$2"
    dev_root="${dev_root%/}"
    [[ -n "$dev_root" ]] || dev_root=/dev
    if [[ "$dev_root" != /dev && "$logical" == /dev/* ]]; then
        printf '%s/%s' "$dev_root" "${logical#/dev/}"
    else
        printf '%s' "$logical"
    fi
}

gpu_dev_accessible_rw() {
    local dev_root="$1" logical="$2" mapped
    mapped="$(gpu_dev_map "$dev_root" "$logical")"
    if [[ "${dev_root%/}" == /dev ]]; then
        [[ -c "$mapped" ]] || return 1
    else
        [[ -e "$mapped" && ! -d "$mapped" ]] || return 1
    fi
    [[ -r "$mapped" && -w "$mapped" ]]
}

gpu_first_drm_render_node() {
    local dev_root="$1" dri_dir candidate logical
    dri_dir="$(gpu_dev_map "$dev_root" /dev/dri)"
    [[ -d "$dri_dir" ]] || return 1
    shopt -s nullglob
    for candidate in "$dri_dir"/renderD*; do
        logical="/dev/dri/${candidate##*/}"
        [[ "$logical" =~ ^/dev/dri/renderD[0-9]+$ ]] || continue
        if gpu_dev_accessible_rw "$dev_root" "$logical"; then
            shopt -u nullglob
            printf '%s' "$logical"
            return 0
        fi
    done
    shopt -u nullglob
    return 1
}

gpu_first_mali_device() {
    local dev_root="$1" base_dir candidate logical
    base_dir="${dev_root%/}"
    [[ -n "$base_dir" ]] || base_dir=/dev
    shopt -s nullglob
    for candidate in "$base_dir"/mali*; do
        logical="/dev/${candidate##*/}"
        [[ "$logical" =~ ^/dev/mali[0-9]+$ ]] || continue
        if gpu_dev_accessible_rw "$dev_root" "$logical"; then
            shopt -u nullglob
            printf '%s' "$logical"
            return 0
        fi
    done
    shopt -u nullglob
    return 1
}

gpu_first_drm_render_node_for_probe() {
    local dev_root="$1" dri_dir candidate logical
    dri_dir="$(gpu_dev_map "$dev_root" /dev/dri)"
    [[ -d "$dri_dir" ]] || return 1
    shopt -s nullglob
    for candidate in "$dri_dir"/renderD*; do
        logical="/dev/dri/${candidate##*/}"
        [[ "$logical" =~ ^/dev/dri/renderD[0-9]+$ ]] || continue
        if gpu_dev_accessible_rw_for_probe "$dev_root" "$logical"; then
            shopt -u nullglob
            printf '%s' "$logical"
            return 0
        fi
    done
    shopt -u nullglob
    return 1
}

gpu_first_mali_device_for_probe() {
    local dev_root="$1" base_dir candidate logical
    base_dir="${dev_root%/}"
    [[ -n "$base_dir" ]] || base_dir=/dev
    shopt -s nullglob
    for candidate in "$base_dir"/mali*; do
        logical="/dev/${candidate##*/}"
        [[ "$logical" =~ ^/dev/mali[0-9]+$ ]] || continue
        if gpu_dev_accessible_rw_for_probe "$dev_root" "$logical"; then
            shopt -u nullglob
            printf '%s' "$logical"
            return 0
        fi
    done
    shopt -u nullglob
    return 1
}

gpu_mali_short_provider() {
    case "${1,,}" in
        mali-lfdevs|lfdevs) printf 'lfdevs' ;;
        mali-alhkxsj|alhkxsj) printf 'alhkxsj' ;;
        *) return 1 ;;
    esac
}

# Exact ICD <-> Provider classification aligned with Gold_anland gpu-profile.sh.
gpu_classify_icd() {
    local icd_json="$1" icd_lib="$2"
    local icd_r lib_r icd_b lib_b all_b other_b has_adreno=0 has_mali=0
    icd_r="$(readlink -f -- "$icd_json" 2>/dev/null || printf '%s' "$icd_json")"
    lib_r="$(readlink -f -- "$icd_lib" 2>/dev/null || printf '%s' "$icd_lib")"
    icd_b="$(basename -- "$icd_json"):$(basename -- "$icd_r")"
    icd_b="${icd_b,,}"
    lib_b="$(basename -- "$icd_lib"):$(basename -- "$lib_r")"
    lib_b="${lib_b,,}"
    all_b="$icd_b:$lib_b"
    other_b="${all_b//panvk/}"
    case "$all_b" in *lvp*|*lavapipe*|*swiftshader*) printf 'software'; return 0 ;; esac
    case "$other_b" in *radeon*|*radv*|*intel*|*anv*|*nouveau*|*nvk*|*broadcom*|*v3dv*|*virtio*|*venus*|*nvidia*) printf 'other'; return 0 ;; esac
    case "$all_b" in *freedreno*|*turnip*|*kgsl*) has_adreno=1 ;; esac
    case "$all_b" in *panfrost*|*panvk*|*kbase*) has_mali=1 ;; esac
    if (( has_adreno && has_mali )); then
        printf 'conflict'
    elif (( has_adreno )); then
        if [[ "$lib_b" == *freedreno* || "$lib_b" == *turnip* || "$lib_b" == *kgsl* ]]; then
            printf 'adreno'
        else
            printf 'adreno:invalid_lib'
        fi
    elif [[ "$lib_b" == *panfrost* || "$lib_b" == *panvk* ]]; then
        if [[ "$icd_b" == *kbase* || "$lib_b" == *kbase* ]]; then
            printf 'mali:alhkxsj'
        elif [[ ":$icd_b:" == *:panfrost_icd*.json:* || ":$icd_b:" == *:panvk_icd*.json:* ]]; then
            printf 'mali:lfdevs'
        else
            printf 'mali:unknown'
        fi
    elif (( has_mali )); then
        printf 'mali:unknown'
    else
        printf 'unknown'
    fi
}

gpu_validate_icd_for_provider() {
    local driver_id="${1,,}" icd_json="$2" icd_lib="$3" icd_class
    [[ -n "$icd_json" && -n "$icd_lib" ]] || return 1
    icd_class="$(gpu_classify_icd "$icd_json" "$icd_lib")"
    case "$driver_id" in
        mali-alhkxsj|alhkxsj) [[ "$icd_class" == mali:alhkxsj ]] ;;
        mali-lfdevs|lfdevs) [[ "$icd_class" == mali:lfdevs ]] ;;
        adreno|kgsl) [[ "$icd_class" == adreno ]] ;;
        software) [[ "$icd_class" == software ]] ;;
        drm) [[ "$icd_class" != software && "$icd_class" != conflict ]] ;;
        *) return 1 ;;
    esac
}

# Desktop-user privilege drop resolution for root-invoked verification probes.
GPU_PROBE_DROP_PRIVS=false
GPU_PROBE_UID=''
GPU_PROBE_GID=''
GPU_PROBE_USER=''
GPU_PROBE_HOME=''
GPU_PROBE_PRIV_CMD=()

_gpu_lookup_passwd_entry() {
    local spec="$1"
    if command -v getent >/dev/null 2>&1; then
        getent passwd "$spec" 2>/dev/null || return 1
    elif command -v python3 >/dev/null 2>&1; then
        python3 - "$spec" <<'PY'
import pwd, sys
spec = sys.argv[1]
try:
    pw = pwd.getpwuid(int(spec)) if spec.isdigit() else pwd.getpwnam(spec)
    print(f"{pw.pw_name}:x:{pw.pw_uid}:{pw.pw_gid}:{pw.pw_gecos}:{pw.pw_dir}:{pw.pw_shell}")
except (KeyError, ValueError):
    sys.exit(1)
PY
    else
        return 1
    fi
}

_gpu_set_probe_user_from_spec() {
    local spec="$1" entry name uid gid home
    [[ -n "$spec" && "$spec" != root && "$spec" != 0 ]] || return 1
    if entry="$(_gpu_lookup_passwd_entry "$spec")"; then
        IFS=':' read -r name _ uid gid _ home _ <<< "$entry"
        [[ "$uid" =~ ^[1-9][0-9]*$ && "$gid" =~ ^[0-9]+$ ]] || return 1
        GPU_PROBE_USER="$name"
        GPU_PROBE_UID="$uid"
        GPU_PROBE_GID="$gid"
        GPU_PROBE_HOME="${home:-/tmp}"
        return 0
    fi
    if [[ "$spec" =~ ^[1-9][0-9]*$ ]]; then
        GPU_PROBE_USER=''
        GPU_PROBE_UID="$spec"
        GPU_PROBE_GID="$spec"
        GPU_PROBE_HOME=/tmp
        return 0
    fi
    return 1
}

_gpu_read_systemd_unit_user() {
    local unit_file="$1" line val=''
    [[ -f "$unit_file" && ! -L "$unit_file" && -r "$unit_file" ]] || return 1
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        if [[ "$line" =~ ^[[:space:]]*User[[:space:]]*=[[:space:]]*(.*)$ ]]; then
            val="${BASH_REMATCH[1]}"
            val="${val%"${val##*[![:space:]]}"}"
            val="${val#\"}"; val="${val%\"}"
            val="${val#\'}"; val="${val%\'}"
        fi
    done < "$unit_file"
    [[ -n "$val" ]] || return 1
    printf '%s' "$val"
}

_gpu_build_probe_priv_cmd() {
    GPU_PROBE_PRIV_CMD=()
    if command -v setpriv >/dev/null 2>&1; then
        if [[ -n "$GPU_PROBE_USER" ]]; then
            GPU_PROBE_PRIV_CMD=(setpriv "--reuid=${GPU_PROBE_USER}" "--regid=${GPU_PROBE_GID}" --init-groups --)
        else
            GPU_PROBE_PRIV_CMD=(setpriv "--reuid=${GPU_PROBE_UID}" "--regid=${GPU_PROBE_GID}" --clear-groups --)
        fi
        return 0
    elif command -v python3 >/dev/null 2>&1; then
        GPU_PROBE_PRIV_CMD=(
            python3 -c
            'import os,sys; u,g,n=int(sys.argv[1]),int(sys.argv[2]),sys.argv[3]; cmd=sys.argv[4:]; os.initgroups(n,g) if n else os.setgroups([]); os.setgid(g); os.setuid(u); os.execvp(cmd[0],cmd)'
            "$GPU_PROBE_UID" "$GPU_PROBE_GID" "$GPU_PROBE_USER"
        )
        return 0
    elif command -v runuser >/dev/null 2>&1 && [[ -n "$GPU_PROBE_USER" ]]; then
        GPU_PROBE_PRIV_CMD=(runuser -u "$GPU_PROBE_USER" --)
        return 0
    fi
    return 1
}

gpu_resolve_probe_user_for_uid() {
    local effective_uid="$1"
    GPU_PROBE_DROP_PRIVS=false
    GPU_PROBE_UID=''
    GPU_PROBE_GID=''
    GPU_PROBE_USER=''
    GPU_PROBE_HOME=''
    GPU_PROBE_PRIV_CMD=()

    if [[ ! "$effective_uid" =~ ^[0-9]+$ ]]; then
        printf 'gpu-common: invalid effective uid for probe resolution: %s\n' "$effective_uid" >&2
        return 1
    fi
    if (( effective_uid != 0 )); then
        return 0
    fi

    local resolved=false spec svc_file sel_file sel_dir owner_uid
    # 1. Explicit DROIDSPACES_GPU_PROBE_USER (fail closed if set and invalid/root)
    if [[ -n "${DROIDSPACES_GPU_PROBE_USER:-}" ]]; then
        if ! _gpu_set_probe_user_from_spec "$DROIDSPACES_GPU_PROBE_USER"; then
            printf 'gpu-common: DROIDSPACES_GPU_PROBE_USER=%s is invalid or root; refusing to probe as root.\n' "$DROIDSPACES_GPU_PROBE_USER" >&2
            return 1
        fi
        resolved=true
    fi

    # 2. Explicit DROIDSPACES_DESKTOP_USER (fail closed if set and invalid/root)
    if [[ "$resolved" == false && -n "${DROIDSPACES_DESKTOP_USER:-}" ]]; then
        if ! _gpu_set_probe_user_from_spec "$DROIDSPACES_DESKTOP_USER"; then
            printf 'gpu-common: DROIDSPACES_DESKTOP_USER=%s is invalid or root; refusing to probe as root.\n' "$DROIDSPACES_DESKTOP_USER" >&2
            return 1
        fi
        resolved=true
    fi

    # 3. User= from explicitly configured service files
    if [[ "$resolved" == false ]]; then
        for svc_file in "${DROIDSPACES_DESKTOP_SERVICE_FILE:-}" "${DROIDSPACES_GPU_INIT_SERVICE_FILE:-}"; do
            [[ -n "$svc_file" ]] || continue
            if spec="$(_gpu_read_systemd_unit_user "$svc_file")"; then
                if _gpu_set_probe_user_from_spec "$spec"; then
                    resolved=true
                    break
                fi
            fi
        done
    fi

    # 4. Non-root owner UID of selected.conf or its parent directory
    if [[ "$resolved" == false ]]; then
        sel_file="$(gpu_cfg_selected_file)"
        if [[ -e "$sel_file" && ! -L "$sel_file" ]]; then
            owner_uid="$(stat -c '%u' "$sel_file" 2>/dev/null || printf '0')"
            if [[ "$owner_uid" =~ ^[1-9][0-9]*$ ]] && _gpu_set_probe_user_from_spec "$owner_uid"; then
                resolved=true
            fi
        fi
        if [[ "$resolved" == false ]]; then
            sel_dir="$(dirname -- "$sel_file")"
            if [[ -d "$sel_dir" ]]; then
                owner_uid="$(stat -c '%u' "$sel_dir" 2>/dev/null || printf '0')"
                if [[ "$owner_uid" =~ ^[1-9][0-9]*$ ]] && _gpu_set_probe_user_from_spec "$owner_uid"; then
                    resolved=true
                fi
            fi
        fi
    fi

    # 5. User= from default systemd unit files
    if [[ "$resolved" == false ]]; then
        for svc_file in /etc/systemd/system/desktop-session.service /etc/systemd/system/droidspaces-gpu-init.service; do
            if spec="$(_gpu_read_systemd_unit_user "$svc_file")"; then
                if _gpu_set_probe_user_from_spec "$spec"; then
                    resolved=true
                    break
                fi
            fi
        done
    fi

    # 6. SUDO_USER if non-empty and not root
    if [[ "$resolved" == false && -n "${SUDO_USER:-}" && "$SUDO_USER" != root ]]; then
        if _gpu_set_probe_user_from_spec "$SUDO_USER"; then
            resolved=true
        fi
    fi

    # 7. passwd UID 1000
    if [[ "$resolved" == false ]]; then
        if _gpu_lookup_passwd_entry 1000 >/dev/null 2>&1 && _gpu_set_probe_user_from_spec 1000; then
            resolved=true
        fi
    fi

    if [[ "$resolved" == false ]]; then
        printf 'gpu-common: cannot resolve non-root desktop user for GPU verification; set DROIDSPACES_GPU_PROBE_USER (refusing to probe as root).\n' >&2
        return 1
    fi

    if ! _gpu_build_probe_priv_cmd; then
        printf 'gpu-common: no privilege-drop helper available (need setpriv, python3, or runuser); refusing to probe as root.\n' >&2
        return 1
    fi
    GPU_PROBE_DROP_PRIVS=true
    return 0
}

gpu_resolve_probe_user() {
    gpu_resolve_probe_user_for_uid "$EUID"
}

gpu_dev_accessible_rw_for_probe() {
    local dev_root="$1" logical="$2" mapped
    mapped="$(gpu_dev_map "$dev_root" "$logical")"
    if [[ "${dev_root%/}" == /dev ]]; then
        [[ -c "$mapped" ]] || return 1
    else
        [[ -e "$mapped" && ! -d "$mapped" ]] || return 1
    fi
    if [[ "${GPU_PROBE_DROP_PRIVS:-false}" == true ]]; then
        "${GPU_PROBE_PRIV_CMD[@]}" test -r "$mapped" -a -w "$mapped"
    else
        [[ -r "$mapped" && -w "$mapped" ]]
    fi
}

gpu_path_readable_for_probe() {
    local path="$1"
    if [[ "${GPU_PROBE_DROP_PRIVS:-false}" == true ]]; then
        "${GPU_PROBE_PRIV_CMD[@]}" test -f "$path" -a -r "$path"
    else
        [[ -f "$path" && -r "$path" ]]
    fi
}

gpu_dir_accessible_for_probe() {
    local dir="$1"
    if [[ "${GPU_PROBE_DROP_PRIVS:-false}" == true ]]; then
        "${GPU_PROBE_PRIV_CMD[@]}" test -d "$dir" -a -x "$dir"
    else
        [[ -d "$dir" && -x "$dir" ]]
    fi
}

gpu_mkdir_traversable() {
    local target="$1" cur="$1"
    local -a to_chmod=()
    gpu_safe_abs_path "$target" || return 1
    while [[ "$cur" != / && ! -e "$cur" ]]; do
        to_chmod+=("$cur")
        cur="$(dirname -- "$cur")"
    done
    mkdir -p -- "$target" || return 1
    if (( EUID == 0 )) && ((${#to_chmod[@]} > 0)); then
        local d
        for d in "${to_chmod[@]}"; do
            [[ -d "$d" && ! -L "$d" ]] && chmod 0755 "$d" 2>/dev/null || true
        done
    fi
}

gpu_atomic_write() {
    local target="$1" mode="$2" content="$3" dir tmp owner=''
    gpu_safe_abs_path "$target" || return 1
    [[ ! -L "$target" && ! -d "$target" ]] || return 1
    dir="$(dirname -- "$target")"
    gpu_mkdir_traversable "$dir" || return 1
    [[ ! -L "$dir" ]] || return 1
    if (( EUID == 0 )) && [[ -f "$target" && ! -L "$target" ]]; then
        owner="$(stat -c '%u:%g' "$target" 2>/dev/null || true)"
    fi
    tmp="$(mktemp "$dir/.tmp.XXXXXXXX")" || return 1
    if ! printf '%s' "$content" > "$tmp" || ! chmod "$mode" "$tmp"; then
        rm -f -- "$tmp" 2>/dev/null || true
        return 1
    fi
    if [[ -n "$owner" ]]; then
        chown "$owner" "$tmp" 2>/dev/null || true
    fi
    if ! mv -f -- "$tmp" "$target"; then
        rm -f -- "$tmp" 2>/dev/null || true
        return 1
    fi
}

gpu_backup_file() {
    local target="$1" backup="${1}.prev" dir tmp mode='0644' owner=''
    gpu_safe_abs_path "$target" || return 1
    [[ -f "$target" && ! -L "$target" ]] || return 0
    mode="$(stat -c '%a' "$target" 2>/dev/null || printf '644')"
    if (( EUID == 0 )); then
        owner="$(stat -c '%u:%g' "$target" 2>/dev/null || true)"
    fi
    dir="$(dirname -- "$backup")"
    tmp="$(mktemp "$dir/.prev.tmp.XXXXXXXX")" || return 1
    if ! cp -- "$target" "$tmp" || ! chmod "$mode" "$tmp"; then
        rm -f -- "$tmp" 2>/dev/null || true
        return 1
    fi
    if [[ -n "$owner" ]]; then
        chown "$owner" "$tmp" 2>/dev/null || true
    fi
    if ! mv -f -- "$tmp" "$backup"; then
        rm -f -- "$tmp" 2>/dev/null || true
        return 1
    fi
}

gpu_restore_file() {
    local target="$1" backup="${1}.prev" dir tmp mode='0644' owner=''
    gpu_safe_abs_path "$target" || return 1
    [[ -f "$backup" && ! -L "$backup" ]] || return 1
    [[ ! -L "$target" ]] || return 1
    mode="$(stat -c '%a' "$backup" 2>/dev/null || printf '644')"
    if (( EUID == 0 )); then
        owner="$(stat -c '%u:%g' "$backup" 2>/dev/null || true)"
    fi
    dir="$(dirname -- "$target")"
    mkdir -p -- "$dir" || return 1
    tmp="$(mktemp "$dir/.restore.tmp.XXXXXXXX")" || return 1
    if ! cp -- "$backup" "$tmp" || ! chmod "$mode" "$tmp"; then
        rm -f -- "$tmp" 2>/dev/null || true
        return 1
    fi
    if [[ -n "$owner" ]]; then
        chown "$owner" "$tmp" 2>/dev/null || true
    fi
    if ! mv -f -- "$tmp" "$target"; then
        rm -f -- "$tmp" 2>/dev/null || true
        return 1
    fi
}

_gpu_snapshot_single() {
    local src="$1" snap_dir="$2" name="$3"
    if [[ -f "$src" && ! -L "$src" ]]; then
        printf 'present\n' > "$snap_dir/${name}.state" || return 1
        cp -p -- "$src" "$snap_dir/${name}.data" || return 1
    elif [[ ! -e "$src" && ! -L "$src" ]]; then
        printf 'missing\n' > "$snap_dir/${name}.state" || return 1
    else
        return 1
    fi
}

_gpu_restore_single() {
    local dst="$1" snap_dir="$2" name="$3" state dir tmp mode='0644' owner=''
    [[ -f "$snap_dir/${name}.state" ]] || return 1
    state="$(<"$snap_dir/${name}.state")"
    case "$state" in
        missing)
            if [[ ! -e "$dst" && ! -L "$dst" ]]; then
                return 0
            fi
            rm -f -- "$dst" || return 1
            ;;
        present)
            [[ -f "$snap_dir/${name}.data" ]] || return 1
            if [[ -f "$dst" && ! -L "$dst" ]] && cmp -s -- "$snap_dir/${name}.data" "$dst"; then
                return 0
            fi
            [[ ! -L "$dst" && ! -d "$dst" ]] || return 1
            mode="$(stat -c '%a' "$snap_dir/${name}.data" 2>/dev/null || printf '644')"
            if (( EUID == 0 )); then
                owner="$(stat -c '%u:%g' "$snap_dir/${name}.data" 2>/dev/null || true)"
            fi
            dir="$(dirname -- "$dst")"
            mkdir -p -- "$dir" || return 1
            tmp="$(mktemp "$dir/.rollback.tmp.XXXXXXXX")" || return 1
            if ! cp -p -- "$snap_dir/${name}.data" "$tmp" || ! chmod "$mode" "$tmp"; then
                rm -f -- "$tmp" 2>/dev/null || true
                return 1
            fi
            if [[ -n "$owner" ]]; then
                chown "$owner" "$tmp" 2>/dev/null || true
            fi
            if ! mv -f -- "$tmp" "$dst"; then
                rm -f -- "$tmp" 2>/dev/null || true
                return 1
            fi
            ;;
        *)
            return 1
            ;;
    esac
}

gpu_snapshot_file() {
    local target="$1" snap_dir="$2" tag="$3"
    gpu_safe_abs_path "$target" || return 1
    mkdir -p -- "$snap_dir" || return 1
    _gpu_snapshot_single "$target" "$snap_dir" "${tag}.cur" || return 1
    _gpu_snapshot_single "${target}.prev" "$snap_dir" "${tag}.prev" || return 1
}

gpu_rollback_snapshot() {
    local target="$1" snap_dir="$2" tag="$3" rc=0
    _gpu_restore_single "$target" "$snap_dir" "${tag}.cur" || rc=1
    _gpu_restore_single "${target}.prev" "$snap_dir" "${tag}.prev" || rc=1
    return "$rc"
}

gpu_commit_policy_and_selected() {
    local mode="$1" driver_id="$2" family="$3" provider="$4" renderer="$5" version="$6" drm_node="$7" mali_dev="${8:-}"
    local pf sf snap_dir
    pf="$(gpu_cfg_policy_file)"
    sf="$(gpu_cfg_selected_file)"
    snap_dir="$(mktemp -d)" || return 1
    if ! gpu_snapshot_file "$pf" "$snap_dir" policy || ! gpu_snapshot_file "$sf" "$snap_dir" selected; then
        rm -rf -- "$snap_dir" 2>/dev/null || true
        return 1
    fi
    if ! gpu_write_policy_file "$mode" "$driver_id" "$family" "$provider" "$renderer" "$drm_node" "$mali_dev" || \
       ! gpu_write_selected_file "$mode" "$family" "$provider" "$renderer" "$version" "$drm_node" "$mali_dev"; then
        gpu_rollback_snapshot "$pf" "$snap_dir" policy || true
        gpu_rollback_snapshot "$sf" "$snap_dir" selected || true
        rm -rf -- "$snap_dir" 2>/dev/null || true
        return 1
    fi
    rm -rf -- "$snap_dir" 2>/dev/null || true
    return 0
}

GPU_LOCK_FD=''
gpu_acquire_lock() {
    local wait_secs="${1:-30}" runtime_dir lock_file dir_created=false created=false
    command -v flock >/dev/null 2>&1 || {
        printf 'gpu-common: missing flock command\n' >&2
        return 1
    }
    runtime_dir="$(gpu_cfg_runtime_dir)"
    gpu_safe_abs_path "$runtime_dir" || return 1
    [[ -d "$runtime_dir" ]] || dir_created=true
    mkdir -p -- "$runtime_dir" || return 1
    [[ -d "$runtime_dir" && ! -L "$runtime_dir" ]] || return 1
    if [[ "$dir_created" == true && "$EUID" -eq 0 ]]; then
        chmod 0755 "$runtime_dir" 2>/dev/null || true
    fi
    lock_file="$runtime_dir/gpu.lock"
    [[ ! -L "$lock_file" ]] || return 1
    if [[ ! -e "$lock_file" ]]; then
        created=true
    fi
    exec {GPU_LOCK_FD}>>"$lock_file" || return 1
    if [[ "$created" == true && "$EUID" -eq 0 ]]; then
        chmod 0666 "$lock_file" 2>/dev/null || true
    fi
    if ! flock -x -w "$wait_secs" "$GPU_LOCK_FD"; then
        exec {GPU_LOCK_FD}>&-
        GPU_LOCK_FD=''
        return 75
    fi
}

gpu_acquire_shared_lock() {
    local wait_secs="${1:-30}" runtime_dir lock_file dir_created=false created=false
    command -v flock >/dev/null 2>&1 || {
        printf 'gpu-common: missing flock command\n' >&2
        return 1
    }
    runtime_dir="$(gpu_cfg_runtime_dir)"
    gpu_safe_abs_path "$runtime_dir" || return 1
    lock_file="$runtime_dir/gpu.lock"
    [[ ! -L "$lock_file" ]] || return 1
    if [[ -e "$lock_file" ]]; then
        if [[ -w "$lock_file" ]]; then
            exec {GPU_LOCK_FD}>>"$lock_file" || return 1
        else
            exec {GPU_LOCK_FD}<"$lock_file" || return 1
        fi
    else
        [[ -d "$runtime_dir" ]] || dir_created=true
        mkdir -p -- "$runtime_dir" 2>/dev/null || true
        if [[ "$dir_created" == true && -d "$runtime_dir" && "$EUID" -eq 0 ]]; then
            chmod 0755 "$runtime_dir" 2>/dev/null || true
        fi
        if [[ -d "$runtime_dir" && ! -L "$runtime_dir" && -w "$runtime_dir" ]]; then
            [[ ! -L "$lock_file" ]] || return 1
            if [[ ! -e "$lock_file" ]]; then
                created=true
            fi
            exec {GPU_LOCK_FD}>>"$lock_file" || return 1
            if [[ "$created" == true && "$EUID" -eq 0 ]]; then
                chmod 0666 "$lock_file" 2>/dev/null || true
            fi
        else
            return 0
        fi
    fi
    if ! flock -s -w "$wait_secs" "$GPU_LOCK_FD"; then
        exec {GPU_LOCK_FD}>&-
        GPU_LOCK_FD=''
        return 75
    fi
}

gpu_release_lock() {
    if [[ -n "${GPU_LOCK_FD:-}" ]]; then
        if [[ "$GPU_LOCK_FD" =~ ^[0-9]+$ ]] && (( GPU_LOCK_FD > 2 )); then
            flock -u "$GPU_LOCK_FD" 2>/dev/null || true
            if [[ -e "/proc/self/fd/$GPU_LOCK_FD" || -e "/dev/fd/$GPU_LOCK_FD" ]]; then
                exec {GPU_LOCK_FD}>&- || true
            fi
        fi
        GPU_LOCK_FD=''
    fi
}

# Parse strict KEY=VALUE file into caller-provided associative array name.
# Rejects symlinks, malformed lines, unknown keys, duplicate keys, metacharacters, and '..'.
gpu_parse_kv_file() {
    local file="$1" allowed_keys_pipe="$2" out_var="$3"
    local -n _out_ref="$out_var"
    local line key val q
    _out_ref=()

    [[ -f "$file" && ! -L "$file" && -r "$file" ]] || return 1

    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" != *$'\r'* ]] || return 1
        # Strip leading whitespace only to detect comments/blanks
        local trimmed="${line#"${line%%[![:space:]]*}"}"
        [[ -z "$trimmed" || "$trimmed" == \#* ]] && continue

        [[ "$trimmed" =~ ^([A-Z0-9_]+)=(.*)$ ]] || return 1
        key="${BASH_REMATCH[1]}"
        val="${BASH_REMATCH[2]}"

        # Allowlist key check
        case "|${allowed_keys_pipe}|" in
            *"|${key}|"*) ;;
            *) return 1 ;;
        esac

        # Reject duplicate keys
        [[ -z "${_out_ref[$key]+present}" ]] || return 1

        # Trim trailing whitespace outside quotes, then unwrap matching outer quotes
        val="${val%"${val##*[![:space:]]}"}"
        if [[ ${#val} -ge 2 ]]; then
            q="${val:0:1}"
            if [[ ( "$q" == '"' || "$q" == "'" ) && "${val: -1}" == "$q" ]]; then
                val="${val:1:${#val}-2}"
            fi
        fi

        # Reject embedded quotes or metacharacters / traversal
        [[ "$val" != *'"'* && "$val" != *"'"* ]] || return 1
        gpu_has_unsafe_chars "$val" && return 1

        _out_ref["$key"]="$val"
    done < "$file"
}

gpu_validate_driver_id() {
    [[ "$1" =~ ^[a-z0-9][a-z0-9_-]{0,63}$ ]]
}

gpu_validate_family() {
    case "$1" in
        adreno-kgsl|mali-kbase|drm|software) return 0 ;;
        *) return 1 ;;
    esac
}

gpu_validate_state_family() {
    case "$1" in
        adreno-kgsl|mali-kbase|drm|software|inherit) return 0 ;;
        *) return 1 ;;
    esac
}

gpu_validate_renderer() {
    case "$1" in
        kgsl|zink|panfrost|llvmpipe|softpipe|mesa-drm|inherit) return 0 ;;
        *) return 1 ;;
    esac
}

gpu_validate_version() {
    [[ "$1" =~ ^[0-9A-Za-z][0-9A-Za-z.+:~_-]{0,63}$ ]]
}

gpu_validate_drm_node_value() {
    [[ "$1" == none || "$1" =~ ^/dev/dri/renderD[0-9]+$ ]]
}

gpu_validate_mali_node_value() {
    [[ "$1" == none || "$1" =~ ^/dev/mali[0-9]+$ ]]
}

# Read and validate policy file (/etc/droidspaces/gpu.conf).
# Populates associative array GPU_POLICY.
gpu_read_policy() {
    local file="${1:-$(gpu_cfg_policy_file)}"
    declare -gA GPU_POLICY=()
    gpu_parse_kv_file "$file" "SCHEMA|MODE|DRIVER_ID|GPU_FAMILY|PROVIDER|RENDERER|DRM_RENDER_NODE|MALI_DEVICE" GPU_POLICY || return 1

    [[ "${GPU_POLICY[SCHEMA]:-}" == 1 ]] || return 1
    case "${GPU_POLICY[MODE]:-}" in
        auto|manual) ;;
        *) return 1 ;;
    esac

    if [[ -n "${GPU_POLICY[DRIVER_ID]:-}" ]]; then
        gpu_validate_driver_id "${GPU_POLICY[DRIVER_ID]}" || return 1
    fi
    if [[ -n "${GPU_POLICY[PROVIDER]:-}" ]]; then
        gpu_validate_driver_id "${GPU_POLICY[PROVIDER]}" || return 1
    fi
    if [[ -n "${GPU_POLICY[GPU_FAMILY]:-}" ]]; then
        if [[ "${GPU_POLICY[GPU_FAMILY]}" != auto ]]; then
            gpu_validate_state_family "${GPU_POLICY[GPU_FAMILY]}" || return 1
        fi
    fi
    if [[ -n "${GPU_POLICY[RENDERER]:-}" ]]; then
        gpu_validate_renderer "${GPU_POLICY[RENDERER]}" || return 1
    fi
    if [[ -n "${GPU_POLICY[DRM_RENDER_NODE]:-}" ]]; then
        gpu_validate_drm_node_value "${GPU_POLICY[DRM_RENDER_NODE]}" || return 1
    fi
    if [[ -n "${GPU_POLICY[MALI_DEVICE]:-}" ]]; then
        gpu_validate_mali_node_value "${GPU_POLICY[MALI_DEVICE]}" || return 1
    fi

    local p_fam="${GPU_POLICY[GPU_FAMILY]:-}"
    local p_drv="${GPU_POLICY[DRIVER_ID]:-}"
    local p_prov="${GPU_POLICY[PROVIDER]:-}"
    local p_ren="${GPU_POLICY[RENDERER]:-}"

    if [[ -n "$p_drv" && -n "$p_prov" && "$p_drv" != "$p_prov" ]]; then
        return 1
    fi
    if [[ "$p_fam" == inherit || "$p_drv" == inherit || "$p_prov" == inherit || "$p_ren" == inherit ]]; then
        [[ "${GPU_POLICY[MODE]}" == manual ]] || return 1
        [[ -z "$p_fam" || "$p_fam" == inherit ]] || return 1
        [[ -z "$p_drv" || "$p_drv" == inherit ]] || return 1
        [[ -z "$p_prov" || "$p_prov" == inherit ]] || return 1
        [[ -z "$p_ren" || "$p_ren" == inherit ]] || return 1
    fi

    if [[ "${GPU_POLICY[MODE]}" == manual ]]; then
        local target_id="${p_drv:-$p_prov}"
        [[ -n "$target_id" || "$p_fam" == inherit ]] || return 1
    fi
    return 0
}

gpu_file_sha256() {
    local file="$1" out=''
    [[ -f "$file" && ! -L "$file" && -r "$file" ]] || return 1
    if command -v sha256sum >/dev/null 2>&1; then
        out="$(sha256sum -- "$file" 2>/dev/null | awk '{print $1}')" || return 1
    elif command -v python3 >/dev/null 2>&1; then
        out="$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$file" 2>/dev/null)" || return 1
    else
        return 1
    fi
    out="${out,,}"
    [[ "$out" =~ ^[0-9a-f]{64}$ ]] || return 1
    printf '%s' "$out"
}

# Read and validate selected result (/var/lib/droidspaces-gpu/selected.conf).
# Populates associative array GPU_SELECTED.
gpu_read_selected() {
    local file="${1:-$(gpu_cfg_selected_file)}"
    declare -gA GPU_SELECTED=()
    gpu_parse_kv_file "$file" "SCHEMA|MODE|GPU_FAMILY|PROVIDER|RENDERER|DRIVER_VERSION|DRM_RENDER_NODE|MALI_DEVICE|MANIFEST_SHA256" GPU_SELECTED || return 1

    [[ "${GPU_SELECTED[SCHEMA]:-}" == 1 ]] || return 1
    case "${GPU_SELECTED[MODE]:-}" in
        auto|manual) ;;
        *) return 1 ;;
    esac
    gpu_validate_state_family "${GPU_SELECTED[GPU_FAMILY]:-}" || return 1
    gpu_validate_driver_id "${GPU_SELECTED[PROVIDER]:-}" || return 1
    gpu_validate_renderer "${GPU_SELECTED[RENDERER]:-}" || return 1
    gpu_validate_version "${GPU_SELECTED[DRIVER_VERSION]:-}" || return 1
    gpu_validate_drm_node_value "${GPU_SELECTED[DRM_RENDER_NODE]:-}" || return 1
    if [[ -n "${GPU_SELECTED[MALI_DEVICE]:-}" ]]; then
        gpu_validate_mali_node_value "${GPU_SELECTED[MALI_DEVICE]}" || return 1
    fi
    if [[ -n "${GPU_SELECTED[MANIFEST_SHA256]:-}" ]]; then
        [[ "${GPU_SELECTED[MANIFEST_SHA256]}" =~ ^[0-9a-f]{64}$ ]] || return 1
    fi
    if [[ "${GPU_SELECTED[GPU_FAMILY]}" == inherit || "${GPU_SELECTED[PROVIDER]}" == inherit || "${GPU_SELECTED[RENDERER]}" == inherit ]]; then
        [[ "${GPU_SELECTED[GPU_FAMILY]}" == inherit && "${GPU_SELECTED[PROVIDER]}" == inherit && "${GPU_SELECTED[RENDERER]}" == inherit ]] || return 1
        [[ "${GPU_SELECTED[DRM_RENDER_NODE]}" == none ]] || return 1
        [[ -z "${GPU_SELECTED[MALI_DEVICE]:-}" || "${GPU_SELECTED[MALI_DEVICE]}" == none ]] || return 1
    fi
    return 0
}

# Read and validate driver manifest ($MANIFEST_DIR/<id>.manifest).
# Populates associative array GPU_MANIFEST.
gpu_read_manifest() {
    local file="$1" key colon_val
    declare -gA GPU_MANIFEST=()
    local allowed="SCHEMA|DRIVER_ID|GPU_FAMILY|PROVIDER|DRIVER_VERSION|ARCH|DISTRO|SOURCE_REPO|SOURCE_REF|SOURCE_SHA256|PREFIX|LIB_DIRS|DRI_DIRS|EGL_VENDOR_DIR|GBM_BACKENDS_PATH|ICD_PATH|ICD_LIB_PATH|DRIRC_DIR|RENDERERS|CAPABILITIES|STATUS"
    gpu_parse_kv_file "$file" "$allowed" GPU_MANIFEST || return 1

    [[ "${GPU_MANIFEST[SCHEMA]:-}" == 1 ]] || return 1
    gpu_validate_driver_id "${GPU_MANIFEST[DRIVER_ID]:-}" || return 1
    gpu_validate_family "${GPU_MANIFEST[GPU_FAMILY]:-}" || return 1
    gpu_validate_driver_id "${GPU_MANIFEST[PROVIDER]:-}" || return 1
    gpu_validate_version "${GPU_MANIFEST[DRIVER_VERSION]:-}" || return 1
    [[ -n "${GPU_MANIFEST[ARCH]:-}" && "${GPU_MANIFEST[ARCH]}" =~ ^[A-Za-z0-9_-]+$ ]] || return 1
    [[ -n "${GPU_MANIFEST[PREFIX]:-}" ]] && gpu_safe_abs_path "${GPU_MANIFEST[PREFIX]}" || return 1
    [[ -n "${GPU_MANIFEST[RENDERERS]:-}" && "${GPU_MANIFEST[RENDERERS]}" =~ ^[a-z0-9,_-]+$ ]] || return 1
    [[ "${GPU_MANIFEST[STATUS]:-}" =~ ^[a-z][a-z0-9_-]{0,31}$ ]] || return 1

    for key in ICD_PATH ICD_LIB_PATH DRIRC_DIR; do
        if [[ -n "${GPU_MANIFEST[$key]:-}" ]]; then
            gpu_safe_abs_path "${GPU_MANIFEST[$key]}" || return 1
        fi
    done

    for key in LIB_DIRS DRI_DIRS EGL_VENDOR_DIR GBM_BACKENDS_PATH; do
        colon_val="${GPU_MANIFEST[$key]:-}"
        if [[ -n "$colon_val" ]]; then
            local IFS=':' part
            for part in $colon_val; do
                [[ -n "$part" ]] && gpu_safe_abs_path "$part" || return 1
            done
        fi
    done

    if [[ -n "${GPU_MANIFEST[SOURCE_SHA256]:-}" ]]; then
        [[ "${GPU_MANIFEST[SOURCE_SHA256]}" =~ ^([0-9a-fA-F]{64}|sha256:[0-9a-fA-F]{64}:[0-9a-fA-F]{64}|local|unknown|none)$ ]] || return 1
    fi
    return 0
}

gpu_manifest_supports_renderer() {
    local renderers="$1" target="$2"
    [[ ",$renderers," == *",$target,"* ]]
}

gpu_write_policy_file() {
    local mode="$1" driver_id="${2:-}" family="${3:-}" provider="${4:-}" renderer="${5:-}" drm_node="${6:-}" mali_dev="${7:-}"
    local policy_file content="SCHEMA=1"$'\n'"MODE=${mode}"$'\n'
    policy_file="$(gpu_cfg_policy_file)"
    [[ -z "$driver_id" ]] || content+="DRIVER_ID=${driver_id}"$'\n'
    [[ -z "$family" ]] || content+="GPU_FAMILY=${family}"$'\n'
    [[ -z "$provider" ]] || content+="PROVIDER=${provider}"$'\n'
    [[ -z "$renderer" ]] || content+="RENDERER=${renderer}"$'\n'
    [[ -z "$drm_node" ]] || content+="DRM_RENDER_NODE=${drm_node}"$'\n'
    [[ -z "$mali_dev" ]] || content+="MALI_DEVICE=${mali_dev}"$'\n'
    gpu_backup_file "$policy_file" || return 1
    gpu_atomic_write "$policy_file" 0644 "$content"
}

gpu_write_selected_file() {
    local mode="$1" family="$2" provider="$3" renderer="$4" version="$5" drm_node="$6" mali_dev="${7:-}" manifest_sha="${8:-}"
    local selected_file content
    selected_file="$(gpu_cfg_selected_file)"
    if [[ -z "$manifest_sha" && "$family" != inherit && "$provider" != inherit ]]; then
        manifest_sha="$(gpu_file_sha256 "$(gpu_cfg_manifest_dir)/${provider}.manifest" 2>/dev/null || true)"
    fi
    content="SCHEMA=1"$'\n'
    content+="MODE=${mode}"$'\n'
    content+="GPU_FAMILY=${family}"$'\n'
    content+="PROVIDER=${provider}"$'\n'
    content+="RENDERER=${renderer}"$'\n'
    content+="DRIVER_VERSION=${version}"$'\n'
    content+="DRM_RENDER_NODE=${drm_node}"$'\n'
    [[ -z "$mali_dev" ]] || content+="MALI_DEVICE=${mali_dev}"$'\n'
    [[ -z "$manifest_sha" ]] || content+="MANIFEST_SHA256=${manifest_sha}"$'\n'
    gpu_backup_file "$selected_file" || return 1
    gpu_atomic_write "$selected_file" 0644 "$content"
}

gpu_log_bounded() {
    local log_file="$1" msg="$2" max_lines=200 tmp dir
    gpu_safe_abs_path "$log_file" || return 1
    [[ ! -L "$log_file" ]] || return 1
    dir="$(dirname -- "$log_file")"
    mkdir -p -- "$dir" || return 1
    printf '[%s] %s\n' "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" "$msg" >> "$log_file" || return 1
    if [[ "$(wc -l < "$log_file" 2>/dev/null || echo 0)" -gt "$max_lines" ]]; then
        tmp="$(mktemp "$dir/.log.tmp.XXXXXXXX")" || return 0
        if tail -n "$max_lines" "$log_file" > "$tmp"; then
            chmod 0644 "$tmp" 2>/dev/null || true
            mv -f -- "$tmp" "$log_file" || rm -f -- "$tmp"
        else
            rm -f -- "$tmp"
        fi
    fi
}
