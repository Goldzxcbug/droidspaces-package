#!/usr/bin/env bash
set -uo pipefail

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

readonly TUI_VERSION="1.9"
readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
readonly SCRIPT_PATH="$SCRIPT_DIR/$(basename -- "${BASH_SOURCE[0]}")"
readonly DESKTOP_CONFIG="${DROIDSPACES_DESKTOP_CONFIG:-/etc/droidspaces-desktop.conf}"
readonly GPU_HELPER_LOCAL="$SCRIPT_DIR/droidspaces-gpu.sh"
readonly GPU_HELPER_INSTALLED="/usr/local/bin/droidspaces-gpu"
readonly VIDEO_HELPER_LOCAL="$SCRIPT_DIR/droidspaces-video.sh"
readonly VIDEO_HELPER_INSTALLED="/usr/local/bin/droidspaces-video.sh"
readonly ZYGONE_HELPER_LOCAL="$SCRIPT_DIR/droidspaces-zygone.sh"
readonly ZYGONE_HELPER_INSTALLED="/usr/local/bin/droidspaces-zygone"
readonly ZYGONE_DIR="${DROIDSPACES_ZYGONE_DIR:-/run/zygone}"
readonly FONTS_DIR="${DROIDSPACES_FONTS_DIR:-/usr/local/share/fonts/winefonts}"
readonly HANGOVER_CACHE_DIR="/var/cache/hangover-wine"
readonly HANGOVER_MANIFEST_NAME="hangover-wine-manifest"
readonly COMPONENT_STATE_DIR="${DROIDSPACES_COMPONENT_STATE_DIR:-/var/lib/droidspaces-tui/components}"
readonly COMPONENT_RELEASE_REPOSITORY="${DROIDSPACES_COMPONENT_REPOSITORY:-Goldzxcbug/droidspaces-package}"
readonly COMPONENT_GITHUB_DOWNLOAD_BASE="${DROIDSPACES_COMPONENT_GITHUB_BASE:-https://github.com/$COMPONENT_RELEASE_REPOSITORY/releases/download}"
readonly COMPONENT_PROXY_DOWNLOAD_BASE="${DROIDSPACES_COMPONENT_PROXY_BASE:-https://gh-proxy.com/https://github.com/$COMPONENT_RELEASE_REPOSITORY/releases/download}"
readonly COMPONENT_CNB_DOWNLOAD_BASE="${DROIDSPACES_COMPONENT_CNB_BASE:-https://cnb.cool/goldzxcbug/droidspaces-package/-/releases/download}"
readonly COMPONENT_MANIFEST_MAX_BYTES=$((1024 * 1024))
readonly COMPONENT_VERSION_TIMEOUT=10
readonly TUI_USER_CACHE_DIR="${DROIDSPACES_TUI_CACHE_DIR:-${XDG_CACHE_HOME:-${HOME:-/tmp}/.cache}/droidspaces-tui}"
readonly TUI_USER_CONFIG_DIR="${DROIDSPACES_TUI_CONFIG_DIR:-${XDG_CONFIG_HOME:-${HOME:-/tmp}/.config}/droidspaces-tui}"
readonly COMPONENT_CACHE_TTL="${DROIDSPACES_TUI_CACHE_TTL:-900}"
readonly INSTALLED_TUI_PATH="/usr/local/bin/droidspaces-tui"
readonly TUI_RELEASE_REPOSITORY="${DROIDSPACES_TUI_REPOSITORY:-Goldzxcbug/droidspaces-package}"
readonly TUI_RELEASE_TAG="Gold-bug-tui"
readonly TUI_BOOTSTRAP_NAME="install-tui.sh"
readonly TUI_MANIFEST_NAME="Gold-bug-tui-manifest"
readonly TUI_GITHUB_API_URL="${DROIDSPACES_TUI_API_URL:-https://api.github.com}"
readonly TUI_GITHUB_DOWNLOAD_BASE="${DROIDSPACES_TUI_GITHUB_BASE:-https://github.com/$TUI_RELEASE_REPOSITORY/releases/download}"
readonly TUI_PROXY_DOWNLOAD_BASE="${DROIDSPACES_TUI_PROXY_BASE:-https://gh-proxy.com/https://github.com/$TUI_RELEASE_REPOSITORY/releases/download}"
readonly TUI_CNB_DOWNLOAD_BASE="${DROIDSPACES_TUI_CNB_BASE:-https://cnb.cool/goldzxcbug/droidspaces-package/-/releases/download}"
readonly LINUXMIRRORS_SCRIPT_URL="https://linuxmirrors.cn/main.sh"

UI_LANG="en"
DOWNLOAD_SOURCE=""
SYSTEM_ID="unknown"
SYSTEM_VERSION=""
SYSTEM_LABEL="Unknown Linux"
ARCHITECTURE="unknown"
CACHE_ACTION=""
STATUS_OUTPUT=""
INTERNAL_TOOL=""
declare -a INTERNAL_ARGUMENTS=()
FORCE_COMPONENT_REFRESH=false
UI_RESIZED=false
UPDATE_WORK_DIR=""
UPDATE_UPDATER_PATH=""
MIRROR_WORK_DIR=""
COMPONENT_VERSION_WORK_DIR=""
COMPONENT_VERSION_DEADLINE=0
COMPONENT_STATUS_CHANGED=false
COMPONENT_REFRESH_REQUIRED=false
SPINNER_INDEX=0
DESKTOP_PROFILE=""
DESKTOP_COMPONENT=""
DESKTOP_COMPONENT_LABEL=""
DESKTOP_COMPONENT_MODE="choose"
DISPLAY_BACKEND=""
ZYGONE_AVAILABLE=false
ZYGONE_SOCKET_READY=false
ZYGONE_CONTROL_READY=false
ZYGONE_SPEAKER_READY=false
ZYGONE_STATE="unmounted"
MENU_INPUT_BUFFER=""
MENU_CHOICE=""
MENU_ESCAPE_SEQUENCE=""
MENU_TTY_ECHO_DISABLED=false
DYNAMIC_MENU_DRAWN=false
UI_WIDTH=76
UI_ROWS=24
UI_CHAR_WIDTH=1
UI_TEXT_WIDTH=0
UI_ERASE=""

readonly -a COMPONENT_NAMES=(mesa hangover fonts mission-center kde gnome niri hyprland mango denial anland-next
    zygone-kde zygone-gnome zygone-niri zygone-hyprland zygone-mango zygone-denial)
readonly -a SPINNER_FRAMES=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
declare -A COMPONENT_CURRENT_VERSIONS=()
declare -A COMPONENT_UPSTREAM_VERSIONS=()
declare -A COMPONENT_UPSTREAM_COMMITS=()
declare -A COMPONENT_VERSION_PIDS=()
declare -A COMPONENT_INSTALLED=()
declare -A COMPONENT_QUERY_STATUS=()
declare -A COMPONENT_QUERY_REASON=()
declare -A COMPONENT_CHECKED_AT=()
declare -A COMPONENT_REFRESHING=()
declare -A COMPONENT_DRIFT=()
declare -A COMPONENT_RECORD_STATUS=()

COLOR_RESET=""
COLOR_BOLD=""
COLOR_BLUE=""
COLOR_CYAN=""
COLOR_GREEN=""
COLOR_YELLOW=""
COLOR_LIGHT_YELLOW=""
COLOR_RED=""
COLOR_DIM=""

detect_language() {
    local locale_name="${LC_ALL:-${LC_MESSAGES:-${LANG:-C}}}"
    locale_name="${locale_name,,}"
    [[ "$locale_name" == zh* ]] && UI_LANG="zh"
    return 0
}

set_default_download_source() {
    [[ -z "$DOWNLOAD_SOURCE" ]] || return 0
    local saved_source=""
    if [[ -f "$TUI_USER_CONFIG_DIR/source" && ! -L "$TUI_USER_CONFIG_DIR/source" ]]; then
        IFS= read -r saved_source < "$TUI_USER_CONFIG_DIR/source" || true
        case "$saved_source" in auto|1|2|3) DOWNLOAD_SOURCE="$saved_source"; return ;; esac
    fi
    if [[ "$UI_LANG" == "zh" ]]; then
        DOWNLOAD_SOURCE="3"
    else
        DOWNLOAD_SOURCE="1"
    fi
}

msg() {
    if [[ "$UI_LANG" == "zh" ]]; then
        printf '%s' "$1"
    else
        printf '%s' "$2"
    fi
}

die() {
    printf 'droidspaces-tui: %s\n' "$(msg "$1" "$2")" >&2
    exit 1
}

usage() {
    cat <<EOF
$(msg '用法' 'Usage'): $0 [$(msg '选项' 'options')]

  --source auto|github|proxy|cnb
                       $(msg '设置初始下载源' 'Set the initial download source')
  --clean-cache manifest|all
                       $(msg '清理 Hangover 清单或全部下载缓存' 'Clean the Hangover manifest or all downloads')
  --refresh            $(msg '忽略查询缓存并刷新' 'Refresh without using the cache TTL')
  --status             $(msg '输出组件诊断状态（无需终端）' 'Print component status without a terminal')
  --json               $(msg '以 JSON 输出诊断状态' 'Print diagnostic status as JSON')
  --no-color           $(msg '关闭彩色输出' 'Disable colored output')
  -h, --help           $(msg '显示此帮助' 'Show this help')
EOF
}

set_download_source_name() {
    case "${1,,}" in
        auto) DOWNLOAD_SOURCE="auto" ;;
        github|1) DOWNLOAD_SOURCE="1" ;;
        proxy|gh-proxy|2) DOWNLOAD_SOURCE="2" ;;
        cnb|3) DOWNLOAD_SOURCE="3" ;;
        *)
            die "不支持的下载源：$1" "Unsupported download source: $1"
            ;;
    esac
}

parse_arguments() {
    while (($# > 0)); do
        case "$1" in
            --source)
                (($# >= 2)) || die "--source 缺少参数。" "--source requires a value."
                set_download_source_name "$2"
                shift 2
                ;;
            --source=*)
                set_download_source_name "${1#*=}"
                shift
                ;;
            --clean-cache)
                (($# >= 2)) || die "--clean-cache 缺少参数。" "--clean-cache requires a value."
                CACHE_ACTION="$2"
                shift 2
                ;;
            --clean-cache=*)
                CACHE_ACTION="${1#*=}"
                shift
                ;;
            --internal-tool)
                (($# >= 2)) || die '内部工具缺少参数。' 'Internal tool requires an action.'
                INTERNAL_TOOL="$2"; shift 2; INTERNAL_ARGUMENTS=("$@"); break ;;
            --refresh) FORCE_COMPONENT_REFRESH=true; shift ;;
            --status) STATUS_OUTPUT=text; shift ;;
            --json) STATUS_OUTPUT=json; shift ;;
            --no-color)
                export NO_COLOR=1
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                die "不支持的参数：$1" "Unsupported option: $1"
                ;;
        esac
    done
}

validate_cache_action() {
    case "$CACHE_ACTION" in
        ""|manifest|all) ;;
        *)
            die "不支持的缓存清理范围：$CACHE_ACTION" \
                "Unsupported cache-cleaning scope: $CACHE_ACTION"
            ;;
    esac
}

init_colors() {
    if [[ -t 1 && "${TERM:-dumb}" != "dumb" && -z "${NO_COLOR:-}" ]]; then
        COLOR_RESET=$'\033[0m'
        COLOR_BOLD=$'\033[1m'
        COLOR_BLUE=$'\033[94m'
        COLOR_CYAN=$'\033[36m'
        COLOR_GREEN=$'\033[32m'
        COLOR_YELLOW=$'\033[33m'
        COLOR_LIGHT_YELLOW=$'\033[93m'
        COLOR_RED=$'\033[31m'
        COLOR_DIM=$'\033[2m'
    fi
}

detect_system() {
    if [[ -r /etc/os-release ]]; then
        local ID="" VERSION_ID="" PRETTY_NAME=""
        # shellcheck disable=SC1091
        source /etc/os-release
        SYSTEM_ID="${ID,,}"
        # ArmadaOS (ID=armada*, Fedora based) counts as Fedora. Its ID/VERSION_ID
        # may carry a build suffix, so keep the leading digits only and fall back
        # to 44 when the value is not a plain release number.
        if [[ "$SYSTEM_ID" == armada* ]]; then
            SYSTEM_ID="fedora"
            SYSTEM_VERSION="${VERSION_ID%%[!0-9]*}"
            [[ "$SYSTEM_VERSION" =~ ^[0-9]{2}$ ]] || SYSTEM_VERSION="44"
        else
            SYSTEM_VERSION="$VERSION_ID"
        fi
        SYSTEM_LABEL="${PRETTY_NAME:-${ID:-Unknown Linux}${VERSION_ID:+ $VERSION_ID}}"
    fi
    ARCHITECTURE="$(uname -m 2>/dev/null || printf 'unknown')"
}

set_desktop_component() {
    DESKTOP_PROFILE="$1"
    DESKTOP_COMPONENT=""
    DESKTOP_COMPONENT_LABEL=""
    DESKTOP_COMPONENT_MODE="choose"
    case "$DESKTOP_PROFILE" in
        kde|kde-mobile)
            DESKTOP_COMPONENT="kde"
            DESKTOP_COMPONENT_LABEL="Anland KDE (KWin/Xwayland)"
            DESKTOP_COMPONENT_MODE="direct"
            ;;
        niri)
            DESKTOP_COMPONENT="niri"
            DESKTOP_COMPONENT_LABEL="Anland Niri (Niri/Xwayland)"
            DESKTOP_COMPONENT_MODE="direct"
            ;;
        hyprland|mango|denial)
            DESKTOP_COMPONENT="$DESKTOP_PROFILE"
            DESKTOP_COMPONENT_LABEL="Anland ${DESKTOP_PROFILE^}"
            DESKTOP_COMPONENT_MODE="direct"
            ;;
        gnome)
            DESKTOP_COMPONENT="gnome"
            DESKTOP_COMPONENT_LABEL="Anland GNOME (Mutter/Xwayland)"
            DESKTOP_COMPONENT_MODE="direct"
            ;;
        anland-next)
            DESKTOP_COMPONENT="anland-next"
            DESKTOP_COMPONENT_LABEL="Anland Next session"
            DESKTOP_COMPONENT_MODE="direct"
            ;;
    esac
}

desktop_profile_label() {
    case "$1" in
        kde) printf 'KDE' ;;
        kde-mobile) printf 'KDE mobile' ;;
        gnome) printf 'GNOME' ;;
        niri) printf 'Niri' ;;
        hyprland) printf 'Hyprland' ;;
        mango) printf 'Mango' ;;
        denial) printf 'Denial' ;;
        anland-next) printf 'Anland Next' ;;
        *) printf '%s' "$1" ;;
    esac
}

detect_zygone_bridge() {
    ZYGONE_AVAILABLE=false
    ZYGONE_SOCKET_READY=false
    ZYGONE_CONTROL_READY=false
    ZYGONE_SPEAKER_READY=false
    ZYGONE_STATE="unmounted"
    if [[ -d "$ZYGONE_DIR" ]]; then
        ZYGONE_AVAILABLE=true
        [[ -S "$ZYGONE_DIR/wayland-0" ]] && ZYGONE_SOCKET_READY=true
        [[ -p "$ZYGONE_DIR/control" && -w "$ZYGONE_DIR/control" ]] && ZYGONE_CONTROL_READY=true
        [[ -p "$ZYGONE_DIR/speaker" ]] && ZYGONE_SPEAKER_READY=true
        if [[ "$ZYGONE_SOCKET_READY" == true && "$ZYGONE_CONTROL_READY" == true ]]; then
            ZYGONE_STATE="connected"
        else
            ZYGONE_STATE="waiting_host"
        fi
    fi
}

zygone_status_display() {
    case "$ZYGONE_STATE" in
        connected) printf '%b%s%b' "$COLOR_GREEN" "$(msg '已连接' 'Connected')" "$COLOR_RESET" ;;
        waiting_host) printf '%b%s%b' "$COLOR_YELLOW" "$(msg '等待宿主机' 'Waiting for host')" "$COLOR_RESET" ;;
        *) printf '%b%s%b' "$COLOR_DIM" "$(msg '未挂载' 'Not mounted')" "$COLOR_RESET" ;;
    esac
}

detect_desktop_component() {
    local line desktop="" backend="" desktop_lines=0 backend_lines=0

    set_desktop_component none
    DISPLAY_BACKEND=""
    detect_zygone_bridge

    if [[ -e "$DESKTOP_CONFIG" || -L "$DESKTOP_CONFIG" ]]; then
        if [[ -f "$DESKTOP_CONFIG" && ! -L "$DESKTOP_CONFIG" && -r "$DESKTOP_CONFIG" ]]; then
            while IFS= read -r line || [[ -n "$line" ]]; do
                case "$line" in
                    DESKTOP=*)
                        desktop="${line#DESKTOP=}"
                        desktop="${desktop%"${desktop##*[![:space:]]}"}"
                        desktop="${desktop#\"}"; desktop="${desktop%\"}"
                        desktop="${desktop#\'}"; desktop="${desktop%\'}"
                        ((desktop_lines += 1))
                        ;;
                    DISPLAY_BACKEND=*)
                        backend="${line#DISPLAY_BACKEND=}"
                        backend="${backend%"${backend##*[![:space:]]}"}"
                        backend="${backend#\"}"; backend="${backend%\"}"
                        backend="${backend#\'}"; backend="${backend%\'}"
                        ((backend_lines += 1))
                        ;;
                esac
            done < "$DESKTOP_CONFIG"
            if ((backend_lines == 1)); then
                case "$backend" in
                    x11|anland-wayland|zygone-wayland) DISPLAY_BACKEND="$backend" ;;
                esac
            fi
            if ((desktop_lines == 1)) && \
                [[ "$desktop" =~ ^(none|[a-z][a-z0-9-]*)$ ]]; then
                set_desktop_component "$desktop"
            fi
        fi
        if [[ "$DISPLAY_BACKEND" == zygone-wayland ]]; then
            DESKTOP_COMPONENT_LABEL="Zygone $(desktop_profile_label "$DESKTOP_PROFILE")"
            DESKTOP_COMPONENT="zygone-${DESKTOP_PROFILE%-mobile}"
            if component_supported "$DESKTOP_COMPONENT"; then
                DESKTOP_COMPONENT_MODE="direct"
            else
                DESKTOP_COMPONENT=""
                DESKTOP_COMPONENT_MODE="zygone-control"
            fi
        elif [[ "$DISPLAY_BACKEND" == x11 ]]; then
            DESKTOP_COMPONENT=""
            DESKTOP_COMPONENT_LABEL=""
            DESKTOP_COMPONENT_MODE="choose"
        fi
        return
    fi

    # Compatibility for RootFS images built before the desktop config existed.
    if managed_component_installed kde; then
        set_desktop_component kde
    elif managed_component_installed niri; then
        set_desktop_component niri
    elif managed_component_installed gnome; then
        set_desktop_component gnome
    elif managed_component_installed hyprland; then
        set_desktop_component hyprland
    elif managed_component_installed mango; then
        set_desktop_component mango
    elif managed_component_installed denial; then
        set_desktop_component denial
    elif managed_component_installed anland-next; then
        set_desktop_component anland-next
    else
        set_desktop_component none
    fi
}

clear_screen() {
    if [[ -t 1 && "${TERM:-dumb}" != "dumb" ]]; then
        printf '\033[2J\033[H'
    else
        printf '\n'
    fi
}

begin_dynamic_menu() {
    MENU_INPUT_BUFFER=""
    MENU_CHOICE=""
    MENU_ESCAPE_SEQUENCE=""
    DYNAMIC_MENU_DRAWN=false
}

dynamic_ui_supported() {
    [[ -t 0 && -t 1 && "${TERM:-dumb}" != "dumb" ]]
}

disable_dynamic_menu_echo() {
    [[ "$MENU_TTY_ECHO_DISABLED" == false ]] || return 0
    command -v stty >/dev/null 2>&1 || return 0
    if stty -echo 2>/dev/null; then
        MENU_TTY_ECHO_DISABLED=true
    fi
}

restore_dynamic_menu_echo() {
    [[ "$MENU_TTY_ECHO_DISABLED" == true ]] || return 0
    stty echo 2>/dev/null || true
    MENU_TTY_ECHO_DISABLED=false
}

draw_dynamic_menu_frame() {
    if dynamic_ui_supported; then
        if [[ "$DYNAMIC_MENU_DRAWN" == true ]]; then
            printf '\033[H'
        else
            printf '\033[2J\033[H'
            DYNAMIC_MENU_DRAWN=true
        fi
    else
        printf '\n'
    fi
}


