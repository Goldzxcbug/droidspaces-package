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
readonly RELEASE_REPOSITORY="${MISSION_CENTER_RELEASE_REPOSITORY:-$DEFAULT_REPOSITORY}"
readonly RELEASE_TAG="${MISSION_CENTER_RELEASE_TAG:-mission-center-packages}"
readonly MANIFEST_NAME="mission-center-manifest"
readonly SOURCE_PROBE_TIMEOUT_SECONDS=2
readonly GITHUB_URL="https://github.com"
readonly GITHUB_API_URL="https://api.github.com"
readonly GH_PROXY_URL="https://gh-proxy.com/https://github.com"
readonly CNB_RELEASE_URL="https://cnb.cool"
readonly MAX_MANIFEST_BYTES=$((1024 * 1024))
readonly MAX_PACKAGE_BYTES=$((128 * 1024 * 1024))
readonly COMPONENT_STATE_DIR="${DROIDSPACES_COMPONENT_STATE_DIR:-/var/lib/droidspaces-tui/components}"
readonly DESKTOP_ENTRY_NAME="io.missioncenter.MissionCenter.desktop"
readonly DESKTOP_ENTRY_SOURCE="/usr/share/applications/${DESKTOP_ENTRY_NAME}"

UI_LANG=en
DOWNLOAD_SOURCE=""
SKIP_SOURCE_PROBE=false
TARGET=""
TARGET_LABEL=""
PACKAGE_KIND=""
ASSET_PREFIX=""
ASSET_SUFFIX=""
PACKAGE_NAME=""
PACKAGE_FILE=""
PACKAGE_DIR=""
PACKAGE_VERSION=""
EXPECTED_PACKAGE_SHA256=""
WORK_DIR=""
RELEASE_METADATA=""
APT_TEMPORARY_HOLDS=()
BOOTSTRAP_PACKAGES=()
UNINSTALL=false
TARGET_USER=""
TARGET_USER_EXPLICIT=false
TARGET_GROUP=""
TARGET_HOME=""
FIRST_INSTALL=false

detect_language() {
    local locale_name="${LC_ALL:-${LC_MESSAGES:-${LANG:-C}}}"
    locale_name="${locale_name,,}"
    [[ "$locale_name" == zh* ]] && UI_LANG=zh
    return 0
}

msg() {
    if [[ "$UI_LANG" == zh ]]; then
        printf '%s' "$1"
    else
        printf '%s' "$2"
    fi
}

log() {
    printf '[mission-center] %s\n' "$(msg "$1" "$2")"
}

die() {
    printf '[mission-center] %s: %s\n' "$(msg '错误' 'Error')" "$(msg "$1" "$2")" >&2
    exit 1
}

usage() {
    cat <<EOF
$(msg '用法' 'Usage'): $0 [--1|--2|--3|--uninstall] [--user USER]

  $(msg '不带参数：测试三个下载源的延迟后交互选择' 'No option: test all three sources, then choose interactively')
  --1, -1       GitHub
  --2, -2       gh-proxy.com
  --3, -3       CNB
  --user USER   $(msg '指定放置桌面快捷方式的用户（首次安装时生效）' 'Specify the desktop user for the first-install desktop shortcut')
  --uninstall   $(msg '卸载 Mission Center 软件包' 'Uninstall the Mission Center package')
EOF
}

parse_arguments() {
    while (($# > 0)); do
        case "$1" in
            -1|--1)
                DOWNLOAD_SOURCE=1
                SKIP_SOURCE_PROBE=true
                shift
                ;;
            -2|--2)
                DOWNLOAD_SOURCE=2
                SKIP_SOURCE_PROBE=true
                shift
                ;;
            -3|--3)
                DOWNLOAD_SOURCE=3
                SKIP_SOURCE_PROBE=true
                shift
                ;;
            --user)
                (($# >= 2)) || die "--user 缺少用户名。" "--user requires a username."
                TARGET_USER="$2"
                TARGET_USER_EXPLICIT=true
                shift 2
                ;;
            --user=*)
                TARGET_USER="${1#*=}"
                [[ -n "$TARGET_USER" ]] || die "--user 缺少用户名。" "--user requires a username."
                TARGET_USER_EXPLICIT=true
                shift
                ;;
            --uninstall)
                UNINSTALL=true
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                die "不支持的参数：$1。请使用 --1、--2、--3、--user USER 或 --uninstall。" \
                    "Unsupported argument: $1. Use --1, --2, --3, --user USER, or --uninstall."
                ;;
        esac
    done
}

