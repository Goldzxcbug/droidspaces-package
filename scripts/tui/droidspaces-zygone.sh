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

ZYGONE_SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
ZYGONE_SCRIPT_PATH="$ZYGONE_SCRIPT_DIR/$(basename -- "${BASH_SOURCE[0]}")"
ZYGONE_DIR="${DROIDSPACES_ZYGONE_DIR:-/run/zygone}"
ZYGONE_DESKTOP_CONFIG="${DROIDSPACES_DESKTOP_CONFIG:-/etc/droidspaces-desktop.conf}"
ZYGONE_ENV_FILE="${DROIDSPACES_GPU_ENV_FILE:-/etc/environment}"
ZYGONE_STATE_DIR="${DROIDSPACES_USER_STATE_DIR:-${XDG_STATE_HOME:-${HOME:-/tmp}/.local/state}/droidspaces-tui}"
ZYGONE_OS_RELEASE="${DROIDSPACES_OS_RELEASE:-/etc/os-release}"
ZYGONE_ROOT_PREFIX="${DROIDSPACES_ROOT_PREFIX:-}"
ZYGONE_ROOT_PREFIX="${ZYGONE_ROOT_PREFIX%/}"
ZYGONE_COMPONENT_STATE_DIR="${DROIDSPACES_COMPONENT_STATE_DIR:-/var/lib/droidspaces-tui/components}"

ZG_BOLD='' ZG_CYAN='' ZG_GREEN='' ZG_YELLOW='' ZG_RED='' ZG_DIM='' ZG_RESET=''

ZG_SYSTEM_ID='unknown'
ZG_SYSTEM_VERSION=''
ZG_SYSTEM_LABEL='Unknown Linux'
ZG_ARCH='unknown'
ZG_DESKTOP='none'
ZG_BACKEND=''
ZG_STATE='unmounted'
ZG_DIR_EXISTS=false
ZG_SOCKET_READY=false
ZG_CONTROL_READY=false
ZG_SPEAKER_READY=false
ZG_ENV_READY=false
ZG_SESSION_ENABLED='unknown'
ZG_SESSION_ACTIVE='unknown'
ZG_PW_ZYGONE_CONF=false
ZG_PW_PORTAL_CONF=false
ZG_PW_RUNNING=false
ZG_PW_DEFAULT_SINK=''
ZG_PW_PHONE_SINK=false
ZG_GPU_GROUP=false
ZG_DEV_KGSL=false
ZG_DEV_MALI=false
ZG_DEV_DRM=false
declare -a ZG_ENV_CONFLICTS=()

ZG_LAST_TOUCHPAD=''
ZG_LAST_MOUSE=''
ZG_LAST_ROTATE=''
ZG_LAST_SCALE=''
ZG_LAST_BRIGHTNESS=''
ZG_LAST_CUTOUT=''

ZG_RESIZED=false
ZG_CHOICE=''
ZG_SOURCE=''
ZG_ASSUME_YES=false
ZG_DRY_RUN=false

zg_msg() { ds_ui_text "$1" "$2"; }

zg_init_colors() {
    ZG_BOLD='' ZG_CYAN='' ZG_GREEN='' ZG_YELLOW='' ZG_RED='' ZG_DIM='' ZG_RESET=''
    if [[ -t 1 && "${TERM:-dumb}" != dumb && -z "${NO_COLOR:-}" ]]; then
        ZG_BOLD=$'\033[1m'
        ZG_CYAN=$'\033[36m'
        ZG_GREEN=$'\033[32m'
        ZG_YELLOW=$'\033[33m'
        ZG_RED=$'\033[31m'
        ZG_DIM=$'\033[2m'
        ZG_RESET=$'\033[0m'
    fi
}

zg_usage() {
    cat <<EOF
$(zg_msg '用法' 'Usage'): droidspaces-zygone [$(zg_msg '选项' 'options')]

  ($(zg_msg '无参数' 'no args'))             $(zg_msg '打开交互式 Zygone 控制与维护菜单' 'Open the interactive Zygone control and maintenance menu')
  --status                $(zg_msg '输出容器侧 Zygone 运行状态体检报告' 'Print container-side Zygone health report')
  --json                  $(zg_msg '以 JSON 输出运行状态体检报告' 'Print health report as JSON')
  --set <key> <value>     $(zg_msg '向 /run/zygone/control 下发实时设置' 'Send a live setting to /run/zygone/control')
                          touchpad on|off | mouse 10..1000 | rotate 0|90|180|270
                          scale 50..300 | brightness 1..100 | cutout on|off
  --switch-backend <backend> [--source auto|github|proxy|cnb|1|2|3] [--yes] [--dry-run]
                          $(zg_msg '在 anland-wayland 与 zygone-wayland 之间切换' 'Switch between anland-wayland and zygone-wayland')
  --switch-menu [--source auto|github|proxy|cnb|1|2|3]
                          $(zg_msg '直接打开显示后端切换交互页面' 'Open the interactive display backend switcher')
  --repair-config [--yes] $(zg_msg '修复当前 Zygone 容器侧配置' 'Repair container-side Zygone configuration')
  --no-color              $(zg_msg '关闭彩色输出' 'Disable colored output')
  -h, --help              $(zg_msg '显示此帮助' 'Show this help')
EOF
}

zg_json_string() {
    local value="$1"
    value="${value//$'\n'/ }"
    value="${value//$'\r'/ }"
    value="${value//$'\t'/ }"
    value="${value//\\/\\\\}"
    value="${value//\"/\\\"}"
    printf '"%s"' "$value"
}

zg_desktop_label() {
    case "$1" in
        kde) printf 'KDE' ;;
        kde-mobile) printf 'KDE mobile' ;;
        gnome) printf 'GNOME' ;;
        niri) printf 'Niri' ;;
        hyprland) printf 'Hyprland' ;;
        mango) printf 'Mango' ;;
        denial) printf 'Denial' ;;
        anland-next) printf 'Anland Next' ;;
        none|'') printf 'none' ;;
        *) printf '%s' "$1" ;;
    esac
}

zg_detect_system() {
    ZG_SYSTEM_ID='unknown'
    ZG_SYSTEM_VERSION=''
    ZG_SYSTEM_LABEL='Unknown Linux'
    if [[ -r "$ZYGONE_OS_RELEASE" ]]; then
        local ID='' VERSION_ID='' PRETTY_NAME=''
        # shellcheck disable=SC1090
        source "$ZYGONE_OS_RELEASE"
        ZG_SYSTEM_ID="${ID,,}"
        if [[ "$ZG_SYSTEM_ID" == armada* ]]; then
            ZG_SYSTEM_ID='fedora'
            ZG_SYSTEM_VERSION="${VERSION_ID%%[!0-9]*}"
            [[ "$ZG_SYSTEM_VERSION" =~ ^[0-9]{2}$ ]] || ZG_SYSTEM_VERSION='44'
        else
            ZG_SYSTEM_VERSION="$VERSION_ID"
        fi
        ZG_SYSTEM_LABEL="${PRETTY_NAME:-${ID:-Unknown Linux}${VERSION_ID:+ $VERSION_ID}}"
    fi
    ZG_ARCH="${DROIDSPACES_ARCH:-$(uname -m 2>/dev/null || printf 'unknown')}"
}

zg_read_desktop_config() {
    local line key value
    ZG_DESKTOP='none'
    ZG_BACKEND=''
    [[ -f "$ZYGONE_DESKTOP_CONFIG" && ! -L "$ZYGONE_DESKTOP_CONFIG" && -r "$ZYGONE_DESKTOP_CONFIG" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        if [[ "$line" =~ ^[[:space:]]*(DESKTOP|DISPLAY_BACKEND)[[:space:]]*=[[:space:]]*(.*)$ ]]; then
            key="${BASH_REMATCH[1]}" value="${BASH_REMATCH[2]}"
            value="${value%"${value##*[![:space:]]}"}"
            value="${value#\"}"; value="${value%\"}"
            value="${value#\'}"; value="${value%\'}"
            case "$key" in
                DESKTOP) ZG_DESKTOP="$value" ;;
                DISPLAY_BACKEND) ZG_BACKEND="$value" ;;
            esac
        fi
    done < "$ZYGONE_DESKTOP_CONFIG"
}

zg_probe_bridge() {
    ZG_DIR_EXISTS=false
    ZG_SOCKET_READY=false
    ZG_CONTROL_READY=false
    ZG_SPEAKER_READY=false
    ZG_ENV_READY=false
    ZG_STATE='unmounted'

    if [[ -d "$ZYGONE_DIR" ]]; then
        ZG_DIR_EXISTS=true
        [[ -S "$ZYGONE_DIR/wayland-0" ]] && ZG_SOCKET_READY=true
        [[ -p "$ZYGONE_DIR/control" && -w "$ZYGONE_DIR/control" ]] && ZG_CONTROL_READY=true
        [[ -p "$ZYGONE_DIR/speaker" ]] && ZG_SPEAKER_READY=true
        [[ -r "$ZYGONE_DIR/env" ]] && ZG_ENV_READY=true
        if [[ "$ZG_SOCKET_READY" == true && "$ZG_CONTROL_READY" == true ]]; then
            ZG_STATE='connected'
        else
            ZG_STATE='waiting_host'
        fi
    fi
}

zg_state_label() {
    case "$ZG_STATE" in
        connected) zg_msg '已连接' 'Connected' ;;
        waiting_host) zg_msg '等待宿主机' 'Waiting for host' ;;
        *) zg_msg '未挂载' 'Not mounted' ;;
    esac
}

zg_probe_env_conflicts() {
    local line key
    local -A seen=()
    ZG_ENV_CONFLICTS=()
    [[ -f "$ZYGONE_ENV_FILE" && -r "$ZYGONE_ENV_FILE" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        if [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Z0-9_]+)[[:space:]]*= ]]; then
            key="${BASH_REMATCH[2]}"
            case "$key" in
                ANLAND|ANLAND_SOCKET|ANLAND_DRM_DEVICE|ANLAND_SKIP_IMPLICIT_SYNC_WAIT|ANLAND_NO_DRM_DEVICE|XWAYLAND_FORCE_SURFACELESS|XWAYLAND_SURFACELESS_DEVICE|ANLAND_PRESENT_BACKEND|PULSE_SERVER)
                    if [[ -z "${seen[$key]+present}" ]]; then
                        seen["$key"]=1
                        ZG_ENV_CONFLICTS+=("$key")
                    fi
                    ;;
            esac
        fi
    done < "$ZYGONE_ENV_FILE"
}

zg_probe_session_and_audio() {
    ZG_SESSION_ENABLED='unavailable'
    ZG_SESSION_ACTIVE='unavailable'
    if command -v systemctl >/dev/null 2>&1; then
        ZG_SESSION_ENABLED="$(systemctl is-enabled desktop-session.service 2>/dev/null | head -n 1)" || true
        [[ -n "$ZG_SESSION_ENABLED" ]] || ZG_SESSION_ENABLED='unknown'
        ZG_SESSION_ACTIVE="$(systemctl is-active desktop-session.service 2>/dev/null | head -n 1)" || true
        [[ -n "$ZG_SESSION_ACTIVE" ]] || ZG_SESSION_ACTIVE='inactive'
    fi

    ZG_PW_ZYGONE_CONF=false
    ZG_PW_PORTAL_CONF=false
    [[ -f "$ZYGONE_ROOT_PREFIX/etc/pipewire/pipewire.conf.d/zygone.conf" ]] && ZG_PW_ZYGONE_CONF=true
    [[ -f "$ZYGONE_ROOT_PREFIX/etc/pipewire/client.conf.d/90-droidspaces-portal-rt-workaround.conf" ]] && ZG_PW_PORTAL_CONF=true

    ZG_PW_RUNNING=false
    if command -v pgrep >/dev/null 2>&1; then
        pgrep -u "$(id -u)" -x pipewire >/dev/null 2>&1 && ZG_PW_RUNNING=true
    elif ps -u "$(id -u)" -o comm= 2>/dev/null | grep -Fqx pipewire; then
        ZG_PW_RUNNING=true
    fi

    ZG_PW_DEFAULT_SINK=''
    ZG_PW_PHONE_SINK=false
    if command -v pactl >/dev/null 2>&1; then
        ZG_PW_DEFAULT_SINK="$(LC_ALL=C pactl info 2>/dev/null | sed -n 's/^Default Sink:[[:space:]]*//p' | head -n 1)" || true
        if pactl list short sinks 2>/dev/null | awk '{print $2}' | grep -Fqx phone; then
            ZG_PW_PHONE_SINK=true
        fi
    elif command -v pw-cli >/dev/null 2>&1; then
        if pw-cli ls Node 2>/dev/null | grep -Fq 'node.name = "phone"'; then
            ZG_PW_PHONE_SINK=true
        fi
    fi

    ZG_GPU_GROUP=false
    if id -nG 2>/dev/null | tr ' ' '\n' | grep -Fqx droidspaces-gpu; then
        ZG_GPU_GROUP=true
    fi
    ZG_DEV_KGSL=false
    ZG_DEV_MALI=false
    ZG_DEV_DRM=false
    [[ -e /dev/kgsl-3d0 ]] && ZG_DEV_KGSL=true
    [[ -e /dev/mali0 ]] && ZG_DEV_MALI=true
    [[ -e /dev/dri/renderD128 ]] && ZG_DEV_DRM=true
}

zg_resolve_gpu_helper() {
    if [[ -f "$ZYGONE_SCRIPT_DIR/droidspaces-gpu.sh" && -r "$ZYGONE_SCRIPT_DIR/droidspaces-gpu.sh" ]]; then
        printf '%s' "$ZYGONE_SCRIPT_DIR/droidspaces-gpu.sh"
        return 0
    fi
    if [[ -f /usr/local/bin/droidspaces-gpu && -r /usr/local/bin/droidspaces-gpu ]]; then
        printf '%s' /usr/local/bin/droidspaces-gpu
        return 0
    fi
    return 1
}

zg_resolve_installer() {
    local component="$1" source_name="install-anland-$1.sh" installed_name="install-anland-$1" candidate
    if [[ -n "${DROIDSPACES_INSTALLER_DIR:-}" ]]; then
        candidate="${DROIDSPACES_INSTALLER_DIR%/}/$source_name"
        [[ -x "$candidate" ]] && { printf '%s' "$candidate"; return 0; }
    fi
    candidate="$ZYGONE_SCRIPT_DIR/$source_name"
    [[ -x "$candidate" ]] && { printf '%s' "$candidate"; return 0; }
    candidate="/usr/local/sbin/$installed_name"
    [[ -x "$candidate" ]] && { printf '%s' "$candidate"; return 0; }
    command -v "$installed_name" 2>/dev/null || return 1
}

