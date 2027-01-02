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
if [[ -f "${DROIDSPACES_GPU_LIB_DIR:-$DS_OPERATION_LIB_DIR}/gpu-common.sh" ]]; then
    # shellcheck source=lib/gpu-common.sh
    source "${DROIDSPACES_GPU_LIB_DIR:-$DS_OPERATION_LIB_DIR}/gpu-common.sh"
fi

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
        if gpu_manifest_matches "$1" panfrost_kbase; then printf 'Vulkan → PanVK (Kbase) → GPU'; return; fi
        if gpu_manifest_matches "$1" panfrost; then printf 'Vulkan → PanVK → GPU'; return; fi
        if gpu_manifest_matches "$1" lavapipe; then printf 'Vulkan → Lavapipe → CPU'; return; fi
    fi
    case "$1" in
        *freedreno*) printf 'Vulkan → Turnip → GPU' ;;
        *panfrost_kbase*|*kbase*) printf 'Vulkan → PanVK (Kbase) → GPU' ;;
        *panfrost*|*panvk*) printf 'Vulkan → PanVK → GPU' ;;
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
    if declare -F gpu_cfg_policy_file >/dev/null 2>&1; then
        local pf sf
        pf="$(gpu_cfg_policy_file)"
        sf="$(gpu_cfg_selected_file)"
        if [[ -e "$pf" || -L "$pf" || -e "$sf" || -L "$sf" ]]; then
            gpu_print_profile_brief
        fi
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
    local path="$1" mode="$2"
    local -a drivers=()
    case "$mode" in
        turnip) drivers=(freedreno) ;;
        lavapipe) drivers=(lvp) ;;
        panfrost) drivers=(panfrost panvk panfrost_kbase) ;;
        panfrost_kbase) drivers=(panfrost_kbase panvk_kbase) ;;
        panvk) drivers=(panvk panfrost panfrost_kbase) ;;
        *) return 1 ;;
    esac
    [[ "$path" == /* && -f "$path" && -r "$path" ]] || return 1
    # Colon separates paths in Vulkan and the remaining characters cannot be
    # represented safely in /etc/environment without shell-like expansion.
    [[ "$path" != *:* && "$path" != *$'\n'* && "$path" != *$'\r'* && "$path" != *'"'* && "$path" != *'\'* && "$path" != *'$'* && "$path" != *'`'* ]] || return 1
    if command -v python3 >/dev/null 2>&1; then
        python3 - "$path" "${drivers[@]}" <<'PY'
import json, os, sys
try:
    with open(sys.argv[1], encoding='utf-8') as source:
        icd = json.load(source)['ICD']
    library = os.path.basename(icd['library_path'])
    arch = str(icd.get('library_arch', '64'))
    ok = arch == '64' and any(
        library == f'libvulkan_{d}.so' or library.startswith(f'libvulkan_{d}.so.')
        for d in sys.argv[2:]
    )
except (OSError, ValueError, TypeError, KeyError, AttributeError):
    ok = False
sys.exit(0 if ok else 1)
PY
    elif command -v jq >/dev/null 2>&1; then
        local driver
        for driver in "${drivers[@]}"; do
            if jq -e --arg driver "$driver" '
                .ICD as $i | ($i.library_path | type == "string") and
                (($i.library_path | split("/") | last) | startswith("libvulkan_" + $driver + ".so")) and
                (($i.library_arch // "64" | tostring) == "64")
            ' "$path" >/dev/null 2>&1; then
                return 0
            fi
        done
        return 1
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

gpu_build_privileged_env() {
    local -n _gpu_priv_env="$1"
    _gpu_priv_env=()
    local var
    local -a allowlist=(
        DROIDSPACES_GPU_ENV_FILE
        DROIDSPACES_DESKTOP_CONFIG
        DROIDSPACES_DISPLAY_BACKEND
        DROIDSPACES_DESKTOP_USER
        DROIDSPACES_DESKTOP_SERVICE_FILE
        DROIDSPACES_GPU_INIT_SERVICE_FILE
        DROIDSPACES_GPU_LIB_DIR
        DROIDSPACES_GPU_DRI_DIR
        DROIDSPACES_GPU_POLICY_FILE
        DROIDSPACES_GPU_CONFIG_FILE
        DROIDSPACES_GPU_SELECTED_FILE
        DROIDSPACES_GPU_MANIFEST_DIR
        DROIDSPACES_GPU_RUNTIME_DIR
        DROIDSPACES_GPU_PREFIX_ROOT
        DROIDSPACES_GPU_DEV_ROOT
        DROIDSPACES_GPU_DEV_DIR
        DROIDSPACES_GPU_SYSFS_ROOT
        DROIDSPACES_GPU_ETC_DIR
        DROIDSPACES_GPU_STATE_DIR
        DROIDSPACES_GPU_INSTALL_MODE_FILE
        DROIDSPACES_GPU_INIT_BIN
        DROIDSPACES_GPU_INSTALL_MESA_BIN
        DROIDSPACES_GPU_PROBE_BIN
        DROIDSPACES_GPU_PROBE_USER
        DROIDSPACES_GPU_PROBE_TIMEOUT_SECS
        DROIDSPACES_GPU_CANDIDATE_TIMEOUT
        DROIDSPACES_GPU_GLOBAL_TIMEOUT
        DROIDSPACES_GPU_MAX_ATTEMPTS
        DROIDSPACES_GPU_LOCK_FILE
        DROIDSPACES_GPU_LOCK_WAIT_SECS
        DROIDSPACES_GPU_LOCK_TIMEOUT
        DROIDSPACES_GPU_ARCH
        DROIDSPACES_GPU_MODEL_HINT
        DROIDSPACES_GPU_OLD_MESA_CONF
        DROIDSPACES_GPU_MESA_COMPAT_PKG
        DROIDSPACES_SYSTEM_ROOT
        DROIDSPACES_COMPONENT_STATE_DIR
        DROIDSPACES_OPERATION_DIR
        DS_UI_LANGUAGE
        LANG
        LC_ALL
        LC_MESSAGES
    )
    for var in "${allowlist[@]}"; do
        if [[ -n "${!var:-}" ]]; then
            _gpu_priv_env+=("${var}=${!var}")
        fi
    done
}

gpu_exec_privileged() {
    if ((EUID == 0)); then
        bash "$GPU_SCRIPT" "$@"
        return $?
    fi
    if ! command -v sudo >/dev/null 2>&1; then
        printf '%s\n' "$(gpu_msg \
            '错误：此操作需要 root 权限，但系统中未找到 sudo。请使用 root 权限重试。' \
            'Error: root privileges are required for this action, but sudo was not found. Please retry as root.')" >&2
        return 1
    fi
    local -a env_args=()
    gpu_build_privileged_env env_args
    if ((${#env_args[@]} > 0)); then
        sudo -- env "${env_args[@]}" bash "$GPU_SCRIPT" "$@"
    else
        sudo -- bash "$GPU_SCRIPT" "$@"
    fi
}

gpu_resolve_install_mesa_bin() {
    local dir="${GPU_SCRIPT%/*}" resolved=''
    if [[ -n "${DROIDSPACES_GPU_INSTALL_MESA_BIN:-}" ]]; then
        if [[ -f "$DROIDSPACES_GPU_INSTALL_MESA_BIN" ]]; then
            printf '%s' "$DROIDSPACES_GPU_INSTALL_MESA_BIN"
            return 0
        fi
        return 1
    fi
    if [[ -x "$dir/install-mesa.sh" ]]; then
        printf '%s' "$dir/install-mesa.sh"
    elif [[ -x /usr/local/sbin/install-mesa ]]; then
        printf '%s' /usr/local/sbin/install-mesa
    elif [[ -x /usr/local/bin/install-mesa ]]; then
        printf '%s' /usr/local/bin/install-mesa
    elif resolved="$(command -v install-mesa 2>/dev/null)" && [[ -n "$resolved" ]]; then
        printf '%s' "$resolved"
    elif [[ -f "$dir/install-mesa.sh" ]]; then
        printf '%s' "$dir/install-mesa.sh"
    else
        return 1
    fi
}

gpu_install_mesa_can_write_directly() {
    ((EUID == 0)) && return 0
    declare -F gpu_cfg_prefix_root >/dev/null 2>&1 || return 1
    local prefix_root manifest_dir
    prefix_root="$(gpu_cfg_prefix_root)"
    manifest_dir="$(gpu_cfg_manifest_dir)"
    prefix_root="${prefix_root%/}"
    manifest_dir="${manifest_dir%/}"
    [[ "$prefix_root" != /opt/droidspaces/gpu && "$manifest_dir" != /usr/share/droidspaces/gpu ]]
}

gpu_exec_install_mesa_privileged() {
    local install_bin=''
    install_bin="$(gpu_resolve_install_mesa_bin)" || {
        printf '%s\n' "$(gpu_msg \
            '错误：未找到 install-mesa 安装脚本，请确认已安装 Droidspaces TUI 工具包。' \
            'Error: install-mesa installer not found. Please ensure the Droidspaces TUI toolkit is installed.')" >&2
        return 1
    }
    local -a cmd=()
    if [[ -x "$install_bin" ]]; then
        cmd=("$install_bin" "$@")
    else
        cmd=(bash "$install_bin" "$@")
    fi
    if ((EUID == 0)); then
        "${cmd[@]}"
        return $?
    fi
    if ! command -v sudo >/dev/null 2>&1; then
        printf '%s\n' "$(gpu_msg \
            '错误：安装或更新驱动需要 root 权限，但系统中未找到 sudo。请使用 root 权限重试。' \
            'Error: root privileges are required to install or update drivers, but sudo was not found. Please retry as root.')" >&2
        return 1
    fi
    local -a env_args=()
    gpu_build_privileged_env env_args
    if ((${#env_args[@]} > 0)); then
        sudo -- env "${env_args[@]}" "${cmd[@]}"
    else
        sudo -- "${cmd[@]}"
    fi
}

gpu_run_install_mesa() {
    if gpu_install_mesa_can_write_directly; then
        local install_bin=''
        install_bin="$(gpu_resolve_install_mesa_bin)" || {
            printf '%s\n' "$(gpu_msg \
                '错误：未找到 install-mesa 安装脚本，请确认已安装 Droidspaces TUI 工具包。' \
                'Error: install-mesa installer not found. Please ensure the Droidspaces TUI toolkit is installed.')" >&2
            return 1
        }
        if [[ -x "$install_bin" ]]; then
            "$install_bin" "$@"
        else
            bash "$install_bin" "$@"
        fi
    else
        gpu_exec_install_mesa_privileged "$@"
    fi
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
            [[ "$GPU_SOFTWARE" == true && "$GPU_GALLIUM" == "$mode" && -z "$GPU_LOADER" && -z "$GPU_FD_FORCE_KGSL" && -z "$GPU_ZINK_DRI3" ]] || return 1
            ;;
        vulkan:auto) [[ -z "$GPU_ICD" && -z "$GPU_OLD_ICD" ]] || return 1 ;;
        vulkan:*) [[ "$GPU_ICD" == "$icd" && -z "$GPU_OLD_ICD" ]] || return 1 ;;
    esac
    if [[ "$backend" != zygone-wayland ]] && declare -F gpu_cfg_policy_file >/dev/null 2>&1; then
        local pf sf
        pf="$(gpu_cfg_policy_file)"
        sf="$(gpu_cfg_selected_file)"
        if [[ -e "$pf" || -L "$pf" || -e "$sf" || -L "$sf" ]]; then
            gpu_sync_universal_profile "$api" "$mode" "$icd" || return 1
        fi
    fi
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
        gpu_line "[4] $(gpu_msg '通用 GPU 驱动配置 (Mali/Adreno/自动选择)' 'Universal GPU profile (Mali/Adreno/auto-select)')"
    elif [[ "$page" == profile ]]; then
        gpu_line "$(gpu_msg '通用 GPU 配置（只读状态，不唤醒 GPU）' 'Universal GPU profile (read-only; no probe)')"
        if declare -F gpu_print_profile_brief >/dev/null 2>&1; then
            local brief_line
            while IFS= read -r brief_line; do
                [[ -z "$brief_line" ]] || gpu_line "$brief_line"
            done < <(gpu_print_profile_brief)
        fi
        GPU_CURRENT=''
        gpu_option 1 "$(gpu_msg '查看完整配置与驱动清单状态' 'Show full profile & manifest status')" "$(gpu_msg '只读检查策略、已选驱动和安装清单。' 'Read-only check of policy, selection, and manifests.')"
        gpu_option 2 "$(gpu_msg '手动切换 GPU 驱动配置' 'Manually select GPU driver profile')" "$(gpu_msg '锁定指定驱动，下次桌面会话生效。' 'Lock a specific driver; applies on next desktop session.')"
        gpu_option 3 "$(gpu_msg '切换为自动模式并重新探测' 'Switch to auto mode and re-detect')" "$(gpu_msg '执行一次有锁硬件探测，失败时保留上次配置。' 'Run one locked hardware probe; keeps previous on failure.')"
        gpu_option 4 "$(gpu_msg '恢复上一份 GPU 配置' 'Restore previous GPU configuration')" "$(gpu_msg '从 .prev 备份恢复策略与选择状态。' 'Restore policy and selected state from .prev backups.')"
        gpu_option 5 "$(gpu_msg '只读硬件与日志诊断' 'Read-only hardware & log diagnostics')" "$(gpu_msg '显示设备节点、用户组和最近一次初始化日志。' 'Show device nodes, groups, and last init log.')"
        gpu_option 6 "$(gpu_msg '独立安装 / 更新 GPU 驱动 (Adreno / Mali)' 'Install / update GPU drivers (Adreno / Mali)')" "$(gpu_msg '分别安装或更新 Adreno、Mali lfdevs 或 Mali Alhkxsj 隔离驱动。' 'Install or update Adreno, Mali lfdevs, or Mali Alhkxsj drivers.')"
    elif [[ "$page" == drivers ]]; then
        [[ -n "${GPU_INSTALL_SOURCE:-}" ]] || GPU_INSTALL_SOURCE="$(gpu_default_install_source)"
        gpu_line "$(gpu_msg '三驱动独立安装与更新（仅读取清单状态，不探测 GPU）' 'Independent three-driver install & update (read-only; no probe)')"
        gpu_line "$(gpu_msg '当前下载源' 'Download source'): $(gpu_install_source_label "$GPU_INSTALL_SOURCE") ($(gpu_install_source_flag "$GPU_INSTALL_SOURCE"))"
        GPU_CURRENT=''
        gpu_option 1 "Adreno (Turnip/KGSL) — $(gpu_driver_manifest_summary adreno)" \
            "$(gpu_msg '安装/更新高通 Adreno 隔离驱动 (install-mesa --install-adreno)。' 'Install/update Adreno driver (install-mesa --install-adreno).')"
        gpu_option 2 "Mali lfdevs (Kbase/Zink) — $(gpu_driver_manifest_summary mali-lfdevs)" \
            "$(gpu_msg '安装/更新 Mali lfdevs (install-mesa --install-mali mali-lfdevs)。' 'Install/update Mali lfdevs (install-mesa --install-mali mali-lfdevs).')"
        gpu_option 3 "Mali Alhkxsj (Kbase/Panfrost) — $(gpu_driver_manifest_summary mali-alhkxsj)" \
            "$(gpu_msg '安装/更新 Mali Alhkxsj (install-mesa --install-mali mali-alhkxsj)。' 'Install/update Mali Alhkxsj (install-mesa --install-mali mali-alhkxsj).')"
        gpu_option 4 "$(gpu_msg '切换默认下载源' 'Change default download source')" \
            "$(gpu_msg '切换 GitHub 官方源、gh-proxy.com 镜像或 CNB 国内镜像。' 'Switch source: GitHub Official, gh-proxy.com Mirror, or CNB Mirror.')"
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
    local api choice mode status icd read_status page="${1:-}" prev_page='' opt_name opt_state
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
            if [[ "$page" == drivers && -n "$prev_page" ]]; then
                page="$prev_page"
                prev_page=''
            else
                page=''
                prev_page=''
            fi
            continue
        fi
        if [[ -z "$page" ]]; then
            case "$choice" in 1) page=opengl ;; 2) page=vulkan ;; 3) page=options ;; 4) page=profile ;; esac
            continue
        fi
        if [[ "$page" == profile ]]; then
            case "$choice" in
                1) gpu_draw_begin; gpu_profile_status; printf '  %s' "$(gpu_msg '按 Enter 继续...' 'Press Enter to continue...')"; IFS= read -r choice || break ;;
                2) gpu_profile_choose_menu; printf '  %s' "$(gpu_msg '按 Enter 继续...' 'Press Enter to continue...')"; IFS= read -r choice || break ;;
                3) gpu_confirm_and_redetect || true; printf '  %s' "$(gpu_msg '按 Enter 继续...' 'Press Enter to continue...')"; IFS= read -r choice || break ;;
                4) gpu_profile_restore_previous_interactive || true; printf '  %s' "$(gpu_msg '按 Enter 继续...' 'Press Enter to continue...')"; IFS= read -r choice || break ;;
                5) gpu_draw_begin; gpu_profile_diagnose; printf '  %s' "$(gpu_msg '按 Enter 继续...' 'Press Enter to continue...')"; IFS= read -r choice || break ;;
                6) prev_page=profile; page=drivers ;;
            esac
            continue
        fi
        if [[ "$page" == drivers ]]; then
            case "$choice" in
                1) gpu_install_driver_interactive adreno || true; printf '  %s' "$(gpu_msg '按 Enter 继续...' 'Press Enter to continue...')"; IFS= read -r choice || break ;;
                2) gpu_install_driver_interactive mali-lfdevs || true; printf '  %s' "$(gpu_msg '按 Enter 继续...' 'Press Enter to continue...')"; IFS= read -r choice || break ;;
                3) gpu_install_driver_interactive mali-alhkxsj || true; printf '  %s' "$(gpu_msg '按 Enter 继续...' 'Press Enter to continue...')"; IFS= read -r choice || break ;;
                4) gpu_prompt_install_source || true ;;
            esac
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
            else
                gpu_exec_privileged --set-option "$opt_name" "$opt_state"; status=$?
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
        else
            gpu_exec_privileged --set "$api" "$mode" "$icd"; status=$?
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

gpu_require_common() {
    declare -F gpu_cfg_policy_file >/dev/null 2>&1 || {
        printf 'droidspaces-gpu: missing gpu-common.sh library\n' >&2
        return 1
    }
}

gpu_profile_can_write_directly() {
    ((EUID == 0)) && return 0
    local pf sf
    pf="$(gpu_cfg_policy_file)"
    sf="$(gpu_cfg_selected_file)"
    pf="${pf%/}"
    sf="${sf%/}"
    [[ "$pf" != /etc/droidspaces/gpu.conf && "$sf" != /var/lib/droidspaces-gpu/selected.conf ]]
}

gpu_resolve_init_bin() {
    local dir="${GPU_SCRIPT%/*}"
    if [[ -n "${DROIDSPACES_GPU_INIT_BIN:-}" && -x "$DROIDSPACES_GPU_INIT_BIN" ]]; then
        printf '%s' "$DROIDSPACES_GPU_INIT_BIN"
    elif [[ -x "$dir/droidspaces-gpu-init.sh" ]]; then
        printf '%s' "$dir/droidspaces-gpu-init.sh"
    elif [[ -x /usr/local/libexec/droidspaces/gpu-init ]]; then
        printf '%s' /usr/local/libexec/droidspaces/gpu-init
    else
        return 1
    fi
}

gpu_format_device_summary() {
    local family="$1" mali_dev="${2:-none}" drm_node="${3:-none}"
    [[ -n "$mali_dev" ]] || mali_dev=none
    [[ -n "$drm_node" ]] || drm_node=none
    if [[ "$mali_dev" != none && "$drm_node" != none ]]; then
        printf 'mali=%s, drm=%s' "$mali_dev" "$drm_node"
    elif [[ "$mali_dev" != none ]]; then
        printf 'mali=%s' "$mali_dev"
    elif [[ "$drm_node" != none ]]; then
        printf 'drm=%s' "$drm_node"
    elif [[ "$family" == mali-kbase ]]; then
        printf 'mali=none'
    else
        printf 'drm=none'
    fi
}

gpu_extract_prefix_provider_version() {
    local prefix_root path_list entry rel prov rest ver
    local -a entries=()
    GPU_RUNNING_PATH_PROVIDER=''
    GPU_RUNNING_PATH_VERSION=''
    prefix_root="$(gpu_cfg_prefix_root)"
    prefix_root="${prefix_root%/}"
    [[ -n "$prefix_root" && "$prefix_root" != / ]] || return 1
    for path_list in \
        "${ANLAND_GPU_LIB_DIRS:-}" \
        "${LD_LIBRARY_PATH:-}" \
        "${VK_DRIVER_FILES:-}" \
        "${VK_ICD_FILENAMES:-}" \
        "${LIBGL_DRIVERS_PATH:-}" \
        "${__EGL_VENDOR_LIBRARY_DIRS:-}" \
        "${GBM_BACKENDS_PATH:-}"; do
        [[ -n "$path_list" ]] || continue
        entries=()
        IFS=':' read -r -a entries <<< "$path_list"
        for entry in "${entries[@]}"; do
            [[ "$entry" == "${prefix_root}/"* ]] || continue
            rel="${entry#"${prefix_root}/"}"
            prov="${rel%%/*}"
            rest="${rel#*/}"
            if [[ "$rest" != "$rel" && -n "$rest" ]]; then
                ver="${rest%%/*}"
                if [[ -n "$prov" && -n "$ver" ]] && gpu_validate_driver_id "$prov" && gpu_validate_version "$ver"; then
                    GPU_RUNNING_PATH_PROVIDER="$prov"
                    GPU_RUNNING_PATH_VERSION="$ver"
                    return 0
                fi
            fi
        done
    done
    return 1
}