cleanup() {
    if ((${#APT_TEMPORARY_HOLDS[@]} > 0)) && command -v apt-mark >/dev/null 2>&1; then
        apt-mark unhold "${APT_TEMPORARY_HOLDS[@]}" >/dev/null 2>&1 || true
    fi
    if [[ -n "$WORK_DIR" && -d "$WORK_DIR" ]]; then
        rm -rf -- "$WORK_DIR"
    fi
}
trap cleanup EXIT

validate_release_settings() {
    [[ "$RELEASE_REPOSITORY" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || \
        die "Release 仓库必须使用 owner/repository 格式。" \
            "The Release repository must use owner/repository format."
    [[ "$RELEASE_TAG" == mission-center-packages ]] || \
        die "Release tag 只能是 mission-center-packages。" \
            "The Release tag must be mission-center-packages."
}

detect_target() {
    [[ -r /etc/os-release ]] || die "无法读取 /etc/os-release。" "Cannot read /etc/os-release."
    # shellcheck disable=SC1091
    source /etc/os-release
    local distro_id="${ID:-}"
    local version_id="${VERSION_ID:-}"
    local system_name="${PRETTY_NAME:-${distro_id} ${version_id}}"
    distro_id="${distro_id,,}"

    if [[ "$distro_id" == armada* ]]; then
        distro_id=fedora
        version_id="${version_id%%[!0-9]*}"
        [[ "$version_id" =~ ^[0-9]{2}$ ]] || version_id="44"
    fi

    case "$distro_id" in
        arch|archarm|archlinux)
            TARGET=arch
            TARGET_LABEL='Arch Linux'
            PACKAGE_KIND=arch
            ASSET_PREFIX='mission-center-arch-'
            ASSET_SUFFIX='-aarch64.pkg.tar.zst'
            ;;
        debian)
            case "$version_id" in
                13*)
                    TARGET=debian13
                    TARGET_LABEL='Debian 13'
                    ;;
                *)
                    die "不支持当前系统 $system_name。Mission Center 原生包目前支持 Debian 13、Ubuntu 25.10/26.04、Fedora 43/44/45 和 Arch Linux。" \
                        "Unsupported system: $system_name. Native Mission Center packages currently support Debian 13, Ubuntu 25.10/26.04, Fedora 43/44/45, and Arch Linux."
                    ;;
            esac
            PACKAGE_KIND=deb
            ASSET_PREFIX="mission-center-${TARGET}_"
            ASSET_SUFFIX='_arm64.deb'
            ;;
        ubuntu)
            case "$version_id" in
                25.10*)
                    TARGET=ubuntu2510
                    TARGET_LABEL='Ubuntu 25.10'
                    ;;
                26.04*)
                    TARGET=ubuntu2604
                    TARGET_LABEL='Ubuntu 26.04'
                    ;;
                *)
                    die "不支持当前系统 $system_name。Mission Center 原生包目前支持 Debian 13、Ubuntu 25.10/26.04、Fedora 43/44/45 和 Arch Linux。" \
                        "Unsupported system: $system_name. Native Mission Center packages currently support Debian 13, Ubuntu 25.10/26.04, Fedora 43/44/45, and Arch Linux."
                    ;;
            esac
            PACKAGE_KIND=deb
            ASSET_PREFIX="mission-center-${TARGET}_"
            ASSET_SUFFIX='_arm64.deb'
            ;;
        fedora)
            case "$version_id" in
                43*) TARGET=fedora43; TARGET_LABEL='Fedora 43' ;;
                44*) TARGET=fedora44; TARGET_LABEL='Fedora 44' ;;
                45*) TARGET=fedora45; TARGET_LABEL='Fedora 45' ;;
                *)
                    die "不支持当前系统 $system_name。Mission Center 原生包目前支持 Debian 13、Ubuntu 25.10/26.04、Fedora 43/44/45 和 Arch Linux。" \
                        "Unsupported system: $system_name. Native Mission Center packages currently support Debian 13, Ubuntu 25.10/26.04, Fedora 43/44/45, and Arch Linux."
                    ;;
            esac
            PACKAGE_KIND=rpm
            ASSET_PREFIX="mission-center-${TARGET}-"
            ASSET_SUFFIX='.aarch64.rpm'
            ;;
        *)
            die "不支持当前系统 $system_name。仅支持 Debian 13、Ubuntu 25.10/26.04、Fedora 43/44/45 和 Arch Linux。" \
                "Unsupported system: $system_name. Supported systems: Debian 13, Ubuntu 25.10/26.04, Fedora 43/44/45, and Arch Linux."
            ;;
    esac

    case "$(uname -m)" in
        aarch64|arm64) ;;
        *)
            die "预编译包仅支持 ARM64/aarch64，当前架构为 $(uname -m)。" \
                "Prebuilt packages support ARM64/aarch64 only; current architecture is $(uname -m)."
            ;;
    esac
    log "已识别系统：$TARGET_LABEL（$TARGET）" "Detected $TARGET_LABEL ($TARGET)"
}