zg_resolve_zygone_compositor_installer() {
    local source_name="install-zygone-compositor.sh" installed_name="install-zygone-compositor" candidate
    if [[ -n "${DROIDSPACES_INSTALLER_DIR:-}" ]]; then
        candidate="${DROIDSPACES_INSTALLER_DIR%/}/$source_name"
        [[ -x "$candidate" ]] && { printf '%s' "$candidate"; return 0; }
    fi
    candidate="$ZYGONE_SCRIPT_DIR/$source_name"
    [[ -x "$candidate" ]] && { printf '%s' "$candidate"; return 0; }
    candidate="/usr/local/sbin/$installed_name"
    [[ -x "$candidate" ]] && { printf '%s' "$candidate"; return 0; }
    command -v "$installed_name" 2>/dev/null || return 1
}

zg_zygone_compositor_installed() {
    local comp="$1" pkg="zygone-$1"
    [[ -s "$ZYGONE_COMPONENT_STATE_DIR/$pkg.version" ]] && return 0
    case "$ZG_SYSTEM_ID" in
        debian|ubuntu) dpkg-query -W -f='${db:Status-Status}' "$pkg" 2>/dev/null | grep -Fqx installed && return 0 ;;
        fedora) rpm -q "$pkg" >/dev/null 2>&1 && return 0 ;;
        arch|archarm|archlinux) pacman -Q "$pkg" >/dev/null 2>&1 && return 0 ;;
    esac
    return 1
}

zg_uses_zygone_prebuilt_compositor() {
    case "$ZG_DESKTOP:$ZG_SYSTEM_ID" in
        niri:debian|niri:ubuntu|hyprland:fedora|mango:debian|mango:ubuntu|mango:fedora|mango:arch|mango:archarm|mango:archlinux|denial:debian|denial:ubuntu|denial:fedora|denial:arch|denial:archarm|denial:archlinux)
            return 0
            ;;
        *) return 1 ;;
    esac
}

zg_load_last_settings() {
    local file="$ZYGONE_STATE_DIR/zygone-last.env" line key value
    ZG_LAST_TOUCHPAD='' ZG_LAST_MOUSE='' ZG_LAST_ROTATE=''
    ZG_LAST_SCALE='' ZG_LAST_BRIGHTNESS='' ZG_LAST_CUTOUT=''
    [[ -f "$file" && ! -L "$file" && -r "$file" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        if [[ "$line" =~ ^([a-z_]+)=(.+)$ ]]; then
            key="${BASH_REMATCH[1]}" value="${BASH_REMATCH[2]}"
            case "$key" in
                touchpad) ZG_LAST_TOUCHPAD="$value" ;;
                mouse) ZG_LAST_MOUSE="$value" ;;
                rotate) ZG_LAST_ROTATE="$value" ;;
                scale) ZG_LAST_SCALE="$value" ;;
                brightness) ZG_LAST_BRIGHTNESS="$value" ;;
                cutout) ZG_LAST_CUTOUT="$value" ;;
            esac
        fi
    done < "$file"
}

zg_save_last_setting() {
    local key="$1" value="$2" file="$ZYGONE_STATE_DIR/zygone-last.env" temporary
    [[ ! -L "$ZYGONE_STATE_DIR" ]] || return 1
    (umask 077; mkdir -p -- "$ZYGONE_STATE_DIR") 2>/dev/null || return 1
    [[ -d "$ZYGONE_STATE_DIR" && ! -L "$ZYGONE_STATE_DIR" ]] || return 1
    [[ ! -L "$file" ]] || return 1
    temporary="$(mktemp "$ZYGONE_STATE_DIR/.zygone-last.XXXXXXXX")" || return 1
    if [[ -f "$file" ]]; then
        awk -v key="$key" -F= '$1 != key { print }' "$file" > "$temporary" || {
            rm -f -- "$temporary"
            return 1
        }
    fi
    printf '%s=%s\n' "$key" "$value" >> "$temporary" || {
        rm -f -- "$temporary"
        return 1
    }
    chmod 0600 "$temporary" 2>/dev/null || true
    mv -f -- "$temporary" "$file" || {
        rm -f -- "$temporary"
        return 1
    }
}

zg_validate_setting() {
    local key="$1" value="$2"
    case "$key" in
        touchpad|cutout)
            [[ "$value" == on || "$value" == off ]] || return 1
            ;;
        mouse)
            [[ "$value" =~ ^[0-9]{1,4}$ ]] || return 1
            ((10#$value >= 10 && 10#$value <= 1000)) || return 1
            ;;
        rotate)
            case "$value" in 0|90|180|270) ;; *) return 1 ;; esac
            ;;
        scale)
            [[ "$value" =~ ^[0-9]{1,3}$ ]] || return 1
            ((10#$value >= 50 && 10#$value <= 300)) || return 1
            ;;
        brightness)
            [[ "$value" =~ ^[0-9]{1,3}$ ]] || return 1
            ((10#$value >= 1 && 10#$value <= 100)) || return 1
            ;;
        *)
            return 1
            ;;
    esac
}

zg_send_setting() {
    local key="$1" value="$2" control_pipe="$ZYGONE_DIR/control" status=0 normalized="$2"
    if ! zg_validate_setting "$key" "$value"; then
        printf '%s\n' "$(zg_msg \
            "参数无效：$key=$value（请检查允许范围）。" \
            "Invalid setting: $key=$value (check allowed values).")" >&2
        return 2
    fi
    case "$key" in
        mouse|rotate|scale|brightness) normalized="$((10#$value))" ;;
    esac
    if [[ ! -p "$control_pipe" ]]; then
        printf '%s\n' "$(zg_msg \
            "控制管道不存在：$control_pipe（请确认已挂载 /run/zygone 且宿主机 zygone daemon 正在运行）。" \
            "Control pipe not found: $control_pipe (ensure /run/zygone is mounted and host zygone daemon is running).")" >&2
        return 1
    fi
    if [[ ! -w "$control_pipe" ]]; then
        printf '%s\n' "$(zg_msg \
            "控制管道不可写：$control_pipe。" \
            "Control pipe is not writable: $control_pipe.")" >&2
        return 1
    fi
    if ! command -v timeout >/dev/null 2>&1; then
        printf '%s\n' "$(zg_msg \
            '缺少 timeout 命令（util/coreutils），拒绝阻塞写入控制管道。' \
            'Missing timeout command; refusing to perform an unbounded blocking write to the control pipe.')" >&2
        return 1
    fi

    # Never block the TUI indefinitely if the host daemon exited leaving a stale FIFO.
    timeout -k 0.2 2 bash -c 'printf "%s %s\n" "$1" "$2" > "$3"' _ "$key" "$normalized" "$control_pipe" 2>/dev/null
    status=$?
    if ((status == 124 || status == 137)); then
        printf '%s\n' "$(zg_msg \
            '写入 /run/zygone/control 超时（宿主机无读端）；请在宿主机运行 zygone status 检查守护进程。' \
            'Timed out writing to /run/zygone/control (no reader on host); check host daemon with zygone status.')" >&2
        return 1
    elif ((status != 0)); then
        printf '%s\n' "$(zg_msg \
            "写入 /run/zygone/control 失败（退出码：$status）。" \
            "Failed writing to /run/zygone/control (exit code: $status).")" >&2
        return 1
    fi

    zg_save_last_setting "$key" "$normalized" || true
    return 0
}

zg_desktop_health_lines() {
    local root="$ZYGONE_ROOT_PREFIX"
    case "$ZG_DESKTOP" in
        gnome)
            local devkit=false shim=false dropin=''
            [[ -x "$root/usr/libexec/mutter-devkit" || -x "$root/usr/lib/mutter-devkit" ]] && devkit=true
            [[ -f "$root/usr/local/lib/droidspaces/libmdk-touch-shim.so" ]] && shim=true
            if [[ -f "$root/etc/systemd/user/org.gnome.Shell@.service.d/10-zygone-devkit.conf" ]]; then
                dropin='org.gnome.Shell@.service.d/10-zygone-devkit.conf'
            elif [[ -f "$root/etc/systemd/user/org.gnome.Shell@wayland.service.d/10-zygone-devkit.conf" ]]; then
                dropin='org.gnome.Shell@wayland.service.d/10-zygone-devkit.conf'
            elif [[ -f "$root/etc/systemd/user/org.gnome.Shell@wayland.service.d/10-zygone-nested.conf" ]]; then
                dropin='org.gnome.Shell@wayland.service.d/10-zygone-nested.conf'
            fi
            printf 'GNOME: mutter-devkit=%s  touch-shim=%s  drop-in=%s\n' \
                "$devkit" "$shim" "${dropin:-missing}"
            ;;
        niri)
            local niri_bin=false sat=false cfg=false user_home="${HOME:-}"
            [[ -x "$root/usr/bin/niri" ]] && niri_bin=true
            (command -v xwayland-satellite >/dev/null 2>&1 || [[ -x "$root/usr/bin/xwayland-satellite" ]]) && sat=true
            [[ -n "$user_home" && -f "$user_home/.config/niri/config.kdl" ]] && cfg=true
            printf 'Niri: /usr/bin/niri=%s  xwayland-satellite=%s  config.kdl=%s\n' \
                "$niri_bin" "$sat" "$cfg"
            ;;
        hyprland)
            local hypr_bin=false portal=false
            [[ -x "$root/usr/bin/Hyprland" ]] && hypr_bin=true
            if [[ -x "$root/usr/lib/xdg-desktop-portal-hyprland" || -x "$root/usr/libexec/xdg-desktop-portal-hyprland" ]]; then
                portal=true
            elif command -v pacman >/dev/null 2>&1 && pacman -Q xdg-desktop-portal-hyprland >/dev/null 2>&1; then
                portal=true
            elif command -v dpkg-query >/dev/null 2>&1 && dpkg-query -W -f='${db:Status-Status}' xdg-desktop-portal-hyprland 2>/dev/null | grep -Fqx installed; then
                portal=true
            elif command -v rpm >/dev/null 2>&1 && rpm -q zygone-hyprland >/dev/null 2>&1; then
                portal=true
            fi
            printf 'Hyprland: /usr/bin/Hyprland=%s  xdg-desktop-portal-hyprland=%s\n' \
                "$hypr_bin" "$portal"
            ;;
        mango)
            local mango_bin=false mmsg_bin=false cfg=false user_home="${HOME:-}"
            [[ -x "$root/usr/bin/mango" ]] && mango_bin=true
            [[ -x "$root/usr/bin/mmsg" ]] && mmsg_bin=true
            if [[ -n "$user_home" && -f "$user_home/.config/mango/config.conf" ]] || [[ -f "$root/etc/mango/config.conf" ]]; then
                cfg=true
            fi
            printf 'Mango: /usr/bin/mango=%s  /usr/bin/mmsg=%s  config.conf=%s\n' \
                "$mango_bin" "$mmsg_bin" "$cfg"
            ;;
        denial)
            local denial_bin=false deniald_bin=false shell_ok=false desktop_ok=false
            [[ -x "$root/usr/bin/denial-zygone" ]] && denial_bin=true
            [[ -x "$root/usr/lib/zygone-denial/wm/deniald" ]] && deniald_bin=true
            [[ -f "$root/usr/lib/zygone-denial/wm/shell/lib/libapp.so" && -f "$root/usr/lib/zygone-denial/wm/shell/lib/libflutter_engine.so" ]] && shell_ok=true
            if [[ -x "$root/usr/bin/denial-settings" && -x "$root/usr/bin/denial-polkit-agent" \
                && -x "$root/usr/bin/denial-portal" && -x "$root/usr/bin/denial-plugins" \
                && -x "$root/usr/lib/denial/dart-sdk/bin/dart" ]]; then
                desktop_ok=true
            fi
            printf 'Denial: /usr/bin/denial-zygone=%s  deniald=%s  flutter-shell=%s  desktop-apps=%s\n' \
                "$denial_bin" "$deniald_bin" "$shell_ok" "$desktop_ok"
            ;;
        kde|kde-mobile)
            local kscreen=false
            command -v kscreen-doctor >/dev/null 2>&1 && kscreen=true
            printf 'KDE: kscreen-doctor=%s\n' "$kscreen"
            ;;
    esac
}