gpu_read_running_session() {
    declare -gA GPU_RUNNING=(
        [ACTIVE]=false
        [GPU_FAMILY]=''
        [PROVIDER]=''
        [RENDERER]=''
        [DRIVER_VERSION]=''
        [DRM_RENDER_NODE]=none
        [MALI_DEVICE]=none
        [MANIFEST_FILE]=''
    )
    local path_prov='' path_ver=''
    if gpu_extract_prefix_provider_version; then
        path_prov="$GPU_RUNNING_PATH_PROVIDER"
        path_ver="$GPU_RUNNING_PATH_VERSION"
    fi

    local has_env=false
    if [[ -n "${ANLAND_GPU_FAMILY:-}" || -n "${ANLAND_MALI_PROVIDER:-}" || \
          -n "${ANLAND_MALI_RENDERER:-}" || -n "${ANLAND_MALI_DEVICE:-}" || \
          -n "${PANVK_KBASE_DEVICE:-}" || -n "${ANLAND_ADRENO_RENDERER:-}" || \
          -n "${ANLAND_SOFTWARE_RENDERER:-}" || -n "${ANLAND_DRM_DEVICE:-}" || \
          -n "${ANLAND_GPU_MANIFEST_FILE:-}" || -n "${ANLAND_GPU_LIB_DIRS:-}" || \
          -n "${VK_DRIVER_FILES:-}" || -n "${VK_ICD_FILENAMES:-}" || \
          -n "${LIBGL_DRIVERS_PATH:-}" || -n "${__EGL_VENDOR_LIBRARY_DIRS:-}" || \
          -n "${GBM_BACKENDS_PATH:-}" || -n "${GALLIUM_DRIVER:-}" || \
          -n "${MESA_LOADER_DRIVER_OVERRIDE:-}" || \
          "${LIBGL_ALWAYS_SOFTWARE:-}" == 1 || "${LIBGL_ALWAYS_SOFTWARE:-}" == true || \
          -n "$path_prov" ]]; then
        has_env=true
    fi
    [[ "$has_env" == true ]] || return 0

    local family="${ANLAND_GPU_FAMILY:-}" provider='' renderer='' version=''
    local drm_node="${ANLAND_DRM_DEVICE:-none}" mali_dev="${ANLAND_MALI_DEVICE:-${PANVK_KBASE_DEVICE:-none}}"
    local manifest_file="${ANLAND_GPU_MANIFEST_FILE:-}"
    local vk_icd="${VK_DRIVER_FILES:-${VK_ICD_FILENAMES:-}}" gl_drv="${GALLIUM_DRIVER:-${MESA_LOADER_DRIVER_OVERRIDE:-}}"
    local mf_family='' mf_provider='' mf_version='' mf_renderer=''
    if [[ -n "$manifest_file" && -f "$manifest_file" && ! -L "$manifest_file" && -r "$manifest_file" ]] && gpu_read_manifest "$manifest_file"; then
        mf_family="${GPU_MANIFEST[GPU_FAMILY]:-}"
        mf_provider="${GPU_MANIFEST[DRIVER_ID]:-${GPU_MANIFEST[PROVIDER]:-}}"
        mf_version="${GPU_MANIFEST[DRIVER_VERSION]:-}"
        mf_renderer="${GPU_MANIFEST[RENDERERS]%%,*}"
    fi

    if [[ -z "$family" ]]; then
        if [[ -n "${ANLAND_MALI_PROVIDER:-}" || -n "${ANLAND_MALI_RENDERER:-}" || -n "${ANLAND_MALI_DEVICE:-}" || -n "${PANVK_KBASE_DEVICE:-}" ]]; then
            family=mali-kbase
        elif [[ -n "${ANLAND_ADRENO_RENDERER:-}" ]]; then
            family=adreno-kgsl
        elif [[ -n "${ANLAND_SOFTWARE_RENDERER:-}" || "${LIBGL_ALWAYS_SOFTWARE:-}" == 1 || "${LIBGL_ALWAYS_SOFTWARE:-}" == true ]]; then
            family=software
        elif [[ "$path_prov" == adreno ]]; then
            family=adreno-kgsl
        elif [[ "$path_prov" == mali-* ]]; then
            family=mali-kbase
        elif [[ -n "$mf_family" ]]; then
            family="$mf_family"
        elif [[ "$gl_drv" == kgsl ]]; then
            family=adreno-kgsl
        elif [[ "$gl_drv" == panfrost ]]; then
            family=mali-kbase
        elif [[ "$gl_drv" == llvmpipe || "$gl_drv" == softpipe ]]; then
            family=software
        elif [[ "$vk_icd" == *freedreno* || "$vk_icd" == *turnip* ]]; then
            family=adreno-kgsl
        elif [[ "$vk_icd" == *panfrost* || "$vk_icd" == *panvk* || "$vk_icd" == *kbase* ]]; then
            family=mali-kbase
        elif [[ "$vk_icd" == *lvp* || "$vk_icd" == *lavapipe* ]]; then
            family=software
        elif [[ -n "${ANLAND_DRM_DEVICE:-}" ]]; then
            family=drm
        else
            return 0
        fi
    fi

    if [[ -n "${ANLAND_MALI_PROVIDER:-}" ]]; then
        case "${ANLAND_MALI_PROVIDER,,}" in
            lfdevs|mali-lfdevs) provider=mali-lfdevs ;;
            alhkxsj|mali-alhkxsj) provider=mali-alhkxsj ;;
            *) provider="$ANLAND_MALI_PROVIDER" ;;
        esac
    elif [[ -n "$path_prov" ]]; then
        provider="$path_prov"
    elif [[ -n "$mf_provider" && ( -z "$mf_family" || "$mf_family" == "$family" ) ]]; then
        provider="$mf_provider"
    else
        case "$family" in
            adreno-kgsl) provider=adreno ;;
            software) provider=software ;;
            drm) provider=drm ;;
            inherit) provider=inherit ;;
            mali-kbase)
                if [[ "$vk_icd" == *kbase* ]]; then
                    provider=mali-alhkxsj
                elif [[ "$vk_icd" == *panfrost* || "$vk_icd" == *panvk* ]]; then
                    provider=mali-lfdevs
                elif [[ -n "$manifest_file" ]]; then
                    local mf_base="${manifest_file##*/}"
                    [[ "$mf_base" == *.manifest ]] && provider="${mf_base%.manifest}"
                fi
                ;;
        esac
    fi
    [[ -n "$provider" ]] || provider=unknown

    case "$family" in
        mali-kbase) renderer="${ANLAND_MALI_RENDERER:-${gl_drv:-${mf_renderer:-unknown}}}" ;;
        adreno-kgsl) renderer="${ANLAND_ADRENO_RENDERER:-${gl_drv:-${mf_renderer:-unknown}}}" ;;
        software)
            if [[ -n "${ANLAND_SOFTWARE_RENDERER:-}" ]]; then
                renderer="$ANLAND_SOFTWARE_RENDERER"
            elif [[ -n "$gl_drv" ]]; then
                renderer="$gl_drv"
            elif [[ "${LIBGL_ALWAYS_SOFTWARE:-}" == 1 || "${LIBGL_ALWAYS_SOFTWARE:-}" == true ]]; then
                renderer=llvmpipe
            else
                renderer="${mf_renderer:-unknown}"
            fi
            ;;
        drm) renderer="${gl_drv:-mesa-drm}" ;;
        inherit) renderer=inherit ;;
        *) renderer="${gl_drv:-unknown}" ;;
    esac

    if [[ -n "$path_ver" && ( "$path_prov" == "$provider" || "$provider" == unknown ) ]]; then
        version="$path_ver"
    elif [[ "$family" == inherit ]]; then
        version=system
    elif [[ -n "$mf_version" && ( "$mf_provider" == "$provider" || -z "$mf_provider" ) ]]; then
        version="$mf_version"
    fi
    if [[ -z "$version" ]]; then
        if [[ "$family" == software || "$family" == drm ]]; then
            version=system
        else
            version=unknown
        fi
    fi

    GPU_RUNNING[ACTIVE]=true
    GPU_RUNNING[GPU_FAMILY]="$family"
    GPU_RUNNING[PROVIDER]="$provider"
    GPU_RUNNING[RENDERER]="$renderer"
    GPU_RUNNING[DRIVER_VERSION]="$version"
    GPU_RUNNING[DRM_RENDER_NODE]="${drm_node:-none}"
    GPU_RUNNING[MALI_DEVICE]="${mali_dev:-none}"
    GPU_RUNNING[MANIFEST_FILE]="$manifest_file"
}

