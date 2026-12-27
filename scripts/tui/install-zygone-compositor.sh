#!/usr/bin/env bash
set -euo pipefail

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

readonly DEFAULT_REPOSITORY="Goldzxcbug/droidspaces-package"
readonly RELEASE_REPOSITORY="${ZYGONE_COMPOSITOR_RELEASE_REPOSITORY:-$DEFAULT_REPOSITORY}"
readonly SOURCE_PROBE_TIMEOUT_SECONDS=2
readonly GITHUB_RELEASE_URL="https://github.com"
readonly GITHUB_API_URL="https://api.github.com"
readonly GH_PROXY_RELEASE_URL="https://gh-proxy.com/https://github.com"
readonly CNB_RELEASE_URL="https://cnb.cool"
readonly MAX_ARCHIVE_BYTES=$((1024 * 1024 * 1024))
readonly MAX_EXTRACTED_BYTES=$((2 * 1024 * 1024 * 1024))
readonly MESA_DNF_MANAGED_BEGIN="# BEGIN install-mesa package holds"
readonly SYSTEMD257_STATE="/etc/droidspaces-systemd257"
readonly COMPONENT_STATE_DIR="${DROIDSPACES_COMPONENT_STATE_DIR:-/var/lib/droidspaces-tui/components}"

INSTALLER_PATH="$DS_OPERATION_SCRIPT_PATH"
COMPOSITOR=""
COMPOSITOR_LABEL=""
ROLLING_RELEASE_TAG=""
RELEASE_TAG=""
MANIFEST_NAME=""
EXPECTED_PACKAGE=""
STATE_NAME=""
APT_HOLD_STATE=""
DNF_MANAGED_BEGIN=""
DNF_MANAGED_END=""
PACMAN_MANAGED_BEGIN=""
PACMAN_MANAGED_END=""

UI_LANG="en"
TARGET=""
PACKAGE_TYPE=""
ARCHIVE_TARGET=""
ARCHIVE_PREFIX=""
ARCHIVE_SUFFIX=""
ARCHIVE_NAME=""
ARCHIVE_VERSION=""
WORK_DIR=""
PACKAGE_DIR=""
PREPARED_WORK_DIR="${ZYGONE_COMPOSITOR_WORK_DIR:-}"
PREPARED_PACKAGE_DIR="${ZYGONE_COMPOSITOR_PACKAGE_DIR:-}"
PREPARED_ARCHIVE_NAME="${ZYGONE_COMPOSITOR_ARCHIVE_NAME:-}"
DOWNLOAD_SOURCE=""
SKIP_SOURCE_PROBE=false
EXPECTED_MANIFEST_SHA256=""
EXPECTED_ARCHIVE_SHA256=""
OFFICIAL_RELEASE_METADATA=""
UNINSTALL=false

detect_language() {
    local locale_name="${LC_ALL:-${LC_MESSAGES:-${LANG:-C}}}"
    locale_name="${locale_name,,}"
    [[ "$locale_name" == zh* ]] && UI_LANG="zh"
    return 0
}

msg() {
    if [[ "$UI_LANG" == zh ]]; then printf '%s' "$1"; else printf '%s' "$2"; fi
}

log() {
    printf '[zygone-%s] %s\n' "${COMPOSITOR:-compositor}" "$(msg "$1" "$2")"
}

die() {
    printf '[zygone-%s] %s: %s\n' "${COMPOSITOR:-compositor}" "$(msg '错误' 'Error')" "$(msg "$1" "$2")" >&2
    exit 1
}

usage() {
    cat <<EOF
$(msg '用法' 'Usage'): install-zygone-compositor <niri|hyprland|mango|denial> [--1|--2|--3] [--uninstall]

  niri          $(msg '安装/卸载 Zygone 原版 Niri（Ubuntu 26.04 / Debian 13）' 'Install/uninstall vanilla Niri for Zygone (Ubuntu 26.04 / Debian 13)')
  hyprland      $(msg '安装/卸载 Zygone 原版 Hyprland（Fedora 43/44/45）' 'Install/uninstall vanilla Hyprland for Zygone (Fedora 43/44/45)')
  mango         $(msg '安装/卸载 Zygone 原版 MangoWC（全 6 发行版）' 'Install/uninstall vanilla MangoWC for Zygone (all 6 distros)')
  denial        $(msg '安装/卸载 Zygone Denial（winit 嵌套 Wayland，全 6 发行版）' 'Install/uninstall Zygone Denial (winit nested Wayland, all 6 distros)')
  --1, -1       GitHub
  --2, -2       gh-proxy.com
  --3, -3       CNB
  --uninstall   $(msg '卸载对应 Zygone 预编译包并清理包锁（不动系统 Xwayland）' 'Uninstall the Zygone prebuilt package and holds (keeps system Xwayland)')
  -h, --help    $(msg '显示帮助' 'Show this help')
EOF
}

cleanup() {
    if [[ -n "$WORK_DIR" && -d "$WORK_DIR" ]]; then
        rm -rf -- "$WORK_DIR"
    fi
}
trap cleanup EXIT

parse_arguments() {
    local arg
    for arg in "$@"; do
        case "$arg" in
            niri|hyprland|mango|denial)
                if [[ -n "$COMPOSITOR" && "$COMPOSITOR" != "$arg" ]]; then
                    die "一次只能指定一个合成器。" "Only one compositor may be specified at a time."
                fi
                COMPOSITOR="$arg"
                ;;
            -1|--1)
                DOWNLOAD_SOURCE="1"
                SKIP_SOURCE_PROBE=true
                ;;
            -2|--2)
                DOWNLOAD_SOURCE="2"
                SKIP_SOURCE_PROBE=true
                ;;
            -3|--3)
                DOWNLOAD_SOURCE="3"
                SKIP_SOURCE_PROBE=true
                ;;
            --uninstall)
                UNINSTALL=true
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                die "不支持的参数：${arg}。用法：install-zygone-compositor <niri|hyprland|mango|denial> [--1|--2|--3] [--uninstall]" \
                    "Unsupported argument: ${arg}. Usage: install-zygone-compositor <niri|hyprland|mango|denial> [--1|--2|--3] [--uninstall]"
                ;;
        esac
    done

    [[ -n "$COMPOSITOR" ]] || die \
        "请指定合成器名称：niri、hyprland、mango 或 denial。" \
        "Specify a compositor name: niri, hyprland, mango, or denial."

    case "$COMPOSITOR" in
        niri) COMPOSITOR_LABEL="Niri" ;;
        hyprland) COMPOSITOR_LABEL="Hyprland" ;;
        mango) COMPOSITOR_LABEL="Mango" ;;
        denial) COMPOSITOR_LABEL="Denial" ;;
    esac

    ROLLING_RELEASE_TAG="anland-${COMPOSITOR}-packages"
    RELEASE_TAG="${ZYGONE_COMPOSITOR_RELEASE_TAG:-$ROLLING_RELEASE_TAG}"
    MANIFEST_NAME="zygone-${COMPOSITOR}-manifest"
    EXPECTED_PACKAGE="zygone-${COMPOSITOR}"
    STATE_NAME="zygone-${COMPOSITOR}"
    APT_HOLD_STATE="/var/lib/zygone-${COMPOSITOR}/apt-holds"
    DNF_MANAGED_BEGIN="# BEGIN zygone-${COMPOSITOR} package holds"
    DNF_MANAGED_END="# END zygone-${COMPOSITOR} package holds"
    PACMAN_MANAGED_BEGIN="# BEGIN zygone-${COMPOSITOR} package holds"
    PACMAN_MANAGED_END="# END zygone-${COMPOSITOR} package holds"
}