require_root() {
    (( EUID == 0 )) && return
    command -v sudo >/dev/null 2>&1 || \
        die "请使用 root 账户运行，或先安装 sudo。" "Run as root or install sudo first."

    local script_path="${BASH_SOURCE[0]}"
    [[ "$script_path" = /* ]] || script_path="$PWD/$script_path"
    [[ -r "$script_path" ]] || \
        die "无法通过 sudo 重新读取安装脚本，请先把脚本下载到文件。" \
            "The installer cannot be reread through sudo; download it to a file first."
    log "正在通过 sudo 重新运行安装程序..." "Restarting the installer through sudo..."
    exec sudo env \
        "MISSION_CENTER_RELEASE_REPOSITORY=$RELEASE_REPOSITORY" \
        "MISSION_CENTER_RELEASE_TAG=$RELEASE_TAG" \
        "DROIDSPACES_COMPONENT_STATE_DIR=$COMPONENT_STATE_DIR" \
        bash "$script_path" "$@"
}

protect_deb_system_packages() {
    local package
    local -a installed=() held=()
    local -A was_held=()

    command -v apt-mark >/dev/null 2>&1 || return 0
    command -v dpkg-query >/dev/null 2>&1 || return 0

    mapfile -t installed < <(
        dpkg-query -W -f='${db:Status-Abbrev}\t${Package}\n' \
            'systemd' 'systemd-*' 'libsystemd*' 'libudev*' 'udev' 2>/dev/null |
            awk -F '\t' '$1 ~ /^.i $/ { print $2 }' |
            sort -u
    )
    ((${#installed[@]} > 0)) || return 0

    mapfile -t held < <(apt-mark showhold 2>/dev/null || true)
    for package in "${held[@]}"; do
        was_held["${package%%:*}"]=1
    done
    for package in "${installed[@]}"; do
        [[ -n "${was_held[$package]:-}" ]] || APT_TEMPORARY_HOLDS+=("$package")
    done

    if ((${#APT_TEMPORARY_HOLDS[@]} > 0)); then
        log "正在为本次安装临时锁定 systemd/udev 包..." \
            "Temporarily holding systemd/udev packages for this installation..."
        if ! apt-mark hold "${APT_TEMPORARY_HOLDS[@]}" >/dev/null; then
            apt-mark unhold "${APT_TEMPORARY_HOLDS[@]}" >/dev/null 2>&1 || true
            APT_TEMPORARY_HOLDS=()
            die "无法锁定 systemd/udev 包，拒绝继续安装。" \
                "Could not hold the systemd/udev packages; refusing to continue."
        fi
    fi
}

protect_system_packages() {
    case "$PACKAGE_KIND" in
        deb) protect_deb_system_packages ;;
        rpm|arch) ;;
    esac
}

append_bootstrap_package() {
    local package="$1" existing
    for existing in "${BOOTSTRAP_PACKAGES[@]}"; do
        [[ "$existing" == "$package" ]] && return
    done
    BOOTSTRAP_PACKAGES+=("$package")
}

require_command_package() {
    command -v "$1" >/dev/null 2>&1 || append_bootstrap_package "$2"
}

collect_bootstrap_packages() {
    BOOTSTRAP_PACKAGES=()

    [[ -s /etc/ssl/certs/ca-certificates.crt || -s /etc/pki/tls/certs/ca-bundle.crt ]] || \
        append_bootstrap_package ca-certificates
    require_command_package curl curl
    if [[ "$DOWNLOAD_SOURCE" != 3 ]]; then
        require_command_package jq jq
    fi
    require_command_package sha256sum coreutils
    require_command_package stat coreutils
    require_command_package sed sed

    case "$PACKAGE_KIND" in
        deb)
            require_command_package awk mawk
            require_command_package dpkg-deb dpkg
            ;;
        rpm)
            require_command_package awk gawk
            require_command_package rpm rpm
            ;;
        arch)
            require_command_package awk gawk
            require_command_package pacman pacman
            ;;
    esac
}

ensure_apt_lists() {
    local -a lists=()
    shopt -s nullglob
    lists=(/var/lib/apt/lists/*_Packages /var/lib/apt/lists/*_Packages.*)
    shopt -u nullglob
    if ((${#lists[@]} == 0)); then
        apt-get update
    fi
}

ensure_pacman_sync_db() {
    local -a dbs=()
    shopt -s nullglob
    dbs=(/var/lib/pacman/sync/*.db)
    shopt -u nullglob
    if ((${#dbs[@]} == 0)); then
        pacman -Sy --noconfirm
    fi
}

bootstrap_dependencies() {
    collect_bootstrap_packages
    if ((${#BOOTSTRAP_PACKAGES[@]} == 0)); then
        return
    fi

    log "正在准备下载和校验工具..." "Preparing download and verification tools..."
    case "$PACKAGE_KIND" in
        deb)
            ensure_apt_lists
            apt-get install -y --no-install-recommends "${BOOTSTRAP_PACKAGES[@]}"
            ;;
        rpm)
            dnf install -y --setopt=install_weak_deps=False --exclude='systemd*' \
                "${BOOTSTRAP_PACKAGES[@]}"
            ;;
        arch)
            ensure_pacman_sync_db
            pacman -S --noconfirm --needed \
                --ignore systemd,systemd-libs,systemd-sysvcompat \
                "${BOOTSTRAP_PACKAGES[@]}"
            ;;
    esac

    collect_bootstrap_packages
    ((${#BOOTSTRAP_PACKAGES[@]} == 0)) || \
        die "仍缺少依赖包：${BOOTSTRAP_PACKAGES[*]}。" \
            "Required packages are still unavailable: ${BOOTSTRAP_PACKAGES[*]}."
}

download_source_name() {
    case "$1" in
        1) printf 'GitHub' ;;
        2) printf 'gh-proxy.com' ;;
        3) printf 'CNB' ;;
        *) return 1 ;;
    esac
}

download_source_probe_url() {
    local source="$1"
    case "$source" in
        1)
            printf '%s/%s/releases/download/%s/%s' \
                "$GITHUB_URL" "$RELEASE_REPOSITORY" "$RELEASE_TAG" "$MANIFEST_NAME"
            ;;
        2)
            printf '%s/%s/releases/download/%s/%s' \
                "$GH_PROXY_URL" "$RELEASE_REPOSITORY" "$RELEASE_TAG" "$MANIFEST_NAME"
            ;;
        3)
            printf '%s/%s/-/releases/download/%s/%s' \
                "$CNB_RELEASE_URL" "${RELEASE_REPOSITORY,,}" "$RELEASE_TAG" "$MANIFEST_NAME"
            ;;
        *) return 1 ;;
    esac
}

format_latency() {
    awk -v seconds="$1" 'BEGIN { printf "%d ms", (seconds * 1000) + 0.5 }'
}

probe_download_source() {
    local source="$1" probe_url latency status=0

    probe_url="$(download_source_probe_url "$source")" || return 1
    if latency="$(curl -fsSL --connect-timeout "$SOURCE_PROBE_TIMEOUT_SECONDS" \
        --max-time "$SOURCE_PROBE_TIMEOUT_SECONDS" --output /dev/null \
        --write-out '%{time_total}' "$probe_url" 2>/dev/null)"; then
        if awk -v seconds="$latency" -v limit="$SOURCE_PROBE_TIMEOUT_SECONDS" \
            'BEGIN { exit (seconds < limit ? 0 : 1) }'; then
            format_latency "$latency"
            return
        fi
        printf '%s' "$(msg '超时' 'timeout')"
        return
    else
        status=$?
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
            "Selected $(download_source_name "$DOWNLOAD_SOURCE") from the command line; skipping latency checks."
        return
    fi

    log "正在测试下载源延迟（达到 ${SOURCE_PROBE_TIMEOUT_SECONDS} 秒视为超时）..." \
        "Testing download-source latency (timeouts at ${SOURCE_PROBE_TIMEOUT_SECONDS} seconds)..."
    for source in 1 2 3; do
        latency="$(probe_download_source "$source")"
        recommendation=""
        if [[ "$source" == "3" ]]; then
            recommendation="$(msg '（推荐）' ' (recommended)')"
        fi
        printf '%s. %s%s %s: %s\n' "$source" "$(download_source_name "$source")" \
            "$recommendation" "$(msg '延迟' 'latency')" "$latency"
    done

    while :; do
        printf '%s' "$(msg '请输入下载源编号 [1-3]: ' 'Choose a download source [1-3]: ')"
        if ! IFS= read -r choice; then
            die "无法读取下载源选择。请使用 -1/--1、-2/--2 或 -3/--3 指定下载源。" \
                "Unable to read a download-source choice. Specify -1/--1, -2/--2, or -3/--3."
        fi
        case "$choice" in
            1|2|3)
                DOWNLOAD_SOURCE="$choice"
                return
                ;;
            *)
                log "请输入 1、2 或 3。" "Enter 1, 2, or 3."
                ;;
        esac
    done
}

release_download_base() {
    case "$DOWNLOAD_SOURCE" in
        1) printf '%s/%s/releases/download/%s' "$GITHUB_URL" "$RELEASE_REPOSITORY" "$RELEASE_TAG" ;;
        2) printf '%s/%s/releases/download/%s' "$GH_PROXY_URL" "$RELEASE_REPOSITORY" "$RELEASE_TAG" ;;
        3) printf '%s/%s/-/releases/download/%s' "$CNB_RELEASE_URL" "${RELEASE_REPOSITORY,,}" "$RELEASE_TAG" ;;
        *) return 1 ;;
    esac
}

download_file() {
    local url="$1" destination="$2"
    curl -fL --retry 3 --retry-all-errors --connect-timeout 20 --max-time 600 \
        "$url" -o "$destination"
}

fetch_release_metadata() {
    local url="$GITHUB_API_URL/repos/$RELEASE_REPOSITORY/releases/tags/$RELEASE_TAG"
    log "正在读取 GitHub 官方 Release 校验信息..." "Reading official GitHub Release verification metadata..."
    if ! RELEASE_METADATA="$(curl -fsSL --retry 3 --retry-all-errors \
        --connect-timeout 20 --max-time 120 "$url")"; then
        log "无法读取 GitHub Release 信息。" "Could not read GitHub Release metadata."
        return 1
    fi
    if ! jq -e --arg tag "$RELEASE_TAG" '.tag_name == $tag and .draft == false' \
        <<< "$RELEASE_METADATA" >/dev/null; then
        log "GitHub Release 状态或标签无效。" "The GitHub Release state or tag is invalid."
        return 1
    fi
}

asset_metadata() {
    local name="$1"
    jq -er --arg name "$name" '
        [.assets[] | select(.name == $name)] |
        if length != 1 then error("asset is not unique")
        elif .[0].digest == null then error("asset digest is unavailable")
        else [.[0].digest, .[0].size] | @tsv
        end
    ' <<< "$RELEASE_METADATA"
}

verify_github_asset() {
    local file="$1" name="$2" maximum_size="$3"
    local metadata digest expected_sha expected_size actual_sha actual_size

    if ! metadata="$(asset_metadata "$name")"; then
        log "GitHub Release 未提供 $name 的唯一 SHA-256 校验信息。" \
            "GitHub Release does not provide unique SHA-256 metadata for $name."
        return 1
    fi
    IFS=$'\t' read -r digest expected_size <<< "$metadata"
    if [[ ! "$digest" =~ ^sha256:([0-9A-Fa-f]{64})$ ]]; then
        log "$name 的 SHA-256 格式无效。" "The SHA-256 format for $name is invalid."
        return 1
    fi
    expected_sha="${BASH_REMATCH[1],,}"
    if [[ ! "$expected_size" =~ ^[0-9]+$ ]] || (( expected_size > maximum_size )); then
        log "$name 的 Release 大小无效或超过限制。" "The Release size for $name is invalid or exceeds the limit."
        return 1
    fi
    actual_size="$(stat -c '%s' "$file")"
    if [[ "$actual_size" != "$expected_size" ]]; then
        log "$name 的下载大小与 GitHub Release 不一致。" \
            "The downloaded size of $name does not match GitHub Release metadata."
        return 1
    fi
    actual_sha="$(sha256sum "$file" | awk '{print $1}')"
    if [[ "$actual_sha" != "$expected_sha" ]]; then
        log "$name 未通过 GitHub 官方 SHA-256 校验。" \
            "$name failed the official GitHub SHA-256 verification."
        return 1
    fi
}

resolve_package_from_manifest() {
    local manifest="$1" format manifest_tag selected checksum_key checksum_count checksum

    format="$(awk -F= '$1 == "format" {print substr($0, index($0, "=") + 1)}' "$manifest")"
    manifest_tag="$(awk -F= '$1 == "release_tag" {print substr($0, index($0, "=") + 1)}' "$manifest")"
    selected="$(awk -F= -v key="$TARGET" '$1 == key {print substr($0, index($0, "=") + 1)}' "$manifest")"

    [[ "$format" == 1 && "$manifest_tag" == "$RELEASE_TAG" ]] || \
        die "Release 清单格式无效。" "The Release manifest is invalid."
    case "$selected" in
        "${ASSET_PREFIX}"*"${ASSET_SUFFIX}") ;;
        *)
            die "Release 清单中没有 $TARGET_LABEL 的原生 ARM64 软件包。" \
                "The Release manifest has no native ARM64 package for $TARGET_LABEL."
            ;;
    esac
    [[ "$selected" =~ ^[A-Za-z0-9._+~-]+$ && "$selected" != *..* ]] || \
        die "Release 清单中的软件包文件名无效。" "The package asset name in the Release manifest is invalid."
    PACKAGE_NAME="$selected"
    EXPECTED_PACKAGE_SHA256=""

    if [[ "$DOWNLOAD_SOURCE" == 3 ]]; then
        checksum_key="${TARGET}_sha256"
        checksum_count="$(awk -F= -v key="$checksum_key" '$1 == key { count += 1 } END { print count + 0 }' "$manifest")" || return 1
        case "$checksum_count" in
            0)
                die "CNB Release 清单缺少 ${PACKAGE_NAME} 的唯一 SHA-256 校验值，拒绝安装。" \
                    "The CNB Release manifest has no unique SHA-256 digest for ${PACKAGE_NAME}; refusing to install."
                ;;
            1)
                checksum="$(awk -F= -v key="$checksum_key" '$1 == key { print substr($0, index($0, "=") + 1) }' "$manifest")" || return 1
                [[ "$checksum" =~ ^[0-9A-Fa-f]{64}$ ]] || \
                    die "CNB Release 清单中的 ${PACKAGE_NAME} SHA-256 无效。" \
                        "The CNB Release manifest has an invalid SHA-256 for ${PACKAGE_NAME}."
                EXPECTED_PACKAGE_SHA256="${checksum,,}"
                ;;
            *)
                die "CNB Release 清单中的 ${PACKAGE_NAME} SHA-256 不唯一。" \
                    "The CNB Release manifest has multiple SHA-256 entries for ${PACKAGE_NAME}."
                ;;
        esac
    fi
}

verify_cnb_package() {
    local file="$1" actual_checksum
    [[ -n "$EXPECTED_PACKAGE_SHA256" ]] || return 0
    actual_checksum="$(sha256sum "$file" | awk '{print $1}')" || return 1
    [[ "$actual_checksum" == "$EXPECTED_PACKAGE_SHA256" ]]
}

validate_package_file() {
    local package_size pkg_name pkg_arch pkg_ver pkg_rel pkg_info

    [[ -f "$PACKAGE_FILE" && ! -L "$PACKAGE_FILE" ]] || return 1
    package_size="$(stat -c '%s' "$PACKAGE_FILE")" || return 1
    [[ "$package_size" =~ ^[0-9]+$ && "$package_size" -gt 0 && \
       "$package_size" -le "$MAX_PACKAGE_BYTES" ]] || \
        die "下载软件包大小无效或超过限制。" "The downloaded package size is invalid or exceeds the limit."

    case "$PACKAGE_KIND" in
        deb)
            pkg_name="$(dpkg-deb -f "$PACKAGE_FILE" Package)"
            pkg_arch="$(dpkg-deb -f "$PACKAGE_FILE" Architecture)"
            pkg_ver="$(dpkg-deb -f "$PACKAGE_FILE" Version)"
            [[ "$pkg_name" == mission-center && "$pkg_arch" == arm64 ]] || \
                die "DEB 包名或架构无效（期望 mission-center/arm64）。" \
                    "Invalid DEB package name or architecture (expected mission-center/arm64)."
            ;;
        rpm)
            IFS=$'\t' read -r pkg_name pkg_arch pkg_ver pkg_rel < <(
                rpm -qp --queryformat '%{NAME}\t%{ARCH}\t%{VERSION}\t%{RELEASE}\n' "$PACKAGE_FILE"
            )
            [[ "$pkg_name" == mission-center && "$pkg_arch" == aarch64 ]] || \
                die "RPM 包名或架构无效（期望 mission-center/aarch64）。" \
                    "Invalid RPM package name or architecture (expected mission-center/aarch64)."
            pkg_ver="${pkg_ver}-${pkg_rel}"
            ;;
        arch)
            pkg_info="$(LC_ALL=C pacman -Qip "$PACKAGE_FILE")"
            pkg_name="$(sed -n 's/^[[:space:]]*Name[[:space:]]*:[[:space:]]*//p' <<< "$pkg_info")"
            pkg_arch="$(sed -n 's/^[[:space:]]*Architecture[[:space:]]*:[[:space:]]*//p' <<< "$pkg_info")"
            pkg_ver="$(sed -n 's/^[[:space:]]*Version[[:space:]]*:[[:space:]]*//p' <<< "$pkg_info")"
            [[ "$pkg_name" == mission-center && "$pkg_arch" == aarch64 ]] || \
                die "Arch 包名或架构无效（期望 mission-center/aarch64）。" \
                    "Invalid Arch package name or architecture (expected mission-center/aarch64)."
            ;;
    esac
    [[ "$pkg_ver" =~ ^[0-9A-Za-z][0-9A-Za-z.+:~_-]{0,63}$ ]] || \
        die "软件包版本号格式无效：$pkg_ver。" "Invalid package version format: $pkg_ver."
    PACKAGE_VERSION="$pkg_ver"
}

download_package() {
    ds_operation_phase download
    local base manifest attempt

    WORK_DIR="$(mktemp -d -t mission-center.XXXXXXXX)"
    base="$(release_download_base)"
    manifest="$WORK_DIR/$MANIFEST_NAME"

    for attempt in 1 2 3; do
        log "正在从 $(download_source_name "$DOWNLOAD_SOURCE") 下载 Release 清单..." \
            "Downloading the Release manifest from $(download_source_name "$DOWNLOAD_SOURCE")..."
        if ! download_file "$base/$MANIFEST_NAME" "$manifest" || \
            { [[ "$DOWNLOAD_SOURCE" != 3 ]] && \
              { ! fetch_release_metadata || ! verify_github_asset "$manifest" "$MANIFEST_NAME" "$MAX_MANIFEST_BYTES"; }; }; then
            log "Release 正在更新或网络暂时失败，准备重试（$attempt/3）。" \
                "The Release is updating or the network failed; retrying ($attempt/3)."
            continue
        fi

        resolve_package_from_manifest "$manifest"
        PACKAGE_FILE="$WORK_DIR/$PACKAGE_NAME"
        PACKAGE_DIR="$WORK_DIR"
        log "正在下载 $TARGET_LABEL 原生软件包：$PACKAGE_NAME" \
            "Downloading native package for $TARGET_LABEL: $PACKAGE_NAME"
        if ! download_file "$base/$PACKAGE_NAME" "$PACKAGE_FILE" || \
            { [[ "$DOWNLOAD_SOURCE" == 3 ]] && ! verify_cnb_package "$PACKAGE_FILE"; } || \
            { [[ "$DOWNLOAD_SOURCE" != 3 ]] && \
              { ! fetch_release_metadata || ! verify_github_asset "$PACKAGE_FILE" "$PACKAGE_NAME" "$MAX_PACKAGE_BYTES"; }; }; then
            log "Release 正在更新或网络暂时失败，准备重试（$attempt/3）。" \
                "The Release is updating or the network failed; retrying ($attempt/3)."
            continue
        fi

        validate_package_file
        return
    done

    die "连续三次无法稳定获取 Release 软件包，请稍后重试。" \
        "Could not obtain a consistent Release package after three attempts; try again later."
}

install_package() {
    ds_operation_phase packages
    local installed_version pacman_conf

    case "$PACKAGE_KIND" in
        deb)
            ensure_apt_lists
            log "正在通过 APT 安装 Mission Center 并处理依赖..." \
                "Installing Mission Center through APT and resolving dependencies..."
            DEBIAN_FRONTEND=noninteractive apt-get install -y \
                --reinstall --no-install-recommends --allow-downgrades "$PACKAGE_FILE"
            ;;
        rpm)
            installed_version="$(rpm -q --queryformat '%{VERSION}-%{RELEASE}' mission-center 2>/dev/null || true)"
            log "正在通过 DNF 安装 Mission Center 并处理依赖..." \
                "Installing Mission Center through DNF and resolving dependencies..."
            if [[ "$installed_version" == "$PACKAGE_VERSION" ]]; then
                dnf --nogpgcheck reinstall -y --setopt=install_weak_deps=False \
                    --exclude='systemd*' "$PACKAGE_FILE"
            else
                dnf --nogpgcheck install -y --setopt=install_weak_deps=False \
                    --exclude='systemd*' "$PACKAGE_FILE"
            fi
            ;;
        arch)
            ensure_pacman_sync_db
            log "正在通过 Pacman 安装 Mission Center..." \
                "Installing Mission Center through Pacman..."
            pacman_conf="$WORK_DIR/pacman.conf"
            [[ -r /etc/pacman.conf ]] || die "无法读取 /etc/pacman.conf。" "Cannot read /etc/pacman.conf."
            cp /etc/pacman.conf "$pacman_conf"
            if grep -Eq '^[[:space:]]*#?[[:space:]]*LocalFileSigLevel[[:space:]]*=' "$pacman_conf"; then
                sed -i -E 's/^[[:space:]]*#?[[:space:]]*LocalFileSigLevel[[:space:]]*=.*/LocalFileSigLevel = Optional/' "$pacman_conf"
            elif grep -qE '^\[options\][[:space:]]*$' "$pacman_conf"; then
                sed -i '/^\[options\][[:space:]]*$/a LocalFileSigLevel = Optional' "$pacman_conf"
            else
                die "pacman.conf 缺少 [options] 段。" "pacman.conf has no [options] section."
            fi
            if ! pacman --config "$pacman_conf" -U --noconfirm \
                --ignore systemd,systemd-libs,systemd-sysvcompat "$PACKAGE_FILE"; then
                die "Arch 软件包安装失败。" "Arch package installation failed."
            fi
            ;;
    esac
}