draw_dynamic_menu_prompt() {
    if dynamic_ui_supported; then printf '\r\033[2K'; fi
    printf '  %b›%b %s: %s' "$COLOR_CYAN" "$COLOR_RESET" \
        "$(msg '请选择' 'Select')" "$(ui_fit "$MENU_INPUT_BUFFER" "$((UI_WIDTH - 18))")"
    if component_versions_pending && dynamic_ui_supported; then
        printf '  %b%s%b' "$COLOR_CYAN" \
            "${SPINNER_FRAMES[$((SPINNER_INDEX % ${#SPINNER_FRAMES[@]}))]}" "$COLOR_RESET"
    fi
    if dynamic_ui_supported; then printf '\033[J'; fi
}
read_dynamic_menu_choice() {
    local key="" line="" read_status=0
    MENU_CHOICE=""

    if ! dynamic_ui_supported; then
        if IFS= read -r line; then
            MENU_CHOICE="$line"
            return 0
        fi
        return 2
    fi

    disable_dynamic_menu_echo
    IFS= read -r -s -n 1 -t 0.12 key
    read_status=$?
    if ((read_status != 0)); then
        if ((read_status > 128)) || [[ "$UI_RESIZED" == true ]]; then
            UI_RESIZED=false
            if component_versions_pending; then SPINNER_INDEX=$((SPINNER_INDEX + 1)); fi
            return 1
        fi
        restore_dynamic_menu_echo
        return 2
    fi

    case "$MENU_ESCAPE_SEQUENCE" in
        start)
            case "$key" in
                '[') MENU_ESCAPE_SEQUENCE="csi" ;;
                O) MENU_ESCAPE_SEQUENCE="ss3" ;;
                *) MENU_ESCAPE_SEQUENCE="" ;;
            esac
            return 1
            ;;
        csi)
            case "$key" in
                [@-~]) MENU_ESCAPE_SEQUENCE="" ;;
            esac
            return 1
            ;;
        ss3)
            MENU_ESCAPE_SEQUENCE=""
            return 1
            ;;
    esac

    case "$key" in
        "")
            MENU_CHOICE="$MENU_INPUT_BUFFER"
            MENU_INPUT_BUFFER=""
            return 0
            ;;
        $'\177'|$'\b')
            if [[ -n "$MENU_INPUT_BUFFER" ]]; then
                MENU_INPUT_BUFFER="${MENU_INPUT_BUFFER%?}"
            fi
            ;;
        $'\025')
            MENU_INPUT_BUFFER=""
            ;;
        $'\004') restore_dynamic_menu_echo; return 2 ;;
        $'\e') MENU_ESCAPE_SEQUENCE="start" ;;
        *)
            if [[ "$key" != [[:cntrl:]] ]] && ((${#MENU_INPUT_BUFFER} < 64)); then
                MENU_INPUT_BUFFER+="$key"
            fi
            ;;
    esac
    return 1
}

source_label() {
    case "$DOWNLOAD_SOURCE" in
        auto) msg "自动测速后选择" "Probe and choose" ;;
        1) printf 'GitHub' ;;
        2) printf 'gh-proxy.com' ;;
        3) printf 'CNB' ;;
    esac
}

hangover_cache_size() {
    local output

    if [[ ! -e "$HANGOVER_CACHE_DIR" && ! -L "$HANGOVER_CACHE_DIR" ]]; then
        printf '0 B'
    elif [[ -L "$HANGOVER_CACHE_DIR" || ! -d "$HANGOVER_CACHE_DIR" ]]; then
        msg "路径异常" "invalid path"
    elif output="$(du -sh -- "$HANGOVER_CACHE_DIR" 2>/dev/null)"; then
        printf '%s' "${output%%[[:space:]]*}"
    elif command -v sudo >/dev/null 2>&1 && \
        output="$(sudo -n du -sh -- "$HANGOVER_CACHE_DIR" 2>/dev/null)"; then
        printf '%s' "${output%%[[:space:]]*}"
    else
        msg "需要 root 权限" "root access required"
    fi
}