validate_release_settings() {
    [[ "$RELEASE_REPOSITORY" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || \
        die "Release 仓库必须是 owner/repository 格式。" "The Release repository must use owner/repository format."
    [[ "$RELEASE_TAG" == "$ROLLING_RELEASE_TAG" ]] || \
        die "Release tag 只能是 ${ROLLING_RELEASE_TAG}。" "The Release tag must be ${ROLLING_RELEASE_TAG}."
}

check_architecture() {
    case "$(uname -m)" in
        aarch64|arm64) ;;
        *)
            die "预编译包仅支持 ARM64/aarch64，当前架构为 $(uname -m)。" \
                "Prebuilt packages support ARM64/aarch64 only; current architecture is $(uname -m)."
            ;;
    esac
}

detect_target() {
    [[ -r /etc/os-release ]] || die "无法读取 /etc/os-release。" "Unable to read /etc/os-release."
    # shellcheck disable=SC1091
    source /etc/os-release
    [[ -n "${ID:-}" ]] || die "/etc/os-release 缺少 ID。" "/etc/os-release does not contain ID."
    local distro_id="${ID,,}" version_id="${VERSION_ID:-}" platform archive_suffix
    if [[ "$distro_id" == armada* ]]; then
        distro_id=fedora
        version_id="${version_id%%[!0-9]*}"
        [[ "$version_id" =~ ^[0-9]{2}$ ]] || version_id="44"
    fi
    local system_name="${PRETTY_NAME:-$distro_id${version_id:+ $version_id}}"
    case "$distro_id" in
        arch|archarm|archlinux)
            TARGET="Arch Linux"
            PACKAGE_TYPE="pkg.tar.*"
            platform="arch"
            archive_suffix="-aarch64.tar.gz"
            ;;
        *)
            [[ -n "$version_id" ]] || die "/etc/os-release 缺少 VERSION_ID。" "/etc/os-release does not contain VERSION_ID."
            case "$distro_id:$version_id" in
                debian:13*) TARGET="Debian 13"; PACKAGE_TYPE="deb"; platform="debian13"; archive_suffix="-arm64.tar.gz" ;;
                ubuntu:26.04*) TARGET="Ubuntu 26.04"; PACKAGE_TYPE="deb"; platform="ubuntu2604"; archive_suffix="-arm64.tar.gz" ;;
                fedora:43*) TARGET="Fedora 43"; PACKAGE_TYPE="rpm"; platform="fedora43"; archive_suffix="-aarch64.tar.gz" ;;
                fedora:44*) TARGET="Fedora 44"; PACKAGE_TYPE="rpm"; platform="fedora44"; archive_suffix="-aarch64.tar.gz" ;;
                fedora:45*) TARGET="Fedora 45"; PACKAGE_TYPE="rpm"; platform="fedora45"; archive_suffix="-aarch64.tar.gz" ;;
                *)
                    die "不支持当前系统 ${system_name}。仅支持 Debian 13、Ubuntu 26.04、Fedora 43/44/45、Arch Linux ARM。" \
                        "Unsupported system: ${system_name}. Supported systems are Debian 13, Ubuntu 26.04, Fedora 43/44/45, and Arch Linux ARM."
                    ;;
            esac
            ;;
    esac

    case "$COMPOSITOR:$platform" in
        niri:ubuntu2604|niri:debian13) ;;
        niri:*)
            die "Zygone 预编译 Niri 仅面向 Ubuntu 26.04 / Debian 13；${TARGET} 请直接从发行版官方源安装 niri 与 xwayland-satellite。" \
                "Zygone prebuilt Niri targets Ubuntu 26.04 / Debian 13 only; install niri and xwayland-satellite from official repos on ${TARGET}."
            ;;
        hyprland:fedora43|hyprland:fedora44|hyprland:fedora45) ;;
        hyprland:*)
            die "Zygone 预编译 Hyprland 仅面向 Fedora 43/44/45；${TARGET} 请直接从发行版官方源安装 hyprland。" \
                "Zygone prebuilt Hyprland targets Fedora 43/44/45 only; install hyprland from official repos on ${TARGET}."
            ;;
        mango:ubuntu2604|mango:debian13|mango:fedora43|mango:fedora44|mango:fedora45|mango:arch) ;;
        denial:ubuntu2604|denial:debian13|denial:fedora43|denial:fedora44|denial:fedora45|denial:arch) ;;
        *)
            die "不支持的合成器/平台组合：${COMPOSITOR}/${platform}。" \
                "Unsupported compositor/platform combination: ${COMPOSITOR}/${platform}."
            ;;
    esac

    ARCHIVE_TARGET="$platform"
    ARCHIVE_PREFIX="zygone-${COMPOSITOR}-${platform}-"
    ARCHIVE_SUFFIX="$archive_suffix"
    log "已识别系统：${system_name} -> ${TARGET}（${ARCHIVE_TARGET}）" \
        "Detected system: ${system_name} -> ${TARGET} (${ARCHIVE_TARGET})"
}

require_runtime_dependencies() {
    local command_name
    for command_name in awk du find mktemp realpath sha256sum sort stat tar; do
        command -v "$command_name" >/dev/null 2>&1 || \
            die "缺少运行安装器所需的命令：${command_name}。" \
                "Missing required command: ${command_name}."
    done
    case "$PACKAGE_TYPE" in
        deb) command -v dpkg-deb >/dev/null 2>&1 || die "未找到 dpkg-deb。" "dpkg-deb was not found." ;;
        rpm) command -v rpm >/dev/null 2>&1 || die "未找到 rpm。" "rpm was not found." ;;
        pkg.tar.*)
            command -v pacman >/dev/null 2>&1 || die "未找到 pacman。" "pacman was not found."
            command -v bsdtar >/dev/null 2>&1 || die "未找到 bsdtar。" "bsdtar was not found."
            ;;
    esac
}