gpu_read_next_boot_state() {
    declare -gA GPU_NEXT=(
        [KNOWN]=false
        [STATUS]=absent
        [MODE]=''
        [GPU_FAMILY]=''
        [PROVIDER]=''
        [RENDERER]=''
        [DRIVER_VERSION]=''
        [DRM_RENDER_NODE]=none
        [MALI_DEVICE]=none
    )
    local pf sf md has_policy=false has_selected=false
    pf="$(gpu_cfg_policy_file)"
    sf="$(gpu_cfg_selected_file)"
    md="$(gpu_cfg_manifest_dir)"

    if [[ -e "$pf" || -L "$pf" ]]; then
        if gpu_read_policy "$pf"; then
            has_policy=true
        else
            GPU_NEXT[STATUS]=corrupt
            return 1
        fi
    fi
    if [[ -e "$sf" || -L "$sf" ]]; then
        if gpu_read_selected "$sf"; then
            has_selected=true
        else
            GPU_NEXT[STATUS]=corrupt
            return 1
        fi
    fi

    local mode='' driver_id='' family='' renderer='' version='' drm_node='none' mali_dev='none'
    if [[ "$has_policy" == true && "${GPU_POLICY[MODE]}" == manual ]]; then
        mode=manual
        driver_id="${GPU_POLICY[DRIVER_ID]:-${GPU_POLICY[PROVIDER]:-}}"
        family="${GPU_POLICY[GPU_FAMILY]:-}"
        renderer="${GPU_POLICY[RENDERER]:-}"
        drm_node="${GPU_POLICY[DRM_RENDER_NODE]:-}"
        mali_dev="${GPU_POLICY[MALI_DEVICE]:-}"
        if [[ "$family" == inherit || "$driver_id" == inherit ]]; then
            family=inherit
            driver_id=inherit
            renderer=inherit
            version=system
            drm_node=none
            mali_dev=none
        else
            if [[ "$has_selected" == true && "${GPU_SELECTED[PROVIDER]}" == "$driver_id" ]]; then
                family="${family:-${GPU_SELECTED[GPU_FAMILY]:-}}"
                renderer="${renderer:-${GPU_SELECTED[RENDERER]:-}}"
                version="${GPU_SELECTED[DRIVER_VERSION]:-}"
                [[ -n "$drm_node" ]] || drm_node="${GPU_SELECTED[DRM_RENDER_NODE]:-none}"
                [[ -n "$mali_dev" && "$mali_dev" != none ]] || mali_dev="${GPU_SELECTED[MALI_DEVICE]:-none}"
            fi
            if [[ -n "$driver_id" && ( -z "$family" || -z "$renderer" || -z "$version" ) ]]; then
                if gpu_read_manifest "${md%/}/${driver_id}.manifest"; then
                    family="${family:-${GPU_MANIFEST[GPU_FAMILY]}}"
                    renderer="${renderer:-${GPU_MANIFEST[RENDERERS]%%,*}}"
                    version="${version:-${GPU_MANIFEST[DRIVER_VERSION]}}"
                fi
            fi
        fi
    elif [[ "$has_selected" == true ]]; then
        mode="${GPU_SELECTED[MODE]}"
        driver_id="${GPU_SELECTED[PROVIDER]}"
        family="${GPU_SELECTED[GPU_FAMILY]}"
        renderer="${GPU_SELECTED[RENDERER]}"
        version="${GPU_SELECTED[DRIVER_VERSION]}"
        drm_node="${GPU_SELECTED[DRM_RENDER_NODE]:-none}"
        mali_dev="${GPU_SELECTED[MALI_DEVICE]:-none}"
    else
        return 0
    fi

    GPU_NEXT[KNOWN]=true
    GPU_NEXT[STATUS]=ok
    GPU_NEXT[MODE]="$mode"
    GPU_NEXT[GPU_FAMILY]="${family:-unknown}"
    GPU_NEXT[PROVIDER]="${driver_id:-unknown}"
    GPU_NEXT[RENDERER]="${renderer:-unknown}"
    GPU_NEXT[DRIVER_VERSION]="${version:-unknown}"
    GPU_NEXT[DRM_RENDER_NODE]="${drm_node:-none}"
    GPU_NEXT[MALI_DEVICE]="${mali_dev:-none}"
}

gpu_session_restart_needed() {
    [[ "${GPU_RUNNING[ACTIVE]:-false}" == true && "${GPU_NEXT[KNOWN]:-false}" == true ]] || return 1
    local field r_val n_val
    for field in GPU_FAMILY PROVIDER RENDERER DRIVER_VERSION; do
        r_val="${GPU_RUNNING[$field]:-}"
        n_val="${GPU_NEXT[$field]:-}"
        if [[ -n "$r_val" && "$r_val" != unknown && -n "$n_val" && "$n_val" != unknown && "$r_val" != "$n_val" ]]; then
            return 0
        fi
    done
    local r_mali="${GPU_RUNNING[MALI_DEVICE]:-none}" n_mali="${GPU_NEXT[MALI_DEVICE]:-none}"
    local r_drm="${GPU_RUNNING[DRM_RENDER_NODE]:-none}" n_drm="${GPU_NEXT[DRM_RENDER_NODE]:-none}"
    [[ -n "$r_mali" ]] || r_mali=none
    [[ -n "$n_mali" ]] || n_mali=none
    [[ -n "$r_drm" ]] || r_drm=none
    [[ -n "$n_drm" ]] || n_drm=none
    [[ "$r_mali" != "$n_mali" || "$r_drm" != "$n_drm" ]]
}

gpu_print_profile_brief() {
    gpu_require_common || return 0
    local pf sf
    pf="$(gpu_cfg_policy_file)"
    sf="$(gpu_cfg_selected_file)"
    gpu_read_running_session
    gpu_read_next_boot_state || true

    if [[ "${GPU_RUNNING[ACTIVE]}" == true ]]; then
        printf '%s: %s (%s/%s, ver=%s, %s)\n' \
            "$(gpu_msg '当前会话运行中' 'Running session')" \
            "${GPU_RUNNING[PROVIDER]}" "${GPU_RUNNING[GPU_FAMILY]}" \
            "${GPU_RUNNING[RENDERER]}" "${GPU_RUNNING[DRIVER_VERSION]}" \
            "$(gpu_format_device_summary "${GPU_RUNNING[GPU_FAMILY]}" "${GPU_RUNNING[MALI_DEVICE]}" "${GPU_RUNNING[DRM_RENDER_NODE]}")"
    else
        printf '%s: %s\n' \
            "$(gpu_msg '当前会话运行中' 'Running session')" \
            "$(gpu_msg '未设置 / 非桌面会话环境' 'Not set / outside desktop session')"
    fi

    if [[ -e "$pf" || -L "$pf" ]]; then
        if gpu_read_policy "$pf"; then
            printf 'GPU Policy: mode=%s' "${GPU_POLICY[MODE]}"
            [[ -z "${GPU_POLICY[DRIVER_ID]:-}" ]] || printf ' driver=%s' "${GPU_POLICY[DRIVER_ID]}"
            [[ -z "${GPU_POLICY[RENDERER]:-}" ]] || printf ' renderer=%s' "${GPU_POLICY[RENDERER]}"
            printf '\n'
        else
            printf 'GPU Policy: CORRUPT (%s)\n' "$pf"
        fi
    else
        printf 'GPU Policy: not configured (legacy/auto)\n'
    fi

    if [[ -e "$sf" || -L "$sf" ]]; then
        if gpu_read_selected "$sf"; then
            if [[ "${GPU_NEXT[KNOWN]}" == true && ( "${GPU_NEXT[PROVIDER]}" != "${GPU_SELECTED[PROVIDER]}" || "${GPU_NEXT[RENDERER]}" != "${GPU_SELECTED[RENDERER]}" ) ]]; then
                printf 'GPU Selected (%s): %s (%s/%s, ver=%s, %s)\n' \
                    "$(gpu_msg '下次启动生效' 'next boot effective')" \
                    "${GPU_NEXT[PROVIDER]}" "${GPU_NEXT[GPU_FAMILY]}" \
                    "${GPU_NEXT[RENDERER]}" "${GPU_NEXT[DRIVER_VERSION]}" \
                    "$(gpu_format_device_summary "${GPU_NEXT[GPU_FAMILY]}" "${GPU_NEXT[MALI_DEVICE]}" "${GPU_NEXT[DRM_RENDER_NODE]}")"
            else
                printf 'GPU Selected (%s): %s (%s/%s, ver=%s, %s)\n' \
                    "$(gpu_msg '下次启动' 'next boot')" \
                    "${GPU_SELECTED[PROVIDER]}" "${GPU_SELECTED[GPU_FAMILY]}" \
                    "${GPU_SELECTED[RENDERER]}" "${GPU_SELECTED[DRIVER_VERSION]}" \
                    "$(gpu_format_device_summary "${GPU_SELECTED[GPU_FAMILY]}" "${GPU_SELECTED[MALI_DEVICE]:-none}" "${GPU_SELECTED[DRM_RENDER_NODE]:-none}")"
            fi
        else
            printf 'GPU Selected (%s): CORRUPT (%s)\n' "$(gpu_msg '下次启动' 'next boot')" "$sf"
        fi
    elif [[ "${GPU_NEXT[KNOWN]}" == true ]]; then
        printf 'GPU Selected (%s): %s (%s/%s, ver=%s, %s)\n' \
            "$(gpu_msg '下次启动' 'next boot')" \
            "${GPU_NEXT[PROVIDER]}" "${GPU_NEXT[GPU_FAMILY]}" \
            "${GPU_NEXT[RENDERER]}" "${GPU_NEXT[DRIVER_VERSION]}" \
            "$(gpu_format_device_summary "${GPU_NEXT[GPU_FAMILY]}" "${GPU_NEXT[MALI_DEVICE]}" "${GPU_NEXT[DRM_RENDER_NODE]}")"
    else
        printf 'GPU Selected (%s): none\n' "$(gpu_msg '下次启动' 'next boot')"
    fi

    if gpu_session_restart_needed; then
        printf '%s\n' "$(gpu_msg \
            '提示：当前运行会话与下次启动驱动配置不一致，需重启桌面会话以生效。' \
            'Notice: Running session differs from next-boot driver; desktop session restart is required to apply.')"
    fi
}