zg_print_status_text() {
    local gpu_helper='' gpu_line='' conflicts_str
    zg_detect_system
    zg_read_desktop_config
    zg_probe_bridge
    zg_probe_env_conflicts
    zg_probe_session_and_audio
    zg_load_last_settings

    printf 'Droidspaces Zygone · %s · %s\n' "$ZG_SYSTEM_LABEL" "$ZG_ARCH"
    printf '%s: %s (%s)  |  %s: %s\n' \
        "$(zg_msg '桌面' 'Desktop')" "$(zg_desktop_label "$ZG_DESKTOP")" "$ZG_DESKTOP" \
        "$(zg_msg '显示后端' 'Display backend')" "${ZG_BACKEND:-unset}"
    printf '%s: %s (%s)\n' \
        "$(zg_msg 'Zygone 状态' 'Zygone state')" "$(zg_state_label)" "$ZG_STATE"
    printf '  %s: dir=%s  wayland-0=%s  control=%s  speaker=%s  env=%s\n' \
        "$ZYGONE_DIR" "$ZG_DIR_EXISTS" "$ZG_SOCKET_READY" "$ZG_CONTROL_READY" "$ZG_SPEAKER_READY" "$ZG_ENV_READY"
    printf '%s: enabled=%s  active=%s\n' \
        'desktop-session.service' "$ZG_SESSION_ENABLED" "$ZG_SESSION_ACTIVE"
    printf 'PipeWire: zygone.conf=%s  portal-rt-workaround=%s  running=%s  phone-sink=%s%s\n' \
        "$ZG_PW_ZYGONE_CONF" "$ZG_PW_PORTAL_CONF" "$ZG_PW_RUNNING" "$ZG_PW_PHONE_SINK" \
        "${ZG_PW_DEFAULT_SINK:+  default-sink=$ZG_PW_DEFAULT_SINK}"
    if [[ "$ZG_DESKTOP" == kde || "$ZG_DESKTOP" == kde-mobile ]]; then
        printf '  %s\n' "$(zg_msg \
            '提示：KDE 音量托盘需勾选“显示虚拟设备”才会显示 Phone 输出。' \
            'Tip: Enable "Show virtual devices" in KDE Plasma volume applet to see the Phone sink.')"
    fi
    if ((${#ZG_ENV_CONFLICTS[@]} > 0)); then
        conflicts_str="${ZG_ENV_CONFLICTS[*]}"
        printf '%s: %s\n' \
            "$(zg_msg '环境变量冲突（/etc/environment）' 'Environment conflicts (/etc/environment)')" \
            "$conflicts_str"
    else
        printf '%s: %s\n' \
            "$(zg_msg '环境变量冲突（/etc/environment）' 'Environment conflicts (/etc/environment)')" \
            "$(zg_msg '无' 'none')"
    fi
    printf 'GPU: droidspaces-gpu-group=%s  kgsl=%s  mali=%s  renderD128=%s\n' \
        "$ZG_GPU_GROUP" "$ZG_DEV_KGSL" "$ZG_DEV_MALI" "$ZG_DEV_DRM"
    if gpu_helper="$(zg_resolve_gpu_helper)"; then
        while IFS= read -r gpu_line; do
            [[ -n "$gpu_line" ]] && printf '  %s\n' "$gpu_line"
        done < <(DROIDSPACES_GPU_ENV_FILE="$ZYGONE_ENV_FILE" DROIDSPACES_DESKTOP_CONFIG="$ZYGONE_DESKTOP_CONFIG" bash "$gpu_helper" --status 2>/dev/null || true)
    fi
    zg_desktop_health_lines
}

zg_print_status_json() {
    local first=true item
    zg_detect_system
    zg_read_desktop_config
    zg_probe_bridge
    zg_probe_env_conflicts
    zg_probe_session_and_audio
    zg_load_last_settings

    printf '{"format":1,"system":'
    zg_json_string "$ZG_SYSTEM_ID:$ZG_SYSTEM_VERSION"
    printf ',"architecture":'
    zg_json_string "$ZG_ARCH"
    printf ',"desktop":'
    zg_json_string "$ZG_DESKTOP"
    printf ',"display_backend":'
    zg_json_string "${ZG_BACKEND:-}"
    printf ',"zygone":{"dir":'
    zg_json_string "$ZYGONE_DIR"
    printf ',"available":%s,"socket":%s,"control":%s,"speaker":%s,"env":%s,"state":' \
        "$ZG_DIR_EXISTS" "$ZG_SOCKET_READY" "$ZG_CONTROL_READY" "$ZG_SPEAKER_READY" "$ZG_ENV_READY"
    zg_json_string "$ZG_STATE"
    printf '},"session":{"enabled":'
    zg_json_string "$ZG_SESSION_ENABLED"
    printf ',"active":'
    zg_json_string "$ZG_SESSION_ACTIVE"
    printf '},"pipewire":{"zygone_conf":%s,"portal_rt_workaround":%s,"running":%s,"phone_sink":%s,"default_sink":' \
        "$ZG_PW_ZYGONE_CONF" "$ZG_PW_PORTAL_CONF" "$ZG_PW_RUNNING" "$ZG_PW_PHONE_SINK"
    zg_json_string "$ZG_PW_DEFAULT_SINK"
    printf '},"gpu":{"in_gpu_group":%s,"kgsl":%s,"mali":%s,"render_d128":%s},"env_conflicts":[' \
        "$ZG_GPU_GROUP" "$ZG_DEV_KGSL" "$ZG_DEV_MALI" "$ZG_DEV_DRM"
    for item in "${ZG_ENV_CONFLICTS[@]}"; do
        if [[ "$first" == true ]]; then first=false; else printf ','; fi
        zg_json_string "$item"
    done
    printf '],"last_sent":{"touchpad":'
    zg_json_string "$ZG_LAST_TOUCHPAD"
    printf ',"mouse":'
    zg_json_string "$ZG_LAST_MOUSE"
    printf ',"rotate":'
    zg_json_string "$ZG_LAST_ROTATE"
    printf ',"scale":'
    zg_json_string "$ZG_LAST_SCALE"
    printf ',"brightness":'
    zg_json_string "$ZG_LAST_BRIGHTNESS"
    printf ',"cutout":'
    zg_json_string "$ZG_LAST_CUTOUT"
    printf '}}\n'
}

zg_validate_switch_support() {
    local target="$1" distro_ok=false
    zg_detect_system
    zg_read_desktop_config

    case "$target" in
        anland-wayland|zygone-wayland) ;;
        *)
            printf '%s\n' "$(zg_msg \
                "不支持的目标显示后端：$target（仅支持 anland-wayland 或 zygone-wayland）。" \
                "Unsupported target display backend: $target (expected anland-wayland or zygone-wayland).")" >&2
            return 2
            ;;
    esac

    case "$ZG_ARCH" in
        aarch64|arm64) ;;
        *)
            printf '%s\n' "$(zg_msg \
                "双模式切换仅支持 ARM64/aarch64，当前架构为 $ZG_ARCH。" \
                "Backend switching requires ARM64/aarch64; current architecture is $ZG_ARCH.")" >&2
            return 1
            ;;
    esac

    case "$ZG_SYSTEM_ID:$ZG_SYSTEM_VERSION" in
        debian:13*|ubuntu:26.04*|fedora:43*|fedora:44*|fedora:45*|arch:*|archarm:*|archlinux:*)
            distro_ok=true
            ;;
    esac
    if [[ "$distro_ok" != true ]]; then
        printf '%s\n' "$(zg_msg \
            "当前发行版不支持此切换：${ZG_SYSTEM_LABEL}（支持 Debian 13、Ubuntu 26.04、Fedora 43/44/45、Arch Linux ARM）。" \
            "Unsupported distribution for backend switching: ${ZG_SYSTEM_LABEL} (supports Debian 13, Ubuntu 26.04, Fedora 43/44/45, Arch Linux ARM).")" >&2
        return 1
    fi

    case "$ZG_DESKTOP:$target" in
        kde:zygone-wayland|kde:anland-wayland|kde-mobile:zygone-wayland|kde-mobile:anland-wayland|gnome:zygone-wayland|gnome:anland-wayland|niri:zygone-wayland|niri:anland-wayland|hyprland:zygone-wayland|hyprland:anland-wayland|mango:zygone-wayland|mango:anland-wayland|denial:zygone-wayland|denial:anland-wayland)
            return 0
            ;;
        anland-next:*|none:*)
            printf '%s\n' "$(zg_msg \
                "桌面 ${ZG_DESKTOP} 不支持 Zygone 与双模式切换。" \
                "Desktop ${ZG_DESKTOP} does not support Zygone or dual-backend switching.")" >&2
            return 1
            ;;
        *)
            printf '%s\n' "$(zg_msg \
                "不支持的桌面与后端组合：${ZG_DESKTOP} -> ${target}。" \
                "Unsupported desktop/backend combination: ${ZG_DESKTOP} -> ${target}.")" >&2
            return 1
            ;;
    esac
}

zg_anland_component_installed() {
    local component="$1"
    [[ -s "$ZYGONE_COMPONENT_STATE_DIR/$component.version" ]] && return 0
    case "$component" in
        kde)
            case "$ZG_SYSTEM_ID" in
                debian|ubuntu) [[ -s /var/lib/anland-kde/apt-holds ]] && return 0 ;;
                fedora) grep -Fqx '# BEGIN anland-kde package holds' /etc/dnf/dnf.conf 2>/dev/null && return 0 ;;
                arch|archarm|archlinux)
                    grep -Eq '^[[:space:]]*IgnorePkg[[:space:]]*=.*(^|[[:space:]])kwin([[:space:]]|$)' /etc/pacman.conf 2>/dev/null && return 0
                    ;;
            esac
            ;;
        gnome)
            case "$ZG_SYSTEM_ID" in
                debian|ubuntu) [[ -s /var/lib/anland-gnome/apt-holds ]] && return 0 ;;
                fedora) grep -Fqx '# BEGIN anland-gnome package holds' /etc/dnf/dnf.conf 2>/dev/null && return 0 ;;
                arch|archarm|archlinux)
                    [[ -s /var/lib/anland-gnome/pacman-packages ]] && return 0
                    grep -Eq '^[[:space:]]*IgnorePkg[[:space:]]*=.*(^|[[:space:]])mutter([[:space:]]|$)' /etc/pacman.conf 2>/dev/null && return 0
                    ;;
            esac
            ;;
        niri)
            case "$ZG_SYSTEM_ID" in
                debian|ubuntu) dpkg-query -W -f='${db:Status-Status}' niri-anland 2>/dev/null | grep -Fqx installed && return 0 ;;
                fedora) rpm -q niri-anland >/dev/null 2>&1 && return 0 ;;
                arch|archarm|archlinux) pacman -Q niri-anland >/dev/null 2>&1 && return 0 ;;
            esac
            ;;
        hyprland)
            case "$ZG_SYSTEM_ID" in
                debian|ubuntu) [[ -s /var/lib/anland-hyprland/apt-holds ]] && return 0 ;;
                fedora) rpm -q hyprland-anland >/dev/null 2>&1 && return 0 ;;
                arch|archarm|archlinux) pacman -Q hyprland-anland >/dev/null 2>&1 && return 0 ;;
            esac
            ;;
        mango)
            case "$ZG_SYSTEM_ID" in
                debian|ubuntu) dpkg-query -W -f='${db:Status-Status}' mango-anland 2>/dev/null | grep -Fqx installed && return 0 ;;
                fedora) rpm -q mango-anland >/dev/null 2>&1 && return 0 ;;
                arch|archarm|archlinux) pacman -Q mango-anland >/dev/null 2>&1 && return 0 ;;
            esac
            ;;
        denial)
            case "$ZG_SYSTEM_ID" in
                debian|ubuntu) dpkg-query -W -f='${db:Status-Status}' denial 2>/dev/null | grep -Fqx installed && return 0 ;;
                fedora) rpm -q denial >/dev/null 2>&1 && return 0 ;;
                arch|archarm|archlinux) pacman -Q denial >/dev/null 2>&1 && return 0 ;;
            esac
            ;;
    esac
    return 1
}

zg_write_embedded_touch_shim_source() {
    local destination="$1"
    install -d -m 0755 -- "$(dirname -- "$destination")"
    cat > "$destination" <<'EOF'
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <stdarg.h>
#include <stddef.h>
#include <string.h>

/* libei: enum ei_device_capability */
#define EI_DEVICE_CAP_TOUCH 8
#define MAX_CAPS 15

typedef void (*ei_seat_caps_fn)(void *seat, ...);

static ei_seat_caps_fn resolve_next_symbol(const char *name) {
    void *sym = dlsym(RTLD_NEXT, name);
    ei_seat_caps_fn fn = NULL;

    if (sym != NULL) {
        memcpy(&fn, &sym, sizeof(fn));
    }
    return fn;
}

void ei_seat_unbind_capabilities(void *seat, ...) {
    int caps[MAX_CAPS];
    size_t n = 0;
    va_list ap;

    va_start(ap, seat);
    while (n < MAX_CAPS) {
        int cap = va_arg(ap, int);
        if (cap == 0) {
            break;
        }
        caps[n++] = cap;
    }
    va_end(ap);

    /*
     * Keep touch, pointer, and keyboard simultaneously bound in mutter-devkit
     * under Zygone instead of letting it unbind EI_DEVICE_CAP_TOUCH.
     */
    if (n == 1 && caps[0] == EI_DEVICE_CAP_TOUCH &&
        program_invocation_short_name != NULL &&
        strcmp(program_invocation_short_name, "mutter-devkit") == 0) {
        ei_seat_caps_fn real_bind = resolve_next_symbol("ei_seat_bind_capabilities");
        if (real_bind != NULL) {
            real_bind(seat, EI_DEVICE_CAP_TOUCH, (void *)0);
        }
        return;
    }

    ei_seat_caps_fn real_unbind = resolve_next_symbol("ei_seat_unbind_capabilities");
    if (real_unbind == NULL) {
        return;
    }

    switch (n) {
    case 0:
        real_unbind(seat, (void *)0);
        break;
    case 1:
        real_unbind(seat, caps[0], (void *)0);
        break;
    case 2:
        real_unbind(seat, caps[0], caps[1], (void *)0);
        break;
    case 3:
        real_unbind(seat, caps[0], caps[1], caps[2], (void *)0);
        break;
    case 4:
        real_unbind(seat, caps[0], caps[1], caps[2], caps[3], (void *)0);
        break;
    case 5:
        real_unbind(seat, caps[0], caps[1], caps[2], caps[3], caps[4], (void *)0);
        break;
    case 6:
        real_unbind(seat, caps[0], caps[1], caps[2], caps[3], caps[4], caps[5],
                    (void *)0);
        break;
    case 7:
        real_unbind(seat, caps[0], caps[1], caps[2], caps[3], caps[4], caps[5],
                    caps[6], (void *)0);
        break;
    case 8:
        real_unbind(seat, caps[0], caps[1], caps[2], caps[3], caps[4], caps[5],
                    caps[6], caps[7], (void *)0);
        break;
    default:
        for (size_t i = 0; i < n; i++) {
            real_unbind(seat, caps[i], (void *)0);
        }
        break;
    }
}
EOF
    chmod 0644 "$destination"
}

