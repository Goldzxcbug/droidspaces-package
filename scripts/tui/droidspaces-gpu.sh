#!/usr/bin/env bash
set -uo pipefail

# BEGIN DROIDSPACES SHARED ui
# shellcheck shell=bash
# Shared terminal cells and locale helpers, embedded into standalone releases.
DS_UI_LANGUAGE="${DS_UI_LANGUAGE:-${LC_ALL:-${LC_MESSAGES:-${LANG:-C}}}}"
DS_UI_COLUMNS=80
DS_UI_ROWS=24

ds_ui_text() {
    if [[ "${DS_UI_LANGUAGE,,}" == zh* ]]; then printf '%s' "$1"; else printf '%s' "$2"; fi
}

ds_ui_size() {
    local rows="${LINES:-24}" columns="${COLUMNS:-80}"
    if [[ -t 1 ]] && command -v stty >/dev/null 2>&1; then
        read -r rows columns < <(stty size 2>/dev/null) || true
    fi
    [[ "$columns" =~ ^[0-9]+$ ]] && ((columns >= 12)) || columns=80
    [[ "$rows" =~ ^[0-9]+$ ]] && ((rows >= 9)) || rows=24
    DS_UI_COLUMNS="$columns"
    DS_UI_ROWS="$rows"
}

ds_ui_fit() {
    local LC_ALL=C.UTF-8 value="$1" width="$2" char code used=0 size i out=''
    for ((i=0; i<${#value}; i++)); do
        char="${value:i:1}"; printf -v code '%d' "'$char"; size=1
        if ((code < 32 || (code >= 127 && code < 160) || (code >= 0x200b && code <= 0x200f) ||
             (code >= 0x202a && code <= 0x202e) || (code >= 0x2060 && code <= 0x206f))); then continue; fi
        if (((code >= 0x300 && code <= 0x36f) || (code >= 0xfe00 && code <= 0xfe0f) || code == 0x200d)); then size=0
        elif (((code >= 0x1100 && code <= 0x115f) || (code >= 0x2e80 && code <= 0xa4cf) ||
              (code >= 0xac00 && code <= 0xd7a3) || (code >= 0xf900 && code <= 0xfaff) ||
              (code >= 0xfe10 && code <= 0xfe6f) || (code >= 0xff01 && code <= 0xff60) ||
              (code >= 0xffe0 && code <= 0xffe6) || (code >= 0x1f300 && code <= 0x1faff) ||
              (code >= 0x20000 && code <= 0x3ffff))); then size=2; fi
        ((used + size <= width)) || break
        out+="$char"; used=$((used + size))
    done
    printf '%s' "$out"
}
# END DROIDSPACES SHARED ui

# BEGIN DROIDSPACES SOURCE operation-common
DS_OPERATION_SCRIPT_PATH="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/$(basename -- "${BASH_SOURCE[0]}")"
DS_OPERATION_LIB_DIR="${DS_OPERATION_SCRIPT_PATH%/*}/lib"
if [[ ! -f "$DS_OPERATION_LIB_DIR/operation-common.sh" ]]; then
    DS_OPERATION_LIB_DIR="${DS_OPERATION_SCRIPT_PATH%/*}/../lib/droidspaces/tui"
    [[ -f "$DS_OPERATION_LIB_DIR/operation-common.sh" ]] || DS_OPERATION_LIB_DIR=/usr/local/lib/droidspaces/tui
fi
# shellcheck source=lib/operation-common.sh
source "$DS_OPERATION_LIB_DIR/operation-common.sh"
# END DROIDSPACES SOURCE operation-common

GPU_ENV_FILE="${DROIDSPACES_GPU_ENV_FILE:-/etc/environment}"
GPU_DESKTOP_CONFIG="${DROIDSPACES_DESKTOP_CONFIG:-/etc/droidspaces-desktop.conf}"
GPU_SCRIPT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/$(basename -- "${BASH_SOURCE[0]}")"
GPU_GREEN='' GPU_YELLOW='' GPU_RESET=''
if [[ -t 1 && "${TERM:-dumb}" != dumb && -z "${NO_COLOR:-}" ]]; then
    GPU_GREEN=$'\033[32m' GPU_YELLOW=$'\033[93m' GPU_RESET=$'\033[0m'
fi
gpu_msg() { ds_ui_text "$1" "$2"; }

gpu_display_backend() {
    local line value=''
    if [[ -n "${DROIDSPACES_DISPLAY_BACKEND:-}" ]]; then
        printf '%s' "$DROIDSPACES_DISPLAY_BACKEND"
        return 0
    fi
    [[ -f "$GPU_DESKTOP_CONFIG" && ! -L "$GPU_DESKTOP_CONFIG" && -r "$GPU_DESKTOP_CONFIG" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        if [[ "$line" =~ ^[[:space:]]*DISPLAY_BACKEND[[:space:]]*=[[:space:]]*(.*)$ ]]; then
            value="${BASH_REMATCH[1]}"
            value="${value%"${value##*[![:space:]]}"}"
            value="${value#\"}"; value="${value%\"}"
            value="${value#\'}"; value="${value%\'}"
        fi
    done < "$GPU_DESKTOP_CONFIG"
    printf '%s' "$value"
}

gpu_gl_label() {
    case "$1" in
        kgsl) printf 'OpenGL → Freedreno KGSL → GPU' ;;
        zink) printf 'OpenGL → Zink → Vulkan' ;;
        virpipe) printf 'OpenGL → VirGL (virpipe) → GPU' ;;
        llvmpipe|softpipe) printf 'OpenGL → %s → CPU' "$1" ;;
        '') gpu_msg '未指定' 'Not specified' ;;
        *) printf '%s' "$1" ;;
    esac
}
gpu_vk_label() {
    if [[ -f "$1" ]]; then
        if gpu_manifest_matches "$1" turnip; then printf 'Vulkan → Turnip → GPU'; return; fi
        if gpu_manifest_matches "$1" lavapipe; then printf 'Vulkan → Lavapipe → CPU'; return; fi
    fi
    case "$1" in
        *freedreno*) printf 'Vulkan → Turnip → GPU' ;;
        *lvp*) printf 'Vulkan → Lavapipe → CPU' ;;
        '') gpu_msg '未指定' 'Not specified' ;;
        *) printf '%s' "$1" ;;
    esac
}