gpu_profile_status() {
    gpu_require_common || return 1
    local pf sf md rd
    pf="$(gpu_cfg_policy_file)"
    sf="$(gpu_cfg_selected_file)"
    md="$(gpu_cfg_manifest_dir)"
    rd="$(gpu_cfg_runtime_dir)"
    gpu_read_running_session
    gpu_read_next_boot_state || true

    printf '=== %s ===\n' "$(gpu_msg '当前会话运行中 GPU 驱动' 'Running Session GPU Driver')"
    if [[ "${GPU_RUNNING[ACTIVE]}" == true ]]; then
        printf '  GPU_FAMILY=%s  PROVIDER=%s  RENDERER=%s  DRIVER_VERSION=%s  DRM_RENDER_NODE=%s  MALI_DEVICE=%s\n' \
            "${GPU_RUNNING[GPU_FAMILY]}" "${GPU_RUNNING[PROVIDER]}" \
            "${GPU_RUNNING[RENDERER]}" "${GPU_RUNNING[DRIVER_VERSION]}" \
            "${GPU_RUNNING[DRM_RENDER_NODE]}" "${GPU_RUNNING[MALI_DEVICE]}"
        [[ -z "${GPU_RUNNING[MANIFEST_FILE]:-}" ]] || printf '  MANIFEST=%s\n' "${GPU_RUNNING[MANIFEST_FILE]}"
    else
        printf '  STATUS=unset (%s)\n' "$(gpu_msg '未设置 / 非桌面会话环境' 'Not set / outside desktop session')"
    fi

    printf '\n=== %s ===\n' "$(gpu_msg 'GPU 策略文件' 'GPU Policy')"
    printf 'Path: %s\n' "$pf"
    if [[ -e "$pf" || -L "$pf" ]]; then
        if gpu_read_policy "$pf"; then
            printf '  MODE=%s\n' "${GPU_POLICY[MODE]}"
            [[ -z "${GPU_POLICY[DRIVER_ID]:-}" ]] || printf '  DRIVER_ID=%s\n' "${GPU_POLICY[DRIVER_ID]}"
            [[ -z "${GPU_POLICY[GPU_FAMILY]:-}" ]] || printf '  GPU_FAMILY=%s\n' "${GPU_POLICY[GPU_FAMILY]}"
            [[ -z "${GPU_POLICY[RENDERER]:-}" ]] || printf '  RENDERER=%s\n' "${GPU_POLICY[RENDERER]}"
            [[ -z "${GPU_POLICY[DRM_RENDER_NODE]:-}" ]] || printf '  DRM_RENDER_NODE=%s\n' "${GPU_POLICY[DRM_RENDER_NODE]}"
            [[ -z "${GPU_POLICY[MALI_DEVICE]:-}" ]] || printf '  MALI_DEVICE=%s\n' "${GPU_POLICY[MALI_DEVICE]}"
        else
            printf '  STATUS=CORRUPT (run sudo droidspaces-gpu --restore-previous or sudo droidspaces-gpu --redetect)\n'
        fi
    else
        printf '  STATUS=absent (auto mode default)\n'
    fi

    printf '\n=== %s ===\n' "$(gpu_msg '下次启动已选定驱动结果' 'Next-Boot Selected GPU Result')"
    printf 'Path: %s\n' "$sf"
    if [[ -e "$sf" || -L "$sf" ]]; then
        if gpu_read_selected "$sf"; then
            printf '  MODE=%s  GPU_FAMILY=%s  PROVIDER=%s  RENDERER=%s  DRIVER_VERSION=%s  DRM_RENDER_NODE=%s  MALI_DEVICE=%s\n' \
                "${GPU_SELECTED[MODE]}" "${GPU_SELECTED[GPU_FAMILY]}" "${GPU_SELECTED[PROVIDER]}" \
                "${GPU_SELECTED[RENDERER]}" "${GPU_SELECTED[DRIVER_VERSION]}" \
                "${GPU_SELECTED[DRM_RENDER_NODE]}" "${GPU_SELECTED[MALI_DEVICE]:-none}"
            if [[ "${GPU_NEXT[KNOWN]}" == true && ( "${GPU_NEXT[PROVIDER]}" != "${GPU_SELECTED[PROVIDER]}" || "${GPU_NEXT[RENDERER]}" != "${GPU_SELECTED[RENDERER]}" ) ]]; then
                printf '  EFFECTIVE_NEXT_BOOT: MODE=%s  GPU_FAMILY=%s  PROVIDER=%s  RENDERER=%s  DRIVER_VERSION=%s  DRM_RENDER_NODE=%s  MALI_DEVICE=%s\n' \
                    "${GPU_NEXT[MODE]}" "${GPU_NEXT[GPU_FAMILY]}" "${GPU_NEXT[PROVIDER]}" \
                    "${GPU_NEXT[RENDERER]}" "${GPU_NEXT[DRIVER_VERSION]}" \
                    "${GPU_NEXT[DRM_RENDER_NODE]}" "${GPU_NEXT[MALI_DEVICE]}"
            fi
        else
            printf '  STATUS=CORRUPT (run sudo droidspaces-gpu --redetect or sudo droidspaces-gpu --restore-previous)\n'
        fi
    elif [[ "${GPU_NEXT[KNOWN]}" == true ]]; then
        printf '  STATUS=absent (effective from manual policy: PROVIDER=%s GPU_FAMILY=%s RENDERER=%s DRIVER_VERSION=%s DRM_RENDER_NODE=%s MALI_DEVICE=%s)\n' \
            "${GPU_NEXT[PROVIDER]}" "${GPU_NEXT[GPU_FAMILY]}" "${GPU_NEXT[RENDERER]}" \
            "${GPU_NEXT[DRIVER_VERSION]}" "${GPU_NEXT[DRM_RENDER_NODE]}" "${GPU_NEXT[MALI_DEVICE]}"
    else
        printf '  STATUS=absent (not initialized yet)\n'
    fi

    if gpu_session_restart_needed; then
        printf '\n=== %s ===\n' "$(gpu_msg '桌面会话重启提示' 'Session Restart Notice')"
        printf '  %s\n' "$(gpu_msg \
            "当前运行会话 (${GPU_RUNNING[PROVIDER]}/${GPU_RUNNING[RENDERER]} ver=${GPU_RUNNING[DRIVER_VERSION]}) 与下次启动配置 (${GPU_NEXT[PROVIDER]}/${GPU_NEXT[RENDERER]} ver=${GPU_NEXT[DRIVER_VERSION]}) 不同，请重启桌面会话以应用新驱动。" \
            "Running session (${GPU_RUNNING[PROVIDER]}/${GPU_RUNNING[RENDERER]} ver=${GPU_RUNNING[DRIVER_VERSION]}) differs from next-boot saved driver (${GPU_NEXT[PROVIDER]}/${GPU_NEXT[RENDERER]} ver=${GPU_NEXT[DRIVER_VERSION]}); restart desktop session to apply the new driver.")"
    fi

    printf '\n=== %s ===\n' "$(gpu_msg '已安装驱动清单' 'Installed Driver Manifests')"
    printf 'Dir: %s\n' "$md"
    if [[ -d "$md" ]]; then
        local mf found=false
        shopt -s nullglob
        for mf in "$md"/*.manifest; do
            found=true
            if gpu_read_manifest "$mf"; then
                local notice=''
                if [[ "${GPU_MANIFEST[STATUS]}" != verified ]]; then
                    notice=" [NOTICE: ${GPU_MANIFEST[STATUS]} - runtime verification not yet confirmed on this device]"
                fi
                printf '  %s: family=%s version=%s renderers=%s prefix=%s status=%s%s\n' \
                    "${GPU_MANIFEST[DRIVER_ID]}" "${GPU_MANIFEST[GPU_FAMILY]}" \
                    "${GPU_MANIFEST[DRIVER_VERSION]}" "${GPU_MANIFEST[RENDERERS]}" \
                    "${GPU_MANIFEST[PREFIX]}" "${GPU_MANIFEST[STATUS]}" "$notice"
            else
                printf '  %s: INVALID MANIFEST\n' "${mf##*/}"
            fi
        done
        shopt -u nullglob
        [[ "$found" == true ]] || printf '  (none)\n'
    else
        printf '  (manifest directory missing)\n'
    fi

    if [[ -f "$rd/init.log" && -r "$rd/init.log" ]]; then
        printf '\n=== %s ===\n' "$(gpu_msg '最近初始化日志' 'Recent Init Log')"
        tail -n 10 "$rd/init.log"
    fi
}

gpu_profile_validate_device() {
    local family="$1" dev_root="$2"
    case "$family" in
        adreno-kgsl) gpu_dev_accessible_rw_for_probe "$dev_root" /dev/kgsl-3d0 ;;
        mali-kbase) gpu_first_mali_device_for_probe "$dev_root" >/dev/null ;;
        drm) gpu_first_drm_render_node_for_probe "$dev_root" >/dev/null ;;
        software) return 0 ;;
        *) return 1 ;;
    esac
}

gpu_ensure_software_manifest() {
    local custom_icd="${1:-}" md mf
    md="$(gpu_cfg_manifest_dir)"
    mf="${md%/}/software.manifest"
    if [[ -z "$custom_icd" && ( -e "$mf" || -L "$mf" ) ]]; then
        return 0
    fi
    local lib_dirs='' dri_dirs=''
    local icd_path="$custom_icd" icd_lib='' d cand content
    if [[ -n "${DROIDSPACES_GPU_DRI_DIR:-}" && -d "$DROIDSPACES_GPU_DRI_DIR" ]]; then
        dri_dirs="${DROIDSPACES_GPU_DRI_DIR%/}"
        [[ -d "${dri_dirs%/*}" ]] && lib_dirs="${dri_dirs%/*}"
    fi
    for d in /usr/lib/aarch64-linux-gnu /usr/lib64 /usr/lib; do
        [[ -d "$d" ]] && lib_dirs+="${lib_dirs:+:}$d"
        [[ -d "$d/dri" ]] && dri_dirs+="${dri_dirs:+:}$d/dri"
    done
    if [[ -z "$icd_path" ]]; then
        for cand in /usr/share/vulkan/icd.d/lvp_icd.aarch64.json /usr/share/vulkan/icd.d/lvp_icd.json; do
            [[ -f "$cand" ]] && { icd_path="$cand"; break; }
        done
    fi
    if [[ -n "$icd_path" ]] && command -v python3 >/dev/null 2>&1; then
        icd_lib="$(python3 - "$icd_path" "$lib_dirs" <<'PY' 2>/dev/null || true
import json, os, sys
icd_path, lib_dirs = sys.argv[1], sys.argv[2]
try:
    raw = json.load(open(icd_path, "r", encoding="utf-8"))["ICD"]["library_path"]
except Exception:
    sys.exit(1)
if not isinstance(raw, str) or not raw:
    sys.exit(1)
cand = ""
if raw.startswith("/"):
    cand = raw
elif "/" in raw:
    cand = os.path.join(os.path.dirname(icd_path), raw)
else:
    dirs = [d for d in lib_dirs.split(":") if d] + ["/usr/lib/aarch64-linux-gnu", "/usr/lib64", "/usr/lib"]
    for d in dirs:
        p = os.path.join(d, raw)
        if os.path.isfile(p) and os.access(p, os.R_OK):
            cand = p
            break
if cand and os.path.isfile(cand) and os.access(cand, os.R_OK):
    print(os.path.realpath(cand))
PY
)"
    fi
    if [[ -n "$icd_path" && ( -z "$icd_lib" || ! -f "$icd_lib" || ! -r "$icd_lib" ) ]]; then
        if [[ -n "$custom_icd" ]]; then
            return 1
        fi
        icd_path=''
        icd_lib=''
    fi
    mkdir -p -- "$md" || return 1
    content="SCHEMA=1"$'\n'"DRIVER_ID=software"$'\n'"GPU_FAMILY=software"$'\n'"PROVIDER=software"$'\n'
    content+="DRIVER_VERSION=system"$'\n'"ARCH=arm64"$'\n'"DISTRO=system"$'\n'
    content+="SOURCE_REPO=system"$'\n'"SOURCE_REF=system"$'\n'"SOURCE_SHA256=local"$'\n'
    content+="PREFIX=/usr"$'\n'"LIB_DIRS=${lib_dirs}"$'\n'"DRI_DIRS=${dri_dirs}"$'\n'
    content+="EGL_VENDOR_DIR="$'\n'"GBM_BACKENDS_PATH="$'\n'
    content+="ICD_PATH=${icd_path}"$'\n'"ICD_LIB_PATH=${icd_lib}"$'\n'
    content+="RENDERERS=llvmpipe,softpipe"$'\n'"CAPABILITIES=software,llvmpipe,softpipe"$'\n'"STATUS=verified"$'\n'
    gpu_backup_file "$mf" || true
    gpu_atomic_write "$mf" 0644 "$content"
}