zg_compile_touch_shim() {
    local root="$ZYGONE_ROOT_PREFIX"
    local shim_src="$root/usr/local/share/droidspaces/zygone/mdk-touch-shim.c"
    local shim_so="$root/usr/local/lib/droidspaces/libmdk-touch-shim.so"
    local compiler='' temp_src=''

    if [[ ! -f "$shim_src" ]]; then
        temp_src="$(mktemp -t droidspaces-mdk-touch-shim.XXXXXXXX.c)" || return 1
        zg_write_embedded_touch_shim_source "$temp_src" || { rm -f -- "$temp_src"; return 1; }
        shim_src="$temp_src"
    fi

    install -d -m 0755 -- "$(dirname -- "$shim_so")" || { [[ -z "$temp_src" ]] || rm -f -- "$temp_src"; return 1; }

    if command -v gcc >/dev/null 2>&1; then
        compiler=gcc
    elif command -v cc >/dev/null 2>&1; then
        compiler=cc
    fi

    if [[ -n "$compiler" ]] &&
       printf '#include <dlfcn.h>\n#include <errno.h>\n' | "$compiler" -E - >/dev/null 2>&1; then
        "$compiler" -shared -fPIC -O2 -Wall -Wextra -o "$shim_so" "$shim_src" -ldl || {
            [[ -z "$temp_src" ]] || rm -f -- "$temp_src"
            return 1
        }
    else
        (
            set -euo pipefail
            local -a missing_pkgs=()
            local pkg
            case "$ZG_SYSTEM_ID" in
                debian|ubuntu)
                    export DEBIAN_FRONTEND=noninteractive
                    for pkg in gcc libc6-dev; do
                        dpkg-query -W -f='${Status}\n' "$pkg" 2>/dev/null | grep -q 'install ok installed' || missing_pkgs+=("$pkg")
                    done
                    # shellcheck disable=SC2329
                    cleanup_compiler() {
                        if ((${#missing_pkgs[@]} > 0)); then
                            apt-get purge -y "${missing_pkgs[@]}" || true
                            apt-get autoremove -y --purge || true
                        fi
                        apt-get clean || true
                    }
                    trap cleanup_compiler EXIT
                    if ((${#missing_pkgs[@]} > 0)); then
                        apt-get update
                        apt-get install -y --no-install-recommends "${missing_pkgs[@]}"
                    fi
                    ;;
                fedora)
                    for pkg in gcc glibc-devel; do
                        rpm -q "$pkg" >/dev/null 2>&1 || missing_pkgs+=("$pkg")
                    done
                    # shellcheck disable=SC2329
                    cleanup_compiler() {
                        if ((${#missing_pkgs[@]} > 0)); then
                            dnf remove -y "${missing_pkgs[@]}" || true
                        fi
                        dnf clean all || true
                    }
                    trap cleanup_compiler EXIT
                    if ((${#missing_pkgs[@]} > 0)); then
                        dnf install -y --setopt=install_weak_deps=False "${missing_pkgs[@]}"
                    fi
                    ;;
                arch|archarm|archlinux)
                    for pkg in gcc; do
                        pacman -Q "$pkg" >/dev/null 2>&1 || missing_pkgs+=("$pkg")
                    done
                    # shellcheck disable=SC2329
                    cleanup_compiler() {
                        if ((${#missing_pkgs[@]} > 0)); then
                            pacman -Rns --noconfirm "${missing_pkgs[@]}" || true
                        fi
                    }
                    trap cleanup_compiler EXIT
                    if ((${#missing_pkgs[@]} > 0)); then
                        pacman -S --noconfirm --needed "${missing_pkgs[@]}"
                    fi
                    ;;
                *)
                    printf '%s\n' "$(zg_msg "无法为发行版 $ZG_SYSTEM_ID 自动安装编译器。" "Cannot auto-install compiler for $ZG_SYSTEM_ID.")" >&2
                    exit 1
                    ;;
            esac
            if command -v gcc >/dev/null 2>&1; then compiler=gcc
            elif command -v cc >/dev/null 2>&1; then compiler=cc
            else exit 1; fi
            "$compiler" -shared -fPIC -O2 -Wall -Wextra -o "$shim_so" "$shim_src" -ldl
        ) || {
            [[ -z "$temp_src" ]] || rm -f -- "$temp_src"
            return 1
        }
    fi

    [[ -z "$temp_src" ]] || rm -f -- "$temp_src"
    [[ -s "$shim_so" ]] || return 1
    chmod 0755 "$shim_so"
}

zg_resolve_desktop_user() {
    local user=''
    if user="$(getent passwd 1000 2>/dev/null | cut -d: -f1)" && [[ -n "$user" ]]; then
        printf '%s' "$user"
        return 0
    fi
    if [[ -n "${SUDO_USER:-}" && "$SUDO_USER" != root ]]; then
        printf '%s' "$SUDO_USER"
        return 0
    fi
    if user="$(awk -F: '$3 >= 1000 && $3 < 65000 && $7 !~ /(nologin|false)$/ { print $1; exit }' /etc/passwd 2>/dev/null)" && [[ -n "$user" ]]; then
        printf '%s' "$user"
        return 0
    fi
    return 1
}

zg_ensure_niri_user_config() {
    local root="$ZYGONE_ROOT_PREFIX" user home_dir cfg_dir cfg_file template=''
    user="$(zg_resolve_desktop_user)" || return 0
    home_dir="$(getent passwd "$user" 2>/dev/null | cut -d: -f6)"
    [[ -n "$home_dir" && -d "$root$home_dir" ]] || return 0
    cfg_dir="$root$home_dir/.config/niri"
    cfg_file="$cfg_dir/config.kdl"
    [[ ! -e "$cfg_file" ]] || return 0

    for template in "$root/etc/niri/config.kdl" "$root/usr/local/share/droidspaces/niri/default-config.kdl"; do
        if [[ -s "$template" ]]; then
            install -Dm0644 -- "$template" "$cfg_file" || return 1
            if [[ -z "$root" ]]; then
                chown -R "$user:$user" "$root$home_dir/.config" 2>/dev/null || true
            fi
            return 0
        fi
    done

    install -d -m 0755 -- "$cfg_dir" || return 1
    cat > "$cfg_file" <<'EOF'
// Used when the RootFS has no system or package-provided Niri configuration.
hotkey-overlay {
    skip-at-startup
}

spawn-at-startup "waybar"

binds {
    Mod+Return { spawn "alacritty"; }
    Mod+D { spawn "fuzzel"; }
    Mod+Q { close-window; }
    Mod+H { focus-column-left; }
    Mod+L { focus-column-right; }
    Mod+J { focus-window-or-workspace-down; }
    Mod+K { focus-window-or-workspace-up; }
    Mod+Shift+H { move-column-left; }
    Mod+Shift+L { move-column-right; }
    Mod+Shift+J { move-window-down-or-to-workspace-down; }
    Mod+Shift+K { move-window-up-or-to-workspace-up; }
    Mod+1 { focus-workspace 1; }
    Mod+2 { focus-workspace 2; }
    Mod+3 { focus-workspace 3; }
    Mod+4 { focus-workspace 4; }
    Mod+F { maximize-column; }
    Mod+Shift+F { fullscreen-window; }
    Mod+V { toggle-window-floating; }
    Mod+Shift+E { quit; }
}
EOF
    chmod 0644 "$cfg_file"
    if [[ -z "$root" ]]; then
        chown -R "$user:$user" "$root$home_dir/.config" 2>/dev/null || true
    fi
}

zg_ensure_mango_user_config() {
    local root="$ZYGONE_ROOT_PREFIX" user home_dir cfg_dir cfg_file template=''
    user="$(zg_resolve_desktop_user)" || return 0
    home_dir="$(getent passwd "$user" 2>/dev/null | cut -d: -f6)"
    [[ -n "$home_dir" && -d "$root$home_dir" ]] || return 0
    cfg_dir="$root$home_dir/.config/mango"
    cfg_file="$cfg_dir/config.conf"
    [[ ! -e "$cfg_file" ]] || return 0

    for template in "$root/etc/mango/config.conf" "$root/etc/mango-anland/config.conf"; do
        if [[ -s "$template" ]]; then
            install -Dm0644 -- "$template" "$cfg_file" || return 1
            if [[ -z "$root" ]]; then
                chown -R "$user:$user" "$root$home_dir/.config" 2>/dev/null || true
            fi
            return 0
        fi
    done
}

zg_write_atomic_file() {
    local target="$1" mode="$2" content="$3" dir temporary
    dir="$(dirname -- "$target")"
    install -d -m 0755 -- "$dir" || return 1
    ds_operation_backup "$target" || return 1
    temporary="$(mktemp "$dir/.droidspaces-zygone.tmp.XXXXXXXX")" || return 1
    if ! printf '%s' "$content" > "$temporary" || ! chmod "$mode" "$temporary" || ! mv -f -- "$temporary" "$target"; then
        rm -f -- "$temporary"
        return 1
    fi
}

zg_pipewire_zygone_conf_content() {
    cat <<'EOF'
context.modules = [
  { name = libpipewire-module-pipe-tunnel
    args = {
      tunnel.mode = sink
      pipe.filename = "/run/zygone/speaker"
      audio.format = S16LE
      audio.rate = 48000
      audio.channels = 2
      audio.position = [ FL FR ]
      node.name = phone
      node.description = "Phone"
    }
    flags = [ ifexists nofail ]
  }
]
EOF
}

zg_pipewire_portal_conf_content() {
    cat <<'EOF'
# Without a working RTKit service, the Realtime portal may return a zero
# RTTimeUSecMax. PipeWire clients then set RLIMIT_RTTIME=0 and get SIGKILL.
# Skip this portal path; keep direct scheduling and RTKit fallback enabled.
# https://github.com/flatpak/xdg-desktop-portal/issues/2110
# https://github.com/flatpak/xdg-desktop-portal/pull/2139
module.rt.args = {
    rtportal.enabled = false
}
EOF
}

zg_start_desktop_session_content() {
    cat <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

config="${DROIDSPACES_DESKTOP_CONFIG:-/etc/droidspaces-desktop.conf}"
[[ -r "$config" ]] || { echo "缺少桌面配置文件：$config" >&2; exit 1; }
source "$config"

zygone_prep='while [ ! -S /run/zygone/wayland-0 ]; do sleep 0.5; done; set -a; [ -r /run/droidspaces.env ] && . /run/droidspaces.env; [ -r /run/zygone/env ] && . /run/zygone/env; set +a; export WAYLAND_DISPLAY="${WAYLAND_DISPLAY:-/run/zygone/wayland-0}"; unset ANLAND ANLAND_SOCKET ANLAND_DRM_DEVICE ANLAND_SKIP_IMPLICIT_SYNC_WAIT ANLAND_NO_DRM_DEVICE XWAYLAND_FORCE_SURFACELESS XWAYLAND_SURFACELESS_DEVICE'

anland_gpu_wrap() {
    local supports_no_drm="$1"
    shift
    local cmd='' arg escaped
    for arg in "$@"; do
        printf -v escaped '%q' "$arg"
        cmd+="${cmd:+ }$escaped"
    done
    # Run these checks inside the login shell. Each compositor/runtime owns its
    # capability marker under ${ANLAND_CAPABILITY_ROOT:-/usr/lib/anland}/<dir>/no-drm.
    # KWin keeps ANLAND_KWIN_GPU_DIR and its packaged gpu-profile.sh helper.
    if [[ $supports_no_drm == kwin ]]; then
        cat <<'KWIN_SESSION'
export ANLAND_BACKEND_SUPPORTS_NO_DRM=0
unset ANLAND_NO_DRM_DEVICE XWAYLAND_FORCE_SURFACELESS XWAYLAND_SURFACELESS_DEVICE
ds_kwin_dir=${ANLAND_KWIN_GPU_DIR:-${ANLAND_CAPABILITY_ROOT:-/usr/lib/anland}/kwin}
if [[ -f $ds_kwin_dir/gpu-profile.sh && ! -L $ds_kwin_dir/gpu-profile.sh && -r $ds_kwin_dir/gpu-profile.sh ]]; then
    export ANLAND_GPU_PROFILE_SCRIPT="$ds_kwin_dir/gpu-profile.sh"
    if [[ -f $ds_kwin_dir/no-drm && ! -L $ds_kwin_dir/no-drm && -r $ds_kwin_dir/no-drm && $(<"$ds_kwin_dir/no-drm") == 1 ]]; then
        export ANLAND_BACKEND_SUPPORTS_NO_DRM=1
    fi
fi
KWIN_SESSION
    elif [[ $supports_no_drm == hyprland || $supports_no_drm == mango || $supports_no_drm == gnome || $supports_no_drm == denial || $supports_no_drm == anland-session ]]; then
        cat <<CAP_SESSION
export ANLAND_BACKEND_SUPPORTS_NO_DRM=0
unset ANLAND_NO_DRM_DEVICE XWAYLAND_FORCE_SURFACELESS XWAYLAND_SURFACELESS_DEVICE
ds_cap_root=\${ANLAND_CAPABILITY_ROOT:-/usr/lib/anland}
ds_cap_dir="\$ds_cap_root/${supports_no_drm}"
ds_cap_profile="\$ds_cap_dir/gpu-profile.sh"
if [[ ! -f \$ds_cap_profile || -L \$ds_cap_profile || ! -r \$ds_cap_profile ]]; then
    ds_cap_profile="\${ANLAND_GPU_PROFILE_SCRIPT:-\$ds_cap_root/gpu-profile.sh}"
fi
if [[ -f \$ds_cap_profile && ! -L \$ds_cap_profile && -r \$ds_cap_profile ]]; then
    export ANLAND_GPU_PROFILE_SCRIPT="\$ds_cap_profile"
    if [[ -f \$ds_cap_dir/no-drm && ! -L \$ds_cap_dir/no-drm && -r \$ds_cap_dir/no-drm && \$(<"\$ds_cap_dir/no-drm") == 1 ]]; then
        export ANLAND_BACKEND_SUPPORTS_NO_DRM=1
    fi
fi
CAP_SESSION
    else
        printf 'export ANLAND_BACKEND_SUPPORTS_NO_DRM=%s\n' "$supports_no_drm"
    fi
    cat <<'GPU_SESSION'
ds_gpu_exec=${DROIDSPACES_GPU_SESSION_EXEC:-/usr/local/libexec/droidspaces/gpu-session-exec}
ds_gpu_profile=${ANLAND_GPU_PROFILE_SCRIPT:-/usr/lib/anland/gpu-profile.sh}
GPU_SESSION
    printf 'if [[ -x $ds_gpu_exec ]]; then exec "$ds_gpu_exec" -- %s; elif [[ -r $ds_gpu_profile ]]; then source "$ds_gpu_profile" && anland_gpu_profile_apply || exit 1; fi\nexec %s' "$cmd" "$cmd"
}

case "${DESKTOP:-}:${DISPLAY_BACKEND:-}" in
    none:x11) command_line='exit 0' ;;
    kde:x11) command_line='export DISPLAY="${DISPLAY:-:5}"; exec startplasma-x11' ;;
    kde:anland-wayland) command_line="$(anland_gpu_wrap kwin startplasma-wayland)" ;;
    kde:zygone-wayland) command_line="${zygone_prep}; exec startplasma-wayland" ;;
    kde-mobile:anland-wayland) command_line="$(anland_gpu_wrap kwin startplasmamobile)" ;;
    kde-mobile:zygone-wayland) command_line="${zygone_prep}; exec startplasmamobile" ;;
    gnome:anland-wayland) command_line="$(anland_gpu_wrap gnome gnome-session --session=gnome)" ;;
    gnome:zygone-wayland) command_line="${zygone_prep}; exec gnome-session --session=gnome" ;;
    # Anland Next 的会话本体就是包内的 anland-session（会话 D-Bus + wayland
    # 链接 + rootless Xwayland + mini-wm），不经过任何桌面环境。用 /usr/bin 下
    # 的系统路径，不依赖用户家目录里的副本；XDG_RUNTIME_DIR 由脚本自己算，
    # systemd 用户管理器不可用时它只告警继续，所以不需要用户级单元先起来。
    anland-next:anland-wayland) command_line="$(anland_gpu_wrap anland-session /usr/bin/anland-session)" ;;
    niri:anland-wayland) command_line="$(anland_gpu_wrap 1 /usr/bin/niri-anland)" ;;
    niri:zygone-wayland) command_line="${zygone_prep}; exec /usr/bin/niri" ;;
    hyprland:anland-wayland) command_line="$(anland_gpu_wrap hyprland /usr/bin/hyprland-anland)" ;;
    hyprland:zygone-wayland) command_line="${zygone_prep}; exec /usr/bin/Hyprland" ;;
    mango:anland-wayland) command_line="$(anland_gpu_wrap mango /usr/bin/mango-anland)" ;;
    mango:zygone-wayland) command_line="${zygone_prep}; export WLR_BACKENDS=wayland; exec /usr/bin/mango" ;;
    denial:anland-wayland) command_line="$(anland_gpu_wrap denial /usr/bin/denial-anland)" ;;
    denial:zygone-wayland) command_line="${zygone_prep}; exec /usr/bin/denial-zygone" ;;
    *)
        echo "不支持的桌面会话：${DESKTOP:-未设置}/${DISPLAY_BACKEND:-未设置}" >&2
        exit 1
        ;;