gpu_read_saved() {
    local line key value
    GPU_LOADER='' GPU_GALLIUM='' GPU_SOFTWARE='' GPU_ICD='' GPU_OLD_ICD=''
    GPU_FD_FORCE_KGSL='' GPU_ZINK_DRI3='' GPU_PRESENT_FENCE='' GPU_VA_BO_SYNC=''
    [[ ! -e "$GPU_ENV_FILE" || -r "$GPU_ENV_FILE" ]] || return 1
    [[ -r "$GPU_ENV_FILE" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        if [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Z0-9_]+)[[:space:]]*=[[:space:]]*(.*)$ ]]; then
            key="${BASH_REMATCH[2]}" value="${BASH_REMATCH[3]}"
            value="${value%"${value##*[![:space:]]}"}"
            value="${value#\"}"; value="${value%\"}"
            value="${value#\'}"; value="${value%\'}"
            case "$key" in
                MESA_LOADER_DRIVER_OVERRIDE) GPU_LOADER="$value" ;;
                GALLIUM_DRIVER) GPU_GALLIUM="$value" ;;
                LIBGL_ALWAYS_SOFTWARE) GPU_SOFTWARE="$value" ;;
                VK_DRIVER_FILES) GPU_ICD="$value" ;;
                VK_ICD_FILENAMES) GPU_OLD_ICD="$value" ;;
                FD_FORCE_KGSL) GPU_FD_FORCE_KGSL="$value" ;;
                MESA_VK_DEVICE_SELECT_FORCE_DEFAULT_DEVICE_DRI3) GPU_ZINK_DRI3="$value" ;;
                MESA_DRI3_DISABLE_PRESENT_WAIT_FENCE) GPU_PRESENT_FENCE="$value" ;;
                DMD_VA_BO_SYNC) GPU_VA_BO_SYNC="$value" ;;
            esac
        fi
    done < "$GPU_ENV_FILE"
}

gpu_option_label() {
    local value="$1"
    if [[ "$value" == 0 ]]; then
        gpu_msg '已开启 (=0)' 'Enabled (=0)'
    elif [[ -z "$value" ]]; then
        gpu_msg '默认（未设置）' 'Default (unset)'
    else
        printf '=%s' "$value"
    fi
}

gpu_status() {
    local scope="$1" api="$2" loader gallium software icd
    if [[ "$scope" == saved ]]; then
        gpu_read_saved || { gpu_msg '无法读取配置' 'Configuration unreadable'; return 1; }
        loader="$GPU_LOADER" gallium="$GPU_GALLIUM" software="$GPU_SOFTWARE" icd="${GPU_ICD:-$GPU_OLD_ICD}"
    else
        loader="${MESA_LOADER_DRIVER_OVERRIDE:-}" gallium="${GALLIUM_DRIVER:-}" software="${LIBGL_ALWAYS_SOFTWARE:-}" icd="${VK_DRIVER_FILES:-${VK_ICD_FILENAMES:-}}"
    fi
    if [[ "$api" == opengl ]]; then
        if [[ "$software" == true || "$software" == 1 ]]; then
            gpu_gl_label "${gallium:-llvmpipe}"
        else
            gpu_gl_label "${gallium:-$loader}"
        fi
    elif [[ "$api" == vulkan ]]; then
        gpu_vk_label "$icd"
    elif [[ "$api" == present-wait-fence ]]; then
        if [[ "$scope" == saved ]]; then
            gpu_option_label "$GPU_PRESENT_FENCE"
        else
            gpu_option_label "${MESA_DRI3_DISABLE_PRESENT_WAIT_FENCE:-}"
        fi
    elif [[ "$api" == va-bo-sync ]]; then
        if [[ "$scope" == saved ]]; then
            gpu_option_label "$GPU_VA_BO_SYNC"
        else
            gpu_option_label "${DMD_VA_BO_SYNC:-}"
        fi
    else
        return 2
    fi
}