require_root() {
    if (( EUID == 0 )); then
        return
    fi
    command -v sudo >/dev/null 2>&1 || die "请使用 root 账户运行此脚本。" "Please run this script as root."
    log "正在通过 sudo 重新运行安装程序..." "Restarting the installer with sudo..."
    local script_path="$INSTALLER_PATH"
    [[ "$script_path" = /* ]] || script_path="$PWD/$script_path"
    local status
    if sudo env \
        "ZYGONE_COMPOSITOR_RELEASE_REPOSITORY=$RELEASE_REPOSITORY" \
        "ZYGONE_COMPOSITOR_RELEASE_TAG=$RELEASE_TAG" \
        "ZYGONE_COMPOSITOR_WORK_DIR=$WORK_DIR" \
        "ZYGONE_COMPOSITOR_PACKAGE_DIR=$PACKAGE_DIR" \
        "ZYGONE_COMPOSITOR_ARCHIVE_NAME=$ARCHIVE_NAME" \
        "DROIDSPACES_COMPONENT_STATE_DIR=$COMPONENT_STATE_DIR" \
        bash "$script_path" "$@"; then
        status=0
    else
        status=$?
    fi
    cleanup
    exit "$status"
}

download_file() {
    local url="$1" destination="$2"
    if command -v curl >/dev/null 2>&1; then
        curl -fL --retry 3 --retry-all-errors --connect-timeout 20 --max-time 300 "$url" -o "$destination"
    elif command -v wget >/dev/null 2>&1; then
        wget --tries=3 --timeout=20 --waitretry=3 --retry-connrefused -O "$destination" "$url"
    else
        die "未找到 curl 或 wget，无法下载安装包。" "Neither curl nor wget was found; packages cannot be downloaded."
    fi
}

download_stdout() {
    local url="$1"
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --retry 3 --retry-all-errors --connect-timeout 20 --max-time 60 "$url"
    elif command -v wget >/dev/null 2>&1; then
        wget -q --tries=3 --timeout=20 --waitretry=3 --retry-connrefused -O - "$url"
    else
        die "未找到 curl 或 wget，无法读取 Release 信息。" "Neither curl nor wget was found; Release metadata cannot be read."
    fi
}

download_source_name() {
    case "$1" in
        1) printf 'GitHub' ;;
        2) printf 'gh-proxy.com' ;;
        3) printf 'CNB' ;;
        *) return 1 ;;
    esac
}

release_download_base() {
    case "$DOWNLOAD_SOURCE" in
        1) printf '%s/%s/releases/download/%s' "$GITHUB_RELEASE_URL" "$RELEASE_REPOSITORY" "$RELEASE_TAG" ;;
        2) printf '%s/%s/releases/download/%s' "$GH_PROXY_RELEASE_URL" "$RELEASE_REPOSITORY" "$RELEASE_TAG" ;;
        3) printf '%s/%s/-/releases/download/%s' "$CNB_RELEASE_URL" "${RELEASE_REPOSITORY,,}" "$RELEASE_TAG" ;;
        *) die "下载源选择无效。" "Invalid download source." ;;
    esac
}

download_source_probe_url() {
    case "$1" in
        1) printf '%s/%s/releases/download/%s/%s' "$GITHUB_RELEASE_URL" "$RELEASE_REPOSITORY" "$RELEASE_TAG" "$MANIFEST_NAME" ;;
        2) printf '%s/%s/releases/download/%s/%s' "$GH_PROXY_RELEASE_URL" "$RELEASE_REPOSITORY" "$RELEASE_TAG" "$MANIFEST_NAME" ;;
        3) printf '%s/%s/-/releases/download/%s/%s' "$CNB_RELEASE_URL" "${RELEASE_REPOSITORY,,}" "$RELEASE_TAG" "$MANIFEST_NAME" ;;
        *) return 1 ;;
    esac
}

format_latency() {
    awk -v seconds="$1" 'BEGIN { printf "%d ms", (seconds * 1000) + 0.5 }'
}

probe_download_source() {
    local source="$1" probe_url latency status=0
    probe_url="$(download_source_probe_url "$source")" || return 1
    if command -v curl >/dev/null 2>&1; then
        if latency="$(curl -fsSL --connect-timeout "$SOURCE_PROBE_TIMEOUT_SECONDS" \
            --max-time "$SOURCE_PROBE_TIMEOUT_SECONDS" --output /dev/null \
            --write-out '%{time_total}' "$probe_url" 2>/dev/null)"; then
            if awk -v s="$latency" -v l="$SOURCE_PROBE_TIMEOUT_SECONDS" 'BEGIN { exit (s < l ? 0 : 1) }'; then
                format_latency "$latency"
                return
            fi
            printf '%s' "$(msg '超时' 'timeout')"
            return
        else
            status=$?
        fi
    else
        printf '%s' "$(msg '可用' 'available')"
        return
    fi
    if (( status == 28 )); then
        printf '%s' "$(msg '超时' 'timeout')"
    else
        printf '%s' "$(msg '不可用' 'unavailable')"
    fi
}

select_download_source() {
    ds_operation_phase source
    local source latency choice recommendation
    if [[ "$SKIP_SOURCE_PROBE" == true ]]; then
        log "已按参数选择 $(download_source_name "$DOWNLOAD_SOURCE")，跳过延迟测试。" \
            "Selected $(download_source_name "$DOWNLOAD_SOURCE") from CLI; skipping latency checks."
        return
    fi
    log "正在测试下载源延迟（达到 ${SOURCE_PROBE_TIMEOUT_SECONDS} 秒视为超时）..." \
        "Testing download-source latency (timeout ${SOURCE_PROBE_TIMEOUT_SECONDS}s)..."
    for source in 1 2 3; do
        latency="$(probe_download_source "$source")"
        recommendation=""
        [[ "$source" != 3 ]] || recommendation="$(msg '（推荐）' ' (recommended)')"
        printf '%s. %s%s %s: %s\n' "$source" "$(download_source_name "$source")" \
            "$recommendation" "$(msg '延迟' 'latency')" "$latency"
    done
    while :; do
        printf '%s' "$(msg '请输入下载源编号 [1-3]: ' 'Choose a download source [1-3]: ')"
        if ! IFS= read -r choice; then
            die "无法读取下载源选择。请使用 --1、--2 或 --3 指定下载源。" \
                "Unable to read a download-source choice. Specify --1, --2, or --3."
        fi
        case "$choice" in
            1|2|3) DOWNLOAD_SOURCE="$choice"; return ;;
            *) log "请输入 1、2 或 3。" "Enter 1, 2, or 3." ;;
        esac
    done
}

fetch_official_release_metadata() {
    local api_url="${GITHUB_API_URL}/repos/${RELEASE_REPOSITORY}/releases/tags/${RELEASE_TAG}"
    if ! OFFICIAL_RELEASE_METADATA="$(download_stdout "$api_url")"; then
        log "无法获取 GitHub 官方 SHA-256 校验值。" "Could not obtain GitHub official SHA-256 metadata."
        return 1
    fi
}

release_asset_sha256() {
    local requested_name="$1" digest
    if ! digest="$(jq -er --arg name "$requested_name" --arg tag "$RELEASE_TAG" '
        if .tag_name != $tag then error("release tag mismatch")
        else
            [.assets[] | select(.name == $name) | .digest] |
            if length == 1 then .[0] else error("asset digest not unique") end
        end
    ' <<< "$OFFICIAL_RELEASE_METADATA" 2>/dev/null)"; then
        return 1
    fi
    [[ "$digest" =~ ^sha256:([0-9A-Fa-f]{64})$ ]] || return 1
    printf '%s' "${BASH_REMATCH[1],,}"
}

validate_checksum() {
    ds_operation_phase verify
    local file="$1" expected="$2" name="$3" actual
    actual="$(sha256sum "$file" | awk '{print $1}')" || return 1
    if [[ ! "$actual" =~ ^[0-9a-f]{64}$ || "$actual" != "$expected" ]]; then
        log "下载的 ${name} 未通过 SHA-256 校验。" "Downloaded ${name} failed SHA-256 verification."
        return 1
    fi
}

resolve_archive_from_manifest() {
    local manifest_file="$1"
    local manifest_format manifest_tag selected_name checksum_key checksum_count checksum manifest_ver
    manifest_format="$(awk -F= '$1 == "format" { print substr($0, index($0, "=") + 1) }' "$manifest_file")"
    manifest_tag="$(awk -F= '$1 == "release_tag" { print substr($0, index($0, "=") + 1) }' "$manifest_file")"
    [[ "$manifest_format" == 1 && "$manifest_tag" == "$RELEASE_TAG" ]] || {
        log "Release 清单格式无效。" "Release manifest format is invalid."
        return 1
    }

    selected_name="$(awk -F= -v key="$ARCHIVE_TARGET" '$1 == key { print substr($0, index($0, "=") + 1) }' "$manifest_file")"
    case "$selected_name" in
        "${ARCHIVE_PREFIX}"*"${ARCHIVE_SUFFIX}") ;;
        *)
            log "Release 清单中没有 ${TARGET} 的 Zygone ${COMPOSITOR_LABEL} 包。" \
                "The Release manifest has no Zygone ${COMPOSITOR_LABEL} package for ${TARGET}."
            return 1
            ;;
    esac
    if [[ ! "$selected_name" =~ ^[A-Za-z0-9._+~-]+$ || "$selected_name" == *..* ]]; then
        log "Release 清单中的包名无效。" "Archive name in the Release manifest is invalid."
        return 1
    fi
    ARCHIVE_NAME="$selected_name"

    manifest_ver="$(awk -F= -v key="${ARCHIVE_TARGET}_version" '$1 == key { print substr($0, index($0, "=") + 1) }' "$manifest_file")"
    if [[ "$manifest_ver" =~ ^[0-9A-Za-z][0-9A-Za-z.+:~_-]{0,63}$ ]]; then
        ARCHIVE_VERSION="$manifest_ver"
    else
        ARCHIVE_VERSION="${ARCHIVE_NAME#"$ARCHIVE_PREFIX"}"
        ARCHIVE_VERSION="${ARCHIVE_VERSION%"$ARCHIVE_SUFFIX"}"
    fi

    EXPECTED_ARCHIVE_SHA256=""
    checksum_key="${ARCHIVE_TARGET}_sha256"
    checksum_count="$(awk -F= -v key="$checksum_key" '$1 == key { count += 1 } END { print count + 0 }' "$manifest_file")" || return 1
    if [[ "$checksum_count" == 1 ]]; then
        checksum="$(awk -F= -v key="$checksum_key" '$1 == key { print substr($0, index($0, "=") + 1) }' "$manifest_file")" || return 1
        [[ "$checksum" =~ ^[0-9A-Fa-f]{64}$ ]] || {
            log "清单中的 ${ARCHIVE_NAME} SHA-256 无效。" "Invalid SHA-256 for ${ARCHIVE_NAME} in manifest."
            return 1
        }
        EXPECTED_ARCHIVE_SHA256="${checksum,,}"
    elif [[ "$DOWNLOAD_SOURCE" == 3 ]]; then
        die "CNB Release 的 ${MANIFEST_NAME} 缺少 ${ARCHIVE_NAME} 的唯一 SHA-256 校验值。" \
            "CNB Release ${MANIFEST_NAME} has no unique SHA-256 digest for ${ARCHIVE_NAME}."
    fi

    log "已选择 ${ARCHIVE_NAME}" "Selected ${ARCHIVE_NAME}"
}

validate_archive_contents() {
    local archive_file="$1" archive_size members entry
    archive_size="$(stat -c '%s' "$archive_file")" || return 1
    [[ "$archive_size" =~ ^[0-9]+$ ]] && (( archive_size <= MAX_ARCHIVE_BYTES )) || {
        log "下载包大小无效或超过限制。" "Downloaded archive size is invalid or exceeds the limit."
        return 1
    }
    members="$(tar -tzf "$archive_file")" && [[ -n "$members" ]] || {
        log "下载包不是有效的 tar.gz 文件。" "Downloaded archive is not a valid tar.gz file."
        return 1
    }
    while IFS= read -r entry; do
        case "$entry" in
            /*|.|./*|..|../*|*/.|*/./*|*/..|*/../*)
                log "下载包包含不安全路径。" "Archive contains an unsafe path."
                return 1
                ;;
            "zygone-${COMPOSITOR}-packages/${ARCHIVE_TARGET}/"*) ;;
            *)
                log "下载包包含目标目录以外的文件。" "Archive contains files outside the expected target directory."
                return 1
                ;;
        esac
    done <<< "$members"

    if ! LC_ALL=C tar -tvzf "$archive_file" | awk -v maximum="$MAX_EXTRACTED_BYTES" '
        {
            entry_type = substr($1, 1, 1)
            if (entry_type !~ /^[-d]$/ || $3 !~ /^[0-9]+$/) exit 1
            total += $3
            if (total > maximum) exit 1
        }
    '; then
        log "下载包包含非法条目或解压后超出大小限制。" "Archive has disallowed entries or exceeds size limit."
        return 1
    fi
}

validate_extracted_packages() {
    local -a files=()
    local file pkg_name pkg_arch
    case "$PACKAGE_TYPE" in
        deb)
            mapfile -t files < <(find "$PACKAGE_DIR" -maxdepth 1 -type f -name '*.deb' -print | sort)
            for file in "${files[@]}"; do
                pkg_name="$(dpkg-deb -f "$file" Package)"
                pkg_arch="$(dpkg-deb -f "$file" Architecture)"
                [[ "$pkg_name" == "$EXPECTED_PACKAGE" && "$pkg_arch" == arm64 ]] || return 1
            done
            ;;
        rpm)
            mapfile -t files < <(find "$PACKAGE_DIR" -maxdepth 1 -type f -name '*.rpm' -print | sort)
            for file in "${files[@]}"; do
                IFS=$'\t' read -r pkg_name pkg_arch < <(rpm -qp --queryformat '%{NAME}\t%{ARCH}\n' "$file")
                [[ "$pkg_name" == "$EXPECTED_PACKAGE" && "$pkg_arch" == aarch64 ]] || return 1
            done
            ;;
        pkg.tar.*)
            mapfile -t files < <(find "$PACKAGE_DIR" -maxdepth 1 -type f -name '*.pkg.tar.*' -print | sort)
            for file in "${files[@]}"; do
                pkg_name="$(bsdtar -xOf "$file" .PKGINFO | sed -n 's/^pkgname = //p')"
                pkg_arch="$(bsdtar -xOf "$file" .PKGINFO | sed -n 's/^arch = //p')"
                [[ "$pkg_name" == "$EXPECTED_PACKAGE" && "$pkg_arch" == aarch64 ]] || return 1
            done
            ;;
    esac
    (( ${#files[@]} == 1 ))
}

download_packages_once() {
    ds_operation_phase download
    local base_url manifest_file archive_file extracted_size api_sha
    base_url="$(release_download_base)"
    manifest_file="$WORK_DIR/$MANIFEST_NAME"
    OFFICIAL_RELEASE_METADATA=""
    EXPECTED_MANIFEST_SHA256=""

    if [[ "$DOWNLOAD_SOURCE" == 2 ]]; then
        command -v jq >/dev/null 2>&1 || die "选择代理源需要 jq 以校验 GitHub Release 摘要。" "Proxy source requires jq to verify GitHub Release digests."
        fetch_official_release_metadata || return 1
        EXPECTED_MANIFEST_SHA256="$(release_asset_sha256 "$MANIFEST_NAME")" || return 1
    elif [[ "$DOWNLOAD_SOURCE" == 1 ]] && command -v jq >/dev/null 2>&1; then
        if fetch_official_release_metadata; then
            EXPECTED_MANIFEST_SHA256="$(release_asset_sha256 "$MANIFEST_NAME" 2>/dev/null || true)"
        fi
    fi

    log "正在从 $(download_source_name "$DOWNLOAD_SOURCE") 下载 Zygone ${COMPOSITOR_LABEL}（${TARGET}）..." \
        "Downloading Zygone ${COMPOSITOR_LABEL} (${TARGET}) from $(download_source_name "$DOWNLOAD_SOURCE")..."
    download_file "$base_url/$MANIFEST_NAME" "$manifest_file" || return 1
    if [[ -n "$EXPECTED_MANIFEST_SHA256" ]]; then
        validate_checksum "$manifest_file" "$EXPECTED_MANIFEST_SHA256" "$MANIFEST_NAME" || return 1
    fi
    resolve_archive_from_manifest "$manifest_file" || return 1

    if [[ "$DOWNLOAD_SOURCE" == 2 ]]; then
        api_sha="$(release_asset_sha256 "$ARCHIVE_NAME")" || return 1
        if [[ -n "$EXPECTED_ARCHIVE_SHA256" && "$EXPECTED_ARCHIVE_SHA256" != "$api_sha" ]]; then
            log "清单摘要与 GitHub Release API 摘要不一致。" "Manifest digest disagrees with GitHub Release API digest."
            return 1
        fi
        EXPECTED_ARCHIVE_SHA256="$api_sha"
    elif [[ "$DOWNLOAD_SOURCE" == 1 && -n "$OFFICIAL_RELEASE_METADATA" ]]; then
        api_sha="$(release_asset_sha256 "$ARCHIVE_NAME" 2>/dev/null || true)"
        if [[ -n "$api_sha" ]]; then
            if [[ -n "$EXPECTED_ARCHIVE_SHA256" && "$EXPECTED_ARCHIVE_SHA256" != "$api_sha" ]]; then
                log "清单摘要与 GitHub Release API 摘要不一致。" "Manifest digest disagrees with GitHub Release API digest."
                return 1
            fi
            EXPECTED_ARCHIVE_SHA256="$api_sha"
        fi
    fi

    archive_file="$WORK_DIR/$ARCHIVE_NAME"
    download_file "$base_url/$ARCHIVE_NAME" "$archive_file" || return 1
    if [[ -n "$EXPECTED_ARCHIVE_SHA256" ]]; then
        validate_checksum "$archive_file" "$EXPECTED_ARCHIVE_SHA256" "$ARCHIVE_NAME" || return 1
    fi
    validate_archive_contents "$archive_file" || return 1
    tar --no-same-owner --no-same-permissions -xzf "$archive_file" -C "$WORK_DIR" || return 1

    PACKAGE_DIR="$WORK_DIR/zygone-${COMPOSITOR}-packages/$ARCHIVE_TARGET"
    [[ -d "$PACKAGE_DIR" ]] || return 1
    extracted_size="$(du -sb "$PACKAGE_DIR" | awk '{print $1}')" || return 1
    [[ "$extracted_size" =~ ^[0-9]+$ ]] && (( extracted_size <= MAX_EXTRACTED_BYTES )) || return 1
    if ! validate_extracted_packages; then
        log "解压出的软件包名称或架构不合法（仅允许 ${EXPECTED_PACKAGE}，不允许包含 Xwayland）。" \
            "Extracted package name or architecture is invalid (expected ${EXPECTED_PACKAGE} only, no Xwayland)."
        return 1
    fi
}

download_packages() {
    ds_operation_phase download
    local attempt
    WORK_DIR="$(mktemp -d -t "zygone-${COMPOSITOR}.XXXXXXXX")"
    for ((attempt = 1; attempt <= 3; attempt++)); do
        if (( attempt > 1 )); then
            rm -rf -- "$WORK_DIR"
            mkdir -m 0700 -- "$WORK_DIR"
        fi
        if download_packages_once; then
            return 0
        fi
        if (( attempt < 3 )); then
            log "获取失败，准备重试（第 ${attempt} 次）..." "Download failed; retrying (attempt ${attempt})..."
            sleep "$attempt"
        fi
    done
    die "无法稳定获取 Zygone ${COMPOSITOR_LABEL} 预编译包，请稍后重试。" \
        "Unable to download Zygone ${COMPOSITOR_LABEL} prebuilt package; please retry later."
}

use_prepared_packages() {
    local prepared_work prepared_pkg prefix="/tmp/zygone-${COMPOSITOR}."
    prepared_work="$(realpath -e "$PREPARED_WORK_DIR")" || die "预下载目录无效。" "Prepared work directory is invalid."
    prepared_pkg="$(realpath -e "$PREPARED_PACKAGE_DIR")" || die "预下载包目录无效。" "Prepared package directory is invalid."
    [[ "$prepared_work" == "$prefix"* && "${prepared_work#"$prefix"}" =~ ^[A-Za-z0-9]+$ ]] || \
        die "预下载目录无效。" "Prepared work directory is invalid."
    [[ "$prepared_pkg" == "$prepared_work/zygone-${COMPOSITOR}-packages/$ARCHIVE_TARGET" ]] || \
        die "预下载包目标平台不匹配。" "Prepared package target does not match this system."
    WORK_DIR="$prepared_work"
    PACKAGE_DIR="$prepared_pkg"
    ARCHIVE_NAME="$PREPARED_ARCHIVE_NAME"
    case "$ARCHIVE_NAME" in "${ARCHIVE_PREFIX}"*"${ARCHIVE_SUFFIX}") ;; *)
        die "预下载包名与系统不匹配。" "Prepared archive name does not match this system." ;;
    esac
    ARCHIVE_VERSION="${ARCHIVE_NAME#"$ARCHIVE_PREFIX"}"
    ARCHIVE_VERSION="${ARCHIVE_VERSION%"$ARCHIVE_SUFFIX"}"
    validate_extracted_packages || die "预下载软件包校验失败。" "Prepared package validation failed."
}

write_dnf_holds() {
    local dnf_conf="/etc/dnf/dnf.conf" temp
    touch "$dnf_conf"
    temp="$(mktemp -t "zygone-${COMPOSITOR}-dnf.XXXXXXXX")"
    if ! awk -v begin="$DNF_MANAGED_BEGIN" -v end="$DNF_MANAGED_END" \
        -v excludes="${EXPECTED_PACKAGE}*" '
        $0 == begin { skip = 1; next }
        $0 == end { skip = 0; next }
        skip { next }
        function contains(val, wanted, norm, cnt, tok, i) {
            norm = val; gsub(/,/, " ", norm)
            cnt = split(norm, tok, /[[:space:]]+/)
            for (i = 1; i <= cnt; i++) if (tok[i] == wanted) return 1
            return 0
        }
        function merge_excludes(line, eq, val, trim, sep) {
            eq = index(line, "="); val = substr(line, eq + 1)
            trim = val; sub(/[[:space:]]+$/, "", trim)
            sep = (trim == "" || trim ~ /,$/) ? "" : ","
            if (!contains(val, excludes)) val = val sep excludes
            return substr(line, 1, eq) val
        }
        function write_block() {
            print begin
            print "excludepkgs=" excludes
            print end
        }
        /^\[main\][[:space:]]*$/ { in_main = 1; saw_main = 1; print; next }
        /^\[[^]]+\][[:space:]]*$/ {
            if (in_main && !saw_exclude) write_block()
            in_main = 0; print; next
        }
        {
            if (in_main && $0 ~ /^[[:space:]]*excludepkgs[[:space:]]*=/) {
                print merge_excludes($0); saw_exclude = 1; next
            }
            print
        }
        END {
            if (skip) exit 1
            if (in_main && !saw_exclude) write_block()
            if (!saw_main) { print "[main]"; write_block() }
        }
    ' "$dnf_conf" > "$temp"; then
        rm -f -- "$temp"
        return 1
    fi
    install -m 0644 "$temp" "$dnf_conf" || { rm -f -- "$temp"; return 1; }
    rm -f -- "$temp"
}

strip_dnf_holds() {
    local dnf_conf="/etc/dnf/dnf.conf" temp
    [[ -f "$dnf_conf" ]] || return 0
    temp="$(mktemp -t "zygone-${COMPOSITOR}-dnf.XXXXXXXX")"
    if ! awk -v begin="$DNF_MANAGED_BEGIN" -v end="$DNF_MANAGED_END" \
        -v target="${EXPECTED_PACKAGE}*" -v target_exact="$EXPECTED_PACKAGE" '
        $0 == begin { skip = 1; next }
        $0 == end { skip = 0; next }
        skip { next }
        /^\[main\][[:space:]]*$/ { in_main = 1; print; next }
        /^\[[^]]+\][[:space:]]*$/ { in_main = 0; print; next }
        {
            if (in_main && $0 ~ /^[[:space:]]*(exclude|excludepkgs)[[:space:]]*=/) {
                eq = index($0, "="); val = substr($0, eq + 1)
                gsub(/,/, " ", val)
                cnt = split(val, tok, /[[:space:]]+/)
                out = ""; sep = ""
                for (i = 1; i <= cnt; i++) {
                    if (tok[i] == "" || tok[i] == target || tok[i] == target_exact) continue
                    out = out sep tok[i]; sep = ","
                }
                if (out != "") print substr($0, 1, eq) out
                next
            }
            print
        }
        END { if (skip) exit 1 }
    ' "$dnf_conf" > "$temp"; then
        rm -f -- "$temp"
        return 1
    fi
    install -m 0644 "$temp" "$dnf_conf" || { rm -f -- "$temp"; return 1; }
    rm -f -- "$temp"
}

write_pacman_holds() {
    local temp
    [[ -f /etc/pacman.conf ]] || return 0
    temp="$(mktemp -t "zygone-${COMPOSITOR}-pacman.XXXXXXXX")"
    if ! awk -v begin="$PACMAN_MANAGED_BEGIN" -v end="$PACMAN_MANAGED_END" \
        -v pkg="$EXPECTED_PACKAGE" '
        $0 == begin { skip = 1; next }
        $0 == end { skip = 0; next }
        skip { next }
        /^\[options\][[:space:]]*$/ && !wrote {
            print
            print begin
            print "IgnorePkg = " pkg
            print end
            wrote = 1
            next
        }
        { print }
        END { if (skip || !wrote) exit 1 }
    ' /etc/pacman.conf > "$temp"; then
        rm -f -- "$temp"
        return 1
    fi
    install -m 0644 "$temp" /etc/pacman.conf || { rm -f -- "$temp"; return 1; }
    rm -f -- "$temp"
}

strip_pacman_holds() {
    local temp
    [[ -f /etc/pacman.conf ]] || return 0
    temp="$(mktemp -t "zygone-${COMPOSITOR}-pacman.XXXXXXXX")"
    if ! awk -v begin="$PACMAN_MANAGED_BEGIN" -v end="$PACMAN_MANAGED_END" '
        $0 == begin { skip = 1; next }
        $0 == end { skip = 0; next }
        skip { next }
        { print }
        END { if (skip) exit 1 }
    ' /etc/pacman.conf > "$temp"; then
        rm -f -- "$temp"
        return 1
    fi
    install -m 0644 "$temp" /etc/pacman.conf || { rm -f -- "$temp"; return 1; }
    rm -f -- "$temp"
}

install_deb_packages() {
    ds_operation_phase packages
    local -a files=()
    command -v apt-get >/dev/null 2>&1 || die "未找到 apt-get。" "apt-get was not found."
    mapfile -t files < <(find "$PACKAGE_DIR" -maxdepth 1 -type f -name '*.deb' -print | sort)
    (( ${#files[@]} > 0 )) || die "没有可安装的 deb 包。" "No installable deb packages found."

    if ! compgen -G '/var/lib/apt/lists/*_Packages*' >/dev/null; then
        apt-get update
    fi
    log "正在安装 ${EXPECTED_PACKAGE} 并自动处理依赖..." "Installing ${EXPECTED_PACKAGE} and resolving dependencies..."
    DEBIAN_FRONTEND=noninteractive apt-get install -y --reinstall --allow-downgrades \
        --allow-change-held-packages --no-install-recommends "${files[@]}"

    ds_operation_phase holds
    apt-mark hold "$EXPECTED_PACKAGE"
    install -d -m 0755 "$(dirname -- "$APT_HOLD_STATE")"
    printf '%s\n' "$EXPECTED_PACKAGE" > "$APT_HOLD_STATE"
}

install_rpm_packages() {
    ds_operation_phase packages
    local -a files=() dnf_opts=()
    local file pkg_ver installed_ver dnf_conf="/etc/dnf/dnf.conf" backup
    command -v dnf >/dev/null 2>&1 || die "未找到 dnf。" "dnf was not found."
    mapfile -t files < <(find "$PACKAGE_DIR" -maxdepth 1 -type f -name '*.rpm' -print | sort)
    (( ${#files[@]} == 1 )) || die "没有可安装的 rpm 包。" "No installable rpm package found."
    file="${files[0]}"

    pkg_ver="$(rpm -qp --queryformat '%{EPOCHNUM}:%{VERSION}-%{RELEASE}' "$file")"
    installed_ver="$(rpm -q --queryformat '%{EPOCHNUM}:%{VERSION}-%{RELEASE}' "$EXPECTED_PACKAGE" 2>/dev/null || true)"

    touch "$dnf_conf"
    backup="$(mktemp -t "zygone-${COMPOSITOR}-dnf-bak.XXXXXXXX")"
    cp -p "$dnf_conf" "$backup"
    if grep -Fqx "$MESA_DNF_MANAGED_BEGIN" "$dnf_conf"; then
        dnf_opts+=('--exclude=mesa*')
    fi
    if [[ -e "$SYSTEMD257_STATE" ]]; then
        dnf_opts+=('--exclude=systemd*')
    fi
    strip_dnf_holds || { install -m 0644 "$backup" "$dnf_conf" || true; rm -f -- "$backup"; die "无法更新 DNF 配置。" "Unable to update DNF config."; }

    log "正在安装 ${EXPECTED_PACKAGE} 并自动处理依赖..." "Installing ${EXPECTED_PACKAGE} and resolving dependencies..."
    if [[ "$installed_ver" == "$pkg_ver" ]]; then
        dnf --nogpgcheck reinstall -y --setopt=install_weak_deps=False "${dnf_opts[@]}" "$file" || {
            install -m 0644 "$backup" "$dnf_conf" || true
            rm -f -- "$backup"
            die "rpm 安装失败。" "RPM installation failed."
        }
    else
        dnf --nogpgcheck install -y --setopt=install_weak_deps=False "${dnf_opts[@]}" "$file" || {
            install -m 0644 "$backup" "$dnf_conf" || true
            rm -f -- "$backup"
            die "rpm 安装失败。" "RPM installation failed."
        }
    fi
    install -m 0644 "$backup" "$dnf_conf" || { rm -f -- "$backup"; die "无法恢复 DNF 配置。" "Unable to restore DNF config."; }
    rm -f -- "$backup"

    ds_operation_phase holds
    write_dnf_holds || die "无法设置 DNF 包锁。" "Unable to configure DNF package holds."
}

install_arch_packages() {
    ds_operation_phase packages
    local -a files=() deps=() external=() missing_names=()
    local file metadata dep missing pacman_conf
    command -v pacman >/dev/null 2>&1 || die "未找到 pacman。" "pacman was not found."
    mapfile -t files < <(find "$PACKAGE_DIR" -maxdepth 1 -type f -name '*.pkg.tar.*' -print | sort)
    (( ${#files[@]} == 1 )) || die "没有可安装的 Arch 包。" "No installable Arch package found."
    file="${files[0]}"

    if ! compgen -G '/var/lib/pacman/sync/*.db' >/dev/null; then
        pacman -Sy --noconfirm
    fi
    metadata="$(bsdtar -xOf "$file" .PKGINFO)" || die "无法读取 Arch 包元数据。" "Unable to read Arch package metadata."
    while IFS= read -r dep; do
        [[ -z "$dep" ]] || deps+=("$dep")
    done < <(sed -n 's/^depend = //p' <<< "$metadata")
    for dep in "${deps[@]}"; do
        [[ "${dep%%[<>=]*}" == "$EXPECTED_PACKAGE" ]] || external+=("$dep")
    done
    if (( ${#external[@]} > 0 )); then
        missing="$(pacman -T "${external[@]}" || [[ "$?" == 127 ]])" || die "检查 Arch 依赖失败。" "Failed checking Arch dependencies."
        if [[ -n "$missing" ]]; then
            while IFS= read -r dep; do
                [[ -z "$dep" ]] || missing_names+=("${dep%%[<>=]*}")
            done <<< "$missing"
            pacman -S --needed --noconfirm "${missing_names[@]}"
        fi
    fi

    pacman_conf="$(mktemp -t "zygone-${COMPOSITOR}-pacman.XXXXXXXX")"
    cp /etc/pacman.conf "$pacman_conf"
    if grep -Eq '^[[:space:]]*#?[[:space:]]*LocalFileSigLevel[[:space:]]*=' "$pacman_conf"; then
        sed -i -E 's/^[[:space:]]*#?[[:space:]]*LocalFileSigLevel[[:space:]]*=.*/LocalFileSigLevel = Optional/' "$pacman_conf"
    elif grep -qE '^\[options\][[:space:]]*$' "$pacman_conf"; then
        sed -i '/^\[options\][[:space:]]*$/a LocalFileSigLevel = Optional' "$pacman_conf"
    else
        rm -f -- "$pacman_conf"
        die "pacman.conf 缺少 [options] 段。" "pacman.conf lacks [options] section."
    fi
    log "正在安装 ${EXPECTED_PACKAGE}..." "Installing ${EXPECTED_PACKAGE}..."
    if ! pacman --config "$pacman_conf" -U --noconfirm "$file"; then
        rm -f -- "$pacman_conf"
        die "Arch 软件包安装失败。" "Arch package installation failed."
    fi
    rm -f -- "$pacman_conf"

    ds_operation_phase holds
    write_pacman_holds || die "无法更新 pacman 锁定配置。" "Unable to update pacman hold configuration."
}

record_version_state() {
    ds_operation_phase verify
    local version="$1" state_file="$COMPONENT_STATE_DIR/$STATE_NAME.version" temp
    local commit_file="$COMPONENT_STATE_DIR/$STATE_NAME.source-commit"
    local info="$PACKAGE_DIR/.$STATE_NAME-build-info" commit
    # Use the installed archive, including when sudo resumed a prepared install.
    rm -f -- "$commit_file"
    if [[ -f "$info" && ! -L "$info" ]] &&
        commit="$(awk -F= '$1 == "source_commit" {print $2}' "$info")" &&
        [[ "$commit" =~ ^[0-9a-f]{40}$ ]]; then
        mkdir -p -- "$COMPONENT_STATE_DIR"
        temp="$(mktemp "$commit_file.tmp.XXXXXXXX")"
        printf '%s\n' "$commit" > "$temp"
        chmod 0644 "$temp"
        mv -f -- "$temp" "$commit_file"
    fi
    [[ "$version" =~ ^[0-9A-Za-z][0-9A-Za-z.+:~_-]{0,63}$ ]] || return 0
    mkdir -p -- "$COMPONENT_STATE_DIR" || return 0
    temp="$(mktemp "$state_file.tmp.XXXXXXXX")" || return 0
    if printf '%s\n' "$version" > "$temp" && chmod 0644 "$temp" && mv -f -- "$temp" "$state_file"; then
        ds_operation_record_packages "$STATE_NAME" "$COMPONENT_STATE_DIR" || true
        return 0
    fi
    rm -f -- "$temp" || true
}

uninstall_zygone_compositor() {
    ds_operation_phase uninstall
    case "$PACKAGE_TYPE" in
        deb)
            if command -v apt-mark >/dev/null 2>&1; then
                apt-mark unhold "$EXPECTED_PACKAGE" >/dev/null 2>&1 || true
            fi
            if dpkg-query -W -f='${db:Status-Status}' "$EXPECTED_PACKAGE" 2>/dev/null | grep -Fqx installed; then
                DEBIAN_FRONTEND=noninteractive apt-get remove -y --allow-change-held-packages "$EXPECTED_PACKAGE"
            else
                log "${EXPECTED_PACKAGE} 当前未安装。" "${EXPECTED_PACKAGE} is not currently installed."
            fi
            rm -f -- "$APT_HOLD_STATE"
            rmdir -- "${APT_HOLD_STATE%/*}" 2>/dev/null || true
            ;;
        rpm)
            strip_dnf_holds || die "无法移除 DNF 包锁。" "Unable to remove DNF package holds."
            if rpm -q "$EXPECTED_PACKAGE" >/dev/null 2>&1; then
                dnf remove -y --no-autoremove "$EXPECTED_PACKAGE"
            else
                log "${EXPECTED_PACKAGE} 当前未安装。" "${EXPECTED_PACKAGE} is not currently installed."
            fi
            ;;
        pkg.tar.*)
            strip_pacman_holds || die "无法移除 pacman 包锁。" "Unable to remove pacman package holds."
            if pacman -Q "$EXPECTED_PACKAGE" >/dev/null 2>&1; then
                pacman -R --noconfirm "$EXPECTED_PACKAGE"
            else
                log "${EXPECTED_PACKAGE} 当前未安装。" "${EXPECTED_PACKAGE} is not currently installed."
            fi
            ;;
    esac
    rm -f -- "$COMPONENT_STATE_DIR/$STATE_NAME.version" "$COMPONENT_STATE_DIR/$STATE_NAME.packages.tsv" \
        "$COMPONENT_STATE_DIR/$STATE_NAME.source-commit"
    log "Zygone ${COMPOSITOR_LABEL}（${EXPECTED_PACKAGE}）已卸载，系统 Xwayland 保持不变。" \
        "Zygone ${COMPOSITOR_LABEL} (${EXPECTED_PACKAGE}) was uninstalled; system Xwayland was left untouched."
}