gpu_sync_universal_profile() {
    local api="$1" mode="$2" icd="${3:-}"
    gpu_require_common || return 1
    gpu_profile_can_write_directly || return 1
    local md pf sf dev_root driver_id='' renderer='' drm_node='none' mali_dev='none'
    local need_probe=false init_bin='' sw_snap_dir='' sw_manifest=''
    local -a zink_candidates=()
    md="$(gpu_cfg_manifest_dir)"
    pf="$(gpu_cfg_policy_file)"
    sf="$(gpu_cfg_selected_file)"
    dev_root="$(gpu_cfg_dev_root)"
    sw_manifest="${md%/}/software.manifest"

    case "$api:$mode" in
        opengl:llvmpipe|opengl:softpipe)
            driver_id=software
            renderer="$mode"
            need_probe=true
            ;;
        vulkan:lavapipe)
            driver_id=software
            renderer=llvmpipe
            need_probe=true
            ;;
        opengl:kgsl)
            driver_id=adreno
            renderer=kgsl
            need_probe=true
            ;;
        opengl:zink)
            need_probe=true
            renderer=zink
            ;;
        vulkan:turnip)
            driver_id=adreno
            renderer=kgsl
            if [[ "${GPU_GALLIUM:-$GPU_LOADER}" == zink ]]; then
                renderer=zink
            fi
            need_probe=true
            ;;
        opengl:virpipe)
            gpu_acquire_lock 30 || return 75
            trap 'gpu_release_lock; trap - RETURN' RETURN
            gpu_commit_policy_and_selected manual inherit inherit inherit inherit system none none || return 1
            return 0
            ;;
        vulkan:auto)
            gpu_acquire_lock 30 || return 75
            trap 'gpu_release_lock; trap - RETURN' RETURN
            local snap_dir
            snap_dir="$(mktemp -d)" || return 1
            if ! gpu_snapshot_file "$pf" "$snap_dir" policy || ! gpu_snapshot_file "$sf" "$snap_dir" selected; then
                rm -rf -- "$snap_dir" 2>/dev/null || true
                return 1
            fi
            if ! gpu_backup_file "$pf" || ! gpu_backup_file "$sf" || \
               ! gpu_atomic_write "$pf" 0644 $'SCHEMA=1\nMODE=auto\n' || \
               ! rm -f -- "$sf"; then
                gpu_rollback_snapshot "$pf" "$snap_dir" policy || true
                gpu_rollback_snapshot "$sf" "$snap_dir" selected || true
                rm -rf -- "$snap_dir" 2>/dev/null || true
                return 1
            fi
            rm -rf -- "$snap_dir" 2>/dev/null || true
            return 0
            ;;
        *) return 1 ;;
    esac

    if [[ "$need_probe" == true ]]; then
        init_bin="$(gpu_resolve_init_bin)" || return 1
    fi

    gpu_acquire_lock 30 || return 75
    trap 'gpu_release_lock; trap - RETURN' RETURN

    if [[ "$api:$mode" == opengl:llvmpipe || "$api:$mode" == opengl:softpipe ]]; then
        sw_snap_dir="$(mktemp -d)" || return 1
        gpu_snapshot_file "$sw_manifest" "$sw_snap_dir" sw || { rm -rf -- "$sw_snap_dir" 2>/dev/null || true; return 1; }
        if ! gpu_ensure_software_manifest ""; then
            gpu_rollback_snapshot "$sw_manifest" "$sw_snap_dir" sw || true
            rm -rf -- "$sw_snap_dir" 2>/dev/null || true
            return 1
        fi
    elif [[ "$api:$mode" == vulkan:lavapipe ]]; then
        sw_snap_dir="$(mktemp -d)" || return 1
        gpu_snapshot_file "$sw_manifest" "$sw_snap_dir" sw || { rm -rf -- "$sw_snap_dir" 2>/dev/null || true; return 1; }
        if ! gpu_ensure_software_manifest "$icd"; then
            gpu_rollback_snapshot "$sw_manifest" "$sw_snap_dir" sw || true
            rm -rf -- "$sw_snap_dir" 2>/dev/null || true
            return 1
        fi
        if [[ -f "$sf" ]] && gpu_read_selected "$sf" && [[ "${GPU_SELECTED[GPU_FAMILY]}" == software ]]; then
            renderer="${GPU_SELECTED[RENDERER]}"
        fi
    fi

    if [[ "$need_probe" == true ]]; then
        if ! gpu_resolve_probe_user; then
            [[ -z "$sw_snap_dir" ]] || { gpu_rollback_snapshot "$sw_manifest" "$sw_snap_dir" sw || true; rm -rf -- "$sw_snap_dir" 2>/dev/null || true; }
            return 1
        fi
    fi

    if [[ "$api:$mode" == opengl:zink ]]; then
        local active_prov=''
        if [[ -f "$sf" ]] && gpu_read_selected "$sf"; then
            active_prov="${GPU_SELECTED[PROVIDER]}"
        elif [[ -f "$pf" ]] && gpu_read_policy "$pf"; then
            active_prov="${GPU_POLICY[DRIVER_ID]:-${GPU_POLICY[PROVIDER]:-}}"
        fi
        local -A seen_zc=()
        if [[ "$active_prov" == mali-alhkxsj || "$active_prov" == mali-lfdevs ]] && [[ -f "$md/${active_prov}.manifest" ]]; then
            if gpu_first_mali_device_for_probe "$dev_root" >/dev/null 2>&1; then
                zink_candidates+=("$active_prov")
                seen_zc["$active_prov"]=1
            fi
        elif [[ "$active_prov" == adreno ]] && [[ -f "$md/adreno.manifest" ]] && gpu_dev_accessible_rw_for_probe "$dev_root" /dev/kgsl-3d0; then
            zink_candidates+=(adreno)
            seen_zc["adreno"]=1
        fi
        if [[ -z "${seen_zc[adreno]+present}" ]] && [[ -f "$md/adreno.manifest" ]] && gpu_dev_accessible_rw_for_probe "$dev_root" /dev/kgsl-3d0; then
            zink_candidates+=(adreno)
            seen_zc["adreno"]=1
        fi
        if gpu_first_mali_device_for_probe "$dev_root" >/dev/null 2>&1; then
            local mc
            for mc in mali-alhkxsj mali-lfdevs; do
                if [[ -z "${seen_zc[$mc]+present}" && -f "$md/${mc}.manifest" ]]; then
                    zink_candidates+=("$mc")
                    seen_zc["$mc"]=1
                fi
            done
        fi
        ((${#zink_candidates[@]} > 0)) || return 1

        local cand passed=false cand_family cand_mali='none' cand_drm='none'
        for cand in "${zink_candidates[@]}"; do
            gpu_read_manifest "$md/${cand}.manifest" || continue
            gpu_manifest_supports_renderer "${GPU_MANIFEST[RENDERERS]}" zink || continue
            cand_family="${GPU_MANIFEST[GPU_FAMILY]}"
            cand_mali='none'
            cand_drm='none'
            if [[ "$cand_family" == mali-kbase ]]; then
                cand_mali="$(gpu_first_mali_device_for_probe "$dev_root" || true)"
                [[ -n "$cand_mali" ]] || continue
            elif [[ "$cand_family" == drm ]]; then
                cand_drm="$(gpu_first_drm_render_node_for_probe "$dev_root" || true)"
                [[ -n "$cand_drm" ]] || continue
            else
                gpu_profile_validate_device "$cand_family" "$dev_root" || continue
            fi
            if DROIDSPACES_GPU_LOCK_HELD=1 "$init_bin" --probe-candidate "$cand" zink "$cand_drm" "$md/${cand}.manifest" "$cand_mali"; then
                driver_id="$cand"
                mali_dev="$cand_mali"
                drm_node="$cand_drm"
                passed=true
                break
            fi
        done
        [[ "$passed" == true ]] || return 1
    else
        gpu_read_manifest "$md/${driver_id}.manifest" || {
            [[ -z "$sw_snap_dir" ]] || { gpu_rollback_snapshot "$sw_manifest" "$sw_snap_dir" sw || true; rm -rf -- "$sw_snap_dir" 2>/dev/null || true; }
            return 1
        }
        gpu_manifest_supports_renderer "${GPU_MANIFEST[RENDERERS]}" "$renderer" || {
            [[ -z "$sw_snap_dir" ]] || { gpu_rollback_snapshot "$sw_manifest" "$sw_snap_dir" sw || true; rm -rf -- "$sw_snap_dir" 2>/dev/null || true; }
            return 1
        }
        local chk_family="${GPU_MANIFEST[GPU_FAMILY]}"
        if [[ "$chk_family" == mali-kbase ]]; then
            mali_dev="$(gpu_first_mali_device_for_probe "$dev_root" || true)"
            if [[ -z "$mali_dev" ]]; then
                [[ -z "$sw_snap_dir" ]] || { gpu_rollback_snapshot "$sw_manifest" "$sw_snap_dir" sw || true; rm -rf -- "$sw_snap_dir" 2>/dev/null || true; }
                return 1
            fi
        elif [[ "$chk_family" == drm ]]; then
            drm_node="$(gpu_first_drm_render_node_for_probe "$dev_root" || true)"
            if [[ -z "$drm_node" ]]; then
                [[ -z "$sw_snap_dir" ]] || { gpu_rollback_snapshot "$sw_manifest" "$sw_snap_dir" sw || true; rm -rf -- "$sw_snap_dir" 2>/dev/null || true; }
                return 1
            fi
        else
            gpu_profile_validate_device "$chk_family" "$dev_root" || {
                [[ -z "$sw_snap_dir" ]] || { gpu_rollback_snapshot "$sw_manifest" "$sw_snap_dir" sw || true; rm -rf -- "$sw_snap_dir" 2>/dev/null || true; }
                return 1
            }
        fi
        if [[ "$need_probe" == true ]]; then
            if ! DROIDSPACES_GPU_LOCK_HELD=1 "$init_bin" --probe-candidate "$driver_id" "$renderer" "$drm_node" "$md/${driver_id}.manifest" "$mali_dev"; then
                [[ -z "$sw_snap_dir" ]] || { gpu_rollback_snapshot "$sw_manifest" "$sw_snap_dir" sw || true; rm -rf -- "$sw_snap_dir" 2>/dev/null || true; }
                return 1
            fi
        fi
    fi

    local family="${GPU_MANIFEST[GPU_FAMILY]}" version="${GPU_MANIFEST[DRIVER_VERSION]}"
    if ! gpu_commit_policy_and_selected manual "$driver_id" "$family" "$driver_id" "$renderer" "$version" "$drm_node" "$mali_dev"; then
        if [[ -n "$sw_snap_dir" ]]; then
            gpu_rollback_snapshot "$sw_manifest" "$sw_snap_dir" sw || true
            rm -rf -- "$sw_snap_dir" 2>/dev/null || true
        fi
        return 1
    fi
    [[ -z "$sw_snap_dir" ]] || rm -rf -- "$sw_snap_dir" 2>/dev/null || true
}

gpu_profile_set() {
    local driver_id="$1" renderer="${2:-}"
    gpu_require_common || return 1
    gpu_profile_can_write_directly || {
        printf 'droidspaces-gpu: root privileges required to update %s\n' "$(gpu_cfg_policy_file)" >&2
        return 1
    }
    gpu_validate_driver_id "$driver_id" || {
        printf 'droidspaces-gpu: invalid driver id: %s\n' "$driver_id" >&2
        return 2
    }

    local md mf dev_root init_bin
    md="$(gpu_cfg_manifest_dir)"
    mf="${md%/}/${driver_id}.manifest"
    dev_root="$(gpu_cfg_dev_root)"
    init_bin="$(gpu_resolve_init_bin)" || {
        printf 'droidspaces-gpu: gpu-init binary not found; refusing unprobed profile switch\n' >&2
        return 1
    }

    gpu_acquire_lock 30 || return 75
    trap 'gpu_release_lock; trap - RETURN' RETURN

    gpu_read_manifest "$mf" || {
        printf 'droidspaces-gpu: manifest missing or invalid: %s\n' "$mf" >&2
        return 1
    }
    local family="${GPU_MANIFEST[GPU_FAMILY]}"
    local version="${GPU_MANIFEST[DRIVER_VERSION]}"
    local prefix="${GPU_MANIFEST[PREFIX]}"
    local icd_path="${GPU_MANIFEST[ICD_PATH]:-}"
    local icd_lib="${GPU_MANIFEST[ICD_LIB_PATH]:-}"

    if [[ -z "$renderer" ]]; then
        renderer="${GPU_MANIFEST[RENDERERS]%%,*}"
    fi
    gpu_validate_renderer "$renderer" && gpu_manifest_supports_renderer "${GPU_MANIFEST[RENDERERS]}" "$renderer" || {
        printf 'droidspaces-gpu: renderer %s is not supported by %s (%s)\n' "$renderer" "$driver_id" "${GPU_MANIFEST[RENDERERS]}" >&2
        return 1
    }
    if [[ "$prefix" != /usr && ! -d "$prefix" ]]; then
        printf 'droidspaces-gpu: driver prefix directory missing: %s\n' "$prefix" >&2
        return 1
    fi
    if [[ -n "$icd_path" && -z "$icd_lib" ]]; then
        printf 'droidspaces-gpu: ICD manifest set without ICD_LIB_PATH: %s\n' "$icd_path" >&2
        return 1
    fi
    if [[ -z "$icd_path" && -n "$icd_lib" ]]; then
        printf 'droidspaces-gpu: ICD_LIB_PATH set without ICD_PATH: %s\n' "$icd_lib" >&2
        return 1
    fi
    if [[ -n "$icd_path" && ! -f "$icd_path" ]]; then
        printf 'droidspaces-gpu: ICD manifest missing: %s\n' "$icd_path" >&2
        return 1
    fi
    if [[ -n "$icd_lib" && ! -f "$icd_lib" ]]; then
        printf 'droidspaces-gpu: ICD library missing: %s\n' "$icd_lib" >&2
        return 1
    fi

    gpu_resolve_probe_user || {
        printf 'droidspaces-gpu: cannot resolve non-root desktop user for probe verification.\n' >&2
        return 1
    }

    local drm_node='none' mali_dev='none'
    if [[ "$family" == drm ]]; then
        drm_node="$(gpu_first_drm_render_node_for_probe "$dev_root" || true)"
        if [[ -z "$drm_node" ]]; then
            printf 'droidspaces-gpu: required DRM render node for %s is missing or inaccessible in %s\n' "$driver_id" "$dev_root" >&2
            return 1
        fi
    elif [[ "$family" == mali-kbase ]]; then
        mali_dev="$(gpu_first_mali_device_for_probe "$dev_root" || true)"
        if [[ -z "$mali_dev" ]]; then
            printf 'droidspaces-gpu: required Mali device node for %s is missing or inaccessible in %s\n' "$driver_id" "$dev_root" >&2
            return 1
        fi
    else
        gpu_profile_validate_device "$family" "$dev_root" || {
            printf 'droidspaces-gpu: required device node for %s (%s) is missing or inaccessible in %s\n' "$driver_id" "$family" "$dev_root" >&2
            return 1
        }
    fi

    if ! DROIDSPACES_GPU_LOCK_HELD=1 "$init_bin" --probe-candidate "$driver_id" "$renderer" "$drm_node" "$mf" "$mali_dev"; then
        printf 'droidspaces-gpu: candidate probe failed for %s (%s); existing configuration preserved untouched.\n' "$driver_id" "$renderer" >&2
        return 1
    fi

    if ! gpu_commit_policy_and_selected manual "$driver_id" "$family" "$driver_id" "$renderer" "$version" "$drm_node" "$mali_dev"; then
        printf 'droidspaces-gpu: failed to commit policy and selected state atomically; rolled back previous configuration.\n' >&2
        return 1
    fi
    printf '%s\n' "$(gpu_msg \
        "已锁定 GPU 配置为 ${driver_id} (${family}/${renderer})；将在下次启动桌面会话时生效（不会中断当前桌面）。" \
        "Locked GPU profile to ${driver_id} (${family}/${renderer}); will take effect on next desktop session (running desktop untouched).")"
}

gpu_profile_redetect() {
    gpu_require_common || return 1
    gpu_profile_can_write_directly || {
        printf 'droidspaces-gpu: root privileges required for --redetect\n' >&2
        return 1
    }
    local init_bin pf sf snap_dir
    init_bin="$(gpu_resolve_init_bin)" || {
        printf 'droidspaces-gpu: gpu-init binary not found\n' >&2
        return 1
    }
    pf="$(gpu_cfg_policy_file)"
    sf="$(gpu_cfg_selected_file)"

    gpu_acquire_lock 30 || return 75
    trap 'gpu_release_lock; trap - RETURN' RETURN

    snap_dir="$(mktemp -d)" || return 1
    if ! gpu_snapshot_file "$pf" "$snap_dir" policy || ! gpu_snapshot_file "$sf" "$snap_dir" selected; then
        rm -rf -- "$snap_dir" 2>/dev/null || true
        return 1
    fi

    local rc=0
    DROIDSPACES_GPU_LOCK_HELD=1 "$init_bin" --force-redetect --force-auto || rc=$?
    if ((rc != 0)); then
        gpu_rollback_snapshot "$sf" "$snap_dir" selected || true
        rm -rf -- "$snap_dir" 2>/dev/null || true
        printf '%s\n' "$(gpu_msg \
            '重新探测失败，已恢复上次可用 GPU 配置。' \
            'Re-detection failed; previous GPU configuration has been restored.')" >&2
        return "$rc"
    fi

    if ! gpu_backup_file "$pf" || ! gpu_atomic_write "$pf" 0644 $'SCHEMA=1\nMODE=auto\n'; then
        gpu_rollback_snapshot "$pf" "$snap_dir" policy || true
        gpu_rollback_snapshot "$sf" "$snap_dir" selected || true
        rm -rf -- "$snap_dir" 2>/dev/null || true
        printf '%s\n' "$(gpu_msg \
            '写入 auto 策略失败，已回滚恢复上次可用 GPU 配置。' \
            'Failed to write auto policy; previous GPU configuration has been restored.')" >&2
        return 1
    fi

    rm -rf -- "$snap_dir" 2>/dev/null || true
    printf '%s\n' "$(gpu_msg \
        'GPU 自动探测完成，已更新保存的配置；将在下次桌面会话生效。' \
        'GPU auto-detection completed; configuration updated for next desktop session.')"
}

_gpu_swap_file_with_prev() {
    local target="$1" snap_dir="$2" tag="$3"
    local backup="${target}.prev" cur_state cur_data dir tmp mode='0644' owner=''
    gpu_safe_abs_path "$target" || return 1
    [[ -f "$backup" && ! -L "$backup" ]] || return 1
    gpu_restore_file "$target" || return 1
    cur_state="$(<"$snap_dir/${tag}.cur.state")" || return 1
    case "$cur_state" in
        present)
            cur_data="$snap_dir/${tag}.cur.data"
            [[ -f "$cur_data" ]] || return 1
            mode="$(stat -c '%a' "$cur_data" 2>/dev/null || printf '644')"
            if (( EUID == 0 )); then
                owner="$(stat -c '%u:%g' "$cur_data" 2>/dev/null || true)"
            fi
            dir="$(dirname -- "$backup")"
            mkdir -p -- "$dir" || return 1
            tmp="$(mktemp "$dir/.prev.swap.XXXXXXXX")" || return 1
            if ! cp -p -- "$cur_data" "$tmp" || ! chmod "$mode" "$tmp"; then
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
            ;;
        missing)
            rm -f -- "$backup" || return 1
            ;;
        *)
            return 1
            ;;
    esac
}