esac

if [[ "${DROIDSPACES_SESSION_DRY_RUN:-false}" == true ]]; then
    printf '%s\n' "$command_line"
    exit 0
fi

exec /bin/bash -lc "$command_line"
EOF
}

zg_update_desktop_config_file() {
    local target="$1" dir temporary
    dir="$(dirname -- "$ZYGONE_DESKTOP_CONFIG")"
    install -d -m 0755 -- "$dir" || return 1
    ds_operation_backup "$ZYGONE_DESKTOP_CONFIG" || return 1
    temporary="$(mktemp "$dir/.droidspaces-desktop.conf.tmp.XXXXXXXX")" || return 1
    if [[ -f "$ZYGONE_DESKTOP_CONFIG" ]]; then
        awk -v backend="$target" '
            /^DISPLAY_BACKEND=/ { if (!wrote++) print "DISPLAY_BACKEND=" backend; next }
            { print }
            END { if (!wrote) print "DISPLAY_BACKEND=" backend }
        ' "$ZYGONE_DESKTOP_CONFIG" > "$temporary" || { rm -f -- "$temporary"; return 1; }
    else
        printf 'DESKTOP=%s\nDISPLAY_BACKEND=%s\n' "$ZG_DESKTOP" "$target" > "$temporary" || { rm -f -- "$temporary"; return 1; }
    fi
    chmod 0644 "$temporary" && mv -f -- "$temporary" "$ZYGONE_DESKTOP_CONFIG" || { rm -f -- "$temporary"; return 1; }
}

zg_use_universal_gpu_management() {
    local root="$ZYGONE_ROOT_PREFIX"
    local policy_file="${DROIDSPACES_GPU_POLICY_FILE:-$root/etc/droidspaces/gpu.conf}"
    local selected_file="${DROIDSPACES_GPU_SELECTED_FILE:-$root/var/lib/droidspaces-gpu/selected.conf}"
    local dev_root="${DROIDSPACES_GPU_DEV_ROOT:-/dev}"
    dev_root="${dev_root%/}"
    [[ -n "$dev_root" ]] || dev_root=/dev

    if [[ -e "$policy_file" || -e "$selected_file" ]]; then
        return 0
    fi
    if [[ -e "$dev_root/mali0" && ! -e "$dev_root/kgsl-3d0" ]]; then
        return 0
    fi
    return 1
}

zg_update_environment_for_backend() {
    local target="$1" dir temporary line key value
    local cur_loader='' cur_gallium='' cur_fd_kgsl='' cur_qt=''
    local -a add_assignments=()
    local strip_pattern=''
    local universal_gpu=false

    dir="$(dirname -- "$ZYGONE_ENV_FILE")"
    install -d -m 0755 -- "$dir" || return 1
    ds_operation_backup "$ZYGONE_ENV_FILE" || return 1

    if [[ -f "$ZYGONE_ENV_FILE" && -r "$ZYGONE_ENV_FILE" ]]; then
        while IFS= read -r line || [[ -n "$line" ]]; do
            if [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Z0-9_]+)[[:space:]]*=[[:space:]]*(.*)$ ]]; then
                key="${BASH_REMATCH[2]}" value="${BASH_REMATCH[3]}"
                value="${value%"${value##*[![:space:]]}"}"
                value="${value#\"}"; value="${value%\"}"
                value="${value#\'}"; value="${value%\'}"
                case "$key" in
                    MESA_LOADER_DRIVER_OVERRIDE) cur_loader="$value" ;;
                    GALLIUM_DRIVER) cur_gallium="$value" ;;
                    FD_FORCE_KGSL) cur_fd_kgsl="$value" ;;
                    QT_QPA_PLATFORM) cur_qt="$value" ;;
                esac
            fi
        done < "$ZYGONE_ENV_FILE"
    fi

    temporary="$(mktemp "$dir/.environment.tmp.XXXXXXXX")" || return 1
    if [[ "$target" == zygone-wayland ]]; then
        strip_pattern='ANLAND|ANLAND_SOCKET|ANLAND_DRM_DEVICE|ANLAND_SKIP_IMPLICIT_SYNC_WAIT|ANLAND_NO_DRM_DEVICE|XWAYLAND_FORCE_SURFACELESS|XWAYLAND_SURFACELESS_DEVICE|ANLAND_PRESENT_BACKEND|WAYLAND_DISPLAY|GNOME_WAYLAND_DISPLAY|XWAYLAND_GBM_DEVICE|MESA_VK_DEVICE_SELECT_FORCE_DEFAULT_DEVICE|PULSE_SERVER|QT_QPA_PLATFORM|WLR_BACKENDS'
        if [[ "$cur_loader" == kgsl || "$cur_gallium" == kgsl ]]; then
            strip_pattern+='|GALLIUM_DRIVER|MESA_LOADER_DRIVER_OVERRIDE|FD_FORCE_KGSL|MESA_VK_DEVICE_SELECT_FORCE_DEFAULT_DEVICE_DRI3'
            add_assignments+=(
                'MESA_LOADER_DRIVER_OVERRIDE=kgsl'
                'FD_FORCE_KGSL=1'
            )
        elif [[ "$cur_loader" == zink || "$cur_gallium" == zink ]]; then
            strip_pattern+='|MESA_VK_DEVICE_SELECT_FORCE_DEFAULT_DEVICE_DRI3'
            add_assignments+=('MESA_VK_DEVICE_SELECT_FORCE_DEFAULT_DEVICE_DRI3=1')
        fi
        add_assignments+=('QT_QPA_PLATFORM="wayland;xcb"')
        if [[ "$ZG_DESKTOP" == mango ]]; then
            add_assignments+=(
                'XDG_SESSION_CLASS=user'
                'XDG_SESSION_TYPE=wayland'
                'XDG_CURRENT_DESKTOP=mango'
                'XDG_SESSION_DESKTOP=mango'
                'WLR_BACKENDS=wayland'
            )
        elif [[ "$ZG_DESKTOP" == denial ]]; then
            add_assignments+=(
                'XDG_SESSION_CLASS=user'
                'XDG_SESSION_TYPE=wayland'
                'XDG_CURRENT_DESKTOP=Denial'
                'XDG_SESSION_DESKTOP=Denial'
            )
        fi
    else
        strip_pattern='MESA_VK_DEVICE_SELECT_FORCE_DEFAULT_DEVICE_DRI3|WLR_BACKENDS'
        if zg_use_universal_gpu_management; then
            universal_gpu=true
            strip_pattern+='|ANLAND_DRM_DEVICE|ANLAND_SKIP_IMPLICIT_SYNC_WAIT|ANLAND_NO_DRM_DEVICE|XWAYLAND_FORCE_SURFACELESS|XWAYLAND_SURFACELESS_DEVICE|XWAYLAND_GBM_DEVICE|MESA_LOADER_DRIVER_OVERRIDE|GALLIUM_DRIVER|FD_FORCE_KGSL'
        fi
        case "$ZG_DESKTOP" in
            kde|kde-mobile)
                add_assignments+=(
                    'XCURSOR_SIZE=48'
                    'XDG_SESSION_CLASS=user'
                    'WAYLAND_DISPLAY=wayland-0'
                    'ANLAND=1'
                    'ANLAND_SOCKET=/run/display.sock'
                )
                if [[ "$universal_gpu" == false ]]; then
                    add_assignments+=(
                        'ANLAND_DRM_DEVICE=/dev/dri/renderD128'
                        'ANLAND_SKIP_IMPLICIT_SYNC_WAIT=1'
                    )
                    case "$ZG_SYSTEM_ID" in
                        arch|archarm|archlinux) add_assignments+=('XWAYLAND_GBM_DEVICE=/dev/dri/renderD128') ;;
                    esac
                fi
                ;;
            gnome)
                add_assignments+=(
                    'XDG_SESSION_CLASS=user'
                    'XCURSOR_SIZE=48'
                    'XDG_SESSION_TYPE=wayland'
                    'XDG_CURRENT_DESKTOP=GNOME'
                    'XDG_SESSION_DESKTOP=gnome'
                    'GNOME_SHELL_SESSION_MODE=gnome'
                    'WAYLAND_DISPLAY=wayland-anland'
                    'GNOME_WAYLAND_DISPLAY=wayland-anland'
                    'ANLAND=1'
                    'ANLAND_SOCKET=/run/display.sock'
                )
                if [[ "$universal_gpu" == false ]]; then
                    add_assignments+=('ANLAND_DRM_DEVICE=/dev/dri/renderD128')
                fi
                ;;
            niri)
                add_assignments+=(
                    'XDG_SESSION_CLASS=user'
                    'XDG_SESSION_TYPE=wayland'
                    'XDG_CURRENT_DESKTOP=niri'
                    'XDG_SESSION_DESKTOP=niri'
                    'ANLAND=1'
                    'ANLAND_PRESENT_BACKEND=legacy'
                    'ANLAND_SOCKET=/run/display.sock'
                )
                if [[ "$universal_gpu" == false ]]; then
                    add_assignments+=(
                        'ANLAND_DRM_DEVICE=/dev/dri/renderD128'
                        'ANLAND_SKIP_IMPLICIT_SYNC_WAIT=1'
                        'XWAYLAND_GBM_DEVICE=/dev/dri/renderD128'
                        'MESA_VK_DEVICE_SELECT_FORCE_DEFAULT_DEVICE=1'
                    )
                fi
                ;;
            hyprland)
                add_assignments+=(
                    'XDG_SESSION_CLASS=user'
                    'XDG_SESSION_TYPE=wayland'
                    'XDG_CURRENT_DESKTOP=Hyprland'
                    'XDG_SESSION_DESKTOP=Hyprland'
                    'ANLAND=1'
                    'ANLAND_PRESENT_BACKEND=legacy'
                    'ANLAND_SOCKET=/run/display.sock'
                )
                if [[ "$universal_gpu" == false ]]; then
                    add_assignments+=(
                        'ANLAND_DRM_DEVICE=/dev/dri/renderD128'
                        'ANLAND_SKIP_IMPLICIT_SYNC_WAIT=1'
                        'XWAYLAND_GBM_DEVICE=/dev/dri/renderD128'
                        'MESA_VK_DEVICE_SELECT_FORCE_DEFAULT_DEVICE=1'
                    )
                fi
                ;;
            mango)
                add_assignments+=(
                    'XDG_SESSION_CLASS=user'
                    'XDG_SESSION_TYPE=wayland'
                    'XDG_CURRENT_DESKTOP=mango'
                    'XDG_SESSION_DESKTOP=mango'
                    'ANLAND=1'
                    'ANLAND_PRESENT_BACKEND=legacy'
                    'ANLAND_SOCKET=/run/display.sock'
                )
                if [[ "$universal_gpu" == false ]]; then
                    add_assignments+=(
                        'ANLAND_DRM_DEVICE=/dev/dri/renderD128'
                        'ANLAND_SKIP_IMPLICIT_SYNC_WAIT=1'
                        'XWAYLAND_GBM_DEVICE=/dev/dri/renderD128'
                        'MESA_VK_DEVICE_SELECT_FORCE_DEFAULT_DEVICE=1'
                    )
                fi
                ;;
            denial)
                add_assignments+=(
                    'XDG_SESSION_CLASS=user'
                    'XDG_SESSION_TYPE=wayland'
                    'XDG_CURRENT_DESKTOP=Denial'
                    'XDG_SESSION_DESKTOP=Denial'
                    'ANLAND=1'
                    'ANLAND_PRESENT_BACKEND=legacy'
                    'ANLAND_SOCKET=/run/display.sock'
                )
                if [[ "$universal_gpu" == false ]]; then
                    add_assignments+=(
                        'ANLAND_DRM_DEVICE=/dev/dri/renderD128'
                        'ANLAND_SKIP_IMPLICIT_SYNC_WAIT=1'
                        'XWAYLAND_GBM_DEVICE=/dev/dri/renderD128'
                        'MESA_VK_DEVICE_SELECT_FORCE_DEFAULT_DEVICE=1'
                    )
                fi
                ;;
        esac
        if [[ -z "$cur_qt" ]]; then
            add_assignments+=('QT_QPA_PLATFORM="wayland;xcb"')
        fi
        if [[ "$universal_gpu" == false ]]; then
            if [[ "$cur_loader" == kgsl || "$cur_gallium" == kgsl ]]; then
                strip_pattern+='|MESA_LOADER_DRIVER_OVERRIDE|GALLIUM_DRIVER|FD_FORCE_KGSL'
                add_assignments+=(
                    'MESA_LOADER_DRIVER_OVERRIDE=kgsl'
                    'GALLIUM_DRIVER=kgsl'
                    'FD_FORCE_KGSL=1'
                )
            elif [[ "$ZG_DESKTOP" == niri || "$ZG_DESKTOP" == hyprland || "$ZG_DESKTOP" == mango || "$ZG_DESKTOP" == denial ]]; then
                if [[ -z "$cur_loader" && -z "$cur_gallium" ]]; then
                    add_assignments+=(
                        'MESA_LOADER_DRIVER_OVERRIDE=kgsl'
                        'GALLIUM_DRIVER=kgsl'
                        'FD_FORCE_KGSL=1'
                    )
                fi
            fi
        fi
        # Ensure updated Anland keys replace stale values cleanly.
        for line in "${add_assignments[@]}"; do
            key="${line%%=*}"
            case "$key" in
                QT_QPA_PLATFORM|XCURSOR_SIZE|XDG_SESSION_CLASS) ;;
                *) strip_pattern+="|$key" ;;
            esac
        done
    fi

    if [[ -f "$ZYGONE_ENV_FILE" ]]; then
        awk -v keys="$strip_pattern" '
            $0 ~ "^[[:space:]]*(export[[:space:]]+)?(" keys ")[[:space:]]*=" { next }
            { print }
        ' "$ZYGONE_ENV_FILE" > "$temporary" || { rm -f -- "$temporary"; return 1; }
    else
        : > "$temporary"
    fi

    for line in "${add_assignments[@]}"; do
        key="${line%%=*}"
        if ! grep -Eq "^[[:space:]]*(export[[:space:]]+)?${key}[[:space:]]*=" "$temporary"; then
            printf '%s\n' "$line" >> "$temporary" || { rm -f -- "$temporary"; return 1; }
        fi
    done

    chmod 0644 "$temporary" && mv -f -- "$temporary" "$ZYGONE_ENV_FILE" || { rm -f -- "$temporary"; return 1; }
}