gpu_print_summary() {
    local backend
    backend="$(gpu_display_backend)"
    gpu_read_saved || true
    printf 'OpenGL (%s): %s\n' "$(gpu_msg '当前' 'now')" "$(gpu_status current opengl)"
    printf 'OpenGL (%s): %s\n' "$(gpu_msg '下次启动' 'next')" "$(gpu_status saved opengl)"
    printf 'Vulkan (%s): %s\n' "$(gpu_msg '当前' 'now')" "$(gpu_status current vulkan)"
    printf 'Vulkan (%s): %s\n' "$(gpu_msg '下次启动' 'next')" "$(gpu_status saved vulkan)"
    if [[ "$backend" == zygone-wayland ]] || [[ -n "${GPU_PRESENT_FENCE:-}" || -n "${GPU_VA_BO_SYNC:-}" ]]; then
        printf 'MESA_DRI3_DISABLE_PRESENT_WAIT_FENCE (%s): %s\n' "$(gpu_msg '下次启动' 'next')" "$(gpu_status saved present-wait-fence)"
        printf 'DMD_VA_BO_SYNC (%s): %s\n' "$(gpu_msg '下次启动' 'next')" "$(gpu_status saved va-bo-sync)"
    fi
}

gpu_driver_file() {
    local name="$1" file
    if [[ -n "${DROIDSPACES_GPU_DRI_DIR:-}" ]]; then
        [[ -f "${DROIDSPACES_GPU_DRI_DIR%/}/$name" ]] && return 0
        return 1
    fi
    for file in /usr/lib/aarch64-linux-gnu/dri/$name /usr/lib64/dri/$name /usr/lib/dri/$name; do
        [[ -f "$file" ]] && return 0
    done
    return 1
}
gpu_manifest_matches() {
    local path="$1" mode="$2" driver
    case "$mode" in turnip) driver=freedreno ;; lavapipe) driver=lvp ;; *) return 1 ;; esac
    [[ "$path" == /* && -f "$path" && -r "$path" ]] || return 1
    # Colon separates paths in Vulkan and the remaining characters cannot be
    # represented safely in /etc/environment without shell-like expansion.
    [[ "$path" != *:* && "$path" != *$'\n'* && "$path" != *$'\r'* && "$path" != *'"'* && "$path" != *'\'* && "$path" != *'$'* && "$path" != *'`'* ]] || return 1
    if command -v python3 >/dev/null 2>&1; then
        python3 - "$path" "$driver" <<'PY'
import json, os, sys
try:
    with open(sys.argv[1], encoding='utf-8') as source:
        icd = json.load(source)['ICD']
    library = os.path.basename(icd['library_path'])
    arch = str(icd.get('library_arch', '64'))
    prefix = 'libvulkan_' + sys.argv[2] + '.so'
    ok = (library == prefix or library.startswith(prefix + '.')) and arch == '64'
except (OSError, ValueError, TypeError, KeyError, AttributeError):
    ok = False
sys.exit(0 if ok else 1)
PY
    elif command -v jq >/dev/null 2>&1; then
        jq -e --arg driver "$driver" '
            .ICD as $i | ($i.library_path | type == "string") and
            (($i.library_path | split("/") | last) | startswith("libvulkan_" + $driver + ".so")) and
            (($i.library_arch // "64" | tostring) == "64")
        ' "$path" >/dev/null 2>&1
    else
        printf '%s\n' "$(gpu_msg '需要 python3 或 jq 来检查 Vulkan 清单。' 'python3 or jq is required to validate Vulkan manifests.')" >&2
        return 1
    fi
}

gpu_find_manifests() {
    local mode="$1" directory file base group
    local -a directories=() bases=()
    local -A seen=()
    GPU_MANIFESTS=()
    # Follow the loader's XDG order, plus common build/install prefixes.
    bases+=("${XDG_CONFIG_HOME:-${HOME:-/nonexistent}/.config}")
    IFS=: read -r -a group <<< "${XDG_CONFIG_DIRS:-/etc/xdg}"
    bases+=("${group[@]}" /etc /usr/local/etc "${XDG_DATA_HOME:-${HOME:-/nonexistent}/.local/share}")
    IFS=: read -r -a group <<< "${XDG_DATA_DIRS:-/usr/local/share:/usr/share}"
    bases+=("${group[@]}" /usr/local/share /usr/share)
    for base in "${bases[@]}"; do
        [[ "$base" == /* ]] || continue
        directory="${base%/}/vulkan/icd.d"
        [[ -d "$directory" ]] || continue
        for file in "$directory"/*.json; do
            [[ -f "$file" ]] || continue
            file="$(readlink -f -- "$file")" || continue
            [[ -z "${seen[$file]:-}" ]] || continue
            seen["$file"]=1
            gpu_manifest_matches "$file" "$mode" && GPU_MANIFESTS+=("$file")
        done
    done
    return 0
}

gpu_draw_begin() {
    ds_ui_size
    if [[ -t 1 && "${TERM:-dumb}" != dumb ]]; then printf '\033[2J\033[H'; fi
}

gpu_line() {
    printf '  %s\n' "$(ds_ui_fit "$1" "$((DS_UI_COLUMNS - 3))")"
}

# read remains line-oriented for adb and software keyboards. A resize redraws
# the same page; the terminal's canonical input buffer is left intact.
gpu_read_choice() {
    local columns="$DS_UI_COLUMNS" rows="$DS_UI_ROWS" status
    printf '  %s: ' "$(gpu_msg '请选择' 'Select')"
    while :; do
        IFS= read -r -t 0.2 GPU_CHOICE; status=$?
        ((status != 0)) || return 0
        ((status > 128)) || return 1
        ds_ui_size
        if [[ "$columns:$rows" != "$DS_UI_COLUMNS:$DS_UI_ROWS" || "${GPU_RESIZED:-false}" == true ]]; then
            GPU_RESIZED=false
            return 2
        fi
    done
}

gpu_choose_manifest() {
    local mode="$1" choice path index page=0 capacity first last read_status
    GPU_SELECTED_ICD=''
    gpu_find_manifests "$mode"
    if ((${#GPU_MANIFESTS[@]} == 1)); then
        GPU_SELECTED_ICD="${GPU_MANIFESTS[0]}"
        return 0
    fi
    while :; do
        gpu_draw_begin
        gpu_line "$(gpu_msg '选择 Vulkan 清单' 'Select Vulkan manifest')"
        capacity=$((DS_UI_ROWS - 7)); ((capacity >= 1)) || capacity=1
        first=$((page * capacity)); last=$((first + capacity))
        for ((index=first; index<last && index<${#GPU_MANIFESTS[@]}; index++)); do
            gpu_line "[$((index + 1))] ${GPU_MANIFESTS[$index]}"
        done
        if ((${#GPU_MANIFESTS[@]} == 0)); then
            gpu_line "$(gpu_msg '标准目录中没有匹配清单。' 'No matching manifest in standard directories.')"
        fi
        gpu_line "$(gpu_msg '输入编号或 JSON 绝对路径。' 'Enter a number or an absolute JSON path.')"
        gpu_line "$(gpu_msg '[N/P] 翻页  [0] 返回' '[N/P] Page  [0] Back')"
        gpu_read_choice; read_status=$?
        ((read_status != 2)) || continue
        ((read_status == 0)) || return 1
        choice="$GPU_CHOICE"
        case "$choice" in
            0|q|Q|'') return 1 ;;
            n|N) ((last >= ${#GPU_MANIFESTS[@]})) || page=$((page + 1)); continue ;;
            p|P) ((page <= 0)) || page=$((page - 1)); continue ;;
        esac
        if [[ "$choice" =~ ^[0-9]+$ && ${#choice} -le 6 ]] && ((10#$choice > 0 && 10#$choice <= ${#GPU_MANIFESTS[@]})); then
            path="${GPU_MANIFESTS[$((10#$choice - 1))]}"
        else
            path="$choice"
        fi
        if ! gpu_manifest_matches "$path" "$mode"; then
            printf '%s\n' "$(gpu_msg '清单无效或驱动类型不匹配。' 'Invalid manifest or incorrect driver type.')" >&2
            return 1
        fi
        GPU_SELECTED_ICD="$(readlink -f -- "$path")" || return 1
        return 0
    done
}

gpu_can_write_directly() {
    ((EUID == 0)) || [[ -n "${DROIDSPACES_GPU_ENV_FILE:-}" && "$GPU_ENV_FILE" != /etc/environment ]]
}

gpu_save() (
    local api="$1" mode="$2" icd="${3:-}" temporary pattern backend
    backend="$(gpu_display_backend)"
    case "$api:$mode" in
        opengl:kgsl) gpu_driver_file kgsl_dri.so || return 1 ;;
        opengl:zink) gpu_driver_file zink_dri.so || return 1 ;;
        opengl:virpipe)
            gpu_driver_file virtio_gpu_dri.so || gpu_driver_file virgl_dri.so || gpu_driver_file swrast_dri.so || return 1
            ;;
        opengl:llvmpipe|opengl:softpipe) gpu_driver_file swrast_dri.so || return 1 ;;
        vulkan:turnip|vulkan:lavapipe) gpu_manifest_matches "$icd" "$mode" || return 1 ;;
        vulkan:auto) : ;;
        *) return 1 ;;
    esac
    [[ ! -L "$GPU_ENV_FILE" && ( ! -e "$GPU_ENV_FILE" || -f "$GPU_ENV_FILE" ) ]] || return 1
    ds_operation_begin gpu || return "$?"
    ds_operation_backup "$GPU_ENV_FILE" || return 1
    ds_operation_phase configuration || return 1
    cleanup() { [[ -z "${temporary:-}" ]] || rm -f -- "$temporary"; }
    temporary="$(mktemp "${GPU_ENV_FILE}.tmp.XXXXXXXX")" || return 1
    if [[ -f "$GPU_ENV_FILE" ]]; then
        if ! cp -p -- "$GPU_ENV_FILE" "$temporary" || ! cp -p -- "$GPU_ENV_FILE" "${GPU_ENV_FILE}.droidspaces-gpu.bak"; then
            rm -f -- "$temporary"; return 1
        fi
    else
        chmod 0644 "$temporary" || { rm -f -- "$temporary"; return 1; }
    fi
    if [[ "$api" == opengl ]]; then
        pattern='MESA_LOADER_DRIVER_OVERRIDE|GALLIUM_DRIVER|LIBGL_ALWAYS_SOFTWARE|FD_FORCE_KGSL|MESA_VK_DEVICE_SELECT_FORCE_DEFAULT_DEVICE_DRI3'
    else
        pattern='VK_DRIVER_FILES|VK_ICD_FILENAMES'
    fi
    if [[ -f "$GPU_ENV_FILE" ]] && ! awk -v keys="$pattern" '
        $0 ~ "^[[:space:]]*(export[[:space:]]+)?(" keys ")[[:space:]]*=" { next }
        { print }
    ' "$GPU_ENV_FILE" > "$temporary"; then
        rm -f -- "$temporary"; return 1
    fi
    if ! {
        case "$api:$mode" in
            opengl:kgsl)
                if [[ "$backend" == zygone-wayland ]]; then
                    printf 'MESA_LOADER_DRIVER_OVERRIDE=kgsl\nFD_FORCE_KGSL=1\n'
                else
                    printf 'MESA_LOADER_DRIVER_OVERRIDE=kgsl\nGALLIUM_DRIVER=kgsl\nFD_FORCE_KGSL=1\n'
                fi
                ;;
            opengl:zink)
                if [[ "$backend" == zygone-wayland ]]; then
                    printf 'MESA_LOADER_DRIVER_OVERRIDE=zink\nGALLIUM_DRIVER=zink\nMESA_VK_DEVICE_SELECT_FORCE_DEFAULT_DEVICE_DRI3=1\n'
                else
                    printf 'MESA_LOADER_DRIVER_OVERRIDE=zink\nGALLIUM_DRIVER=zink\n'
                fi
                ;;
            opengl:virpipe) printf 'GALLIUM_DRIVER=virpipe\n' ;;
            opengl:llvmpipe|opengl:softpipe) printf 'LIBGL_ALWAYS_SOFTWARE=true\nGALLIUM_DRIVER=%s\n' "$mode" ;;
            vulkan:auto) : ;;
            vulkan:*) printf 'VK_DRIVER_FILES="%s"\n' "$icd" ;;
        esac
    } >> "$temporary"; then
        rm -f -- "$temporary"; return 1
    fi
    mv -f -- "$temporary" "$GPU_ENV_FILE" || { rm -f -- "$temporary"; return 1; }
    ds_operation_phase verify || return 1
    gpu_read_saved || return 1
    case "$api:$mode" in
        opengl:kgsl)
            if [[ "$backend" == zygone-wayland ]]; then
                [[ "$GPU_LOADER" == kgsl && -z "$GPU_GALLIUM" && -z "$GPU_SOFTWARE" && "$GPU_FD_FORCE_KGSL" == 1 && -z "$GPU_ZINK_DRI3" ]]
            else
                [[ "$GPU_LOADER" == kgsl && "$GPU_GALLIUM" == kgsl && -z "$GPU_SOFTWARE" && "$GPU_FD_FORCE_KGSL" == 1 && -z "$GPU_ZINK_DRI3" ]]
            fi
            ;;
        opengl:zink)
            if [[ "$backend" == zygone-wayland ]]; then
                [[ "$GPU_LOADER" == zink && "$GPU_GALLIUM" == zink && -z "$GPU_SOFTWARE" && -z "$GPU_FD_FORCE_KGSL" && "$GPU_ZINK_DRI3" == 1 ]]
            else
                [[ "$GPU_LOADER" == zink && "$GPU_GALLIUM" == zink && -z "$GPU_SOFTWARE" && -z "$GPU_FD_FORCE_KGSL" && -z "$GPU_ZINK_DRI3" ]]
            fi
            ;;
        opengl:virpipe)
            [[ -z "$GPU_LOADER" && "$GPU_GALLIUM" == virpipe && -z "$GPU_SOFTWARE" && -z "$GPU_FD_FORCE_KGSL" && -z "$GPU_ZINK_DRI3" ]]
            ;;
        opengl:llvmpipe|opengl:softpipe)
            [[ "$GPU_SOFTWARE" == true && "$GPU_GALLIUM" == "$mode" && -z "$GPU_LOADER" && -z "$GPU_FD_FORCE_KGSL" && -z "$GPU_ZINK_DRI3" ]]
            ;;
        vulkan:auto) [[ -z "$GPU_ICD" && -z "$GPU_OLD_ICD" ]] ;;
        vulkan:*) [[ "$GPU_ICD" == "$icd" && -z "$GPU_OLD_ICD" ]] ;;
    esac
)

gpu_save_option() (
    local option="$1" state="$2" key temporary
    case "$option" in
        present-wait-fence|MESA_DRI3_DISABLE_PRESENT_WAIT_FENCE) key=MESA_DRI3_DISABLE_PRESENT_WAIT_FENCE ;;
        va-bo-sync|DMD_VA_BO_SYNC) key=DMD_VA_BO_SYNC ;;
        *) return 1 ;;
    esac
    case "$state" in
        on|off) ;;
        *) return 1 ;;
    esac
    [[ ! -L "$GPU_ENV_FILE" && ( ! -e "$GPU_ENV_FILE" || -f "$GPU_ENV_FILE" ) ]] || return 1
    ds_operation_begin gpu || return "$?"
    ds_operation_backup "$GPU_ENV_FILE" || return 1
    ds_operation_phase configuration || return 1
    cleanup() { [[ -z "${temporary:-}" ]] || rm -f -- "$temporary"; }
    temporary="$(mktemp "${GPU_ENV_FILE}.tmp.XXXXXXXX")" || return 1
    if [[ -f "$GPU_ENV_FILE" ]]; then
        if ! cp -p -- "$GPU_ENV_FILE" "$temporary" || ! cp -p -- "$GPU_ENV_FILE" "${GPU_ENV_FILE}.droidspaces-gpu.bak"; then
            rm -f -- "$temporary"; return 1
        fi
    else
        chmod 0644 "$temporary" || { rm -f -- "$temporary"; return 1; }
    fi
    if [[ -f "$GPU_ENV_FILE" ]] && ! awk -v key="$key" '
        $0 ~ "^[[:space:]]*(export[[:space:]]+)?" key "[[:space:]]*=" { next }
        { print }
    ' "$GPU_ENV_FILE" > "$temporary"; then
        rm -f -- "$temporary"; return 1
    fi
    if [[ "$state" == on ]]; then
        if ! printf '%s=0\n' "$key" >> "$temporary"; then
            rm -f -- "$temporary"; return 1
        fi
    fi
    mv -f -- "$temporary" "$GPU_ENV_FILE" || { rm -f -- "$temporary"; return 1; }
    ds_operation_phase verify || return 1
    gpu_read_saved || return 1
    case "$key:$state" in
        MESA_DRI3_DISABLE_PRESENT_WAIT_FENCE:on) [[ "$GPU_PRESENT_FENCE" == 0 ]] ;;
        MESA_DRI3_DISABLE_PRESENT_WAIT_FENCE:off) [[ -z "$GPU_PRESENT_FENCE" ]] ;;
        DMD_VA_BO_SYNC:on) [[ "$GPU_VA_BO_SYNC" == 0 ]] ;;
        DMD_VA_BO_SYNC:off) [[ -z "$GPU_VA_BO_SYNC" ]] ;;
    esac
)

gpu_option() {
    local number="$1" label="$2" description="$3" color="$GPU_YELLOW"
    [[ "$label" != "$GPU_CURRENT" ]] || color="$GPU_GREEN"
    printf '  %b%s%b\n' "$color" "$(ds_ui_fit "[$number] $label" "$((DS_UI_COLUMNS - 3))")" "$GPU_RESET"
    # Short screens keep actions and the prompt visible. Details remain on the
    # normal 24-row layout, with every line clipped by terminal cell width.
    if ((DS_UI_ROWS >= 20)); then gpu_line "  $description"; fi
}

gpu_apply_hint() {
    if [[ "$(gpu_display_backend)" == zygone-wayland ]]; then
        gpu_msg '重启 desktop-session.service 或重启容器生效' 'Restart desktop-session.service or container to apply'
    else
        gpu_msg '保存后需重启容器' 'Restart container after saving'
    fi
}

gpu_draw_menu() {
    local page="$1" GPU_CURRENT backend
    backend="$(gpu_display_backend)"
    gpu_draw_begin
    gpu_line "DROIDSPACES / $(gpu_msg '渲染路径' 'Rendering paths')${page:+ / $page}"
    if [[ -z "$page" ]]; then
        gpu_line "OpenGL $(gpu_msg '当前' 'now'): $(gpu_status current opengl)"
        gpu_line "OpenGL $(gpu_msg '下次启动' 'next'): $(gpu_status saved opengl)"
        gpu_line "Vulkan $(gpu_msg '当前' 'now'): $(gpu_status current vulkan)"
        gpu_line "Vulkan $(gpu_msg '下次启动' 'next'): $(gpu_status saved vulkan)"
        if [[ "$backend" == zygone-wayland ]]; then
            gpu_line "$(gpu_msg '后端' 'Backend'): zygone-wayland"
        fi
        gpu_line '[1] OpenGL'
        gpu_line '[2] Vulkan'
        gpu_line "[3] $(gpu_msg 'Zygone Mesa 兼容选项' 'Zygone Mesa compatibility options')"
    elif [[ "$page" == opengl ]]; then
        gpu_line "$(gpu_msg '当前' 'Now'): $(gpu_status current opengl)"
        gpu_line "$(gpu_msg '下次启动' 'Next'): $(gpu_status saved opengl)"
        GPU_CURRENT="$(gpu_status current opengl)"
        gpu_option 1 "$(gpu_gl_label kgsl)" "$(gpu_msg 'Freedreno 通过 KGSL 访问 GPU。' 'Freedreno accesses the GPU through KGSL.')"
        gpu_option 2 "$(gpu_gl_label zink)" "$(gpu_msg '使用已选择的 Vulkan 驱动。' 'Uses the selected Vulkan driver.')"
        gpu_option 3 "$(gpu_gl_label llvmpipe)" "$(gpu_msg 'CPU 软件渲染，用于排查问题。' 'CPU software rendering for troubleshooting.')"
        gpu_option 4 "$(gpu_gl_label softpipe)" "$(gpu_msg 'CPU 参考渲染，用于调试。' 'CPU reference renderer for debugging.')"
        gpu_option 5 "$(gpu_gl_label virpipe)" "$(gpu_msg '通过宿主机 VirGL 服务加速（适合 Mali 或无定制 Mesa）。' 'Accelerates via host VirGL server (Mali or stock Mesa).')"
    elif [[ "$page" == vulkan ]]; then
        gpu_line "$(gpu_msg '当前' 'Now'): $(gpu_status current vulkan)"
        gpu_line "$(gpu_msg '下次启动' 'Next'): $(gpu_status saved vulkan)"
        GPU_CURRENT="$(gpu_status current vulkan)"
        gpu_option 5 "$(gpu_vk_label freedreno)" "$(gpu_msg 'Turnip：通过 Vulkan 访问 Adreno GPU。' 'Turnip accesses Adreno GPUs through Vulkan.')"
        gpu_option 6 "$(gpu_vk_label lvp)" "$(gpu_msg 'Lavapipe：CPU 软件渲染。' 'Lavapipe renders Vulkan on the CPU.')"
        gpu_option 7 "$(gpu_msg '自动发现驱动' 'Automatic driver discovery')" "$(gpu_msg '清除本配置中的 Vulkan 驱动指定。' 'Clears Vulkan overrides in this configuration.')"
    else
        gpu_read_saved || true
        gpu_line "MESA_DRI3_DISABLE_PRESENT_WAIT_FENCE: $(gpu_option_label "$GPU_PRESENT_FENCE")"
        gpu_line "DMD_VA_BO_SYNC: $(gpu_option_label "$GPU_VA_BO_SYNC")"
        GPU_CURRENT=''
        gpu_option 1 "$(gpu_msg '切换 MESA_DRI3_DISABLE_PRESENT_WAIT_FENCE=0' 'Toggle MESA_DRI3_DISABLE_PRESENT_WAIT_FENCE=0')" \
            "$(gpu_msg '等待 GPU 完成提交，改善 KWin/Firefox 偶现旧帧。' 'Waits for GPU work before present; fixes stale frames in KWin/Firefox.')"
        gpu_option 2 "$(gpu_msg '切换 DMD_VA_BO_SYNC=0' 'Toggle DMD_VA_BO_SYNC=0')" \
            "$(gpu_msg '关闭缓冲同步以改善 KWin 半帧率；可能影响 VA-API 视频桥接。' 'Disables BO sync to fix KWin half-FPS; may affect VA-API video bridge.')"
    fi
    gpu_line "$(gpu_msg '[0] 返回' '[0] Back')  ·  $(gpu_apply_hint)"
}

gpu_menu() {
    local api choice mode status icd read_status page="${1:-}" opt_name opt_state
    GPU_RESIZED=false
    trap 'GPU_RESIZED=true' WINCH
    while :; do
        gpu_draw_menu "$page"
        gpu_read_choice; read_status=$?
        ((read_status != 2)) || continue
        ((read_status == 0)) || break
        choice="$GPU_CHOICE"
        if [[ "$choice" == 0 || "${choice,,}" == q ]]; then
            [[ -n "$page" ]] || break
            page=''; continue
        fi
        if [[ -z "$page" ]]; then
            case "$choice" in 1) page=opengl ;; 2) page=vulkan ;; 3) page=options ;; esac
            continue
        fi
        if [[ "$page" == options ]]; then
            gpu_read_saved || true
            case "$choice" in
                1)
                    opt_name=present-wait-fence
                    if [[ "$GPU_PRESENT_FENCE" == 0 ]]; then opt_state=off; else opt_state=on; fi
                    ;;
                2)
                    opt_name=va-bo-sync
                    if [[ "$GPU_VA_BO_SYNC" == 0 ]]; then opt_state=off; else opt_state=on; fi
                    ;;
                *) continue ;;
            esac
            if gpu_can_write_directly; then
                gpu_save_option "$opt_name" "$opt_state"; status=$?
            elif command -v sudo >/dev/null 2>&1; then
                sudo -- env \
                    "DROIDSPACES_GPU_ENV_FILE=$GPU_ENV_FILE" \
                    "DROIDSPACES_DESKTOP_CONFIG=$GPU_DESKTOP_CONFIG" \
                    "DROIDSPACES_DISPLAY_BACKEND=${DROIDSPACES_DISPLAY_BACKEND:-}" \
                    bash "$GPU_SCRIPT" --set-option "$opt_name" "$opt_state"; status=$?
            else
                status=1
            fi
            if ((status == 0)); then
                gpu_line "$(gpu_msg '配置已保存。' 'Saved.') $(gpu_apply_hint)"
            else
                gpu_line "$(gpu_msg '保存失败：请检查权限和配置。' 'Save failed: check access and configuration.')"
            fi
            printf '  %s' "$(gpu_msg '按 Enter 继续...' 'Press Enter to continue...')"
            IFS= read -r choice || break
            continue
        fi
        case "$page:$choice" in
            opengl:1) api=opengl; mode=kgsl ;; opengl:2) api=opengl; mode=zink ;;
            opengl:3) api=opengl; mode=llvmpipe ;; opengl:4) api=opengl; mode=softpipe ;;
            opengl:5) api=opengl; mode=virpipe ;;
            vulkan:5) api=vulkan; mode=turnip ;; vulkan:6) api=vulkan; mode=lavapipe ;; vulkan:7) api=vulkan; mode=auto ;;
            *) continue ;;
        esac
        icd=''
        if [[ "$api" == vulkan && "$mode" != auto ]]; then
            gpu_choose_manifest "$mode" || continue
            icd="$GPU_SELECTED_ICD"
        fi
        if gpu_can_write_directly; then
            gpu_save "$api" "$mode" "$icd"; status=$?
        elif command -v sudo >/dev/null 2>&1; then
            sudo -- env \
                "DROIDSPACES_GPU_ENV_FILE=$GPU_ENV_FILE" \
                "DROIDSPACES_DESKTOP_CONFIG=$GPU_DESKTOP_CONFIG" \
                "DROIDSPACES_DISPLAY_BACKEND=${DROIDSPACES_DISPLAY_BACKEND:-}" \
                bash "$GPU_SCRIPT" --set "$api" "$mode" "$icd"; status=$?
        else
            status=1
        fi
        if ((status == 0)); then
            gpu_line "$(gpu_msg '配置已保存。' 'Saved.') $(gpu_apply_hint)"
        else
            gpu_line "$(gpu_msg '保存失败：请检查权限、驱动和配置。' 'Save failed: check access, driver and configuration.')"
        fi
        printf '  %s' "$(gpu_msg '按 Enter 继续...' 'Press Enter to continue...')"
        IFS= read -r choice || break
    done
    trap - WINCH
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    case "${1:-}" in
        --status)
            if (($# == 1)); then
                gpu_print_summary
            elif (($# == 3)) && [[ "$2" == current || "$2" == saved ]]; then
                gpu_status "$2" "$3"
            else
                exit 2
            fi
            ;;
        --set)
            [[ $# == 3 || $# == 4 ]] && gpu_can_write_directly || exit 2
            gpu_save "$2" "$3" "${4:-}" ;;
        --set-option)
            [[ $# == 3 ]] && gpu_can_write_directly || exit 2
            gpu_save_option "$2" "$3" ;;
        ""|opengl|vulkan|options) [[ $# -le 1 ]] || exit 2; gpu_menu "${1:-}" ;;
        *) printf '%s\n' 'Usage: droidspaces-gpu [opengl|vulkan|options] | --status [current|saved opengl|vulkan|present-wait-fence|va-bo-sync] | --set opengl|vulkan MODE [ICD_JSON] | --set-option OPTION on|off' >&2; exit 2 ;;
    esac
fi