main() {
    detect_language
    parse_arguments "$@"
    validate_release_settings
    check_architecture
    detect_target
    ds_operation_preflight "$STATE_NAME"

    if [[ "$UNINSTALL" == true ]]; then
        require_root "$@"
        ds_operation_begin "$STATE_NAME"
        ds_operation_snapshot_installer_config
        ds_operation_backup "$COMPONENT_STATE_DIR/$STATE_NAME.source-commit"
        uninstall_zygone_compositor
        return 0
    fi

    require_runtime_dependencies
    if [[ -n "$PREPARED_WORK_DIR" || -n "$PREPARED_PACKAGE_DIR" ]]; then
        use_prepared_packages
    else
        select_download_source
        download_packages
    fi

    require_root "$@"
    ds_operation_begin "$STATE_NAME"
    ds_operation_snapshot_installer_config
    ds_operation_backup "$COMPONENT_STATE_DIR/$STATE_NAME.source-commit"

    case "$PACKAGE_TYPE" in
        deb) install_deb_packages ;;
        rpm) install_rpm_packages ;;
        pkg.tar.*) install_arch_packages ;;
    esac

    record_version_state "$ARCHIVE_VERSION"
    log "安装完成：${EXPECTED_PACKAGE}（${ARCHIVE_VERSION}）已安装并锁定。" \
        "Installation complete: ${EXPECTED_PACKAGE} (${ARCHIVE_VERSION}) is installed and held."
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