run_locked_system_tool() (
    # A child process owns the lock, log, signal handlers and recovery records;
    # returning to the menu never leaves an installer lock held by the TUI.
    set -e
    local tool="$1" status=0 script_path expected_sha actual_sha root_info root_source root_fstype root_options path
    shift
    case "$tool" in
        zygone-system)
            [[ $# == 2 && ( "$2" == install || "$2" == refresh ) ]] || exit 2
            zygone_system_package "$1" >/dev/null || exit 2
            ds_operation_begin "$1" || exit $?
            ds_operation_phase packages || exit $?
            update_zygone_system_package "$1" "$2" || exit $?
            ;;
        cache)
            [[ $# == 1 && ( "$1" == manifest || "$1" == all ) ]] || exit 2
            ds_operation_begin cache-cleanup || exit $?
            ds_operation_phase cache || exit $?
            clean_cache_files "$1" || exit $?
            ;;
        mirrors)
            [[ $# == 2 && "$2" =~ ^[0-9a-f]{64}$ && -f "$1" && ! -L "$1" && -r "$1" ]] || exit 2
            script_path="$1"; expected_sha="$2"
            ds_operation_begin system-mirrors || exit $?
            ds_operation_phase verify || exit $?
            cp -- "$script_path" "$DS_OP_TRANSACTION/mirrors.sh" || exit $?
            actual_sha="$(sha256sum "$DS_OP_TRANSACTION/mirrors.sh")" || exit $?
            actual_sha="${actual_sha%% *}"
            [[ "$actual_sha" == "$expected_sha" ]] || exit 1
            bash -n "$DS_OP_TRANSACTION/mirrors.sh" || exit $?
            # Save the known source configuration files before handing control
            # to LinuxMirrors. Its own backups also remain available.
            for path in /etc/apt/sources.list /etc/apt/sources.list.d/debian.sources \
                /etc/apt/sources.list.d/ubuntu.sources /etc/pacman.conf /etc/pacman.d/mirrorlist; do
                ds_operation_backup "$path" || exit $?
            done
            for path in /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources /etc/yum.repos.d/*.repo; do
                [[ -e "$path" || -L "$path" ]] || continue
                ds_operation_backup "$path" || exit $?
            done
            ds_operation_phase configure || exit $?
            bash "$DS_OP_TRANSACTION/mirrors.sh" || exit $?
            ;;
        trim)
            [[ $# == 0 ]] || exit 2
            ds_operation_begin storage-trim || exit $?
            ds_operation_phase verify || exit $?
            root_info="$(findmnt -rnT / -o SOURCE,FSTYPE,OPTIONS)" || exit $?
            [[ -n "$root_info" && "$root_info" != *$'\n'* ]] || exit 1
            read -r root_source root_fstype root_options <<< "$root_info"
            [[ "$root_fstype" == ext4 && "$root_source" =~ ^/dev/(block/)?loop[0-9]+(\[[^]]+\])?$ && ",$root_options," == *,rw,* ]] || exit 1
            ds_operation_phase trim || exit $?
            fstrim -v / || exit $?
            ;;
        *) return 2 ;;
    esac
    ds_operation_finish "$status"
)

run_system_tool_as_root() {
    if ((EUID == 0)); then
        run_locked_system_tool "$@"
    else
        command -v sudo >/dev/null 2>&1 || return 1
        sudo --preserve-env=LANG,LC_ALL,LC_MESSAGES -- bash "$SCRIPT_PATH" --internal-tool "$@"
    fi
}

clean_cache_as_root() {
    run_system_tool_as_root cache "$1"
}

clean_cache_files() {
    local action="$1"

    if [[ ! -e "$HANGOVER_CACHE_DIR" && ! -L "$HANGOVER_CACHE_DIR" ]]; then
        return
    fi
    [[ ! -L "$HANGOVER_CACHE_DIR" && -d "$HANGOVER_CACHE_DIR" ]] || die \
        "拒绝清理异常缓存路径：$HANGOVER_CACHE_DIR" \
        "Refusing to clean an invalid cache path: $HANGOVER_CACHE_DIR"

    case "$action" in
        manifest)
            if [[ -d "$HANGOVER_CACHE_DIR/$HANGOVER_MANIFEST_NAME" ]]; then
                die "缓存清单路径异常，拒绝删除。" \
                    "The cached manifest path is invalid; refusing to delete it."
            fi
            rm -f -- "$HANGOVER_CACHE_DIR/$HANGOVER_MANIFEST_NAME"
            ;;
        all)
            command -v find >/dev/null 2>&1 || die \
                "缺少命令：find。" "Required command is missing: find."
            find "$HANGOVER_CACHE_DIR" -mindepth 1 -delete
            ;;
    esac
}

cleanup_mirror_files() {
    if [[ -n "$MIRROR_WORK_DIR" && -d "$MIRROR_WORK_DIR" ]]; then
        rm -rf -- "$MIRROR_WORK_DIR"
    fi
    MIRROR_WORK_DIR=""
}

# Display widths are terminal cells, rather than UTF-8 byte counts. Keep the
# shell UI independent of the optional monitor and JSON parser.
ui_char_width() {
    local char="$1" code
    printf -v code '%d' "'$char"
    UI_CHAR_WIDTH=1
    if (( (code >= 0x300 && code <= 0x36f) ||
          (code >= 0xfe00 && code <= 0xfe0f) || code == 0x200d )); then
        UI_CHAR_WIDTH=0
    elif (( (code >= 0x1100 && code <= 0x115f) ||
            (code >= 0x2e80 && code <= 0xa4cf) ||
            (code >= 0xac00 && code <= 0xd7a3) ||
            (code >= 0xf900 && code <= 0xfaff) ||
            (code >= 0xfe10 && code <= 0xfe6f) ||
            (code >= 0xff01 && code <= 0xff60) ||
            (code >= 0xffe0 && code <= 0xffe6) ||
            (code >= 0x1f300 && code <= 0x1faff) ||
            (code >= 0x20000 && code <= 0x3ffff) )); then
        UI_CHAR_WIDTH=2
    fi
}

ui_measure() {
    local LC_ALL=C.UTF-8 text="$1" char i
    UI_TEXT_WIDTH=0
    for ((i=0; i<${#text}; i++)); do
        char="${text:i:1}"
        ui_char_width "$char"
        UI_TEXT_WIDTH=$((UI_TEXT_WIDTH + UI_CHAR_WIDTH))
    done
}

ui_plain() {
    local text="$1" sgr=$'\033''\[[0-9;]*m'
    while [[ "$text" =~ $sgr ]]; do
        text="${text/"${BASH_REMATCH[0]}"/}"
    done
    text="${text//$'\n'/ }"
    text="${text//$'\r'/ }"
    text="${text//$'\t'/ }"
    while [[ "$text" =~ [[:cntrl:]] ]]; do
        text="${text/"${BASH_REMATCH[0]}"/}"
    done
    printf '%s' "$text"
}

ui_fit() {
    local LC_ALL=C.UTF-8 text="$1" width="$2" out="" used=0 char i
    ((width > 0)) || return 0
    ui_measure "$text"
    if ((UI_TEXT_WIDTH <= width)); then printf '%s' "$text"; return; fi
    for ((i=0; i<${#text}; i++)); do
        char="${text:i:1}"
        ui_char_width "$char"
        ((used + UI_CHAR_WIDTH <= width - 1)) || break
        out+="$char"
        used=$((used + UI_CHAR_WIDTH))
    done
    printf '%s…' "$out"
}

ui_layout() {
    local rows="" columns="${COLUMNS:-80}"
    if [[ -t 1 ]] && command -v stty >/dev/null 2>&1; then
        read -r rows columns < <(stty size 2>/dev/null) || true
    fi
    [[ "$columns" =~ ^[0-9]+$ ]] && ((columns >= 12)) || columns=80
    [[ "$rows" =~ ^[0-9]+$ ]] && ((rows > 0)) || rows=24
    UI_WIDTH=$((columns > 112 ? 108 : columns - 4))
    UI_ROWS="$rows"
    UI_ERASE=""
    if [[ -t 1 && "${TERM:-dumb}" != dumb ]]; then UI_ERASE=$'\033[K'; fi
}

ui_line() {
    local text color="${2:-}"
    text="$(ui_plain "$1")"
    printf '  %b%s%b%s\n' "$color" "$(ui_fit "$text" "$UI_WIDTH")" "$COLOR_RESET" "$UI_ERASE"
}

ui_split() {
    local left right left_color="${3:-}" right_color="${4:-$COLOR_DIM}"
    local right_width available fitted gap
    left="$(ui_plain "$1")"; right="$(ui_plain "$2")"
    ui_measure "$right"; right_width="$UI_TEXT_WIDTH"
    available=$((UI_WIDTH - right_width - 2))
    if ((available < 12)); then
        ui_line "$left" "$left_color"
        [[ -z "$right" ]] || ui_line "    $right" "$right_color"
        return
    fi
    fitted="$(ui_fit "$left" "$available")"
    ui_measure "$fitted"; gap=$((UI_WIDTH - UI_TEXT_WIDTH - right_width))
    printf '  %b%s%b%*s%b%s%b%s\n' "$left_color" "$fitted" "$COLOR_RESET" \
        "$gap" '' "$right_color" "$right" "$COLOR_RESET" "$UI_ERASE"
}

ui_rule() {
    local line
    printf -v line '%*s' "$UI_WIDTH" ''
    printf '  %b%s%b%s\n' "$COLOR_DIM" "${line// /─}" "$COLOR_RESET" "$UI_ERASE"
}

ui_blank() {
    printf '%s\n' "$UI_ERASE"
}

ui_group() {
    ui_line "$1" "$COLOR_BOLD"
}

ui_wrap() {
    local LC_ALL=C.UTF-8 text color="${2:-}" chunk used char i
    text="$(ui_plain "$1")"
    while [[ -n "$text" ]]; do
        chunk=""; used=0
        for ((i=0; i<${#text}; i++)); do
            char="${text:i:1}"
            ui_char_width "$char"
            ((used + UI_CHAR_WIDTH <= UI_WIDTH)) || break
            chunk+="$char"; used=$((used + UI_CHAR_WIDTH))
        done
        ui_line "$chunk" "$color"
        text="${text:i}"
    done
}

ui_display_value() {
    local text
    text="$(ui_plain "$1")"
    case "$text" in
        ⠋|⠙|⠹|⠸|⠼|⠴|⠦|⠧|⠇|⠏) text="$(msg '检测中' 'Checking') $text" ;;
    esac
    printf '%s' "$text"
}

ui_key_value() {
    local label="$1" value color="${3:-}"
    value="$(ui_display_value "$2")"
    ui_line "$label  $value" "$color"
}

ui_action() {
    local key="$1" label="$2" hint="${3:-}" color="${4:-$COLOR_CYAN}"
    if ((UI_WIDTH >= 70)) && [[ -n "$hint" ]]; then
        ui_split "[$key] $label" "$hint" "$color" "$COLOR_DIM"
    else
        ui_line "[$key] $label" "$color"
    fi
}

ui_action_pair() {
    local left="[$1] $2" right="[$3] $4" half=$(((UI_WIDTH - 4) / 2)) fitted gap
    if ((half < 22)); then
        ui_action "$1" "$2"; ui_action "$3" "$4"
        return
    fi
    fitted="$(ui_fit "$left" "$half")"
    ui_measure "$fitted"; gap=$((half + 4 - UI_TEXT_WIDTH))
    printf '  %b%s%b%*s%b%s%b%s\n' "$COLOR_CYAN" "$fitted" "$COLOR_RESET" \
        "$gap" '' "$COLOR_CYAN" "$(ui_fit "$right" "$half")" "$COLOR_RESET" "$UI_ERASE"
}

ui_status_row() {
    local key="$1" label="$2" raw="$3" status color="$COLOR_DIM" left
    status="$(ui_display_value "$raw")"; left="[$key] $label"
    if [[ "$status" == "$(msg '当前已是最新版本' 'up to date')" ]]; then
        status="$(msg '已是最新' 'Up to date')"
    fi
    if [[ -n "$COLOR_GREEN" && "$raw" == *"$COLOR_GREEN"* ]]; then color="$COLOR_GREEN"
    elif [[ -n "$COLOR_RED" && "$raw" == *"$COLOR_RED"* ]]; then color="$COLOR_RED"
    elif [[ -n "$COLOR_YELLOW" && "$raw" == *"$COLOR_YELLOW"* ]]; then color="$COLOR_YELLOW"
    elif [[ -n "$COLOR_CYAN" && "$raw" == *"$COLOR_CYAN"* ]]; then color="$COLOR_CYAN"; fi
    ui_measure "$left  $status"
    if ((UI_TEXT_WIDTH > UI_WIDTH)); then
        ui_line "$left" "$COLOR_CYAN"
        ui_line "    $status" "$color"
    else
        ui_split "$left" "$status" "$COLOR_CYAN" "$color"
    fi
}

ui_footer() {
    local key="$1" label="$2" hint
    hint="$(msg '快捷键 + Enter 确认' 'Shortcut + Enter')"
    [[ "$key" != 0 ]] || hint="$(msg 'Q 返回 · Enter 确认' 'Q back · Enter to confirm')"
    ui_rule
    ui_split "[$key] $label" "$hint" "$COLOR_CYAN" "$COLOR_DIM"
}


draw_header() {
    local page="${1:-$(msg '工具箱' 'Toolkit')}" system="$SYSTEM_LABEL · $ARCHITECTURE"
    ui_layout
    if ((UI_WIDTH < 64)); then system="$SYSTEM_ID $SYSTEM_VERSION · $ARCHITECTURE"; fi
    ui_split "DROIDSPACES / $page" "v$TUI_VERSION" "$COLOR_BOLD$COLOR_CYAN" "$COLOR_DIM"
    ui_split "$system" "$(source_label)" "$COLOR_DIM" "$COLOR_DIM"
    ui_rule
}

installer_names() {
    case "$1" in
        mesa) printf '%s\n%s\n' "install-mesa.sh" "install-mesa" ;;
        hangover) printf '%s\n%s\n' "install-hangover-wine.sh" "install-hangover-wine" ;;
        fonts) printf '%s\n%s\n' "install-winefonts.sh" "install-winefonts" ;;
        mission-center) printf '%s\n%s\n' "install-mission-center.sh" "install-mission-center" ;;
        kde) printf '%s\n%s\n' "install-anland-kde.sh" "install-anland-kde" ;;
        gnome) printf '%s\n%s\n' "install-anland-gnome.sh" "install-anland-gnome" ;;
        niri) printf '%s\n%s\n' "install-anland-niri.sh" "install-anland-niri" ;;
        hyprland|mango|denial) printf '%s\n%s\n' "install-anland-$1.sh" "install-anland-$1" ;;
        anland-next) printf '%s\n%s\n' "install-anland-next.sh" "install-anland-next" ;;
        zygone-niri|zygone-hyprland|zygone-mango|zygone-denial) printf '%s\n%s\n' "install-zygone-compositor.sh" "install-zygone-compositor" ;;
        *) return 1 ;;
    esac
}

resolve_installer() {
    local names source_name installed_name candidate
    names="$(installer_names "$1")" || return 1
    source_name="${names%%$'\n'*}"
    installed_name="${names#*$'\n'}"

    if [[ -n "${DROIDSPACES_INSTALLER_DIR:-}" ]]; then
        candidate="${DROIDSPACES_INSTALLER_DIR%/}/$source_name"
        [[ -x "$candidate" ]] && { printf '%s' "$candidate"; return 0; }
    fi

    candidate="$SCRIPT_DIR/$source_name"
    [[ -x "$candidate" ]] && { printf '%s' "$candidate"; return 0; }

    candidate="/usr/local/sbin/$installed_name"
    [[ -x "$candidate" ]] && { printf '%s' "$candidate"; return 0; }

    command -v "$installed_name" 2>/dev/null || return 1
}

is_arm64() {
    case "$ARCHITECTURE" in
        aarch64|arm64) return 0 ;;
        *) return 1 ;;
    esac
}

supports_common_packages() {
    case "$SYSTEM_ID:$SYSTEM_VERSION" in
        arch:*|archarm:*|archlinux:*|debian:12*|debian:13*|ubuntu:24.04*|ubuntu:25.10*|ubuntu:26.04*|fedora:43*|fedora:44*|fedora:45*)
            return 0
            ;;
        *) return 1 ;;
    esac
}

component_supported() {
    local component="$1"
    [[ "$component" == "fonts" ]] && return 0
    is_arm64 || return 1

    case "$component" in
        zygone-*) zygone_compositor_prebuilt_supported "${component#zygone-}" ||
            zygone_system_package "$component" >/dev/null ;;
        mesa|hangover)
            if [[ "$component" == "mesa" ]]; then
                supports_common_packages
            else
                case "$SYSTEM_ID:$SYSTEM_VERSION" in
                    arch:*|archarm:*|archlinux:*|debian:13*|ubuntu:24.04*|ubuntu:25.10*|ubuntu:26.04*|fedora:43*|fedora:44*|fedora:45*) return 0 ;;
                    *) return 1 ;;
                esac
            fi
            ;;
        kde)
            case "$SYSTEM_ID:$SYSTEM_VERSION" in
                arch:*|archarm:*|archlinux:*|debian:13*|ubuntu:26.04*|fedora:43*|fedora:44*|fedora:45*) return 0 ;;
                *) return 1 ;;
            esac
            ;;
        niri|gnome|hyprland|mango|denial)
            case "$SYSTEM_ID:$SYSTEM_VERSION" in
                debian:13*|ubuntu:26.04*|fedora:43*|fedora:44*|fedora:45*|arch:*|archarm:*|archlinux:*) return 0 ;;
                *) return 1 ;;
            esac
            ;;
        anland-next)
            case "$SYSTEM_ID:$SYSTEM_VERSION" in
                arch:*|archarm:*|archlinux:*|debian:13*|ubuntu:26.04*|fedora:43*|fedora:44*|fedora:45*) return 0 ;;
                *) return 1 ;;
            esac
            ;;
        mission-center)
            case "$SYSTEM_ID:$SYSTEM_VERSION" in
                arch:*|archarm:*|archlinux:*|debian:13*|ubuntu:25.10*|ubuntu:26.04*|fedora:43*|fedora:44*|fedora:45*) return 0 ;;
                *) return 1 ;;
            esac
            ;;
        *) return 1 ;;
    esac
}

valid_component_version() {
    [[ "$1" =~ ^[0-9A-Za-z][0-9A-Za-z.+:~_-]{0,63}$ ]]
}

stored_component_version() {
    local component="$1" version_file="$COMPONENT_STATE_DIR/$1.version" version
    [[ -f "$version_file" && ! -L "$version_file" ]] || return 1
    IFS= read -r version < "$version_file" || return 1
    valid_component_version "$version" || return 1
    printf '%s' "$version"
}

installed_package_version() {
    local package output version
    case "$SYSTEM_ID" in
        debian|ubuntu)
            command -v dpkg-query >/dev/null 2>&1 || return 1
            for package in "$@"; do
                output="$(dpkg-query -W -f='${db:Status-Abbrev}\t${Version}\n' \
                    "$package" 2>/dev/null)" || continue
                if [[ "$output" == ?i$' '*$'\t'* ]]; then
                    version="${output#*$'\t'}"
                    version="${version%%$'\n'*}"
                    valid_component_version "$version" || continue
                    printf '%s' "$version"
                    return 0
                fi
            done
            ;;
        fedora)
            command -v rpm >/dev/null 2>&1 || return 1
            for package in "$@"; do
                version="$(rpm -q --queryformat '%{VERSION}-%{RELEASE}\n' \
                    "$package" 2>/dev/null)" || continue
                version="${version%%$'\n'*}"
                valid_component_version "$version" || continue
                printf '%s' "$version"
                return 0
            done
            ;;
        arch|archarm|archlinux)
            command -v pacman >/dev/null 2>&1 || return 1
            for package in "$@"; do
                output="$(pacman -Q "$package" 2>/dev/null)" || continue
                version="${output#* }"
                valid_component_version "$version" || continue
                printf '%s' "$version"
                return 0
            done
            ;;
    esac
    return 1
}

detected_component_package_version() {
    local component="$1" version=""
    case "$component" in
        mesa)
            case "$SYSTEM_ID" in
                debian|ubuntu)
                    version="$(installed_package_version mesa-vulkan-drivers libglx-mesa0 libegl-mesa0)" || true
                    ;;
                fedora) version="$(installed_package_version mesa-dri-drivers)" || true ;;
                arch|archarm|archlinux) version="$(installed_package_version mesa)" || true ;;
            esac
            ;;
        hangover)
            version="$(installed_package_version hangover-wine)" || true
            ;;
        mission-center)
            version="$(installed_package_version mission-center)" || true
            ;;
        fonts)
            [[ -d "$FONTS_DIR" && ! -L "$FONTS_DIR" ]] && version="$(msg '未知版本' 'unknown')"
            ;;
        kde)
            version="$(installed_package_version kwin-wayland kwin-x11 kwin-common kwin)" || true
            ;;
        niri)
            version="$(installed_package_version niri-anland)" || true
            ;;
        hyprland)
            version="$(installed_package_version hyprland-anland hyprland)" || true
            ;;
        mango)
            version="$(installed_package_version mango-anland)" || true
            ;;
        zygone-*)
            version="$(installed_package_version "$component")" || true
            ;;
        denial)
            version="$(installed_package_version denial)" || true
            ;;
        gnome)
            version="$(installed_package_version mutter-common mutter)" || true
            ;;
        anland-next)
            version="$(installed_package_version anland-session)" || true
            ;;
    esac
    if [[ -n "$version" ]]; then
        printf '%s' "$version"
        return 0
    fi
    return 1
}

component_record_status() {
    local component="$1" snapshot="$COMPONENT_STATE_DIR/$1.packages.tsv"
    local package expected extra actual rows=0
    if [[ "$component" == fonts ]]; then
        local fingerprint="$COMPONENT_STATE_DIR/fonts.files.sha256" expected_digest actual_digest
        if [[ ! -e "$fingerprint" && ! -L "$fingerprint" ]]; then
            if [[ -d "$FONTS_DIR" && ! -L "$FONTS_DIR" && -f "$FONTS_DIR/FONT-LICENSES.tsv" && ! -L "$FONTS_DIR/FONT-LICENSES.tsv" ]] && stored_component_version fonts >/dev/null; then
                printf legacy
            else
                printf missing
            fi
            return
        fi
        [[ -f "$fingerprint" && ! -L "$fingerprint" ]] && IFS= read -r expected_digest < "$fingerprint" || { printf invalid; return; }
        [[ "$expected_digest" =~ ^[0-9a-f]{64}$ && -d "$FONTS_DIR" && ! -L "$FONTS_DIR" ]] || { printf invalid; return; }
        [[ -z "$(find "$FONTS_DIR" -mindepth 1 ! -type d ! -type f -print -quit 2>/dev/null)" ]] || { printf drift; return; }
        actual_digest="$(find "$FONTS_DIR" -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum -b -z | sha256sum)" || { printf invalid; return; }
        actual_digest="${actual_digest%% *}"
        if [[ "$actual_digest" == "$expected_digest" ]]; then printf match; else printf drift; fi
        return
    fi
    [[ -e "$snapshot" || -L "$snapshot" ]] || { printf missing; return; }
    [[ -f "$snapshot" && ! -L "$snapshot" && -r "$snapshot" ]] || { printf invalid; return; }
    while IFS=$'\t' read -r package expected extra || [[ -n "$package$expected$extra" ]]; do
        ((rows += 1))
        if ((rows > 256)) || [[ ! "$package" =~ ^[A-Za-z0-9][A-Za-z0-9.+:_-]{0,127}$ || -n "$extra" ]] || ! valid_component_version "$expected"; then
            printf invalid; return
        fi
        if ! actual="$(installed_package_version "$package")" || [[ "$actual" != "$expected" ]]; then
            printf drift; return
        fi
    done < "$snapshot"
    if ((rows > 0)); then printf match; else printf invalid; fi
}

json_string() {
    local value
    value="$(ui_plain "$1")"
    value="${value//\\/\\\\}"
    value="${value//\"/\\\"}"
    printf '"%s"' "$value"
}

source_record_path() {
    local directory=/usr/local/share/droidspaces-tui
    if [[ -f "$directory/Gold-bug-tui-manifest" ]]; then
        printf '%s/Gold-bug-tui-manifest' "$directory"
    elif [[ -f "$directory/source-lock.json" ]]; then
        printf '%s/source-lock.json' "$directory"
    else
        printf '%s/Gold-bug-tui-manifest' "$directory"
    fi
}

print_component_diagnostics() {
    local component first=true source_record
    source_record="$(source_record_path)"
    detect_zygone_bridge
    if [[ "$STATUS_OUTPUT" == json ]]; then
        printf '{"format":1,"tui_version":"%s","source":' "$TUI_VERSION"
        json_string "$(component_download_base)"
        printf ',"system":'; json_string "$SYSTEM_ID:$SYSTEM_VERSION"
        printf ',"architecture":'; json_string "$ARCHITECTURE"
        printf ',"desktop":'; json_string "$DESKTOP_PROFILE"
        printf ',"display_backend":'; json_string "$DISPLAY_BACKEND"
        printf ',"zygone":{"available":%s,"socket":%s,"control":%s,"speaker":%s,"state":' \
            "$ZYGONE_AVAILABLE" "$ZYGONE_SOCKET_READY" "$ZYGONE_CONTROL_READY" "$ZYGONE_SPEAKER_READY"
        json_string "$ZYGONE_STATE"
        printf '},"source_record":'; json_string "$source_record"
        printf ',"update_record":"/var/lib/droidspaces-tui/operations/installed-tui.tsv","components":['
        for component in "${COMPONENT_NAMES[@]}"; do
            component_visible "$component" || continue
            if [[ "$first" == true ]]; then first=false; else printf ','; fi
            printf '{"component":"%s","installed":%s,"current":' "$component" "${COMPONENT_INSTALLED[$component]:-false}"
            json_string "${COMPONENT_CURRENT_VERSIONS[$component]:-}"
            printf ',"available":'; json_string "${COMPONENT_UPSTREAM_VERSIONS[$component]:-}"
            local package
            if package="$(zygone_system_package "$component")"; then
                printf ',"system_package":'; json_string "$package"
            fi
            printf ',"query_status":'; json_string "${COMPONENT_QUERY_STATUS[$component]:-unknown}"
            printf ',"reason":'; json_string "${COMPONENT_QUERY_REASON[$component]:-}"
            printf ',"comparison":"%s","record_drift":%s,"checked_at":%s}' \
                "$(component_version_comparison "$component")" "${COMPONENT_DRIFT[$component]:-false}" "${COMPONENT_CHECKED_AT[$component]:-0}"
        done
        printf ']}\n'
    else
        printf 'Droidspaces TUI %s · %s · %s\n' "$TUI_VERSION" "$SYSTEM_LABEL" "$(source_label)"
        printf '%s: %s | %s: %s | Zygone: %s\n' \
            "$(msg '桌面' 'Desktop')" "$(desktop_profile_label "$DESKTOP_PROFILE")" \
            "$(msg '显示后端' 'Display backend')" "${DISPLAY_BACKEND:-unset}" \
            "$(ui_plain "$(zygone_status_display)") ($ZYGONE_STATE)"
        printf '%s\n' "$(msg "来源记录：$source_record" "Source record: $source_record")"
        for component in "${COMPONENT_NAMES[@]}"; do
            component_visible "$component" || continue
            printf '%s: %s | %s → %s\n' "$component" "$(component_status_display "$component")" \
                "${COMPONENT_CURRENT_VERSIONS[$component]:-}" "$(component_upstream_display "$component")"
        done
    fi
}

detect_current_component_version() {
    # The package database is authoritative. A saved release version is useful
    # only when it agrees with the package actually installed.
    local component="$1" version="" stored=""
    if version="$(detected_component_package_version "$component")"; then
        # The Zygone .version file contains the project version only.
        if [[ "$component" == zygone-* ]]; then
            printf '%s' "$version"
            return
        fi
        local record_status="${2:-}"
        [[ -n "$record_status" ]] || record_status="$(component_record_status "$component")"
        if stored="$(stored_component_version "$component")" && \
            { [[ "$record_status" == match || "$record_status" == legacy ]] || \
              { [[ "$record_status" == missing ]] && component_version_equivalent "$component" "$version" "$stored"; }; }; then
            printf '%s' "$stored"
        else
            printf '%s' "$version"
        fi
    else
        printf '%s' "$(msg '未知版本' 'unknown')"
    fi
}

managed_component_installed() {
    local component="$1"
    # Version/hold records can outlive packages removed outside the installer.
    detected_component_package_version "$component" >/dev/null 2>&1 || return 1
    stored_component_version "$component" >/dev/null 2>&1 && return 0
    case "$component" in
        mesa)
            case "$SYSTEM_ID" in
                debian|ubuntu) [[ -f /etc/apt/preferences.d/hold-anland-package ]] ;;
                fedora) grep -Fqx '# BEGIN install-mesa package holds' /etc/dnf/dnf.conf 2>/dev/null ;;
                arch|archarm|archlinux)
                    grep -Fqx '# BEGIN install-mesa package holds' /etc/pacman.conf 2>/dev/null
                    ;;
                *) return 1 ;;
            esac
            ;;
        hangover|fonts|mission-center|niri|mango|denial|anland-next|zygone-*)
            # These components use dedicated package names (or a managed font directory).
            return 0
            ;;
        kde)
            case "$SYSTEM_ID" in
                debian|ubuntu) [[ -s /var/lib/anland-kde/apt-holds ]] ;;
                fedora) grep -Fqx '# BEGIN anland-kde package holds' /etc/dnf/dnf.conf 2>/dev/null ;;
                arch|archarm|archlinux)
                    grep -Eq '^[[:space:]]*IgnorePkg[[:space:]]*=.*(^|[[:space:]])kwin([[:space:]]|$)' \
                        /etc/pacman.conf 2>/dev/null
                    ;;
                *) return 1 ;;
            esac
            ;;
        hyprland)
            installed_package_version hyprland-anland >/dev/null 2>&1 && return 0
            # Debian/Ubuntu replace the distribution's hyprland package.
            case "$SYSTEM_ID" in
                debian|ubuntu) [[ -s /var/lib/anland-hyprland/apt-holds ]] ;;
                *) return 1 ;;
            esac
            ;;
        gnome)
            case "$SYSTEM_ID" in
                debian|ubuntu) [[ -s /var/lib/anland-gnome/apt-holds ]] ;;
                fedora) grep -Fqx '# BEGIN anland-gnome package holds' /etc/dnf/dnf.conf 2>/dev/null ;;
                arch|archarm|archlinux)
                    [[ -s /var/lib/anland-gnome/pacman-packages ]] || \
                        grep -Eq '^[[:space:]]*IgnorePkg[[:space:]]*=.*(^|[[:space:]])mutter([[:space:]]|$)' \
                            /etc/pacman.conf 2>/dev/null
                    ;;
                *) return 1 ;;
            esac
            ;;
        *) return 1 ;;
    esac
}

component_version_equivalent() {
    local component="$1" current="$2" upstream="$3"
    valid_component_version "$current" && valid_component_version "$upstream" || return 1
    [[ "$current" == "$upstream" ]] && return 0
    current="${current#*:}"
    case "$component" in
        hangover) [[ "$current" == "$upstream"~* || "$current" == "$upstream"-[0-9]* ]] ;;
        fonts|niri|hyprland|mango|denial|zygone-*)
            [[ "$current" == "$upstream" || "$current" == "$upstream"-* || "$current" == "$upstream"+* ]] ;;
        mesa|kde|gnome|anland-next|mission-center) [[ "$current" == "$upstream" || "$current" == "$upstream"-* ]] ;;
        *) return 1 ;;
    esac
}

component_versions_match() {
    component_version_equivalent "$1" "${COMPONENT_CURRENT_VERSIONS[$1]:-}" "${COMPONENT_UPSTREAM_VERSIONS[$1]:-}"
}

component_version_comparison() {
    local component="$1" current="${COMPONENT_CURRENT_VERSIONS[$1]:-}" upstream="${COMPONENT_UPSTREAM_VERSIONS[$1]:-}"
    valid_component_version "$current" && valid_component_version "$upstream" || { printf unknown; return; }
    [[ "$current" != unknown && "$current" != hidden && "$upstream" != pending ]] || { printf unknown; return; }
    local native=false
    if zygone_system_package "$component" >/dev/null; then
        native=true
        if [[ "$current" == "$upstream" ]]; then printf equal; return; fi
    elif component_versions_match "$component"; then
        if [[ "$component" == zygone-* ]]; then
            local commit_file="$COMPONENT_STATE_DIR/$component.source-commit" installed_commit
            if [[ "${COMPONENT_RECORD_STATUS[$component]:-}" == match &&
                  -f "$commit_file" && ! -L "$commit_file" ]] &&
                IFS= read -r installed_commit < "$commit_file" &&
                [[ "$installed_commit" =~ ^[0-9a-f]{40}$ &&
                   "${COMPONENT_UPSTREAM_COMMITS[$component]:-}" =~ ^[0-9a-f]{40}$ &&
                   "$installed_commit" != "${COMPONENT_UPSTREAM_COMMITS[$component]}" ]]; then
                printf changed
                return
            fi
            if [[ "$current" != "$upstream" ]]; then
                # Legacy manifests lack the package release number.
                printf unknown
                return
            fi
        fi
        printf equal
        return
    fi
    # Release asset versions have no distribution epoch.
    if [[ "$native" == false ]]; then current="${current#*:}"; upstream="${upstream#*:}"; fi
    [[ "$current" =~ ^[0-9] && "$upstream" =~ ^[0-9] ]] || { printf unknown; return; }
    # Use the distribution's own comparator. A missing comparator or opaque
    # release identifier gives an unknown result, never an invented update.
    case "$SYSTEM_ID" in
        debian|ubuntu)
            if command -v dpkg >/dev/null 2>&1; then
                if dpkg --compare-versions "$current" lt "$upstream" 2>/dev/null; then printf older; return; fi
                if dpkg --compare-versions "$current" gt "$upstream" 2>/dev/null; then printf newer; return; fi
                if dpkg --compare-versions "$current" eq "$upstream" 2>/dev/null; then printf equal; return; fi
            fi ;;
        arch|archarm|archlinux)
            local ordering
            if command -v vercmp >/dev/null 2>&1 && ordering="$(vercmp "$current" "$upstream" 2>/dev/null)"; then
                case "$ordering" in -*) printf older; return ;; 0) printf equal; return ;; [1-9]*) printf newer; return ;; esac
            fi ;;
        fedora)
            local ordering
            ordering=""
            if [[ "$native" == true ]]; then
                local ce=0 ue=0
                if [[ "$current" == *:* ]]; then ce="${current%%:*}"; current="${current#*:}"; fi
                if [[ "$upstream" == *:* ]]; then ue="${upstream%%:*}"; upstream="${upstream#*:}"; fi
                [[ "$ce" =~ ^[0-9]{1,10}$ && "$ue" =~ ^[0-9]{1,10}$ ]] || { printf unknown; return; }
                if ((10#$ce < 10#$ue)); then printf older; return; fi
                if ((10#$ce > 10#$ue)); then printf newer; return; fi
            fi
            if command -v python3 >/dev/null 2>&1; then
                ordering="$(python3 -c 'import rpm,sys; print(rpm.labelCompare(("0",sys.argv[1],""),("0",sys.argv[2],"")))' "$current" "$upstream" 2>/dev/null)" || ordering=""
            fi
            if [[ -z "$ordering" ]] && command -v rpm >/dev/null 2>&1; then
                ordering="$(rpm --eval "%{lua:print(rpm.vercmp(\"$current\",\"$upstream\"))}" 2>/dev/null)" || ordering=""
            fi
            case "$ordering" in -1) printf older; return ;; 0) printf equal; return ;; 1) printf newer; return ;; esac ;;

    esac
    printf unknown
}

component_release_parts() {
    local component="$1" tag prefix suffix
    case "$component" in
        mesa)
            tag="mesa-for-android-container"
            prefix="Adreno-lfdevs_"
            case "$SYSTEM_ID:$SYSTEM_VERSION" in
                arch:*|archarm:*|archlinux:*) suffix="_archlinux_arm64.tar" ;;
                debian:12*) suffix="_debian12_arm64.tar.gz" ;;
                debian:13*) suffix="_debian13_arm64.tar.gz" ;;
                ubuntu:24.04*) suffix="_ubuntu24.04_arm64.tar.gz" ;;
                ubuntu:25.10*) suffix="_ubuntu25.10_arm64.tar.gz" ;;
                ubuntu:26.04*) suffix="_ubuntu26.04_arm64.tar.gz" ;;
                fedora:43*) suffix="_fedora43_arm64.tar.gz" ;;
                fedora:44*) suffix="_fedora44_arm64.tar.gz" ;;
                fedora:45*) suffix="_fedora45_arm64.tar.gz" ;;
                *) return 1 ;;
            esac
            ;;
        hangover)
            tag="hangover-wine-packages"
            case "$SYSTEM_ID:$SYSTEM_VERSION" in
                arch:*|archarm:*|archlinux:*) prefix="hangover-wine-arch-"; suffix="-aarch64.tar.gz" ;;
                debian:13*) prefix="hangover-wine-debian13-"; suffix="-arm64.tar.gz" ;;
                ubuntu:24.04*) prefix="hangover-wine-ubuntu2404-"; suffix="-arm64.tar.gz" ;;
                ubuntu:25.10*) prefix="hangover-wine-ubuntu2510-"; suffix="-arm64.tar.gz" ;;
                ubuntu:26.04*) prefix="hangover-wine-ubuntu2604-"; suffix="-arm64.tar.gz" ;;
                fedora:43*) prefix="hangover-wine-fedora43-"; suffix="-aarch64.tar.gz" ;;
                fedora:44*) prefix="hangover-wine-fedora44-"; suffix="-aarch64.tar.gz" ;;
                fedora:45*) prefix="hangover-wine-fedora45-"; suffix="-aarch64.tar.gz" ;;
                *) return 1 ;;
            esac
            ;;
        fonts)
            tag="winefonts"
            prefix="winefonts-"
            suffix=".tar.xz"
            ;;
        kde)
            tag="anland-kde-packages"
            case "$SYSTEM_ID:$SYSTEM_VERSION" in
                arch:*|archarm:*|archlinux:*) prefix="anland-kde-arch-kwin-"; suffix="-aarch64.tar.gz" ;;
                debian:13*) prefix="anland-kde-debian13-kwin-"; suffix="-arm64.tar.gz" ;;
                ubuntu:26.04*) prefix="anland-kde-ubuntu2604-kwin-"; suffix="-arm64.tar.gz" ;;
                fedora:43*) prefix="anland-kde-fedora43-kwin-"; suffix="-aarch64.tar.gz" ;;
                fedora:44*) prefix="anland-kde-fedora44-kwin-"; suffix="-aarch64.tar.gz" ;;
                fedora:45*) prefix="anland-kde-fedora45-kwin-"; suffix="-aarch64.tar.gz" ;;
                *) return 1 ;;
            esac
            ;;
        niri|hyprland|mango|denial|zygone-*)
            is_arm64 || return 1
            local package="anland-$component"
            if [[ "$component" == zygone-* ]]; then
                zygone_compositor_prebuilt_supported "${component#zygone-}" || return 1
                package="$component"
            fi
            tag="anland-${component#zygone-}-packages"
            case "$SYSTEM_ID:$SYSTEM_VERSION" in
                arch:*|archarm:*|archlinux:*) prefix="$package-arch-"; suffix="-aarch64.tar.gz" ;;
                debian:13*) prefix="$package-debian13-"; suffix="-arm64.tar.gz" ;;
                ubuntu:26.04*) prefix="$package-ubuntu2604-"; suffix="-arm64.tar.gz" ;;
                fedora:43*) prefix="$package-fedora43-"; suffix="-aarch64.tar.gz" ;;
                fedora:44*) prefix="$package-fedora44-"; suffix="-aarch64.tar.gz" ;;
                fedora:45*) prefix="$package-fedora45-"; suffix="-aarch64.tar.gz" ;;
                *) return 1 ;;
            esac
            ;;
        gnome)
            tag="anland-gnome-packages"
            case "$SYSTEM_ID:$SYSTEM_VERSION" in
                arch:*|archarm:*|archlinux:*) prefix="anland-gnome-arch-mutter-"; suffix="-aarch64.tar.gz" ;;
                debian:13*) prefix="anland-gnome-debian13-mutter-"; suffix="-arm64.tar.gz" ;;
                ubuntu:26.04*) prefix="anland-gnome-ubuntu2604-mutter-"; suffix="-arm64.tar.gz" ;;
                fedora:43*) prefix="anland-gnome-fedora43-mutter-"; suffix="-aarch64.tar.gz" ;;
                fedora:44*) prefix="anland-gnome-fedora44-mutter-"; suffix="-aarch64.tar.gz" ;;
                fedora:45*) prefix="anland-gnome-fedora45-mutter-"; suffix="-aarch64.tar.gz" ;;
                *) return 1 ;;
            esac
            ;;
        mission-center)
            tag="mission-center-packages"
            case "$SYSTEM_ID:$SYSTEM_VERSION" in
                arch:*|archarm:*|archlinux:*)
                    prefix="mission-center-arch-"
                    suffix="-aarch64.pkg.tar.zst"
                    ;;
                debian:13*)
                    prefix="mission-center-debian13_"
                    suffix="_arm64.deb"
                    ;;
                ubuntu:25.10*)
                    prefix="mission-center-ubuntu2510_"
                    suffix="_arm64.deb"
                    ;;
                ubuntu:26.04*)
                    prefix="mission-center-ubuntu2604_"
                    suffix="_arm64.deb"
                    ;;
                fedora:43*)
                    prefix="mission-center-fedora43-"
                    suffix=".aarch64.rpm"
                    ;;
                fedora:44*)
                    prefix="mission-center-fedora44-"
                    suffix=".aarch64.rpm"
                    ;;
                fedora:45*)
                    prefix="mission-center-fedora45-"
                    suffix=".aarch64.rpm"
                    ;;
                *) return 1 ;;
            esac
            ;;
        anland-next)
            tag="anland-session-packages"
            case "$SYSTEM_ID:$SYSTEM_VERSION" in
                arch:*|archarm:*|archlinux:*)
                    prefix="anland-session-arch-anland-session-"
                    suffix="-aarch64.pkg.tar.zst"
                    ;;
                debian:13*)
                    prefix="anland-session-debian13-anland-session_"
                    suffix="_arm64.deb"
                    ;;
                ubuntu:26.04*)
                    prefix="anland-session-ubuntu2604-anland-session_"
                    suffix="_arm64.deb"
                    ;;
                fedora:43*)
                    prefix="anland-session-fedora43-anland-session-"
                    suffix=".aarch64.rpm"
                    ;;
                fedora:44*)
                    prefix="anland-session-fedora44-anland-session-"
                    suffix=".aarch64.rpm"
                    ;;
                fedora:45*)
                    prefix="anland-session-fedora45-anland-session-"
                    suffix=".aarch64.rpm"
                    ;;
                *) return 1 ;;
            esac
            ;;
        *) return 1 ;;
    esac
    printf '%s\n%s\n%s\n' "$tag" "$prefix" "$suffix"
}

component_release_manifest_name() {
    case "$1" in
        mesa) printf '%s' 'mesa-distribution-manifest' ;;
        hangover) printf '%s' 'hangover-wine-manifest' ;;
        fonts) printf '%s' 'winefonts-manifest' ;;
        kde) printf '%s' 'anland-kde-manifest' ;;
        gnome) printf '%s' 'anland-gnome-manifest' ;;
        niri|hyprland|mango|denial) printf 'anland-%s-manifest' "$1" ;;
        zygone-*) printf '%s-manifest' "$1" ;;
        anland-next) printf '%s' 'anland-session-manifest' ;;
        mission-center) printf '%s' 'mission-center-manifest' ;;
        *) return 1 ;;
    esac
}

component_manifest_asset_names() {
    local manifest="$1"

    awk -F '\t' '
        $0 == "sha256\tsize\tasset" {
            in_assets = 1
            next
        }
        in_assets && NF == 3 {
            print $3
            next
        }
        !in_assets && $0 ~ /^[A-Za-z][A-Za-z0-9_]*=/ {
            value = $0
            sub(/^[^=]*=/, "", value)
            print value
        }
    ' "$manifest"
}

validate_component_manifest() {
    local manifest="$1" expected_tag="$2"

    awk -F '=' -v expected_tag="$expected_tag" '
        $0 == "format=1" {
            format_count += 1
            next
        }
        $1 == "format" {
            invalid = 1
            next
        }
        $1 == "release_tag" {
            release_tag_count += 1
            if ($2 != expected_tag) {
                invalid = 1
            }
        }
        END {
            exit !(format_count == 1 && release_tag_count == 1 && !invalid)
        }
    ' "$manifest"
}

parse_component_manifest_version() {
    local component="$1" manifest="$2"
    local parts prefix suffix name version selected="" count=0

    parts="$(component_release_parts "$component")" || return 1
    parts="${parts#*$'\n'}"
    prefix="${parts%%$'\n'*}"
    suffix="${parts#*$'\n'}"

    if [[ "$component" == zygone-* ]]; then
        local target="${prefix#"$component"-}" native
        target="${target%-}"
        name="$(awk -F= -v key="$target" '$1 == key {print substr($0, length(key)+2)}' "$manifest")"
        [[ "$name" == "$prefix"*"$suffix" ]] || return 1
        version="${name#"$prefix"}"
        version="${version%"$suffix"}"
        valid_component_version "$version" || return 1
        native="$(awk -F= -v key="${target}_package_version" '$1 == key {print substr($0, length(key)+2)}' "$manifest")"
        valid_component_version "${native:-$version}" || return 1
        printf '%s' "${native:-$version}"
        return
    fi

    while IFS= read -r name; do
        case "$name" in
            "$prefix"*"$suffix")
                version="${name#"$prefix"}"
                version="${version%"$suffix"}"
                valid_component_version "$version" || continue
                selected="$version"
                ((count += 1))
                ;;
        esac
    done < <(component_manifest_asset_names "$manifest")
    if ((count == 0)) && [[ "$component" == mesa ]]; then
        local legacy_prefix="mesa-for-android-container_" legacy_suffix=""
        case "$suffix" in
            _archlinux_arm64.tar) legacy_suffix="_archlinux_arm64.tar" ;;
            _debian12_arm64.tar.gz) legacy_suffix="_debian_bookworm_arm64.tar.gz" ;;
            _debian13_arm64.tar.gz) legacy_suffix="_debian_trixie_arm64.tar.gz" ;;
            _ubuntu24.04_arm64.tar.gz) legacy_suffix="_ubuntu_noble_arm64.tar.gz" ;;
            _ubuntu25.10_arm64.tar.gz) legacy_suffix="_ubuntu_questing_arm64.tar.gz" ;;
            _ubuntu26.04_arm64.tar.gz) legacy_suffix="_ubuntu_resolute_arm64.tar.gz" ;;
            _fedora43_arm64.tar.gz) legacy_suffix="_fedora_43_arm64.tar.gz" ;;
            _fedora44_arm64.tar.gz) legacy_suffix="_fedora_44_arm64.tar.gz" ;;
            _fedora45_arm64.tar.gz) legacy_suffix="_fedora_45_arm64.tar.gz" ;;
        esac
        if [[ -n "$legacy_suffix" ]]; then
            while IFS= read -r name; do
                case "$name" in
                    "$legacy_prefix"*"$legacy_suffix")
                        version="${name#"$legacy_prefix"}"
                        version="${version%"$legacy_suffix"}"
                        valid_component_version "$version" || continue
                        selected="$version"
                        ((count += 1))
                        ;;
                esac
            done < <(component_manifest_asset_names "$manifest")
        fi
    fi
    ((count == 1)) || return 1
    printf '%s' "$selected"
}

load_zygone_commit() {
    local component="$1" manifest="$2" parts target commit
    [[ "$component" == zygone-* ]] || return 0
    COMPONENT_UPSTREAM_COMMITS[$component]=""
    parts="$(component_release_parts "$component")" || return 0
    target="${parts#*$'\n'}"
    target="${target%%$'\n'*}"
    target="${target#"$component"-}"
    commit="$(awk -F= -v key="${target%-}_source_commit" '$1 == key {print $2}' "$manifest")"
    if [[ "$commit" =~ ^[0-9a-f]{40}$ ]]; then COMPONENT_UPSTREAM_COMMITS[$component]="$commit"; fi
}

component_download_base() {
    case "$DOWNLOAD_SOURCE" in
        2) printf '%s' "$COMPONENT_PROXY_DOWNLOAD_BASE" ;;
        3) printf '%s' "$COMPONENT_CNB_DOWNLOAD_BASE" ;;
        *) printf '%s' "$COMPONENT_GITHUB_DOWNLOAD_BASE" ;;
    esac
}

prepare_user_directory() {
    local directory="$1"
    [[ ! -L "$directory" ]] || return 1
    (umask 077; mkdir -p -- "$directory") 2>/dev/null || return 1
    [[ -d "$directory" && -O "$directory" ]] || return 1
    chmod 0700 -- "$directory" 2>/dev/null
}

save_download_source() {
    local temporary
    prepare_user_directory "$TUI_USER_CONFIG_DIR" || return 1
    temporary="$(mktemp "$TUI_USER_CONFIG_DIR/.source.XXXXXXXX")" || return 1
    if ! printf '%s\n' "$DOWNLOAD_SOURCE" > "$temporary" || ! mv -f -- "$temporary" "$TUI_USER_CONFIG_DIR/source"; then
        rm -f -- "$temporary"
        return 1
    fi
}

component_cache_path() {
    local component="$1" digest
    command -v sha256sum >/dev/null 2>&1 || return 1
    digest="$(printf '%s\n' "$(component_download_base)" "$SYSTEM_ID" "$SYSTEM_VERSION" "$ARCHITECTURE" "$component" | sha256sum)" || return 1
    digest="${digest%% *}"
    [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || return 1
    printf '%s/%s.manifest' "$TUI_USER_CACHE_DIR" "$digest"
}

load_component_cache() {
    local component="$1" cache parts tag version checked now size
    cache="$(component_cache_path "$component")" || return 1
    [[ -f "$cache" && ! -L "$cache" && -O "$cache" ]] || return 1
    size="$(stat -c '%s' "$cache" 2>/dev/null)" || return 1
    [[ "$size" =~ ^[0-9]+$ ]] && ((size > 0 && size <= COMPONENT_MANIFEST_MAX_BYTES)) || return 1
    parts="$(component_release_parts "$component")" || return 1
    tag="${parts%%$'\n'*}"
    validate_component_manifest "$cache" "$tag" || return 1
    version="$(parse_component_manifest_version "$component" "$cache")" || return 1
    checked="$(stat -c '%Y' "$cache" 2>/dev/null)" || return 1
    now="$(date +%s)" || return 1
    [[ "$checked" =~ ^[0-9]+$ && "$now" =~ ^[0-9]+$ ]] && ((checked <= now)) || return 1
    COMPONENT_UPSTREAM_VERSIONS[$component]="$version"
    load_zygone_commit "$component" "$cache"
    COMPONENT_CHECKED_AT[$component]="$checked"
    COMPONENT_QUERY_STATUS[$component]=stale
    if [[ "$COMPONENT_CACHE_TTL" =~ ^[0-9]{1,8}$ ]] && ((now - checked < COMPONENT_CACHE_TTL)); then
        COMPONENT_QUERY_STATUS[$component]=cached
    fi
}

write_component_result() {
    local result="$1" status="$2" version="${3:--}" reason="${4:--}" checked="${5:-0}"
    local temporary="$result.tmp.$BASHPID"
    printf '%s\t%s\t%s\t%s\n' "$status" "$version" "$reason" "$checked" > "$temporary" && mv -f -- "$temporary" "$result"
}

fetch_component_release_version() {
    local component="$1" result_file="$2"
    local parts tag base_url manifest_name manifest manifest_size version cache temporary_cache
    local curl_pid curl_status http_status reason checked
    if ! component_supported "$component"; then
        write_component_result "$result_file" unsupported - unsupported_platform
        return
    fi
    local package
    if package="$(zygone_system_package "$component")"; then
        if version="$(zygone_candidate_version "$package")" && valid_component_version "$version"; then
            write_component_result "$result_file" ready "$version" - "$(date +%s)"
        else
            write_component_result "$result_file" error - system_index
        fi
        return
    fi
    if ! command -v curl >/dev/null 2>&1; then
        write_component_result "$result_file" error - missing_curl
        return
    fi
    if ! parts="$(component_release_parts "$component")" || ! manifest_name="$(component_release_manifest_name "$component")"; then
        write_component_result "$result_file" unsupported - unsupported_platform
        return
    fi
    tag="${parts%%$'\n'*}"
    manifest="$COMPONENT_VERSION_WORK_DIR/$component.manifest"
    base_url="$(component_download_base)"
    curl --fail --silent --show-error --location \
        --connect-timeout 3 --max-time 9 --max-filesize "$COMPONENT_MANIFEST_MAX_BYTES" \
        --header 'User-Agent: droidspaces-tui-components' \
        --write-out '%{http_code}' "${base_url%/}/$tag/$manifest_name" \
        --output "$manifest" > "$manifest.http" 2> "$manifest.error" &
    curl_pid=$!
    trap 'kill "$curl_pid" 2>/dev/null || true; wait "$curl_pid" 2>/dev/null || true; exit 1' HUP INT TERM
    if wait "$curl_pid"; then curl_status=0; else curl_status=$?; fi
    trap - HUP INT TERM
    http_status="$(cat "$manifest.http" 2>/dev/null)"
    if ((curl_status != 0)); then
        case "$curl_status" in
            5|6) reason=dns ;;
            7) reason=connection ;;
            22) if [[ "$http_status" =~ ^[0-9]{3}$ ]]; then reason="http_$http_status"; else reason=http_error; fi ;;
            28) reason=timeout ;;
            35|51|58|60) reason=tls ;;
            63) reason=manifest_too_large ;;
            *) reason="network_$curl_status" ;;
        esac
        write_component_result "$result_file" error - "$reason"
        return
    fi
    manifest_size="$(stat -c '%s' "$manifest" 2>/dev/null)" || manifest_size=0
    if [[ ! "$manifest_size" =~ ^[0-9]+$ ]] || ((manifest_size == 0 || manifest_size > COMPONENT_MANIFEST_MAX_BYTES)); then
        write_component_result "$result_file" error - invalid_manifest_size
        return
    fi
    if ! validate_component_manifest "$manifest" "$tag"; then
        write_component_result "$result_file" error - invalid_manifest
        return
    fi
    if ! version="$(parse_component_manifest_version "$component" "$manifest")"; then
        write_component_result "$result_file" error - no_unique_platform_asset
        return
    fi
    checked="$(date +%s)" || checked=0
    if prepare_user_directory "$TUI_USER_CACHE_DIR" && cache="$(component_cache_path "$component")"; then
        temporary_cache="$(mktemp "$TUI_USER_CACHE_DIR/.manifest.XXXXXXXX")" || temporary_cache=""
        if [[ -n "$temporary_cache" ]]; then
            cp -- "$manifest" "$temporary_cache" && mv -f -- "$temporary_cache" "$cache" || rm -f -- "$temporary_cache"
        fi
    fi
    write_component_result "$result_file" ready "$version" - "$checked"
}

component_versions_pending() {
    local component
    for component in "${COMPONENT_NAMES[@]}"; do
        [[ "${COMPONENT_REFRESHING[$component]:-false}" == true ]] && return 0
    done
    return 1
}

component_visible() {
    case "$1" in
        mesa|hangover|fonts|mission-center) return 0 ;;
        kde|gnome|niri|hyprland|mango|denial|anland-next|zygone-*)
            [[ "$DESKTOP_COMPONENT_MODE" == choose || "$DESKTOP_COMPONENT" == "$1" ]] ;;
        *) return 1 ;;
    esac
}

stop_component_version_workers() {
    local component pid
    for component in "${COMPONENT_NAMES[@]}"; do
        pid="${COMPONENT_VERSION_PIDS[$component]:-}"
        if [[ -n "$pid" ]]; then
            if kill -0 "$pid" 2>/dev/null; then kill "$pid" 2>/dev/null || true; fi
            wait "$pid" 2>/dev/null || true
            unset 'COMPONENT_VERSION_PIDS[$component]'
        fi
        COMPONENT_REFRESHING[$component]=false
    done
    if [[ -n "$COMPONENT_VERSION_WORK_DIR" && -d "$COMPONENT_VERSION_WORK_DIR" ]]; then
        rm -rf -- "$COMPONENT_VERSION_WORK_DIR"
    fi
    COMPONENT_VERSION_WORK_DIR=""
}

refresh_component_local_state() {
    local component="$1" actual stored record_status
    COMPONENT_INSTALLED[$component]=false
    COMPONENT_DRIFT[$component]=false
    COMPONENT_RECORD_STATUS[$component]=missing
    local package
    if package="$(zygone_system_package "$component")"; then
        if actual="$(zygone_installed_version "$package")" && valid_component_version "$actual"; then
            COMPONENT_INSTALLED[$component]=true
            COMPONENT_CURRENT_VERSIONS[$component]="$actual"
        else
            COMPONENT_CURRENT_VERSIONS[$component]="$(msg '未安装' 'not installed')"
        fi
        return
    fi
    if managed_component_installed "$component"; then
        COMPONENT_INSTALLED[$component]=true
        record_status="$(component_record_status "$component")"
        COMPONENT_RECORD_STATUS[$component]="$record_status"
        COMPONENT_CURRENT_VERSIONS[$component]="$(detect_current_component_version "$component" "$record_status")"
        if [[ "$record_status" == drift || "$record_status" == invalid ]]; then
            COMPONENT_DRIFT[$component]=true
        elif [[ "$record_status" == missing ]] && stored="$(stored_component_version "$component")" && actual="$(detected_component_package_version "$component")" && \
            ! component_version_equivalent "$component" "$actual" "$stored"; then
            COMPONENT_DRIFT[$component]=true
        fi
    else
        COMPONENT_CURRENT_VERSIONS[$component]="$(msg '未安装' 'not installed')"
    fi
}

start_component_version_checks() {
    local component result_file
    stop_component_version_workers
    COMPONENT_VERSION_WORK_DIR="$(mktemp -d -t droidspaces-component-versions.XXXXXXXX)" || COMPONENT_VERSION_WORK_DIR=""
    [[ -z "$COMPONENT_VERSION_WORK_DIR" ]] || chmod 0700 "$COMPONENT_VERSION_WORK_DIR" || true
    SPINNER_INDEX=0
    for component in "${COMPONENT_NAMES[@]}"; do
        COMPONENT_QUERY_REASON[$component]=""
        COMPONENT_CHECKED_AT[$component]=0
        COMPONENT_UPSTREAM_COMMITS[$component]=""
        COMPONENT_DRIFT[$component]=false
        COMPONENT_RECORD_STATUS[$component]=missing
        COMPONENT_INSTALLED[$component]=false
        if ! component_visible "$component"; then
            COMPONENT_CURRENT_VERSIONS[$component]=hidden
            COMPONENT_UPSTREAM_VERSIONS[$component]=hidden
            COMPONENT_QUERY_STATUS[$component]=hidden
            continue
        fi
        refresh_component_local_state "$component"
        COMPONENT_UPSTREAM_VERSIONS[$component]=pending
        COMPONENT_QUERY_STATUS[$component]=pending
        if ! component_supported "$component"; then
            COMPONENT_UPSTREAM_VERSIONS[$component]=""
            COMPONENT_QUERY_STATUS[$component]=unsupported
            COMPONENT_QUERY_REASON[$component]=unsupported_platform
            continue
        fi
        if ! zygone_system_package "$component" >/dev/null; then
            load_component_cache "$component" || true
        fi
        if [[ "${COMPONENT_QUERY_STATUS[$component]}" == cached && "$FORCE_COMPONENT_REFRESH" == false ]]; then continue; fi
        if [[ -z "$COMPONENT_VERSION_WORK_DIR" ]]; then
            COMPONENT_QUERY_REASON[$component]=temporary_directory
            if [[ "${COMPONENT_UPSTREAM_VERSIONS[$component]}" == pending ]]; then
                COMPONENT_QUERY_STATUS[$component]=error
                COMPONENT_UPSTREAM_VERSIONS[$component]=""
            else
                COMPONENT_QUERY_STATUS[$component]=stale
            fi
            continue
        fi
        COMPONENT_REFRESHING[$component]=true
    done
    COMPONENT_VERSION_DEADLINE=$((SECONDS + COMPONENT_VERSION_TIMEOUT))
    for component in "${COMPONENT_NAMES[@]}"; do
        [[ "${COMPONENT_REFRESHING[$component]}" == true ]] || continue
        result_file="$COMPONENT_VERSION_WORK_DIR/$component.result"
        fetch_component_release_version "$component" "$result_file" &
        COMPONENT_VERSION_PIDS[$component]=$!
    done
    FORCE_COMPONENT_REFRESH=false
}

poll_component_version_checks() {
    local component result_file status version reason checked pid
    COMPONENT_STATUS_CHANGED=false
    [[ -n "$COMPONENT_VERSION_WORK_DIR" ]] || return
    for component in "${COMPONENT_NAMES[@]}"; do
        [[ "${COMPONENT_REFRESHING[$component]:-false}" == true ]] || continue
        result_file="$COMPONENT_VERSION_WORK_DIR/$component.result"
        if [[ -f "$result_file" ]] && IFS=$'\t' read -r status version reason checked < "$result_file" && \
            [[ "$status" =~ ^(ready|error|unsupported)$ && "$checked" =~ ^[0-9]+$ && "$reason" =~ ^[a-zA-Z0-9_-]+$ ]] && \
            { [[ "$status" != ready ]] || valid_component_version "$version"; }; then
            COMPONENT_STATUS_CHANGED=true
            COMPONENT_REFRESHING[$component]=false
            COMPONENT_QUERY_REASON[$component]="${reason#-}"
            if [[ "$status" == ready ]]; then
                COMPONENT_UPSTREAM_VERSIONS[$component]="$version"
                COMPONENT_CHECKED_AT[$component]="$checked"
                load_zygone_commit "$component" "$COMPONENT_VERSION_WORK_DIR/$component.manifest"
                COMPONENT_QUERY_STATUS[$component]=ready
            elif [[ "${COMPONENT_CHECKED_AT[$component]:-0}" != 0 ]]; then
                COMPONENT_QUERY_STATUS[$component]=stale
            else
                COMPONENT_QUERY_STATUS[$component]="$status"
                COMPONENT_UPSTREAM_VERSIONS[$component]=""
            fi
            pid="${COMPONENT_VERSION_PIDS[$component]:-}"
            [[ -z "$pid" ]] || wait "$pid" 2>/dev/null || true
            unset 'COMPONENT_VERSION_PIDS[$component]'
        fi
    done
    if component_versions_pending && ((SECONDS >= COMPONENT_VERSION_DEADLINE)); then
        for component in "${COMPONENT_NAMES[@]}"; do
            [[ "${COMPONENT_REFRESHING[$component]:-false}" == true ]] || continue
            COMPONENT_QUERY_REASON[$component]=timeout
            if [[ "${COMPONENT_CHECKED_AT[$component]:-0}" != 0 ]]; then COMPONENT_QUERY_STATUS[$component]=stale
            else COMPONENT_QUERY_STATUS[$component]=error; COMPONENT_UPSTREAM_VERSIONS[$component]=""; fi
            COMPONENT_STATUS_CHANGED=true
        done
        stop_component_version_workers
    fi
    component_versions_pending || stop_component_version_workers
}

retry_component_version_check() {
    local component="$1" pid="${COMPONENT_VERSION_PIDS[$1]:-}"
    [[ -n "$pid" ]] && { kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; }
    if [[ -z "$COMPONENT_VERSION_WORK_DIR" ]]; then
        COMPONENT_VERSION_WORK_DIR="$(mktemp -d -t droidspaces-component-versions.XXXXXXXX)" || return 1
    fi
    rm -f -- "$COMPONENT_VERSION_WORK_DIR/$component.result"
    refresh_component_local_state "$component"
    COMPONENT_QUERY_REASON[$component]=""
    if [[ "${COMPONENT_CHECKED_AT[$component]:-0}" == 0 ]]; then
        COMPONENT_UPSTREAM_VERSIONS[$component]=pending
        COMPONENT_QUERY_STATUS[$component]=pending
    fi
    COMPONENT_REFRESHING[$component]=true
    COMPONENT_VERSION_DEADLINE=$((SECONDS + COMPONENT_VERSION_TIMEOUT))
    fetch_component_release_version "$component" "$COMPONENT_VERSION_WORK_DIR/$component.result" &
    COMPONENT_VERSION_PIDS[$component]=$!
    DYNAMIC_MENU_DRAWN=false
}

component_query_reason_display() {
    local reason="${COMPONENT_QUERY_REASON[$1]:-}"
    case "$reason" in
        '') return ;;
        timeout) msg '查询超时' 'Query timed out' ;;
        dns) msg 'DNS 解析失败' 'DNS lookup failed' ;;
        connection) msg '连接失败' 'Connection failed' ;;
        tls) msg 'TLS 校验失败' 'TLS verification failed' ;;
        system_index) msg '软件源索引不可用或没有候选包' 'Repository index or candidate unavailable' ;;
        missing_curl) msg '缺少 curl' 'curl is missing' ;;
        unsupported_platform) msg '不支持此系统/架构' 'Unsupported system/architecture' ;;
        http_*) printf 'HTTP %s' "${reason#http_}" ;;
        invalid_manifest|invalid_manifest_size|manifest_too_large|no_unique_platform_asset) msg '发布清单无效或缺少对应包' 'Invalid manifest or missing platform package' ;;
        *) msg "查询失败（$reason）" "Query failed ($reason)" ;;
    esac
}

component_upstream_display() {
    local component="$1" value="${COMPONENT_UPSTREAM_VERSIONS[$1]:-}"
    if [[ "$value" == pending ]]; then
        printf '%b%s%b' "$COLOR_CYAN" "${SPINNER_FRAMES[$((SPINNER_INDEX % ${#SPINNER_FRAMES[@]}))]}" "$COLOR_RESET"
    elif [[ -z "$value" ]]; then
        component_query_reason_display "$component"
    else
        printf '%s' "$value"
        case "${COMPONENT_QUERY_STATUS[$component]:-}" in
            cached) printf ' (%s)' "$(msg '缓存' 'cached')" ;;
            stale) printf ' (%s)' "$(msg '历史缓存' 'stale cache')" ;;
        esac
        if [[ "${COMPONENT_CHECKED_AT[$component]:-0}" != 0 ]]; then
            printf ' · %s' "$(date -d "@${COMPONENT_CHECKED_AT[$component]}" '+%m-%d %H:%M' 2>/dev/null)"
        fi
        if [[ -n "${COMPONENT_QUERY_REASON[$component]:-}" ]]; then printf ' · %s' "$(component_query_reason_display "$component")"; fi
    fi
}

component_status_display() {
    local component="$1" comparison
    if [[ "${COMPONENT_QUERY_STATUS[$component]:-}" == unsupported ]]; then
        printf '%b%s%b' "$COLOR_DIM" "$(msg '不支持' 'unsupported')" "$COLOR_RESET"
    elif [[ "${COMPONENT_INSTALLED[$component]:-false}" == false ]]; then
        printf '%b%s%b' "$COLOR_DIM" "$(msg '未安装' 'not installed')" "$COLOR_RESET"
    elif [[ "${COMPONENT_DRIFT[$component]:-false}" == true ]]; then
        printf '%b%s%b' "$COLOR_YELLOW" "$(msg '版本记录已变化' 'version record differs')" "$COLOR_RESET"
    elif [[ "${COMPONENT_QUERY_STATUS[$component]:-}" == stale ]]; then
        printf '%b%s%b' "$COLOR_YELLOW" "$(msg '离线/历史状态' 'offline / stale state')" "$COLOR_RESET"
    elif [[ "${COMPONENT_QUERY_STATUS[$component]:-}" == error ]]; then
        printf '%b%s%b' "$COLOR_YELLOW" "$(component_query_reason_display "$component")" "$COLOR_RESET"
    elif [[ "${COMPONENT_UPSTREAM_VERSIONS[$component]:-}" == pending ]]; then
        component_upstream_display "$component"
    else
        comparison="$(component_version_comparison "$component")"
        case "$comparison" in
            equal) printf '%b%s%b' "$COLOR_GREEN" "$(msg '当前已是最新版本' 'up to date')" "$COLOR_RESET" ;;
            changed) printf '%b%s%b' "$COLOR_YELLOW" "$(msg '同版本源码有更新' 'source revision changed')" "$COLOR_RESET" ;;
            older) printf '%b%s%b' "$COLOR_YELLOW" "$(msg '检测到更新' 'update available')" "$COLOR_RESET" ;;
            newer) printf '%b%s%b' "$COLOR_CYAN" "$(msg '本地版本较新' 'local version is newer')" "$COLOR_RESET" ;;
            *) printf '%b%s%b' "$COLOR_YELLOW" "$(msg '版本未知/无法比较' 'unknown / incomparable version')" "$COLOR_RESET" ;;
        esac
    fi
}

desktop_selection_status_display() {
    local component first="" status
    for component in kde gnome niri hyprland mango denial anland-next zygone-kde zygone-gnome zygone-niri zygone-hyprland zygone-mango zygone-denial; do
        [[ "${COMPONENT_INSTALLED[$component]:-false}" == true ]] || continue
        [[ -n "$first" ]] || first="$component"
        status="$(component_version_comparison "$component")"
        if [[ "${COMPONENT_QUERY_STATUS[$component]:-}" == error || "${COMPONENT_QUERY_STATUS[$component]:-}" == stale || \
              "${COMPONENT_DRIFT[$component]:-false}" == true || "$status" != equal ]]; then
            component_status_display "$component"
            return
        fi
    done
    if [[ -n "$first" ]]; then component_status_display "$first"
    else printf '%b%s%b' "$COLOR_DIM" "$(msg '未安装' 'not installed')" "$COLOR_RESET"; fi
}


print_component_status() {
    ui_status_row "$1" "$2" "$(component_status_display "$3")"
}
pause_menu() {
    local unused
    printf '\n%s' "$(msg '按 Enter 返回菜单...' 'Press Enter to return to the menu...')"
    IFS= read -r unused || true
}

confirm_run() {
    local answer
    printf '%s [y/N]: ' "$(msg "确认运行 $1？" "Run $1?")"
    IFS= read -r answer || return 1
    case "${answer,,}" in
        y|yes|1|是) return 0 ;;
        *) return 1 ;;
    esac
}

invoke_component_installer() {
    local component="$1" installer="$2"
    shift 2
    # Zygone uses one installer for all four compositors.
    if [[ "$component" == zygone-* ]]; then
        set -- "${component#zygone-}" "$@"
    fi
    "$installer" "$@"
}

run_component() {
    local component="${1:-}"
    local label="${2:-}"
    local installer status skip_confirm=false argument
    local -a source_argument=()
    local -a gpu_mode_args=()

    if [[ $# -ge 2 ]]; then
        shift 2
    else
        set --
    fi
    for argument in "$@"; do
        [[ "$argument" != --choose-version ]] || skip_confirm=true
    done
    if [[ "$component" == mesa ]] && is_universal_gpu_image; then
        local has_media_only=false has_install_or_uninstall=false
        for argument in "$@"; do
            case "$argument" in
                --media-only) has_media_only=true ;;
                --install-adreno|--uninstall-adreno|--install-mali|--uninstall-mali|--uninstall) has_install_or_uninstall=true ;;
            esac
        done
        if [[ "$has_media_only" == false && "$has_install_or_uninstall" == false ]]; then
            gpu_mode_args=(--install-adreno)
        fi
    fi

    clear_screen
    draw_header
    printf '\n%b%s%b\n\n' "$COLOR_BOLD" "$label" "$COLOR_RESET"

    if ! component_supported "$component"; then
        printf '%b%s%b\n' "$COLOR_YELLOW" \
            "$(msg '当前系统或架构不在该安装器的支持范围内。' \
                'The current system or architecture is not supported by this installer.')" \
            "$COLOR_RESET"
        pause_menu
        return
    fi

    if ! installer="$(resolve_installer "$component")"; then
        printf '%b%s%b\n' "$COLOR_RED" \
            "$(msg '找不到对应的安装脚本。' 'The installer script could not be found.')" \
            "$COLOR_RESET"
        pause_menu
        return
    fi

    printf '%s: %s\n' "$(msg '安装器' 'Installer')" "$installer"
    printf '%s: %s\n\n' "$(msg '下载源' 'Source')" "$(source_label)"
    if [[ "$skip_confirm" == false ]]; then
        confirm_run "$label" || return
    fi

    case "$DOWNLOAD_SOURCE" in
        1) source_argument=(--1) ;;
        2) source_argument=(--2) ;;
        3) source_argument=(--3) ;;
    esac

    printf '\n%b%s%b\n\n' "$COLOR_BLUE" \
        "$(msg '安装器开始运行。' 'Starting installer.')" "$COLOR_RESET"
    COMPONENT_REFRESH_REQUIRED=true
    if invoke_component_installer "$component" "$installer" "${source_argument[@]}" "$@" "${gpu_mode_args[@]}"; then
        status=0
    else
        status=$?
    fi

    printf '\n'
    if ((status == 0)); then
        printf '%b%s%b\n' "$COLOR_GREEN" \
            "$(msg "$label 已完成。" "$label completed.")" "$COLOR_RESET"
    else
        printf '%b%s%b\n' "$COLOR_RED" \
            "$(msg "$label 失败，退出码：$status。" "$label failed with exit code $status.")" \
            "$COLOR_RESET"
    fi
    pause_menu
}

run_component_uninstall() {
    local component="$1" label="$2" installer status
    local -a gpu_uninstall_args=()

    clear_screen
    draw_header
    printf '\n%b%s%b\n\n' "$COLOR_BOLD" "$label" "$COLOR_RESET"
    if [[ "${COMPONENT_INSTALLED[$component]:-false}" == false ]]; then
        printf '%b%s%b\n' "$COLOR_RED" "$(msg '该组件尚未安装。' 'This component is not installed.')" "$COLOR_RESET"
        pause_menu
        return
    fi
    if ! installer="$(resolve_installer "$component")"; then
        printf '%b%s%b\n' "$COLOR_RED" \
            "$(msg '找不到对应的安装脚本。' 'The installer script could not be found.')" "$COLOR_RESET"
        pause_menu
        return
    fi
    printf '%b%s%b\n\n' "$COLOR_YELLOW" \
        "$(msg '替换系统组件将恢复发行版官方包；独立组件将被移除。' \
            'Replaced system components will be restored to distribution packages; standalone components will be removed.')" \
        "$COLOR_RESET"
    confirm_run "$(msg "卸载 $label" "uninstall $label")" || return
    printf '\n'
    COMPONENT_REFRESH_REQUIRED=true
    if [[ "$component" == mesa ]] && is_universal_gpu_image; then
        gpu_uninstall_args=(--uninstall-adreno)
    else
        gpu_uninstall_args=(--uninstall)
    fi
    if invoke_component_installer "$component" "$installer" "${gpu_uninstall_args[@]}"; then
        status=0
    else
        status=$?
    fi
    if ((status == 0)); then
        printf '\n%b%s%b\n' "$COLOR_GREEN" \
            "$(msg "$label 已卸载。" "$label was uninstalled.")" "$COLOR_RESET"
    else
        printf '\n%b%s%b\n' "$COLOR_RED" \
            "$(msg "$label 卸载失败，退出码：$status。" \
                "$label uninstall failed with exit code $status.")" "$COLOR_RESET"
    fi
    pause_menu
}

zygone_compositor_prebuilt_supported() {
    local compositor="$1"
    is_arm64 || return 1
    case "$compositor:$SYSTEM_ID:$SYSTEM_VERSION" in
        niri:debian:13*|niri:ubuntu:26.04*) return 0 ;;
        hyprland:fedora:43*|hyprland:fedora:44*|hyprland:fedora:45*) return 0 ;;
        mango:debian:13*|mango:ubuntu:26.04*|mango:fedora:43*|mango:fedora:44*|mango:fedora:45*|mango:arch:*|mango:archarm:*|mango:archlinux:*) return 0 ;;
        denial:debian:13*|denial:ubuntu:26.04*|denial:fedora:43*|denial:fedora:44*|denial:fedora:45*|denial:arch:*|denial:archarm:*|denial:archlinux:*) return 0 ;;
        *) return 1 ;;
    esac
}

# Keep the package selection local and repeat it in the privileged process.
# No package name, repository or option is accepted from remote metadata.
zygone_system_package() {
    [[ "$1" == zygone-* ]] || return 1
    is_arm64 || return 1
    case "$SYSTEM_ID:$SYSTEM_VERSION" in
        debian:13*|ubuntu:26.04*|fedora:43*|fedora:44*|fedora:45*|arch:*|archarm:*|archlinux:*) ;;
        *) return 1 ;;
    esac
    case "$1:$SYSTEM_ID" in
        zygone-kde:debian|zygone-kde:ubuntu) printf kwin-wayland ;;
        zygone-kde:fedora)
            if rpm -q kwin-wayland >/dev/null 2>&1; then printf kwin-wayland; else printf kwin; fi ;;
        zygone-kde:*) printf kwin ;;
        zygone-gnome:debian|zygone-gnome:ubuntu) printf mutter-common ;;
        zygone-gnome:*) printf mutter ;;
        zygone-niri:fedora|zygone-niri:arch*) printf niri ;;
        zygone-hyprland:debian|zygone-hyprland:ubuntu|zygone-hyprland:arch*) printf hyprland ;;
        *) return 1 ;;
    esac
}

zygone_installed_version() {
    if [[ "$SYSTEM_ID" == fedora ]]; then
        rpm -q --queryformat '%{EPOCHNUM}:%{VERSION}-%{RELEASE}\n' "$1" 2>/dev/null | sed 's/^0://'
    else
        installed_package_version "$1"
    fi
}

zygone_candidate_version() {
    local package="$1"
    local -a policy=()
    case "$SYSTEM_ID" in
        debian|ubuntu)
            if [[ "$SYSTEM_ID:$package" == debian:hyprland ]]; then
                policy=(-t trixie-backports)
            fi
            # APT can report only the installed version even with no lists.
            LC_ALL=C apt-cache "${policy[@]}" policy "$package" 2>/dev/null | awk '
                $1 == "Candidate:" { version=$2 }
                $NF == "Packages" { indexed=1 }
                END { if (!indexed || !version || version=="(none)") exit 1; print version }'
            ;;
        fedora)
            LC_ALL=C timeout 8 dnf -q repoquery --available --arch=aarch64 --latest-limit=1 \
                --queryformat='%{evr}\n' "$package" 2>/dev/null | sort -u
            ;;
        arch|archarm|archlinux)
            LC_ALL=C pacman -Si "$package" 2>/dev/null | awk '$1=="Version" && $2==":" && !seen++ {print $3}'
            ;;
    esac
}

update_zygone_system_package() {
    local component="$1" action="$2" package
    package="$(zygone_system_package "$component")" || return 2
    local -a args=("$package")
    case "$SYSTEM_ID" in
        debian|ubuntu)
            apt-get update || return 1
            [[ "$action" == install ]] || return 0
            case "$package" in
                hyprland)
                    args+=(xdg-desktop-portal-hyprland)
                    if [[ "$SYSTEM_ID" == debian ]]; then
                        args=(hyprland/trixie-backports xdg-desktop-portal-hyprland/trixie-backports)
                    fi ;;
                mutter-common) args+=(gnome-shell) ;;
            esac
            apt-get install --no-remove --no-install-recommends "${args[@]}"
            ;;
        fedora)
            if [[ "$action" == refresh ]]; then dnf --refresh makecache; return; fi
            [[ "$package" != niri ]] || args+=(xwayland-satellite)
            [[ "$package" != mutter ]] || args+=(gnome-shell)
            if rpm -q "$package" >/dev/null 2>&1; then
                dnf --refresh upgrade "${args[@]}"
            else
                dnf --refresh install "${args[@]}"
            fi
            ;;
        arch|archarm|archlinux)
            [[ "$action" == install ]] || return 2
            case "$package" in
                niri) args+=(xwayland-satellite) ;;
                hyprland) args+=(xdg-desktop-portal-hyprland) ;;
                mutter) args+=(gnome-shell) ;;
            esac
            # Keep the sync database and installed system in step.
            pacman -Syu --needed "${args[@]}"
            ;;
    esac
}

run_zygone_system_action() {
    local component="$1" action="$2" label="$3" prompt
    if [[ "$action" == refresh ]]; then
        prompt="$(msg '刷新系统软件源索引' 'Refresh system repository metadata')"
    elif [[ "$SYSTEM_ID" == arch* ]]; then
        prompt="$(msg "安装或更新 $label 并升级整个 Arch 系统 (pacman -Syu)" "Install/update $label and upgrade all Arch packages (pacman -Syu)")"
    else
        prompt="$(msg "通过系统软件源安装或更新 $label" "Install/update $label from system repositories")"
    fi
    confirm_run "$prompt" || return
    COMPONENT_REFRESH_REQUIRED=true
    if ! run_system_tool_as_root zygone-system "$component" "$action"; then
        printf '%s\n' "$(msg '软件包管理器操作失败或已取消。' 'Package manager failed or was cancelled.')" >&2
    fi
    pause_menu
}

desktop_component_selection_menu() {
    local choice read_status selected
    begin_dynamic_menu
    while :; do
        poll_component_version_checks
        if [[ "$DYNAMIC_MENU_DRAWN" == false || "$COMPONENT_STATUS_CHANGED" == true ]] || \
            ! dynamic_ui_supported; then
            detect_zygone_bridge
            draw_dynamic_menu_frame
            draw_header "$(msg '桌面组件与会话' 'Desktop components & sessions')"
            ui_blank
            ui_group "$(msg 'Anland 桌面组件（含 patched Xwayland）' 'Anland desktop components (patched Xwayland)')"
            print_component_status "1" "Anland KDE (KWin/Xwayland)" "kde"
            print_component_status "2" "Anland GNOME (Mutter/Xwayland)" "gnome"
            print_component_status "3" "Anland Niri (Niri/Xwayland)" "niri"
            print_component_status "4" "Anland Next session" "anland-next"
            print_component_status "5" "Anland Hyprland" "hyprland"
            print_component_status "6" "Anland Mango" "mango"
            print_component_status "7" "Anland Denial" "denial"
            ui_blank
            ui_group "$(msg 'Zygone 桌面与原版合成器' 'Zygone desktop & vanilla compositors')"
            ui_status_row "8" "$(msg 'Zygone 控制与双模式切换' 'Zygone control & backend switch')" "$(zygone_status_display)"
            print_component_status "9" "Zygone Niri" "zygone-niri"
            print_component_status "10" "Zygone Hyprland" "zygone-hyprland"
            print_component_status "11" "Zygone Mango" "zygone-mango"
            print_component_status "12" "Zygone Denial" "zygone-denial"
            print_component_status "13" "Zygone KDE (KWin)" "zygone-kde"
            print_component_status "14" "Zygone GNOME (Mutter)" "zygone-gnome"
            ui_blank
            ui_footer 0 "$(msg '返回' 'Back')"
        fi
        draw_dynamic_menu_prompt
        read_dynamic_menu_choice
        read_status=$?
        if ((read_status == 2)); then
            restore_dynamic_menu_echo
            return
        fi
        ((read_status == 0)) || continue
        choice="$MENU_CHOICE"
        [[ -n "$choice" ]] || continue
        case "${choice,,}" in
            1)
                restore_dynamic_menu_echo
                component_menu "kde" "Anland KDE (KWin/Xwayland)"
                return
                ;;
            2)
                restore_dynamic_menu_echo
                component_menu "gnome" "Anland GNOME (Mutter/Xwayland)"
                return
                ;;
            3)
                restore_dynamic_menu_echo
                component_menu "niri" "Anland Niri (Niri/Xwayland)"
                return
                ;;
            4)
                restore_dynamic_menu_echo
                component_menu "anland-next" "Anland Next session"
                return
                ;;
            5|6|7)
                restore_dynamic_menu_echo
                case "$choice" in
                    5) component_menu hyprland "Anland Hyprland" ;;
                    6) component_menu mango "Anland Mango" ;;
                    7) component_menu denial "Anland Denial" ;;
                esac
                return
                ;;
            8)
                restore_dynamic_menu_echo
                zygone_helper || pause_menu
                COMPONENT_REFRESH_REQUIRED=true
                return
                ;;
            9|10|11|12|13|14)
                case "$choice" in
                    9) selected=niri ;;
                    10) selected=hyprland ;;
                    11) selected=mango ;;
                    12) selected=denial ;;
                    13) selected=kde ;;
                    14) selected=gnome ;;
                esac
                component_supported "zygone-$selected" || continue
                restore_dynamic_menu_echo
                component_menu "zygone-$selected" "Zygone $(desktop_profile_label "$selected")"
                return
                ;;
            0|q)
                restore_dynamic_menu_echo
                return
                ;;
        esac
    done
}

gpu_helper() {
    local helper="$GPU_HELPER_INSTALLED"
    [[ ! -f "$GPU_HELPER_LOCAL" ]] || helper="$GPU_HELPER_LOCAL"
    if [[ ! -f "$helper" || ! -r "$helper" ]]; then
        printf '%s' "$(msg 'GPU 切换脚本未安装，请更新 TUI。' 'GPU helper is missing; update the TUI.')" >&2
        return 1
    fi
    bash "$helper" "$@"
}

is_universal_gpu_image() {
    local marker="${DROIDSPACES_GPU_INSTALL_MODE_FILE:-/etc/droidspaces/gpu-install-mode}" content
    [[ -f "$marker" && ! -L "$marker" && -r "$marker" ]] || return 1
    content="$(cat -- "$marker" 2>/dev/null || true)"
    content="${content//$'\r'/}"
    content="${content//$'\n'/}"
    [[ "$content" == universal ]]
}

zygone_helper() {
    local helper="$ZYGONE_HELPER_INSTALLED"
    [[ ! -f "$ZYGONE_HELPER_LOCAL" ]] || helper="$ZYGONE_HELPER_LOCAL"
    if [[ ! -f "$helper" || ! -r "$helper" ]]; then
        printf '%s\n' "$(msg 'Zygone 控制脚本未安装，请更新 TUI。' 'Zygone helper is missing; update the TUI.')" >&2
        return 1
    fi
    bash "$helper" "$@"
}

gpu_status_display() {
    local scope="$1" api="$2" value
    if ! value="$(gpu_helper --status "$scope" "$api" 2>/dev/null)"; then
        printf '%s' "$(msg '未知' 'unknown')"
        return
    fi
    value="${value//$'\n'/ }"
    value="${value//$'\r'/ }"
    if [[ -z "$value" ]]; then
        value="$(msg '未指定' 'not specified')"
    fi
    printf '%s' "$value"
}

video_driver_path() {
    case "$SYSTEM_ID" in
        debian|ubuntu) printf '/usr/lib/aarch64-linux-gnu/dri/msm_drm_drv_video.so' ;;
        fedora) printf '/usr/lib64/dri/msm_drm_drv_video.so' ;;
        arch|archarm|archlinux) printf '/usr/lib/dri/msm_drm_drv_video.so' ;;
        *) return 1 ;;
    esac
}

video_unknown_version() {
    local driver="$1" description="$2" digest
    printf '%s' "$description"
    if digest="$(sha256sum "$driver" 2>/dev/null)"; then
        digest="${digest%% *}"
        if [[ "$digest" =~ ^[0-9a-f]{64}$ ]]; then
            printf ' [sha256:%s]' "${digest:0:12}"
        fi
    fi
}

video_current_version() {
    local driver version recorded_sha actual_sha
    if ! driver="$(video_driver_path)"; then
        printf '%s' "$(msg '当前系统不支持' 'unsupported system')"
    elif [[ ! -f "$driver" ]]; then
        printf '%s' "$(msg '未安装' 'not installed')"
    elif version="$(stored_component_version video)"; then
        # New records bind the version to the installed bytes. A driver
        # replaced outside this installer must not retain a stale version.
        recorded_sha="$(sed -n '2s/^sha256=//p' "$COMPONENT_STATE_DIR/video.version")"
        if [[ -n "$recorded_sha" ]]; then
            actual_sha="$(sha256sum "$driver" 2>/dev/null)" || actual_sha=""
            actual_sha="${actual_sha%% *}"
            if [[ ! "$recorded_sha" =~ ^[0-9a-f]{64}$ || "$actual_sha" != "$recorded_sha" ]]; then
                video_unknown_version "$driver" "$(msg '已安装（文件已变更，版本未知）' 'installed (file changed; version unknown)')"
                return
            fi
        fi
        printf '%s' "$version"
    else
        video_unknown_version "$driver" "$(msg '已安装（版本未知）' 'installed (version unknown)')"
    fi
}

video_monitor_support() {
    local driver status
    if ! driver="$(video_driver_path)"; then
        printf '%s' "$(msg '当前系统不支持' 'unsupported system')"
    elif [[ ! -f "$driver" ]]; then
        printf '%s' "$(msg '未安装驱动' 'driver not installed')"
    elif LC_ALL=C grep -aFq -- 'DMD_VIDEO_STATS_PROTOCOL=1' "$driver" 2>/dev/null; then
        printf '%s' "$(msg '支持监控协议 v1' 'monitoring protocol v1 supported')"
    else
        status=$?
        if ((status == 1)); then
            printf '%s' "$(msg '不支持（旧版或其他驱动）' 'unsupported (older or other driver)')"
        else
            printf '%s' "$(msg '未知（无法读取驱动）' 'unknown (cannot read driver)')"
        fi
    fi
}

run_video_monitor() {
    local helper="$VIDEO_HELPER_INSTALLED" status saved_int_trap
    local -a arguments=()
    restore_dynamic_menu_echo
    [[ ! -f "$VIDEO_HELPER_LOCAL" ]] || helper="$VIDEO_HELPER_LOCAL"
    if [[ ! -f "$helper" || ! -r "$helper" ]]; then
        printf '%s\n' "$(msg '视频监控脚本未安装，请更新 TUI。' 'The video monitor is missing; update the TUI.')" >&2
        pause_menu
        return 1
    fi
    [[ -t 0 && -t 1 ]] || arguments+=(--once)
    saved_int_trap="$(trap -p INT)"
    # Catch SIGINT in the waiting parent without ignoring it in the child.
    # The monitor handles Ctrl+C and restores its own terminal before returning.
    trap ':' INT
    if bash "$helper" "${arguments[@]}"; then
        status=0
    else
        status=$?
    fi
    if [[ -n "$saved_int_trap" ]]; then
        eval "$saved_int_trap"
    else
        trap - INT
    fi
    if ((status != 0)); then
        printf '%s\n' "$(msg "视频监控退出，状态码：$status。" "The video monitor exited with status $status.")" >&2
        pause_menu
    fi
    return "$status"
}

run_video_action() {
    case "$1" in
        update) run_component mesa "$(msg '更新/安装视频编解码驱动' 'Update/install video codec driver')" --media-only ;;
        uninstall) run_component mesa "$(msg '卸载视频编解码驱动' 'Uninstall video codec driver')" --media-only --uninstall ;;
        monitor) run_video_monitor ;;
        *) return 2 ;;
    esac
}

draw_video_menu_content() {
    local monitoring monitor_color="$COLOR_DIM"
    monitoring="$(video_monitor_support)"
    if [[ "$monitoring" == "$(msg '支持监控协议 v1' 'monitoring protocol v1 supported')" ]]; then
        monitoring="$(msg '可用 · 协议 v1' 'Available · protocol v1')"
        monitor_color="$COLOR_GREEN"
    fi
    draw_header "$(msg 'Mesa / 视频编解码' 'Mesa / Video codecs')"
    ui_blank
    ui_group "$(msg '驱动状态' 'Driver status')"
    ui_line "$(msg '视频驱动版本' 'Video driver version')" "$COLOR_DIM"
    ui_wrap "$(video_current_version)" "$COLOR_BOLD"
    ui_key_value "$(msg '监控' 'Monitoring')" "$monitoring" "$monitor_color"
    ui_blank
    ui_group "$(msg '维护' 'Maintenance')"
    ui_action 1 "$(msg '更新/安装' 'Update/install')" "$(msg '获取最新视频驱动' 'Get the latest video driver')"
    ui_action 2 "$(msg '卸载' 'Uninstall')" "$(msg '移除视频编解码驱动' 'Remove the video driver')" "$COLOR_RED"
    ui_blank
    ui_group "$(msg '运行状态' 'Activity')"
    ui_action 3 "$(msg '实时监控' 'Live monitoring')" "$(msg '格式 · 硬件状态 · 分辨率 · FPS' 'Codec · Hardware · Size · FPS')"
    ui_blank
    ui_wrap "$(msg '更换驱动后需重启应用；磁盘支持不代表应用已加载。' 'Restart apps after changing the driver; disk support does not confirm the loaded driver.')" "$COLOR_DIM"
    ui_footer 0 "$(msg '返回' 'Back')"
}

draw_component_menu_content() {
    local component="$1" label="$2"
    draw_header "$label"
    ui_blank
    ui_key_value "$(msg '状态' 'Status')" "$(component_status_display "$component")"
    ui_key_value "$(msg '当前版本' 'Installed')" "${COMPONENT_CURRENT_VERSIONS[$component]}"
    local package
    if package="$(zygone_system_package "$component")"; then
        ui_key_value "$(msg '系统软件包' 'System package')" "$package"
        ui_key_value "$(msg '候选版本' 'Candidate')" "$(component_upstream_display "$component")"
        ui_blank
        ui_group "$(msg '管理' 'Manage')"
        if [[ "$SYSTEM_ID" == arch* ]]; then
            ui_action 1 "$(msg '安装/更新并升级整个系统 (pacman -Syu)' 'Install/update with full system upgrade (pacman -Syu)')"
        else
            ui_action 1 "$(msg '更新/安装' 'Update/install')"
            ui_action R "$(msg '刷新系统软件源索引' 'Refresh system repository metadata')"
        fi
        ui_action F "$(msg '重新查询软件源索引' 'Recheck repository index')"
        ui_footer 0 "$(msg '返回' 'Back')"
        return
    fi
    ui_key_value "$(msg '上游版本' 'Available')" "$(component_upstream_display "$component")"
    if [[ "$component" == mesa ]]; then
        ui_blank
        ui_group "$(msg '渲染路径' 'Rendering paths')"
        ui_key_value "$(msg 'OpenGL 当前' 'OpenGL now')" "$(gpu_status_display current opengl)" "$COLOR_GREEN"
        ui_key_value "$(msg 'OpenGL 下次启动' 'OpenGL next start')" "$(gpu_status_display saved opengl)" "$COLOR_LIGHT_YELLOW"
        ui_key_value "$(msg 'Vulkan 当前' 'Vulkan now')" "$(gpu_status_display current vulkan)" "$COLOR_GREEN"
        ui_key_value "$(msg 'Vulkan 下次启动' 'Vulkan next start')" "$(gpu_status_display saved vulkan)" "$COLOR_LIGHT_YELLOW"
    fi
    ui_blank
    ui_group "$(msg '管理' 'Manage')"
    if [[ "$component" == mesa ]]; then
        ui_action 1 "$(msg '更新/安装 Mesa（包含视频驱动）' 'Update/install Mesa (includes video driver)')"
        ui_action 2 "$(msg '卸载 Mesa（包含视频驱动）' 'Uninstall Mesa (includes video driver)')" '' "$COLOR_RED"
        ui_action 3 "$(msg '切换 OpenGL / Vulkan 路径' 'Switch OpenGL / Vulkan paths')"
        ui_action 4 "$(msg '选择 Mesa 版本' 'Select Mesa version')"
        ui_action 5 "$(msg '视频编解码' 'Video codecs')" "$(msg '驱动维护与实时监控' 'Driver maintenance and live monitoring')"
        if ! is_universal_gpu_image && { [[ "$SYSTEM_ID" == debian ]] || [[ "$SYSTEM_ID" == ubuntu ]]; }; then
            ui_action 6 "$(msg '修复旧版 APT Vulkan 依赖 (#8)' 'Repair legacy APT Vulkan dependency (#8)')" \
                "$(msg '安装受 dpkg 管理的 droidspaces-turnip-icd 兼容包' 'Install the dpkg-managed droidspaces-turnip-icd package')"
        fi
    else
        ui_action 1 "$(msg '更新/安装' 'Update/install')"
        ui_action 2 "$(msg '卸载' 'Uninstall')" '' "$COLOR_RED"
    fi
    ui_action F "$(msg '刷新/重试此项' 'Refresh / retry this component')"
    ui_footer 0 "$(msg '返回' 'Back')"
}

draw_main_menu_content() {
    detect_zygone_bridge
    draw_header "$(msg '组件管理' 'Components')"
    ui_blank
    ui_group "$(msg '图形与桌面' 'Graphics & desktop')"
    print_component_status 1 'Mesa + VA-API' mesa
    if [[ "$DESKTOP_COMPONENT_MODE" == zygone-control ]]; then
        ui_status_row 2 "$DESKTOP_COMPONENT_LABEL" "$(zygone_status_display)"
    elif [[ "$DESKTOP_COMPONENT_MODE" == direct ]]; then
        print_component_status 2 "$DESKTOP_COMPONENT_LABEL" "$DESKTOP_COMPONENT"
    else
        ui_status_row 2 "$(msg '桌面组件与会话' 'Desktop components & sessions')" "$(desktop_selection_status_display)"
    fi
    ui_blank
    ui_group "$(msg 'Windows 应用' 'Windows apps')"
    print_component_status 3 'Hangover Wine' hangover
    print_component_status 4 "$(msg 'Wine 字体' 'Wine fonts')" fonts
    ui_blank
    ui_group "$(msg '系统应用' 'System apps')"
    print_component_status 5 'Mission Center' mission-center
    ui_blank
    ui_group "$(msg '工具' 'Tools')"
    ui_action_pair S "$(msg '软件源设置' 'Source settings')" C "$(msg '清理下载缓存' 'Clean download cache')"
    ui_action_pair R "$(msg '回收镜像空间' 'Reclaim image space')" U "$(msg '检查与安装更新' 'Check & install updates')"
    ui_action_pair F "$(msg '刷新组件状态' 'Refresh component status')" A "$(msg '关于与支持范围' 'About & support')"
    if [[ "$DISPLAY_BACKEND" == zygone-wayland || "$ZYGONE_AVAILABLE" == true ]]; then
        ui_action_pair B "$(msg '切换显示模式' 'Display backend')" Z "$(msg 'Zygone 控制' 'Zygone control')"
    else
        ui_action B "$(msg '切换显示模式' 'Display backend')" "$(msg 'Anland ↔ Zygone 双向切换' 'Switch Anland ↔ Zygone')"
    fi
    ui_footer Q "$(msg '退出' 'Quit')"
}

video_codec_menu() {
    local choice read_status
    begin_dynamic_menu
    while :; do
        poll_component_version_checks
        if [[ "$DYNAMIC_MENU_DRAWN" == false || "$COMPONENT_STATUS_CHANGED" == true ]] || \
            ! dynamic_ui_supported; then
            draw_dynamic_menu_frame
            draw_video_menu_content
        fi
        draw_dynamic_menu_prompt
        read_dynamic_menu_choice
        read_status=$?
        if ((read_status == 2)); then
            restore_dynamic_menu_echo
            return
        fi
        ((read_status == 0)) || continue
        choice="$MENU_CHOICE"
        case "${choice,,}" in
            1|2|3)
                restore_dynamic_menu_echo
                case "$choice" in
                    1) run_video_action update ;;
                    2) run_video_action uninstall ;;
                    3) run_video_action monitor ;;
                esac
                begin_dynamic_menu
                ;;
            0|q) restore_dynamic_menu_echo; return ;;
        esac
    done
}

component_menu() {
    local component="$1" label="$2" choice read_status
    begin_dynamic_menu
    while :; do
        poll_component_version_checks
        if [[ "$DYNAMIC_MENU_DRAWN" == false || "$COMPONENT_STATUS_CHANGED" == true ]] || \
            ! dynamic_ui_supported; then
            draw_dynamic_menu_frame
            draw_component_menu_content "$component" "$label"
        fi
        draw_dynamic_menu_prompt
        read_dynamic_menu_choice
        read_status=$?
        if ((read_status == 2)); then
            restore_dynamic_menu_echo
            return
        fi
        ((read_status == 0)) || continue
        choice="$MENU_CHOICE"
        [[ -n "$choice" ]] || continue
        case "${choice,,}" in
            1)
                restore_dynamic_menu_echo
                if zygone_system_package "$component" >/dev/null; then
                    run_zygone_system_action "$component" install "$label"
                else
                    run_component "$component" "$label"
                fi
                return
                ;;
            r)
                if [[ "$SYSTEM_ID" != arch* ]] && zygone_system_package "$component" >/dev/null; then
                    restore_dynamic_menu_echo
                    run_zygone_system_action "$component" refresh "$label"
                    return
                fi
                ;;
            2)
                if zygone_system_package "$component" >/dev/null; then continue; fi
                restore_dynamic_menu_echo
                run_component_uninstall "$component" "$label"
                return
                ;;
            3)
                if [[ "$component" == mesa ]]; then
                    restore_dynamic_menu_echo
                    gpu_helper || pause_menu
                    begin_dynamic_menu
                fi
                ;;
            4|5|6)
                if [[ "$component" == mesa ]]; then
                    restore_dynamic_menu_echo
                    case "$choice" in
                        4)
                            run_component mesa "$(msg '选择 Mesa 版本' 'Select Mesa version')" --choose-version --mesa-only
                            return
                            ;;
                        5) video_codec_menu; begin_dynamic_menu ;;
                        6) run_component mesa "$(msg '修复旧版 APT Vulkan 依赖 (#8)' 'Repair legacy APT Vulkan dependency (#8)')" --install-turnip-icd-compat
                            return ;;
                    esac
                fi
                ;;
            f)
                retry_component_version_check "$component"
                ;;
            0|q)
                restore_dynamic_menu_echo
                return
                ;;
        esac
    done
}

select_download_source() {
    local choice selected_source
    while :; do
        clear_screen
        draw_header
        printf '\n%b%s%b\n\n' "$COLOR_BOLD" "$(msg '安装器下载源' 'Installer download source')" "$COLOR_RESET"
        printf '  %b[1]%b %s\n' "$COLOR_CYAN" "$COLOR_RESET" \
            "$(msg '自动测速并由安装器提示选择' 'Probe sources and let the installer prompt')"
        printf '  %b[2]%b GitHub\n' "$COLOR_CYAN" "$COLOR_RESET"
        printf '  %b[3]%b gh-proxy.com\n' "$COLOR_CYAN" "$COLOR_RESET"
        printf '  %b[4]%b CNB\n' "$COLOR_CYAN" "$COLOR_RESET"
        printf '  %b[0]%b %s\n\n' "$COLOR_CYAN" "$COLOR_RESET" "$(msg '返回' 'Back')"
        printf '%s: ' "$(msg '请选择' 'Select')"
        IFS= read -r choice || return
        case "$choice" in
            1) selected_source="auto" ;;
            2) selected_source="1" ;;
            3) selected_source="2" ;;
            4) selected_source="3" ;;
            0|q|Q) return ;;
            *) continue ;;
        esac
        if [[ "$DOWNLOAD_SOURCE" != "$selected_source" ]]; then
            DOWNLOAD_SOURCE="$selected_source"
            save_download_source || printf '%s\n' "$(msg '无法保存下载源偏好，本次选择仍有效。' 'Cannot save source preference; it remains active for this session.')" >&2
            COMPONENT_REFRESH_REQUIRED=true
        fi
        return
    done
}

source_settings_menu() {
    local choice
    while :; do
        clear_screen
        draw_header
        printf '\n%b%s%b\n\n' "$COLOR_BOLD" "$(msg '软件源设置' 'Source settings')" "$COLOR_RESET"
        printf '  %b[1]%b %s - %s\n' "$COLOR_CYAN" "$COLOR_RESET" \
            "$(msg '安装器下载源' 'Installer download source')" "$(source_label)"
        printf '  %b[2]%b %s\n' "$COLOR_CYAN" "$COLOR_RESET" \
            "$(msg '系统软件源（LinuxMirrors）' 'System software mirrors (LinuxMirrors)')"
        printf '  %b[0]%b %s\n\n' "$COLOR_CYAN" "$COLOR_RESET" "$(msg '返回' 'Back')"
        printf '%s: ' "$(msg '请选择' 'Select')"
        IFS= read -r choice || return
        case "$choice" in
            1) select_download_source ;;
            2) switch_system_mirrors ;;
            0|q|Q) return ;;
            *) continue ;;
        esac
    done
}

clean_cache_from_menu() {
    local action="$1"
    local label

    case "$action" in
        manifest)
            label="$(msg 'Hangover Release 清单缓存' 'Hangover Release manifest cache')"
            ;;
        all)
            label="$(msg 'Hangover 全部下载缓存' 'all Hangover download cache')"
            ;;
    esac

    clear_screen
    draw_header
    printf '\n%b%s%b\n\n' "$COLOR_BOLD" "$label" "$COLOR_RESET"
    if [[ "$action" == "all" ]]; then
        printf '%b%s%b\n\n' "$COLOR_YELLOW" \
            "$(msg '这会删除已下载的软件包，下次安装需要重新下载。' \
                'Downloaded package archives will be removed and must be downloaded again.')" \
            "$COLOR_RESET"
    fi
    confirm_run "$(msg "清理 $label" "clean $label")" || return

    printf '\n'
    if "$SCRIPT_PATH" --no-color --clean-cache "$action"; then
        printf '%b%s%b\n' "$COLOR_GREEN" \
            "$(msg "$label 已清理。" "$label cleaned.")" "$COLOR_RESET"
    else
        printf '%b%s%b\n' "$COLOR_RED" \
            "$(msg "$label 清理失败。" "Failed to clean $label.")" "$COLOR_RESET"
    fi
    pause_menu
}

manage_cache() {
    local choice
    while :; do
        clear_screen
        draw_header
        printf '\n%b%s%b\n\n' "$COLOR_BOLD" "$(msg '缓存管理' 'Cache management')" "$COLOR_RESET"
        printf '  %s: %s\n\n' "$(msg 'Hangover 缓存占用' 'Hangover cache usage')" \
            "$(hangover_cache_size)"
        printf '  %b[1]%b %s\n' "$COLOR_CYAN" "$COLOR_RESET" \
            "$(msg '清理 Release 清单缓存（推荐）' 'Clean the Release manifest cache (recommended)')"
        printf '  %b[2]%b %s\n' "$COLOR_CYAN" "$COLOR_RESET" \
            "$(msg '清空 Hangover 全部下载缓存' 'Clean all Hangover download cache')"
        printf '  %b[0]%b %s\n\n' "$COLOR_CYAN" "$COLOR_RESET" "$(msg '返回' 'Back')"
        printf '%s: ' "$(msg '请选择' 'Select')"
        IFS= read -r choice || return
        case "$choice" in
            1) clean_cache_from_menu "manifest" ;;
            2) clean_cache_from_menu "all" ;;
            0|q|Q) return ;;
        esac
    done
}

switch_system_mirrors() {
    local script_path status

    clear_screen
    draw_header
    printf '\n%b%s%b\n\n' "$COLOR_BOLD" \
        "$(msg '切换系统软件源' 'Switch system software mirrors')" "$COLOR_RESET"
    printf '%s\n' "$(msg \
        '此操作使用 LinuxMirrors 为当前容器选择并配置发行版软件源。' \
        'This uses LinuxMirrors to select and configure repositories for the current container.')"
    printf '%s\n' "$(msg \
        '来源脚本：' 'Source script:')"
    printf '  %s\n\n' "$LINUXMIRRORS_SCRIPT_URL"
    printf '%b%s%b\n\n' "$COLOR_YELLOW" \
        "$(msg \
            '远程脚本将以 root 身份运行，并可能修改系统软件源配置。' \
            'The remote script will run as root and may modify system repository configuration.')" \
        "$COLOR_RESET"

    if ((EUID != 0)) && ! command -v sudo >/dev/null 2>&1; then
        printf '%b%s%b\n' "$COLOR_RED" \
            "$(msg '该操作需要 root 权限，且系统未安装 sudo。' \
                'This operation requires root access, and sudo is unavailable.')" "$COLOR_RESET"
        pause_menu
        return
    fi
    command -v curl >/dev/null 2>&1 || {
        printf '%b%s%b\n' "$COLOR_RED" \
            "$(msg '缺少 curl，无法下载 LinuxMirrors 脚本。' \
                'curl is unavailable, so the LinuxMirrors script cannot be downloaded.')" "$COLOR_RESET"
        pause_menu
        return
    }
    confirm_run "$(msg '切换系统软件源' 'switch system software mirrors')" || return 0

    MIRROR_WORK_DIR="$(mktemp -d -t droidspaces-linuxmirrors.XXXXXXXX)" || {
        printf '%b%s%b\n' "$COLOR_RED" \
            "$(msg '无法创建临时目录。' 'Could not create a temporary directory.')" "$COLOR_RESET"
        pause_menu
        return
    }
    chmod 0700 "$MIRROR_WORK_DIR" || true
    script_path="$MIRROR_WORK_DIR/main.sh"
    printf '\n%b%s%b\n' "$COLOR_BLUE" \
        "$(msg '正在下载并检查 LinuxMirrors 脚本。' \
            'Downloading and checking the LinuxMirrors script.')" "$COLOR_RESET"
    if ! curl --fail --silent --show-error --location \
        --retry 2 --retry-all-errors --connect-timeout 15 --max-time 180 \
        "$LINUXMIRRORS_SCRIPT_URL" --output "$script_path" || \
        [[ ! -s "$script_path" ]] || ! bash -n "$script_path"; then
        cleanup_mirror_files
        printf '%b%s%b\n' "$COLOR_RED" \
            "$(msg 'LinuxMirrors 脚本下载或语法检查失败。' \
                'The LinuxMirrors script failed to download or pass syntax checking.')" "$COLOR_RESET"
        pause_menu
        return
    fi

    printf '\n%b%s%b\n\n' "$COLOR_BLUE" \
        "$(msg 'LinuxMirrors 脚本即将启动。' 'Starting the LinuxMirrors script.')" "$COLOR_RESET"
    local script_sha
    script_sha="$(sha256sum "$script_path")"; script_sha="${script_sha%% *}"
    if run_system_tool_as_root mirrors "$script_path" "$script_sha"; then status=0; else status=$?; fi

    cleanup_mirror_files

    if ((status == 0)); then
        printf '\n%b%s%b\n' "$COLOR_GREEN" \
            "$(msg '系统软件源切换完成。' 'System software mirror switching completed.')" "$COLOR_RESET"
    else
        printf '\n%b%s%b\n' "$COLOR_RED" \
            "$(msg "系统软件源切换失败，退出码：$status。" \
                "System software mirror switching failed with exit code $status.")" "$COLOR_RESET"
    fi
    pause_menu
}

reclaim_sparse_storage() {
    local root_info root_source root_fstype root_options status

    clear_screen
    draw_header
    printf '\n%b%s%b\n\n' "$COLOR_BOLD" \
        "$(msg '回收存储空间（稀疏镜像）' 'Reclaim storage (sparse image)')" "$COLOR_RESET"
    printf '%s\n' "$(msg \
        '此操作用于正常启动的 rootfs.img 稀疏镜像容器。' \
        'This action is for a normally started rootfs.img sparse-image container.')"
    printf '%s\n' "$(msg \
        '只修剪根文件系统中未使用的块，不会删除现有文件。' \
        'Only unused root-filesystem blocks are trimmed; existing files are not deleted.')"
    printf '%s\n\n' "$(msg \
        '宿主端实际占用空间可能减少；镜像的逻辑文件大小通常不变。' \
        'Host-side allocated space may decrease; the image logical size usually stays unchanged.')"

    if ! command -v findmnt >/dev/null 2>&1; then
        printf '%b%s%b\n' "$COLOR_RED" \
            "$(msg '缺少 findmnt，无法确认根文件系统类型。' \
                'findmnt is unavailable, so the root filesystem type cannot be verified.')" "$COLOR_RESET"
        pause_menu
        return
    fi
    if ! command -v fstrim >/dev/null 2>&1; then
        printf '%b%s%b\n' "$COLOR_RED" \
            "$(msg '缺少 fstrim，请先安装 util-linux。' \
                'fstrim is unavailable; install util-linux first.')" "$COLOR_RESET"
        pause_menu
        return
    fi
    if ! root_info="$(findmnt -rnT / -o SOURCE,FSTYPE,OPTIONS 2>/dev/null)" || \
        [[ -z "$root_info" || "$root_info" == *$'\n'* ]]; then
        printf '%b%s%b\n' "$COLOR_RED" \
            "$(msg '无法唯一识别根文件系统挂载。' \
                'The root filesystem mount could not be identified uniquely.')" "$COLOR_RESET"
        pause_menu
        return
    fi
    read -r root_source root_fstype root_options <<< "$root_info"
    if [[ "$root_fstype" != ext4 || \
        ! "$root_source" =~ ^/dev/(block/)?loop[0-9]+(\[[^]]+\])?$ || \
        ",$root_options," != *,rw,* ]]; then
        printf '%b%s%b\n' "$COLOR_YELLOW" \
            "$(msg \
                '根文件系统不是可写的 Ext4 loop 镜像，已取消操作。' \
                'The root filesystem is not a writable Ext4 loop image; the operation was cancelled.')" \
            "$COLOR_RESET"
        printf '%s: %s (%s, %s)\n' "$(msg '检测结果' 'Detected')" \
            "$root_source" "$root_fstype" "$root_options"
        pause_menu
        return
    fi

    printf '%s: %s (%s)\n\n' "$(msg '根镜像设备' 'Root image device')" \
        "$root_source" "$root_fstype"
    confirm_run "$(msg '回收根镜像的未使用空间' \
        'reclaim unused space from the root image')" || return 0

    printf '\n%b%s%b\n\n' "$COLOR_BLUE" \
        "$(msg '正在修剪根文件系统，请勿中断容器。' \
            'Trimming the root filesystem; do not stop the container.')" "$COLOR_RESET"
    if run_system_tool_as_root trim; then status=0; else status=$?; fi

    printf '\n'
    if ((status == 0)); then
        printf '%b%s%b\n' "$COLOR_GREEN" \
            "$(msg \
                '修剪完成。请在 Android 宿主端查看 rootfs.img 的实际占用空间。' \
                'Trim completed. Check the allocated space used by rootfs.img on the Android host.')" \
            "$COLOR_RESET"
    else
        printf '%b%s%b\n' "$COLOR_RED" \
            "$(msg \
                "修剪失败，退出码：$status。可能是权限不足、挂载已变为只读，或内核、loop 设备、宿主文件系统不支持 discard。" \
                "Trim failed with exit code $status. Access may be denied, the mount may be read-only, or the kernel, loop device, or host filesystem may not support discard.")" \
            "$COLOR_RESET"
    fi
    pause_menu
}

cleanup_update_files() {
    if [[ -n "$UPDATE_WORK_DIR" && -d "$UPDATE_WORK_DIR" ]]; then
        rm -rf -- "$UPDATE_WORK_DIR"
    fi
    UPDATE_WORK_DIR=""
    UPDATE_UPDATER_PATH=""
}

fetch_tui_release_metadata() {
    local output="$1"
    local -a headers=(
        --header 'Accept: application/vnd.github+json'
        --header 'X-GitHub-Api-Version: 2022-11-28'
        --header 'User-Agent: droidspaces-tui'
    )
    if [[ -n "${GITHUB_TOKEN:-}" ]]; then
        headers+=(--header "Authorization: Bearer $GITHUB_TOKEN")
    fi
    curl --fail --silent --show-error --location \
        --retry 2 --retry-all-errors --connect-timeout 15 --max-time 60 \
        "${headers[@]}" \
        "$TUI_GITHUB_API_URL/repos/$TUI_RELEASE_REPOSITORY/releases/tags/$TUI_RELEASE_TAG" \
        --output "$output"
}

tui_bootstrap_row() {
    local metadata="$1"
    if command -v jq >/dev/null 2>&1; then
        jq -er --arg tag "$TUI_RELEASE_TAG" --arg name "$TUI_BOOTSTRAP_NAME" '
            if .tag_name != $tag then error("Release tag mismatch")
            elif .draft != false then error("Release is a draft")
            else . end
            | [.assets[] | select(.name == $name)]
            | if length != 1 then error("bootstrap asset is missing or duplicated")
              else .[0] end
            | if (.digest | type) != "string" or
                 (.digest | test("^sha256:[0-9A-Fa-f]{64}$") | not)
              then error("bootstrap asset has no valid SHA-256")
              else [.id, (.digest | ascii_downcase | sub("^sha256:"; "")), .size, .updated_at] | @tsv
              end
        ' "$metadata"
    elif command -v python3 >/dev/null 2>&1; then
        python3 - "$metadata" "$TUI_RELEASE_TAG" "$TUI_BOOTSTRAP_NAME" <<'PY'
import json
import re
import sys

path, expected_tag, expected_name = sys.argv[1:]
with open(path, "r", encoding="utf-8") as stream:
    release = json.load(stream)
if release.get("tag_name") != expected_tag or release.get("draft") is not False:
    raise SystemExit("Release tag mismatch or draft Release")
assets = [item for item in release.get("assets", []) if item.get("name") == expected_name]
if len(assets) != 1:
    raise SystemExit("bootstrap asset is missing or duplicated")
asset = assets[0]
digest = asset.get("digest")
if not isinstance(digest, str) or not re.fullmatch(r"sha256:[0-9A-Fa-f]{64}", digest):
    raise SystemExit("bootstrap asset has no valid SHA-256")
print("\t".join((str(asset["id"]), digest[7:].lower(), str(asset["size"]), asset["updated_at"])))
PY
    else
        printf '%s\n' "$(msg '缺少 JSON 解析器：需要 jq 或 python3。' \
            'A JSON parser is required: install jq or python3.')" >&2
        return 1
    fi
}

download_tui_cnb_manifest() {
    local output="$1" manifest_size

    if ! curl --fail --silent --show-error --location \
        --retry 2 --retry-all-errors --connect-timeout 15 --max-time 120 \
        --output "$output" "$TUI_CNB_DOWNLOAD_BASE/$TUI_RELEASE_TAG/$TUI_MANIFEST_NAME"; then
        return 1
    fi
    manifest_size="$(stat -c '%s' "$output")" || return 1
    [[ "$manifest_size" =~ ^[0-9]+$ && "$manifest_size" -gt 0 && \
       "$manifest_size" -le $((1024 * 1024)) ]]
}

tui_cnb_bootstrap_row() {
    local manifest="$1"

    awk -F '\t' -v expected_tag="$TUI_RELEASE_TAG" -v expected_name="$TUI_BOOTSTRAP_NAME" '
        NR == 1 && $0 == "format=1" { format = 1; next }
        $0 == "release_tag=" expected_tag { tag = 1; next }
        $0 == "sha256\tsize\trole\ttarget\tasset" { header = 1; next }
        header && NF == 5 && length($1) == 64 && $1 ~ /^[0-9a-f]+$/ && $2 ~ /^[0-9]+$/ &&
            $3 == "bootstrap" && $4 == "-" && $5 == expected_name {
            digest = $1
            size = $2
            count += 1
        }
        END {
            if (format && tag && header && count == 1 && size > 0) {
                print digest "\t" size
            } else {
                exit 1
            }
        }
    ' "$manifest"
}

download_tui_bootstrap() {
    local expected_sha="$1" expected_size="$2" output="$3"
    local source_name base actual_sha actual_size
    local -a sources=()

    case "$DOWNLOAD_SOURCE" in
        auto) sources=(github proxy cnb) ;;
        1) sources=(github) ;;
        2) sources=(proxy) ;;
        3) sources=(cnb) ;;
    esac
    for source_name in "${sources[@]}"; do
        case "$source_name" in
            github) base="$TUI_GITHUB_DOWNLOAD_BASE" ;;
            proxy) base="$TUI_PROXY_DOWNLOAD_BASE" ;;
            cnb) base="$TUI_CNB_DOWNLOAD_BASE" ;;
        esac
        rm -f -- "$output"
        printf '%s\n' "$(msg "正在从 $source_name 获取一次性安装脚本..." \
            "Downloading the one-time installer from $source_name...")"
        if ! curl --fail --silent --show-error --location \
            --retry 2 --retry-all-errors --connect-timeout 15 --max-time 120 \
            --output "$output" "$base/$TUI_RELEASE_TAG/$TUI_BOOTSTRAP_NAME"; then
            continue
        fi
        actual_size="$(stat -c '%s' "$output")"
        actual_sha="$(sha256sum "$output" | awk '{print $1}')"
        if [[ "$actual_size" == "$expected_size" && "$actual_sha" == "$expected_sha" ]]; then
            chmod 0755 "$output"
            return 0
        fi
        printf '%s\n' "$(msg '一次性安装脚本校验失败。' \
            'The one-time installer failed verification.')" >&2
    done
    return 1
}

prepare_updater() {
    local candidate metadata_before metadata_after row_before row_after metadata_source
    local asset_id expected_sha expected_size updated_at command_name
    local manifest_before_sha manifest_after_sha

    cleanup_update_files
    candidate="$SCRIPT_DIR/install-tui.sh"
    if [[ -x "$candidate" ]]; then
        UPDATE_UPDATER_PATH="$candidate"
        return 0
    fi
    for command_name in awk bash chmod curl mktemp rm sha256sum stat; do
        command -v "$command_name" >/dev/null 2>&1 || {
            printf '%s\n' "$(msg "缺少命令：$command_name" "Required command is missing: $command_name")" >&2
            return 1
        }
    done

    UPDATE_WORK_DIR="$(mktemp -d -t droidspaces-tui-update.XXXXXXXX)" || return 1
    metadata_before="$UPDATE_WORK_DIR/release-before.json"
    metadata_after="$UPDATE_WORK_DIR/release-after.json"
    UPDATE_UPDATER_PATH="$UPDATE_WORK_DIR/$TUI_BOOTSTRAP_NAME"
    metadata_source=github
    if [[ "$DOWNLOAD_SOURCE" == 3 ]]; then
        download_tui_cnb_manifest "$metadata_before" || { cleanup_update_files; return 1; }
        row_before="$(tui_cnb_bootstrap_row "$metadata_before")" || { cleanup_update_files; return 1; }
        metadata_source=cnb
    elif [[ "$DOWNLOAD_SOURCE" == auto ]]; then
        if fetch_tui_release_metadata "$metadata_before" && \
            row_before="$(tui_bootstrap_row "$metadata_before")"; then
            :
        else
            download_tui_cnb_manifest "$metadata_before" || { cleanup_update_files; return 1; }
            row_before="$(tui_cnb_bootstrap_row "$metadata_before")" || { cleanup_update_files; return 1; }
            metadata_source=cnb
            DOWNLOAD_SOURCE=3
        fi
    else
        fetch_tui_release_metadata "$metadata_before" || { cleanup_update_files; return 1; }
        row_before="$(tui_bootstrap_row "$metadata_before")" || { cleanup_update_files; return 1; }
    fi
    if [[ "$metadata_source" == cnb ]]; then
        manifest_before_sha="$(sha256sum "$metadata_before" | awk '{print $1}')" || {
            cleanup_update_files
            return 1
        }
    fi
    if [[ "$metadata_source" == cnb ]]; then
        IFS=$'\t' read -r expected_sha expected_size <<< "$row_before"
    else
        IFS=$'\t' read -r asset_id expected_sha expected_size updated_at <<< "$row_before"
    fi
    download_tui_bootstrap "$expected_sha" "$expected_size" "$UPDATE_UPDATER_PATH" || {
        cleanup_update_files
        return 1
    }
    bash -n "$UPDATE_UPDATER_PATH" || { cleanup_update_files; return 1; }
    if [[ "$metadata_source" == github ]]; then
        fetch_tui_release_metadata "$metadata_after" || { cleanup_update_files; return 1; }
        row_after="$(tui_bootstrap_row "$metadata_after")" || { cleanup_update_files; return 1; }
        if [[ "$row_before" != "$row_after" ]]; then
            printf '%s\n' "$(msg '下载期间 Release 已变化，请重试。' \
                'The Release changed during download; try again.')" >&2
            cleanup_update_files
            return 1
        fi
    else
        download_tui_cnb_manifest "$metadata_after" || { cleanup_update_files; return 1; }
        row_after="$(tui_cnb_bootstrap_row "$metadata_after")" || {
            cleanup_update_files
            return 1
        }
        manifest_after_sha="$(sha256sum "$metadata_after" | awk '{print $1}')" || {
            cleanup_update_files
            return 1
        }
        if [[ "$manifest_before_sha" != "$manifest_after_sha" || \
              "$row_before" != "$row_after" ]]; then
            printf '%s\n' "$(msg '下载期间 CNB Release 清单发生变化，请重试。' \
                'The CNB Release manifest changed during download; please retry.')" >&2
            cleanup_update_files
            return 1
        fi
    fi
    return 0
}

run_updater_install() {
    local updater="$1" scope="$2" status
    local -a source_argument=(--source "$DOWNLOAD_SOURCE")

    printf '\n'
    if "$updater" "${source_argument[@]}" --only "$scope" --yes; then
        status=0
    else
        status=$?
    fi
    if ((status != 0)); then
        printf '\n%b%s%b\n' "$COLOR_RED" \
            "$(msg "更新失败，退出码：$status。" "Update failed with exit code $status.")" "$COLOR_RESET"
        return "$status"
    fi

    if [[ "$scope" == tui || "$scope" == all ]]; then
        if [[ -x "$INSTALLED_TUI_PATH" ]]; then
            printf '\n%s\n' "$(msg 'TUI 已更新，正在重新启动。' 'The TUI was updated and will now restart.')"
            # exec does not run the EXIT trap, so reclaim the component version
            # worker directory explicitly before replacing this process.
            stop_component_version_workers
            cleanup_update_files
            exec "$INSTALLED_TUI_PATH" --source "$DOWNLOAD_SOURCE"
        fi
    fi
    return 0
}

run_update_check() {
    local updater status output
    local -a source_argument=(--source "$DOWNLOAD_SOURCE")

    clear_screen
    draw_header
    printf '\n%b%s%b\n\n' "$COLOR_BOLD" "$(msg '检查更新' 'Check for updates')" "$COLOR_RESET"
    if ! prepare_updater; then
        printf '%b%s%b\n' "$COLOR_RED" \
            "$(msg '无法取得经过校验的一次性安装脚本。' \
                'Could not obtain a verified one-time installer.')" "$COLOR_RESET"
        pause_menu
        return
    fi
    updater="$UPDATE_UPDATER_PATH"
    source_argument=(--source "$DOWNLOAD_SOURCE")
    printf '%s\n\n' "$(msg '正在读取 Release 清单...' 'Reading the Release manifest...')"
    if output="$("$updater" "${source_argument[@]}" --check --only all 2>&1)"; then
        status=0
    else
        status=$?
    fi
    printf '%s\n' "$output"

    # 兼容旧版一次性安装器：它们发现更新时仍返回 0，只输出更新列表。
    if ((status == 0)) && [[ "$output" == *"发现 "*"项需要安装或更新"* ]]; then
        status=2
    fi

    case "$status" in
        0)
            printf '\n%b%s%b\n' "$COLOR_GREEN" \
                "$(msg '当前已是最新版本。' 'Everything is up to date.')" "$COLOR_RESET"
            ;;
        2)
            printf '\n%b%s%b\n' "$COLOR_YELLOW" \
                "$(msg '发现可用更新。' 'Updates are available.')" "$COLOR_RESET"
            if confirm_run "$(msg '安装全部更新' 'install all updates')"; then
                if run_updater_install "$updater" all; then
                    printf '\n%b%s%b\n' "$COLOR_GREEN" \
                        "$(msg '更新完成。' 'Update completed.')" "$COLOR_RESET"
                fi
                cleanup_update_files
                pause_menu
                return
            fi
            ;;
        *)
            printf '\n%b%s%b\n' "$COLOR_RED" \
                "$(msg "检查更新失败，退出码：$status。" \
                    "The update check failed with exit code $status.")" "$COLOR_RESET"
            ;;
    esac
    cleanup_update_files
    pause_menu
}

run_update() {
    local scope="$1" label="$2"

    clear_screen
    draw_header
    printf '\n%b%s%b\n\n' "$COLOR_BOLD" "$label" "$COLOR_RESET"
    confirm_run "$label" || return
    if ! prepare_updater; then
        printf '%b%s%b\n' "$COLOR_RED" \
            "$(msg '无法取得经过校验的一次性安装脚本。' \
                'Could not obtain a verified one-time installer.')" "$COLOR_RESET"
        pause_menu
        return
    fi
    if ! run_updater_install "$UPDATE_UPDATER_PATH" "$scope"; then
        cleanup_update_files
        pause_menu
        return
    fi
    cleanup_update_files
    printf '\n%b%s%b\n' "$COLOR_GREEN" "$(msg '更新完成。' 'Update completed.')" "$COLOR_RESET"
    pause_menu
}

manage_updates() {
    local choice
    while :; do
        clear_screen
        draw_header
        printf '\n%b%s%b\n\n' "$COLOR_BOLD" "$(msg '检查与安装更新' 'Check and install updates')" "$COLOR_RESET"
        printf '  %s: %s\n' "$(msg '当前 TUI 版本' 'Current TUI version')" "$TUI_VERSION"
        printf '  %s: %s\n\n' "$(msg '下载源' 'Source')" "$(source_label)"
        printf '  %b[1]%b %s\n' "$COLOR_CYAN" "$COLOR_RESET" \
            "$(msg '检查更新（发现后可安装）' 'Check for updates (install after check)')"
        printf '  %b[2]%b %s\n' "$COLOR_CYAN" "$COLOR_RESET" \
            "$(msg '仅更新 TUI' 'Update the TUI only')"
        printf '  %b[3]%b %s\n' "$COLOR_CYAN" "$COLOR_RESET" \
            "$(msg '仅更新受管安装脚本' 'Update managed installer scripts only')"
        printf '  %b[0]%b %s\n\n' "$COLOR_CYAN" "$COLOR_RESET" "$(msg '返回' 'Back')"
        printf '%s: ' "$(msg '请选择' 'Select')"
        IFS= read -r choice || return
        case "$choice" in
            1) run_update_check ;;
            2) run_update tui "$(msg '更新 TUI' 'Update the TUI')" ;;
            3) run_update scripts "$(msg '更新受管安装脚本' 'Update managed installer scripts')" ;;
            0|q|Q) return ;;
        esac
    done
}

show_about() {
    local source_record
    source_record="$(source_record_path)"
    clear_screen
    draw_header
    printf '\n%b%s%b\n\n' "$COLOR_BOLD" "$(msg '关于' 'About')" "$COLOR_RESET"
    printf '%s\n' "$(msg \
        '此工具统一调用仓库内的独立安装器；下载、校验、安装和软件包管理仍由各安装器负责。' \
        'This tool dispatches the standalone installers. Each installer owns download, verification, installation, and package management.')"
    printf '\n%s\n' "$(msg \
        'Wayland 桌面组件（Anland：KDE / GNOME / Niri / Hyprland / Mango / Denial / Next session；Zygone 原版预编译包：Niri [Debian 13/Ubuntu 26.04]、Hyprland [Fedora 43/44/45]、Mango / Denial [全 6 发行版]）均要求 ARM64 架构。' \
        'Wayland desktop components (Anland: KDE / GNOME / Niri / Hyprland / Mango / Denial / Next session; Zygone prebuilt compositors: Niri [Debian 13/Ubuntu 26.04], Hyprland [Fedora 43/44/45], Mango / Denial [all 6 distros]) require ARM64.')"
    printf '\n%s\n' "$(msg \
        'Mission Center（容器与移动端 SoC 硬件适配版）支持 Debian 13、Ubuntu 25.10/26.04、Fedora 43/44/45 与 Arch Linux ARM（ARM64）。' \
        'Mission Center (container & mobile SoC edition) supports Debian 13, Ubuntu 25.10/26.04, Fedora 43/44/45, and Arch Linux ARM on ARM64.')"
    printf '\n%s\n' "$(msg \
        '桌面入口根据 /etc/droidspaces-desktop.conf 中的 DESKTOP 与 DISPLAY_BACKEND 字段自动适配：Anland 和 Zygone 均进入对应组件维护，按 Z 打开 Zygone 控制与体检；未配置桌面时可统一选择 Anland 或 Zygone 组件。' \
        'The desktop entry adapts to DESKTOP and DISPLAY_BACKEND in /etc/droidspaces-desktop.conf: both backends manage their desktop components, Z opens Zygone control and diagnostics, and unconfigured profiles open the unified Anland/Zygone selector.')"
    printf '\n%s\n' "$(msg \
        'Zygone 与 Anland ↔ Zygone 双模式切换支持范围（均要求 ARM64）：KDE、KDE mobile、GNOME、Niri、Hyprland、Mango、Denial 均完整支持 Debian 13、Ubuntu 26.04、Fedora 43/44/45 与 Arch Linux ARM。' \
        'Zygone and Anland ↔ Zygone switching support (ARM64): KDE, KDE mobile, GNOME, Niri, Hyprland, Mango, and Denial are all supported across Debian 13, Ubuntu 26.04, Fedora 43/44/45, and Arch Linux ARM.')"
    printf '\n%s\n' "$(msg "构建来源记录：$source_record" "Build source record: $source_record")"
    printf '%s\n' "$(msg '后续更新记录：/var/lib/droidspaces-tui/operations/installed-tui.tsv' 'Installed update record: /var/lib/droidspaces-tui/operations/installed-tui.tsv')"
    pause_menu
}

main_menu() {
    local choice read_status
    start_component_version_checks
    begin_dynamic_menu
    while :; do
        poll_component_version_checks
        if [[ "$DYNAMIC_MENU_DRAWN" == false || "$COMPONENT_STATUS_CHANGED" == true ]] || \
            ! dynamic_ui_supported; then
            draw_dynamic_menu_frame
            draw_main_menu_content
        fi
        draw_dynamic_menu_prompt
        read_dynamic_menu_choice
        read_status=$?
        if ((read_status == 2)); then
            restore_dynamic_menu_echo
            return
        fi
        ((read_status == 0)) || continue
        choice="$MENU_CHOICE"
        [[ -n "$choice" ]] || continue
        case "${choice,,}" in
            0|1|2|3|4|5|q|s|c|r|u|a|f|b|z) restore_dynamic_menu_echo ;;
            *) continue ;;
        esac
        case "${choice,,}" in
            1) component_menu "mesa" "Mesa + VA-API" ;;
            2)
                if [[ "$DESKTOP_COMPONENT_MODE" == zygone-control ]]; then
                    zygone_helper || pause_menu
                    COMPONENT_REFRESH_REQUIRED=true
                elif [[ "$DESKTOP_COMPONENT_MODE" == direct ]]; then
                    component_menu "$DESKTOP_COMPONENT" "$DESKTOP_COMPONENT_LABEL"
                else
                    desktop_component_selection_menu
                fi
                ;;
            3) component_menu "hangover" "Hangover Wine" ;;
            4) component_menu "fonts" "$(msg 'Wine 字体' 'Wine fonts')" ;;
            5) component_menu "mission-center" "Mission Center" ;;
            s) source_settings_menu ;;
            c) manage_cache ;;
            r) reclaim_sparse_storage ;;
            u) manage_updates ;;
            a) show_about ;;
            b)
                zygone_helper --switch-menu --source "$DOWNLOAD_SOURCE" || pause_menu
                COMPONENT_REFRESH_REQUIRED=true
                ;;
            z)
                if [[ "$ZYGONE_AVAILABLE" == true || "$DISPLAY_BACKEND" == zygone-wayland ]]; then
                    zygone_helper || pause_menu
                    COMPONENT_REFRESH_REQUIRED=true
                fi
                ;;
            f) FORCE_COMPONENT_REFRESH=true; COMPONENT_REFRESH_REQUIRED=true ;;
            q|0) return ;;
        esac
        if [[ "$COMPONENT_REFRESH_REQUIRED" == true ]]; then
            COMPONENT_REFRESH_REQUIRED=false
            detect_desktop_component
            FORCE_COMPONENT_REFRESH=true
            start_component_version_checks
        fi
        begin_dynamic_menu
    done
}

handle_signal() {
    restore_dynamic_menu_echo
    stop_component_version_workers
    cleanup_mirror_files
    cleanup_update_files
    printf '\n'
    exit 130
}

cleanup_all() {
    restore_dynamic_menu_echo
    stop_component_version_workers
    cleanup_mirror_files
    cleanup_update_files
}

main() {
    detect_language
    parse_arguments "$@"
    set_default_download_source
    validate_cache_action
    init_colors
    detect_system
    if [[ -n "$INTERNAL_TOOL" ]]; then
        ((EUID == 0)) || die '内部修改操作需要 root 权限。' 'Internal modification requires root access.'
        run_locked_system_tool "$INTERNAL_TOOL" "${INTERNAL_ARGUMENTS[@]}"
        return $?
    fi
    detect_desktop_component
    if [[ -n "$CACHE_ACTION" ]]; then
        clean_cache_as_root "$CACHE_ACTION"
        return $?
    fi
    if [[ -n "$STATUS_OUTPUT" ]]; then
        trap cleanup_all EXIT
        trap handle_signal HUP INT TERM
        start_component_version_checks
        while component_versions_pending; do
            poll_component_version_checks
            component_versions_pending || break
            sleep 0.05
        done
        print_component_diagnostics
        return
    fi
    [[ -t 0 && -t 1 ]] || die \
        "需要交互式终端，请通过 adb shell -t 或普通终端运行。" \
        "An interactive terminal is required; use adb shell -t or a regular terminal."
    trap handle_signal HUP INT TERM
    trap 'DYNAMIC_MENU_DRAWN=false; UI_RESIZED=true' WINCH
    trap cleanup_all EXIT
    main_menu
    clear_screen
    printf '%s\n' "$(msg '已退出 Droidspaces 工具箱。' 'Exited Droidspaces Toolkit.')"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