zg_configure_gnome_dropin() {
    local target="$1" root="$ZYGONE_ROOT_PREFIX"
    local template_unit="$root/usr/lib/systemd/user/org.gnome.Shell@.service"
    local wayland_unit="$root/usr/lib/systemd/user/org.gnome.Shell@wayland.service"
    local d_template="$root/etc/systemd/user/org.gnome.Shell@.service.d"
    local d_wayland="$root/etc/systemd/user/org.gnome.Shell@wayland.service.d"

    if [[ "$target" == anland-wayland ]]; then
        local file
        for file in "$d_template/10-zygone-devkit.conf" \
            "$d_wayland/10-zygone-devkit.conf" \
            "$d_wayland/10-zygone-nested.conf"; do
            if [[ -e "$file" || -L "$file" ]]; then
                ds_operation_backup "$file" || return 1
                rm -f -- "$file" || return 1
            fi
        done
        rmdir -- "$d_template" 2>/dev/null || true
        rmdir -- "$d_wayland" 2>/dev/null || true
        return 0
    fi

    [[ "$ZG_DESKTOP" == gnome ]] || return 0
    if [[ -x "$root/usr/libexec/mutter-devkit" || -x "$root/usr/lib/mutter-devkit" ]]; then
        local dropin_dir exec_start dropin_content
        if [[ -f "$template_unit" ]]; then
            dropin_dir="$d_template"
            exec_start='/usr/bin/gnome-shell --mode=%i --devkit'
        elif [[ -f "$wayland_unit" ]]; then
            dropin_dir="$d_wayland"
            exec_start='/usr/bin/gnome-shell --devkit'
        else
            printf '%s\n' "$(zg_msg \
                '检测到 mutter-devkit，但未找到 GNOME Shell systemd 用户单元。' \
                'Found mutter-devkit but missing GNOME Shell systemd user unit.')" >&2
            return 1
        fi
        printf -v dropin_content '[Service]\nEnvironment=LD_PRELOAD=/usr/local/lib/droidspaces/libmdk-touch-shim.so\nExecStart=\nExecStart=%s\n' "$exec_start"
        zg_write_atomic_file "$dropin_dir/10-zygone-devkit.conf" 0644 "$dropin_content" || return 1
        if [[ -e "$d_wayland/10-zygone-nested.conf" ]]; then
            ds_operation_backup "$d_wayland/10-zygone-nested.conf" || return 1
            rm -f -- "$d_wayland/10-zygone-nested.conf" || return 1
        fi
    elif [[ -f "$wayland_unit" ]]; then
        local nested_content
        printf -v nested_content '[Service]\nExecStart=\nExecStart=/usr/bin/gnome-shell --nested --wayland\n'
        zg_write_atomic_file "$d_wayland/10-zygone-nested.conf" 0644 "$nested_content" || return 1
        if [[ -e "$d_wayland/10-zygone-devkit.conf" ]]; then
            ds_operation_backup "$d_wayland/10-zygone-devkit.conf" || return 1
            rm -f -- "$d_wayland/10-zygone-devkit.conf" || return 1
        fi
    elif [[ -f "$template_unit" ]]; then
        printf '%s\n' "$(zg_msg \
            '检测到 GNOME 50+，但缺少 mutter-devkit 可执行文件。' \
            'Detected GNOME 50+, but mutter-devkit binary is missing.')" >&2
        return 1
    fi
}

zg_upgrade_legacy_start_session() {
    local root="$ZYGONE_ROOT_PREFIX"
    local session_bin="$root/usr/local/bin/start-desktop-session"
    [[ -f "$session_bin" ]] || return 0
    if grep -Fq 'denial:zygone-wayland' "$session_bin" 2>/dev/null && grep -Fq 'gpu-session-exec' "$session_bin" 2>/dev/null; then
        return 0
    fi
    local content
    content="$(zg_start_desktop_session_content)"$'\n'
    zg_write_atomic_file "$session_bin" 0755 "$content"
}

zg_apply_config_transaction() (
    local op_name="$1" target="$2" root="$ZYGONE_ROOT_PREFIX"
    local pw_zygone="$root/etc/pipewire/pipewire.conf.d/zygone.conf"
    local pw_portal="$root/etc/pipewire/client.conf.d/90-droidspaces-portal-rt-workaround.conf"
    local content

    ds_operation_begin "$op_name" || return "$?"
    ds_operation_phase configuration || return 1

    if [[ "$op_name" == backend-switch ]]; then
        zg_update_desktop_config_file "$target" || return 1
    fi

    zg_update_environment_for_backend "$target" || return 1

    if [[ "$target" == zygone-wayland ]]; then
        content="$(zg_pipewire_zygone_conf_content)"$'\n'
        zg_write_atomic_file "$pw_zygone" 0644 "$content" || return 1
        content="$(zg_pipewire_portal_conf_content)"$'\n'
        zg_write_atomic_file "$pw_portal" 0644 "$content" || return 1
        zg_configure_gnome_dropin zygone-wayland || return 1
        zg_upgrade_legacy_start_session || return 1
    else
        if [[ -e "$pw_zygone" || -L "$pw_zygone" ]]; then
            ds_operation_backup "$pw_zygone" || return 1
            rm -f -- "$pw_zygone" || return 1
        fi
        zg_configure_gnome_dropin anland-wayland || return 1
    fi

    ds_operation_phase verify || return 1
    return 0
)

zg_source_flag() {
    case "${1,,}" in
        1|github) printf '%s' '--1' ;;
        2|proxy|gh-proxy) printf '%s' '--2' ;;
        3|cnb) printf '%s' '--3' ;;
        *) printf '' ;;
    esac
}

zg_phase1_to_zygone() {
    local installer='' root="$ZYGONE_ROOT_PREFIX"
    case "$ZG_DESKTOP" in
        kde|kde-mobile)
            if zg_anland_component_installed kde; then
                installer="$(zg_resolve_installer kde)" || {
                    printf '%s\n' "$(zg_msg '找不到 install-anland-kde 安装脚本。' 'Could not find install-anland-kde.')" >&2
                    return 1
                }
                "$installer" --uninstall || return 1
            fi
            ;;
        gnome)
            if zg_anland_component_installed gnome; then
                installer="$(zg_resolve_installer gnome)" || {
                    printf '%s\n' "$(zg_msg '找不到 install-anland-gnome 安装脚本。' 'Could not find install-anland-gnome.')" >&2
                    return 1
                }
                "$installer" --uninstall || return 1
            fi
            case "$ZG_SYSTEM_ID:$ZG_SYSTEM_VERSION" in
                ubuntu:26.04*)
                    if ! dpkg-query -W -f='${db:Status-Status}' mutter-dev-bin 2>/dev/null | grep -Fqx installed; then
                        DEBIAN_FRONTEND=noninteractive apt-get update && \
                            DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends mutter-dev-bin || return 1
                    fi
                    ;;
                fedora:43*|fedora:44*|fedora:45*)
                    if ! rpm -q mutter-devkit >/dev/null 2>&1; then
                        dnf install -y --setopt=install_weak_deps=False mutter-devkit || return 1
                    fi
                    ;;
                arch:*|archarm:*|archlinux:*)
                    if ! pacman -Q mutter-devkit >/dev/null 2>&1; then
                        pacman -S --noconfirm --needed mutter-devkit || return 1
                    fi
                    ;;
            esac
            if [[ -x "$root/usr/libexec/mutter-devkit" || -x "$root/usr/lib/mutter-devkit" ]]; then
                if [[ ! -s "$root/usr/local/lib/droidspaces/libmdk-touch-shim.so" ]]; then
                    zg_compile_touch_shim || return 1
                fi
            fi
            ;;
        niri)
            local zygone_installer='' src_flag=''
            local -a zygone_args=(niri)
            if zg_anland_component_installed niri; then
                installer="$(zg_resolve_installer niri)" || {
                    printf '%s\n' "$(zg_msg '找不到 install-anland-niri 安装脚本。' 'Could not find install-anland-niri.')" >&2
                    return 1
                }
                "$installer" --uninstall || return 1
            fi
            case "$ZG_SYSTEM_ID" in
                debian|ubuntu)
                    zygone_installer="$(zg_resolve_zygone_compositor_installer)" || {
                        printf '%s\n' "$(zg_msg '找不到 install-zygone-compositor 安装脚本，请先更新 TUI。' 'Could not find install-zygone-compositor; please update the TUI first.')" >&2
                        return 1
                    }
                    src_flag="$(zg_source_flag "$ZG_SOURCE")"
                    [[ -z "$src_flag" ]] || zygone_args+=("$src_flag")
                    "$zygone_installer" "${zygone_args[@]}" || return 1
                    ;;
                fedora)
                    dnf install -y --setopt=install_weak_deps=False niri xwayland-satellite || return 1
                    ;;
                arch|archarm|archlinux)
                    pacman -S --noconfirm --needed niri xwayland-satellite || return 1
                    ;;
                *) return 1 ;;
            esac
            zg_ensure_niri_user_config || return 1
            ;;
        hyprland)
            local zygone_installer='' src_flag=''
            local -a zygone_args=(hyprland)
            if zg_anland_component_installed hyprland; then
                installer="$(zg_resolve_installer hyprland)" || {
                    printf '%s\n' "$(zg_msg '找不到 install-anland-hyprland 安装脚本。' 'Could not find install-anland-hyprland.')" >&2
                    return 1
                }
                "$installer" --uninstall || return 1
            fi
            case "$ZG_SYSTEM_ID" in
                debian)
                    local bp_file="$root/etc/apt/sources.list.d/droidspaces-hyprland.sources"
                    if ! apt-get indextargets --no-release-info --format '$(RELEASE)' 'Identifier: Packages' 2>/dev/null | grep -Fxq trixie-backports; then
                        cat > "$bp_file" <<'EOF'
Types: deb
URIs: https://deb.debian.org/debian
Suites: trixie-backports
Components: main
Architectures: arm64
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
EOF
                    fi
                    DEBIAN_FRONTEND=noninteractive apt-get update && \
                        DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
                            xwayland qt6-wayland \
                            hyprland/trixie-backports xdg-desktop-portal-hyprland/trixie-backports \
                            hyprlauncher/trixie-backports \
                            libxkbcommon0/trixie-backports libxkbcommon-x11-0/trixie-backports || return 1
                    ;;
                ubuntu)
                    DEBIAN_FRONTEND=noninteractive apt-get update && \
                        DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
                            xwayland qt6-wayland hyprland xdg-desktop-portal-hyprland || return 1
                    ;;
                fedora)
                    zygone_installer="$(zg_resolve_zygone_compositor_installer)" || {
                        printf '%s\n' "$(zg_msg '找不到 install-zygone-compositor 安装脚本，请先更新 TUI。' 'Could not find install-zygone-compositor; please update the TUI first.')" >&2
                        return 1
                    }
                    src_flag="$(zg_source_flag "$ZG_SOURCE")"
                    [[ -z "$src_flag" ]] || zygone_args+=("$src_flag")
                    "$zygone_installer" "${zygone_args[@]}" || return 1
                    ;;
                arch|archarm|archlinux)
                    pacman -S --noconfirm --needed hyprland xdg-desktop-portal-hyprland xorg-xwayland || return 1
                    ;;
                *) return 1 ;;
            esac
            ;;
        mango)
            local zygone_installer='' src_flag=''
            local -a zygone_args=(mango)
            if zg_anland_component_installed mango; then
                installer="$(zg_resolve_installer mango)" || {
                    printf '%s\n' "$(zg_msg '找不到 install-anland-mango 安装脚本。' 'Could not find install-anland-mango.')" >&2
                    return 1
                }
                "$installer" --uninstall || return 1
            fi
            zygone_installer="$(zg_resolve_zygone_compositor_installer)" || {
                printf '%s\n' "$(zg_msg '找不到 install-zygone-compositor 安装脚本，请先更新 TUI。' 'Could not find install-zygone-compositor; please update the TUI first.')" >&2
                return 1
            }
            src_flag="$(zg_source_flag "$ZG_SOURCE")"
            [[ -z "$src_flag" ]] || zygone_args+=("$src_flag")
            "$zygone_installer" "${zygone_args[@]}" || return 1
            zg_ensure_mango_user_config || return 1
            ;;
        denial)
            local zygone_installer='' src_flag=''
            local -a zygone_args=(denial)
            if zg_anland_component_installed denial; then
                installer="$(zg_resolve_installer denial)" || {
                    printf '%s\n' "$(zg_msg '找不到 install-anland-denial 安装脚本。' 'Could not find install-anland-denial.')" >&2
                    return 1
                }
                "$installer" --uninstall || return 1
            fi
            zygone_installer="$(zg_resolve_zygone_compositor_installer)" || {
                printf '%s\n' "$(zg_msg '找不到 install-zygone-compositor 安装脚本，请先更新 TUI。' 'Could not find install-zygone-compositor; please update the TUI first.')" >&2
                return 1
            }
            src_flag="$(zg_source_flag "$ZG_SOURCE")"
            [[ -z "$src_flag" ]] || zygone_args+=("$src_flag")
            "$zygone_installer" "${zygone_args[@]}" || return 1
            ;;
        *) return 1 ;;
    esac
}