is_mission_center_installed() {
    if [[ -x /usr/bin/missioncenter || -f "$COMPONENT_STATE_DIR/mission-center.version" ]]; then
        return 0
    fi
    case "$PACKAGE_KIND" in
        deb)
            command -v dpkg-query >/dev/null 2>&1 && \
                dpkg-query -W -f='${db:Status-Abbrev}\n' mission-center 2>/dev/null | grep -qE '^.i $'
            ;;
        rpm)
            command -v rpm >/dev/null 2>&1 && rpm -q mission-center >/dev/null 2>&1
            ;;
        arch)
            command -v pacman >/dev/null 2>&1 && pacman -Q mission-center >/dev/null 2>&1
            ;;
        *)
            return 1
            ;;
    esac
}

resolve_target_user() {
    local candidate="" passwd_entry=""

    if [[ -z "$TARGET_USER" && -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]]; then
        TARGET_USER="$SUDO_USER"
    fi

    if [[ -z "$TARGET_USER" ]]; then
        candidate="$(logname 2>/dev/null || true)"
        if [[ -n "$candidate" && "$candidate" != "root" ]]; then
            TARGET_USER="$candidate"
        fi
    fi

    if [[ -z "$TARGET_USER" ]]; then
        TARGET_USER="$(awk -F: '$3 >= 1000 && $3 < 65534 && $7 !~ /(nologin|false)$/ { print $1; exit }' /etc/passwd)"
    fi

    if [[ -z "$TARGET_USER" ]]; then
        return 1
    fi

    if [[ ! "$TARGET_USER" =~ ^[A-Za-z_][A-Za-z0-9_.-]*\$?$ ]]; then
        if [[ "$TARGET_USER_EXPLICIT" == true ]]; then
            die "用户名格式无效：$TARGET_USER。" "Invalid username: $TARGET_USER."
        fi
        return 1
    fi

    if ! passwd_entry="$(getent passwd "$TARGET_USER" 2>/dev/null)"; then
        if [[ "$TARGET_USER_EXPLICIT" == true ]]; then
            die "用户不存在：$TARGET_USER。" "User does not exist: $TARGET_USER."
        fi
        return 1
    fi

    TARGET_GROUP="$(id -gn "$TARGET_USER" 2>/dev/null || true)"
    TARGET_HOME="$(cut -d: -f6 <<< "$passwd_entry")"
    if [[ -z "$TARGET_GROUP" || -z "$TARGET_HOME" || ! -d "$TARGET_HOME" ]]; then
        if [[ "$TARGET_USER_EXPLICIT" == true ]]; then
            die "用户主目录不存在：${TARGET_HOME:-未知}。" \
                "User home directory does not exist: ${TARGET_HOME:-unknown}."
        fi
        return 1
    fi
    return 0
}