gpu_profile_restore_previous() {
    gpu_require_common || return 1
    gpu_profile_can_write_directly || {
        printf 'droidspaces-gpu: root privileges required for --restore-previous\n' >&2
        return 1
    }
    local pf sf md dev_root snap_dir
    pf="$(gpu_cfg_policy_file)"
    sf="$(gpu_cfg_selected_file)"
    md="$(gpu_cfg_manifest_dir)"
    dev_root="$(gpu_cfg_dev_root)"
    gpu_acquire_lock 30 || return 75
    trap 'gpu_release_lock; trap - RETURN' RETURN

    local has_pf_prev=false has_sf_prev=false
    [[ -f "${pf}.prev" && ! -L "${pf}.prev" ]] && has_pf_prev=true
    [[ -f "${sf}.prev" && ! -L "${sf}.prev" ]] && has_sf_prev=true
    if [[ "$has_pf_prev" == false && "$has_sf_prev" == false ]]; then
        printf '%s\n' "$(gpu_msg '没有可恢复的上一份 GPU 备份配置 (.prev)。' 'No previous GPU configuration backup (.prev) found.')" >&2
        return 1
    fi

    snap_dir="$(mktemp -d)" || return 1
    if ! gpu_snapshot_file "$pf" "$snap_dir" policy || ! gpu_snapshot_file "$sf" "$snap_dir" selected; then
        rm -rf -- "$snap_dir" 2>/dev/null || true
        return 1
    fi

    local target_pf='' target_sf='' has_target_policy=false has_target_selected=false
    local restore_policy_to_auto=false
    if [[ "$has_sf_prev" == true ]]; then
        target_sf="${sf}.prev"
    elif [[ "$has_pf_prev" == false && ( -e "$sf" || -L "$sf" ) ]]; then
        target_sf="$sf"
    fi
    if [[ -n "$target_sf" ]]; then
        if ! gpu_read_selected "$target_sf"; then
            rm -rf -- "$snap_dir" 2>/dev/null || true
            printf 'droidspaces-gpu: target selected backup is corrupt: %s\n' "$target_sf" >&2
            return 1
        fi
        has_target_selected=true
    fi

    if [[ "$has_pf_prev" == true ]]; then
        target_pf="${pf}.prev"
    elif [[ -e "$pf" || -L "$pf" ]]; then
        target_pf="$pf"
    fi
    if [[ -n "$target_pf" ]]; then
        if ! gpu_read_policy "$target_pf"; then
            rm -rf -- "$snap_dir" 2>/dev/null || true
            printf 'droidspaces-gpu: target policy backup is corrupt: %s\n' "$target_pf" >&2
            return 1
        fi
        if [[ "$has_pf_prev" == false && "$has_sf_prev" == true && "$has_target_selected" == true && \
              "${GPU_SELECTED[MODE]}" == auto && "${GPU_POLICY[MODE]}" == manual ]]; then
            # First manual override from an auto boot where gpu.conf did not exist yet:
            # restore back to MODE=auto matching selected.conf.prev.
            restore_policy_to_auto=true
            has_target_policy=false
        else
            has_target_policy=true
        fi
    fi

    if [[ "$has_target_policy" == true && "$has_target_selected" == true && \
          "${GPU_POLICY[MODE]}" != "${GPU_SELECTED[MODE]}" ]]; then
        rm -rf -- "$snap_dir" 2>/dev/null || true
        printf 'droidspaces-gpu: mismatched .prev pair: policy MODE (%s) vs selected MODE (%s).\n' \
            "${GPU_POLICY[MODE]}" "${GPU_SELECTED[MODE]}" >&2
        return 1
    fi

    local driver_id='' family='' renderer='' target_version='' target_manifest_sha='' drm_node='' mali_dev=''
    local is_inherit=false
    if [[ "$has_target_policy" == true && "${GPU_POLICY[MODE]}" == manual ]]; then
        driver_id="${GPU_POLICY[DRIVER_ID]:-${GPU_POLICY[PROVIDER]:-}}"
        family="${GPU_POLICY[GPU_FAMILY]:-}"
        renderer="${GPU_POLICY[RENDERER]:-}"
        drm_node="${GPU_POLICY[DRM_RENDER_NODE]:-}"
        mali_dev="${GPU_POLICY[MALI_DEVICE]:-}"
        if [[ ( "$family" == inherit || "$driver_id" == inherit ) && \
              ( -z "$family" || "$family" == inherit ) && \
              ( -z "$driver_id" || "$driver_id" == inherit ) && \
              ( -z "$renderer" || "$renderer" == inherit ) ]]; then
            family=inherit
            driver_id=inherit
            renderer=inherit
        fi
        if [[ "$family" == inherit && "$driver_id" == inherit ]]; then
            if [[ -n "$renderer" && "$renderer" != inherit ]]; then
                rm -rf -- "$snap_dir" 2>/dev/null || true
                printf 'droidspaces-gpu: inconsistent inherit policy (renderer=%s).\n' "$renderer" >&2
                return 1
            fi
            if [[ "$has_target_selected" == true && ( "${GPU_SELECTED[GPU_FAMILY]}" != inherit || "${GPU_SELECTED[PROVIDER]}" != inherit || "${GPU_SELECTED[RENDERER]}" != inherit ) ]]; then
                rm -rf -- "$snap_dir" 2>/dev/null || true
                printf 'droidspaces-gpu: inconsistent .prev pair (policy is inherit, selected is %s/%s/%s).\n' "${GPU_SELECTED[GPU_FAMILY]}" "${GPU_SELECTED[PROVIDER]}" "${GPU_SELECTED[RENDERER]}" >&2
                return 1
            fi
            if [[ "$has_target_selected" == false && ( -e "$sf" || -L "$sf" ) ]]; then
                rm -rf -- "$snap_dir" 2>/dev/null || true
                printf 'droidspaces-gpu: incomplete backup: selected.conf.prev missing; cannot confirm previous driver version or identity.\n' >&2
                return 1
            fi
            is_inherit=true
        elif [[ "$family" == inherit || "$driver_id" == inherit || "$renderer" == inherit ]]; then
            rm -rf -- "$snap_dir" 2>/dev/null || true
            printf 'droidspaces-gpu: inconsistent inherit policy (family=%s, driver_id=%s, renderer=%s).\n' "${family:-unset}" "${driver_id:-unset}" "${renderer:-unset}" >&2
            return 1
        else
            if [[ "$has_target_selected" == false ]]; then
                rm -rf -- "$snap_dir" 2>/dev/null || true
                printf 'droidspaces-gpu: incomplete backup: selected.conf.prev missing; cannot confirm previous driver version or identity.\n' >&2
                return 1
            fi
            if [[ "$has_target_selected" == true ]]; then
                if [[ "${GPU_SELECTED[PROVIDER]}" != "$driver_id" ]]; then
                    rm -rf -- "$snap_dir" 2>/dev/null || true
                    printf 'droidspaces-gpu: mismatched .prev pair (policy driver=%s, selected provider=%s).\n' "$driver_id" "${GPU_SELECTED[PROVIDER]}" >&2
                    return 1
                fi
                if [[ -n "$family" && "${GPU_SELECTED[GPU_FAMILY]}" != "$family" ]]; then
                    rm -rf -- "$snap_dir" 2>/dev/null || true
                    printf 'droidspaces-gpu: mismatched .prev pair: policy family (%s) vs selected family (%s).\n' "$family" "${GPU_SELECTED[GPU_FAMILY]}" >&2
                    return 1
                fi
                if [[ -n "$renderer" && "${GPU_SELECTED[RENDERER]}" != "$renderer" ]]; then
                    rm -rf -- "$snap_dir" 2>/dev/null || true
                    printf 'droidspaces-gpu: mismatched .prev pair: policy renderer (%s) vs selected renderer (%s).\n' "$renderer" "${GPU_SELECTED[RENDERER]}" >&2
                    return 1
                fi
                if [[ -n "$mali_dev" && "$mali_dev" != none ]]; then
                    if [[ -z "${GPU_SELECTED[MALI_DEVICE]:-}" || "${GPU_SELECTED[MALI_DEVICE]}" == none || "${GPU_SELECTED[MALI_DEVICE]}" != "$mali_dev" ]]; then
                        rm -rf -- "$snap_dir" 2>/dev/null || true
                        printf 'droidspaces-gpu: mismatched .prev pair: policy MALI_DEVICE (%s) vs selected MALI_DEVICE (%s).\n' "$mali_dev" "${GPU_SELECTED[MALI_DEVICE]:-none}" >&2
                        return 1
                    fi
                fi
                if [[ -n "$drm_node" && -n "${GPU_SELECTED[DRM_RENDER_NODE]:-}" && "$drm_node" != "${GPU_SELECTED[DRM_RENDER_NODE]}" ]]; then
                    rm -rf -- "$snap_dir" 2>/dev/null || true
                    printf 'droidspaces-gpu: mismatched .prev pair: policy DRM_RENDER_NODE (%s) vs selected DRM_RENDER_NODE (%s).\n' "$drm_node" "${GPU_SELECTED[DRM_RENDER_NODE]}" >&2
                    return 1
                fi
                target_version="${GPU_SELECTED[DRIVER_VERSION]}"
                target_manifest_sha="${GPU_SELECTED[MANIFEST_SHA256]:-}"
                family="${family:-${GPU_SELECTED[GPU_FAMILY]:-}}"
                renderer="${renderer:-${GPU_SELECTED[RENDERER]:-}}"
                if [[ -z "$drm_node" ]]; then
                    drm_node="${GPU_SELECTED[DRM_RENDER_NODE]:-none}"
                fi
                if [[ -z "$mali_dev" || "$mali_dev" == none ]]; then
                    mali_dev="${GPU_SELECTED[MALI_DEVICE]:-}"
                fi
            fi
            drm_node="${drm_node:-none}"
        fi
    elif [[ "$has_target_selected" == true ]]; then
        driver_id="${GPU_SELECTED[PROVIDER]}"
        family="${GPU_SELECTED[GPU_FAMILY]}"
        renderer="${GPU_SELECTED[RENDERER]}"
        target_version="${GPU_SELECTED[DRIVER_VERSION]}"
        target_manifest_sha="${GPU_SELECTED[MANIFEST_SHA256]:-}"
        drm_node="${GPU_SELECTED[DRM_RENDER_NODE]:-none}"
        mali_dev="${GPU_SELECTED[MALI_DEVICE]:-}"
        if [[ "$family" == inherit && "$driver_id" == inherit ]]; then
            if [[ -n "$renderer" && "$renderer" != inherit ]]; then
                rm -rf -- "$snap_dir" 2>/dev/null || true
                printf 'droidspaces-gpu: inconsistent inherit selection (renderer=%s).\n' "$renderer" >&2
                return 1
            fi
            is_inherit=true
        elif [[ "$family" == inherit || "$driver_id" == inherit || "$renderer" == inherit ]]; then
            rm -rf -- "$snap_dir" 2>/dev/null || true
            printf 'droidspaces-gpu: inconsistent inherit selection (family=%s, provider=%s, renderer=%s).\n' "${family:-unset}" "${driver_id:-unset}" "${renderer:-unset}" >&2
            return 1
        fi
    else
        rm -rf -- "$snap_dir" 2>/dev/null || true
        printf 'droidspaces-gpu: cannot restore into uninitialized auto state without selected.conf.\n' >&2
        return 1
    fi

    local mf='' probe_manifest='' need_manifest_restore=false
    if [[ "$is_inherit" == false ]]; then
        mf="${md%/}/${driver_id}.manifest"
        local cur_matches=false prev_matches=false cur_sha='' prev_sha=''
        if [[ -f "$mf" && ! -L "$mf" ]] && gpu_read_manifest "$mf"; then
            cur_sha=''
            [[ -z "$target_manifest_sha" ]] || cur_sha="$(gpu_file_sha256 "$mf" 2>/dev/null || true)"
            if [[ ( "${GPU_MANIFEST[DRIVER_ID]}" == "$driver_id" || "${GPU_MANIFEST[PROVIDER]}" == "$driver_id" ) && \
                  ( -z "$family" || "${GPU_MANIFEST[GPU_FAMILY]}" == "$family" ) && \
                  ( -z "$target_version" || "${GPU_MANIFEST[DRIVER_VERSION]}" == "$target_version" ) && \
                  ( -z "$target_manifest_sha" || "$cur_sha" == "$target_manifest_sha" ) ]]; then
                cur_matches=true
            fi
        fi
        if [[ -f "${mf}.prev" && ! -L "${mf}.prev" ]] && gpu_read_manifest "${mf}.prev"; then
            prev_sha=''
            [[ -z "$target_manifest_sha" ]] || prev_sha="$(gpu_file_sha256 "${mf}.prev" 2>/dev/null || true)"
            if [[ ( "${GPU_MANIFEST[DRIVER_ID]}" == "$driver_id" || "${GPU_MANIFEST[PROVIDER]}" == "$driver_id" ) && \
                  ( -z "$family" || "${GPU_MANIFEST[GPU_FAMILY]}" == "$family" ) && \
                  ( -z "$target_version" || "${GPU_MANIFEST[DRIVER_VERSION]}" == "$target_version" ) && \
                  ( -z "$target_manifest_sha" || "$prev_sha" == "$target_manifest_sha" ) ]]; then
                prev_matches=true
            fi
        fi
        if [[ "$cur_matches" == true && "$prev_matches" == true && -z "$target_manifest_sha" ]]; then
            cur_sha="$(gpu_file_sha256 "$mf" 2>/dev/null || true)"
            prev_sha="$(gpu_file_sha256 "${mf}.prev" 2>/dev/null || true)"
            if [[ -z "$cur_sha" || -z "$prev_sha" || "$cur_sha" != "$prev_sha" ]]; then
                rm -rf -- "$snap_dir" 2>/dev/null || true
                printf 'droidspaces-gpu: ambiguous same-version restore: legacy selected.conf.prev lacks MANIFEST_SHA256 and current manifest differs from .prev; refusing restore to avoid applying the wrong ICD/manifest.\n' >&2
                return 1
            fi
        fi
        if [[ "$cur_matches" == true ]]; then
            need_manifest_restore=false
            probe_manifest="$mf"
        elif [[ "$prev_matches" == true ]]; then
            if ! gpu_snapshot_file "$mf" "$snap_dir" manifest; then
                rm -rf -- "$snap_dir" 2>/dev/null || true
                return 1
            fi
            need_manifest_restore=true
            probe_manifest="${mf}.prev"
        else
            rm -rf -- "$snap_dir" 2>/dev/null || true
            printf 'droidspaces-gpu: matching manifest for %s (version=%s%s) cannot be restored from %s or %s.prev.\n' \
                "$driver_id" "${target_version:-any}" "${target_manifest_sha:+ sha=${target_manifest_sha:0:12}}" "$mf" "$mf" >&2
            return 1
        fi

        if ! gpu_read_manifest "$probe_manifest"; then
            rm -rf -- "$snap_dir" 2>/dev/null || true
            printf 'droidspaces-gpu: failed to read manifest candidate: %s\n' "$probe_manifest" >&2
            return 1
        fi
        local mf_family="${GPU_MANIFEST[GPU_FAMILY]}"
        local prefix="${GPU_MANIFEST[PREFIX]}"
        local icd_path="${GPU_MANIFEST[ICD_PATH]:-}"
        local icd_lib="${GPU_MANIFEST[ICD_LIB_PATH]:-}"
        renderer="${renderer:-${GPU_MANIFEST[RENDERERS]%%,*}}"
        if ! gpu_validate_renderer "$renderer" || ! gpu_manifest_supports_renderer "${GPU_MANIFEST[RENDERERS]}" "$renderer"; then
            rm -rf -- "$snap_dir" 2>/dev/null || true
            printf 'droidspaces-gpu: renderer %s is not supported by %s (%s).\n' "$renderer" "$driver_id" "${GPU_MANIFEST[RENDERERS]}" >&2
            return 1
        fi
        if [[ "$prefix" != /usr && ! -d "$prefix" ]]; then
            rm -rf -- "$snap_dir" 2>/dev/null || true
            printf 'droidspaces-gpu: previous driver prefix directory missing: %s\n' "$prefix" >&2
            return 1
        fi
        if [[ -n "$icd_path" && -z "$icd_lib" ]] || [[ -z "$icd_path" && -n "$icd_lib" ]]; then
            rm -rf -- "$snap_dir" 2>/dev/null || true
            printf 'droidspaces-gpu: previous manifest has mismatched ICD_PATH/ICD_LIB_PATH: %s\n' "$probe_manifest" >&2
            return 1
        fi
        if [[ -n "$icd_path" && ! -f "$icd_path" ]]; then
            rm -rf -- "$snap_dir" 2>/dev/null || true
            printf 'droidspaces-gpu: previous ICD manifest missing: %s\n' "$icd_path" >&2
            return 1
        fi
        if [[ -n "$icd_lib" && ! -f "$icd_lib" ]]; then
            rm -rf -- "$snap_dir" 2>/dev/null || true
            printf 'droidspaces-gpu: previous ICD library missing: %s\n' "$icd_lib" >&2
            return 1
        fi

        local init_bin=''
        init_bin="$(gpu_resolve_init_bin)" || {
            rm -rf -- "$snap_dir" 2>/dev/null || true
            printf 'droidspaces-gpu: gpu-init binary not found; refusing unprobed restore.\n' >&2
            return 1
        }
        if ! gpu_resolve_probe_user; then
            rm -rf -- "$snap_dir" 2>/dev/null || true
            printf 'droidspaces-gpu: cannot resolve non-root desktop user for restore probe.\n' >&2
            return 1
        fi

        if [[ "$mf_family" == mali-kbase ]]; then
            if [[ -z "$mali_dev" || "$mali_dev" == none ]] || \
               [[ "$has_target_selected" == true && ( -z "${GPU_SELECTED[MALI_DEVICE]:-}" || "${GPU_SELECTED[MALI_DEVICE]}" == none ) ]]; then
                rm -rf -- "$snap_dir" 2>/dev/null || true
                printf 'droidspaces-gpu: previous backup is missing required MALI_DEVICE for mali-kbase; refusing restore.\n' >&2
                return 1
            fi
            if ! gpu_dev_accessible_rw_for_probe "$dev_root" "$mali_dev"; then
                rm -rf -- "$snap_dir" 2>/dev/null || true
                printf 'droidspaces-gpu: required Mali device node %s for %s is missing or inaccessible in %s.\n' "$mali_dev" "$driver_id" "$dev_root" >&2
                return 1
            fi
        elif [[ "$mf_family" == drm ]]; then
            if [[ -z "$drm_node" || "$drm_node" == none ]] || \
               [[ "$has_target_selected" == true && ( -z "${GPU_SELECTED[DRM_RENDER_NODE]:-}" || "${GPU_SELECTED[DRM_RENDER_NODE]}" == none ) ]]; then
                rm -rf -- "$snap_dir" 2>/dev/null || true
                printf 'droidspaces-gpu: previous backup is missing required DRM_RENDER_NODE for drm; refusing restore.\n' >&2
                return 1
            fi
            if ! gpu_dev_accessible_rw_for_probe "$dev_root" "$drm_node"; then
                rm -rf -- "$snap_dir" 2>/dev/null || true
                printf 'droidspaces-gpu: required DRM render node %s for %s is missing or inaccessible in %s.\n' "$drm_node" "$driver_id" "$dev_root" >&2
                return 1
            fi
        elif [[ "$mf_family" == adreno-kgsl ]]; then
            if ! gpu_profile_validate_device "$mf_family" "$dev_root"; then
                rm -rf -- "$snap_dir" 2>/dev/null || true
                printf 'droidspaces-gpu: required device node for %s (%s) is missing or inaccessible in %s.\n' "$driver_id" "$mf_family" "$dev_root" >&2
                return 1
            fi
            if [[ -n "$drm_node" && "$drm_node" != none ]] && ! gpu_dev_accessible_rw_for_probe "$dev_root" "$drm_node"; then
                rm -rf -- "$snap_dir" 2>/dev/null || true
                printf 'droidspaces-gpu: required DRM render node %s for %s is missing or inaccessible in %s.\n' "$drm_node" "$driver_id" "$dev_root" >&2
                return 1
            fi
        elif [[ "$mf_family" == software ]]; then
            if ! gpu_profile_validate_device "$mf_family" "$dev_root"; then
                rm -rf -- "$snap_dir" 2>/dev/null || true
                printf 'droidspaces-gpu: required device node for %s (%s) is missing or inaccessible in %s.\n' "$driver_id" "$mf_family" "$dev_root" >&2
                return 1
            fi
        else
            if ! gpu_profile_validate_device "$mf_family" "$dev_root"; then
                rm -rf -- "$snap_dir" 2>/dev/null || true
                printf 'droidspaces-gpu: required device node for %s (%s) is missing or inaccessible in %s.\n' "$driver_id" "$mf_family" "$dev_root" >&2
                return 1
            fi
        fi

        if ! DROIDSPACES_GPU_LOCK_HELD=1 "$init_bin" --probe-candidate "$driver_id" "$renderer" "${drm_node:-none}" "$probe_manifest" "${mali_dev:-none}"; then
            rm -rf -- "$snap_dir" 2>/dev/null || true
            printf 'droidspaces-gpu: probe failed for previous profile %s (%s); current configuration preserved untouched.\n' "$driver_id" "$renderer" >&2
            return 1
        fi
    fi

    if [[ "$need_manifest_restore" == true ]]; then
        if ! _gpu_swap_file_with_prev "$mf" "$snap_dir" manifest; then
            gpu_rollback_snapshot "$mf" "$snap_dir" manifest || true
            gpu_rollback_snapshot "$pf" "$snap_dir" policy || true
            gpu_rollback_snapshot "$sf" "$snap_dir" selected || true
            rm -rf -- "$snap_dir" 2>/dev/null || true
            return 1
        fi
    fi
    if [[ "$has_pf_prev" == true ]]; then
        if ! _gpu_swap_file_with_prev "$pf" "$snap_dir" policy; then
            [[ "$need_manifest_restore" == true ]] && { gpu_rollback_snapshot "$mf" "$snap_dir" manifest || true; }
            gpu_rollback_snapshot "$pf" "$snap_dir" policy || true
            gpu_rollback_snapshot "$sf" "$snap_dir" selected || true
            rm -rf -- "$snap_dir" 2>/dev/null || true
            return 1
        fi
    elif [[ "$restore_policy_to_auto" == true ]]; then
        if ! gpu_backup_file "$pf" || ! gpu_atomic_write "$pf" 0644 $'SCHEMA=1\nMODE=auto\n'; then
            [[ "$need_manifest_restore" == true ]] && { gpu_rollback_snapshot "$mf" "$snap_dir" manifest || true; }
            gpu_rollback_snapshot "$pf" "$snap_dir" policy || true
            gpu_rollback_snapshot "$sf" "$snap_dir" selected || true
            rm -rf -- "$snap_dir" 2>/dev/null || true
            return 1
        fi
    fi
    if [[ "$has_sf_prev" == true ]]; then
        if ! _gpu_swap_file_with_prev "$sf" "$snap_dir" selected; then
            [[ "$need_manifest_restore" == true ]] && { gpu_rollback_snapshot "$mf" "$snap_dir" manifest || true; }
            gpu_rollback_snapshot "$pf" "$snap_dir" policy || true
            gpu_rollback_snapshot "$sf" "$snap_dir" selected || true
            rm -rf -- "$snap_dir" 2>/dev/null || true
            return 1
        fi
    elif [[ "$has_pf_prev" == true && ( -e "$sf" || -L "$sf" ) ]]; then
        # Previous state had no selected.conf; synchronize selected.conf to the
        # restored manual/inherit profile (backing up the current selected.conf
        # to .prev) so no stale selection from the replaced profile survives.
        local sync_ver='system' sync_fam="${family:-inherit}" sync_prov="${driver_id:-inherit}"
        local sync_ren="${renderer:-inherit}" sync_drm="${drm_node:-none}" sync_mali="${mali_dev:-none}"
        if [[ "$is_inherit" == false ]]; then
            sync_fam="${GPU_MANIFEST[GPU_FAMILY]}"
            sync_ver="${GPU_MANIFEST[DRIVER_VERSION]}"
        fi
        if ! gpu_write_selected_file manual "$sync_fam" "$sync_prov" "$sync_ren" "$sync_ver" "$sync_drm" "$sync_mali"; then
            [[ "$need_manifest_restore" == true ]] && { gpu_rollback_snapshot "$mf" "$snap_dir" manifest || true; }
            gpu_rollback_snapshot "$pf" "$snap_dir" policy || true
            gpu_rollback_snapshot "$sf" "$snap_dir" selected || true
            rm -rf -- "$snap_dir" 2>/dev/null || true
            return 1
        fi
    fi
    rm -rf -- "$snap_dir" 2>/dev/null || true
    printf '%s\n' "$(gpu_msg '已恢复上一份 GPU 配置。' 'Restored previous GPU configuration.')"
}