zg_phase1_to_anland() {
    local installer='' component="$ZG_DESKTOP" src_flag=''
    local -a args=()
    [[ "$component" == kde-mobile ]] && component='kde'

    if [[ "$ZG_DESKTOP" == gnome ]]; then
        case "$ZG_SYSTEM_ID" in
            fedora)
                if rpm -q mutter-devkit >/dev/null 2>&1; then
                    dnf remove -y mutter-devkit || return 1
                fi
                ;;
            arch|archarm|archlinux)
                if pacman -Q mutter-devkit >/dev/null 2>&1; then
                    pacman -R --noconfirm mutter-devkit || return 1
                fi
                ;;
            ubuntu)
                if dpkg-query -W -f='${db:Status-Status}' mutter-dev-bin 2>/dev/null | grep -Fqx installed; then
                    DEBIAN_FRONTEND=noninteractive apt-get remove -y mutter-dev-bin || return 1
                fi
                ;;
        esac
    fi

    if [[ "$ZG_DESKTOP" == hyprland && "$ZG_SYSTEM_ID" =~ ^(arch|archarm|archlinux)$ ]]; then
        if command -v pacman >/dev/null 2>&1 && ! pacman -T 'libdisplay-info.so=3-64' >/dev/null 2>&1; then
            printf '%s\n' "$(zg_msg \
                'Arch Hyprland Anland 包需要 libdisplay-info.so=3-64，但当前系统未满足该依赖；已中止切换以保护现有环境。' \
                'Arch Hyprland Anland packages require libdisplay-info.so=3-64, which is missing; aborting switch to protect the current system.')" >&2
            return 1
        fi
    fi

    if zg_uses_zygone_prebuilt_compositor && zg_zygone_compositor_installed "$ZG_DESKTOP"; then
        local zygone_installer=''
        zygone_installer="$(zg_resolve_zygone_compositor_installer)" || {
            printf '%s\n' "$(zg_msg '找不到 install-zygone-compositor 安装脚本，请先更新 TUI。' 'Could not find install-zygone-compositor; please update the TUI first.')" >&2
            return 1
        }
        "$zygone_installer" "$ZG_DESKTOP" --uninstall || return 1
    fi

    installer="$(zg_resolve_installer "$component")" || {
        printf '%s\n' "$(zg_msg "找不到 install-anland-$component 安装脚本。" "Could not find install-anland-$component.")" >&2
        return 1
    }
    src_flag="$(zg_source_flag "$ZG_SOURCE")"
    [[ -z "$src_flag" ]] || args+=("$src_flag")
    DROIDSPACES_ALLOW_BACKEND_SWITCH=1 DROIDSPACES_DESKTOP_CONFIG="$ZYGONE_DESKTOP_CONFIG" "$installer" "${args[@]}"
}

zg_print_android_instructions() {
    local target="$1"
    printf '\n'
    if [[ "$target" == zygone-wayland ]]; then
        printf '%b%s%b\n' "$ZG_GREEN" "$(zg_msg '已切换为 Zygone Wayland 模式！请同步 Android 端容器配置后重启容器：' 'Switched to Zygone Wayland! Sync Android Droidspaces settings and restart the container:')" "$ZG_RESET"
        printf '  1. %s\n' "$(zg_msg '关闭 Anland、Termux:X11 与 PulseAudio。' 'Disable Anland, Termux:X11, and PulseAudio.')"
        printf '  2. %s\n' "$(zg_msg '添加绑定挂载：/data/local/zygone/guest -> /run/zygone' 'Add bind mount: /data/local/zygone/guest -> /run/zygone')"
        printf '  3. %s\n' "$(zg_msg '确保宿主机 Zygone 守护进程正在运行，随后重启容器。' 'Ensure the host Zygone daemon is running, then restart the container.')"
    else
        printf '%b%s%b\n' "$ZG_GREEN" "$(zg_msg '已切换为 Anland Wayland 模式！请同步 Android 端容器配置后重启容器：' 'Switched to Anland Wayland! Sync Android Droidspaces settings and restart the container:')" "$ZG_RESET"
        printf '  1. %s\n' "$(zg_msg '开启 Anland（保持 Termux:X11 关闭）。' 'Enable Anland (keep Termux:X11 disabled).')"
        printf '  2. %s\n' "$(zg_msg '确认绑定挂载：/data/local/tmp/display_daemon.sock -> /run/display.sock' 'Confirm bind mount: /data/local/tmp/display_daemon.sock -> /run/display.sock')"
        printf '  3. %s\n' "$(zg_msg '确保宿主机 Anland 守护进程与 App 就绪，随后重启容器。' 'Ensure the host Anland daemon and App are ready, then restart the container.')"
    fi
}

zg_confirm() {
    local prompt="$1" answer=''
    [[ "$ZG_ASSUME_YES" == true ]] && return 0
    printf '%s [y/N]: ' "$prompt"
    IFS= read -r answer || return 1
    case "${answer,,}" in y|yes|1|是) return 0 ;; *) return 1 ;; esac
}

zg_run_as_root_self() {
    if ((EUID == 0)); then
        return 0
    fi
    if ! command -v sudo >/dev/null 2>&1; then
        printf '%s\n' "$(zg_msg '此操作需要 root 权限，且系统未安装 sudo。' 'Root privileges are required and sudo is not installed.')" >&2
        return 1
    fi
    sudo -- env \
        "DROIDSPACES_ZYGONE_DIR=$ZYGONE_DIR" \
        "DROIDSPACES_DESKTOP_CONFIG=$ZYGONE_DESKTOP_CONFIG" \
        "DROIDSPACES_GPU_ENV_FILE=$ZYGONE_ENV_FILE" \
        "DROIDSPACES_USER_STATE_DIR=$ZYGONE_STATE_DIR" \
        "DROIDSPACES_OS_RELEASE=$ZYGONE_OS_RELEASE" \
        "DROIDSPACES_ARCH=$ZG_ARCH" \
        "DROIDSPACES_ROOT_PREFIX=$ZYGONE_ROOT_PREFIX" \
        "DROIDSPACES_COMPONENT_STATE_DIR=$ZYGONE_COMPONENT_STATE_DIR" \
        "DROIDSPACES_INSTALLER_DIR=${DROIDSPACES_INSTALLER_DIR:-}" \
        "DS_UI_LANGUAGE=$DS_UI_LANGUAGE" \
        "NO_COLOR=${NO_COLOR:-}" \
        bash "$ZYGONE_SCRIPT_PATH" "$@"
}

zg_cmd_repair_config() {
    zg_detect_system
    zg_read_desktop_config
    if ((EUID != 0)) && [[ -z "${DROIDSPACES_ROOT_PREFIX:-}" && "$ZYGONE_ENV_FILE" == /etc/environment ]]; then
        local -a reexec=(--repair-config)
        [[ "$ZG_ASSUME_YES" == true ]] && reexec+=(--yes)
        zg_run_as_root_self "${reexec[@]}"
        return $?
    fi
    if ! zg_confirm "$(zg_msg '确认修复当前 Zygone 容器侧配置？' 'Repair container-side Zygone configuration now?')"; then
        return 0
    fi
    if [[ "$ZG_DESKTOP" == gnome ]]; then
        local root="$ZYGONE_ROOT_PREFIX"
        if [[ -x "$root/usr/libexec/mutter-devkit" || -x "$root/usr/lib/mutter-devkit" ]]; then
            if [[ ! -s "$root/usr/local/lib/droidspaces/libmdk-touch-shim.so" ]]; then
                zg_compile_touch_shim || return 1
            fi
        fi
    elif [[ "$ZG_DESKTOP" == niri ]]; then
        zg_ensure_niri_user_config || true
    elif [[ "$ZG_DESKTOP" == mango ]]; then
        zg_ensure_mango_user_config || true
    fi
    zg_apply_config_transaction zygone-repair zygone-wayland || return 1
    printf '%b%s%b\n' "$ZG_GREEN" "$(zg_msg 'Zygone 容器配置已修复。' 'Zygone container configuration repaired.')" "$ZG_RESET"
}

zg_cmd_switch_backend() {
    local target="$1"
    zg_validate_switch_support "$target" || return $?
    if [[ "$ZG_BACKEND" == "$target" ]]; then
        printf '%s\n' "$(zg_msg \
            "当前已处于 ${target} 模式；如需修复配置请运行 --repair-config。" \
            "Already using ${target}; run --repair-config to repair configuration.")"
        return 0
    fi
    if [[ "$ZG_DRY_RUN" == true ]]; then
        printf '%s\n' "$(zg_msg \
            "校验通过：可将 ${ZG_DESKTOP} (${ZG_SYSTEM_LABEL}/${ZG_ARCH}) 从 ${ZG_BACKEND:-unset} 切换为 ${target}。" \
            "Preflight passed: can switch ${ZG_DESKTOP} (${ZG_SYSTEM_LABEL}/${ZG_ARCH}) from ${ZG_BACKEND:-unset} to ${target}.")"
        return 0
    fi

    if ((EUID != 0)) && [[ -z "${DROIDSPACES_ROOT_PREFIX:-}" && "$ZYGONE_ENV_FILE" == /etc/environment ]]; then
        local -a reexec=(--switch-backend "$target")
        [[ -z "$ZG_SOURCE" ]] || reexec+=(--source "$ZG_SOURCE")
        [[ "$ZG_ASSUME_YES" == true ]] && reexec+=(--yes)
        zg_run_as_root_self "${reexec[@]}"
        return $?
    fi

    printf '%s\n' "$(zg_msg \
        "即将把 ${ZG_DESKTOP} 从 ${ZG_BACKEND:-unset} 切换为 ${target}（阶段 1：软件包；阶段 2：配置）。" \
        "Switching ${ZG_DESKTOP} from ${ZG_BACKEND:-unset} to ${target} (Phase 1: packages; Phase 2: config).")"
    if ! zg_confirm "$(zg_msg "确认切换到 ${target}？" "Proceed switching to ${target}?")"; then
        return 0
    fi

    # Phase 1: package & runtime changes WITHOUT holding ds_operation_begin.
    if [[ "$target" == zygone-wayland ]]; then
        zg_phase1_to_zygone || return 1
    else
        zg_phase1_to_anland || return 1
    fi

    # Phase 2: transactional config backup and atomic replacement.
    zg_apply_config_transaction backend-switch "$target" || return 1
    zg_print_android_instructions "$target"
}

# ── Interactive TUI helpers ──────────────────────────────────────────────────

zg_draw_begin() {
    ds_ui_size
    if [[ -t 1 && "${TERM:-dumb}" != dumb ]]; then printf '\033[2J\033[H'; fi
}

zg_line() {
    local color="${2:-}"
    printf '  %b%s%b\n' "$color" "$(ds_ui_fit "$1" "$((DS_UI_COLUMNS - 3))")" "$ZG_RESET"
}

zg_pause() {
    local unused=''
    printf '\n  %s' "$(zg_msg '按 Enter 继续...' 'Press Enter to continue...')"
    IFS= read -r unused || true
}

zg_read_choice() {
    local columns="$DS_UI_COLUMNS" rows="$DS_UI_ROWS" status
    printf '  %s: ' "$(zg_msg '请选择' 'Select')"
    while :; do
        IFS= read -r -t 0.2 ZG_CHOICE; status=$?
        ((status != 0)) || return 0
        ((status > 128)) || return 1
        ds_ui_size
        if [[ "$columns:$rows" != "$DS_UI_COLUMNS:$DS_UI_ROWS" || "$ZG_RESIZED" == true ]]; then
            ZG_RESIZED=false
            return 2
        fi
    done
}

zg_apply_and_report() {
    local key="$1" value="$2"
    printf '\n'
    if zg_send_setting "$key" "$value"; then
        zg_line "$(zg_msg "已下发：$key $value" "Sent: $key $value")" "$ZG_GREEN"
    fi
    zg_pause
}

zg_prompt_number_setting() {
    local key="$1" title="$2" hint="$3" presets="$4" min_val="$5" max_val="$6" choice=''
    zg_draw_begin
    zg_line "DROIDSPACES / Zygone / $title" "$ZG_BOLD$ZG_CYAN"
    zg_line "$hint" "$ZG_DIM"
    zg_line "$(zg_msg "预设：$presets  ·  允许范围：$min_val-$max_val" "Presets: $presets  ·  Range: $min_val-$max_val")"
    zg_line "$(zg_msg '[0] 取消返回' '[0] Cancel')"
    printf '\n  %s: ' "$(zg_msg '输入数值' 'Enter value')"
    IFS= read -r choice || return 0
    [[ -n "$choice" && "$choice" != 0 && "${choice,,}" != q ]] || return 0
    zg_apply_and_report "$key" "$choice"
}

zg_live_control_menu() {
    local read_status choice val
    while :; do
        zg_probe_bridge
        zg_load_last_settings
        zg_draw_begin
        zg_line "DROIDSPACES / Zygone / $(zg_msg '实时显示与输入控制' 'Live display & input control')" "$ZG_BOLD$ZG_CYAN"
        zg_line "$(zg_msg '状态' 'State'): $(zg_state_label)  ·  $ZYGONE_DIR/control" "$ZG_DIM"
        zg_line "$(zg_msg '注：以下值为上次由本 TUI 下发（宿主机悬浮菜单的修改不会回传）。' 'Note: Values below are last sent by this TUI (host overlay changes are not read back).')" "$ZG_DIM"
        printf '\n'
        zg_line "[1] $(zg_msg '触控板模式 (touchpad)' 'Touchpad mode (touchpad)')  [${ZG_LAST_TOUCHPAD:-?}]" "$ZG_CYAN"
        zg_line "[2] $(zg_msg '鼠标速度 (mouse 10-1000%)' 'Mouse speed (mouse 10-1000%)')  [${ZG_LAST_MOUSE:-?}]" "$ZG_CYAN"
        zg_line "[3] $(zg_msg '屏幕旋转 (rotate 0/90/180/270)' 'Rotate (rotate 0/90/180/270)')  [${ZG_LAST_ROTATE:-?}]" "$ZG_CYAN"
        zg_line "[4] $(zg_msg '显示缩放 (scale 50-300%)' 'Scale (scale 50-300%)')  [${ZG_LAST_SCALE:-?}]" "$ZG_CYAN"
        zg_line "[5] $(zg_msg '屏幕亮度 (brightness 1-100%)' 'Brightness (brightness 1-100%)')  [${ZG_LAST_BRIGHTNESS:-?}]" "$ZG_CYAN"
        zg_line "[6] $(zg_msg '挖孔区域 (cutout)' 'Camera cutout (cutout)')  [${ZG_LAST_CUTOUT:-?}]" "$ZG_CYAN"
        printf '\n'
        zg_line "$(zg_msg '[0] 返回' '[0] Back')"
        zg_read_choice; read_status=$?
        ((read_status != 2)) || continue
        ((read_status == 0)) || return 0
        choice="$ZG_CHOICE"
        case "${choice,,}" in
            0|q) return 0 ;;
            1)
                zg_draw_begin
                zg_line "[1] touchpad on  ($(zg_msg '触控板模式' 'Touchpad mode'))" "$ZG_CYAN"
                zg_line "[2] touchpad off ($(zg_msg '直接触控屏模式' 'Direct touchscreen mode'))" "$ZG_CYAN"
                zg_line "[0] $(zg_msg '返回' 'Back')"
                printf '  %s: ' "$(zg_msg '请选择' 'Select')"
                IFS= read -r val || continue
                case "$val" in 1) zg_apply_and_report touchpad on ;; 2) zg_apply_and_report touchpad off ;; esac
                ;;
            2)
                zg_prompt_number_setting mouse \
                    "$(zg_msg '鼠标速度' 'Mouse speed')" \
                    "$(zg_msg '同时作用于鼠标与触控板单指速度。' 'Controls both mouse and touchpad pointer speed.')" \
                    '60 / 100 / 150 / 200 / 300' 10 1000
                ;;
            3)
                zg_draw_begin
                zg_line "$(zg_msg '提示：请勿在 KDE/GNOME 桌面内部旋转屏幕，统一由 Zygone 控制。' 'Tip: Do not rotate inside KDE/GNOME settings; rotate here via Zygone.')" "$ZG_YELLOW"
                zg_line '[1] 0°   [2] 90°   [3] 180°   [4] 270°   [0] Back' "$ZG_CYAN"
                printf '  %s: ' "$(zg_msg '请选择' 'Select')"
                IFS= read -r val || continue
                case "$val" in
                    1|0) zg_apply_and_report rotate 0 ;;
                    2|90) zg_apply_and_report rotate 90 ;;
                    3|180) zg_apply_and_report rotate 180 ;;
                    4|270) zg_apply_and_report rotate 270 ;;
                esac
                ;;
            4)
                zg_prompt_number_setting scale \
                    "$(zg_msg '显示缩放' 'Display scale')" \
                    "$(zg_msg 'KWin 6.4+/GTK4/Qt6 支持锐利缩放；KWin 6.3 等建议 100% 或配合桌面 200%+75%。' 'KWin 6.4+/GTK4/Qt6 scale sharply; KWin 6.3 works best with 100% or desktop 200% + Zygone 75%.')" \
                    '75 / 100 / 125 / 150 / 175 / 200' 50 300
                ;;
            5)
                zg_prompt_number_setting brightness \
                    "$(zg_msg '屏幕亮度' 'Brightness')" \
                    "$(zg_msg '调整屏幕背光亮度百分比（1-100）。' 'Set screen backlight brightness percent (1-100).')" \
                    '20 / 40 / 60 / 80 / 100' 1 100
                ;;
            6)
                zg_draw_begin
                zg_line "[1] cutout on  ($(zg_msg '延伸至摄像头挖孔区' 'Extend into camera cutout'))" "$ZG_CYAN"
                zg_line "[2] cutout off ($(zg_msg '避开摄像头挖孔区' 'Avoid camera cutout'))" "$ZG_CYAN"
                zg_line "[0] $(zg_msg '返回' 'Back')"
                printf '  %s: ' "$(zg_msg '请选择' 'Select')"
                IFS= read -r val || continue
                case "$val" in 1) zg_apply_and_report cutout on ;; 2) zg_apply_and_report cutout off ;; esac
                ;;
        esac
    done
}