resolve_target_desktop_dir() {
    local user_dirs_file="$TARGET_HOME/.config/user-dirs.dirs"
    local configured_dir="" resolved_dir=""

    if [[ -r "$user_dirs_file" ]]; then
        configured_dir="$(sed -n 's/^[[:space:]]*XDG_DESKTOP_DIR="\([^"]*\)".*/\1/p' "$user_dirs_file" | tail -n 1)"
        if [[ -n "$configured_dir" ]]; then
            resolved_dir="${configured_dir/\$HOME/$TARGET_HOME}"
            resolved_dir="${resolved_dir%/}"
            if [[ "$resolved_dir" == "$TARGET_HOME/"* && "$resolved_dir" != *..* ]]; then
                printf '%s\n' "$resolved_dir"
                return 0
            fi
        fi
    fi

    if [[ -d "$TARGET_HOME/Desktop" ]]; then
        printf '%s\n' "$TARGET_HOME/Desktop"
    elif [[ -d "$TARGET_HOME/桌面" ]]; then
        printf '%s\n' "$TARGET_HOME/桌面"
    else
        printf '%s\n' "$TARGET_HOME/Desktop"
    fi
}

install_desktop_shortcut() {
    local desktop_dir desktop_shortcut

    [[ "$FIRST_INSTALL" == true ]] || return 0

    if [[ ! -f "$DESKTOP_ENTRY_SOURCE" ]]; then
        log "未找到应用桌面入口 ${DESKTOP_ENTRY_SOURCE}，跳过创建桌面快捷方式。" \
            "Application desktop entry ${DESKTOP_ENTRY_SOURCE} not found; skipping desktop shortcut."
        return 0
    fi

    if ! resolve_target_user; then
        log "未检测到桌面普通用户，跳过创建桌面快捷方式。" \
            "No desktop user detected; skipping desktop shortcut."
        return 0
    fi

    desktop_dir="$(resolve_target_desktop_dir)"
    desktop_shortcut="${desktop_dir}/${DESKTOP_ENTRY_NAME}"

    install -d -m 0755 -o "$TARGET_USER" -g "$TARGET_GROUP" "$desktop_dir"
    if [[ -L "$desktop_shortcut" ]]; then
        rm -f -- "$desktop_shortcut"
    fi
    install -m 0755 -o "$TARGET_USER" -g "$TARGET_GROUP" \
        "$DESKTOP_ENTRY_SOURCE" "$desktop_shortcut"

    log "首次安装已为用户 ${TARGET_USER} 创建桌面快捷方式：${desktop_shortcut}" \
        "Created first-install desktop shortcut for ${TARGET_USER}: ${desktop_shortcut}"
}

remove_desktop_shortcut() {
    local desktop_dir candidate

    resolve_target_user || return 0
    desktop_dir="$(resolve_target_desktop_dir)"

    for candidate in \
        "${desktop_dir}/${DESKTOP_ENTRY_NAME}" \
        "${TARGET_HOME}/Desktop/${DESKTOP_ENTRY_NAME}" \
        "${TARGET_HOME}/桌面/${DESKTOP_ENTRY_NAME}"; do
        if [[ -e "$candidate" || -L "$candidate" ]]; then
            rm -f -- "$candidate"
        fi
    done
}

record_component_version() {
    ds_operation_phase verify
    local version="$1" state_file="$COMPONENT_STATE_DIR/mission-center.version" temporary_file
    [[ "$version" =~ ^[0-9A-Za-z][0-9A-Za-z.+:~_-]{0,63}$ ]] || return 0
    if ! mkdir -p -- "$COMPONENT_STATE_DIR"; then
        log "无法记录已安装的 Mission Center 版本。" \
            "Could not record the installed Mission Center version."
        return 0
    fi
    temporary_file="$(mktemp "$state_file.tmp.XXXXXXXX")" || return 0
    if printf '%s\n' "$version" > "$temporary_file" && \
        chmod 0644 "$temporary_file" && mv -f -- "$temporary_file" "$state_file"; then
        ds_operation_record_packages mission-center "$COMPONENT_STATE_DIR" || \
            printf 'Could not record native package identity; status will remain conservative.\n' >&2
        return 0
    fi
    rm -f -- "$temporary_file" || true
}

uninstall_mission_center() {
    ds_operation_phase uninstall
    case "$PACKAGE_KIND" in
        deb)
            command -v dpkg-query >/dev/null 2>&1 || die "缺少命令：dpkg-query。" "Missing command: dpkg-query."
            command -v apt-get >/dev/null 2>&1 || die "缺少命令：apt-get。" "Missing command: apt-get."
            if dpkg-query -W -f='${db:Status-Abbrev}\n' mission-center 2>/dev/null | grep -qE '^.i $'; then
                DEBIAN_FRONTEND=noninteractive apt-get remove -y --allow-change-held-packages mission-center
            fi
            ;;
        rpm)
            command -v rpm >/dev/null 2>&1 || die "缺少命令：rpm。" "Missing command: rpm."
            command -v dnf >/dev/null 2>&1 || die "缺少命令：dnf。" "Missing command: dnf."
            if rpm -q mission-center >/dev/null 2>&1; then
                dnf remove -y mission-center
            fi
            ;;
        arch)
            command -v pacman >/dev/null 2>&1 || die "缺少命令：pacman。" "Missing command: pacman."
            if pacman -Q mission-center >/dev/null 2>&1; then
                pacman -R --noconfirm mission-center
            fi
            ;;
    esac
    rm -f -- "$COMPONENT_STATE_DIR/mission-center.version" "$COMPONENT_STATE_DIR/mission-center.packages.tsv"
    remove_desktop_shortcut
    log "Mission Center 已卸载。" "Mission Center was uninstalled."
}