gpu_profile_diagnose() {
    gpu_require_common || return 1
    local dev_root rd node mapped
    dev_root="$(gpu_cfg_dev_root)"
    rd="$(gpu_cfg_runtime_dir)"
    printf '=== Device Nodes (%s) ===\n' "$dev_root"
    for node in /dev/kgsl-3d0 /dev/mali0 /dev/dma_heap/system /dev/dma_heap/system-uncached /dev/ion; do
        mapped="$(gpu_dev_map "$dev_root" "$node")"
        if [[ -e "$mapped" ]]; then
            printf '  %s: present (r=%s w=%s)\n' "$node" "$([[ -r "$mapped" ]] && echo yes || echo no)" "$([[ -w "$mapped" ]] && echo yes || echo no)"
        else
            printf '  %s: absent\n' "$node"
        fi
    done
    local dri_dir
    dri_dir="$(gpu_dev_map "$dev_root" /dev/dri)"
    if [[ -d "$dri_dir" ]]; then
        shopt -s nullglob
        for mapped in "$dri_dir"/*; do
            printf '  /dev/dri/%s: present (r=%s w=%s)\n' "${mapped##*/}" "$([[ -r "$mapped" ]] && echo yes || echo no)" "$([[ -w "$mapped" ]] && echo yes || echo no)"
        done
        shopt -u nullglob
    fi
    printf '\n=== User & Groups ===\n'
    printf '  uid=%s groups=%s\n\n' "$(id -u)" "$(id -nG 2>/dev/null || true)"
    gpu_profile_status
    if [[ -f "$rd/attempts" ]]; then
        printf '\nAttempts this boot: %s\n' "$(tr -d '[:space:]' < "$rd/attempts")"
    fi
}