zg_session_action() {
    local action="$1"
    if ! command -v systemctl >/dev/null 2>&1; then
        zg_line "$(zg_msg '当前环境缺少 systemctl。' 'systemctl is not available in this environment.')" "$ZG_RED"
        zg_pause
        return 1
    fi
    if ((EUID == 0)); then
        systemctl "$action" desktop-session.service
    elif command -v sudo >/dev/null 2>&1; then
        sudo systemctl "$action" desktop-session.service
    else
        zg_line "$(zg_msg '需要 root 或 sudo 权限。' 'Root or sudo privileges are required.')" "$ZG_RED"
        zg_pause
        return 1
    fi
    zg_pause
}

zg_maintenance_menu() {
    local read_status choice gpu_helper=''
    while :; do
        zg_detect_system
        zg_read_desktop_config
        zg_probe_session_and_audio
        zg_draw_begin
        zg_line "DROIDSPACES / Zygone / $(zg_msg '会话与配置维护' 'Session & config maintenance')" "$ZG_BOLD$ZG_CYAN"
        zg_line "desktop-session.service: enabled=$ZG_SESSION_ENABLED  active=$ZG_SESSION_ACTIVE" "$ZG_DIM"
        printf '\n'
        zg_line "[1] $(zg_msg '重启桌面会话 (restart desktop-session.service)' 'Restart desktop-session.service')" "$ZG_CYAN"
        zg_line "[2] $(zg_msg '启动桌面会话 (start desktop-session.service)' 'Start desktop-session.service')" "$ZG_CYAN"
        zg_line "[3] $(zg_msg '停止桌面会话 (stop desktop-session.service)' 'Stop desktop-session.service')" "$ZG_CYAN"
        zg_line "[4] $(zg_msg '查看最近 50 行桌面会话日志' 'View last 50 lines of desktop-session log')" "$ZG_CYAN"
        zg_line "[5] $(zg_msg '一键修复 Zygone 容器配置' 'Repair Zygone container configuration')" "$ZG_CYAN"
        if [[ "$ZG_DESKTOP" == kde || "$ZG_DESKTOP" == kde-mobile ]] && command -v kscreen-doctor >/dev/null 2>&1; then
            zg_line "[6] $(zg_msg '重置 KDE 屏幕旋转 (kscreen-doctor output.1.rotation.normal)' 'Reset KDE rotation (kscreen-doctor output.1.rotation.normal)')" "$ZG_CYAN"
        fi
        if zg_uses_zygone_prebuilt_compositor; then
            zg_line "[7] $(zg_msg "更新/重装 Zygone 原版 $(zg_desktop_label "$ZG_DESKTOP") 预编译包" "Update/reinstall Zygone vanilla $(zg_desktop_label "$ZG_DESKTOP") package")" "$ZG_CYAN"
        fi
        zg_line "[G] $(zg_msg '打开 GPU 渲染路径配置' 'Open GPU rendering path settings')" "$ZG_CYAN"
        zg_line "[B] $(zg_msg '切换显示模式 (Anland ↔ Zygone)' 'Switch display backend (Anland ↔ Zygone)')" "$ZG_CYAN"
        printf '\n'
        zg_line "$(zg_msg '[0] 返回' '[0] Back')"
        zg_read_choice; read_status=$?
        ((read_status != 2)) || continue
        ((read_status == 0)) || return 0
        choice="$ZG_CHOICE"
        case "${choice,,}" in
            0|q) return 0 ;;
            1) zg_session_action restart ;;
            2) zg_session_action start ;;
            3) zg_session_action stop ;;
            4)
                zg_draw_begin
                if command -v journalctl >/dev/null 2>&1; then
                    journalctl -u desktop-session.service -n 50 --no-pager || true
                else
                    zg_line "$(zg_msg '当前环境缺少 journalctl。' 'journalctl is not available.')" "$ZG_RED"
                fi
                zg_pause
                ;;
            5) zg_cmd_repair_config; zg_pause ;;
            6)
                if [[ "$ZG_DESKTOP" == kde || "$ZG_DESKTOP" == kde-mobile ]] && command -v kscreen-doctor >/dev/null 2>&1; then
                    kscreen-doctor output.1.rotation.normal || true
                    zg_pause
                fi
                ;;
            7)
                if zg_uses_zygone_prebuilt_compositor; then
                    local zc_installer='' src_flag=''
                    local -a zc_args=("$ZG_DESKTOP")
                    if zc_installer="$(zg_resolve_zygone_compositor_installer)"; then
                        src_flag="$(zg_source_flag "$ZG_SOURCE")"
                        [[ -z "$src_flag" ]] || zc_args+=("$src_flag")
                        "$zc_installer" "${zc_args[@]}" || true
                    else
                        zg_line "$(zg_msg '找不到 install-zygone-compositor。' 'install-zygone-compositor was not found.')" "$ZG_RED"
                    fi
                    zg_pause
                fi
                ;;
            g)
                if gpu_helper="$(zg_resolve_gpu_helper)"; then
                    bash "$gpu_helper" || zg_pause
                else
                    zg_line "$(zg_msg '找不到 droidspaces-gpu。' 'droidspaces-gpu was not found.')" "$ZG_RED"
                    zg_pause
                fi
                ;;
            b) zg_switch_backend_menu ;;
        esac
    done
}

zg_switch_backend_menu() {
    local read_status choice target=''
    while :; do
        zg_detect_system
        zg_read_desktop_config
        zg_draw_begin
        zg_line "DROIDSPACES / $(zg_msg '切换显示模式' 'Switch display backend')" "$ZG_BOLD$ZG_CYAN"
        zg_line "$(zg_msg '当前桌面' 'Desktop'): $(zg_desktop_label "$ZG_DESKTOP") ($ZG_DESKTOP)"
        zg_line "$(zg_msg '当前后端' 'Current backend'): ${ZG_BACKEND:-unset}"
        printf '\n'
        zg_line "[1] $(zg_msg '切换为 Zygone Wayland（原版桌面/合成器）' 'Switch to Zygone Wayland (stock desktop/compositor)')" "$ZG_CYAN"
        zg_line "[2] $(zg_msg '切换为 Anland Wayland（Anland 补丁包）' 'Switch to Anland Wayland (Anland patched packages)')" "$ZG_CYAN"
        if [[ "$ZG_BACKEND" == zygone-wayland ]]; then
            zg_line "[3] $(zg_msg '仅修复当前 Zygone 容器配置' 'Repair current Zygone container config only')" "$ZG_CYAN"
        fi
        printf '\n'
        zg_line "$(zg_msg '[0] 返回' '[0] Back')"
        zg_read_choice; read_status=$?
        ((read_status != 2)) || continue
        ((read_status == 0)) || return 0
        choice="$ZG_CHOICE"
        case "${choice,,}" in
            0|q) return 0 ;;
            1) target=zygone-wayland ;;
            2) target=anland-wayland ;;
            3)
                if [[ "$ZG_BACKEND" == zygone-wayland ]]; then
                    zg_cmd_repair_config
                    zg_pause
                fi
                continue
                ;;
            *) continue ;;
        esac
        printf '\n'
        if [[ "$ZG_BACKEND" == "$target" ]]; then
            zg_line "$(zg_msg "当前已处于 ${target} 模式。" "Already in ${target} mode.")" "$ZG_YELLOW"
            if [[ "$target" == zygone-wayland ]] && zg_confirm "$(zg_msg '是否执行仅修复 Zygone 配置？' 'Repair Zygone configuration instead?')"; then
                zg_cmd_repair_config
            fi
            zg_pause
            continue
        fi
        zg_cmd_switch_backend "$target" || true
        zg_pause
    done
}

zg_main_menu() {
    local read_status choice gpu_helper=''
    ZG_RESIZED=false
    trap 'ZG_RESIZED=true' WINCH
    while :; do
        zg_detect_system
        zg_read_desktop_config
        zg_probe_bridge
        zg_probe_env_conflicts
        zg_draw_begin
        zg_line "DROIDSPACES / Zygone" "$ZG_BOLD$ZG_CYAN"
        zg_line "$(zg_msg '桌面' 'Desktop'): $(zg_desktop_label "$ZG_DESKTOP")  ·  $(zg_msg '后端' 'Backend'): ${ZG_BACKEND:-unset}" "$ZG_DIM"
        local state_color="$ZG_DIM"
        case "$ZG_STATE" in
            connected) state_color="$ZG_GREEN" ;;
            waiting_host) state_color="$ZG_YELLOW" ;;
        esac
        zg_line "$(zg_msg '桥接状态' 'Bridge state'): $(zg_state_label) ($ZYGONE_DIR)" "$state_color"
        if ((${#ZG_ENV_CONFLICTS[@]} > 0)); then
            zg_line "$(zg_msg '检测到环境变量冲突：' 'Env conflicts detected: ')${ZG_ENV_CONFLICTS[*]}" "$ZG_YELLOW"
        fi
        printf '\n'
        zg_line "[1] $(zg_msg '实时显示与输入控制（免 root，立即生效）' 'Live display & input control (rootless, immediate)')" "$ZG_CYAN"
        zg_line "[2] $(zg_msg '容器运行状态体检' 'Container health diagnostics')" "$ZG_CYAN"
        zg_line "[3] $(zg_msg '会话与配置维护' 'Session & config maintenance')" "$ZG_CYAN"
        zg_line "[4] $(zg_msg '切换显示模式 (Anland ↔ Zygone)' 'Switch display backend (Anland ↔ Zygone)')" "$ZG_CYAN"
        zg_line "[5] $(zg_msg 'GPU 渲染路径与 Zygone Mesa 选项' 'GPU rendering paths & Zygone Mesa options')" "$ZG_CYAN"
        printf '\n'
        zg_line "$(zg_msg '[0] 返回 / 退出' '[0] Back / Quit')"
        zg_read_choice; read_status=$?
        ((read_status != 2)) || continue
        ((read_status == 0)) || break
        choice="$ZG_CHOICE"
        case "${choice,,}" in
            0|q) break ;;
            1) zg_live_control_menu ;;
            2)
                zg_draw_begin
                zg_print_status_text
                zg_pause
                ;;
            3) zg_maintenance_menu ;;
            4|b) zg_switch_backend_menu ;;
            5|g)
                if gpu_helper="$(zg_resolve_gpu_helper)"; then
                    bash "$gpu_helper" || zg_pause
                else
                    zg_line "$(zg_msg '找不到 droidspaces-gpu。' 'droidspaces-gpu was not found.')" "$ZG_RED"
                    zg_pause
                fi
                ;;
        esac
    done
    trap - WINCH
}

zg_main() {
    local mode='menu' set_key='' set_value='' switch_target=''
    while (($# > 0)); do
        case "$1" in
            --status) mode='status'; shift ;;
            --json) mode='json'; shift ;;
            --set)
                (($# >= 3)) || { printf 'droidspaces-zygone: --set requires <key> <value>\n' >&2; return 2; }
                mode='set'; set_key="$2"; set_value="$3"; shift 3
                ;;
            --switch-backend)
                (($# >= 2)) || { printf 'droidspaces-zygone: --switch-backend requires <backend>\n' >&2; return 2; }
                mode='switch'; switch_target="$2"; shift 2
                ;;
            --switch-menu) mode='switch-menu'; shift ;;
            --repair-config) mode='repair'; shift ;;
            --source)
                (($# >= 2)) || { printf 'droidspaces-zygone: --source requires a value\n' >&2; return 2; }
                ZG_SOURCE="$2"; shift 2
                ;;
            --source=*) ZG_SOURCE="${1#*=}"; shift ;;
            --yes|-y) ZG_ASSUME_YES=true; shift ;;
            --dry-run) ZG_DRY_RUN=true; shift ;;
            --no-color) export NO_COLOR=1; shift ;;
            -h|--help) zg_usage; return 0 ;;
            *) printf 'droidspaces-zygone: unsupported option: %s\n' "$1" >&2; return 2 ;;
        esac
    done

    zg_init_colors
    case "$mode" in
        status) zg_print_status_text ;;
        json) zg_print_status_json ;;
        set) zg_send_setting "$set_key" "$set_value" ;;
        switch) zg_cmd_switch_backend "$switch_target" ;;
        switch-menu) zg_switch_backend_menu ;;
        repair) zg_cmd_repair_config ;;
        menu) zg_main_menu ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    zg_main "$@"
fi