main() {
    detect_language
    parse_arguments "$@"
    validate_release_settings
    detect_target
    require_root "$@"
    if [[ "$TARGET_USER_EXPLICIT" == true ]]; then
        resolve_target_user
    fi
    ds_operation_begin mission-center
    ds_operation_snapshot_installer_config
    if [[ "$UNINSTALL" == true ]]; then
        uninstall_mission_center
        return
    fi
    if is_mission_center_installed; then
        FIRST_INSTALL=false
    else
        FIRST_INSTALL=true
    fi
    protect_system_packages
    select_download_source
    bootstrap_dependencies
    log "下载源：$(download_source_name "$DOWNLOAD_SOURCE")" \
        "Download source: $(download_source_name "$DOWNLOAD_SOURCE")"
    download_package
    install_package

    if [[ ! -x /usr/bin/missioncenter || ! -x /usr/bin/missioncenter-magpie ]]; then
        die "安装事务完成，但找不到 missioncenter 可执行文件。" \
            "The package transaction completed, but missioncenter binaries were not found."
    fi
    install_desktop_shortcut
    record_component_version "$PACKAGE_VERSION"
    log "Mission Center 安装完成（$PACKAGE_VERSION）。可从应用菜单、桌面快捷方式启动或运行 missioncenter。" \
        "Mission Center installation complete ($PACKAGE_VERSION). Launch from the application menu or desktop shortcut, or run missioncenter."
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