gpu_confirm_and_redetect() {
    gpu_require_common || return 1
    local pf answer='' locked_driver='' locked_renderer=''
    pf="$(gpu_cfg_policy_file)"
    if [[ -e "$pf" || -L "$pf" ]] && gpu_read_policy "$pf" && [[ "${GPU_POLICY[MODE]:-}" == manual ]]; then
        locked_driver="${GPU_POLICY[DRIVER_ID]:-${GPU_POLICY[PROVIDER]:-unknown}}"
        locked_renderer="${GPU_POLICY[RENDERER]:-}"
        printf '\n'
        gpu_line "$(gpu_msg \
            "警告：当前已手动锁定驱动为 ${locked_driver}${locked_renderer:+/${locked_renderer}} (MODE=manual)。" \
            "Warning: manually locked to ${locked_driver}${locked_renderer:+/${locked_renderer}} (MODE=manual).")"
        gpu_line "$(gpu_msg \
            '重新探测将取消手动锁定并切换回自动模式 (MODE=auto)。' \
            'Re-detection cancels manual lock and switches to MODE=auto.')"
        printf '  %s [y/N]: ' "$(gpu_msg '确认取消手动锁定并重新探测？' 'Confirm cancelling manual lock and re-detecting?')"
        if ! IFS= read -r answer; then
            gpu_line "$(gpu_msg '已取消重新探测，保留当前手动锁定配置。' 'Re-detection cancelled; manual lock kept untouched.')"
            return 0
        fi
        case "${answer,,}" in
            y|yes) ;;
            *)
                gpu_line "$(gpu_msg '已取消重新探测，保留当前手动锁定配置。' 'Re-detection cancelled; manual lock kept untouched.')"
                return 0
                ;;
        esac
    fi
    if gpu_profile_can_write_directly; then
        gpu_profile_redetect
    else
        gpu_exec_privileged --redetect
    fi
}

gpu_profile_restore_previous_interactive() {
    gpu_require_common || return 1
    if gpu_profile_can_write_directly; then
        gpu_profile_restore_previous
    else
        gpu_exec_privileged --restore-previous
    fi
}

gpu_default_install_source() {
    if [[ "${DS_UI_LANGUAGE,,}" == zh* ]]; then
        printf '3'
    else
        printf '1'
    fi
}

gpu_install_source_label() {
    case "$1" in
        1) gpu_msg 'GitHub 官方源' 'GitHub Official' ;;
        2) gpu_msg 'gh-proxy.com 镜像代理' 'gh-proxy.com Mirror' ;;
        3) gpu_msg 'CNB 国内镜像' 'CNB Mirror' ;;
        *) printf '%s' "$1" ;;
    esac
}

gpu_install_source_flag() {
    case "$1" in
        1) printf '%s' '--1' ;;
        2) printf '%s' '--2' ;;
        3) printf '%s' '--3' ;;
        *) return 1 ;;
    esac
}

gpu_driver_manifest_summary() {
    local driver_id="$1" md mf status_tag=''
    if ! declare -F gpu_cfg_manifest_dir >/dev/null 2>&1; then
        gpu_msg '未知' 'Unknown'
        return 0
    fi
    md="$(gpu_cfg_manifest_dir)"
    mf="${md%/}/${driver_id}.manifest"
    if [[ ! -e "$mf" && ! -L "$mf" ]]; then
        gpu_msg '未安装' 'Not installed'
        return 0
    fi
    if gpu_read_manifest "$mf"; then
        if [[ "${GPU_MANIFEST[STATUS]}" != verified ]]; then
            status_tag=" [${GPU_MANIFEST[STATUS]}]"
        fi
        printf '%s v%s (%s)%s' \
            "$(gpu_msg '已安装' 'Installed')" \
            "${GPU_MANIFEST[DRIVER_VERSION]}" \
            "${GPU_MANIFEST[RENDERERS]}" \
            "$status_tag"
    else
        gpu_msg '清单损坏' 'Manifest corrupt'
    fi
}

gpu_prompt_install_source() {
    local default_src="${GPU_INSTALL_SOURCE:-$(gpu_default_install_source)}" choice=''
    printf '\n'
    gpu_line "$(gpu_msg '选择下载源' 'Select download source')"
    gpu_line "[1] $(gpu_install_source_label 1) (--1)"
    gpu_line "[2] $(gpu_install_source_label 2) (--2)"
    gpu_line "[3] $(gpu_install_source_label 3) (--3)"
    gpu_line "[0] $(gpu_msg '取消' 'Cancel')"
    printf '  %s [%s]: ' "$(gpu_msg '请选择下载源，直接回车使用默认' 'Select download source, Enter for default')" "$default_src"
    IFS= read -r choice || return 1
    [[ -n "$choice" ]] || choice="$default_src"
    case "$choice" in
        1|2|3)
            GPU_INSTALL_SOURCE="$choice"
            return 0
            ;;
        0|q|Q)
            return 1
            ;;
        *)
            gpu_line "$(gpu_msg '无效的下载源编号。' 'Invalid download source choice.')"
            return 1
            ;;
    esac
}

gpu_install_driver_interactive() {
    local provider="$1" src_flag='' label='' status=0 install_mode='universal'
    local -a args=()
    if gpu_require_common >/dev/null 2>&1 && declare -F gpu_install_mode >/dev/null 2>&1; then
        install_mode="$(gpu_install_mode 2>/dev/null || printf 'legacy')"
    fi
    case "$provider" in
        adreno)
            if [[ "$install_mode" == universal ]]; then
                label='Adreno (Turnip / KGSL / Freedreno)'
                args=(--install-adreno)
            else
                label='Adreno (Legacy Mesa Overlay)'
                args=()
            fi
            ;;
        mali-lfdevs)
            label='Mali lfdevs (Kbase + PanVK + Zink)'
            args=(--install-mali mali-lfdevs)
            ;;
        mali-alhkxsj)
            label='Mali Alhkxsj (Kbase + PanVK + Zink / Panfrost)'
            args=(--install-mali mali-alhkxsj)
            ;;
        *)
            printf 'droidspaces-gpu: unsupported driver provider: %s\n' "$provider" >&2
            return 2
            ;;
    esac
    gpu_prompt_install_source || {
        gpu_line "$(gpu_msg '已取消安装 / 更新。' 'Install / update cancelled.')"
        return 0
    }
    src_flag="$(gpu_install_source_flag "$GPU_INSTALL_SOURCE")" || return 1
    args+=("$src_flag")
    printf '\n'
    gpu_line "$(gpu_msg "开始安装 / 更新 ${label}（下载源：$(gpu_install_source_label "$GPU_INSTALL_SOURCE")）..." "Starting install / update for ${label} (source: $(gpu_install_source_label "$GPU_INSTALL_SOURCE"))...")"
    gpu_run_install_mesa "${args[@]}" || status=$?
    if ((status == 0)); then
        gpu_line "$(gpu_msg "${label} 安装 / 更新完成。" "${label} install / update completed.")"
    else
        gpu_line "$(gpu_msg "${label} 安装 / 更新失败（退出码：${status}）。" "${label} install / update failed (exit code: ${status}).")"
    fi
    return "$status"
}

gpu_profile_choose_menu() {
    gpu_require_common || return 1
    local md mf idx=0 choice driver_id renderer
    local -a ids=()
    md="$(gpu_cfg_manifest_dir)"
    shopt -s nullglob
    for mf in "$md"/*.manifest; do
        if gpu_read_manifest "$mf"; then
            ids+=("${GPU_MANIFEST[DRIVER_ID]}")
        fi
    done
    shopt -u nullglob
    if ((${#ids[@]} == 0)); then
        gpu_line "$(gpu_msg '未找到已安装的驱动清单。' 'No installed driver manifests found.')"
        return 1
    fi
    gpu_draw_begin
    gpu_line "$(gpu_msg '选择 GPU 驱动配置' 'Select GPU driver profile')"
    for idx in "${!ids[@]}"; do
        gpu_read_manifest "$md/${ids[$idx]}.manifest" || continue
        gpu_line "[$((idx + 1))] ${GPU_MANIFEST[DRIVER_ID]} (${GPU_MANIFEST[GPU_FAMILY]} / ${GPU_MANIFEST[RENDERERS]} / ${GPU_MANIFEST[DRIVER_VERSION]})"
    done
    gpu_line "[0] $(gpu_msg '取消' 'Cancel')"
    printf '  %s: ' "$(gpu_msg '请选择' 'Select')"
    IFS= read -r choice || return 1
    [[ "$choice" =~ ^[0-9]+$ ]] && ((choice >= 1 && choice <= ${#ids[@]})) || return 0
    driver_id="${ids[$((choice - 1))]}"
    gpu_read_manifest "$md/${driver_id}.manifest" || return 1
    renderer="${GPU_MANIFEST[RENDERERS]%%,*}"
    if [[ "${GPU_MANIFEST[RENDERERS]}" == *,* ]]; then
        printf '  %s [%s] (%s): ' "$(gpu_msg '输入渲染器' 'Enter renderer')" "${GPU_MANIFEST[RENDERERS]}" "$renderer"
        local r_in=''
        IFS= read -r r_in || true
        [[ -z "$r_in" ]] || renderer="$r_in"
    fi
    if gpu_profile_can_write_directly; then
        gpu_profile_set "$driver_id" "$renderer"
    else
        gpu_exec_privileged --set-profile "$driver_id" "$renderer"
    fi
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
        --profile-status)
            (($# == 1)) || exit 2
            gpu_profile_status
            ;;
        --set-profile)
            (($# == 2 || $# == 3)) || exit 2
            gpu_profile_set "$2" "${3:-}"
            ;;
        --redetect)
            (($# == 1)) || exit 2
            gpu_profile_redetect
            ;;
        --restore-previous)
            (($# == 1)) || exit 2
            gpu_profile_restore_previous
            ;;
        --diagnose)
            (($# == 1)) || exit 2
            gpu_profile_diagnose
            ;;
        --set)
            [[ $# == 3 || $# == 4 ]] && gpu_can_write_directly || exit 2
            gpu_save "$2" "$3" "${4:-}" ;;
        --set-option)
            [[ $# == 3 ]] && gpu_can_write_directly || exit 2
            gpu_save_option "$2" "$3" ;;
        ""|opengl|vulkan|options|profile|drivers) [[ $# -le 1 ]] || exit 2; gpu_menu "${1:-}" ;;
        *) printf '%s\n' 'Usage: droidspaces-gpu [opengl|vulkan|options|profile|drivers] | --status [current|saved ...] | --profile-status | --set-profile DRIVER [RENDERER] | --redetect | --restore-previous | --diagnose | --set opengl|vulkan MODE [ICD_JSON] | --set-option OPTION on|off' >&2; exit 2 ;;
    esac
fi
