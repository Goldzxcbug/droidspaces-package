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
if [[ -n "${DROIDSPACES_GPU_LIB_DIR:-}" && -f "$DROIDSPACES_GPU_LIB_DIR/gpu-common.sh" ]]; then
    # shellcheck source=lib/gpu-common.sh
    source "$DROIDSPACES_GPU_LIB_DIR/gpu-common.sh"
elif [[ -n "${DS_OPERATION_LIB_DIR:-}" && -f "$DS_OPERATION_LIB_DIR/gpu-common.sh" ]]; then
    # shellcheck source=lib/gpu-common.sh
    source "$DS_OPERATION_LIB_DIR/gpu-common.sh"
elif [[ -f /usr/local/lib/droidspaces/tui/gpu-common.sh ]]; then
    # shellcheck source=lib/gpu-common.sh
    source /usr/local/lib/droidspaces/tui/gpu-common.sh
fi

# Mesa 源仓库：https://github.com/lfdevs/mesa-for-android-container
# 媒体解码源仓库：https://github.com/Goldzxcbug/droidspaces-media-decode
# 分发地址：https://github.com/Goldzxcbug/droidspaces-package/releases/tag/mesa-for-android-container
# 安装面向 Android 容器的 ARM64 Mesa 构建。
# 同时安装 droidspaces-media-decode 发布的视频编解码 VA-API 驱动。
# 根据 /etc/os-release 选择 Mesa 归档格式和包管理器。
readonly RELEASE_REPOSITORY="Goldzxcbug/droidspaces-package"
readonly CNB_RELEASE_REPOSITORY="goldzxcbug/droidspaces-package"
readonly DISTRIBUTION_TAG="mesa-for-android-container"
readonly DISTRIBUTION_MANIFEST_NAME="mesa-distribution-manifest"
readonly VERSIONS_MANIFEST_NAME="mesa-versions-manifest"
readonly MEDIA_DRIVER_NAME="msm_drm_drv_video.so"
readonly MEDIA_CHECKSUMS_NAME="SHA256SUMS"
readonly SOURCE_PROBE_TIMEOUT_SECONDS=2
readonly GITHUB_RELEASE_URL="https://github.com"
readonly GH_PROXY_RELEASE_URL="https://gh-proxy.com/https://github.com"
readonly CNB_RELEASE_URL="https://cnb.cool"
readonly APT_HOLD_PREFERENCES="/etc/apt/preferences.d/hold-anland-package"
readonly DNF_CONFIG="/etc/dnf/dnf.conf"
readonly DNF_MANAGED_BEGIN="# BEGIN install-mesa package holds"
readonly DNF_MANAGED_END="# END install-mesa package holds"
readonly PACMAN_CONFIG="/etc/pacman.conf"
readonly PACMAN_MANAGED_BEGIN="# BEGIN install-mesa package holds"
readonly PACMAN_MANAGED_END="# END install-mesa package holds"
readonly SYSTEMD257_STATE="/etc/droidspaces-systemd257"
readonly COMPONENT_STATE_DIR="${DROIDSPACES_COMPONENT_STATE_DIR:-/var/lib/droidspaces-tui/components}"
readonly MAX_ARCHIVE_BYTES=$((512 * 1024 * 1024))
readonly MAX_EXTRACTED_BYTES=$((2 * 1024 * 1024 * 1024))
readonly MAX_MEDIA_DRIVER_BYTES=$((16 * 1024 * 1024))
readonly MAX_MANIFEST_BYTES=$((1024 * 1024))
readonly MAX_CHECKSUMS_BYTES=$((1024 * 1024))

UI_LANG="en"
TARGET=""
PACKAGE_MANAGER=""
ASSET_PATTERN=""
ARCHIVE_KIND=""
WORK_DIR=""
ARCHIVE_FILE=""
ARCHIVE_NAME=""
RELEASE_TAG=""
DOWNLOAD_URL=""
DOWNLOAD_SOURCE=""
SKIP_SOURCE_PROBE=false
MESA_MANIFEST_FILE=""
AUTHORITATIVE_MANIFEST_FILE=""
OFFICIAL_DOWNLOAD_URL=""
EXPECTED_ARCHIVE_SIZE=""
EXPECTED_ARCHIVE_SHA256=""
MEDIA_RELEASE_TAG=""
MEDIA_DRIVER_DOWNLOAD_URL=""
MEDIA_DRIVER_RELEASE_DIGEST=""
MEDIA_DRIVER_RELEASE_SIZE=""
MEDIA_CHECKSUMS_DOWNLOAD_URL=""
MEDIA_CHECKSUMS_RELEASE_DIGEST=""
MEDIA_CHECKSUMS_RELEASE_SIZE=""
MEDIA_DRIVER_FILE=""
MEDIA_CHECKSUMS_FILE=""
MEDIA_DRIVER_TEMP_FILE=""
MEDIA_DRIVER_INSTALL_DIR=""
MEDIA_DRIVER_INSTALL_PATH=""
MEDIA_PRESERVED_FILE=""
MEDIA_PRESERVED_DIR=""
MEDIA_RESTORE_PENDING=false
MESA_PACKAGE_NAMES=()
UNINSTALL=false
INSTALL_SCOPE="all"
CHOOSE_VERSION=false
MALI_ACTION=""
MALI_PROVIDER=""
MALI_ARCHIVE=""
MALI_DEBS=()
MALI_ORDERED_DEBS=()
MALI_SOURCE_SHA256=""
MALI_DEB_SOURCE_VERSION=""
MALI_DRIVER_VERSION=""
MALI_SOURCE_REPO=""
MALI_SOURCE_REF=""
MALI_DISTRO=""
MALI_ARCH=""
MALI_ALLOW_UNVERIFIED_ELF=false
MALI_FORCE_UNINSTALL=false
MALI_STAGING_DIR=""
MALI_BACKUP_PREFIX=""
MALI_FINAL_PREFIX=""
MALI_ROLLBACK_MANIFEST=""
MALI_RESOLVED_DRIRC=""
DETECTED_DISTRO="debian13"
ADRENO_MEDIA_DOWNLOADED=false
LEGACY_COMPAT_ROLLBACK_ACTIVE=false
LEGACY_COMPAT_ROLLBACK_DIR=""
LEGACY_COMPAT_UNINSTALL_ACTIVE=false
LEGACY_COMPAT_UNINSTALL_DIR=""
LEGACY_COMPAT_VERSION=""
LEGACY_COMPAT_DEPS=""
LEGACY_COMPAT_DEB=""
readonly MALI_DISTRIBUTION_TAG="mesa-for-android-container"
readonly MALI_DISTRIBUTION_MANIFEST_NAME="mali-kbase-distribution-manifest"

# Optional rooted target used by offline tests and isolated image tooling.
# Production defaults to "/" and preserves every absolute path unchanged.
system_root() {
    local root="${DROIDSPACES_SYSTEM_ROOT:-/}"
    [[ "$root" == /* && "$root" != *$'\n'* && "$root" != *$'\r'* && "$root" != *'..'* ]] || \
        die "无效的 DROIDSPACES_SYSTEM_ROOT：$root" "Invalid DROIDSPACES_SYSTEM_ROOT: $root"
    root="${root%/}"
    printf '%s' "$root"
}

rooted_path() {
    printf '%s%s' "$(system_root)" "$1"
}

run_as_system_root_allowed() {
    (( EUID == 0 )) && return 0
    local root
    root="$(system_root)"
    [[ -n "$root" ]]
}

get_install_mode() {
    if declare -F gpu_install_mode >/dev/null 2>&1; then
        gpu_install_mode
        return $?
    fi
    local file content
    file="${DROIDSPACES_GPU_INSTALL_MODE_FILE:-/etc/droidspaces/gpu-install-mode}"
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

ensure_work_dir() {
    if [[ -z "${WORK_DIR:-}" ]]; then
        WORK_DIR="$(mktemp -d -t install-mesa.XXXXXXXX)" || die \
            "无法创建临时目录。" "Unable to create a temporary directory."
        chmod 0700 "$WORK_DIR" || die \
            "无法保护临时目录。" "Unable to secure the temporary directory."
    fi
}

detect_language() {
    local locale_name="${LC_ALL:-${LC_MESSAGES:-${LANG:-C}}}"
    locale_name="${locale_name,,}"
    if [[ "$locale_name" == zh* ]]; then
        UI_LANG="zh"
    fi
}

msg() {
    if [[ "$UI_LANG" == "zh" ]]; then
        printf '%s' "$1"
    else
        printf '%s' "$2"
    fi
}

log() {
    printf '[install-mesa] %s\n' "$(msg "$1" "$2")"
}

record_component_version() {
    ds_operation_phase verify
    local version="$1" state_file="$COMPONENT_STATE_DIR/mesa.version" temporary_file
    [[ "$version" =~ ^[0-9A-Za-z][0-9A-Za-z.+:~_-]{0,63}$ ]] || return 0
    if ! mkdir -p -- "$COMPONENT_STATE_DIR"; then
        log "无法记录已安装的 Mesa 版本。" "Could not record the installed Mesa version."
        return 0
    fi
    temporary_file="$(mktemp "$state_file.tmp.XXXXXXXX")" || {
        log "无法记录已安装的 Mesa 版本。" "Could not record the installed Mesa version."
        return 0
    }
    if printf '%s\n' "$version" > "$temporary_file" && \
        chmod 0644 "$temporary_file" && mv -f -- "$temporary_file" "$state_file"; then
        ds_operation_record_packages mesa "$COMPONENT_STATE_DIR" || \
            printf 'Could not record native package identity; status will remain conservative.\n' >&2
        return 0
    fi
    rm -f -- "$temporary_file" || true
    log "无法记录已安装的 Mesa 版本。" "Could not record the installed Mesa version."
    return 0
}

record_video_version() {
    ds_operation_phase verify
    local version="$MEDIA_RELEASE_TAG" digest state_file="$COMPONENT_STATE_DIR/video.version" temporary_file
    digest="$(sha256sum "$MEDIA_DRIVER_INSTALL_PATH" 2>/dev/null)" || {
        log '无法记录视频驱动版本。' 'Could not record the video driver version.'
        return 0
    }
    digest="${digest%% *}"
    [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || return 0
    # Older distribution manifests lack media_tag. Identify their actual
    # driver bytes instead of reporting the rolling Mesa release as a version.
    if [[ "$version" == "$DISTRIBUTION_TAG" || ! "$version" =~ ^[0-9A-Za-z][0-9A-Za-z.+:~_-]{0,63}$ ]]; then
        version="sha256-${digest:0:12}"
    fi
    if ! mkdir -p -- "$COMPONENT_STATE_DIR" || \
        ! temporary_file="$(mktemp "$state_file.tmp.XXXXXXXX")"; then
        log '无法记录视频驱动版本。' 'Could not record the video driver version.'
        return 0
    fi
    if printf '%s\nsha256=%s\n' "$version" "$digest" > "$temporary_file" && \
        chmod 0644 "$temporary_file" && mv -f -- "$temporary_file" "$state_file"; then
        return 0
    fi
    rm -f -- "$temporary_file" || true
    log '无法记录视频驱动版本。' 'Could not record the video driver version.'
    return 0
}

video_restart_notice() {
    log '请重新启动正在使用视频驱动的应用，使变更生效。' \
        'Restart applications using the video driver for this change to take effect.'
}

mesa_archive_version() {
    local archive_name="${1:-$ARCHIVE_NAME}"
    local version="$archive_name"
    case "$version" in
        Adreno-lfdevs_*) version="${version#Adreno-lfdevs_}" ;;
        mesa-for-android-container_*) version="${version#mesa-for-android-container_}" ;;
        *) return 1 ;;
    esac
    case "$version" in
        *_archlinux_arm64.tar) version="${version%_archlinux_arm64.tar}" ;;
        *_debian12_arm64.tar.gz) version="${version%_debian12_arm64.tar.gz}" ;;
        *_debian13_arm64.tar.gz) version="${version%_debian13_arm64.tar.gz}" ;;
        *_ubuntu24.04_arm64.tar.gz) version="${version%_ubuntu24.04_arm64.tar.gz}" ;;
        *_ubuntu25.10_arm64.tar.gz) version="${version%_ubuntu25.10_arm64.tar.gz}" ;;
        *_ubuntu26.04_arm64.tar.gz) version="${version%_ubuntu26.04_arm64.tar.gz}" ;;
        *_fedora43_arm64.tar.gz) version="${version%_fedora43_arm64.tar.gz}" ;;
        *_fedora44_arm64.tar.gz) version="${version%_fedora44_arm64.tar.gz}" ;;
        *_fedora45_arm64.tar.gz) version="${version%_fedora45_arm64.tar.gz}" ;;
        *_debian_bookworm_arm64.tar.gz) version="${version%_debian_bookworm_arm64.tar.gz}" ;;
        *_debian_trixie_arm64.tar.gz) version="${version%_debian_trixie_arm64.tar.gz}" ;;
        *_ubuntu_noble_arm64.tar.gz) version="${version%_ubuntu_noble_arm64.tar.gz}" ;;
        *_ubuntu_questing_arm64.tar.gz) version="${version%_ubuntu_questing_arm64.tar.gz}" ;;
        *_ubuntu_resolute_arm64.tar.gz) version="${version%_ubuntu_resolute_arm64.tar.gz}" ;;
        *_fedora_43_arm64.tar.gz) version="${version%_fedora_43_arm64.tar.gz}" ;;
        *_fedora_44_arm64.tar.gz) version="${version%_fedora_44_arm64.tar.gz}" ;;
        *_fedora_45_arm64.tar.gz) version="${version%_fedora_45_arm64.tar.gz}" ;;
        *) return 1 ;;
    esac
    [[ -n "$version" ]] || return 1
    printf '%s' "$version"
}

die() {
    printf '[install-mesa] %s: %s\n' \
        "$(msg '错误' 'Error')" "$(msg "$1" "$2")" >&2
    exit 1
}

usage() {
    cat <<EOF
$(msg '用法' 'Usage'): $0

  -1, --1       $(msg '使用 GitHub 并跳过测速。' 'Use GitHub and skip latency checks.')
  -2, --2       $(msg '使用 gh-proxy.com 并跳过测速。' 'Use gh-proxy.com and skip latency checks.')
  -3, --3       $(msg '使用 CNB 国内镜像并跳过测速。' 'Use the CNB mirror and skip latency checks.')
  --uninstall   $(msg '卸载自定义驱动并恢复发行版 Mesa' 'Uninstall custom drivers and restore distribution Mesa')
  --choose-version  $(msg '交互选择 Mesa 版本' 'Choose a Mesa version interactively')
  --mesa-only   $(msg '只操作 Mesa 驱动' 'Operate on Mesa only')
  --media-only  $(msg '只操作最新媒体解码驱动' 'Operate on the latest media decode driver only')
  --install-mali <mali-lfdevs|mali-alhkxsj>
                $(msg '安装隔离前缀 Mali Kbase 驱动' 'Install Mali Kbase driver into an isolated prefix')
  --uninstall-mali <mali-lfdevs|mali-alhkxsj>
                $(msg '卸载隔离前缀 Mali Kbase 驱动' 'Uninstall isolated Mali Kbase driver')
  --install-adreno
                $(msg '安装隔离前缀高通 Adreno (KGSL/Turnip/Zink) 驱动（通用镜像）' 'Install isolated Adreno (KGSL/Turnip/Zink) driver for universal images')
  --uninstall-adreno
                $(msg '卸载隔离前缀高通 Adreno 驱动（通用镜像）' 'Uninstall isolated Adreno driver from universal images')
  --install-turnip-icd-compat
                $(msg '为旧版覆盖安装镜像安装受 dpkg 管理的 droidspaces-turnip-icd 兼容包（Provides: vulkan-icd）' 'Install the dpkg-managed droidspaces-turnip-icd compatibility package for legacy overlay images')
  --uninstall-turnip-icd-compat
                $(msg '安全卸载 droidspaces-turnip-icd 兼容包（存在依赖应用时拒绝）' 'Safely uninstall droidspaces-turnip-icd (refuses if installed apps depend on it)')
  --force       $(msg '强制卸载当前激活的 Mali 驱动（无可用替代驱动时清理状态）' 'Force uninstall even if active with no fallback driver')
  --archive <tar.gz>
                $(msg '使用本地离线 tar.gz 安装 Mali 驱动' 'Install Mali driver from an offline tar.gz archive')
  --debs <vk.deb> [gl.deb]
                $(msg '使用本地离线 .deb 包安装 Mali 驱动' 'Install Mali driver from offline .deb packages')
  --driver-version <ver>
                $(msg '指定 Mali 驱动版本号' 'Override Mali driver version metadata')
  --source-repo <repo>
                $(msg '指定源码仓库元数据' 'Specify source repository metadata')
  --source-ref <ref>
                $(msg '指定源码分支/提交/标签元数据' 'Specify source ref metadata')
  --distro <distro>
                $(msg '指定发行版元数据' 'Specify distribution metadata')
  --arch <arch>
                $(msg '指定目标架构元数据 (arm64/aarch64)' 'Specify target architecture metadata (arm64/aarch64)')
  --allow-unverified-elf
                $(msg '允许跳过宿主 ldd 验证并标记为 unverified（仍严格校验 AArch64 架构与符号）' 'Skip host ldd runtime check and mark unverified (still enforces AArch64 ELF & symbols)')
  --register-adreno-manifest
                $(msg '注册系统 Adreno/KGSL Mesa 驱动清单' 'Register system Adreno/KGSL Mesa driver manifest')
  --register-software-manifest
                $(msg '注册系统软件渲染 (llvmpipe/lavapipe) 清单' 'Register system software renderer manifest')
  -h, --help    $(msg '显示此帮助。' 'Show this help.')

$(msg '未指定下载源时，将测试三个源并提示选择。' 'Without a source option, all three sources are probed before prompting.')
EOF
}

set_download_source_argument() {
    local source="$1"

    if [[ -n "$DOWNLOAD_SOURCE" && "$DOWNLOAD_SOURCE" != "$source" ]]; then
        die "不能同时指定多个下载源。" "Conflicting download-source options were provided."
    fi
    DOWNLOAD_SOURCE="$source"
    SKIP_SOURCE_PROBE=true
}

parse_arguments() {
    while (($# > 0)); do
        case "$1" in
            -1|--1)
                set_download_source_argument "1"
                shift
                ;;
            -2|--2)
                set_download_source_argument "2"
                shift
                ;;
            -3|--3)
                set_download_source_argument "3"
                shift
                ;;
            --uninstall)
                UNINSTALL=true
                shift
                ;;
            --choose-version)
                CHOOSE_VERSION=true
                shift
                ;;
            --mesa-only)
                [[ "$INSTALL_SCOPE" != media ]] || die '不能同时选择两种单独安装模式。' 'Conflicting component modes.'
                INSTALL_SCOPE=mesa
                shift
                ;;
            --media-only)
                [[ "$INSTALL_SCOPE" != mesa ]] || die '不能同时选择两种单独安装模式。' 'Conflicting component modes.'
                INSTALL_SCOPE=media
                shift
                ;;
            --install-mali)
                (($# >= 2)) && [[ -n "$2" ]] || die '--install-mali 需要提供方参数。' '--install-mali requires a provider.'
                [[ -z "$MALI_ACTION" ]] || die '冲突的 Mali 操作参数。' 'Conflicting Mali action options.'
                MALI_ACTION=install
                MALI_PROVIDER="$2"
                shift 2
                ;;
            --install-adreno)
                [[ -z "$MALI_ACTION" ]] || die '冲突的驱动操作参数。' 'Conflicting driver action options.'
                MALI_ACTION=install
                MALI_PROVIDER=adreno
                shift
                ;;
            --uninstall-adreno)
                [[ -z "$MALI_ACTION" ]] || die '冲突的驱动操作参数。' 'Conflicting driver action options.'
                MALI_ACTION=uninstall
                MALI_PROVIDER=adreno
                shift
                ;;
            --install-turnip-icd-compat)
                [[ -z "$MALI_ACTION" ]] || die '冲突的驱动操作参数。' 'Conflicting driver action options.'
                MALI_ACTION=install-turnip-icd-compat
                shift
                ;;
            --uninstall-turnip-icd-compat)
                [[ -z "$MALI_ACTION" ]] || die '冲突的驱动操作参数。' 'Conflicting driver action options.'
                MALI_ACTION=uninstall-turnip-icd-compat
                shift
                ;;
            --uninstall-mali)
                (($# >= 2)) && [[ -n "$2" ]] || die '--uninstall-mali 需要提供方参数。' '--uninstall-mali requires a provider.'
                [[ -z "$MALI_ACTION" ]] || die '冲突的 Mali 操作参数。' 'Conflicting Mali action options.'
                MALI_ACTION=uninstall
                MALI_PROVIDER="$2"
                shift 2
                ;;
            --register-adreno-manifest)
                [[ -z "$MALI_ACTION" ]] || die '冲突的操作参数。' 'Conflicting action options.'
                MALI_ACTION=register-adreno
                shift
                ;;
            --register-software-manifest)
                [[ -z "$MALI_ACTION" ]] || die '冲突的操作参数。' 'Conflicting action options.'
                MALI_ACTION=register-software
                shift
                ;;
            --archive)
                (($# >= 2)) && [[ -n "$2" ]] || die '--archive 需要文件路径。' '--archive requires a file path.'
                MALI_ARCHIVE="$2"
                shift 2
                ;;
            --debs)
                (($# >= 2)) && [[ -n "$2" ]] || die '--debs 需要至少一个 .deb 文件。' '--debs requires at least one .deb path.'
                shift
                while (($# > 0)) && [[ "$1" != -* ]]; do
                    MALI_DEBS+=("$1")
                    shift
                done
                ;;
            --driver-version)
                (($# >= 2)) && [[ -n "$2" ]] || die '--driver-version 需要版本号。' '--driver-version requires a value.'
                MALI_DRIVER_VERSION="$2"
                shift 2
                ;;
            --source-repo)
                (($# >= 2)) && [[ -n "$2" ]] || die '--source-repo 需要仓库参数。' '--source-repo requires a value.'
                MALI_SOURCE_REPO="$2"
                shift 2
                ;;
            --source-ref)
                (($# >= 2)) && [[ -n "$2" ]] || die '--source-ref 需要引用参数。' '--source-ref requires a value.'
                MALI_SOURCE_REF="$2"
                shift 2
                ;;
            --distro)
                (($# >= 2)) && [[ -n "$2" ]] || die '--distro 需要发行版参数。' '--distro requires a value.'
                MALI_DISTRO="$2"
                shift 2
                ;;
            --arch)
                (($# >= 2)) && [[ -n "$2" ]] || die '--arch 需要架构参数。' '--arch requires a value.'
                MALI_ARCH="$2"
                shift 2
                ;;
            --allow-unverified-elf)
                MALI_ALLOW_UNVERIFIED_ELF=true
                shift
                ;;
            --force)
                MALI_FORCE_UNINSTALL=true
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                die "不支持的参数：${1}。可用参数为 -1/--1、-2/--2、-3/--3。" \
                    "Unsupported argument: ${1}. Valid arguments are -1/--1, -2/--2, and -3/--3."
                ;;
        esac
    done
}

uninstall_mesa_apt() {
    local package candidate backup=""
    local -a packages=(libegl-mesa0 libgbm1 libgl1-mesa-dri libglx-mesa0 mesa-libgallium mesa-vulkan-drivers)
    local -a package_specs=()
    command -v apt-cache >/dev/null 2>&1 || die "未找到 apt-cache。" "apt-cache was not found."
    command -v apt-get >/dev/null 2>&1 || die "未找到 apt-get。" "apt-get was not found."
    if [[ -e "$APT_HOLD_PREFERENCES" ]]; then
        [[ -f "$APT_HOLD_PREFERENCES" && ! -L "$APT_HOLD_PREFERENCES" ]] || \
            die "Mesa 锁定配置路径异常。" "The Mesa hold configuration path is invalid."
        grep -Fqx '# /etc/apt/preferences.d/hold-anland-package' "$APT_HOLD_PREFERENCES" && \
            grep -Fqx 'Pin-Priority: -1' "$APT_HOLD_PREFERENCES" || \
            die "Mesa 锁定配置已被修改，拒绝自动删除。" \
                "The Mesa hold configuration was modified; refusing to remove it automatically."
        backup="$(mktemp -t install-mesa-apt-hold.XXXXXXXX)"
        cp -p -- "$APT_HOLD_PREFERENCES" "$backup"
        rm -f -- "$APT_HOLD_PREFERENCES"
    fi
    for package in "${packages[@]}"; do
        candidate="$(apt-cache madison "$package" | awk -F '|' 'NR == 1 {
            value = $2
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
            print value
        }')"
        if [[ -z "$candidate" ]]; then
            [[ -z "$backup" ]] || install -m 0644 "$backup" "$APT_HOLD_PREFERENCES"
            rm -f -- "$backup"
            die "找不到 $package 的官方候选版本。" "No distribution candidate was found for $package."
        fi
        package_specs+=("$package=$candidate")
    done
    if ! apt-get install -y --reinstall --allow-downgrades "${package_specs[@]}"; then
        [[ -z "$backup" ]] || install -m 0644 "$backup" "$APT_HOLD_PREFERENCES"
        rm -f -- "$backup"
        die "恢复发行版 Mesa 失败。" "Failed to restore distribution Mesa packages."
    fi
    rm -f -- "$backup"
}

uninstall_mesa_dnf() {
    local backup stripped package
    local -a packages=()
    command -v dnf >/dev/null 2>&1 || die "未找到 dnf。" "dnf was not found."
    command -v rpm >/dev/null 2>&1 || die "未找到 rpm。" "rpm was not found."
    [[ -f "$DNF_CONFIG" ]] || die "找不到 DNF 配置。" "The DNF configuration was not found."
    mapfile -t packages < <(rpm -qa --queryformat '%{NAME}\n' | awk '/^mesa/ { print }' | sort -u)
    ((${#packages[@]} > 0)) || die "没有找到已安装的 Mesa 包。" "No installed Mesa packages were found."
    backup="$(mktemp -t install-mesa-uninstall.XXXXXXXX)"
    stripped="$(mktemp -t install-mesa-uninstall.XXXXXXXX)"
    cp -p -- "$DNF_CONFIG" "$backup"
    WORK_DIR="$(mktemp -d -t install-mesa-uninstall.XXXXXXXX)"
    if ! rewrite_without_managed_block \
        "$DNF_CONFIG" "$stripped" "$DNF_MANAGED_BEGIN" "$DNF_MANAGED_END" || \
        ! install -m 0644 "$stripped" "$DNF_CONFIG" || \
        ! dnf distro-sync -y --exclude='systemd*' "${packages[@]}"; then
        install -m 0644 "$backup" "$DNF_CONFIG" || true
        rm -f -- "$backup" "$stripped"
        die "恢复发行版 Mesa 失败。" "Failed to restore distribution Mesa packages."
    fi
    rm -f -- "$backup" "$stripped"
}

uninstall_mesa_pacman() {
    local backup stripped protected preserve_kde=false
    local -a packages=()
    command -v pacman >/dev/null 2>&1 || die "未找到 pacman。" "pacman was not found."
    [[ -f "$PACMAN_CONFIG" ]] || die "找不到 pacman.conf。" "pacman.conf was not found."
    mapfile -t packages < <(awk -v begin="$PACMAN_MANAGED_BEGIN" -v end="$PACMAN_MANAGED_END" '
        $0 == begin { inside = 1; next }
        $0 == end { inside = 0; next }
        inside && $1 == "IgnorePkg" {
            for (i = 3; i <= NF; i++) {
                if ($i !~ /^systemd(-libs|-sysvcompat)?$/ && \
                    $i != "kwin" && $i != "xorg-xwayland") print $i
            }
        }
    ' "$PACMAN_CONFIG" | sort -u)
    ((${#packages[@]} > 0)) || packages=(mesa)
    backup="$(mktemp -t install-mesa-uninstall.XXXXXXXX)"
    stripped="$(mktemp -t install-mesa-uninstall.XXXXXXXX)"
    protected="$(mktemp -t install-mesa-uninstall.XXXXXXXX)"
    cp -p -- "$PACMAN_CONFIG" "$backup"
    WORK_DIR="$(mktemp -d -t install-mesa-uninstall.XXXXXXXX)"
    if grep -Eq '^[[:space:]]*IgnorePkg[[:space:]]*=.*(^|[[:space:]])kwin([[:space:]]|$)' \
        "$PACMAN_CONFIG"; then
        preserve_kde=true
    fi
    if ! rewrite_without_managed_block \
        "$PACMAN_CONFIG" "$stripped" "$PACMAN_MANAGED_BEGIN" "$PACMAN_MANAGED_END"; then
        rm -f -- "$backup" "$stripped" "$protected"
        die "无法移除 Mesa 锁定配置。" "Failed to remove the Mesa hold configuration."
    fi
    if [[ "$preserve_kde" == true ]] && \
        ! grep -Eq '^[[:space:]]*IgnorePkg[[:space:]]*=.*(^|[[:space:]])kwin([[:space:]]|$)' "$stripped"; then
        awk '
            { print }
            /^\[options\][[:space:]]*$/ && !added {
                print "IgnorePkg = kwin xorg-xwayland"
                added = 1
            }
            END { if (!added) exit 1 }
        ' "$stripped" > "$protected" || {
            rm -f -- "$backup" "$stripped" "$protected"
            die "无法保留 Anland KDE 锁定。" "Failed to preserve the Anland KDE hold."
        }
    else
        cp -- "$stripped" "$protected"
    fi
    if ! install -m 0644 "$protected" "$PACMAN_CONFIG" || \
        ! pacman -S --noconfirm "${packages[@]}"; then
        install -m 0644 "$backup" "$PACMAN_CONFIG" || true
        rm -f -- "$backup" "$stripped" "$protected"
        die "恢复发行版 Mesa 失败。" "Failed to restore distribution Mesa packages."
    fi
    rm -f -- "$backup" "$stripped" "$protected"
}

uninstall_mesa() {
    ds_operation_phase uninstall
    case "$PACKAGE_MANAGER" in
        apt) uninstall_mesa_apt ;;
        dnf) uninstall_mesa_dnf ;;
        pacman) uninstall_mesa_pacman ;;
    esac
    rm -f -- "$COMPONENT_STATE_DIR/mesa.version" "$COMPONENT_STATE_DIR/mesa.packages.tsv"
    command -v ldconfig >/dev/null 2>&1 && ldconfig || true
    log "自定义 Mesa 已卸载，发行版 Mesa 已恢复。" "Custom Mesa was uninstalled and distribution Mesa was restored."
}

uninstall_media_driver() {
    ds_operation_phase uninstall
    rm -f -- "$MEDIA_DRIVER_INSTALL_PATH"
    rm -f -- "$COMPONENT_STATE_DIR/video.version" "$COMPONENT_STATE_DIR/video.packages.tsv"
    command -v ldconfig >/dev/null 2>&1 && ldconfig || true
    log '视频编解码驱动已移除。' 'Video codec driver removed.'
    video_restart_notice
}

preserve_media() {
    [[ -e "$MEDIA_DRIVER_INSTALL_PATH" || -L "$MEDIA_DRIVER_INSTALL_PATH" ]] || return 0
    [[ -f "$MEDIA_DRIVER_INSTALL_PATH" && ! -L "$MEDIA_DRIVER_INSTALL_PATH" ]] || \
        die '媒体驱动路径不是普通文件，无法安全保留。' 'Media driver path is not a regular file and cannot be safely preserved.'
    MEDIA_PRESERVED_DIR="$(mktemp -d -t mesa-preserve-media.XXXXXXXX)" || die '无法创建媒体驱动备份目录。' 'Could not create a media backup directory.'
    MEDIA_PRESERVED_FILE="$MEDIA_PRESERVED_DIR/driver"
    cp -p -- "$MEDIA_DRIVER_INSTALL_PATH" "$MEDIA_PRESERVED_FILE" || die '无法备份现有媒体驱动。' 'Could not back up the existing media driver.'
    MEDIA_RESTORE_PENDING=true
}

restore_preserved_media() {
    local staged
    [[ "$MEDIA_RESTORE_PENDING" == true ]] || return 0
    [[ -d "$MEDIA_DRIVER_INSTALL_DIR" ]] || \
        install -d -m 0755 "$MEDIA_DRIVER_INSTALL_DIR" || return 1
    staged="$(mktemp "${MEDIA_DRIVER_INSTALL_PATH}.restore.XXXXXXXX")" || return 1
    if ! cp -p -- "$MEDIA_PRESERVED_FILE" "$staged" || ! mv -f -- "$staged" "$MEDIA_DRIVER_INSTALL_PATH"; then
        rm -f -- "$staged"
        return 1
    fi
    MEDIA_RESTORE_PENDING=false
}

cleanup() {
    local restore_failed=false
    if declare -F legacy_compat_rollback_update >/dev/null 2>&1 && \
        [[ "${LEGACY_COMPAT_ROLLBACK_ACTIVE:-false}" == true ]]; then
        legacy_compat_rollback_update || true
    fi
    if declare -F legacy_compat_restore_after_uninstall >/dev/null 2>&1 && \
        [[ "${LEGACY_COMPAT_UNINSTALL_ACTIVE:-false}" == true ]]; then
        legacy_compat_restore_after_uninstall || true
    fi
    if ! restore_preserved_media; then
        restore_failed=true
        printf '%s\n' "$(msg "媒体驱动恢复失败，备份保存在 $MEDIA_PRESERVED_FILE。" "Media driver restoration failed; backup retained at $MEDIA_PRESERVED_FILE.")" >&2
    fi
    if [[ -n "$MEDIA_DRIVER_TEMP_FILE" && -e "$MEDIA_DRIVER_TEMP_FILE" ]]; then
        rm -f -- "$MEDIA_DRIVER_TEMP_FILE"
    fi
    if [[ -n "$WORK_DIR" && -d "$WORK_DIR" ]]; then
        rm -rf -- "$WORK_DIR"
    fi
    if [[ "$restore_failed" == false && -n "$MEDIA_PRESERVED_DIR" && -d "$MEDIA_PRESERVED_DIR" ]]; then
        rm -rf -- "$MEDIA_PRESERVED_DIR"
    fi
}
trap cleanup EXIT

require_root() {
    if (( EUID == 0 )); then
        return
    fi

    command -v sudo >/dev/null 2>&1 || die \
        "请使用 root 账户运行此脚本。" "Please run this script as root."
    log "正在通过 sudo 重新运行安装程序..." "Restarting the installer with sudo..."

    local script_path="${BASH_SOURCE[0]}"
    if [[ "$script_path" != /* ]]; then
        script_path="$PWD/$script_path"
    fi
    exec sudo --preserve-env=LANG,LC_ALL,LC_MESSAGES -- bash "$script_path" "$@"
}

media_driver_install_dir_for_target() {
    case "$1" in
        debian|ubuntu) printf '/usr/lib/aarch64-linux-gnu/dri' ;;
        fedora) printf '/usr/lib64/dri' ;;
        arch|archarm|archlinux) printf '/usr/lib/dri' ;;
        *) return 1 ;;
    esac
}

detect_target() {
    local os_release
    os_release="$(rooted_path /etc/os-release)"
    [[ -r "$os_release" ]] || die \
        "无法读取 /etc/os-release。" "Unable to read /etc/os-release."

    # shellcheck disable=SC1091
    source "$os_release"
    [[ -n "${ID:-}" ]] || die \
        "/etc/os-release 缺少 ID。" "/etc/os-release does not contain ID."

    local distro_id="${ID,,}"
    local version_id="${VERSION_ID:-}"
    DETECTED_DISTRO="${distro_id}${version_id%%[!0-9]*}"
    # ArmadaOS (ID=armada*, Fedora based) counts as Fedora; VERSION_ID may carry a build suffix.
    if [[ "$distro_id" == armada* ]]; then
        distro_id=fedora
        version_id="${version_id%%[!0-9]*}"
        [[ "$version_id" =~ ^[0-9]{2}$ ]] || version_id="44"
    fi
    local system_name="${PRETTY_NAME:-$distro_id${version_id:+ $version_id}}"

    TARGET=""
    PACKAGE_MANAGER=""
    ASSET_PATTERN=""
    ARCHIVE_KIND=""

    case "$distro_id" in
        arch|archarm|archlinux)
            TARGET="Arch Linux"
            PACKAGE_MANAGER="pacman"
            ARCHIVE_KIND="tar"
            ASSET_PATTERN='^(Adreno-lfdevs|mesa-for-android-container)_[^/]+_archlinux_arm64\.tar$'
            ;;
        debian)
            case "$version_id" in
                12*)
                    TARGET="Debian 12"
                    PACKAGE_MANAGER="apt"
                    ARCHIVE_KIND="tar.gz"
                    ASSET_PATTERN='^(Adreno-lfdevs_[^/]+_debian12_arm64|mesa-for-android-container_[^/]+_debian_bookworm_arm64)\.tar\.gz$'
                    ;;
                13*)
                    TARGET="Debian 13"
                    PACKAGE_MANAGER="apt"
                    ARCHIVE_KIND="tar.gz"
                    ASSET_PATTERN='^(Adreno-lfdevs_[^/]+_debian13_arm64|mesa-for-android-container_[^/]+_debian_trixie_arm64)\.tar\.gz$'
                    ;;
                *)
                    die "不支持当前系统 ${system_name}。仅支持 Debian 12、13。" \
                        "Unsupported system: ${system_name}. Only Debian 12 and 13 are supported."
                    ;;
            esac
            ;;
        ubuntu)
            case "$version_id" in
                24.04*)
                    TARGET="Ubuntu 24.04"
                    PACKAGE_MANAGER="apt"
                    ARCHIVE_KIND="tar.gz"
                    ASSET_PATTERN='^(Adreno-lfdevs_[^/]+_ubuntu24\.04_arm64|mesa-for-android-container_[^/]+_ubuntu_noble_arm64)\.tar\.gz$'
                    ;;
                25.10*)
                    TARGET="Ubuntu 25.10"
                    PACKAGE_MANAGER="apt"
                    ARCHIVE_KIND="tar.gz"
                    ASSET_PATTERN='^(Adreno-lfdevs_[^/]+_ubuntu25\.10_arm64|mesa-for-android-container_[^/]+_ubuntu_questing_arm64)\.tar\.gz$'
                    ;;
                26.04*)
                    TARGET="Ubuntu 26.04"
                    PACKAGE_MANAGER="apt"
                    ARCHIVE_KIND="tar.gz"
                    ASSET_PATTERN='^(Adreno-lfdevs_[^/]+_ubuntu26\.04_arm64|mesa-for-android-container_[^/]+_ubuntu_resolute_arm64)\.tar\.gz$'
                    ;;
                *)
                    die "不支持当前系统 ${system_name}。仅支持 Ubuntu 24.04、25.10、26.04。" \
                        "Unsupported system: ${system_name}. Only Ubuntu 24.04, 25.10, and 26.04 are supported."
                    ;;
            esac
            ;;
        fedora)
            case "$version_id" in
                43*)
                    TARGET="Fedora 43"
                    PACKAGE_MANAGER="dnf"
                    ARCHIVE_KIND="tar.gz"
                    ASSET_PATTERN='^(Adreno-lfdevs_[^/]+_fedora43_arm64|mesa-for-android-container_[^/]+_fedora_43_arm64)\.tar\.gz$'
                    ;;
                44*)
                    TARGET="Fedora 44"
                    PACKAGE_MANAGER="dnf"
                    ARCHIVE_KIND="tar.gz"
                    ASSET_PATTERN='^(Adreno-lfdevs_[^/]+_fedora44_arm64|mesa-for-android-container_[^/]+_fedora_44_arm64)\.tar\.gz$'
                    ;;
                45*)
                    TARGET="Fedora 45"
                    PACKAGE_MANAGER="dnf"
                    ARCHIVE_KIND="tar.gz"
                    ASSET_PATTERN='^(Adreno-lfdevs_[^/]+_fedora45_arm64|mesa-for-android-container_[^/]+_fedora_45_arm64)\.tar\.gz$'
                    ;;
                *)
                    die "不支持当前系统 ${system_name}。仅支持 Fedora 43/44/45。" \
                        "Unsupported system: ${system_name}. Only Fedora 43/44/45 are supported."
                    ;;
            esac
            ;;
        *)
            die "不支持当前系统 ${system_name}。" "Unsupported system: ${system_name}."
            ;;
    esac

    MEDIA_DRIVER_INSTALL_DIR="$(rooted_path "$(media_driver_install_dir_for_target "$distro_id")")" || die \
        "内部错误：无法确定 ${system_name} 的媒体解码驱动目录。" \
        "Internal error: could not determine the media decode driver directory for ${system_name}."
    MEDIA_DRIVER_INSTALL_PATH="${MEDIA_DRIVER_INSTALL_DIR}/${MEDIA_DRIVER_NAME}"

    log "已识别系统: ${system_name} -> ${TARGET}" \
        "Detected system: ${system_name} -> ${TARGET}"
}

check_architecture() {
    local architecture

    architecture="$(uname -m)"
    case "$architecture" in
        aarch64|arm64) ;;
        *)
            die "预编译 Mesa 包仅支持 ARM64/aarch64，当前架构为 ${architecture}。" \
                "The prebuilt Mesa packages support ARM64/aarch64 only; current architecture is ${architecture}."
            ;;
    esac
}

require_commands() {
    local command_name

    for command_name in awk cat chmod cmp cp dirname grep install mktemp mv od rm sed sha256sum sort stat tar tr uname; do
        command -v "$command_name" >/dev/null 2>&1 || die \
            "缺少运行安装器所需的命令：${command_name}。" \
            "The installer requires the missing command: ${command_name}."
    done

    if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
        die "未找到 curl 或 wget，无法下载 Mesa。" \
            "Neither curl nor wget was found; Mesa cannot be downloaded."
    fi

    case "$PACKAGE_MANAGER" in
        apt)
            command -v ldconfig >/dev/null 2>&1 || die \
                "未找到 ldconfig。" "ldconfig was not found."
            command -v ldd >/dev/null 2>&1 || die \
                "未找到 ldd。" "ldd was not found."
            ;;
        dnf)
            command -v ldconfig >/dev/null 2>&1 || die \
                "未找到 ldconfig。" "ldconfig was not found."
            command -v ldd >/dev/null 2>&1 || die \
                "未找到 ldd。" "ldd was not found."
            ;;
        pacman)
            command -v pacman >/dev/null 2>&1 || die \
                "未找到 pacman。" "pacman was not found."
            command -v ldd >/dev/null 2>&1 || die \
                "未找到 ldd。" "ldd was not found."
            [[ -r "$PACMAN_CONFIG" ]] || die \
                "无法读取 ${PACMAN_CONFIG}。" "Unable to read ${PACMAN_CONFIG}."
            ;;
    esac
}

download_file() {
    local url="$1"
    local destination="$2"
    local quiet="${3:-false}"

    if command -v curl >/dev/null 2>&1; then
        if [[ "$quiet" == true ]]; then
            curl -fsSL --retry 5 --retry-all-errors --connect-timeout 20 --max-time 300 \
                --continue-at - "$url" -o "$destination"
        else
            curl -fL --retry 5 --retry-all-errors --connect-timeout 20 --max-time 300 \
                --continue-at - "$url" -o "$destination"
        fi
    else
        if [[ "$quiet" == true ]]; then
            wget -q --continue --tries=5 --timeout=20 --waitretry=3 --retry-connrefused \
                -O "$destination" "$url"
        else
            wget --continue --tries=5 --timeout=20 --waitretry=3 --retry-connrefused \
                -O "$destination" "$url"
        fi
    fi
}

download_manifest_for_source() {
    local source="$1"
    local destination="$2"
    local manifest_url

    manifest_url="$(distribution_manifest_url_for_source "$source")" || return 1
    download_file "$manifest_url" "$destination" true
}

# 分发清单是 Release 中的普通资产，读取它不消耗 GitHub API 配额；
# 构建矩阵并发很高，走 api.github.com 会因匿名配额（60 次/小时/IP）被限流。
parse_distribution_manifest() {
    local manifest_file="$1"
    local manifest_size rows checksum size asset archive_name="" canonical_base
    local metadata_line media_tag="" media_tag_seen=false
    local archive_count=0 driver_count=0 checksums_count=0
    local archive_checksum="" archive_size=""
    local driver_checksum="" driver_size=""
    local checksums_checksum="" checksums_size=""

    manifest_size="$(stat -c '%s' "$manifest_file")" || die \
        "无法读取 Mesa 分发清单大小。" "Could not read the Mesa distribution manifest size."
    [[ "$manifest_size" =~ ^[0-9]+$ && "$manifest_size" -gt 0 && \
       "$manifest_size" -le "$MAX_MANIFEST_BYTES" ]] || die \
        "Mesa 分发清单大小无效。" "The Mesa distribution manifest size is invalid."
    rows="$(manifest_asset_rows "$manifest_file")" || die \
        "Mesa 分发清单格式无效。" "The Mesa distribution manifest format is invalid."

    while IFS= read -r metadata_line; do
        metadata_line="${metadata_line%$'\r'}"
        case "$metadata_line" in
            $'sha256\tsize\tasset') break ;;
            media_tag=*)
                [[ "$media_tag_seen" == false ]] || die '分发清单重复媒体版本。' 'Duplicate media version in the distribution manifest.'
                media_tag_seen=true
                media_tag="${metadata_line#media_tag=}"
                ;;
        esac
    done < "$manifest_file"
    [[ -z "$media_tag" || "$media_tag" =~ ^[0-9A-Za-z][0-9A-Za-z.+:~_-]{0,63}$ ]] || \
        die '分发清单中的媒体版本无效。' 'Invalid media version in the distribution manifest.'

    while IFS=$'\t' read -r checksum size asset; do
        [[ -n "$checksum" && -n "$size" && -n "$asset" ]] || continue
        if [[ "$asset" =~ $ASSET_PATTERN ]]; then
            archive_name="$asset"
            archive_checksum="$checksum"
            archive_size="$size"
            archive_count=$((archive_count + 1))
        fi
        case "$asset" in
            "$MEDIA_DRIVER_NAME")
                driver_checksum="$checksum"
                driver_size="$size"
                driver_count=$((driver_count + 1))
                ;;
            "$MEDIA_CHECKSUMS_NAME")
                checksums_checksum="$checksum"
                checksums_size="$size"
                checksums_count=$((checksums_count + 1))
                ;;
        esac
    done <<< "$rows"

    if [[ "$INSTALL_SCOPE" != media ]]; then
        (( archive_count == 1 )) || die \
            "${TARGET} 在 Mesa 分发清单中没有唯一的 ARM64 包。" \
            "The Mesa distribution manifest has no unique ARM64 archive for ${TARGET}."
        (( archive_size <= MAX_ARCHIVE_BYTES )) || die 'Mesa 包超过大小限制。' 'Mesa archive exceeds the size limit.'
    fi
    if [[ "$INSTALL_SCOPE" != mesa ]]; then
        (( driver_count == 1 && checksums_count == 1 )) || die \
            "Mesa 分发清单缺少或重复媒体解码驱动资产。" \
            "The Mesa distribution manifest has missing or duplicate media decode driver assets."
        (( driver_size <= MAX_MEDIA_DRIVER_BYTES && checksums_size <= MAX_CHECKSUMS_BYTES )) || \
            die '媒体驱动资产超过大小限制。' 'Media driver assets exceed the size limit.'
    fi

    ARCHIVE_NAME="$archive_name"
    RELEASE_TAG="$DISTRIBUTION_TAG"
    EXPECTED_ARCHIVE_SHA256="$archive_checksum"
    EXPECTED_ARCHIVE_SIZE="$archive_size"
    MEDIA_RELEASE_TAG="${media_tag:-$DISTRIBUTION_TAG}"
    MEDIA_DRIVER_RELEASE_DIGEST="sha256:$driver_checksum"
    MEDIA_DRIVER_RELEASE_SIZE="$driver_size"
    MEDIA_CHECKSUMS_RELEASE_DIGEST="sha256:$checksums_checksum"
    MEDIA_CHECKSUMS_RELEASE_SIZE="$checksums_size"
    canonical_base="$GITHUB_RELEASE_URL/$RELEASE_REPOSITORY/releases/download/$DISTRIBUTION_TAG"
    OFFICIAL_DOWNLOAD_URL="$canonical_base/$ARCHIVE_NAME"
    MEDIA_DRIVER_DOWNLOAD_URL="$canonical_base/$MEDIA_DRIVER_NAME"
    MEDIA_CHECKSUMS_DOWNLOAD_URL="$canonical_base/$MEDIA_CHECKSUMS_NAME"
}

# 三个下载源都只读取各自 Release 上的分发清单：清单是普通资产，
# 不消耗 GitHub API 配额，避免 GitHub 托管 runner 共享出口 IP 时被 403 限流。
# 清单本身仍提供每个资产的 SHA-256 与大小，并继续与随包 SHA256SUMS 交叉校验。
resolve_release_asset() {
    local source_name

    source_name="$(download_source_name "$DOWNLOAD_SOURCE")" || die \
        "下载源选择无效。" "The selected download source is invalid."
    MESA_MANIFEST_FILE="$WORK_DIR/$DISTRIBUTION_MANIFEST_NAME"
    log "正在从 ${source_name} 读取 Mesa 滚动分发清单..." \
        "Reading the rolling Mesa distribution manifest from ${source_name}..."
    download_manifest_for_source "$DOWNLOAD_SOURCE" "$MESA_MANIFEST_FILE" || die \
        "无法从 ${source_name} 下载 Mesa 分发清单。" \
        "Could not download the Mesa distribution manifest from ${source_name}."
    parse_distribution_manifest "$MESA_MANIFEST_FILE"

    # 代理源转发的是 GitHub 内容，要求与 GitHub 权威清单逐字节一致；
    # CNB 镜像独立托管，沿用原有的清单自校验模型。
    if [[ "$DOWNLOAD_SOURCE" == "2" ]]; then
        AUTHORITATIVE_MANIFEST_FILE="$WORK_DIR/${DISTRIBUTION_MANIFEST_NAME}.github"
        download_manifest_for_source 1 "$AUTHORITATIVE_MANIFEST_FILE" || die \
            "无法从 GitHub 下载 Mesa 权威分发清单。" \
            "Could not download the authoritative Mesa distribution manifest from GitHub."
        cmp -s -- "$AUTHORITATIVE_MANIFEST_FILE" "$MESA_MANIFEST_FILE" || die \
            "${source_name} 的 Mesa 分发清单与 GitHub 不一致。" \
            "The Mesa distribution manifest on ${source_name} differs from GitHub."
    fi
    if [[ "$INSTALL_SCOPE" != media ]]; then
        if [[ "$CHOOSE_VERSION" == true ]]; then
            log "默认 Mesa 包: ${ARCHIVE_NAME}" "Default Mesa asset: ${ARCHIVE_NAME}"
        else
            log "已选择 Mesa 包: ${ARCHIVE_NAME}" "Selected Mesa asset: ${ARCHIVE_NAME}"
        fi
    fi
}

choose_mesa_version() {
    local catalog="$WORK_DIR/$VERSIONS_MANIFEST_NAME" authoritative url rows checksum size asset choice index catalog_row expected_sha expected_size actual_sha answer
    local -a names=() digests=() sizes=()
    log "正在获取 Mesa 版本列表..." "Fetching the Mesa version catalog..."
    url="$(versions_manifest_url_for_source "$DOWNLOAD_SOURCE")" || die '无法构造版本清单地址。' 'Could not build version catalog URL.'
    download_file "$url" "$catalog" true || die '无法下载 Mesa 版本清单；请先发布新版分发工作流。' 'Could not download Mesa version catalog; publish the updated distribution workflow first.'
    if [[ "$DOWNLOAD_SOURCE" == 2 ]]; then
        authoritative="$WORK_DIR/$VERSIONS_MANIFEST_NAME.github"
        url="$(versions_manifest_url_for_source 1)" || die '无法构造 GitHub 版本清单地址。' 'Could not build the GitHub version catalog URL.'
        download_file "$url" "$authoritative" true && cmp -s -- "$catalog" "$authoritative" || \
            die '代理版本清单与 GitHub 不一致。' 'The proxy version catalog differs from GitHub.'
    fi
    log "正在校验 Mesa 版本列表..." "Verifying the Mesa version catalog..."
    size="$(stat -c '%s' "$catalog")" || die '无法读取版本清单。' 'Cannot read version catalog.'
    [[ "$size" =~ ^[0-9]+$ && "$size" -gt 0 && "$size" -le "$MAX_MANIFEST_BYTES" ]] || die '版本清单大小无效。' 'Invalid version catalog size.'
    catalog_row="$(manifest_asset_rows "$MESA_MANIFEST_FILE" | awk -F '\t' -v name="$VERSIONS_MANIFEST_NAME" '$3 == name { print; count++ } END { if (count != 1) exit 1 }')" || \
        die '分发清单缺少唯一的版本清单摘要。' 'Distribution manifest lacks a unique version catalog digest.'
    IFS=$'\t' read -r expected_sha expected_size asset <<< "$catalog_row"
    actual_sha="$(sha256sum "$catalog" | awk '{print $1}')" || die '无法计算版本清单摘要。' 'Could not hash version catalog.'
    [[ "$size" == "$expected_size" && "$actual_sha" == "$expected_sha" ]] || \
        die '版本清单与分发清单的摘要或大小不一致。' 'Version catalog digest or size does not match the distribution manifest.'
    rows="$(manifest_asset_rows "$catalog")" || die '版本清单无效。' 'Invalid version catalog.'
    while IFS=$'\t' read -r checksum size asset; do
        [[ "$asset" =~ $ASSET_PATTERN ]] || continue
        ((size <= MAX_ARCHIVE_BYTES)) || die 'Mesa 包超过大小限制。' 'Mesa archive exceeds the size limit.'
        names+=("$asset"); digests+=("$checksum"); sizes+=("$size")
    done <<< "$rows"
    ((${#names[@]} > 0)) || die '当前系统没有可用版本或版本清单异常。' 'No available versions for this system, or invalid version catalog.'
    printf '\n%s\n' "$(msg '选择 Mesa 版本（默认最新，输入 0 返回）：' 'Select a Mesa version (default latest, 0 to cancel):')"
    for index in "${!names[@]}"; do
        ARCHIVE_NAME="${names[$index]}"
        printf '  [%s] %s%s\n' "$((index + 1))" "$(mesa_archive_version)" "$(if ((index == 0)); then msg '（最新）' ' (latest)'; fi)"
    done
    printf '%s: ' "$(msg '请选择' 'Select')"
    IFS= read -r choice || exit 0
    [[ -n "$choice" ]] || choice=1
    [[ "$choice" != 0 ]] || exit 0
    [[ "$choice" =~ ^[0-9]+$ ]] && ((choice >= 1 && choice <= ${#names[@]})) || \
        die '无效的版本选择。' 'Invalid version selection.'
    index=$((choice - 1))
    ARCHIVE_NAME="${names[$index]}"
    EXPECTED_ARCHIVE_SHA256="${digests[$index]}"
    EXPECTED_ARCHIVE_SIZE="${sizes[$index]}"
    OFFICIAL_DOWNLOAD_URL="$GITHUB_RELEASE_URL/$RELEASE_REPOSITORY/releases/download/$DISTRIBUTION_TAG/$ARCHIVE_NAME"
    log "已选择 Mesa 包: $ARCHIVE_NAME" "Selected Mesa asset: $ARCHIVE_NAME"
    printf '%s [y/N]: ' "$(msg "确认安装 Mesa $(mesa_archive_version)？" "Install Mesa $(mesa_archive_version)?")"
    IFS= read -r answer || exit 0
    case "${answer,,}" in y|yes|1|是) ;; *) exit 0 ;; esac
}

manifest_asset_rows() {
    local manifest="$1"

    awk -F '\t' -v expected_tag="$DISTRIBUTION_TAG" '
        $0 == "format=1" { format_count += 1; next }
        $0 ~ /^format=/ { invalid = 1; next }
        $0 ~ /^release_tag=/ {
            release_tag_count += 1
            if ($0 != "release_tag=" expected_tag) invalid = 1
            next
        }
        $0 == "sha256\tsize\tasset" { header_count += 1; in_assets = 1; next }
        !in_assets && $0 == "" { next }
        !in_assets && $0 ~ /^[A-Za-z][A-Za-z0-9_]*=.*/ { next }
        in_assets && NF == 3 {
            if (length($1) != 64 || $1 !~ /^[0-9A-Fa-f]+$/ ||
                $2 !~ /^[0-9]+$/ || $2 == 0 ||
                $3 !~ /^[A-Za-z0-9][A-Za-z0-9._+-]*$/ || $3 ~ /\.\./ || seen[$3]++) {
                invalid = 1
            } else {
                print tolower($1) "\t" $2 "\t" $3
                asset_count += 1
            }
            next
        }
        { invalid = 1 }
        END {
            if (format_count != 1 || release_tag_count > 1 || header_count != 1 || asset_count == 0 || invalid) {
                exit 1
            }
        }
    ' "$manifest"
}

# shellcheck shell=bash
download_source_name() {
    case "$1" in
        1) printf 'GitHub' ;;
        2) printf 'gh-proxy.com' ;;
        3) printf 'CNB' ;;
        *) return 1 ;;
    esac
}

download_url_for_source() {
    local source="$1"

    download_url_for_release_asset "$source" "$RELEASE_REPOSITORY" "$OFFICIAL_DOWNLOAD_URL"
}

release_asset_url_for_source() {
    local source="$1"
    local asset_name="$2"

    case "$source" in
        1) printf '%s/%s/releases/download/%s/%s' \
            "$GITHUB_RELEASE_URL" "$RELEASE_REPOSITORY" \
            "$DISTRIBUTION_TAG" "$asset_name" ;;
        2) printf '%s/%s/releases/download/%s/%s' \
            "$GH_PROXY_RELEASE_URL" "$RELEASE_REPOSITORY" \
            "$DISTRIBUTION_TAG" "$asset_name" ;;
        3) printf '%s/%s/-/releases/download/%s/%s' \
            "$CNB_RELEASE_URL" "$CNB_RELEASE_REPOSITORY" \
            "$DISTRIBUTION_TAG" "$asset_name" ;;
        *) return 1 ;;
    esac
}

distribution_manifest_url_for_source() {
    release_asset_url_for_source "$1" "$DISTRIBUTION_MANIFEST_NAME"
}

versions_manifest_url_for_source() {
    release_asset_url_for_source "$1" "$VERSIONS_MANIFEST_NAME"
}

download_url_for_release_asset() {
    local source="$1"
    local repository="$2"
    local official_url="$3"
    local source_url official_path asset_name

    case "$source" in
        1) source_url="$GITHUB_RELEASE_URL" ;;
        2) source_url="$GH_PROXY_RELEASE_URL" ;;
        3)
            official_path="${official_url#"$GITHUB_RELEASE_URL"}"
            [[ "$official_path" == "/${repository}/releases/download/${DISTRIBUTION_TAG}/"* ]] || return 1
            asset_name="${official_url##*/}"
            [[ "$asset_name" =~ ^[A-Za-z0-9._+-]+$ ]] || return 1
            printf '%s/%s/-/releases/download/%s/%s' \
                "$CNB_RELEASE_URL" "$CNB_RELEASE_REPOSITORY" \
                "$DISTRIBUTION_TAG" "$asset_name"
            return
            ;;
        *) return 1 ;;
    esac

    official_path="${official_url#"$GITHUB_RELEASE_URL"}"
    [[ "$official_path" == "/${repository}/releases/download/"* ]] || return 1
    printf '%s%s' "$source_url" "$official_path"
}

format_latency() {
    local seconds="$1"

    awk -v seconds="$seconds" 'BEGIN { printf "%d ms", (seconds * 1000) + 0.5 }'
}

probe_download_source() {
    local source="$1"
    local probe_url latency started finished probe_status=0
    local -a probe_command

    probe_url="$(distribution_manifest_url_for_source "$source")" || return 1
    # 仅探测第一个字节；Mesa 资产远大于 install-anland-kde.sh 测速使用的清单。
    if command -v curl >/dev/null 2>&1; then
        if latency="$(curl -fsSL --range 0-0 \
            --connect-timeout "$SOURCE_PROBE_TIMEOUT_SECONDS" \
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
            probe_status=$?
        fi
    elif command -v wget >/dev/null 2>&1; then
        command -v timeout >/dev/null 2>&1 || \
            die "wget 测试下载源需要 timeout 命令以限制为 ${SOURCE_PROBE_TIMEOUT_SECONDS} 秒。" \
                "Testing download sources with wget requires timeout to enforce the ${SOURCE_PROBE_TIMEOUT_SECONDS}-second limit."
        started="$(date +%s%3N 2>/dev/null || true)"
        probe_command=(wget -q --header='Range: bytes=0-0' --tries=1 \
            --timeout="$SOURCE_PROBE_TIMEOUT_SECONDS" -O /dev/null "$probe_url")
        probe_command=(timeout "$SOURCE_PROBE_TIMEOUT_SECONDS" "${probe_command[@]}")
        if "${probe_command[@]}"; then
            finished="$(date +%s%3N 2>/dev/null || true)"
            if [[ "$started" =~ ^[0-9]+$ && "$finished" =~ ^[0-9]+$ ]]; then
                if (( finished - started < SOURCE_PROBE_TIMEOUT_SECONDS * 1000 )); then
                    printf '%d ms' "$((finished - started))"
                else
                    printf '%s' "$(msg '超时' 'timeout')"
                fi
            else
                printf '%s' "$(msg '可用' 'available')"
            fi
            return
        else
            probe_status=$?
        fi
    else
        die "未找到 curl 或 wget，无法测试下载源。" \
            "Neither curl nor wget was found; download sources cannot be tested."
    fi

    if (( probe_status == 28 || probe_status == 124 )); then
        printf '%s' "$(msg '超时' 'timeout')"
    else
        printf '%s' "$(msg '不可用' 'unavailable')"
    fi
}

select_download_source() {
    ds_operation_phase source
    local source latency choice

    if [[ "$SKIP_SOURCE_PROBE" == true ]]; then
        log "已按参数选择 $(download_source_name "$DOWNLOAD_SOURCE")，跳过延迟测试。" \
            "Selected $(download_source_name "$DOWNLOAD_SOURCE") from the command line; skipping latency checks."
        return
    fi

    log "正在测试下载源延迟（达到 ${SOURCE_PROBE_TIMEOUT_SECONDS} 秒视为超时）..." \
        "Testing download-source latency (timeouts at ${SOURCE_PROBE_TIMEOUT_SECONDS} seconds)..."
    for source in 1 2 3; do
        latency="$(probe_download_source "$source")"
        printf '%s. %s %s: %s\n' "$source" "$(download_source_name "$source")" \
            "$(msg '延迟' 'latency')" "$latency"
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

resolve_expected_archive_sha256() {
    command -v sha256sum >/dev/null 2>&1 || die \
        "需要 sha256sum 来校验下载文件。" \
        "sha256sum is required to verify the downloaded file."
    [[ "$EXPECTED_ARCHIVE_SHA256" =~ ^[0-9a-f]{64}$ ]] || die \
        "Mesa 分发清单没有有效的 ${ARCHIVE_NAME} SHA-256 校验值。" \
        "The Mesa distribution manifest has no valid SHA-256 digest for ${ARCHIVE_NAME}."
}

validate_release_asset_checksum() {
    ds_operation_phase verify
    local asset_file="$1"
    local actual_checksum

    if ! actual_checksum="$(sha256sum "$asset_file" | awk '{print $1}')" || \
        ! [[ "$actual_checksum" =~ ^[0-9a-f]{64}$ ]] || \
        [[ "$actual_checksum" != "$EXPECTED_ARCHIVE_SHA256" ]]; then
        return 1
    fi
}

release_digest_sha256() {
    local digest="$1"

    [[ "$digest" =~ ^sha256:([0-9A-Fa-f]{64})$ ]] || return 1
    printf '%s' "${BASH_REMATCH[1],,}"
}

# 媒体解码驱动的资产名、SHA-256 与大小同样来自分发清单，
# 因此这里不再查询 api.github.com。
resolve_media_decode_release() {
    release_digest_sha256 "$MEDIA_DRIVER_RELEASE_DIGEST" >/dev/null || die \
        "媒体解码驱动 Release 返回了无效的驱动 SHA-256 摘要。" \
        "The media decode driver Release returned an invalid driver SHA-256 digest."
    release_digest_sha256 "$MEDIA_CHECKSUMS_RELEASE_DIGEST" >/dev/null || die \
        "媒体解码驱动 Release 返回了无效的校验文件 SHA-256 摘要。" \
        "The media decode driver Release returned an invalid checksum-file SHA-256 digest."
    (( MEDIA_DRIVER_RELEASE_SIZE <= MAX_MEDIA_DRIVER_BYTES )) || die \
        "媒体解码驱动超过允许的大小。" \
        "The media decode driver exceeds the allowed size."
    (( MEDIA_CHECKSUMS_RELEASE_SIZE <= MAX_CHECKSUMS_BYTES )) || die \
        "媒体解码驱动校验文件超过允许的大小。" \
        "The media decode checksum file exceeds the allowed size."

    log "已选择媒体解码驱动: ${MEDIA_DRIVER_NAME} (${MEDIA_RELEASE_TAG})" \
        "Selected media decode driver: ${MEDIA_DRIVER_NAME} (${MEDIA_RELEASE_TAG})"
}

validate_sha256_file() {
    local file="$1"
    local expected_checksum="$2"
    local actual_checksum

    actual_checksum="$(sha256sum "$file" | awk '{print $1}')" || return 1
    [[ "$actual_checksum" =~ ^[0-9a-f]{64}$ && "$actual_checksum" == "$expected_checksum" ]]
}

validate_aarch64_shared_object() {
    local file="$1"
    local elf_identity elf_type_and_machine

    elf_identity="$(od -An -tx1 -N6 "$file" | tr -d '[:space:]')" || return 1
    elf_type_and_machine="$(od -An -tx1 -j16 -N4 "$file" | tr -d '[:space:]')" || return 1
    [[ "$elf_identity" == "7f454c460201" && "$elf_type_and_machine" == "0300b700" ]]
}

download_media_decode_driver() {
    ds_operation_phase download
    local driver_url checksums_url checksums_digest release_driver_digest checksums_size
    local manifest_driver_digest driver_size

    MEDIA_DRIVER_FILE="$WORK_DIR/$MEDIA_DRIVER_NAME"
    MEDIA_CHECKSUMS_FILE="$WORK_DIR/$MEDIA_CHECKSUMS_NAME"
    driver_url="$(download_url_for_release_asset \
        "$DOWNLOAD_SOURCE" "$RELEASE_REPOSITORY" "$MEDIA_DRIVER_DOWNLOAD_URL")" || die \
        "无法构造媒体解码驱动的下载地址。" \
        "Could not build the media decode driver download URL."
    checksums_url="$(download_url_for_release_asset \
        "$DOWNLOAD_SOURCE" "$RELEASE_REPOSITORY" "$MEDIA_CHECKSUMS_DOWNLOAD_URL")" || die \
        "无法构造媒体解码驱动校验文件的下载地址。" \
        "Could not build the media decode driver checksum download URL."

    log "正在从 $(download_source_name "$DOWNLOAD_SOURCE") 下载媒体解码驱动 ${MEDIA_RELEASE_TAG}..." \
        "Downloading media decode driver ${MEDIA_RELEASE_TAG} from $(download_source_name "$DOWNLOAD_SOURCE")..."
    download_file "$checksums_url" "$MEDIA_CHECKSUMS_FILE" || die \
        "媒体解码驱动校验文件下载失败。" \
        "The media decode driver checksum file download failed."
    checksums_size="$(stat -c '%s' "$MEDIA_CHECKSUMS_FILE")" || die \
        "无法读取媒体解码驱动校验文件大小。" \
        "Unable to read the media decode checksum-file size."
    [[ "$checksums_size" =~ ^[0-9]+$ && "$checksums_size" -eq "$MEDIA_CHECKSUMS_RELEASE_SIZE" ]] || die \
        "下载的 ${MEDIA_CHECKSUMS_NAME} 大小与 Release 不一致。" \
        "Downloaded ${MEDIA_CHECKSUMS_NAME} size does not match the Release."
    checksums_digest="$(release_digest_sha256 "$MEDIA_CHECKSUMS_RELEASE_DIGEST")" || die \
        "媒体解码驱动 Release 返回了无效的校验文件 SHA-256 摘要。" \
        "The media decode driver Release returned an invalid checksum-file SHA-256 digest."
    validate_sha256_file "$MEDIA_CHECKSUMS_FILE" "$checksums_digest" || die \
        "下载的 ${MEDIA_CHECKSUMS_NAME} 未通过 Release SHA-256 校验。" \
        "Downloaded ${MEDIA_CHECKSUMS_NAME} failed Release SHA-256 verification."

    manifest_driver_digest="$(awk -v name="$MEDIA_DRIVER_NAME" '
        length($1) == 64 && $1 ~ /^[0-9A-Fa-f]+$/ && $2 == name { print tolower($1) }
    ' "$MEDIA_CHECKSUMS_FILE")"
    [[ "$manifest_driver_digest" =~ ^[0-9a-f]{64}$ ]] || die \
        "${MEDIA_CHECKSUMS_NAME} 中缺少唯一有效的 ${MEDIA_DRIVER_NAME} 摘要。" \
        "${MEDIA_CHECKSUMS_NAME} does not contain one valid digest for ${MEDIA_DRIVER_NAME}."
    [[ "$(awk -v name="$MEDIA_DRIVER_NAME" '$2 == name { count++ } END { print count + 0 }' \
        "$MEDIA_CHECKSUMS_FILE")" == "1" ]] || die \
        "${MEDIA_CHECKSUMS_NAME} 中的 ${MEDIA_DRIVER_NAME} 摘要不唯一。" \
        "${MEDIA_CHECKSUMS_NAME} contains multiple digests for ${MEDIA_DRIVER_NAME}."
    release_driver_digest="$(release_digest_sha256 "$MEDIA_DRIVER_RELEASE_DIGEST")" || die \
        "媒体解码驱动 Release 返回了无效的驱动 SHA-256 摘要。" \
        "The media decode driver Release returned an invalid driver SHA-256 digest."
    [[ "$manifest_driver_digest" == "$release_driver_digest" ]] || die \
        "${MEDIA_CHECKSUMS_NAME} 与 Release 中的驱动摘要不一致。" \
        "The driver digests in ${MEDIA_CHECKSUMS_NAME} and the Release do not match."

    download_file "$driver_url" "$MEDIA_DRIVER_FILE" || die \
        "媒体解码驱动下载失败。" "The media decode driver download failed."
    [[ -f "$MEDIA_DRIVER_FILE" ]] || die \
        "下载的媒体解码驱动不存在。" "The downloaded media decode driver does not exist."
    driver_size="$(stat -c '%s' "$MEDIA_DRIVER_FILE")" || die \
        "无法读取媒体解码驱动大小。" "Unable to read the media decode driver size."
    [[ "$driver_size" =~ ^[0-9]+$ && "$driver_size" -eq "$MEDIA_DRIVER_RELEASE_SIZE" ]] || die \
        "下载的媒体解码驱动大小与 Release 不一致。" \
        "The downloaded media decode driver size does not match the Release."
    validate_sha256_file "$MEDIA_DRIVER_FILE" "$manifest_driver_digest" || die \
        "下载的 ${MEDIA_DRIVER_NAME} 未通过 SHA-256 校验。" \
        "Downloaded ${MEDIA_DRIVER_NAME} failed SHA-256 verification."
    validate_aarch64_shared_object "$MEDIA_DRIVER_FILE" || die \
        "下载的 ${MEDIA_DRIVER_NAME} 不是 AArch64 ELF 共享对象。" \
        "Downloaded ${MEDIA_DRIVER_NAME} is not an AArch64 ELF shared object."
}

validate_archive_size() {
    ds_operation_phase verify
    local archive_size="$1"

    [[ -f "$archive_size" ]] || die \
        "下载文件不存在。" "The downloaded file does not exist."
    local size
    size="$(stat -c '%s' "$archive_size")" || die \
        "无法读取下载文件大小。" "Unable to read the downloaded file size."
    [[ "$size" =~ ^[0-9]+$ && "$size" -gt 0 ]] || die \
        "下载文件为空。" "The downloaded file is empty."
    (( size <= MAX_ARCHIVE_BYTES )) || die \
        "下载包超过允许的大小。" "The downloaded archive exceeds the allowed size."
    if [[ -n "$EXPECTED_ARCHIVE_SIZE" && "$size" -ne "$EXPECTED_ARCHIVE_SIZE" ]]; then
        die "下载的 ${ARCHIVE_NAME} 大小与 Mesa 分发清单不一致。" \
            "Downloaded ${ARCHIVE_NAME} size does not match the Mesa distribution manifest."
    fi
}

validate_archive_paths() {
    ds_operation_phase verify
    local archive_file="$1"
    local entry
    local total_size=0
    local entry_size
    local listing_file="$WORK_DIR/archive.list"
    local verbose_listing_file="$WORK_DIR/archive.verbose"
    local entry_sizes_file="$WORK_DIR/archive.sizes"

    if [[ "$ARCHIVE_KIND" == "tar.gz" ]]; then
        if ! tar -tzf "$archive_file" > "$listing_file"; then
            die "无法读取下载包内容。" "Unable to read the downloaded archive contents."
        fi
        [[ -s "$listing_file" ]] || die \
            "下载包中没有文件。" "The downloaded archive contains no files."
        while IFS= read -r entry; do
            [[ -n "$entry" ]] || continue
            case "$entry" in
                /*|.|..|../*|*/../*|*/..)
                    die "下载包包含不安全路径：${entry}" \
                        "The downloaded archive contains an unsafe path: ${entry}"
                    ;;
            esac
        done < "$listing_file"

        if ! LC_ALL=C tar -tvzf "$archive_file" > "$verbose_listing_file"; then
            die "无法读取下载包条目大小。" "Unable to read the downloaded archive entry sizes."
        fi
        awk '$3 ~ /^[0-9]+$/ { print $3 }' \
            "$verbose_listing_file" > "$entry_sizes_file"
        [[ -s "$entry_sizes_file" ]] || die \
            "下载包中没有可校验的条目。" "The downloaded archive has no verifiable entries."
        while IFS= read -r entry_size; do
            [[ "$entry_size" =~ ^[0-9]+$ ]] || die \
                "无法读取下载包条目大小。" "Unable to read an archive entry size."
            total_size=$((total_size + entry_size))
            (( total_size <= MAX_EXTRACTED_BYTES )) || die \
                "下载包解压后超过允许的大小。" \
                "The downloaded archive exceeds the allowed extracted size."
        done < "$entry_sizes_file"
    else
        if ! tar -tf "$archive_file" > "$listing_file"; then
            die "无法读取 Arch 下载包内容。" "Unable to read the Arch archive contents."
        fi
        [[ -s "$listing_file" ]] || die \
            "Arch 下载包中没有文件。" "The Arch archive contains no files."
        while IFS= read -r entry; do
            [[ -n "$entry" ]] || continue
            entry="${entry#./}"
            case "$entry" in
                /*|.|..|../*|*/../*|*/..)
                    die "Arch 下载包包含不安全路径：${entry}" \
                        "The Arch archive contains an unsafe path: ${entry}"
                    ;;
                ""|*/)
                    ;;
                *.pkg.tar.*|*.sig)
                    [[ "$entry" != */* ]] || die \
                        "Arch 下载包包含不安全路径：${entry}" \
                        "The Arch archive contains an unsafe path: ${entry}"
                    ;;
                *)
                    die "Arch 下载包包含未知文件：${entry}" \
                        "The Arch archive contains an unexpected file: ${entry}"
                    ;;
            esac
        done < "$listing_file"

        if ! LC_ALL=C tar -tvf "$archive_file" > "$verbose_listing_file"; then
            die "无法读取 Arch 下载包条目大小。" \
                "Unable to read the Arch archive entry sizes."
        fi
        awk '$3 ~ /^[0-9]+$/ { print $3 }' \
            "$verbose_listing_file" > "$entry_sizes_file"
        [[ -s "$entry_sizes_file" ]] || die \
            "Arch 下载包中没有可校验的条目。" \
            "The Arch archive has no verifiable entries."
        while IFS= read -r entry_size; do
            [[ "$entry_size" =~ ^[0-9]+$ ]] || die \
                "无法读取 Arch 下载包条目大小。" "Unable to read an Arch archive entry size."
            total_size=$((total_size + entry_size))
            (( total_size <= MAX_EXTRACTED_BYTES )) || die \
                "Arch 下载包解压后超过允许的大小。" \
                "The Arch archive exceeds the allowed extracted size."
        done < "$entry_sizes_file"
    fi
}

configure_apt_holds() {
    ds_operation_phase holds
    local preferences_file="$APT_HOLD_PREFERENCES"

    install -d -m 0755 "$(dirname "$preferences_file")"
    cat > "$preferences_file" <<'EOF'
# /etc/apt/preferences.d/hold-anland-package

Package: libegl-mesa0 libgbm1 libgl1-mesa-dri libglx-mesa0 mesa-libgallium mesa-vulkan-drivers
Pin: release *
Pin-Priority: -1
EOF
    [[ -s "$preferences_file" ]] || die \
        "无法写入 APT 版本锁定配置。" "Unable to write the APT version hold configuration."
    log "已写入 APT 软件包锁定: ${preferences_file}" \
        "Wrote the APT package hold configuration: ${preferences_file}"
}

rewrite_without_managed_block() {
    local input_file="$1"
    local output_file="$2"
    local begin_marker="$3"
    local end_marker="$4"

    awk -v begin="$begin_marker" -v end="$end_marker" '
        $0 == begin {
            if (inside) {
                invalid = 1
            }
            begins++
            inside = 1
            next
        }
        $0 == end {
            if (!inside) {
                invalid = 1
            }
            ends++
            inside = 0
            next
        }
        !inside { print }
        END {
            if (invalid || inside || begins != ends || begins > 1) {
                exit 1
            }
        }
    ' "$input_file" > "$output_file"
}

write_dnf_config_with_managed_block() {
    local input_file="$1"
    local output_file="$2"
    local stripped_file="$WORK_DIR/dnf.conf.stripped"
    local excluded_packages="mesa*"

    if [[ -e "$SYSTEMD257_STATE" ]]; then
        excluded_packages+=",systemd*"
    fi

    rewrite_without_managed_block \
        "$input_file" "$stripped_file" "$DNF_MANAGED_BEGIN" "$DNF_MANAGED_END" || return 1

    # DNF 会把兼容 yum 的 exclude 别名与 excludepkgs 绑定到同一个追加列表。
    # 使用不同键可以避免 INI 解析器替换重复键，同时兼容 Anland 的
    # excludepkgs 规则。
    awk -v begin="$DNF_MANAGED_BEGIN" -v end="$DNF_MANAGED_END" \
        -v excludes="$excluded_packages" '
        function contains(value, wanted, normalized, count, tokens, i) {
            normalized = value
            gsub(/,/, " ", normalized)
            count = split(normalized, tokens, /[[:space:]]+/)
            for (i = 1; i <= count; i++) {
                if (tokens[i] == wanted) {
                    return 1
                }
            }
            return 0
        }
        function merge_excludes(line, equals, value, trimmed, separator, count, wanted, i) {
            equals = index(line, "=")
            value = substr(line, equals + 1)
            trimmed = value
            sub(/[[:space:]]+$/, "", trimmed)
            separator = (trimmed == "" || trimmed ~ /,$/) ? "" : ","
            count = split(excludes, wanted, ",")
            for (i = 1; i <= count; i++) {
                if (!contains(value, wanted[i])) {
                    value = value separator wanted[i]
                    separator = ","
                }
            }
            return substr(line, 1, equals) value
        }
        function write_block() {
            print begin
            print "exclude=" excludes
            print end
        }
        /^\[main\][[:space:]]*$/ {
            in_main = 1
            saw_main = 1
            print
            next
        }
        /^\[[^]]+\][[:space:]]*$/ {
            if (in_main && !saw_exclude) {
                write_block()
            }
            in_main = 0
            print
            next
        }
        {
            if (in_main && $0 ~ /^[[:space:]]*exclude[[:space:]]*=/) {
                print merge_excludes($0)
                saw_exclude = 1
                next
            }
            print
        }
        END {
            if (in_main && !saw_exclude) {
                write_block()
            }
            if (!saw_main) {
                print "[main]"
                write_block()
            }
        }
    ' "$stripped_file" > "$output_file"
}

configure_dnf_holds() {
    ds_operation_phase holds
    local temporary_config="$WORK_DIR/dnf.conf.locked"

    install -d -m 0755 "$(dirname "$DNF_CONFIG")"
    if [[ ! -e "$DNF_CONFIG" ]]; then
        install -m 0644 /dev/null "$DNF_CONFIG"
    fi
    [[ -f "$DNF_CONFIG" ]] || die \
        "DNF 配置不是普通文件：${DNF_CONFIG}。" \
        "The DNF configuration is not a regular file: ${DNF_CONFIG}."

    if ! write_dnf_config_with_managed_block "$DNF_CONFIG" "$temporary_config"; then
        die "DNF 锁定配置中的托管标记无效。" \
            "The managed markers in the DNF hold configuration are invalid."
    fi
    install -m 0644 "$temporary_config" "$DNF_CONFIG" || die \
        "无法写入 DNF 软件包锁定配置。" "Unable to write the DNF package hold configuration."
    log "已写入 DNF 软件包锁定: ${DNF_CONFIG}" \
        "Wrote the DNF package hold configuration: ${DNF_CONFIG}"
}

write_pacman_config_with_managed_block() {
    local input_file="$1"
    local output_file="$2"
    local packages_line="$3"
    local stripped_file="$WORK_DIR/pacman.conf.stripped"

    rewrite_without_managed_block \
        "$input_file" "$stripped_file" "$PACMAN_MANAGED_BEGIN" "$PACMAN_MANAGED_END" || return 1

    awk -v begin="$PACMAN_MANAGED_BEGIN" -v end="$PACMAN_MANAGED_END" \
        -v packages="$packages_line" '
        function write_block() {
            print begin
            print "IgnorePkg = " packages
            print end
        }
        /^\[options\][[:space:]]*$/ {
            in_options = 1
            saw_options = 1
            print
            next
        }
        /^\[[^]]+\][[:space:]]*$/ {
            if (in_options && !wrote_block) {
                write_block()
                wrote_block = 1
            }
            in_options = 0
            print
            next
        }
        { print }
        END {
            if (in_options && !wrote_block) {
                write_block()
            }
            if (!saw_options) {
                exit 2
            }
        }
    ' "$stripped_file" > "$output_file"
}

configure_pacman_holds() {
    ds_operation_phase holds
    local package packages_line
    local temporary_config="$WORK_DIR/pacman.conf.locked"
    local sorted_packages_file="$WORK_DIR/pacman-holds.list"
    local -a packages=("$@")
    local -a unique_packages=()

    if [[ -e "$SYSTEMD257_STATE" ]]; then
        packages+=(systemd systemd-libs systemd-sysvcompat)
    fi
    if ! printf '%s\n' "${packages[@]}" | sort -u > "$sorted_packages_file"; then
        die "无法整理 Arch 软件包锁定列表。" "Unable to prepare the Arch package hold list."
    fi
    mapfile -t unique_packages < "$sorted_packages_file"
    ((${#unique_packages[@]} > 0)) || die \
        "没有可锁定的 Arch 软件包。" "There are no Arch packages to hold."
    for package in "${unique_packages[@]}"; do
        [[ "$package" =~ ^[[:alnum:]@._+*-]+$ ]] || die \
            "Arch 软件包名无效：${package}。" "Invalid Arch package name: ${package}."
    done
    printf -v packages_line '%s ' "${unique_packages[@]}"
    packages_line="${packages_line% }"

    if ! write_pacman_config_with_managed_block \
        "$PACMAN_CONFIG" "$temporary_config" "$packages_line"; then
        die "pacman.conf 缺少 [options] 段，或锁定配置中的托管标记无效。" \
            "pacman.conf has no [options] section, or its managed hold markers are invalid."
    fi
    install -m 0644 "$temporary_config" "$PACMAN_CONFIG" || die \
        "无法写入 Pacman 软件包锁定配置。" \
        "Unable to write the Pacman package hold configuration."
    log "已写入 Pacman 软件包锁定: ${PACMAN_CONFIG}" \
        "Wrote the Pacman package hold configuration: ${PACMAN_CONFIG}"
}

configure_package_holds() {
    ds_operation_phase holds
    case "$PACKAGE_MANAGER" in
        apt)
            configure_apt_holds
            ;;
        dnf)
            configure_dnf_holds
            ;;
        pacman)
            configure_pacman_holds "${MESA_PACKAGE_NAMES[@]}"
            ;;
        *)
            die "内部错误：无法为 ${PACKAGE_MANAGER} 配置软件包锁定。" \
                "Internal error: cannot configure package holds for ${PACKAGE_MANAGER}."
            ;;
    esac
}

install_arch_packages() {
    ds_operation_phase packages
    local pacman_config
    local entry
    local package_listing_file="$WORK_DIR/arch-package-files.list"
    local package_names_file="$WORK_DIR/arch-package-names.list"
    local -a package_files=()

    pacman_config="$WORK_DIR/pacman.conf"
    cp -p "$PACMAN_CONFIG" "$pacman_config"

    # Mesa Release 软件包有意不签名，因此仅在此临时 Pacman 配置中
    # 放宽签名策略。
    if grep -Eq '^[[:space:]]*#?[[:space:]]*SigLevel[[:space:]]*=' "$pacman_config"; then
        sed -i -E 's/^[[:space:]]*#?[[:space:]]*SigLevel[[:space:]]*=.*/SigLevel = Never/' "$pacman_config"
    elif grep -qE '^\[options\][[:space:]]*$' "$pacman_config"; then
        sed -i '/^\[options\][[:space:]]*$/a SigLevel = Never' "$pacman_config"
    else
        die "pacman.conf 缺少 [options] 段。" "pacman.conf has no [options] section."
    fi

    if ! tar -tf "$ARCHIVE_FILE" > "$package_listing_file"; then
        die "无法读取 Arch 下载包内容。" "Unable to read the Arch archive contents."
    fi
    while IFS= read -r entry; do
        [[ -n "$entry" ]] || continue
        entry="${entry#./}"
        case "$entry" in
            *.pkg.tar.*)
                package_files+=("$WORK_DIR/$entry")
                ;;
        esac
    done < "$package_listing_file"
    ((${#package_files[@]} > 0)) || die \
        "Arch 下载包中没有可安装的软件包。" "The Arch archive has no installable packages."
    if ! pacman -Qq -p "${package_files[@]}" | sort -u > "$package_names_file"; then
        die "无法读取 Arch Mesa 包名。" "Could not determine the Arch Mesa package names."
    fi
    [[ -s "$package_names_file" ]] || die \
        "无法读取 Arch Mesa 包名。" "Could not determine the Arch Mesa package names."
    mapfile -t MESA_PACKAGE_NAMES < "$package_names_file"
    ((${#MESA_PACKAGE_NAMES[@]} > 0)) || die \
        "无法读取 Arch Mesa 包名。" "Could not determine the Arch Mesa package names."

    log "正在安装 Arch GPU 初始化所需的 LLVM 22..." \
        "Installing LLVM 22 required for Arch GPU initialization..."
    pacman -S --noconfirm --needed llvm22

    log "正在安装 ${#package_files[@]} 个 Arch Mesa 包..." \
        "Installing ${#package_files[@]} Arch Mesa packages..."
    pacman --config "$pacman_config" -U --noconfirm "${package_files[@]}"
}

install_tar_gz() {
    ds_operation_phase packages
    log "正在解压 ${TARGET} Mesa 驱动..." "Extracting the ${TARGET} Mesa driver..."
    tar --extract --gzip --file "$ARCHIVE_FILE" --directory / \
        --no-same-owner --keep-directory-symlink
    ldconfig
}

media_install_error() {
    printf '[install-mesa] %s: %s\n' \
        "$(msg '错误' 'Error')" "$(msg "$1" "$2")" >&2
}

install_media_decode_driver() {
    ds_operation_phase driver
    if ! install -d -m 0755 "$MEDIA_DRIVER_INSTALL_DIR"; then
        media_install_error \
            "无法创建媒体解码驱动目录：${MEDIA_DRIVER_INSTALL_DIR}。" \
            "Unable to create the media decode driver directory: ${MEDIA_DRIVER_INSTALL_DIR}."
        return 1
    fi
    if ! MEDIA_DRIVER_TEMP_FILE="$(mktemp "${MEDIA_DRIVER_INSTALL_PATH}.tmp.XXXXXXXX")"; then
        MEDIA_DRIVER_TEMP_FILE=""
        media_install_error \
            "无法在目标目录创建媒体解码驱动临时文件。" \
            "Unable to create a temporary media decode driver in the destination directory."
        return 1
    fi
    if ! install -m 0644 "$MEDIA_DRIVER_FILE" "$MEDIA_DRIVER_TEMP_FILE"; then
        rm -f -- "$MEDIA_DRIVER_TEMP_FILE"
        MEDIA_DRIVER_TEMP_FILE=""
        media_install_error \
            "无法写入媒体解码驱动。" "Unable to write the media decode driver."
        return 1
    fi
    if ! mv -f -- "$MEDIA_DRIVER_TEMP_FILE" "$MEDIA_DRIVER_INSTALL_PATH"; then
        rm -f -- "$MEDIA_DRIVER_TEMP_FILE"
        MEDIA_DRIVER_TEMP_FILE=""
        media_install_error \
            "无法安装媒体解码驱动。" "Unable to install the media decode driver."
        return 1
    fi
    MEDIA_DRIVER_TEMP_FILE=""
    record_video_version
    log "已安装视频编解码驱动: ${MEDIA_DRIVER_INSTALL_PATH} (${MEDIA_RELEASE_TAG})" \
        "Installed video codec driver: ${MEDIA_DRIVER_INSTALL_PATH} (${MEDIA_RELEASE_TAG})"
    video_restart_notice
    return 0
}

is_elf_file() {
    local file="$1"
    local magic

    [[ -f "$file" && ! -L "$file" ]] || return 1
    magic="$(od -An -tx1 -N4 "$file" 2>/dev/null | tr -d '[:space:]')" || return 1
    [[ "$magic" == "7f454c46" ]]
}

collect_installed_shared_libraries() {
    local scope="${1:-all}"
    local entry path base
    local -a candidates=()

    if [[ "$scope" != media ]]; then
        if [[ "$PACKAGE_MANAGER" == pacman ]]; then
            if ((${#MESA_PACKAGE_NAMES[@]} > 0)); then
                while IFS= read -r path; do
                    [[ -n "$path" ]] || continue
                    base="${path##*/}"
                    case "$base" in
                        *.so|*.so.*)
                            is_elf_file "$path" && candidates+=("$path")
                            ;;
                    esac
                done < <(pacman -Qlq "${MESA_PACKAGE_NAMES[@]}" 2>/dev/null || true)
            fi
        elif [[ -n "$WORK_DIR" && -f "$WORK_DIR/archive.list" ]]; then
            while IFS= read -r entry; do
                entry="${entry#./}"
                [[ -n "$entry" && "$entry" != */ ]] || continue
                path="/$entry"
                base="${path##*/}"
                case "$base" in
                    *.so|*.so.*)
                        is_elf_file "$path" && candidates+=("$path")
                        ;;
                esac
            done < "$WORK_DIR/archive.list"
        fi
    fi

    if [[ -n "$MEDIA_DRIVER_INSTALL_PATH" ]] && is_elf_file "$MEDIA_DRIVER_INSTALL_PATH"; then
        candidates+=("$MEDIA_DRIVER_INSTALL_PATH")
    fi

    ((${#candidates[@]} > 0)) || return 0
    printf '%s\n' "${candidates[@]}" | LC_ALL=C sort -u
}

find_missing_shared_libraries() {
    local file soname
    local -a missing=()

    (($# > 0)) || return 0
    for file in "$@"; do
        while IFS= read -r soname; do
            [[ -n "$soname" ]] && missing+=("$soname")
        done < <(
            LC_ALL=C ldd "$file" 2>/dev/null | awk '
                /=>[[:space:]]+not found([[:space:]]|$)/ {
                    soname = $1
                    sub(/^[[:space:]]+/, "", soname)
                    sub(/^.*\//, "", soname)
                    if (soname != "") print soname
                }
            ' || true
        )
    done

    ((${#missing[@]} > 0)) || return 0
    printf '%s\n' "${missing[@]}" | LC_ALL=C sort -u
}

is_excluded_runtime_package() {
    local package="$1"
    local held

    [[ -n "$package" ]] || return 0
    case "$PACKAGE_MANAGER" in
        apt)
            case "$package" in
                libegl-mesa0|libgbm1|libgl1-mesa-dri|libglx-mesa0|mesa-libgallium|mesa-vulkan-drivers|systemd|systemd-*)
                    return 0
                    ;;
            esac
            ;;
        dnf)
            case "$package" in
                mesa*|systemd*|*-devel|*-debuginfo|*-debugsource)
                    return 0
                    ;;
            esac
            ;;
        pacman)
            case "$package" in
                systemd|systemd-libs|systemd-sysvcompat|kwin|xorg-xwayland|*-debug|lib32-*)
                    return 0
                    ;;
            esac
            for held in "${MESA_PACKAGE_NAMES[@]}"; do
                [[ "$package" == "$held" ]] && return 0
            done
            ;;
    esac
    return 1
}

apt_policy_state() {
    local package="$1"

    LC_ALL=C apt-cache policy "$package" 2>/dev/null | awk '
        /^[[:space:]]*Installed:[[:space:]]*/ { installed = $2 }
        /^[[:space:]]*Candidate:[[:space:]]*/ { candidate = $2 }
        END {
            if (candidate == "" || candidate == "(none)") exit 1
            if (installed == "" || installed == "(none)") print "uninstalled"
            else print "installed"
        }
    '
}

apt_candidates_for_soname() {
    local soname="$1"
    local stem version major base primary alt
    local -a candidates=()

    case "$soname" in
        libz.so.1)
            candidates+=(zlib1g)
            ;;
        libSPIRV-Tools*.so*)
            candidates+=(libspirv-tools0 spirv-tools)
            ;;
    esac

    if [[ "$soname" =~ ^libLLVM\.so\.([0-9]+) ]] || [[ "$soname" =~ ^libLLVM-([0-9]+)\.so ]]; then
        major="${BASH_REMATCH[1]}"
        candidates+=("libllvm${major}" "libllvm${major}t64")
    elif [[ "$soname" =~ ^libclang-cpp\.so\.([0-9]+) ]] || [[ "$soname" =~ ^libclang-cpp-([0-9]+)\.so ]]; then
        major="${BASH_REMATCH[1]}"
        candidates+=("libclang-cpp${major}" "libclang-cpp${major}t64")
    elif [[ "$soname" =~ ^libicu[^.]*\.so\.([0-9]+) ]]; then
        major="${BASH_REMATCH[1]}"
        candidates+=("libicu${major}" "libicu${major}t64")
    elif [[ "$soname" =~ ^libxml2\.so\.([0-9]+) ]]; then
        major="${BASH_REMATCH[1]}"
        candidates+=("libxml2-${major}" "libxml2-${major}t64" libxml2t64 libxml2)
    fi

    if [[ "$soname" == *.so.* ]]; then
        stem="${soname%.so.*}"
        version="${soname#*.so.}"
        major="${version%%.*}"
        base="${stem,,}"
        base="${base//_/-}"
        if [[ "$major" =~ ^[0-9]+$ ]]; then
            if [[ "$base" =~ [0-9]$ ]]; then
                primary="${base}-${major}"
                alt="${base}${major}"
            else
                primary="${base}${major}"
                alt="${base}-${major}"
            fi
            candidates+=("${primary}t64" "$primary" "${alt}t64" "$alt")
        fi
        if [[ "$version" == *.* ]]; then
            candidates+=("${base}-${version}" "${base}${version}")
        fi
        candidates+=("${base}t64" "$base")
    elif [[ "$soname" == *.so ]]; then
        stem="${soname%.so}"
        base="${stem,,}"
        base="${base//_/-}"
        candidates+=("${base}t64" "$base")
    fi

    ((${#candidates[@]} > 0)) || return 0
    printf '%s\n' "${candidates[@]}" | awk '!seen[$0]++'
}

resolve_apt_package_for_soname() {
    local soname="$1"
    local candidate state fallback_installed="" stem base escaped_base major version

    while IFS= read -r candidate; do
        [[ -n "$candidate" ]] || continue
        is_excluded_runtime_package "$candidate" && continue
        state="$(apt_policy_state "$candidate" || true)"
        if [[ "$state" == "uninstalled" ]]; then
            printf '%s\n' "$candidate"
            return 0
        elif [[ "$state" == "installed" && -z "$fallback_installed" ]]; then
            fallback_installed="$candidate"
        fi
    done < <(apt_candidates_for_soname "$soname")

    if command -v apt-file >/dev/null 2>&1; then
        if [[ "${RUNTIME_APT_FILE_UPDATED:-false}" != true ]]; then
            apt-file update >/dev/null 2>&1 || true
            RUNTIME_APT_FILE_UPDATED=true
        fi
        while IFS= read -r candidate; do
            [[ -n "$candidate" ]] || continue
            case "$candidate" in
                *-dev|*-dbg|*-dbgsym|*-doc) continue ;;
            esac
            is_excluded_runtime_package "$candidate" && continue
            state="$(apt_policy_state "$candidate" || true)"
            if [[ "$state" == "uninstalled" ]]; then
                printf '%s\n' "$candidate"
                return 0
            elif [[ "$state" == "installed" && -z "$fallback_installed" ]]; then
                fallback_installed="$candidate"
            fi
        done < <(
            LC_ALL=C apt-file search --fixed-string "/${soname}" 2>/dev/null | awk -v target="$soname" '
                {
                    colon = index($0, ":")
                    if (colon <= 1) next
                    pkg = substr($0, 1, colon - 1)
                    path = substr($0, colon + 1)
                    sub(/^[[:space:]]+/, "", path)
                    if (path == "/usr/lib/aarch64-linux-gnu/" target ||
                        path == "/lib/aarch64-linux-gnu/" target ||
                        path == "/usr/lib/" target ||
                        path == "/lib/" target) {
                        if (!seen[pkg]++) print pkg
                    }
                }
            ' || true
        )
    fi

    if [[ "$soname" == *.so.* ]]; then
        stem="${soname%.so.*}"
        version="${soname#*.so.}"
        major="${version%%.*}"
        base="${stem,,}"
        base="${base//_/-}"
        if [[ "$base" =~ ^[a-z0-9][a-z0-9.+-]*$ && "$major" =~ ^[0-9]+$ ]]; then
            escaped_base="$(printf '%s' "$base" | sed -E 's/[][(){}.^$*+?|\\]/\\&/g')"
            while IFS= read -r candidate; do
                [[ -n "$candidate" ]] || continue
                case "$candidate" in
                    *-dev|*-dbg|*-dbgsym|*-doc|*-common|*-bin|*-utils|*-tools) continue ;;
                esac
                is_excluded_runtime_package "$candidate" && continue
                state="$(apt_policy_state "$candidate" || true)"
                if [[ "$state" == "uninstalled" ]]; then
                    printf '%s\n' "$candidate"
                    return 0
                elif [[ "$state" == "installed" && -z "$fallback_installed" ]]; then
                    fallback_installed="$candidate"
                fi
            done < <(
                LC_ALL=C apt-cache search --names-only "^${escaped_base}" 2>/dev/null | awk -v base="$base" -v major="$major" '
                    {
                        pkg = $1
                        if (index(pkg, base) == 1 && index(pkg, major) > length(base)) {
                            if (!seen[pkg]++) print pkg
                        }
                    }
                ' || true
            )
        fi
    fi

    if [[ -n "$fallback_installed" ]]; then
        printf '%s\n' "$fallback_installed"
        return 0
    fi
    return 1
}

install_missing_libraries_apt() {
    local soname package
    local -a packages=()
    local -A seen_packages=()

    command -v apt-cache >/dev/null 2>&1 || die "未找到 apt-cache。" "apt-cache was not found."
    command -v apt-get >/dev/null 2>&1 || die "未找到 apt-get。" "apt-get was not found."

    if [[ "${RUNTIME_APT_UPDATED:-false}" != true ]]; then
        log "正在更新 APT 软件包索引以补全缺失的共享库..." \
            "Updating APT package indexes to resolve missing shared libraries..."
        DEBIAN_FRONTEND=noninteractive apt-get update || \
            log "警告：apt-get update 失败，将尝试使用现有索引继续解析。" \
                "Warning: apt-get update failed; attempting resolution with existing indexes."
        RUNTIME_APT_UPDATED=true
    fi

    for soname in "$@"; do
        package="$(resolve_apt_package_for_soname "$soname" || true)"
        if [[ -n "$package" ]]; then
            log "共享库 ${soname} -> 软件包 ${package}" \
                "Shared library ${soname} -> package ${package}"
            if [[ -z "${seen_packages[$package]+present}" ]]; then
                seen_packages["$package"]=1
                packages+=("$package")
            fi
        fi
    done

    ((${#packages[@]} > 0)) || return 1
    log "正在通过 APT 自动补全缺失的运行时依赖: ${packages[*]}" \
        "Installing missing runtime dependencies via APT: ${packages[*]}"
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${packages[@]}"
}

resolve_dnf_package_for_soname() {
    local soname="$1"
    local capability candidate

    for capability in \
        "${soname}()(64bit)" \
        "/usr/lib64/${soname}" \
        "/lib64/${soname}" \
        "$soname"; do
        while IFS= read -r candidate; do
            [[ -n "$candidate" ]] || continue
            is_excluded_runtime_package "$candidate" && continue
            printf '%s\n' "$candidate"
            return 0
        done < <(
            LC_ALL=C dnf repoquery --quiet --whatprovides "$capability" \
                --latest-limit=1 --queryformat '%{name}\n' 2>/dev/null || true
        )
    done
    return 1
}

install_missing_libraries_dnf() {
    local soname package
    local -a packages=()
    local -A seen_packages=()

    command -v dnf >/dev/null 2>&1 || die "未找到 dnf。" "dnf was not found."

    for soname in "$@"; do
        package="$(resolve_dnf_package_for_soname "$soname" || true)"
        if [[ -n "$package" ]]; then
            log "共享库 ${soname} -> 软件包 ${package}" \
                "Shared library ${soname} -> package ${package}"
            if [[ -z "${seen_packages[$package]+present}" ]]; then
                seen_packages["$package"]=1
                packages+=("$package")
            fi
        fi
    done

    ((${#packages[@]} > 0)) || return 1
    log "正在通过 DNF 自动补全缺失的运行时依赖: ${packages[*]}" \
        "Installing missing runtime dependencies via DNF: ${packages[*]}"
    dnf install -y --setopt=install_weak_deps=False --exclude='systemd*' "${packages[@]}"
}

resolve_pacman_package_for_soname() {
    local soname="$1"
    local query candidate major

    for query in "usr/lib/${soname}" "lib/${soname}"; do
        while IFS= read -r candidate; do
            candidate="${candidate#*/}"
            [[ -n "$candidate" ]] || continue
            is_excluded_runtime_package "$candidate" && continue
            printf '%s\n' "$candidate"
            return 0
        done < <(LC_ALL=C pacman -Fq "$query" 2>/dev/null || true)
    done

    if [[ "$soname" =~ ^libLLVM\.so\.([0-9]+) ]] || [[ "$soname" =~ ^libLLVM-([0-9]+)\.so ]]; then
        major="${BASH_REMATCH[1]}"
        for candidate in "llvm${major}-libs" "llvm-libs" "llvm${major}"; do
            is_excluded_runtime_package "$candidate" && continue
            if pacman -Si "$candidate" >/dev/null 2>&1; then
                printf '%s\n' "$candidate"
                return 0
            fi
        done
    fi
    return 1
}

install_missing_libraries_pacman() {
    local soname package
    local -a packages=()
    local -A seen_packages=()

    command -v pacman >/dev/null 2>&1 || die "未找到 pacman。" "pacman was not found."

    if [[ "${RUNTIME_PACMAN_FILES_SYNCED:-false}" != true ]]; then
        log "正在同步 Pacman 文件数据库以补全缺失的共享库..." \
            "Syncing Pacman file databases to resolve missing shared libraries..."
        pacman -Fy --noconfirm >/dev/null 2>&1 || \
            log "警告：pacman -Fy 同步失败，将尝试使用现有数据库继续解析。" \
                "Warning: pacman -Fy sync failed; attempting resolution with existing databases."
        RUNTIME_PACMAN_FILES_SYNCED=true
    fi

    for soname in "$@"; do
        package="$(resolve_pacman_package_for_soname "$soname" || true)"
        if [[ -n "$package" ]]; then
            log "共享库 ${soname} -> 软件包 ${package}" \
                "Shared library ${soname} -> package ${package}"
            if [[ -z "${seen_packages[$package]+present}" ]]; then
                seen_packages["$package"]=1
                packages+=("$package")
            fi
        fi
    done

    ((${#packages[@]} > 0)) || return 1
    log "正在通过 Pacman 自动补全缺失的运行时依赖: ${packages[*]}" \
        "Installing missing runtime dependencies via Pacman: ${packages[*]}"
    pacman -S --noconfirm --needed "${packages[@]}"
}

ensure_runtime_shared_libraries() {
    ds_operation_phase verify
    local scope="${1:-all}"
    local pass=0
    local max_passes=2
    local previous_missing="" current_missing=""
    local RUNTIME_APT_UPDATED=false
    local RUNTIME_APT_FILE_UPDATED=false
    local RUNTIME_PACMAN_FILES_SYNCED=false
    local -a shared_libraries=()
    local -a missing_libraries=()

    command -v ldconfig >/dev/null 2>&1 && ldconfig || true
    mapfile -t shared_libraries < <(collect_installed_shared_libraries "$scope")
    if ((${#shared_libraries[@]} == 0)); then
        return 0
    fi

    log "正在检查已安装驱动的共享库依赖 (${#shared_libraries[@]} 个库文件)..." \
        "Checking shared library dependencies for installed drivers (${#shared_libraries[@]} files)..."

    while true; do
        mapfile -t missing_libraries < <(find_missing_shared_libraries "${shared_libraries[@]}")
        if ((${#missing_libraries[@]} == 0)); then
            log "共享库依赖检查通过。" "Shared library dependency check passed."
            return 0
        fi

        current_missing="${missing_libraries[*]}"
        if ((pass >= max_passes)) || [[ "$current_missing" == "$previous_missing" ]]; then
            die "共享库依赖检查失败，以下共享库仍缺失：${current_missing}" \
                "Shared library dependency check failed; still missing: ${current_missing}"
        fi
        previous_missing="$current_missing"
        pass=$((pass + 1))

        log "检测到缺失的共享库，正在自动补全: ${current_missing}" \
            "Detected missing shared libraries; installing providers automatically: ${current_missing}"

        case "$PACKAGE_MANAGER" in
            apt)
                install_missing_libraries_apt "${missing_libraries[@]}" || die \
                    "无法通过 APT 自动补全缺失的共享库：${current_missing}" \
                    "Failed to automatically install missing shared libraries via APT: ${current_missing}"
                ;;
            dnf)
                install_missing_libraries_dnf "${missing_libraries[@]}" || die \
                    "无法通过 DNF 自动补全缺失的共享库：${current_missing}" \
                    "Failed to automatically install missing shared libraries via DNF: ${current_missing}"
                ;;
            pacman)
                install_missing_libraries_pacman "${missing_libraries[@]}" || die \
                    "无法通过 Pacman 自动补全缺失的共享库：${current_missing}" \
                    "Failed to automatically install missing shared libraries via Pacman: ${current_missing}"
                ;;
            *)
                die "内部错误：未知的软件包管理器 ${PACKAGE_MANAGER}。" \
                    "Internal error: unknown package manager ${PACKAGE_MANAGER}."
                ;;
        esac

        command -v ldconfig >/dev/null 2>&1 && ldconfig || true
    done
}

install_mesa() {
    log "正在准备 Mesa / 媒体解码驱动..." "Preparing Mesa / media decode drivers..."
    WORK_DIR="$(mktemp -d -t install-mesa.XXXXXXXX)" || die \
        "无法创建临时目录。" "Unable to create a temporary directory."
    chmod 0700 "$WORK_DIR" || die \
        "无法保护临时目录。" "Unable to secure the temporary directory."
    resolve_release_asset
    if [[ "$INSTALL_SCOPE" != mesa ]]; then
        resolve_media_decode_release
    fi
    if [[ "$INSTALL_SCOPE" == media ]]; then
        download_media_decode_driver
        install_media_decode_driver || die \
            "无法安装媒体解码驱动。" "Unable to install the media decode driver."
        ensure_runtime_shared_libraries media
        return 0
    fi
    if [[ "$CHOOSE_VERSION" == true ]]; then
        choose_mesa_version
    fi
    resolve_expected_archive_sha256
    DOWNLOAD_URL="$(download_url_for_source "$DOWNLOAD_SOURCE")" || die \
        "无法构造所选下载源的地址。" "Could not build the selected download-source URL."
    ARCHIVE_FILE="$WORK_DIR/$ARCHIVE_NAME"

    log "正在从 $(download_source_name "$DOWNLOAD_SOURCE") 下载 ${ARCHIVE_NAME}..." \
        "Downloading ${ARCHIVE_NAME} from $(download_source_name "$DOWNLOAD_SOURCE")..."
    download_file "$DOWNLOAD_URL" "$ARCHIVE_FILE" || die \
        "Mesa 驱动下载失败。" "The Mesa driver download failed."
    validate_archive_size "$ARCHIVE_FILE"
    if ! validate_release_asset_checksum "$ARCHIVE_FILE"; then
        die "下载的 ${ARCHIVE_NAME} 未通过 SHA-256 校验。" \
            "Downloaded ${ARCHIVE_NAME} failed SHA-256 verification."
    fi
    validate_archive_paths "$ARCHIVE_FILE"
    if [[ "$PACKAGE_MANAGER" == apt ]]; then
        legacy_compat_prepare_update || die \
            "无法为现有 droidspaces-turnip-icd 准备升级回滚快照。" \
            "Unable to prepare an upgrade rollback snapshot for the existing droidspaces-turnip-icd."
    fi
    if [[ "$INSTALL_SCOPE" == all ]]; then
        download_media_decode_driver
    fi

    # Mesa archives may replace the media driver at the same path. Preserve
    # the existing independent driver across the package transaction.
    [[ "$INSTALL_SCOPE" != mesa ]] || preserve_media

    case "$PACKAGE_MANAGER" in
        pacman)
            tar --extract --file "$ARCHIVE_FILE" --directory "$WORK_DIR" \
                --no-same-owner
            install_arch_packages
            ;;
        apt|dnf)
            install_tar_gz
            ;;
        *)
            die "内部错误：未知的软件包管理器 ${PACKAGE_MANAGER}。" \
                "Internal error: unknown package manager ${PACKAGE_MANAGER}."
            ;;
    esac
    configure_package_holds
    restore_preserved_media || die '无法恢复现有媒体驱动。' 'Could not restore the existing media driver.'
    if [[ "$INSTALL_SCOPE" == all ]]; then
        install_media_decode_driver || die \
            "无法安装媒体解码驱动。" "Unable to install the media decode driver."
    fi
    ensure_runtime_shared_libraries "$INSTALL_SCOPE"
    record_component_version "$(mesa_archive_version)"
    auto_register_adreno_manifest "$(mesa_archive_version)"
    if [[ "${LEGACY_COMPAT_ROLLBACK_ACTIVE:-false}" == true ]]; then
        legacy_compat_sync_after_mesa_change
    fi
}

require_gpu_common() {
    if ! declare -F gpu_cfg_manifest_dir >/dev/null 2>&1; then
        die "缺少 gpu-common.sh 共享库，无法执行通用 GPU 清单操作。" \
            "gpu-common.sh library is missing; cannot manage universal GPU manifests."
    fi
}

mali_can_write_directly() {
    (( EUID == 0 )) && return 0
    local prefix_root manifest_dir
    prefix_root="$(gpu_cfg_prefix_root)"
    manifest_dir="$(gpu_cfg_manifest_dir)"
    [[ "$prefix_root" != /opt/droidspaces/gpu && "$manifest_dir" != /usr/share/droidspaces/gpu ]]
}

cleanup_mali_staging() {
    if [[ -n "${MALI_STAGING_DIR:-}" && -d "$MALI_STAGING_DIR" ]]; then
        rm -rf -- "$MALI_STAGING_DIR" || true
    fi
    MALI_STAGING_DIR=""
}

validate_mali_provider_name() {
    case "$1" in
        adreno|mali-lfdevs|mali-alhkxsj) return 0 ;;
        *)
            die "不支持的隔离驱动提供方：$1（应为 adreno、mali-lfdevs 或 mali-alhkxsj）。" \
                "Unsupported isolated driver provider: $1 (expected adreno, mali-lfdevs or mali-alhkxsj)."
            ;;
    esac
}

isolated_provider_family() {
    case "$1" in
        adreno) printf 'adreno-kgsl' ;;
        mali-lfdevs|mali-alhkxsj) printf 'mali-kbase' ;;
        *) return 1 ;;
    esac
}

isolated_provider_default_version() {
    case "$1" in
        mali-alhkxsj) printf '20261218-2' ;;
        mali-lfdevs) printf 'pr153-c14ada1e' ;;
        *) return 1 ;;
    esac
}

validate_elf64_aarch64_file() {
    local file="$1"
    local elf_identity elf_type_and_machine
    [[ -f "$file" && ! -L "$file" ]] || return 1
    elf_identity="$(od -An -tx1 -N6 "$file" 2>/dev/null | tr -d '[:space:]')" || return 1
    elf_type_and_machine="$(od -An -tx1 -j16 -N4 "$file" 2>/dev/null | tr -d '[:space:]')" || return 1
    # ELF64 LSB (02 01) + ET_DYN (03 00) + EM_AARCH64 (b7 00)
    [[ "$elf_identity" == "7f454c460201" && "$elf_type_and_machine" == "0300b700" ]]
}

validate_deb_arm64() {
    local deb="$1" arch=''
    [[ -f "$deb" && ! -L "$deb" ]] || die "找不到 .deb 文件：$deb" "Missing .deb file: $deb"
    if command -v dpkg-deb >/dev/null 2>&1; then
        arch="$(dpkg-deb -f "$deb" Architecture 2>/dev/null || true)"
    else
        arch="$(python3 - "$deb" <<'PY'
import bz2, gzip, io, lzma, os, shutil, subprocess, sys, tarfile

def decompress_member(name, raw):
    if name.endswith(".gz"):
        return gzip.decompress(raw)
    if name.endswith(".xz"):
        return lzma.decompress(raw)
    if name.endswith(".bz2"):
        return bz2.decompress(raw)
    if name.endswith(".zst"):
        zstd_bin = shutil.which("zstd")
        if zstd_bin:
            return subprocess.check_output([zstd_bin, "-dc"], input=raw, stderr=subprocess.DEVNULL)
        unzstd_bin = shutil.which("unzstd")
        if unzstd_bin:
            return subprocess.check_output([unzstd_bin, "-c"], input=raw, stderr=subprocess.DEVNULL)
        try:
            import compression.zstd as zstd
            return zstd.decompress(raw)
        except Exception:
            sys.exit(1)
    if name.endswith(".tar"):
        return raw
    sys.exit(1)

def fail(_msg):
    sys.exit(1)

def ar_members(data):
    if not data.startswith(b"!<arch>\n"):
        fail("not an ar archive")
    pos = 8
    out = {}
    gnu_strtab = None
    while pos + 60 <= len(data):
        hdr = data[pos:pos + 60]
        if hdr[58:60] != b"`\n":
            fail("invalid ar header")
        size_raw = hdr[48:58].strip()
        if not size_raw or not all(48 <= b <= 57 for b in size_raw):
            fail("invalid ar member size")
        size = int(size_raw.decode("ascii"))
        data_start = pos + 60
        if data_start + size > len(data):
            fail("truncated ar member")
        member_data = data[data_start:data_start + size]
        pos = data_start + size + (size % 2)
        stripped = hdr[0:16].decode("ascii", "replace").strip()
        if stripped == "//":
            gnu_strtab = member_data
            continue
        if stripped in ("/", "/SYM64/"):
            continue
        if stripped.startswith("#1/"):
            len_txt = stripped[3:]
            if not len_txt or not all("0" <= c <= "9" for c in len_txt):
                fail("invalid BSD ar filename length")
            name_len = int(len_txt)
            if name_len == 0 or name_len > len(member_data):
                fail("invalid BSD ar filename length")
            name = member_data[:name_len].rstrip(b"\x00").decode("utf-8", "replace")
            if not name or "\x00" in name:
                fail("invalid BSD ar filename")
            member_data = member_data[name_len:]
        elif stripped.startswith("/"):
            off_txt = stripped[1:]
            if not off_txt or not all("0" <= c <= "9" for c in off_txt):
                fail("invalid GNU ar filename reference")
            if gnu_strtab is None:
                fail("missing GNU ar string table")
            off = int(off_txt)
            if off >= len(gnu_strtab):
                fail("invalid GNU ar filename offset")
            end = len(gnu_strtab)
            for sep in (b"\n", b"/", b"\x00"):
                idx = gnu_strtab.find(sep, off)
                if idx != -1 and idx < end:
                    end = idx
            name = gnu_strtab[off:end].decode("utf-8", "replace").strip()
            if not name:
                fail("empty GNU ar filename")
        else:
            name = stripped.rstrip("/")
            if not name:
                fail("empty ar member name")
        out[name] = member_data
    if pos < len(data):
        fail("truncated ar header")
    return out

with open(sys.argv[1], "rb") as fh:
    members = ar_members(fh.read())
ctrl = next((m for m in members if m.startswith("control.tar")), None)
if not ctrl:
    sys.exit(1)
tar_bytes = decompress_member(ctrl, members[ctrl])
with tarfile.open(fileobj=io.BytesIO(tar_bytes), mode="r:") as tf:
    for member in tf.getmembers():
        if member.isfile() and os.path.normpath(member.name) == "control":
            f = tf.extractfile(member)
            if f:
                for line in f.read().decode("utf-8", "replace").splitlines():
                    if line.startswith("Architecture:"):
                        print(line.split(":", 1)[1].strip())
                        sys.exit(0)
sys.exit(1)
PY
)" || arch=""
    fi
    [[ "$arch" == arm64 ]] || die \
        "拒绝非 ARM64 架构的 .deb 包：$deb（Architecture=${arch:-unknown}，要求 arm64）。" \
        "Refusing non-ARM64 .deb package: $deb (Architecture=${arch:-unknown}, expected arm64)."
}

validate_alhkxsj_dual_debs() {
    local -a debs=("$@")
    ((${#debs[@]} == 2)) || die \
        "mali-alhkxsj 需要同时提供 Vulkan 与 GL/Zink 两个 .deb 包（当前 ${#debs[@]} 个）。" \
        "mali-alhkxsj requires both Vulkan and GL/Zink .deb packages (got ${#debs[@]})."
    local report
    if ! report="$(python3 - "${debs[@]}" 2>&1 <<'PY'
import bz2, gzip, hashlib, io, lzma, os, re, shutil, subprocess, sys, tarfile

def fail(msg):
    raise SystemExit(msg)

def decompress_member(name, raw):
    if name.endswith(".gz"):
        return gzip.decompress(raw)
    if name.endswith(".xz"):
        return lzma.decompress(raw)
    if name.endswith(".bz2"):
        return bz2.decompress(raw)
    if name.endswith(".zst"):
        zstd_bin = shutil.which("zstd")
        if zstd_bin:
            return subprocess.check_output([zstd_bin, "-dc"], input=raw, stderr=subprocess.DEVNULL)
        unzstd_bin = shutil.which("unzstd")
        if unzstd_bin:
            return subprocess.check_output([unzstd_bin, "-c"], input=raw, stderr=subprocess.DEVNULL)
        try:
            import compression.zstd as zstd
            return zstd.decompress(raw)
        except Exception:
            fail("cannot decompress zstd deb member")
    if name.endswith(".tar"):
        return raw
    fail(f"unsupported deb member compression: {name}")

def ar_members(data):
    if not data.startswith(b"!<arch>\n"):
        fail("not an ar archive")
    pos = 8
    out = {}
    gnu_strtab = None
    while pos + 60 <= len(data):
        hdr = data[pos:pos + 60]
        if hdr[58:60] != b"`\n":
            fail("invalid ar header")
        size_raw = hdr[48:58].strip()
        if not size_raw or not all(48 <= b <= 57 for b in size_raw):
            fail("invalid ar member size")
        size = int(size_raw.decode("ascii"))
        data_start = pos + 60
        if data_start + size > len(data):
            fail("truncated ar member")
        member_data = data[data_start:data_start + size]
        pos = data_start + size + (size % 2)
        stripped = hdr[0:16].decode("ascii", "replace").strip()
        if stripped == "//":
            gnu_strtab = member_data
            continue
        if stripped in ("/", "/SYM64/"):
            continue
        if stripped.startswith("#1/"):
            len_txt = stripped[3:]
            if not len_txt or not all("0" <= c <= "9" for c in len_txt):
                fail("invalid BSD ar filename length")
            name_len = int(len_txt)
            if name_len == 0 or name_len > len(member_data):
                fail("invalid BSD ar filename length")
            name = member_data[:name_len].rstrip(b"\x00").decode("utf-8", "replace")
            if not name or "\x00" in name:
                fail("invalid BSD ar filename")
            member_data = member_data[name_len:]
        elif stripped.startswith("/"):
            off_txt = stripped[1:]
            if not off_txt or not all("0" <= c <= "9" for c in off_txt):
                fail("invalid GNU ar filename reference")
            if gnu_strtab is None:
                fail("missing GNU ar string table")
            off = int(off_txt)
            if off >= len(gnu_strtab):
                fail("invalid GNU ar filename offset")
            end = len(gnu_strtab)
            for sep in (b"\n", b"/", b"\x00"):
                idx = gnu_strtab.find(sep, off)
                if idx != -1 and idx < end:
                    end = idx
            name = gnu_strtab[off:end].decode("utf-8", "replace").strip()
            if not name:
                fail("empty GNU ar filename")
        else:
            name = stripped.rstrip("/")
            if not name:
                fail("empty ar member name")
        out[name] = member_data
    if pos < len(data):
        fail("truncated ar header")
    return out

def parse_control(raw):
    fields, last = {}, None
    for line in raw.decode("utf-8", "replace").splitlines():
        if line.startswith(" ") and last is not None:
            fields[last] += "\n" + line.strip()
        elif ":" in line:
            key, val = line.split(":", 1)
            last = key.strip()
            if not last or last in fields:
                fail("malformed or duplicate control field")
            fields[last] = val.strip()
    return fields

def strip_outer_brackets(text, open_ch, close_ch, package):
    out = []
    depth = 0
    paren_depth = 0
    for ch in text:
        if ch == "(" and depth == 0:
            paren_depth += 1
            out.append(ch)
        elif ch == ")" and depth == 0:
            if paren_depth == 0:
                fail(f"{package}: malformed dependency clause: {text}")
            paren_depth -= 1
            out.append(ch)
        elif paren_depth == 0 and ch == open_ch:
            depth += 1
        elif paren_depth == 0 and ch == close_ch:
            if depth == 0:
                fail(f"{package}: malformed dependency clause: {text}")
            depth -= 1
        elif depth == 0:
            out.append(ch)
    if depth != 0 or paren_depth != 0:
        fail(f"{package}: malformed dependency clause: {text}")
    return "".join(out)

def validate_depends(package, text):
    text = " ".join(text.split())
    if not text:
        return
    for raw_clause in text.split(","):
        raw_clause = raw_clause.strip()
        if not raw_clause:
            fail(f"{package}: empty dependency clause")
        for alt in raw_clause.split("|"):
            clause = alt.strip()
            if not clause:
                fail(f"{package}: empty dependency alternative")
            clause = strip_outer_brackets(clause, "[", "]", package)
            clause = strip_outer_brackets(clause, "<", ">", package).strip()
            m = re.match(
                r"^([a-z0-9][a-z0-9+.-]+)(:[a-z0-9-]+)?\s*"
                r"(?:\((<<|<=|=|>=|>>|<|>)\s*([A-Za-z0-9.+:~_-]+)\))?$",
                clause,
            )
            if not m:
                fail(f"{package}: malformed dependency clause: {clause}")
            dep = m.group(1)
            if dep == package:
                fail(f"{package}: package depends on itself")

rows = []
for deb in sys.argv[1:]:
    try:
        raw_deb = open(deb, "rb").read()
    except OSError as exc:
        fail(f"{deb}: {exc}")
    members = ar_members(raw_deb)
    ctrl_name = next((n for n in members if n.startswith("control.tar")), None)
    data_name = next((n for n in members if n.startswith("data.tar")), None)
    if not ctrl_name or not data_name:
        fail(f"{deb}: missing control.tar or data.tar")
    try:
        ctrl_tar = tarfile.open(fileobj=io.BytesIO(decompress_member(ctrl_name, members[ctrl_name])), mode="r:")
    except Exception as exc:
        fail(f"{deb}: invalid control archive: {exc}")
    control_raw = None
    with ctrl_tar:
        for member in ctrl_tar.getmembers():
            if os.path.basename(member.name) == "control" and member.isfile():
                control_raw = ctrl_tar.extractfile(member).read()
                break
    if control_raw is None:
        fail(f"{deb}: missing control file")
    fields = parse_control(control_raw)
    package = fields.get("Package", "")
    version = fields.get("Version", "")
    arch = fields.get("Architecture", "")
    depends = fields.get("Depends", "")
    if not package or not re.match(r"^[a-z0-9][a-z0-9+.-]+$", package):
        fail(f"{deb}: invalid Package field: {package!r}")
    if not re.match(r"^[0-9A-Za-z][0-9A-Za-z.+:~_-]{0,63}$", version):
        fail(f"{deb}: invalid Version field: {version!r}")
    if arch != "arm64":
        fail(f"{deb}: Architecture must be arm64, got {arch!r}")
    validate_depends(package, depends)
    try:
        data_tar = tarfile.open(fileobj=io.BytesIO(decompress_member(data_name, members[data_name])), mode="r:")
    except Exception as exc:
        fail(f"{deb}: invalid data archive: {exc}")
    names = []
    with data_tar:
        for member in data_tar.getmembers():
            if not (member.isfile() or member.issym()):
                continue
            rel = member.name
            while rel.startswith("./"):
                rel = rel[2:]
            rel = rel.lstrip("/")
            if not rel or ".." in rel.split("/"):
                fail(f"{deb}: unsafe payload path: {member.name}")
            names.append(rel)
    has_vk_icd = False
    has_vk_lib = False
    has_gl = False
    for rel in names:
        base = os.path.basename(rel)
        rooted = "/" + rel
        if re.search(r"/vulkan/icd\.d/[^/]+\.json$", rooted):
            has_vk_icd = True
        if re.match(r"^libvulkan[^/]*\.so(\.[0-9]+)*$", base):
            has_vk_lib = True
        if ("/dri/" in rooted or base.startswith(("libEGL_mesa", "libGLX_mesa", "libgbm"))) and \
                re.match(r"^.+\.so(\.[0-9]+)*$", base):
            has_gl = True
    if has_vk_icd and has_vk_lib:
        role = "vulkan"
        if has_gl:
            fail(f"{deb}: package mixes Vulkan and GL/Zink payloads")
    elif has_vk_icd or has_vk_lib:
        fail(f"{deb}: incomplete Vulkan package (requires both ICD JSON and libvulkan driver)")
    elif has_gl:
        role = "gl"
    else:
        fail(f"{deb}: unrecognized Mali package role (neither Vulkan ICD nor GL/Zink payload)")
    sha = hashlib.sha256(raw_deb).hexdigest()
    rows.append((role, package, version, arch, " ".join(depends.split()), sha, os.path.abspath(deb)))

vk = [r for r in rows if r[0] == "vulkan"]
gl = [r for r in rows if r[0] == "gl"]
if len(vk) != 1 or len(gl) != 1:
    fail("mali-alhkxsj requires exactly one Vulkan package and one GL/Zink package")
if vk[0][1] == gl[0][1]:
    fail("Vulkan and GL/Zink packages must have distinct Package names")
if vk[0][2] != gl[0][2]:
    fail(f"Vulkan/GL package version mismatch: {vk[0][2]} vs {gl[0][2]}")
for row in (vk[0], gl[0]):
    print("\x1f".join(row))
PY
    )"; then
        die "mali-alhkxsj 双包校验失败：${report}" \
            "mali-alhkxsj dual-package validation failed: ${report}"
    fi

    local role pkg ver arch deps sha path
    local vk_path='' gl_path='' vk_sha='' gl_sha='' vk_ver='' gl_ver=''
    local -a rows=()
    while IFS=$'\x1f' read -r role pkg ver arch deps sha path; do
        [[ -n "$role" ]] || continue
        rows+=("$role")
        case "$role" in
            vulkan)
                [[ -z "$vk_path" ]] || die "mali-alhkxsj 提供了多个 Vulkan 包。" "mali-alhkxsj provides multiple Vulkan packages."
                vk_path="$path"; vk_sha="$sha"; vk_ver="$ver"
                ;;
            gl)
                [[ -z "$gl_path" ]] || die "mali-alhkxsj 提供了多个 GL/Zink 包。" "mali-alhkxsj provides multiple GL/Zink packages."
                gl_path="$path"; gl_sha="$sha"; gl_ver="$ver"
                ;;
            *) die "mali-alhkxsj 包含未知包角色：${role}" "mali-alhkxsj contains unknown package role: ${role}" ;;
        esac
    done <<< "$report"
    [[ -n "$vk_path" && -n "$gl_path" ]] || die \
        "mali-alhkxsj 缺少 Vulkan 或 GL/Zink 包。" "mali-alhkxsj is missing the Vulkan or GL/Zink package."
    [[ "$vk_ver" == "$gl_ver" ]] || die \
        "mali-alhkxsj 的 Vulkan 包版本（${vk_ver}）与 GL/Zink 包版本（${gl_ver}）不一致。" \
        "mali-alhkxsj Vulkan package version (${vk_ver}) does not match GL/Zink package version (${gl_ver})."
    MALI_ORDERED_DEBS=("$vk_path" "$gl_path")
    MALI_DEB_SOURCE_VERSION="$vk_ver"
    MALI_SOURCE_SHA256="sha256:${vk_sha}:${gl_sha}"
}

isolated_payload_trees_identical() {
    local staging="$1" existing="$2"
    python3 - "$staging" "$existing" <<'PY'
import hashlib, os, stat, sys

def snapshot(root):
    out = {}
    for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
        for name in list(dirnames) + list(filenames):
            path = os.path.join(dirpath, name)
            rel = os.path.relpath(path, root)
            if os.path.islink(path):
                out[rel] = ("symlink", os.readlink(path))
            elif os.path.isdir(path):
                continue
            elif os.path.isfile(path):
                digest = hashlib.sha256()
                with open(path, "rb") as fh:
                    for chunk in iter(lambda: fh.read(1024 * 1024), b""):
                        digest.update(chunk)
                out[rel] = ("file", stat.S_IMODE(os.lstat(path).st_mode), digest.hexdigest())
            else:
                out[rel] = ("other", None)
    return out

try:
    left = snapshot(sys.argv[1])
    right = snapshot(sys.argv[2])
except OSError:
    sys.exit(2)
sys.exit(0 if left == right else 1)
PY
}

mali_install_rollback_tx() {
    local manifest_file="$1" selected_file="$2" policy_file="$3" snap_dir="$4"
    local final_prefix="$5" backup_prefix="$6" prefix_installed="$7"
    local candidate_manifest="$8" restore_media="${9:-false}"
    gpu_rollback_snapshot "$manifest_file" "$snap_dir" manifest || true
    gpu_rollback_snapshot "$selected_file" "$snap_dir" selected || true
    gpu_rollback_snapshot "$policy_file" "$snap_dir" policy || true
    [[ -z "$candidate_manifest" ]] || rm -f -- "$candidate_manifest" || true
    if [[ "$prefix_installed" == true ]]; then
        rm -rf -- "$final_prefix" || true
    fi
    if [[ -n "$backup_prefix" && -d "$backup_prefix" ]]; then
        mv -Tf -- "$backup_prefix" "$final_prefix" || true
    fi
    if [[ "$restore_media" == true ]]; then
        if restore_preserved_media; then
            MEDIA_RESTORE_PENDING=false
            [[ -z "$MEDIA_PRESERVED_DIR" ]] || rm -rf -- "$MEDIA_PRESERVED_DIR" || true
        else
            printf '[install-mesa] %s\n' "$(msg \
                "警告：原媒体解码驱动恢复失败，备份保留在 ${MEDIA_PRESERVED_FILE:-<unset>}。" \
                "Warning: failed to restore the previous media decode driver; backup retained at ${MEDIA_PRESERVED_FILE:-<unset>}.")" >&2
        fi
    fi
}

verify_extracted_symlinks() {
    local root="$1" allow_abs="${2:-true}"
    local err_msg
    if ! err_msg="$(python3 - "$root" "$allow_abs" 2>&1 <<'PY'
import errno, os, sys

root_real = os.path.realpath(sys.argv[1])
allow_abs = sys.argv[2] == "true"

def fail(msg):
    raise SystemExit(msg)

def resolve_in_root(target_path, max_links=40):
    rel = os.path.relpath(target_path, root_real)
    if rel == ".." or rel.startswith(".." + os.sep):
        fail(f"path escapes root: {target_path}")
    parts = [] if rel == "." else [p for p in rel.split(os.sep) if p and p != "."]
    cur = root_real
    links_followed = 0
    used_abs = False
    while parts:
        part = parts.pop(0)
        if not part or part == ".":
            continue
        if part == "..":
            if cur == root_real:
                fail(f"symlink escapes root: {target_path}")
            cur = os.path.dirname(cur)
            continue
        nxt = os.path.join(cur, part)
        if os.path.islink(nxt):
            links_followed += 1
            if links_followed > max_links:
                fail(f"symlink loop or excessive depth: {target_path}")
            raw = os.readlink(nxt)
            if not raw or "\x00" in raw:
                fail(f"unsafe symlink: {nxt}")
            if os.path.isabs(raw):
                if not allow_abs:
                    fail(f"unexpected absolute symlink: {nxt} -> {raw}")
                if ".." in raw.split("/") or raw == "/":
                    fail(f"unsafe absolute symlink: {nxt} -> {raw}")
                used_abs = True
                cur = root_real
                new_parts = [p for p in raw.lstrip("/").split("/") if p and p != "."]
                parts = new_parts + parts
            else:
                new_parts = [p for p in raw.split("/") if p and p != "."]
                parts = new_parts + parts
        else:
            cur = nxt
    if cur != root_real and not cur.startswith(root_real + os.sep):
        fail(f"resolved path escapes root: {target_path} -> {cur}")
    return cur, used_abs

for dirpath, dirnames, filenames in os.walk(root_real, followlinks=False):
    for name in list(dirnames) + list(filenames):
        path = os.path.join(dirpath, name)
        if not os.path.islink(path):
            continue
        _, used_abs = resolve_in_root(path)
        if not used_abs:
            try:
                os.stat(path)
            except OSError as exc:
                if exc.errno == errno.ELOOP:
                    fail(f"symlink loop or excessive depth: {path}")
            real = os.path.realpath(path)
            if real != root_real and not real.startswith(root_real + os.sep):
                fail(f"symlink realpath escapes root: {path} -> {real}")
PY
    )"; then
        die "解包产物包含逃逸或循环软链接：${err_msg}" \
            "Extracted payload contains an escaping or cyclic symlink: ${err_msg}"
    fi
}

extract_deb_to_dir() {
    local deb="$1" dest="$2"
    if command -v dpkg-deb >/dev/null 2>&1; then
        dpkg-deb -x "$deb" "$dest"
        verify_extracted_symlinks "$dest" true
    else
        local err_msg
        if ! err_msg="$(python3 - "$deb" "$dest" 2>&1 <<'PY'
import bz2, errno, gzip, io, lzma, os, shutil, subprocess, sys, tarfile

deb, dest = sys.argv[1], sys.argv[2]
dest_real = os.path.realpath(dest)

def fail(msg):
    raise SystemExit(msg)

def decompress_member(name, raw):
    if name.endswith(".gz"):
        return gzip.decompress(raw)
    if name.endswith(".xz"):
        return lzma.decompress(raw)
    if name.endswith(".bz2"):
        return bz2.decompress(raw)
    if name.endswith(".zst"):
        zstd_bin = shutil.which("zstd")
        if zstd_bin:
            return subprocess.check_output([zstd_bin, "-dc"], input=raw, stderr=subprocess.DEVNULL)
        unzstd_bin = shutil.which("unzstd")
        if unzstd_bin:
            return subprocess.check_output([unzstd_bin, "-c"], input=raw, stderr=subprocess.DEVNULL)
        try:
            import compression.zstd as zstd
            return zstd.decompress(raw)
        except Exception:
            fail("cannot decompress zstd deb member")
    if name.endswith(".tar"):
        return raw
    fail(f"unsupported deb member compression: {name}")

def ar_members(data):
    if not data.startswith(b"!<arch>\n"):
        fail("not an ar archive")
    pos = 8
    out = {}
    gnu_strtab = None
    while pos + 60 <= len(data):
        hdr = data[pos:pos + 60]
        if hdr[58:60] != b"`\n":
            fail("invalid ar header")
        size_raw = hdr[48:58].strip()
        if not size_raw or not all(48 <= b <= 57 for b in size_raw):
            fail("invalid ar member size")
        size = int(size_raw.decode("ascii"))
        data_start = pos + 60
        if data_start + size > len(data):
            fail("truncated ar member")
        member_data = data[data_start:data_start + size]
        pos = data_start + size + (size % 2)
        stripped = hdr[0:16].decode("ascii", "replace").strip()
        if stripped == "//":
            gnu_strtab = member_data
            continue
        if stripped in ("/", "/SYM64/"):
            continue
        if stripped.startswith("#1/"):
            len_txt = stripped[3:]
            if not len_txt or not all("0" <= c <= "9" for c in len_txt):
                fail("invalid BSD ar filename length")
            name_len = int(len_txt)
            if name_len == 0 or name_len > len(member_data):
                fail("invalid BSD ar filename length")
            name = member_data[:name_len].rstrip(b"\x00").decode("utf-8", "replace")
            if not name or "\x00" in name:
                fail("invalid BSD ar filename")
            member_data = member_data[name_len:]
        elif stripped.startswith("/"):
            off_txt = stripped[1:]
            if not off_txt or not all("0" <= c <= "9" for c in off_txt):
                fail("invalid GNU ar filename reference")
            if gnu_strtab is None:
                fail("missing GNU ar string table")
            off = int(off_txt)
            if off >= len(gnu_strtab):
                fail("invalid GNU ar filename offset")
            end = len(gnu_strtab)
            for sep in (b"\n", b"/", b"\x00"):
                idx = gnu_strtab.find(sep, off)
                if idx != -1 and idx < end:
                    end = idx
            name = gnu_strtab[off:end].decode("utf-8", "replace").strip()
            if not name:
                fail("empty GNU ar filename")
        else:
            name = stripped.rstrip("/")
            if not name:
                fail("empty ar member name")
        out[name] = member_data
    if pos < len(data):
        fail("truncated ar header")
    return out

def resolve_in_root(root_real, target_path, allow_abs=True, max_links=40):
    rel = os.path.relpath(target_path, root_real)
    if rel == ".." or rel.startswith(".." + os.sep):
        fail(f"path escapes root in deb: {target_path}")
    parts = [] if rel == "." else [p for p in rel.split(os.sep) if p and p != "."]
    cur = root_real
    links_followed = 0
    used_abs = False
    while parts:
        part = parts.pop(0)
        if not part or part == ".":
            continue
        if part == "..":
            if cur == root_real:
                fail(f"symlink escapes root in deb: {target_path}")
            cur = os.path.dirname(cur)
            continue
        nxt = os.path.join(cur, part)
        if os.path.islink(nxt):
            links_followed += 1
            if links_followed > max_links:
                fail(f"symlink loop or excessive depth in deb: {target_path}")
            raw = os.readlink(nxt)
            if not raw or "\x00" in raw:
                fail(f"unsafe symlink in deb: {nxt}")
            if os.path.isabs(raw):
                if not allow_abs:
                    fail(f"unexpected absolute symlink in deb: {nxt} -> {raw}")
                if ".." in raw.split("/") or raw == "/":
                    fail(f"unsafe absolute symlink in deb: {nxt} -> {raw}")
                used_abs = True
                cur = root_real
                new_parts = [p for p in raw.lstrip("/").split("/") if p and p != "."]
                parts = new_parts + parts
            else:
                new_parts = [p for p in raw.split("/") if p and p != "."]
                parts = new_parts + parts
        else:
            cur = nxt
    if cur != root_real and not cur.startswith(root_real + os.sep):
        fail(f"resolved path escapes root in deb: {target_path} -> {cur}")
    return cur, used_abs

def verify_symlinks(root_real):
    for dirpath, dirnames, filenames in os.walk(root_real, followlinks=False):
        for name in list(dirnames) + list(filenames):
            path = os.path.join(dirpath, name)
            if not os.path.islink(path):
                continue
            _, used_abs = resolve_in_root(root_real, path, allow_abs=True)
            if not used_abs:
                try:
                    os.stat(path)
                except OSError as exc:
                    if exc.errno == errno.ELOOP:
                        fail(f"symlink loop or excessive depth in deb: {path}")
                real = os.path.realpath(path)
                if real != root_real and not real.startswith(root_real + os.sep):
                    fail(f"symlink realpath escapes root in deb: {path} -> {real}")

def ensure_safe_dir(root_real, rel_dir):
    cur = root_real
    for part in rel_dir.split("/"):
        if not part or part == ".":
            continue
        cur = os.path.join(cur, part)
        if os.path.islink(cur):
            fail(f"refusing to traverse symlink directory in deb: {rel_dir}")
        if not os.path.exists(cur):
            os.mkdir(cur, 0o755)
        elif not os.path.isdir(cur):
            fail(f"non-directory path component in deb: {rel_dir}")
    return cur

def safe_rel(raw_name, is_dir):
    if not raw_name or "\x00" in raw_name or raw_name.startswith("/"):
        fail(f"unsafe path in deb: {raw_name}")
    if ".." in raw_name.split("/"):
        fail(f"unsafe path in deb: {raw_name}")
    rel = raw_name
    while rel.startswith("./"):
        rel = rel[2:]
    rel = rel.rstrip("/")
    if rel in ("", "."):
        if is_dir:
            return ""
        fail(f"unsafe root entry in deb: {raw_name}")
    target = os.path.normpath(os.path.join(dest_real, rel))
    if not target.startswith(dest_real + os.sep):
        fail(f"unsafe path in deb: {raw_name}")
    return rel

try:
    with open(deb, "rb") as fh:
        members = ar_members(fh.read())
except OSError as exc:
    fail(f"cannot read deb: {exc}")

data_name = next((m for m in members if m.startswith("data.tar")), None)
if not data_name:
    fail("missing data.tar in deb")
try:
    tar_bytes = decompress_member(data_name, members[data_name])
except Exception as exc:
    fail(f"failed to decompress {data_name}: {exc}")

with tarfile.open(fileobj=io.BytesIO(tar_bytes), mode="r:") as tf:
    entries = tf.getmembers()
    if not entries:
        fail("empty data.tar in deb")
    validated = []
    for m in entries:
        if not (m.isdir() or m.isreg() or m.issym() or m.islnk()):
            fail(f"unsupported special file in deb: {m.name}")
        rel = safe_rel(m.name, m.isdir())
        if not rel:
            continue
        target = os.path.normpath(os.path.join(dest_real, rel))
        if m.issym():
            link = m.linkname
            if not link or "\x00" in link:
                fail(f"unsafe symlink in deb: {m.name}")
            if os.path.isabs(link):
                if ".." in link.split("/") or link == "/":
                    fail(f"unsafe absolute symlink in deb: {m.name} -> {link}")
            else:
                resolved = os.path.normpath(os.path.join(os.path.dirname(target), link))
                if resolved != dest_real and not resolved.startswith(dest_real + os.sep):
                    fail(f"escaping symlink in deb: {m.name} -> {link}")
        elif m.islnk():
            link = m.linkname
            if not link or "\x00" in link or link.startswith("/") or ".." in link.split("/"):
                fail(f"unsafe hardlink in deb: {m.name} -> {link}")
            link_rel = link
            while link_rel.startswith("./"):
                link_rel = link_rel[2:]
            link_target = os.path.normpath(os.path.join(dest_real, link_rel))
            if not link_target.startswith(dest_real + os.sep):
                fail(f"escaping hardlink in deb: {m.name} -> {link}")
        validated.append((m, rel, target))

    for m, rel, target in validated:
        if m.isdir():
            ensure_safe_dir(dest_real, rel)
        elif m.isreg():
            ensure_safe_dir(dest_real, os.path.dirname(rel))
            if os.path.lexists(target):
                if os.path.isdir(target) and not os.path.islink(target):
                    fail(f"cannot overwrite directory with file in deb: {rel}")
                os.unlink(target)
            src = tf.extractfile(m)
            if src is None:
                fail(f"cannot read file in deb: {m.name}")
            fd = os.open(target, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o644)
            try:
                with os.fdopen(fd, "wb") as out_fh:
                    shutil.copyfileobj(src, out_fh)
            finally:
                src.close()
            os.chmod(target, (m.mode & 0o755) | 0o600)
        elif m.issym():
            ensure_safe_dir(dest_real, os.path.dirname(rel))
            if os.path.lexists(target):
                if os.path.isdir(target) and not os.path.islink(target):
                    fail(f"cannot overwrite directory with symlink in deb: {rel}")
                os.unlink(target)
            os.symlink(m.linkname, target)
        elif m.islnk():
            ensure_safe_dir(dest_real, os.path.dirname(rel))
            link_rel = m.linkname
            while link_rel.startswith("./"):
                link_rel = link_rel[2:]
            link_target = os.path.normpath(os.path.join(dest_real, link_rel))
            if not os.path.lexists(link_target) or os.path.islink(link_target) or not os.path.isfile(link_target):
                fail(f"invalid hardlink target in deb: {m.name} -> {m.linkname}")
            if not os.path.realpath(link_target).startswith(dest_real + os.sep):
                fail(f"escaping hardlink target in deb: {m.name} -> {m.linkname}")
            if os.path.lexists(target):
                if os.path.isdir(target) and not os.path.islink(target):
                    fail(f"cannot overwrite directory with hardlink in deb: {rel}")
                os.unlink(target)
            os.link(link_target, target)

verify_symlinks(dest_real)
PY
        )"; then
            die "无法解包 .deb 文件（${deb}）：${err_msg}" \
                "Failed to extract .deb package (${deb}): ${err_msg}"
        fi
    fi
}

extract_mali_tarball_to_dir() {
    local archive="$1" dest="$2"
    local err_msg
    if ! err_msg="$(python3 - "$archive" "$dest" 2>&1 <<'PY'
import errno, os, re, shutil, subprocess, sys, tarfile, tempfile

archive, dest = sys.argv[1], sys.argv[2]
dest_real = os.path.realpath(dest)
ARCH_META_FILES = {".PKGINFO", ".BUILDINFO", ".MTREE", ".INSTALL", ".CHANGELOG"}
ARCH_PKG_RE = re.compile(r"\.pkg\.tar(?:\.(?:zst|xz|gz|bz2))?$", re.IGNORECASE)

def fail(msg):
    raise SystemExit(msg)

def resolve_in_root(root_real, target_path, allow_abs=True, max_links=40):
    rel = os.path.relpath(target_path, root_real)
    if rel == ".." or rel.startswith(".." + os.sep):
        fail(f"path escapes root in archive: {target_path}")
    parts = [] if rel == "." else [p for p in rel.split(os.sep) if p and p != "."]
    cur = root_real
    links_followed = 0
    used_abs = False
    while parts:
        part = parts.pop(0)
        if not part or part == ".":
            continue
        if part == "..":
            if cur == root_real:
                fail(f"symlink escapes root in archive: {target_path}")
            cur = os.path.dirname(cur)
            continue
        nxt = os.path.join(cur, part)
        if os.path.islink(nxt):
            links_followed += 1
            if links_followed > max_links:
                fail(f"symlink loop or excessive depth in archive: {target_path}")
            raw = os.readlink(nxt)
            if not raw or "\x00" in raw:
                fail(f"unsafe symlink in archive: {nxt}")
            if os.path.isabs(raw):
                if not allow_abs:
                    fail(f"unexpected absolute symlink in archive: {nxt} -> {raw}")
                if ".." in raw.split("/") or raw == "/":
                    fail(f"unsafe absolute symlink in archive: {nxt} -> {raw}")
                used_abs = True
                cur = root_real
                new_parts = [p for p in raw.lstrip("/").split("/") if p and p != "."]
                parts = new_parts + parts
            else:
                new_parts = [p for p in raw.split("/") if p and p != "."]
                parts = new_parts + parts
        else:
            cur = nxt
    if cur != root_real and not cur.startswith(root_real + os.sep):
        fail(f"resolved path escapes root in archive: {target_path} -> {cur}")
    return cur, used_abs

def verify_symlinks(root_real):
    for dirpath, dirnames, filenames in os.walk(root_real, followlinks=False):
        for name in list(dirnames) + list(filenames):
            path = os.path.join(dirpath, name)
            if not os.path.islink(path):
                continue
            _, used_abs = resolve_in_root(root_real, path, allow_abs=True)
            if not used_abs:
                try:
                    os.stat(path)
                except OSError as exc:
                    if exc.errno == errno.ELOOP:
                        fail(f"symlink loop or excessive depth in archive: {path}")
                real = os.path.realpath(path)
                if real != root_real and not real.startswith(root_real + os.sep):
                    fail(f"symlink realpath escapes root in archive: {path} -> {real}")

def detect_format(path):
    lower = os.path.basename(path).lower()
    is_pkg = bool(ARCH_PKG_RE.search(lower))
    try:
        with open(path, "rb") as fh:
            magic = fh.read(6)
    except OSError as exc:
        fail(f"cannot read archive {path}: {exc}")
    if lower.endswith(".zst") or magic[:4] == b"\x28\xb5\x2f\xfd":
        comp = "zst"
    elif lower.endswith((".tar.gz", ".tgz", ".pkg.tar.gz")) or magic[:2] == b"\x1f\x8b":
        comp = "gz"
    elif lower.endswith(".xz") or magic == b"\xfd7zXZ\x00":
        comp = "xz"
    elif lower.endswith(".bz2") or magic[:3] == b"BZh":
        comp = "bz2"
    elif lower.endswith(".tar"):
        comp = "none"
    else:
        fail(f"unsupported archive format: {path}")
    return comp, is_pkg

def ensure_safe_dir(root_real, rel_dir):
    cur = root_real
    for part in rel_dir.split("/"):
        if not part or part == ".":
            continue
        cur = os.path.join(cur, part)
        if os.path.islink(cur):
            fail(f"refusing to traverse symlink directory in archive: {rel_dir}")
        if not os.path.exists(cur):
            os.mkdir(cur, 0o755)
        elif not os.path.isdir(cur):
            fail(f"non-directory path component in archive: {rel_dir}")
    return cur

def safe_rel(raw_name, is_dir, root_real):
    if not raw_name or "\x00" in raw_name or raw_name.startswith("/"):
        fail(f"unsafe path in archive: {raw_name}")
    if ".." in raw_name.split("/"):
        fail(f"unsafe path in archive: {raw_name}")
    rel = raw_name
    while rel.startswith("./"):
        rel = rel[2:]
    rel = rel.rstrip("/")
    if rel in ("", "."):
        if is_dir:
            return ""
        fail(f"unsafe root entry in archive: {raw_name}")
    target = os.path.normpath(os.path.join(root_real, rel))
    if not target.startswith(root_real + os.sep):
        fail(f"unsafe path in archive: {raw_name}")
    return rel

def validate_member(m, root_real):
    if not (m.isdir() or m.isreg() or m.issym() or m.islnk()):
        fail(f"unsupported special file in archive: {m.name}")
    rel = safe_rel(m.name, m.isdir(), root_real)
    if not rel:
        return "", ""
    target = os.path.normpath(os.path.join(root_real, rel))
    if m.issym():
        link = m.linkname
        if not link or "\x00" in link:
            fail(f"unsafe symlink in archive: {m.name}")
        if os.path.isabs(link):
            if ".." in link.split("/") or link == "/":
                fail(f"unsafe absolute symlink in archive: {m.name} -> {link}")
        else:
            resolved = os.path.normpath(os.path.join(os.path.dirname(target), link))
            if resolved != root_real and not resolved.startswith(root_real + os.sep):
                fail(f"escaping symlink in archive: {m.name} -> {link}")
    elif m.islnk():
        link = m.linkname
        if not link or "\x00" in link or link.startswith("/") or ".." in link.split("/"):
            fail(f"unsafe hardlink in archive: {m.name} -> {link}")
        link_rel = link
        while link_rel.startswith("./"):
            link_rel = link_rel[2:]
        link_target = os.path.normpath(os.path.join(root_real, link_rel))
        if not link_target.startswith(root_real + os.sep):
            fail(f"escaping hardlink in archive: {m.name} -> {link}")
    return rel, target

def extract_member(tf, m, rel, target, root_real):
    if m.isdir():
        ensure_safe_dir(root_real, rel)
    elif m.isreg():
        ensure_safe_dir(root_real, os.path.dirname(rel))
        if os.path.lexists(target):
            if os.path.isdir(target) and not os.path.islink(target):
                fail(f"cannot overwrite directory with file in archive: {rel}")
            os.unlink(target)
        src = tf.extractfile(m)
        if src is None:
            fail(f"cannot read file in archive: {m.name}")
        fd = os.open(target, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o644)
        try:
            with os.fdopen(fd, "wb") as out_fh:
                shutil.copyfileobj(src, out_fh)
        finally:
            src.close()
        os.chmod(target, (m.mode & 0o755) | 0o600)
    elif m.issym():
        ensure_safe_dir(root_real, os.path.dirname(rel))
        if os.path.lexists(target):
            if os.path.isdir(target) and not os.path.islink(target):
                fail(f"cannot overwrite directory with symlink in archive: {rel}")
            os.unlink(target)
        os.symlink(m.linkname, target)
    elif m.islnk():
        ensure_safe_dir(root_real, os.path.dirname(rel))
        link_rel = m.linkname
        while link_rel.startswith("./"):
            link_rel = link_rel[2:]
        link_target = os.path.normpath(os.path.join(root_real, link_rel))
        if not os.path.lexists(link_target) or os.path.islink(link_target) or not os.path.isfile(link_target):
            fail(f"invalid hardlink target in archive: {m.name} -> {m.linkname}")
        if not os.path.realpath(link_target).startswith(root_real + os.sep):
            fail(f"escaping hardlink target in archive: {m.name} -> {m.linkname}")
        if os.path.lexists(target):
            if os.path.isdir(target) and not os.path.islink(target):
                fail(f"cannot overwrite directory with hardlink in archive: {rel}")
            os.unlink(target)
        os.link(link_target, target)

def open_zst_stream(path):
    zstd_bin = shutil.which("zstd")
    if zstd_bin:
        proc = subprocess.Popen([zstd_bin, "-dc", path], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        return proc.stdout, proc
    unzstd_bin = shutil.which("unzstd")
    if unzstd_bin:
        proc = subprocess.Popen([unzstd_bin, "-c", path], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        return proc.stdout, proc
    try:
        import compression.zstd as zstd
        return zstd.open(path, "rb"), None
    except Exception:
        pass
    bsdtar_bin = shutil.which("bsdtar")
    if bsdtar_bin:
        proc = subprocess.Popen([bsdtar_bin, "-cf", "-", "@" + os.path.abspath(path)], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        return proc.stdout, proc
    fail(f"missing zstd/bsdtar tool to extract zstd archive: {path}")

def extract_single_tar(path, comp, root_real, skip_arch_meta):
    proc = None
    stream = None
    payload_count = 0
    try:
        if comp == "zst":
            stream, proc = open_zst_stream(path)
            tf = tarfile.open(fileobj=stream, mode="r|")
        else:
            mode = {"gz": "r:gz", "xz": "r:xz", "bz2": "r:bz2", "none": "r:"}[comp]
            tf = tarfile.open(path, mode=mode)
        with tf:
            for m in tf:
                rel, target = validate_member(m, root_real)
                if not rel:
                    continue
                if skip_arch_meta and rel in ARCH_META_FILES:
                    continue
                extract_member(tf, m, rel, target, root_real)
                if not m.isdir():
                    payload_count += 1
        if proc is not None:
            proc.stdout.close()
            rc = proc.wait()
            proc = None
            if rc != 0:
                fail(f"decompression failed for archive: {path}")
        elif stream is not None:
            stream.close()
            stream = None
    except tarfile.TarError as exc:
        fail(f"unable to read archive {path}: {exc}")
    finally:
        if proc is not None:
            try:
                proc.kill()
            except OSError:
                pass
            if proc.stdout:
                try:
                    proc.stdout.close()
                except OSError:
                    pass
            proc.wait()
        elif stream is not None:
            try:
                stream.close()
            except OSError:
                pass
    if payload_count == 0:
        fail(f"archive contains no payload files: {path}")
    verify_symlinks(root_real)

comp, is_pkg = detect_format(archive)
if comp == "none" and not is_pkg:
    try:
        outer_tf = tarfile.open(archive, mode="r:")
    except tarfile.TarError as exc:
        fail(f"unable to read tar archive {archive}: {exc}")
    with outer_tf:
        entries = outer_tf.getmembers()
        if not entries:
            fail(f"archive is empty: {archive}")
        validated = []
        pkg_members = []
        for m in entries:
            rel, target = validate_member(m, dest_real)
            if not rel:
                continue
            validated.append((m, rel, target))
            if not m.isdir() and ARCH_PKG_RE.search(rel):
                pkg_members.append((m, rel))
        if pkg_members:
            for m, rel, _ in validated:
                if m.isdir():
                    continue
                if not m.isreg() or "/" in rel or not (ARCH_PKG_RE.search(rel) or rel.lower().endswith(".sig")):
                    fail(f"Arch bundle contains unexpected or unsafe entry: {m.name}")
            with tempfile.TemporaryDirectory(prefix="install-mali-archpkg-") as pkg_tmp:
                pkg_tmp_real = os.path.realpath(pkg_tmp)
                extracted_pkgs = []
                for m, rel in sorted(pkg_members, key=lambda item: item[1]):
                    pkg_dest = os.path.normpath(os.path.join(pkg_tmp_real, rel))
                    extract_member(outer_tf, m, rel, pkg_dest, pkg_tmp_real)
                    extracted_pkgs.append(pkg_dest)
                for pkg_path in extracted_pkgs:
                    pkg_comp, _ = detect_format(pkg_path)
                    extract_single_tar(pkg_path, pkg_comp, dest_real, skip_arch_meta=True)
            verify_symlinks(dest_real)
        else:
            payload_count = 0
            for m, rel, target in validated:
                extract_member(outer_tf, m, rel, target, dest_real)
                if not m.isdir():
                    payload_count += 1
            if payload_count == 0:
                fail(f"archive contains no payload files: {archive}")
            verify_symlinks(dest_real)
else:
    extract_single_tar(archive, comp, dest_real, skip_arch_meta=is_pkg)
PY
    )"; then
        die "无法解包驱动归档（${archive}）：${err_msg}" \
            "Unable to extract driver archive (${archive}): ${err_msg}"
    fi
}

validate_elf_exports_vk_icd() {
    local file="$1"
    if command -v readelf >/dev/null 2>&1; then
        LC_ALL=C readelf -W --dyn-syms "$file" 2>/dev/null | awk '
            { gsub(/\[[^]]*\]/, "") }
            ($4 == "FUNC" || $4 == "IFUNC") &&
            ($5 == "GLOBAL" || $5 == "WEAK") &&
            ($6 == "DEFAULT" || $6 == "PROTECTED") &&
            $7 != "UND" &&
            $8 ~ /^vk_icdGetInstanceProcAddr(@.*)?$/ { found = 1; exit 0 }
            END { exit !found }
        '
        return $?
    elif command -v nm >/dev/null 2>&1; then
        LC_ALL=C nm -D --defined-only "$file" 2>/dev/null | awk '
            ($2 == "T" || $2 == "W" || $2 == "i") &&
            $3 ~ /^vk_icdGetInstanceProcAddr(@.*)?$/ { found = 1; exit 0 }
            END { exit !found }
        '
        return $?
    elif command -v python3 >/dev/null 2>&1; then
        python3 - "$file" <<'PY'
import struct, sys

data = open(sys.argv[1], "rb").read()
if len(data) < 64 or data[:4] != b"\x7fELF":
    sys.exit(1)
ei_class = data[4]
ei_data = data[5]
endian = "<" if ei_data == 1 else ">" if ei_data == 2 else None
if endian is None:
    sys.exit(1)
if ei_class == 2:
    e_shoff, = struct.unpack_from(endian + "Q", data, 40)
    e_shentsize, e_shnum = struct.unpack_from(endian + "HH", data, 58)
elif ei_class == 1:
    e_shoff, = struct.unpack_from(endian + "I", data, 32)
    e_shentsize, e_shnum = struct.unpack_from(endian + "HH", data, 46)
else:
    sys.exit(1)

sections = []
for i in range(e_shnum):
    off = e_shoff + i * e_shentsize
    if ei_class == 2:
        _, sh_type, _, _, sh_offset, sh_size, sh_link, _, _, sh_entsize = struct.unpack_from(endian + "IIQQQQIIQQ", data, off)
    else:
        _, sh_type, _, _, sh_offset, sh_size, sh_link, _, _, sh_entsize = struct.unpack_from(endian + "IIIIIIIIII", data, off)
    sections.append((sh_type, sh_offset, sh_size, sh_link, sh_entsize))

for sh_type, sh_offset, sh_size, sh_link, sh_entsize in sections:
    if sh_type != 11 or sh_link >= len(sections):  # SHT_DYNSYM
        continue
    _, str_off, str_size, _, _ = sections[sh_link]
    dynstr = data[str_off:str_off + str_size]
    entsize = sh_entsize or (24 if ei_class == 2 else 16)
    count = sh_size // entsize
    for j in range(count):
        soff = sh_offset + j * entsize
        if ei_class == 2:
            st_name, st_info, st_other, st_shndx, _, _ = struct.unpack_from(endian + "IBBHQQ", data, soff)
        else:
            st_name, _, _, st_info, st_other, st_shndx = struct.unpack_from(endian + "IIIBBH", data, soff)
        if st_shndx == 0:
            continue
        bind = st_info >> 4
        sym_type = st_info & 0xF
        vis = st_other & 0x3
        if bind not in (1, 2) or sym_type not in (2, 10) or vis not in (0, 3):
            continue
        end = dynstr.find(b"\x00", st_name)
        name = dynstr[st_name:end if end != -1 else len(dynstr)].decode("ascii", "ignore")
        if name == "vk_icdGetInstanceProcAddr" or name.startswith("vk_icdGetInstanceProcAddr@"):
            sys.exit(0)
sys.exit(1)
PY
        return $?
    else
        return 1
    fi
}

mali_stage_has_dri_so() {
    local staging="$1" target_name="$2"
    shift 2
    (($# > 0)) || return 1
    local staging_real dri_dir cand resolved
    staging_real="$(readlink -f -- "$staging" 2>/dev/null || printf '%s' "$staging")"
    for dri_dir in "$@"; do
        cand="$dri_dir/$target_name"
        [[ -e "$cand" || -L "$cand" ]] || continue
        resolved="$cand"
        if [[ -L "$resolved" ]]; then
            resolved="$(readlink -f -- "$resolved" 2>/dev/null || true)"
            case "$resolved" in
                "$staging_real"/*) ;;
                *) continue ;;
            esac
        fi
        if validate_elf64_aarch64_file "$resolved"; then
            return 0
        fi
    done
    return 1
}

isolated_relocate_staging_symlinks() {
    local staging="$1"
    python3 - "$staging" <<'PY' || die \
        "隔离驱动暂存区包含无法安全重定位或逃逸目录的软链接。" \
        "The isolated driver staging area contains a symlink that escapes the staging root or cannot be relocated safely."
import errno, os, sys

staging = os.path.realpath(sys.argv[1])

def fail(msg):
    raise SystemExit(msg)

def resolve_in_root(target_path, allow_abs=False, max_links=40):
    rel = os.path.relpath(target_path, staging)
    if rel == ".." or rel.startswith(".." + os.sep):
        fail(f"symlink path escapes staging: {target_path}")
    parts = [] if rel == "." else [p for p in rel.split(os.sep) if p and p != "."]
    cur = staging
    links_followed = 0
    while parts:
        part = parts.pop(0)
        if not part or part == ".":
            continue
        if part == "..":
            if cur == staging:
                fail(f"symlink escapes staging: {target_path}")
            cur = os.path.dirname(cur)
            continue
        nxt = os.path.join(cur, part)
        if os.path.islink(nxt):
            links_followed += 1
            if links_followed > max_links:
                fail(f"symlink loop or excessive depth: {target_path}")
            raw = os.readlink(nxt)
            if not raw or "\x00" in raw:
                fail(f"unsafe symlink: {nxt}")
            if os.path.isabs(raw):
                if not allow_abs:
                    fail(f"unrelocated absolute symlink: {nxt} -> {raw}")
                if ".." in raw.split("/") or raw == "/":
                    fail(f"unsafe absolute symlink: {nxt} -> {raw}")
                cur = staging
                new_parts = [p for p in raw.lstrip("/").split("/") if p and p != "."]
                parts = new_parts + parts
            else:
                new_parts = [p for p in raw.split("/") if p and p != "."]
                parts = new_parts + parts
        else:
            cur = nxt
    if cur != staging and not cur.startswith(staging + os.sep):
        fail(f"resolved symlink escapes staging: {target_path} -> {cur}")
    return cur

for dirpath, dirnames, filenames in os.walk(staging, followlinks=False):
    for name in list(dirnames) + list(filenames):
        path = os.path.join(dirpath, name)
        if not os.path.islink(path):
            continue
        raw = os.readlink(path)
        if not raw or "\x00" in raw:
            fail(f"unsafe symlink: {path}")
        if os.path.isabs(raw):
            if ".." in raw.split("/") or raw == "/":
                fail(f"unsafe absolute symlink: {path} -> {raw}")
            resolve_in_root(path, allow_abs=True)
            mapped = os.path.normpath(os.path.join(staging, raw.lstrip("/")))
            if mapped != staging and not mapped.startswith(staging + os.sep):
                fail(f"absolute symlink escapes payload: {path} -> {raw}")
            if not os.path.exists(mapped) and not os.path.islink(mapped):
                fail(f"absolute symlink target missing in payload: {path} -> {raw}")
            new_target = os.path.relpath(mapped, os.path.dirname(path))
            os.unlink(path)
            os.symlink(new_target, path)
        else:
            resolved = os.path.normpath(os.path.join(os.path.dirname(path), raw))
            if resolved != staging and not resolved.startswith(staging + os.sep):
                fail(f"relative symlink escapes payload: {path} -> {raw}")

for dirpath, dirnames, filenames in os.walk(staging, followlinks=False):
    for name in list(dirnames) + list(filenames):
        path = os.path.join(dirpath, name)
        if not os.path.islink(path):
            continue
        resolve_in_root(path, allow_abs=False)
        try:
            os.stat(path)
        except OSError as exc:
            if exc.errno == errno.ELOOP:
                fail(f"symlink loop or excessive depth: {path}")
        real = os.path.realpath(path)
        if real != staging and not real.startswith(staging + os.sep):
            fail(f"symlink realpath escapes staging: {path} -> {real}")
PY
}

isolated_audit_staging_elf() {
    local staging="$1"
    local root
    root="$(system_root)"
    python3 - "$staging" "$root" "$2" <<'PY'
import os, re, struct, sys

staging = os.path.realpath(sys.argv[1])
root = sys.argv[2].rstrip("/")
errors = []
needed = {}
sonames = set()
# The Alhkxsj GL deb leaves these aliases to ldconfig. Never run it on the host.
mesa_abis = ("libEGL_mesa.so.0", "libGLX_mesa.so.0", "libgbm.so.1")
links = {}
exposed_dirs = (
    "usr/lib/aarch64-linux-gnu", "usr/lib64", "usr/lib",
    "lib/aarch64-linux-gnu", "lib64", "lib",
)
forbidden = re.compile(
    r"^(?:libc|libm|libdl|libpthread|librt|libutil|libresolv|libstdc\+\+|libgcc_s)\.so"
    r"|^libLLVM(?:-[0-9]+)?\.so"
    r"|^libclang(?:-cpp)?\.so"
    r"|^libicu|^libxml2"
    r"|^libz\.so|^libzstd|^liblzma|^libbz2"
    r"|^libcrypto|^libssl|^libcurl|^libexpat|^libffi"
    r"|^libwayland|^libdrm|^libpciaccess|^libsystemd|^libudev|^libdbus"
    r"|^libX11|^libxcb|^libxkbcommon|^libpng|^libjpeg|^libfreetype"
    r"|^libglib|^libgobject|^libgio|^libreadline|^libncurses|^libtinfo|^libpcre"
    r"|^ld-linux"
    r"|^libvulkan\.so"
    r"|^libEGL\.so"
    r"|^libGL\.so"
    r"|^libGLX\.so"
    r"|^libGLESv2\.so"
)
allowed_exposed = re.compile(
    r"^(?:lib(?:EGL_mesa|GLX_mesa|GLESv1_CM_mesa|GLESv2_mesa|OpenGL_mesa|gbm|gallium|"
    r"vulkan_|tva_|panfrost|panvk|mali|kbase|freedreno|kgsl|turnip))"
    r".*\.so(?:\.[0-9A-Za-z+_-]+)*$"
    r"|^(?:[A-Za-z0-9_.+-]+_dri|[A-Za-z0-9_.+-]+_drv_video)\.so(?:\.[0-9A-Za-z+_-]+)*$"
)

def is_shared_name(name):
    return name.endswith(".so") or ".so." in name

def is_exposed_rel(rel):
    for base in exposed_dirs:
        prefix = base + "/"
        if rel.startswith(prefix) and "/" not in rel[len(prefix):]:
            return True
    return False

def parse_dynamic(data):
    if len(data) < 64 or data[:4] != b"\x7fELF":
        return None
    if data[4] != 2 or data[5] != 1:
        errors.append("ELF is not 64-bit little-endian")
        return None
    e_type, e_machine = struct.unpack_from("<HH", data, 16)
    if e_type != 3 or e_machine != 0xB7:
        errors.append("ELF is not ET_DYN AArch64")
        return None
    e_shoff, = struct.unpack_from("<Q", data, 40)
    e_shentsize, e_shnum, e_shstrndx = struct.unpack_from("<HHH", data, 58)
    if e_shoff == 0 or e_shentsize < 64 or e_shnum == 0 or e_shoff + e_shentsize * e_shnum > len(data):
        return None
    sections = [struct.unpack_from("<IIQQQQIIQQ", data, e_shoff + i * e_shentsize) for i in range(e_shnum)]
    for sh in sections:
        sh_type, sh_offset, sh_size, sh_link, sh_entsize = sh[1], sh[4], sh[5], sh[6], sh[9]
        if sh_type != 6 or sh_link >= len(sections) or sh_entsize < 16:  # SHT_DYNAMIC
            continue
        if sh_offset + sh_size > len(data):
            continue
        st = sections[sh_link]
        if st[1] != 3 or st[4] + st[5] > len(data):
            continue
        strtab = data[st[4]:st[4] + st[5]]
        needed_names = []
        rpaths = []
        soname = ""
        for off in range(sh_offset, sh_offset + sh_size - 15, sh_entsize):
            tag, val = struct.unpack_from("<qQ", data, off)
            if tag == 0:
                break
            if tag in (1, 14, 15, 29):
                if val >= len(strtab):
                    errors.append("dynamic string offset out of range")
                    continue
                end = strtab.find(b"\x00", val)
                raw = strtab[val:end if end != -1 else len(strtab)]
                text = raw.decode("utf-8", "replace")
                if tag == 1:
                    needed_names.append(text)
                elif tag == 14:
                    soname = text
                else:
                    rpaths.append(text)
        return needed_names, rpaths, soname
    return None

for dirpath, dirnames, filenames in os.walk(staging, followlinks=False):
    for name in list(dirnames) + list(filenames):
        if not is_shared_name(name):
            continue
        path = os.path.join(dirpath, name)
        rel = os.path.relpath(path, staging)
        if os.path.islink(path):
            if forbidden.search(name):
                errors.append(f"forbidden shared library alias cannot be exposed: {rel}")
            if is_exposed_rel(rel) and not allowed_exposed.search(name):
                errors.append(
                    f"library alias is not a required isolated graphics library on LD_LIBRARY_PATH: {rel}"
                )
            try:
                real = os.path.realpath(path)
            except OSError:
                real = ""
            if not real or (real != staging and not real.startswith(staging + os.sep)):
                errors.append(f"library symlink escapes payload: {rel}")
            else:
                target_name = os.path.basename(real)
                if forbidden.search(target_name):
                    errors.append(f"forbidden shared library symlink target: {rel} -> {target_name}")
                if is_exposed_rel(rel) and not allowed_exposed.search(target_name):
                    errors.append(
                        f"library symlink target is not a required isolated graphics library: {rel} -> {target_name}"
                    )
            continue
        if not os.path.isfile(path):
            continue
        try:
            data = open(path, "rb").read()
        except OSError as exc:
            errors.append(f"cannot read {rel}: {exc}")
            continue
        if data[:4] != b"\x7fELF":
            if forbidden.search(name):
                errors.append(f"forbidden shared library cannot be placed on isolated LD_LIBRARY_PATH: {rel}")
            elif is_exposed_rel(rel):
                errors.append(f"non-ELF shared library cannot be placed on isolated LD_LIBRARY_PATH: {rel}")
            continue
        if forbidden.search(name):
            errors.append(f"forbidden shared library cannot be placed on isolated LD_LIBRARY_PATH: {rel}")
        if is_exposed_rel(rel) and not allowed_exposed.search(name):
            errors.append(
                f"library is not a required isolated graphics library on LD_LIBRARY_PATH: {rel}"
            )
        parsed = parse_dynamic(data)
        if sys.argv[3] == "mali-alhkxsj" and is_exposed_rel(rel):
            for abi in mesa_abis:
                if not re.fullmatch(re.escape(abi) + r"(?:\.[0-9]+)+", name):
                    continue
                if not parsed or parsed[2] != abi:
                    errors.append(f"missing or mismatched DT_SONAME for {rel}, expected {abi}")
                elif abi in links:
                    errors.append(f"ambiguous providers for {abi}: {links[abi]} and {rel}")
                else:
                    links[abi] = path
        if parsed is None:
            continue
        names, rpaths, soname = parsed
        for needed_name in names:
            if "/" in needed_name or needed_name in ("", ".", ".."):
                errors.append(f"invalid DT_NEEDED entry in {rel}: {needed_name}")
            else:
                needed.setdefault(needed_name, rel)
        if soname:
            if "/" in soname or "\n" in soname or "\r" in soname or len(soname) > 255:
                errors.append(f"invalid SONAME in {rel}: {soname}")
            if forbidden.search(soname):
                errors.append(f"forbidden SONAME in {rel}: {soname}")
            elif is_exposed_rel(rel) and not allowed_exposed.search(soname):
                errors.append(f"SONAME is not a required isolated graphics library: {rel} ({soname})")
            sonames.add(soname)
        for value in rpaths:
            for entry in value.split(":"):
                if not entry:
                    continue
                if not (entry.startswith("$ORIGIN") or entry.startswith("${ORIGIN}")):
                    errors.append(
                        f"unsafe RPATH/RUNPATH in {rel}: {entry!r} (only $ORIGIN-relative entries are allowed)"
                    )

for abi, target in links.items():
    alias = os.path.join(os.path.dirname(target), abi)
    if os.path.lexists(alias):
        if not os.path.islink(alias) or os.path.realpath(alias) != target:
            errors.append(f"conflicting SONAME alias: {alias}")
    elif not errors:
        os.symlink(os.path.basename(target), alias)

staged_names = set(sonames)
for dirpath, dirnames, filenames in os.walk(staging, followlinks=False):
    for name in filenames:
        p = os.path.join(dirpath, name)
        staged_names.add(name)
        try:
            staged_names.add(os.path.basename(os.path.realpath(p)))
        except OSError:
            pass

system_dirs = [
    f"{root}/lib/aarch64-linux-gnu",
    f"{root}/usr/lib/aarch64-linux-gnu",
    f"{root}/lib64",
    f"{root}/usr/lib64",
    f"{root}/lib",
    f"{root}/usr/lib",
]
missing = []
for name in sorted(needed):
    if name in staged_names:
        continue
    if any(os.path.exists(os.path.join(d, name)) or os.path.islink(os.path.join(d, name)) for d in system_dirs):
        continue
    missing.append(name)

for err in errors:
    print("ERROR\t" + err)
for name in missing:
    print("MISSING\t" + name)
sys.exit(1 if errors else 0)
PY
}

rewrite_isolated_egl_vendor_json() {
    local staging="$1" final_prefix="$2" provider="$3" renderers="$4"
    python3 - "$staging" "$final_prefix" "$provider" "$renderers" <<'PY' || die \
        "无法解析或重写隔离驱动的 EGL vendor JSON。" \
        "Failed to resolve or rewrite the isolated driver EGL vendor JSON."
import json, pathlib, re, sys
staging = pathlib.Path(sys.argv[1]).resolve()
final_prefix = pathlib.Path(sys.argv[2])
provider, renderers = sys.argv[3:5]
lib_dirs = [staging / rel for rel in (
    "usr/lib/aarch64-linux-gnu", "usr/lib64", "usr/lib",
    "lib/aarch64-linux-gnu", "lib64", "lib",
)]
vendors = [staging / base / "glvnd/egl_vendor.d" for base in ("usr/share", "share", "etc")]
for directory in vendors:
    if directory.resolve() != directory:
        raise SystemExit(f"symlink in EGL vendor directory: {directory}")
paths = [path for directory in vendors for path in directory.glob("*.json")]
# Only synthesize a missing GLVND record. Invalid existing records must fail.
if not paths and renderers != "none":
    if provider != "mali-alhkxsj":
        raise SystemExit("missing EGL vendor JSON for OpenGL driver")
    vendors[0].mkdir(parents=True, exist_ok=True)
    paths.append(vendors[0] / "50_mesa.json")
    with paths[0].open("x", encoding="utf-8") as out:
        json.dump({"file_format_version": "1.0.0", "ICD": {"library_path": "libEGL_mesa.so.0"}}, out)

for path in paths:
    if path.is_symlink() or not path.is_file():
        raise SystemExit(f"invalid EGL vendor file: {path}")
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        raw = data["ICD"]["library_path"]
        if not isinstance(raw, str) or not raw or data.get("file_format_version") != "1.0.0":
            raise ValueError("invalid library_path or file_format_version")
    except (ValueError, KeyError, TypeError) as exc:
        raise SystemExit(f"invalid EGL vendor manifest {path}: {exc}")
    if raw.startswith("/"):
        target = staging / raw.lstrip("/")
    elif "/" in raw:
        target = path.parent / raw
    else:
        target = next((d / raw for d in lib_dirs if (d / raw).is_file()), None)
    if target is None or not target.is_file():
        raise SystemExit(f"EGL vendor library_path not found in payload: {raw}")
    resolved = target.resolve(strict=True)
    if resolved.parent not in lib_dirs or not re.fullmatch(r"libEGL_mesa\.so\.0(?:\.[0-9]+)*", resolved.name):
        raise SystemExit(f"invalid isolated Mesa EGL library: {raw}")
    data["ICD"]["library_path"] = str(final_prefix / resolved.relative_to(staging))
    path.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
PY
}

handle_isolated_elf_audit() {
    local staging="$1" provider="$2" output rc=0
    local -a missing=()
    local kind value
    output="$(isolated_audit_staging_elf "$staging" "$provider")" || rc=$?
    while IFS=$'\t' read -r kind value; do
        [[ -n "$kind" ]] || continue
        case "$kind" in
            ERROR)
                die "隔离驱动 ELF 校验失败：${value}" "Isolated driver ELF validation failed: ${value}"
                ;;
            MISSING)
                missing+=("$value")
                ;;
        esac
    done <<< "$output"
    if (( rc != 0 )); then
        die "隔离驱动 ELF 校验未通过。" "Isolated driver ELF validation failed."
    fi
    ((${#missing[@]} > 0)) || return 0

    local missing_text="${missing[*]}"
    if [[ "$provider" != adreno ]]; then
        printf '[install-mesa] %s\n' "$(msg \
            "警告：Mali 驱动存在未在系统库目录中发现的 DT_NEEDED 依赖：${missing_text}" \
            "Warning: Mali driver has DT_NEEDED dependencies not found in system library directories: ${missing_text}")" >&2
        return 0
    fi

    # Isolated Adreno installs may auto-install only non-Mesa runtime
    # dependencies on a real root system, matching the legacy installer's
    # dependency completion while never touching distribution Mesa packages.
    if (( EUID == 0 )) && [[ -z "$(system_root)" ]] && [[ -n "${PACKAGE_MANAGER:-}" ]]; then
        case "$PACKAGE_MANAGER" in
            apt)
                install_missing_libraries_apt "${missing[@]}" || die \
                    "无法通过 APT 自动补全隔离 Adreno 驱动依赖：${missing_text}" \
                    "Failed to install isolated Adreno runtime dependencies via APT: ${missing_text}"
                ;;
            dnf)
                install_missing_libraries_dnf "${missing[@]}" || die \
                    "无法通过 DNF 自动补全隔离 Adreno 驱动依赖：${missing_text}" \
                    "Failed to install isolated Adreno runtime dependencies via DNF: ${missing_text}"
                ;;
            pacman)
                install_missing_libraries_pacman "${missing[@]}" || die \
                    "无法通过 Pacman 自动补全隔离 Adreno 驱动依赖：${missing_text}" \
                    "Failed to install isolated Adreno runtime dependencies via Pacman: ${missing_text}"
                ;;
            *)
                die "隔离 Adreno 驱动缺少运行时依赖：${missing_text}" \
                    "Isolated Adreno driver is missing runtime dependencies: ${missing_text}"
                ;;
        esac
        rc=0
        output="$(isolated_audit_staging_elf "$staging" "$provider")" || rc=$?
        while IFS=$'\t' read -r kind value; do
            [[ -n "$kind" ]] || continue
            if [[ "$kind" == ERROR || "$kind" == MISSING ]]; then
                die "隔离 Adreno 驱动依赖补全后仍不完整：${value}" \
                    "Isolated Adreno driver dependencies remain incomplete after installation: ${value}"
            fi
        done <<< "$output"
        (( rc == 0 )) || die "隔离 Adreno 驱动依赖校验失败。" "Isolated Adreno dependency validation failed."
        return 0
    fi

    die "隔离 Adreno 驱动缺少运行时依赖：${missing_text}" \
        "Isolated Adreno driver is missing runtime dependencies: ${missing_text}"
}

mali_rewrite_icd_and_validate() {
    local staging="$1" final_prefix="$2" provider="$3"
    local icd_rel="" icd_staged="" icd_lib_rel="" icd_lib_staged=""
    local candidate lib_dirs_rel="" dri_dirs_rel="" egl_vendor_rel="" gbm_rel=""
    local -a icd_candidates=()

    isolated_relocate_staging_symlinks "$staging"

    while IFS= read -r -d '' candidate; do
        icd_candidates+=("${candidate#"$staging/"}")
    done < <(find "$staging" -type f -path '*/vulkan/icd.d/*.json' -print0 | LC_ALL=C sort -z)

    if ((${#icd_candidates[@]} == 0)); then
        die "隔离驱动包中缺少 Vulkan ICD JSON 清单。" "Isolated driver package lacks a Vulkan ICD JSON manifest."
    fi

    # Strictly choose provider-appropriate ICD JSON (no blind fallback!)
    for candidate in "${icd_candidates[@]}"; do
        local cand_base="${candidate##*/}"
        cand_base="${cand_base,,}"
        case "$provider:$cand_base" in
            mali-alhkxsj:*kbase*.json) icd_rel="$candidate"; break ;;
            mali-lfdevs:panfrost_icd*.json|mali-lfdevs:panvk_icd*.json)
                [[ "$cand_base" != *kbase* ]] || continue
                icd_rel="$candidate"; break ;;
            adreno:freedreno_icd*.json|adreno:*turnip*.json)
                icd_rel="$candidate"; break ;;
        esac
    done
    if [[ -z "$icd_rel" ]]; then
        die "隔离驱动包中未找到与提供方 '${provider}' 匹配的 Vulkan ICD JSON（发现：${icd_candidates[*]}）。" \
            "Isolated driver package contains no Vulkan ICD JSON matching provider '${provider}' (found: ${icd_candidates[*]})."
    fi
    icd_staged="$staging/$icd_rel"

    # Discover isolated directories inside staging
    local rel_dir
    local -a lib_list=() dri_list=() staged_dri_dirs=() egl_list=() gbm_list=()
    for rel_dir in usr/lib/aarch64-linux-gnu usr/lib64 usr/lib lib/aarch64-linux-gnu lib64 lib; do
        if [[ -d "$staging/$rel_dir" ]]; then
            if find "$staging/$rel_dir" -maxdepth 1 \( -type f -o -type l \) -name '*.so*' -print -quit | grep -q .; then
                lib_list+=("$final_prefix/$rel_dir")
            fi
            if [[ -d "$staging/$rel_dir/dri" ]]; then
                if find "$staging/$rel_dir/dri" -maxdepth 1 \( -type f -o -type l \) \( -name '*.so' -o -name '*.so.*' \) -print -quit | grep -q .; then
                    dri_list+=("$final_prefix/$rel_dir/dri")
                    staged_dri_dirs+=("$staging/$rel_dir/dri")
                fi
            fi
            if [[ -d "$staging/$rel_dir/gbm" ]]; then
                gbm_list+=("$final_prefix/$rel_dir/gbm")
            fi
        fi
    done
    # Resolve & rewrite ICD library_path to absolute path inside final_prefix
    icd_lib_rel="$(python3 - "$staging" "$icd_staged" "$final_prefix" <<'PY'
import json, os, pathlib, sys
staging = pathlib.Path(sys.argv[1]).resolve()
icd_path = pathlib.Path(sys.argv[2]).resolve()
final_prefix = sys.argv[3].rstrip("/")
data = json.loads(icd_path.read_text(encoding="utf-8"))
icd = data["ICD"]
raw_lib = icd["library_path"]
target = None
if raw_lib.startswith("/"):
    cand = staging / raw_lib.lstrip("/")
    if cand.exists():
        target = cand
elif "/" in raw_lib:
    cand = (icd_path.parent / raw_lib).resolve()
    if cand.exists() and staging in cand.parents:
        target = cand
else:
    for rel in ("usr/lib/aarch64-linux-gnu", "usr/lib64", "usr/lib", "lib/aarch64-linux-gnu", "lib64", "lib"):
        cand = staging / rel / raw_lib
        if cand.exists():
            target = cand
            break
    if target is None:
        matches = list(staging.rglob(raw_lib))
        if matches:
            target = matches[0]
if target is None or not target.exists():
    raise SystemExit(f"ICD library_path not found in payload: {raw_lib}")
rel_target = target.resolve().relative_to(staging).as_posix()
icd["library_path"] = f"{final_prefix}/{rel_target}"
icd_path.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
print(rel_target)
PY
)" || die "无法解析或重写 Mali Vulkan ICD library_path。" "Failed to resolve or rewrite Mali Vulkan ICD library_path."

    icd_lib_staged="$staging/$icd_lib_rel"
    [[ -f "$icd_lib_staged" ]] || die "ICD 库文件不存在：$icd_lib_staged" "ICD library missing: $icd_lib_staged"

    # Resolve symlink target if ICD library_path is a symlink
    local staging_real resolved_icd_lib="$icd_lib_staged"
    staging_real="$(readlink -f -- "$staging" 2>/dev/null || printf '%s' "$staging")"
    if [[ -L "$resolved_icd_lib" ]]; then
        resolved_icd_lib="$(readlink -f -- "$resolved_icd_lib")" || die "无效的 ICD 库符号链接。" "Invalid ICD library symlink."
        case "$resolved_icd_lib" in
            "$staging_real"/*) ;;
            *) die "ICD 库符号链接逃逸隔离目录。" "ICD library symlink escapes isolated prefix." ;;
        esac
    fi

    # ALWAYS enforce real ELF64 AArch64 + real exported vk_icdGetInstanceProcAddr symbol check!
    validate_elf64_aarch64_file "$resolved_icd_lib" || die \
        "Mali Vulkan ICD 库不是有效的 ELF64 AArch64 共享对象：$icd_lib_rel" \
        "Mali Vulkan ICD library is not a valid ELF64 AArch64 shared object: $icd_lib_rel"

    if ! validate_elf_exports_vk_icd "$resolved_icd_lib"; then
        die "Mali Vulkan ICD 库未导出 vk_icdGetInstanceProcAddr 函数符号：$icd_lib_rel" \
            "Mali Vulkan ICD library does not export vk_icdGetInstanceProcAddr function symbol: $icd_lib_rel"
    fi

    # Enforce strict ICD <-> provider classification (aligned with Anland gpu-profile.sh)
    if ! gpu_validate_icd_for_provider "$provider" "$icd_staged" "$icd_lib_staged" || \
       ! gpu_validate_icd_for_provider "$provider" "$icd_staged" "$resolved_icd_lib"; then
        local icd_cls
        icd_cls="$(gpu_classify_icd "$icd_staged" "$resolved_icd_lib")"
        die "Mali 提供方与 ICD 不匹配：provider='${provider}' 不能使用 '${icd_rel}' / '${icd_lib_rel}'（分类为 '${icd_cls}'）。" \
            "Mali provider/ICD mismatch: provider '${provider}' cannot use '${icd_rel}' / '${icd_lib_rel}' (classified as '${icd_cls}')."
    fi

    # Verify all regular .so files in staging are ELF64 AArch64
    local so_file
    while IFS= read -r -d '' so_file; do
        validate_elf64_aarch64_file "$so_file" || die \
            "发现非 ELF64 AArch64 的共享库：${so_file#"$staging/"}" \
            "Found non-ELF64 AArch64 shared object: ${so_file#"$staging/"}"
    done < <(find "$staging" -type f \( -name '*.so' -o -name '*.so.*' \) -print0)

    local has_zink=false has_panfrost=false has_kgsl=false renderers="none" caps="vulkan"
    if ((${#staged_dri_dirs[@]} > 0)); then
        mali_stage_has_dri_so "$staging" 'zink_dri.so' "${staged_dri_dirs[@]}" && has_zink=true
        mali_stage_has_dri_so "$staging" 'panfrost_dri.so' "${staged_dri_dirs[@]}" && has_panfrost=true
        mali_stage_has_dri_so "$staging" 'kgsl_dri.so' "${staged_dri_dirs[@]}" && has_kgsl=true
    fi
    if [[ "$provider" == adreno ]]; then
        local -a adreno_renderers=() adreno_caps=(kgsl turnip)
        [[ "$has_kgsl" == true ]] || adreno_caps=(turnip)
        [[ "$has_kgsl" == true ]] && adreno_renderers+=(kgsl)
        [[ "$has_zink" == true ]] && adreno_renderers+=(zink)
        [[ "$has_zink" == true ]] && adreno_caps+=(zink)
        if ((${#adreno_renderers[@]} > 0)); then
            renderers="$(IFS=,; printf '%s' "${adreno_renderers[*]}")"
        else
            renderers="none"
        fi
        caps="$(IFS=,; printf '%s' "${adreno_caps[*]}")"
        if [[ "$has_kgsl" == false && "$has_zink" == false ]]; then
            printf '[install-mesa] %s\n' "$(msg \
                '警告：Adreno 包仅包含 Vulkan ICD（缺少 kgsl_dri.so / zink_dri.so），已禁用 OpenGL GBM 渲染器。' \
                'Warning: Adreno package contains Vulkan ICD only (missing kgsl_dri.so / zink_dri.so); OpenGL GBM renderers disabled.')" >&2
        fi
    elif [[ "$has_zink" == true && "$has_panfrost" == true ]]; then
        renderers="zink,panfrost"
        caps="vulkan,zink,panfrost"
    elif [[ "$has_zink" == true ]]; then
        renderers="zink"
        caps="vulkan,zink"
    elif [[ "$has_panfrost" == true ]]; then
        renderers="panfrost"
        caps="vulkan,panfrost"
    else
        printf '[install-mesa] %s\n' "$(msg \
            '警告：Mali 包仅包含 Vulkan ICD（缺少 zink_dri.so / panfrost_dri.so），已禁用 OpenGL Zink/Panfrost 渲染器。' \
            'Warning: Mali package contains Vulkan ICD only (missing zink_dri.so / panfrost_dri.so); OpenGL Zink/Panfrost renderers disabled.')" >&2
    fi

    if ((${#lib_list[@]} > 0)); then
        printf -v lib_dirs_rel '%s:' "${lib_list[@]}"
        lib_dirs_rel="${lib_dirs_rel%:}"
    else
        lib_dirs_rel="$final_prefix/${icd_lib_rel%/*}"
    fi
    if ((${#dri_list[@]} > 0)); then
        printf -v dri_dirs_rel '%s:' "${dri_list[@]}"
        dri_dirs_rel="${dri_dirs_rel%:}"
    fi
    handle_isolated_elf_audit "$staging" "$provider"
    rewrite_isolated_egl_vendor_json "$staging" "$final_prefix" "$provider" "$renderers"
    for rel_dir in usr/share/glvnd/egl_vendor.d share/glvnd/egl_vendor.d etc/glvnd/egl_vendor.d; do
        if compgen -G "$staging/$rel_dir/*.json" >/dev/null; then
            egl_list+=("$final_prefix/$rel_dir")
        fi
    done
    if ((${#egl_list[@]} > 0)); then
        printf -v egl_vendor_rel '%s:' "${egl_list[@]}"
        egl_vendor_rel="${egl_vendor_rel%:}"
    fi
    if ((${#gbm_list[@]} > 0)); then
        printf -v gbm_rel '%s:' "${gbm_list[@]}"
        gbm_rel="${gbm_rel%:}"
    fi

    local drirc_rel=""
    for rel_dir in usr/share/drirc.d share/drirc.d etc/drirc.d; do
        if [[ -d "$staging/$rel_dir" ]]; then
            drirc_rel="$final_prefix/$rel_dir"
            break
        fi
    done

    MALI_RESOLVED_ICD="$final_prefix/$icd_rel"
    MALI_RESOLVED_ICD_LIB="$final_prefix/$icd_lib_rel"
    MALI_RESOLVED_LIB_DIRS="$lib_dirs_rel"
    MALI_RESOLVED_DRI_DIRS="$dri_dirs_rel"
    MALI_RESOLVED_EGL_VENDOR="$egl_vendor_rel"
    MALI_RESOLVED_GBM_PATH="$gbm_rel"
    MALI_RESOLVED_DRIRC="$drirc_rel"
    MALI_RESOLVED_RENDERERS="$renderers"
    MALI_RESOLVED_CAPS="$caps"
}

mali_online_fetch() {
    local provider="$1" work_dir="$2"
    local manifest_url="$GITHUB_RELEASE_URL/$RELEASE_REPOSITORY/releases/download/$MALI_DISTRIBUTION_TAG/$MALI_DISTRIBUTION_MANIFEST_NAME"
    if [[ "$DOWNLOAD_SOURCE" == 2 ]]; then
        manifest_url="$GH_PROXY_RELEASE_URL/$RELEASE_REPOSITORY/releases/download/$MALI_DISTRIBUTION_TAG/$MALI_DISTRIBUTION_MANIFEST_NAME"
    elif [[ "$DOWNLOAD_SOURCE" == 3 ]]; then
        manifest_url="$CNB_RELEASE_URL/$CNB_RELEASE_REPOSITORY/-/releases/download/$MALI_DISTRIBUTION_TAG/$MALI_DISTRIBUTION_MANIFEST_NAME"
    fi
    local mf="$work_dir/$MALI_DISTRIBUTION_MANIFEST_NAME"
    download_file "$manifest_url" "$mf" true || die \
        "无法下载 Mali Kbase 分发清单：$manifest_url" \
        "Failed to download Mali Kbase distribution manifest: $manifest_url"

    if [[ "$DOWNLOAD_SOURCE" == 2 ]]; then
        local auth_url="$GITHUB_RELEASE_URL/$RELEASE_REPOSITORY/releases/download/$MALI_DISTRIBUTION_TAG/$MALI_DISTRIBUTION_MANIFEST_NAME"
        local auth_mf="$work_dir/${MALI_DISTRIBUTION_MANIFEST_NAME}.github"
        download_file "$auth_url" "$auth_mf" true || die \
            "无法从 GitHub 下载 Mali 权威分发清单。" \
            "Could not download the authoritative Mali distribution manifest from GitHub."
        cmp -s -- "$auth_mf" "$mf" || die \
            "代理源的 Mali 分发清单与 GitHub 不一致。" \
            "The proxy Mali distribution manifest differs from GitHub."
    fi

    local parsed_rows
    parsed_rows="$(awk -F '\t' -v expected_tag="$MALI_DISTRIBUTION_TAG" '
        { sub(/\r$/, "") }
        !in_rows && $0 ~ /^release_tag=/ {
            tag_count += 1
            if ($0 != "release_tag=" expected_tag && $0 != "release_tag=mesa-mali-kbase") {
                invalid = 1
            }
            next
        }
        $0 == "sha256\tsize\tasset\tprovider\tversion\tsource_repo\tsource_ref\tdistro\tarch" ||
        $0 == "sha256\tsize\tasset\tprovider\tversion\tsource_repo\tsource_ref\tdistro\tarch\tdepends" {
            header_count += 1
            in_rows = 1
            next
        }
        in_rows && NF >= 9 { print }
        END {
            if (invalid || tag_count > 1 || header_count != 1) {
                exit 1
            }
        }
    ' "$mf")" || die \
        "Mali 分发清单格式或 release_tag 无效。" \
        "Invalid Mali distribution manifest format or release_tag."

    local matched_assets=()
    local sha size asset prov ver repo ref distro arch depends
    if [[ -n "$parsed_rows" ]]; then
        while IFS=$'\t' read -r sha size asset prov ver repo ref distro arch depends; do
            [[ "$prov" == "$provider" ]] || continue
            matched_assets+=("$sha"$'\t'"$size"$'\t'"$asset"$'\t'"$ver"$'\t'"$repo"$'\t'"$ref"$'\t'"$distro"$'\t'"$arch"$'\t'"$depends")
        done <<< "$parsed_rows"
    fi

    ((${#matched_assets[@]} > 0)) || die \
        "Mali 分发清单中没有 $provider 的可用资产。" \
        "No available assets for $provider in Mali distribution manifest."

    local row dl_url dest actual_size
    for row in "${matched_assets[@]}"; do
        IFS=$'\t' read -r sha size asset ver repo ref distro arch depends <<< "$row"
        [[ -n "$MALI_DRIVER_VERSION" ]] || MALI_DRIVER_VERSION="$ver"
        [[ -n "$MALI_SOURCE_REPO" ]] || MALI_SOURCE_REPO="$repo"
        [[ -n "$MALI_SOURCE_REF" ]] || MALI_SOURCE_REF="$ref"
        [[ -n "$MALI_DISTRO" ]] || MALI_DISTRO="$distro"
        [[ -n "$MALI_ARCH" ]] || MALI_ARCH="$arch"
        dl_url="$(release_asset_url_for_source "$DOWNLOAD_SOURCE" "$asset")"
        dl_url="${dl_url/"/$DISTRIBUTION_TAG/"/"/$MALI_DISTRIBUTION_TAG/"}"
        dest="$work_dir/$asset"
        download_file "$dl_url" "$dest" || die "下载 Mali 资产失败：$asset" "Failed to download Mali asset: $asset"
        actual_size="$(stat -c '%s' "$dest")" || die "无法读取 Mali 资产大小：$asset" "Unable to read Mali asset size: $asset"
        [[ "$actual_size" == "$size" ]] || die "Mali 资产大小与清单不一致：$asset" "Mali asset size mismatch: $asset"
        validate_sha256_file "$dest" "$sha" || die "Mali 资产 SHA-256 校验失败：$asset" "Mali asset SHA-256 mismatch: $asset"
        case "$asset" in
            *.deb) MALI_DEBS+=("$dest") ;;
            *.tar.gz) MALI_ARCHIVE="$dest" ;;
            *) die "未知的 Mali 资产类型：$asset" "Unknown Mali asset type: $asset" ;;
        esac
    done
}

mali_resolve_gpu_init_bin() {
    local script_dir="${DS_OPERATION_SCRIPT_PATH%/*}"
    if [[ -n "${DROIDSPACES_GPU_INIT_BIN:-}" && -x "$DROIDSPACES_GPU_INIT_BIN" ]]; then
        printf '%s' "$DROIDSPACES_GPU_INIT_BIN"
    elif [[ -x "$script_dir/droidspaces-gpu-init.sh" ]]; then
        printf '%s' "$script_dir/droidspaces-gpu-init.sh"
    elif [[ -x /usr/local/libexec/droidspaces/gpu-init ]]; then
        printf '%s' /usr/local/libexec/droidspaces/gpu-init
    else
        return 1
    fi
}

adreno_prepare_isolated_payload() {
    local work_dir="$1" archive_base
    ADRENO_MEDIA_DOWNLOADED=false
    if [[ -z "$MALI_ARCHIVE" && ${#MALI_DEBS[@]} -eq 0 ]]; then
        [[ -n "${DOWNLOAD_SOURCE:-}" ]] || select_download_source
        detect_target
        check_architecture
        require_commands
        resolve_release_asset
        if [[ "$CHOOSE_VERSION" == true ]]; then
            choose_mesa_version
        fi
        resolve_expected_archive_sha256
        DOWNLOAD_URL="$(download_url_for_source "$DOWNLOAD_SOURCE")" || die \
            "无法构造所选下载源的地址。" "Could not build the selected download-source URL."
        ARCHIVE_FILE="$work_dir/$ARCHIVE_NAME"
        log "正在从 $(download_source_name "$DOWNLOAD_SOURCE") 下载 ${ARCHIVE_NAME}..." \
            "Downloading ${ARCHIVE_NAME} from $(download_source_name "$DOWNLOAD_SOURCE")..."
        download_file "$DOWNLOAD_URL" "$ARCHIVE_FILE" || die \
            "Mesa 驱动下载失败。" "The Mesa driver download failed."
        validate_archive_size "$ARCHIVE_FILE"
        validate_release_asset_checksum "$ARCHIVE_FILE" || die \
            "下载的 ${ARCHIVE_NAME} 未通过 SHA-256 校验。" \
            "Downloaded ${ARCHIVE_NAME} failed SHA-256 verification."
        validate_archive_paths "$ARCHIVE_FILE"
        MALI_ARCHIVE="$ARCHIVE_FILE"
        if [[ -z "$MALI_DRIVER_VERSION" ]]; then
            MALI_DRIVER_VERSION="$(mesa_archive_version 2>/dev/null || true)"
            [[ -n "$MALI_DRIVER_VERSION" ]] || die \
                "无法从归档名称确定 Mesa 版本。" "Could not determine the Mesa version from the archive name."
        fi
        [[ -n "$MALI_SOURCE_REPO" ]] || MALI_SOURCE_REPO="https://github.com/lfdevs/mesa-for-android-container"
        [[ -n "$MALI_SOURCE_REF" ]] || MALI_SOURCE_REF="$DISTRIBUTION_TAG"
        [[ -n "$MALI_DISTRO" ]] || MALI_DISTRO="${DETECTED_DISTRO:-debian13}"
        [[ -n "$MALI_ARCH" ]] || MALI_ARCH=arm64
        if [[ "$INSTALL_SCOPE" != mesa ]]; then
            resolve_media_decode_release
            download_media_decode_driver
            ADRENO_MEDIA_DOWNLOADED=true
        fi
    elif [[ "$INSTALL_SCOPE" != mesa ]]; then
        printf '[install-mesa] %s\n' "$(msg \
            '离线归档模式不包含媒体解码元数据，本次跳过媒体解码驱动；之后可使用 --media-only 更新。' \
            'Offline archive mode has no media decode metadata; skipping the media decode driver for now. Update it later with --media-only.')" >&2
    fi
}

adreno_maybe_detect_target() {
    local prefix_root="${1:-}"
    [[ "$MALI_PROVIDER" == adreno && -z "${PACKAGE_MANAGER:-}" && -z "$(system_root)" && "${prefix_root%/}" == "/opt/droidspaces/gpu" ]] || return 0
    local detected_meta="" detected_pm="" detected_distro="" detected_target=""
    local detected_media_dir="" detected_media_path=""
    if detected_meta="$(
        trap - EXIT
        detect_target >/dev/null 2>&1 || exit 1
        printf '%s\x1f%s\x1f%s\x1f%s\x1f%s\n' \
            "${PACKAGE_MANAGER:-}" \
            "${DETECTED_DISTRO:-}" \
            "${TARGET:-}" \
            "${MEDIA_DRIVER_INSTALL_DIR:-}" \
            "${MEDIA_DRIVER_INSTALL_PATH:-}"
    )"; then
        IFS=$'\x1f' read -r detected_pm detected_distro detected_target detected_media_dir detected_media_path <<< "$detected_meta"
        PACKAGE_MANAGER="$detected_pm"
        [[ -z "$detected_distro" ]] || DETECTED_DISTRO="$detected_distro"
        [[ -z "$detected_target" ]] || TARGET="$detected_target"
        [[ -z "$detected_media_dir" ]] || MEDIA_DRIVER_INSTALL_DIR="$detected_media_dir"
        [[ -z "$detected_media_path" ]] || MEDIA_DRIVER_INSTALL_PATH="$detected_media_path"
    else
        PACKAGE_MANAGER=""
    fi
}

install_mali_driver() {
    require_gpu_common
    validate_mali_provider_name "$MALI_PROVIDER"
    if ! mali_can_write_directly; then
        require_root "$@"
    fi

    local prefix_root manifest_dir provider_dir version
    prefix_root="$(gpu_cfg_prefix_root)"
    manifest_dir="$(gpu_cfg_manifest_dir)"
    provider_dir="${prefix_root%/}/$MALI_PROVIDER"
    local manifest_file="${manifest_dir%/}/${MALI_PROVIDER}.manifest"

    WORK_DIR="$(mktemp -d -t install-mali.XXXXXXXX)" || die "无法创建临时目录。" "Unable to create temporary directory."

    if [[ -z "$MALI_ARCHIVE" && ${#MALI_DEBS[@]} -eq 0 ]]; then
        if [[ "$MALI_PROVIDER" == adreno ]]; then
            adreno_prepare_isolated_payload "$WORK_DIR"
        else
            [[ -n "$DOWNLOAD_SOURCE" ]] || DOWNLOAD_SOURCE=1
            mali_online_fetch "$MALI_PROVIDER" "$WORK_DIR"
        fi
    fi

    adreno_maybe_detect_target "$prefix_root"

    if [[ -n "$MALI_ARCHIVE" && ${#MALI_DEBS[@]} -gt 0 ]]; then
        die "不能同时指定 --archive 和 --debs。" "Cannot specify both --archive and --debs."
    fi

    MALI_ORDERED_DEBS=()
    MALI_SOURCE_SHA256=""
    MALI_DEB_SOURCE_VERSION=""
    if [[ -z "$MALI_ARCHIVE" && ${#MALI_DEBS[@]} -gt 0 ]]; then
        local deb
        for deb in "${MALI_DEBS[@]}"; do
            validate_deb_arm64 "$deb"
        done
        if [[ "$MALI_PROVIDER" == mali-alhkxsj ]]; then
            validate_alhkxsj_dual_debs "${MALI_DEBS[@]}"
            MALI_DEBS=("${MALI_ORDERED_DEBS[@]}")
            if [[ -n "$MALI_DRIVER_VERSION" && "$MALI_DRIVER_VERSION" != "$MALI_DEB_SOURCE_VERSION" ]]; then
                die "指定的驱动版本（${MALI_DRIVER_VERSION}）与 mali-alhkxsj 双包版本（${MALI_DEB_SOURCE_VERSION}）不一致。" \
                    "Requested driver version (${MALI_DRIVER_VERSION}) does not match mali-alhkxsj package version (${MALI_DEB_SOURCE_VERSION})."
            fi
        fi
    fi

    version="${MALI_DRIVER_VERSION:-}"
    if [[ -z "$version" ]]; then
        if [[ "$MALI_PROVIDER" == adreno ]]; then
            archive_base="${MALI_ARCHIVE##*/}"
            version="$(mesa_archive_version "$archive_base" 2>/dev/null || true)"
            [[ -n "$version" ]] || die \
                "Adreno 离线安装需要 --driver-version 或标准归档文件名。" \
                "Adreno offline installation requires --driver-version or a standard archive name."
        elif [[ -n "$MALI_DEB_SOURCE_VERSION" ]]; then
            version="$MALI_DEB_SOURCE_VERSION"
        else
            version="$(isolated_provider_default_version "$MALI_PROVIDER")"
        fi
    fi
    gpu_validate_version "$version" || die "无效的驱动版本号：$version" "Invalid driver version: $version"

    local arch="${MALI_ARCH:-arm64}"
    local distro="${MALI_DISTRO:-debian13}"
    local default_source_repo="unknown" default_source_ref="unknown" default_distro="debian13"
    if [[ "$MALI_PROVIDER" == adreno ]]; then
        default_source_repo="https://github.com/lfdevs/mesa-for-android-container"
        default_source_ref="$DISTRIBUTION_TAG"
        default_distro="${DETECTED_DISTRO:-debian13}"
    fi
    local source_repo="${MALI_SOURCE_REPO:-$default_source_repo}"
    local source_ref="${MALI_SOURCE_REF:-$default_source_ref}"
    distro="${MALI_DISTRO:-$default_distro}"
    local source_sha="local"

    if [[ -n "$MALI_ARCHIVE" ]]; then
        [[ -f "$MALI_ARCHIVE" && ! -L "$MALI_ARCHIVE" ]] || die "找不到归档：$MALI_ARCHIVE" "Archive not found: $MALI_ARCHIVE"
        source_sha="$(sha256sum "$MALI_ARCHIVE" | awk '{print $1}')"
    else
        if [[ "$MALI_PROVIDER" == mali-alhkxsj && -n "$MALI_SOURCE_SHA256" ]]; then
            source_sha="$MALI_SOURCE_SHA256"
        else
            source_sha="$(sha256sum "${MALI_DEBS[0]}" | awk '{print $1}')"
        fi
    fi

    gpu_mkdir_traversable "$provider_dir" || die "无法创建 Mali 隔离目录。" "Failed to create Mali isolated directories."
    gpu_mkdir_traversable "$manifest_dir" || die "无法创建 Mali 隔离目录。" "Failed to create Mali isolated directories."
    chmod 0755 "$provider_dir" "$manifest_dir" 2>/dev/null || true
    MALI_FINAL_PREFIX="$provider_dir/$version"
    MALI_STAGING_DIR="$(mktemp -d "$provider_dir/.staging.${version}.XXXXXXXX")" || die "无法创建暂存目录。" "Failed to create staging directory."
    chmod 0755 "$MALI_STAGING_DIR"

    trap 'cleanup_mali_staging; cleanup' EXIT

    if [[ -n "$MALI_ARCHIVE" ]]; then
        extract_mali_tarball_to_dir "$MALI_ARCHIVE" "$MALI_STAGING_DIR"
    else
        local deb
        for deb in "${MALI_DEBS[@]}"; do
            extract_deb_to_dir "$deb" "$MALI_STAGING_DIR"
        done
    fi

    mali_rewrite_icd_and_validate "$MALI_STAGING_DIR" "$MALI_FINAL_PREFIX" "$MALI_PROVIDER"

    local status="unverified"
    if [[ "$MALI_ALLOW_UNVERIFIED_ELF" == false ]]; then
        local host_m
        host_m="$(uname -m)"
        if [[ "$host_m" == aarch64 || "$host_m" == arm64 ]] && command -v ldd >/dev/null 2>&1; then
            local staged_ld="${MALI_RESOLVED_LIB_DIRS//$MALI_FINAL_PREFIX/$MALI_STAGING_DIR}"
            local missing_out
            missing_out="$(LD_LIBRARY_PATH="$staged_ld" find_missing_shared_libraries "$MALI_STAGING_DIR/${MALI_RESOLVED_ICD_LIB#"$MALI_FINAL_PREFIX/"}")"
            [[ -z "$missing_out" ]] || die "Mali 共享库缺少依赖：$missing_out" "Mali shared library missing dependencies: $missing_out"
            status="verified"
        fi
    fi

    local family
    family="$(isolated_provider_family "$MALI_PROVIDER")" || die \
        "未知的隔离驱动提供方：$MALI_PROVIDER" "Unknown isolated driver provider: $MALI_PROVIDER"

    local manifest_content
    manifest_content="SCHEMA=1"$'\n'
    manifest_content+="DRIVER_ID=${MALI_PROVIDER}"$'\n'
    manifest_content+="GPU_FAMILY=${family}"$'\n'
    manifest_content+="PROVIDER=${MALI_PROVIDER}"$'\n'
    manifest_content+="DRIVER_VERSION=${version}"$'\n'
    manifest_content+="ARCH=${arch}"$'\n'
    manifest_content+="DISTRO=${distro}"$'\n'
    manifest_content+="SOURCE_REPO=${source_repo}"$'\n'
    manifest_content+="SOURCE_REF=${source_ref}"$'\n'
    manifest_content+="SOURCE_SHA256=${source_sha}"$'\n'
    manifest_content+="PREFIX=${MALI_FINAL_PREFIX}"$'\n'
    manifest_content+="LIB_DIRS=${MALI_RESOLVED_LIB_DIRS}"$'\n'
    manifest_content+="DRI_DIRS=${MALI_RESOLVED_DRI_DIRS}"$'\n'
    manifest_content+="EGL_VENDOR_DIR=${MALI_RESOLVED_EGL_VENDOR}"$'\n'
    manifest_content+="GBM_BACKENDS_PATH=${MALI_RESOLVED_GBM_PATH}"$'\n'
    manifest_content+="ICD_PATH=${MALI_RESOLVED_ICD}"$'\n'
    manifest_content+="ICD_LIB_PATH=${MALI_RESOLVED_ICD_LIB}"$'\n'
    manifest_content+="RENDERERS=${MALI_RESOLVED_RENDERERS}"$'\n'
    manifest_content+="CAPABILITIES=${MALI_RESOLVED_CAPS}"$'\n'
    manifest_content+="STATUS=${status}"$'\n'

    gpu_acquire_lock 30 || die "无法获取 GPU 状态锁。" "Failed to acquire GPU state lock."
    trap 'gpu_release_lock; cleanup_mali_staging; cleanup' EXIT

    local prefix_reused=false
    if [[ -e "$MALI_FINAL_PREFIX" || -L "$MALI_FINAL_PREFIX" ]]; then
        if [[ ! -d "$MALI_FINAL_PREFIX" || -L "$MALI_FINAL_PREFIX" ]]; then
            die "隔离驱动前缀路径异常（不是普通目录）：${MALI_FINAL_PREFIX}" \
                "Isolated driver prefix path is invalid (not a regular directory): ${MALI_FINAL_PREFIX}"
        fi
        if isolated_payload_trees_identical "$MALI_STAGING_DIR" "$MALI_FINAL_PREFIX"; then
            prefix_reused=true
        else
            die "拒绝覆盖同版本 ${MALI_PROVIDER} (${version}) 的不同构建内容：${MALI_FINAL_PREFIX}。请递增版本号或使用完全相同的驱动包，以保留可靠回滚点。" \
                "Refusing to overwrite ${MALI_PROVIDER} (${version}) with different content at ${MALI_FINAL_PREFIX}; use a new version or an identical package so rollback remains reliable."
        fi
    fi

    local policy_file selected_file is_active=false active_mode='' active_renderer='' active_drm='none' active_mali=''
    local has_selected=false policy_manual_mali=false
    policy_file="$(gpu_cfg_policy_file)"
    selected_file="$(gpu_cfg_selected_file)"
    if [[ -f "$policy_file" && ! -L "$policy_file" ]] && gpu_read_policy "$policy_file"; then
        if [[ "${GPU_POLICY[MODE]}" == manual && ( "${GPU_POLICY[DRIVER_ID]:-}" == "$MALI_PROVIDER" || "${GPU_POLICY[PROVIDER]:-}" == "$MALI_PROVIDER" ) ]]; then
            is_active=true
            policy_manual_mali=true
            active_mode=manual
            active_renderer="${GPU_POLICY[RENDERER]:-}"
            active_drm="${GPU_POLICY[DRM_RENDER_NODE]:-none}"
            active_mali="${GPU_POLICY[MALI_DEVICE]:-}"
        fi
    fi
    if [[ -f "$selected_file" && ! -L "$selected_file" ]] && gpu_read_selected "$selected_file"; then
        has_selected=true
        if [[ "${GPU_SELECTED[PROVIDER]}" == "$MALI_PROVIDER" ]]; then
            is_active=true
            if [[ "$policy_manual_mali" == true ]]; then
                if [[ -z "$active_mali" || "$active_mali" == none ]]; then
                    active_mali="${GPU_SELECTED[MALI_DEVICE]:-}"
                fi
                if [[ -z "${GPU_POLICY[DRM_RENDER_NODE]:-}" ]]; then
                    active_drm="${GPU_SELECTED[DRM_RENDER_NODE]:-none}"
                fi
            else
                active_mode="${GPU_SELECTED[MODE]}"
                active_renderer="${GPU_SELECTED[RENDERER]}"
                active_drm="${GPU_SELECTED[DRM_RENDER_NODE]}"
                active_mali="${GPU_SELECTED[MALI_DEVICE]:-}"
            fi
        fi
    fi
    if [[ "$is_active" == true && "$family" == mali-kbase && ( -z "$active_mali" || "$active_mali" == none ) ]]; then
        gpu_resolve_probe_user || die "无法确定探测用户。" "Cannot resolve the desktop user for the Mali probe."
        active_mali="$(gpu_first_mali_device_for_probe "$(gpu_cfg_dev_root)")" || \
            die "没有可读写的 Mali 设备节点。" "No accessible Mali device node for the active driver."
    fi
    if [[ "$family" == adreno-kgsl ]]; then
        active_mali='none'
    fi
    [[ -n "$active_renderer" ]] || active_renderer="${MALI_RESOLVED_RENDERERS%%,*}"
    if [[ "$family" == adreno-kgsl && "$active_renderer" == none ]]; then
        active_renderer=kgsl
    fi

    local will_sync_selected=false
    if [[ "$is_active" == true && "$has_selected" == true && "${GPU_SELECTED[PROVIDER]}" == "$MALI_PROVIDER" ]]; then
        will_sync_selected=true
    elif [[ "$policy_manual_mali" == true && ! -e "$selected_file" && ! -L "$selected_file" ]]; then
        # An active install before first login validates the manual selection.
        # Publish that exact device with the manifest, without replacing a bad file.
        will_sync_selected=true
    fi
    # Reusing a prefix can also mean switching back to an older installed
    # version. Only skip the transaction if the published state already matches.
    local selection_current=false
    if [[ "$is_active" == false ]]; then
        selection_current=true
    elif [[ "$will_sync_selected" == true && "$has_selected" == true &&
            "${GPU_SELECTED[MODE]}" == "$active_mode" &&
            "${GPU_SELECTED[GPU_FAMILY]}" == "$family" &&
            "${GPU_SELECTED[DRIVER_VERSION]}" == "$version" &&
            "${GPU_SELECTED[RENDERER]}" == "$active_renderer" &&
            "${GPU_SELECTED[DRM_RENDER_NODE]}" == "$active_drm" &&
            "${GPU_SELECTED[MALI_DEVICE]:-none}" == "${active_mali:-none}" &&
            ( -z "${GPU_SELECTED[MANIFEST_SHA256]:-}" ||
              "${GPU_SELECTED[MANIFEST_SHA256]}" == "$(gpu_file_sha256 "$manifest_file")" ) ]]; then
        selection_current=true
    fi
    if [[ "$prefix_reused" == true && "$selection_current" == true &&
          -f "$manifest_file" && ! -L "$manifest_file" ]] &&
        printf '%s' "$manifest_content" | cmp -s -- "$manifest_file" -; then
        # Media has its own release schedule and is installed by atomic rename.
        if [[ "$MALI_PROVIDER" == adreno && "${ADRENO_MEDIA_DOWNLOADED:-false}" == true ]]; then
            preserve_media
            if ! install_media_decode_driver; then
                restore_preserved_media || true
                die "安装媒体解码驱动失败。" "Failed to install media decode driver."
            fi
            MEDIA_RESTORE_PENDING=false
        fi
        gpu_release_lock
        log "隔离驱动 ${MALI_PROVIDER} (${version}) 未变化，保留原回滚点。" \
            "Isolated driver ${MALI_PROVIDER} (${version}) is unchanged. Preserved the rollback point."
        return 0
    fi

    # Snapshot exact pre-transaction state (including .prev files) for full atomic rollback
    local snap_dir="$WORK_DIR/mali-tx-snap"
    gpu_snapshot_file "$manifest_file" "$snap_dir" manifest || die "无法快照原 Mali 清单。" "Failed to snapshot existing Mali manifest."
    gpu_snapshot_file "$selected_file" "$snap_dir" selected || die "无法快照原 selected.conf。" "Failed to snapshot existing selected.conf."
    gpu_snapshot_file "$policy_file" "$snap_dir" policy || die "无法快照原 gpu.conf。" "Failed to snapshot existing gpu.conf."

    if [[ "$MALI_PROVIDER" == adreno && "${ADRENO_MEDIA_DOWNLOADED:-false}" == true ]]; then
        preserve_media || die "无法备份现有媒体解码驱动。" "Could not preserve the existing media decode driver."
    fi

    local backup_prefix="" candidate_manifest="${manifest_file}.candidate.$$" prefix_installed=false
    local rollback_restore_media=false
    if [[ -f "$manifest_file" ]]; then
        gpu_backup_file "$manifest_file" || {
            mali_install_rollback_tx "$manifest_file" "$selected_file" "$policy_file" "$snap_dir" \
                "$MALI_FINAL_PREFIX" "$backup_prefix" "$prefix_installed" "$candidate_manifest" "$rollback_restore_media"
            die "无法备份原 Mali 清单。" "Failed to back up existing Mali manifest."
        }
    fi
    if [[ "$will_sync_selected" == true && "$has_selected" == true && -f "$policy_file" && ! -L "$policy_file" ]]; then
        gpu_backup_file "$policy_file" || {
            mali_install_rollback_tx "$manifest_file" "$selected_file" "$policy_file" "$snap_dir" \
                "$MALI_FINAL_PREFIX" "$backup_prefix" "$prefix_installed" "$candidate_manifest" "$rollback_restore_media"
            die "无法备份原 gpu.conf。" "Failed to back up existing gpu.conf."
        }
    fi
    if [[ "$prefix_reused" != true ]]; then
        if [[ -e "$MALI_FINAL_PREFIX" || -L "$MALI_FINAL_PREFIX" ]]; then
            local backup_candidate="$provider_dir/.backup.${version}.$$"
            mv -Tf -- "$MALI_FINAL_PREFIX" "$backup_candidate" || {
                mali_install_rollback_tx "$manifest_file" "$selected_file" "$policy_file" "$snap_dir" \
                    "$MALI_FINAL_PREFIX" "$backup_prefix" "$prefix_installed" "$candidate_manifest" "$rollback_restore_media"
                die "无法备份旧版本前缀。" "Failed to back up previous version prefix."
            }
            backup_prefix="$backup_candidate"
        fi
        if ! mv -Tf -- "$MALI_STAGING_DIR" "$MALI_FINAL_PREFIX"; then
            mali_install_rollback_tx "$manifest_file" "$selected_file" "$policy_file" "$snap_dir" \
                "$MALI_FINAL_PREFIX" "$backup_prefix" "$prefix_installed" "$candidate_manifest" "$rollback_restore_media"
            die "无法提交新 Mali 前缀。" "Failed to commit new Mali prefix."
        fi
        MALI_STAGING_DIR=""
        prefix_installed=true
    fi

    if ! gpu_atomic_write "$candidate_manifest" 0644 "$manifest_content"; then
        mali_install_rollback_tx "$manifest_file" "$selected_file" "$policy_file" "$snap_dir" \
            "$MALI_FINAL_PREFIX" "$backup_prefix" "$prefix_installed" "$candidate_manifest" "$rollback_restore_media"
        die "无法写入 Mali 候选驱动清单。" "Failed to write candidate Mali driver manifest."
    fi

    if [[ "$is_active" == true ]]; then
        local init_bin=''
        init_bin="$(mali_resolve_gpu_init_bin)" || {
            mali_install_rollback_tx "$manifest_file" "$selected_file" "$policy_file" "$snap_dir" \
                "$MALI_FINAL_PREFIX" "$backup_prefix" "$prefix_installed" "$candidate_manifest" "$rollback_restore_media"
            die "找不到 gpu-init，无法在升级前验证当前激活的 Mali 驱动。" \
                "gpu-init not found; cannot validate active Mali driver upgrade."
        }
        if ! DROIDSPACES_GPU_LOCK_HELD=1 "$init_bin" --probe-candidate "$MALI_PROVIDER" "$active_renderer" "$active_drm" "$candidate_manifest" "$active_mali"; then
            mali_install_rollback_tx "$manifest_file" "$selected_file" "$policy_file" "$snap_dir" \
                "$MALI_FINAL_PREFIX" "$backup_prefix" "$prefix_installed" "$candidate_manifest" "$rollback_restore_media"
            die "新版本 ${MALI_PROVIDER} (${version}) 探测失败，已回滚保留原版本与当前配置。" \
                "New ${MALI_PROVIDER} (${version}) probe failed; rolled back to previous version and preserved active configuration."
        fi
    fi

    if ! mv -Tf -- "$candidate_manifest" "$manifest_file"; then
        mali_install_rollback_tx "$manifest_file" "$selected_file" "$policy_file" "$snap_dir" \
            "$MALI_FINAL_PREFIX" "$backup_prefix" "$prefix_installed" "$candidate_manifest" "$rollback_restore_media"
        die "无法提交 Mali 驱动清单。" "Failed to commit Mali driver manifest."
    fi

    if [[ "$will_sync_selected" == true ]]; then
        if ! gpu_write_selected_file "$active_mode" "$family" "$MALI_PROVIDER" "$active_renderer" "$version" "$active_drm" "$active_mali"; then
            mali_install_rollback_tx "$manifest_file" "$selected_file" "$policy_file" "$snap_dir" \
                "$MALI_FINAL_PREFIX" "$backup_prefix" "$prefix_installed" "$candidate_manifest" "$rollback_restore_media"
            die "无法同步更新 selected.conf 中的驱动版本，已回滚恢复原版本与清单。" \
                "Failed to update driver version in selected.conf; rolled back prefix and manifest."
        fi
    fi

    if [[ "$MALI_PROVIDER" == adreno && "${ADRENO_MEDIA_DOWNLOADED:-false}" == true ]]; then
        if ! install_media_decode_driver; then
            mali_install_rollback_tx "$manifest_file" "$selected_file" "$policy_file" "$snap_dir" \
                "$MALI_FINAL_PREFIX" "$backup_prefix" "$prefix_installed" "$candidate_manifest" true
            die "安装媒体解码驱动失败，已回滚隔离 Adreno 驱动和原媒体驱动。" \
                "Failed to install the media decode driver; rolled back the isolated Adreno driver and previous media driver."
        fi
        MEDIA_RESTORE_PENDING=false
        [[ -z "$MEDIA_PRESERVED_DIR" ]] || rm -rf -- "$MEDIA_PRESERVED_DIR" || true
    fi

    [[ -z "$backup_prefix" ]] || rm -rf -- "$backup_prefix" || true
    if [[ "$MALI_PROVIDER" == adreno && "$EUID" -eq 0 ]]; then
        record_component_version "$version"
    fi
    gpu_release_lock
    log "已安装隔离驱动 ${MALI_PROVIDER} (${version}) -> ${MALI_FINAL_PREFIX}" \
        "Installed isolated driver ${MALI_PROVIDER} (${version}) -> ${MALI_FINAL_PREFIX}"
}

isolated_cleanup_after_uninstall() {
    local provider="${1:-${MALI_PROVIDER:-}}"
    local effective_uid="${2:-$EUID}"
    if [[ "$provider" == adreno && "$effective_uid" -eq 0 ]]; then
        rm -f -- "$COMPONENT_STATE_DIR/mesa.version" "$COMPONENT_STATE_DIR/mesa.packages.tsv" 2>/dev/null || true
    fi
    if [[ "$provider" == adreno && "$INSTALL_SCOPE" != mesa && -n "${MEDIA_DRIVER_INSTALL_PATH:-}" ]]; then
        uninstall_media_driver
    fi
}

uninstall_mali_driver() {
    require_gpu_common
    validate_mali_provider_name "$MALI_PROVIDER"
    if ! mali_can_write_directly; then
        require_root "$@"
    fi
    local prefix_root manifest_dir provider_dir manifest_file policy_file selected_file
    prefix_root="$(gpu_cfg_prefix_root)"
    manifest_dir="$(gpu_cfg_manifest_dir)"
    provider_dir="${prefix_root%/}/$MALI_PROVIDER"
    manifest_file="${manifest_dir%/}/${MALI_PROVIDER}.manifest"
    policy_file="$(gpu_cfg_policy_file)"
    selected_file="$(gpu_cfg_selected_file)"

    WORK_DIR="$(mktemp -d -t uninstall-mali.XXXXXXXX)" || die "无法创建临时目录。" "Unable to create temporary directory."
    gpu_acquire_lock 30 || die "无法获取 GPU 状态锁。" "Failed to acquire GPU state lock."
    trap 'gpu_release_lock; cleanup' EXIT

    local is_active=false had_policy=false policy_was_manual=false had_selected=false
    if [[ -f "$policy_file" && ! -L "$policy_file" ]] && gpu_read_policy "$policy_file"; then
        had_policy=true
        if [[ "${GPU_POLICY[MODE]}" == manual && ( "${GPU_POLICY[DRIVER_ID]:-}" == "$MALI_PROVIDER" || "${GPU_POLICY[PROVIDER]:-}" == "$MALI_PROVIDER" ) ]]; then
            is_active=true
            policy_was_manual=true
        fi
    fi
    if [[ -f "$selected_file" && ! -L "$selected_file" ]] && gpu_read_selected "$selected_file"; then
        had_selected=true
        if [[ "${GPU_SELECTED[PROVIDER]}" == "$MALI_PROVIDER" ]]; then
            is_active=true
        fi
    fi

    if [[ "$is_active" == false ]]; then
        if [[ -f "$manifest_file" ]]; then
            gpu_backup_file "$manifest_file" || true
            rm -f -- "$manifest_file"
        fi
        if [[ -d "$provider_dir" && ! -L "$provider_dir" ]]; then
            rm -rf -- "$provider_dir"
        fi
        isolated_cleanup_after_uninstall
        gpu_release_lock
        log "已卸载未选中的隔离驱动：${MALI_PROVIDER}" "Uninstalled unselected isolated driver: ${MALI_PROVIDER}"
        return 0
    fi

    # Active driver uninstall: snapshot all state and probe replacement with --force-auto
    # WITHOUT mutating policy_file beforehand.
    local snap_dir="$WORK_DIR/mali-uninstall-snap" init_bin='' replaced=false
    gpu_snapshot_file "$manifest_file" "$snap_dir" manifest || die "无法快照 Mali 清单。" "Failed to snapshot Mali manifest."
    gpu_snapshot_file "$policy_file" "$snap_dir" policy || die "无法快照 GPU 策略。" "Failed to snapshot GPU policy."
    gpu_snapshot_file "$selected_file" "$snap_dir" selected || die "无法快照 selected.conf。" "Failed to snapshot selected.conf."

    if [[ -f "$manifest_file" ]]; then
        gpu_backup_file "$manifest_file" || {
            gpu_rollback_snapshot "$manifest_file" "$snap_dir" manifest || true
            die "无法备份原 Mali 清单。" "Failed to back up Mali manifest."
        }
        rm -f -- "$manifest_file"
    fi

    if init_bin="$(mali_resolve_gpu_init_bin)"; then
        if DROIDSPACES_GPU_LOCK_HELD=1 "$init_bin" --force-redetect --force-auto >/dev/null 2>&1; then
            if gpu_read_selected "$selected_file" && [[ "${GPU_SELECTED[PROVIDER]}" != "$MALI_PROVIDER" ]]; then
                replaced=true
            fi
        fi
    fi

    if [[ "$replaced" == true ]]; then
        if [[ "$policy_was_manual" == true ]]; then
            if ! gpu_backup_file "$policy_file" || ! gpu_atomic_write "$policy_file" 0644 $'SCHEMA=1\nMODE=auto\n'; then
                gpu_rollback_snapshot "$manifest_file" "$snap_dir" manifest || true
                gpu_rollback_snapshot "$policy_file" "$snap_dir" policy || true
                gpu_rollback_snapshot "$selected_file" "$snap_dir" selected || true
                gpu_release_lock
                die "切换策略为 auto 失败，已回滚卸载。" "Failed to update policy to auto; rolled back uninstall."
            fi
        fi
        if [[ -d "$provider_dir" && ! -L "$provider_dir" ]]; then
            rm -rf -- "$provider_dir"
        fi
        isolated_cleanup_after_uninstall
        gpu_release_lock
        log "已卸载 ${MALI_PROVIDER} 并自动切换到 ${GPU_SELECTED[PROVIDER]}。" \
            "Uninstalled ${MALI_PROVIDER} and transitioned active GPU profile to ${GPU_SELECTED[PROVIDER]}."
        return 0
    fi

    if [[ "$MALI_FORCE_UNINSTALL" == true ]]; then
        if [[ "$policy_was_manual" == true ]]; then
            gpu_backup_file "$policy_file" || true
            gpu_atomic_write "$policy_file" 0644 $'SCHEMA=1\nMODE=auto\n' || true
        fi
        if [[ -d "$provider_dir" && ! -L "$provider_dir" ]]; then
            rm -rf -- "$provider_dir"
        fi
        rm -f -- "$selected_file" || true
        isolated_cleanup_after_uninstall
        gpu_release_lock
        log "已强制卸载当前激活的驱动 ${MALI_PROVIDER}；下次启动将重新探测。" \
            "Force-uninstalled active driver ${MALI_PROVIDER}; GPU re-detection will run on next boot."
        return 0
    fi

    # Roll back cleanly so next desktop session keeps working!
    gpu_rollback_snapshot "$manifest_file" "$snap_dir" manifest || true
    gpu_rollback_snapshot "$policy_file" "$snap_dir" policy || true
    gpu_rollback_snapshot "$selected_file" "$snap_dir" selected || true
    gpu_release_lock
    die "无法卸载当前正在使用的 ${MALI_PROVIDER}：未找到可用的替代硬件驱动（已回滚保留原配置）。请先切换到其他驱动或运行 'droidspaces-gpu --set-profile software'，或使用 --force。" \
        "Refusing to uninstall active ${MALI_PROVIDER}: no working replacement hardware driver found (rolled back cleanly). Switch profiles or run 'droidspaces-gpu --set-profile software' first, or pass --force."
}

register_system_manifest() {
    local kind="$1" ver="${2:-system}"
    shift $(( $# >= 2 ? 2 : $# ))
    require_gpu_common
    if ! mali_can_write_directly; then
        require_root "$@"
    fi
    local manifest_dir manifest_file icd_path="" icd_lib="" lib_dirs="" dri_dirs="" egl_dir="" gbm_dir=""
    manifest_dir="$(gpu_cfg_manifest_dir)"
    gpu_mkdir_traversable "$manifest_dir" || die "无法创建清单目录：$manifest_dir" "Failed to create manifest directory: $manifest_dir"
    chmod 0755 "$manifest_dir" 2>/dev/null || true

    local d
    for d in /usr/lib/aarch64-linux-gnu /usr/lib64 /usr/lib; do
        [[ -d "$d" ]] && lib_dirs+="${lib_dirs:+:}$d"
        [[ -d "$d/dri" ]] && dri_dirs+="${dri_dirs:+:}$d/dri"
        [[ -d "$d/gbm" ]] && gbm_dir+="${gbm_dir:+:}$d/gbm"
    done
    [[ -n "$lib_dirs" ]] || lib_dirs="/usr/lib/aarch64-linux-gnu"
    [[ -n "$dri_dirs" ]] || dri_dirs="/usr/lib/aarch64-linux-gnu/dri"
    for d in /usr/share/glvnd/egl_vendor.d /etc/glvnd/egl_vendor.d; do
        [[ -d "$d" ]] && { egl_dir="$d"; break; }
    done

    local cand content
    if [[ "$kind" == adreno ]]; then
        for cand in /usr/share/vulkan/icd.d/freedreno_icd.aarch64.json /usr/share/vulkan/icd.d/freedreno_icd.json; do
            if [[ -f "$cand" ]]; then icd_path="$cand"; break; fi
        done
        for cand in /usr/lib/aarch64-linux-gnu/libvulkan_freedreno.so /usr/lib64/libvulkan_freedreno.so /usr/lib/libvulkan_freedreno.so; do
            if [[ -f "$cand" ]]; then icd_lib="$cand"; break; fi
        done
    else
        for cand in /usr/share/vulkan/icd.d/lvp_icd.aarch64.json /usr/share/vulkan/icd.d/lvp_icd.json; do
            if [[ -f "$cand" ]]; then icd_path="$cand"; break; fi
        done
        for cand in /usr/lib/aarch64-linux-gnu/libvulkan_lvp.so /usr/lib64/libvulkan_lvp.so /usr/lib/libvulkan_lvp.so; do
            if [[ -f "$cand" ]]; then icd_lib="$cand"; break; fi
        done
    fi
    if [[ -n "$icd_path" && -z "$icd_lib" ]] && command -v python3 >/dev/null 2>&1; then
        icd_lib="$(python3 - "$icd_path" "$lib_dirs" <<'PY' 2>/dev/null || true
import json, os, sys
icd_path, lib_dirs_raw = sys.argv[1], sys.argv[2]
with open(icd_path, "r", encoding="utf-8") as f:
    raw_lib = json.load(f)["ICD"]["library_path"]
if not isinstance(raw_lib, str) or not raw_lib:
    sys.exit(1)
cand = ""
if raw_lib.startswith("/"):
    cand = raw_lib
elif "/" in raw_lib:
    cand = os.path.join(os.path.dirname(icd_path), raw_lib)
else:
    for d in [d for d in lib_dirs_raw.split(":") if d] + ["/usr/lib/aarch64-linux-gnu", "/usr/lib64", "/usr/lib"]:
        p = os.path.join(d, raw_lib)
        if os.path.isfile(p) and os.access(p, os.R_OK):
            cand = p
            break
if cand and os.path.isfile(cand) and os.access(cand, os.R_OK):
    print(cand)
else:
    sys.exit(1)
PY
)"
    fi
    if [[ -n "$icd_path" && -z "$icd_lib" ]]; then
        icd_path=""
    fi

    if [[ "$kind" == adreno ]]; then
        manifest_file="${manifest_dir%/}/adreno.manifest"
        content="SCHEMA=1"$'\n'"DRIVER_ID=adreno"$'\n'"GPU_FAMILY=adreno-kgsl"$'\n'"PROVIDER=adreno"$'\n'
        content+="DRIVER_VERSION=${ver}"$'\n'"ARCH=arm64"$'\n'"DISTRO=system"$'\n'
        content+="SOURCE_REPO=https://github.com/lfdevs/mesa-for-android-container"$'\n'"SOURCE_REF=system"$'\n'"SOURCE_SHA256=local"$'\n'
        content+="PREFIX=/usr"$'\n'"LIB_DIRS=${lib_dirs}"$'\n'"DRI_DIRS=${dri_dirs}"$'\n'
        content+="EGL_VENDOR_DIR=${egl_dir}"$'\n'"GBM_BACKENDS_PATH=${gbm_dir}"$'\n'
        content+="ICD_PATH=${icd_path}"$'\n'"ICD_LIB_PATH=${icd_lib}"$'\n'
        content+="RENDERERS=kgsl,zink"$'\n'"CAPABILITIES=kgsl,turnip,zink"$'\n'"STATUS=verified"$'\n'
    else
        manifest_file="${manifest_dir%/}/software.manifest"
        content="SCHEMA=1"$'\n'"DRIVER_ID=software"$'\n'"GPU_FAMILY=software"$'\n'"PROVIDER=software"$'\n'
        content+="DRIVER_VERSION=${ver}"$'\n'"ARCH=arm64"$'\n'"DISTRO=system"$'\n'
        content+="SOURCE_REPO=system"$'\n'"SOURCE_REF=system"$'\n'"SOURCE_SHA256=local"$'\n'
        content+="PREFIX=/usr"$'\n'"LIB_DIRS=${lib_dirs}"$'\n'"DRI_DIRS=${dri_dirs}"$'\n'
        content+="EGL_VENDOR_DIR=${egl_dir}"$'\n'"GBM_BACKENDS_PATH=${gbm_dir}"$'\n'
        content+="ICD_PATH=${icd_path}"$'\n'"ICD_LIB_PATH=${icd_lib}"$'\n'
        content+="RENDERERS=llvmpipe,softpipe"$'\n'"CAPABILITIES=software,llvmpipe,softpipe"$'\n'"STATUS=verified"$'\n'
    fi
    local lock_acquired=false
    if [[ "${DROIDSPACES_GPU_LOCK_HELD:-0}" != 1 ]]; then
        gpu_acquire_lock 30 || die "无法获取 GPU 状态锁。" "Failed to acquire GPU state lock."
        lock_acquired=true
    fi

    local policy_file selected_file is_active=false policy_manual_kind=false sync_selected=false snap_dir
    local active_mode='' active_family='' active_renderer='' active_drm='none' active_mali='none'
    local candidate_manifest="${manifest_file}.candidate.$$"
    policy_file="$(gpu_cfg_policy_file)"
    selected_file="$(gpu_cfg_selected_file)"
    if [[ -f "$policy_file" && ! -L "$policy_file" ]] && gpu_read_policy "$policy_file"; then
        if [[ "${GPU_POLICY[MODE]}" == manual && ( "${GPU_POLICY[DRIVER_ID]:-}" == "$kind" || "${GPU_POLICY[PROVIDER]:-}" == "$kind" ) ]]; then
            is_active=true
            policy_manual_kind=true
            active_mode=manual
            active_family="${GPU_POLICY[GPU_FAMILY]:-}"
            active_renderer="${GPU_POLICY[RENDERER]:-}"
            active_drm="${GPU_POLICY[DRM_RENDER_NODE]:-none}"
            active_mali="${GPU_POLICY[MALI_DEVICE]:-none}"
        fi
    fi
    if [[ -f "$selected_file" && ! -L "$selected_file" ]] && gpu_read_selected "$selected_file"; then
        if [[ "${GPU_SELECTED[PROVIDER]}" == "$kind" ]]; then
            is_active=true
            if [[ "$policy_manual_kind" == true ]]; then
                if [[ -z "${GPU_POLICY[DRM_RENDER_NODE]:-}" ]]; then
                    active_drm="${GPU_SELECTED[DRM_RENDER_NODE]:-none}"
                fi
                if [[ -z "$active_mali" || "$active_mali" == none ]]; then
                    active_mali="${GPU_SELECTED[MALI_DEVICE]:-none}"
                fi
            else
                active_mode="${GPU_SELECTED[MODE]}"
                active_family="${GPU_SELECTED[GPU_FAMILY]}"
                active_renderer="${GPU_SELECTED[RENDERER]}"
                active_drm="${GPU_SELECTED[DRM_RENDER_NODE]}"
                active_mali="${GPU_SELECTED[MALI_DEVICE]:-none}"
            fi
            sync_selected=true
        fi
    fi
    if [[ -z "$active_family" ]]; then
        [[ "$kind" == adreno ]] && active_family=adreno-kgsl || active_family=software
    fi
    if [[ -z "$active_renderer" ]]; then
        [[ "$kind" == adreno ]] && active_renderer=kgsl || active_renderer=llvmpipe
    fi
    [[ -n "$active_drm" ]] || active_drm=none
    [[ -n "$active_mali" ]] || active_mali=none

    snap_dir="$(mktemp -d)" || {
        [[ "$lock_acquired" == false ]] || gpu_release_lock
        die "无法创建快照目录。" "Failed to create snapshot directory."
    }
    if ! gpu_snapshot_file "$manifest_file" "$snap_dir" manifest || \
       ! gpu_snapshot_file "$selected_file" "$snap_dir" selected || \
       ! gpu_snapshot_file "$policy_file" "$snap_dir" policy; then
        rm -rf -- "$snap_dir" 2>/dev/null || true
        [[ "$lock_acquired" == false ]] || gpu_release_lock
        die "无法快照原清单：$manifest_file" "Failed to snapshot existing manifest: $manifest_file"
    fi
    if [[ -f "$manifest_file" && ! -L "$manifest_file" ]]; then
        gpu_backup_file "$manifest_file" || {
            gpu_rollback_snapshot "$manifest_file" "$snap_dir" manifest || true
            gpu_rollback_snapshot "$policy_file" "$snap_dir" policy || true
            rm -rf -- "$snap_dir" 2>/dev/null || true
            [[ "$lock_acquired" == false ]] || gpu_release_lock
            die "无法备份原清单：$manifest_file" "Failed to back up existing manifest: $manifest_file"
        }
    fi
    if [[ "$sync_selected" == true && -f "$policy_file" && ! -L "$policy_file" ]]; then
        gpu_backup_file "$policy_file" || {
            gpu_rollback_snapshot "$manifest_file" "$snap_dir" manifest || true
            gpu_rollback_snapshot "$policy_file" "$snap_dir" policy || true
            rm -rf -- "$snap_dir" 2>/dev/null || true
            [[ "$lock_acquired" == false ]] || gpu_release_lock
            die "无法备份原 gpu.conf：$policy_file" "Failed to back up existing gpu.conf: $policy_file"
        }
    fi

    if ! gpu_atomic_write "$candidate_manifest" 0644 "$content"; then
        rm -f -- "$candidate_manifest" 2>/dev/null || true
        gpu_rollback_snapshot "$manifest_file" "$snap_dir" manifest || true
        gpu_rollback_snapshot "$selected_file" "$snap_dir" selected || true
        gpu_rollback_snapshot "$policy_file" "$snap_dir" policy || true
        rm -rf -- "$snap_dir" 2>/dev/null || true
        [[ "$lock_acquired" == false ]] || gpu_release_lock
        die "无法写入候选清单：$candidate_manifest" "Failed to write candidate manifest: $candidate_manifest"
    fi

    if [[ "$is_active" == true ]]; then
        local init_bin=''
        init_bin="$(mali_resolve_gpu_init_bin)" || {
            rm -f -- "$candidate_manifest" 2>/dev/null || true
            gpu_rollback_snapshot "$manifest_file" "$snap_dir" manifest || true
            gpu_rollback_snapshot "$selected_file" "$snap_dir" selected || true
            gpu_rollback_snapshot "$policy_file" "$snap_dir" policy || true
            rm -rf -- "$snap_dir" 2>/dev/null || true
            [[ "$lock_acquired" == false ]] || gpu_release_lock
            die "找不到 gpu-init，无法在注册前验证当前激活的 ${kind} 驱动。" \
                "gpu-init not found; cannot validate active ${kind} driver registration."
        }
        if ! DROIDSPACES_GPU_LOCK_HELD=1 "$init_bin" --probe-candidate "$kind" "$active_renderer" "$active_drm" "$candidate_manifest" "$active_mali"; then
            rm -f -- "$candidate_manifest" 2>/dev/null || true
            gpu_rollback_snapshot "$manifest_file" "$snap_dir" manifest || true
            gpu_rollback_snapshot "$selected_file" "$snap_dir" selected || true
            gpu_rollback_snapshot "$policy_file" "$snap_dir" policy || true
            rm -rf -- "$snap_dir" 2>/dev/null || true
            [[ "$lock_acquired" == false ]] || gpu_release_lock
            die "新版本 ${kind} (${ver}) 探测失败，已回滚保留原清单与当前配置。" \
                "New ${kind} (${ver}) probe failed; rolled back manifest and preserved active configuration."
        fi
    fi

    if ! chmod 0644 "$candidate_manifest" || ! mv -f -- "$candidate_manifest" "$manifest_file"; then
        rm -f -- "$candidate_manifest" 2>/dev/null || true
        gpu_rollback_snapshot "$manifest_file" "$snap_dir" manifest || true
        gpu_rollback_snapshot "$selected_file" "$snap_dir" selected || true
        gpu_rollback_snapshot "$policy_file" "$snap_dir" policy || true
        rm -rf -- "$snap_dir" 2>/dev/null || true
        [[ "$lock_acquired" == false ]] || gpu_release_lock
        die "无法提交清单：$manifest_file" "Failed to commit manifest: $manifest_file"
    fi

    if [[ "$sync_selected" == true ]]; then
        if ! gpu_write_selected_file "$active_mode" "$active_family" "$kind" "$active_renderer" "$ver" "$active_drm" "$active_mali"; then
            gpu_rollback_snapshot "$manifest_file" "$snap_dir" manifest || true
            gpu_rollback_snapshot "$selected_file" "$snap_dir" selected || true
            gpu_rollback_snapshot "$policy_file" "$snap_dir" policy || true
            rm -rf -- "$snap_dir" 2>/dev/null || true
            [[ "$lock_acquired" == false ]] || gpu_release_lock
            die "无法同步更新 selected.conf 中的驱动版本，已回滚清单。" \
                "Failed to synchronize driver version in selected.conf; rolled back manifest."
        fi
    fi

    rm -rf -- "$snap_dir" 2>/dev/null || true
    [[ "$lock_acquired" == false ]] || gpu_release_lock
    log "已注册驱动清单：${manifest_file}" "Registered driver manifest: ${manifest_file}"
}

legacy_compat_require_tools() {
    local tool
    for tool in dpkg-query dpkg python3; do
        command -v "$tool" >/dev/null 2>&1 || die \
            "旧版 Turnip 兼容包管理需要 ${tool}。" \
            "Legacy Turnip ICD compatibility management requires ${tool}."
    done
}

legacy_compat_dpkg_path() {
    local rooted="$1" root
    root="$(system_root)"
    if [[ -n "$root" && "$rooted" == "$root"/* ]]; then
        printf '%s' "${rooted#"$root"}"
    else
        printf '%s' "$rooted"
    fi
}

legacy_compat_query_providers() {
    command -v dpkg-query >/dev/null 2>&1 || return 1
    # binary:Package can append :arm64. Compare the unqualified name only
    # after checking the provider architecture, including held packages.
    LC_ALL=C dpkg-query -W -f='${Package}\t${db:Status-Abbrev}\t${Provides}\t${Architecture}\n' 2>/dev/null | \
        awk -F '\t' '
            {
                status = $2
                gsub(/[[:space:]]/, "", status)
                if (status !~ /^[ih]i$/ || ($4 != "arm64" && $4 != "all")) next
                n = split($3, tokens, ",")
                for (i = 1; i <= n; i++) {
                    token = tokens[i]
                    gsub(/^[[:space:]]+|[[:space:]]+$/, "", token)
                    if (token ~ /^vulkan-icd([[:space:]]|$|\()/) {
                        print $1
                        break
                    }
                }
            }
        ' | LC_ALL=C sort -u
}

legacy_compat_installed_version() {
    command -v dpkg-query >/dev/null 2>&1 || return 1
    local output
    output="$(LC_ALL=C dpkg-query -W -f='${db:Status-Abbrev}\t${Version}\n' droidspaces-turnip-icd 2>/dev/null)" || return 1
    output="${output%%$'\n'*}"
    [[ "${output%%$'\t'*}" == ii* ]] || return 1
    printf '%s' "${output#*$'\t'}"
}

legacy_compat_is_installed() {
    legacy_compat_installed_version >/dev/null 2>&1
}

legacy_compat_has_record() {
    command -v dpkg-query >/dev/null 2>&1 || return 1
    local output status
    output="$(LC_ALL=C dpkg-query -W -f='${db:Status-Abbrev}\t${Version}\n' droidspaces-turnip-icd 2>/dev/null)" || return 1
    output="${output%%$'\n'*}"
    status="${output%%$'\t'*}"
    [[ "$status" == i* || "$status" == rc ]] || return 1
    [[ -n "$output" ]]
}

legacy_compat_path_owners() {
    local rooted="$1" query output line owner
    command -v dpkg-query >/dev/null 2>&1 || return 1
    query="$(legacy_compat_dpkg_path "$rooted")"
    output="$(LC_ALL=C dpkg-query -S "$query" 2>/dev/null)" || return 1
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        owner="${line%%:*}"
        # dpkg-query -S prints "pkg[,pkg]: /path" or "diversion by ..."
        case "$line" in
            *": $query"|*": ${query#/}"*) ;;
        esac
        if [[ "$owner" == *" "* || "$owner" == "diversion"* ]]; then
            continue
        fi
        local IFS=','
        local part
        for part in $owner; do
            [[ -n "$part" ]] || continue
            printf '%s\n' "$part"
        done
    done <<< "$output" | LC_ALL=C sort -u
}

legacy_compat_package_version() {
    local package="$1" version
    version="$(LC_ALL=C dpkg-query -W -f='${Version}' "$package" 2>/dev/null)" || return 1
    version="${version%%$'\n'*}"
    [[ "$version" =~ ^[0-9A-Za-z][0-9A-Za-z.+:~_-]{0,63}$ ]] || return 1
    printf '%s' "$version"
}

legacy_compat_current_state_paths() {
    local root; root="$(system_root)"
    local line path
    if command -v dpkg-query >/dev/null 2>&1; then
        while IFS= read -r line; do
            [[ "$line" == /usr/* || "$line" == /lib/* || "$line" == /etc/* ]] || continue
            path="${root}${line}"
            if [[ -f "$path" || -L "$path" ]]; then
                printf '%s\n' "$path"
            fi
        done < <(LC_ALL=C dpkg-query -L droidspaces-turnip-icd 2>/dev/null || true)
    fi
}

legacy_compat_detect_turnip() {
    LEGACY_TURNIP_ICD=""
    LEGACY_TURNIP_LIB=""
    LEGACY_TURNIP_LIB_REAL=""
    LEGACY_TURNIP_ERROR=""
    local root icd_dir cand
    root="$(system_root)"
    icd_dir="$root/usr/share/vulkan/icd.d"
    local -a candidates=()
    for cand in "$icd_dir/freedreno_icd.aarch64.json" "$icd_dir/freedreno_icd.json"; do
        [[ -e "$cand" || -L "$cand" ]] && candidates+=("$cand")
    done
    if ((${#candidates[@]} == 0)); then
        LEGACY_TURNIP_ERROR="未找到 freedreno/Turnip 的 Vulkan ICD JSON（$icd_dir）"
        return 1
    fi
    if [[ -e "$icd_dir/freedreno_icd.aarch64.json" || -L "$icd_dir/freedreno_icd.aarch64.json" ]]; then
        LEGACY_TURNIP_ICD="$icd_dir/freedreno_icd.aarch64.json"
    else
        LEGACY_TURNIP_ICD="${candidates[0]}"
    fi
    if ((${#candidates[@]} > 1)); then
        LEGACY_TURNIP_ERROR="检测到多个 freedreno/Turnip ICD JSON，拒绝重复注册：${candidates[*]}"
        return 1
    fi
    if [[ ! -f "$LEGACY_TURNIP_ICD" || -L "$LEGACY_TURNIP_ICD" || ! -r "$LEGACY_TURNIP_ICD" ]]; then
        LEGACY_TURNIP_ERROR="Turnip ICD JSON 不是可读的普通文件：$LEGACY_TURNIP_ICD"
        return 1
    fi
    local resolved
    resolved="$(python3 - "$root" "$LEGACY_TURNIP_ICD" <<'PY'
import json, os, sys
root = sys.argv[1].rstrip("/")
icd_path = sys.argv[2]
try:
    data = json.load(open(icd_path, "r", encoding="utf-8"))
    raw = data["ICD"]["library_path"]
    if not isinstance(raw, str) or not raw:
        raise ValueError("missing ICD.library_path")
except Exception as exc:
    raise SystemExit(f"invalid ICD JSON: {exc}")
def rooted(path):
    if path.startswith("/"):
        return (root + path) if root else path
    return None
cand = None
if raw.startswith("/"):
    cand = rooted(raw)
elif "/" in raw:
    cand = os.path.join(os.path.dirname(icd_path), raw)
else:
    for rel in ("/usr/lib/aarch64-linux-gnu", "/usr/lib64", "/usr/lib",
                "/lib/aarch64-linux-gnu", "/lib64", "/lib"):
        p = rooted(rel + "/" + raw)
        if p and os.path.exists(p):
            cand = p
            break
if not cand or not os.path.exists(cand):
    raise SystemExit(f"ICD library_path not found: {raw}")
base = root if root else "/"
real = os.path.realpath(cand)
if not (real == base or real.startswith(base.rstrip("/") + "/")):
    raise SystemExit(f"ICD library_path escapes target root: {raw}")
print(os.path.normpath(cand))
print(real)
PY
)" || {
        LEGACY_TURNIP_ERROR="无法解析旧版 Turnip ICD：$LEGACY_TURNIP_ICD（$resolved）"
        return 1
    }
    LEGACY_TURNIP_LIB="$(printf '%s\n' "$resolved" | sed -n '1p')"
    LEGACY_TURNIP_LIB_REAL="$(printf '%s\n' "$resolved" | sed -n '2p')"
    [[ -n "$LEGACY_TURNIP_LIB" && -n "$LEGACY_TURNIP_LIB_REAL" ]] || {
        LEGACY_TURNIP_ERROR="无法确定 Turnip 驱动库路径"
        return 1
    }
    if [[ ! -f "$LEGACY_TURNIP_LIB_REAL" || ! -r "$LEGACY_TURNIP_LIB_REAL" ]]; then
        LEGACY_TURNIP_ERROR="Turnip 驱动库不存在或不可读：$LEGACY_TURNIP_LIB_REAL"
        return 1
    fi
    validate_elf64_aarch64_file "$LEGACY_TURNIP_LIB_REAL" || {
        LEGACY_TURNIP_ERROR="Turnip 驱动库不是 AArch64 ELF 共享对象：$LEGACY_TURNIP_LIB_REAL"
        return 1
    }
    validate_elf_exports_vk_icd "$LEGACY_TURNIP_LIB_REAL" || {
        LEGACY_TURNIP_ERROR="Turnip 驱动库未导出 vk_icdGetInstanceProcAddr：$LEGACY_TURNIP_LIB_REAL"
        return 1
    }
    local cls='unknown'
    if declare -F gpu_classify_icd >/dev/null 2>&1; then
        cls="$(gpu_classify_icd "$LEGACY_TURNIP_ICD" "$LEGACY_TURNIP_LIB_REAL" 2>/dev/null || true)"
    else
        local all_lc="${LEGACY_TURNIP_ICD,,} ${LEGACY_TURNIP_LIB_REAL,,}"
        case "$all_lc" in
            *freedreno*|*turnip*) cls=adreno ;;
        esac
    fi
    if [[ "$cls" != adreno ]]; then
        LEGACY_TURNIP_ERROR="现有 Vulkan ICD 不属于高通 Turnip（分类：$cls）：$LEGACY_TURNIP_ICD"
        return 1
    fi
    if [[ "$(uname -m)" == aarch64 || "$(uname -m)" == arm64 ]] && command -v ldd >/dev/null 2>&1; then
        local missing
        missing="$(find_missing_shared_libraries "$LEGACY_TURNIP_LIB_REAL" 2>/dev/null || true)"
        if [[ -n "$missing" ]]; then
            LEGACY_TURNIP_ERROR="Turnip 驱动库缺少运行时依赖：$missing"
            return 1
        fi
    fi
    return 0
}

legacy_compat_snapshot_paths() {
    local snap_dir="$1"
    shift
    local root; root="$(system_root)"
    python3 - "$root" "$snap_dir" "$@" <<'PY'
import json, os, shutil, sys
root = sys.argv[1].rstrip("/")
snap = sys.argv[2]
os.makedirs(snap, exist_ok=True)
entries = []
for idx, src in enumerate(sys.argv[3:]):
    if root:
        if not (src == root or src.startswith(root + "/")):
            raise SystemExit(f"snapshot path outside system root: {src}")
        rel = os.path.relpath(src, root)
    else:
        rel = src.lstrip("/")
    if not rel or rel.startswith(".."):
        raise SystemExit(f"unsafe snapshot path: {src}")
    dst = os.path.join(snap, "files", rel)
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    kind = "missing"
    if os.path.islink(src):
        kind = "symlink"
        os.symlink(os.readlink(src), dst)
    elif os.path.isfile(src):
        kind = "file"
        shutil.copy2(src, dst)
    entries.append({"path": rel, "kind": kind})
with open(os.path.join(snap, "state.json"), "w", encoding="utf-8") as fh:
    json.dump(entries, fh)
PY
}

legacy_compat_restore_paths() {
    local snap_dir="$1"
    local root; root="$(system_root)"
    [[ -f "$snap_dir/state.json" ]] || return 1
    python3 - "$root" "$snap_dir" <<'PY'
import json, os, shutil, sys
root = sys.argv[1].rstrip("/")
snap = sys.argv[2]
entries = json.load(open(os.path.join(snap, "state.json"), encoding="utf-8"))
for entry in reversed(entries):
    rel = entry["path"]
    dst = os.path.join(root, rel) if root else "/" + rel
    src = os.path.join(snap, "files", rel)
    kind = entry["kind"]
    if os.path.lexists(dst):
        if os.path.isdir(dst) and not os.path.islink(dst):
            raise SystemExit(f"refusing to replace directory during rollback: {dst}")
        os.unlink(dst)
    if kind == "file":
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        shutil.copy2(src, dst)
    elif kind == "symlink":
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        os.symlink(os.readlink(src), dst)
PY
}

legacy_compat_build_deb() {
    local out_deb="$1" control_file="$2"
    shift 2
    local root; root="$(system_root)"
    python3 - "$root" "$out_deb" "$control_file" "$@" <<'PY'
import gzip, hashlib, io, os, stat, sys, tarfile, time
root = sys.argv[1].rstrip("/")
out_deb, control_file = sys.argv[2], sys.argv[3]
payload = sys.argv[4:]

def ar_member(name, data):
    header = (
        f"{name:<16}{0:<12}{0:<6}{0:<6}{'100644':<8}{len(data):<10}`\n"
    ).encode("ascii")
    pad = b"\n" if len(data) % 2 == 1 else b""
    return header + data + pad

def tar_gz_bytes(entries):
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w", format=tarfile.GNU_FORMAT) as tf:
        for info, content in entries:
            tf.addfile(info, content)
    return gzip.compress(buf.getvalue(), mtime=0)

def tar_info(name, mode, size=0, kind=tarfile.REGTYPE, linkname=""):
    info = tarfile.TarInfo(name)
    info.mode = mode
    info.size = size
    info.type = kind
    info.linkname = linkname
    info.mtime = 0
    info.uid = info.gid = 0
    info.uname = info.gname = "root"
    return info

control_bytes = open(control_file, "rb").read()
ctrl_entries = [(tar_info("./control", 0o644, len(control_bytes)), io.BytesIO(control_bytes))]

md5_lines = []
data_entries = []
seen = set()
for src in payload:
    if root:
        if not src.startswith(root + "/"):
            raise SystemExit(f"payload outside system root: {src}")
        rel = src[len(root) + 1:]
    else:
        rel = src.lstrip("/")
    if not rel or rel.startswith("..") or "/../" in rel:
        raise SystemExit(f"unsafe payload path: {src}")
    if rel in seen:
        continue
    seen.add(rel)
    name = "./" + rel
    if os.path.islink(src):
        target = os.readlink(src)
        if root and target.startswith(root + "/"):
            target = target[len(root):]
        info = tar_info(name, 0o777, 0, tarfile.SYMTYPE, target)
        data_entries.append((info, None))
    elif os.path.isfile(src):
        data = open(src, "rb").read()
        mode = stat.S_IMODE(os.lstat(src).st_mode)
        data_entries.append((tar_info(name, mode, len(data)), io.BytesIO(data)))
        md5_lines.append(f"{hashlib.md5(data).hexdigest()}  {rel}\n")
    else:
        raise SystemExit(f"payload path missing: {src}")

md5_bytes = "".join(sorted(md5_lines)).encode("utf-8")
ctrl_entries.append((tar_info("./md5sums", 0o644, len(md5_bytes)), io.BytesIO(md5_bytes)))
control_gz = tar_gz_bytes(ctrl_entries)
data_gz = tar_gz_bytes(data_entries)

ar = b"!<arch>\n"
ar += ar_member("debian-binary", b"2.0\n")
ar += ar_member("control.tar.gz", control_gz)
ar += ar_member("data.tar.gz", data_gz)
with open(out_deb, "wb") as fh:
    fh.write(ar)
os.chmod(out_deb, 0o644)
PY
}

legacy_compat_prepare_package() {
    local state_version="" version safe hash base_hash dep_hash deps_text=''
    local root; root="$(system_root)"
    local -a payload=() depends=() owners=()
    local path owner owner_version

    legacy_compat_detect_turnip || die "无法创建 droidspaces-turnip-icd：$LEGACY_TURNIP_ERROR" \
        "Cannot create droidspaces-turnip-icd: $LEGACY_TURNIP_ERROR"

    local -a driver_paths=("$LEGACY_TURNIP_ICD" "$LEGACY_TURNIP_LIB")
    [[ "$LEGACY_TURNIP_LIB_REAL" == "$LEGACY_TURNIP_LIB" ]] || driver_paths+=("$LEGACY_TURNIP_LIB_REAL")
    for path in "${driver_paths[@]}"; do
        mapfile -t owners < <(legacy_compat_path_owners "$path" 2>/dev/null || true)
        local other_owner=''
        for owner in "${owners[@]}"; do
            [[ "$owner" == droidspaces-turnip-icd ]] && continue
            other_owner="$owner"
            owner_version="$(legacy_compat_package_version "$owner")" || \
                die "无法读取负责 $(legacy_compat_dpkg_path "$path") 的软件包 ${owner} 版本。" \
                    "Cannot read version of owner package ${owner} for $(legacy_compat_dpkg_path "$path")."
            depends+=("${owner} (= ${owner_version})")
        done
        if [[ -z "$other_owner" ]]; then
            payload+=("$path")
        fi
    done

    # If a driver symlink is included, ensure its real target is also managed
    # (or strictly depended upon) without ever duplicating an owned path.
    if [[ "$LEGACY_TURNIP_LIB" != "$LEGACY_TURNIP_LIB_REAL" ]]; then
        mapfile -t owners < <(legacy_compat_path_owners "$LEGACY_TURNIP_LIB_REAL" 2>/dev/null || true)
        local target_other=''
        for owner in "${owners[@]}"; do
            [[ "$owner" == droidspaces-turnip-icd ]] && continue
            target_other="$owner"
            owner_version="$(legacy_compat_package_version "$owner")" || \
                die "无法读取驱动库目标路径的属主包版本：$owner" "Cannot read owner package version: $owner"
            depends+=("${owner} (= ${owner_version})")
        done
        if [[ -z "$target_other" ]]; then
            local have
            have=false
            for path in "${payload[@]}"; do
                [[ "$path" == "$LEGACY_TURNIP_LIB_REAL" ]] && have=true
            done
            [[ "$have" == true ]] || payload+=("$LEGACY_TURNIP_LIB_REAL")
        fi
    fi

    # Deduplicate while preserving deterministic order.
    local -a uniq_payload=() uniq_depends=()
    local item seen
    for item in "${payload[@]}"; do
        seen=false
        for path in "${uniq_payload[@]}"; do
            [[ "$path" == "$item" ]] && { seen=true; break; }
        done
        [[ "$seen" == true ]] || uniq_payload+=("$item")
    done
    for item in "${depends[@]}"; do
        seen=false
        for path in "${uniq_depends[@]}"; do
            [[ "$path" == "$item" ]] && { seen=true; break; }
        done
        [[ "$seen" == true ]] || uniq_depends+=("$item")
    done
    ((${#uniq_payload[@]} > 0 || ${#uniq_depends[@]} > 0)) || die \
        "没有可管理的 Turnip 文件或真实驱动依赖，拒绝创建空兼容包。" \
        "No Turnip files or real driver dependencies to manage; refusing to create an empty compatibility package."

    legacy_compat_require_tools
    local mesa_version_file
    mesa_version_file="$(rooted_path /var/lib/droidspaces-tui/components/mesa.version)"
    if [[ -f "$mesa_version_file" && -r "$mesa_version_file" ]]; then
        IFS= read -r state_version < "$mesa_version_file" || state_version=""
    fi
    base_hash="$({
        sha256sum -- "$LEGACY_TURNIP_ICD" "$LEGACY_TURNIP_LIB_REAL"
        printf '%s\n' "${uniq_depends[@]}"
    } | sha256sum | awk '{print $1}')"
    base_hash="${base_hash:0:12}"
    if [[ -n "$state_version" ]]; then
        safe="${state_version//[^0-9A-Za-z.+~-]/.}"
        safe="${safe#.}"; safe="${safe%.}"
    else
        safe="local"
    fi
    [[ -n "$safe" ]] || safe="local"
    version="1.0+${safe}+sha256.${base_hash}"
    if [[ ${#uniq_depends[@]} -gt 0 ]]; then
        printf -v deps_text '%s, ' "${uniq_depends[@]}"
        deps_text="${deps_text%, }"
    fi
    local control_file
    control_file="$(mktemp "$WORK_DIR/turnip-icd-control.XXXXXXXX")" || die \
        "无法创建兼容包 control 文件。" "Unable to create compatibility package control file."
    {
        printf 'Package: droidspaces-turnip-icd\n'
        printf 'Version: %s\n' "$version"
        printf 'Architecture: arm64\n'
        printf 'Maintainer: Droidspaces <noreply@localhost>\n'
        printf 'Section: graphics\n'
        printf 'Priority: optional\n'
        printf 'Provides: vulkan-icd\n'
        [[ -z "$deps_text" ]] || printf 'Depends: %s\n' "$deps_text"
        printf 'Description: Droidspaces managed Turnip Vulkan ICD for legacy Mesa\n'
        printf ' Registers the validated Turnip ICD and driver library already installed by\n'
        printf ' the legacy Droidspaces Mesa overlay as the debconf/APT virtual vulkan-icd.\n'
    } > "$control_file"
    LEGACY_COMPAT_VERSION="$version"
    LEGACY_COMPAT_DEPS="$deps_text"
    LEGACY_COMPAT_DEB="$WORK_DIR/droidspaces-turnip-icd_${version}_arm64.deb"
    LEGACY_COMPAT_PAYLOAD=("${uniq_payload[@]}")
    legacy_compat_build_deb "$LEGACY_COMPAT_DEB" "$control_file" "${uniq_payload[@]}"
    rm -f -- "$control_file" || true
    [[ -s "$LEGACY_COMPAT_DEB" ]] || die "生成 droidspaces-turnip-icd 兼容包失败。" \
        "Failed to build the droidspaces-turnip-icd compatibility package."
}

legacy_compat_cache_deb() {
    printf '%s' "$(rooted_path /var/lib/droidspaces-turnip-icd/last.deb)"
}

# Only legacy_compat_build_deb produces this private cache. Check its exact
# format, including the gzip trailers and the payload described by md5sums.
legacy_compat_cache_transaction() {
    local action="$1" expected="$2" transfer_file="${3:-}" cache
    cache="$(legacy_compat_cache_deb)"
    python3 - "$action" "$expected" "$cache" "$transfer_file" <<'PY'
import gzip, hashlib, io, os, re, sys, tarfile, tempfile
from email.parser import BytesParser
from pathlib import Path

action, expected, filename, transfer = sys.argv[1:]
cache = Path(filename)
sidecar = Path(filename + ".sha256")
deb = Path(transfer) if action == "save" else cache

def require(condition):
    if not condition:
        raise SystemExit(1)

require(expected and deb.is_file() and not deb.is_symlink())
data = deb.read_bytes()
digest = (hashlib.sha256(data).hexdigest() + "\n").encode()
if action == "check":
    require(sidecar.is_file() and not sidecar.is_symlink() and sidecar.read_bytes() == digest)

require(data.startswith(b"!<arch>\n"))
pos = 8
def member(name):
    global pos
    header = data[pos:pos + 60]
    require(len(header) == 60 and header[:16].rstrip() == name and header[58:] == b"\x60\n")
    require(header[48:58].strip().isdigit())
    size = int(header[48:58])
    start = pos + 60
    end = start + size
    pos = end + size % 2
    require(pos <= len(data) and data[end:pos] == b"\n" * (size % 2))
    return data[start:end]

def archive(name):
    raw = gzip.decompress(member(name))
    require(len(raw) % 512 == 0)
    tf = tarfile.open(fileobj=io.BytesIO(raw), mode="r:")
    tf.getmembers()
    require(len(raw) >= tf.offset + 1024 and not any(raw[tf.offset:]))
    return tf

require(member(b"debian-binary") == b"2.0\n")
with archive(b"control.tar.gz") as control:
    require(control.getnames() == ["./control", "./md5sums"])
    require(all(item.isfile() for item in control))
    fields = BytesParser().parsebytes(control.extractfile("./control").read())
    for key, value in (("Package", "droidspaces-turnip-icd"), ("Architecture", "arm64"),
                       ("Version", expected), ("Provides", "vulkan-icd")):
        require(fields.get_all(key) == [value])
    sums = control.extractfile("./md5sums").read()

with archive(b"data.tar.gz") as payload:
    require(pos == len(data))
    names = payload.getnames()
    require(len(set(names)) == len(names))
    deps = fields.get("Depends", "")
    if deps:
        require(all(re.fullmatch(r"[a-z0-9.+-]+ \(= [^()\s,]+\)", d) for d in deps.split(", ")))
    require(names or deps)
    lines = []
    for item in payload:
        require(item.name.startswith("./") and not item.name.startswith(".//") and ".." not in item.name.split("/"))
        require(item.isfile() or item.issym())
        if item.isfile():
            content = payload.extractfile(item).read()
            require(len(content) == item.size)
            lines.append(f"{hashlib.md5(content).hexdigest()}  {item.name[2:]}\n")
    require("".join(sorted(lines)).encode() == sums)

if action == "check":
    # Snapshot exactly the bytes just checked, without reopening last.deb.
    if transfer:
        Path(transfer).write_bytes(data)
    sys.exit(0)

require(action == "save")
cache.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
with tempfile.TemporaryDirectory(dir=cache.parent, prefix=".cache.") as tmp:
    staged = Path(tmp) / "last.deb"
    staged_sum = Path(tmp) / "sha256"
    previous_sum = Path(tmp) / "previous"
    staged.write_bytes(data)
    staged_sum.write_bytes(digest)
    staged.chmod(0o644)
    staged_sum.chmod(0o644)
    # Publish the deb last. Readers reject mismatched pairs after interruption.
    if sidecar.exists():
        require(sidecar.is_file() and not sidecar.is_symlink())
        os.link(sidecar, previous_sum)
    os.replace(staged_sum, sidecar)
    try:
        os.replace(staged, cache)
    except OSError:
        if previous_sum.exists():
            os.replace(previous_sum, sidecar)
        else:
            sidecar.unlink()
        raise
PY
}

legacy_compat_save_cache() {
    legacy_compat_cache_transaction save "$2" "$1"
}

legacy_compat_cache_valid() {
    legacy_compat_cache_transaction check "$1" "${2:-}" 2>/dev/null
}

legacy_compat_preserve_state_log() {
    local src="$1" name="$2" state_dir tmp dst
    [[ -f "$src" && ! -L "$src" ]] || return 1
    state_dir="$(rooted_path /var/lib/droidspaces-turnip-icd)"
    mkdir -p -- "$state_dir" || return 1
    chmod 0755 "$state_dir" 2>/dev/null || true
    dst="$state_dir/$name"
    tmp="$(mktemp "$state_dir/.log.XXXXXXXX")" || return 1
    if cp -- "$src" "$tmp" && chmod 0644 "$tmp" && mv -f -- "$tmp" "$dst"; then
        printf '%s' "$dst"
        return 0
    fi
    rm -f -- "$tmp" || true
    return 1
}

legacy_compat_rollback_install() {
    local snap_root="$1" rollback_deb="$2" installed_version="$3"
    local pkg_ok=true files_ok=true
    if [[ -z "$installed_version" ]]; then
        if legacy_compat_has_record; then
            if ! DEBIAN_FRONTEND=noninteractive dpkg --remove droidspaces-turnip-icd >/dev/null 2>&1; then
                if ! DEBIAN_FRONTEND=noninteractive dpkg --remove --force-all \
                    droidspaces-turnip-icd >/dev/null 2>&1; then
                    pkg_ok=false
                fi
            fi
        fi
    else
        if [[ -n "$rollback_deb" && -f "$rollback_deb" ]]; then
            if ! DEBIAN_FRONTEND=noninteractive dpkg -i -- "$rollback_deb" >/dev/null 2>&1; then
                pkg_ok=false
            fi
        else
            pkg_ok=false
        fi
    fi
    legacy_compat_restore_paths "$snap_root/snap" || files_ok=false
    if [[ -n "$installed_version" ]]; then
        [[ "$(legacy_compat_installed_version 2>/dev/null)" == "$installed_version" ]] || pkg_ok=false
    elif legacy_compat_is_installed; then
        pkg_ok=false
    fi
    [[ "$pkg_ok" == true && "$files_ok" == true ]]
}

legacy_compat_fail_apply() {
    local snap_root="$1" install_log="$2" installed_version="$3" rollback_deb="$4"
    local zh="$5" en="$6"
    local rollback_ok=true preserved_log=''
    legacy_compat_rollback_install "$snap_root" "$rollback_deb" "$installed_version" || rollback_ok=false
    preserved_log="$(legacy_compat_preserve_state_log "$install_log" last-install-failed.log 2>/dev/null || true)"
    if [[ "$rollback_ok" == true ]]; then
        zh+="，已回滚原驱动文件与软件包状态"
        en+=". Rolled back driver files and package state"
        if [[ -n "$preserved_log" ]]; then
            rm -rf -- "$snap_root" || true
            die "${zh}（日志：${preserved_log}）" "${en} (log: ${preserved_log})"
        fi
        printf '[install-mesa] %s\n' "$(msg \
            "警告：无法复制兼容包安装日志，原日志保留于 ${install_log}。" \
            "Warning: could not copy compatibility install log; original retained at ${install_log}.")" >&2
        die "${zh}（日志：${install_log}）" "${en} (log: ${install_log})"
    fi
    printf '[install-mesa] %s\n' "$(msg \
        "警告：droidspaces-turnip-icd 回滚恢复不完整，已保留快照目录 ${snap_root} 与日志 ${install_log}${preserved_log:+（副本：${preserved_log}）}。" \
        "Warning: droidspaces-turnip-icd rollback was incomplete; retained snapshot ${snap_root} and log ${install_log}${preserved_log:+ (copy: ${preserved_log})}.")" >&2
    die "${zh}；回滚不完整，请检查快照 ${snap_root}（日志：${install_log}）。" \
        "${en}; rollback was incomplete, inspect snapshot ${snap_root} (log: ${install_log})."
}

legacy_compat_try_repair_cache_for_installed() {
    local installed_version repair_dir ver_file deb_file repaired_version='' snapshot="${1:-}"
    installed_version="$(legacy_compat_installed_version 2>/dev/null)" || return 1
    [[ -n "$installed_version" ]] || return 1
    legacy_compat_cache_valid "$installed_version" "$snapshot" && return 0
    legacy_compat_require_tools || return 1
    repair_dir="$(mktemp -d "${WORK_DIR:-/tmp}/compat-cache-repair.XXXXXXXX")" || return 1
    ver_file="$repair_dir/version"
    deb_file="$repair_dir/package.deb"
    if ( legacy_compat_prepare_package >/dev/null 2>&1 && \
         printf '%s\n' "$LEGACY_COMPAT_VERSION" > "$ver_file" && \
         cp -- "$LEGACY_COMPAT_DEB" "$deb_file" ) >/dev/null 2>&1; then
        IFS= read -r repaired_version < "$ver_file" || repaired_version=''
        if [[ "$repaired_version" == "$installed_version" ]] && \
            legacy_compat_save_cache "$deb_file" "$installed_version" && \
            legacy_compat_cache_valid "$installed_version" "$snapshot"; then
            rm -rf -- "$repair_dir" || true
            return 0
        fi
    fi
    rm -rf -- "$repair_dir" || true
    return 1
}

legacy_compat_apply() {
    local mode="${1:-install}" root
    legacy_compat_require_tools
    root="$(system_root)"
    local -a providers=() external=()
    mapfile -t providers < <(legacy_compat_query_providers || true)
    local provider
    for provider in "${providers[@]}"; do
        [[ "$provider" == droidspaces-turnip-icd ]] || external+=("$provider")
    done
    if ((${#external[@]} > 0)); then
        log "已有满足 vulkan-icd 的软件包：${external[*]}，无需安装兼容包。" \
            "vulkan-icd is already provided by: ${external[*]}; no compatibility package needed."
        return 0
    fi
    if [[ "$mode" == sync ]] && ! legacy_compat_is_installed; then
        return 0
    fi

    legacy_compat_prepare_package
    local installed_version=''
    if installed_version="$(legacy_compat_installed_version 2>/dev/null || true)" && [[ -n "$installed_version" ]]; then
        if [[ "$installed_version" == "$LEGACY_COMPAT_VERSION" ]]; then
            local all_present=true
            local p
            for p in "${LEGACY_COMPAT_PAYLOAD[@]}"; do
                [[ -e "$p" || -L "$p" ]] || all_present=false
            done
            if [[ "$all_present" == true ]]; then
                if legacy_compat_cache_valid "$LEGACY_COMPAT_VERSION"; then
                    log "droidspaces-turnip-icd 已是所需版本（$LEGACY_COMPAT_VERSION），未重复安装。" \
                        "droidspaces-turnip-icd is already at the required version ($LEGACY_COMPAT_VERSION); not reinstalling."
                    return 0
                fi
                if legacy_compat_save_cache "$LEGACY_COMPAT_DEB" "$LEGACY_COMPAT_VERSION"; then
                    log "droidspaces-turnip-icd 已是所需版本（$LEGACY_COMPAT_VERSION），已修复回滚缓存。" \
                        "droidspaces-turnip-icd is already at the required version ($LEGACY_COMPAT_VERSION); repaired rollback cache."
                    return 0
                fi
                die "droidspaces-turnip-icd 已是所需版本，但无法修复回滚缓存。" \
                    "droidspaces-turnip-icd is at the required version, but the rollback cache could not be repaired."
            fi
        fi
    fi

    local state_dir
    state_dir="$(rooted_path /var/lib/droidspaces-turnip-icd)"
    mkdir -p -- "$state_dir" || die \
        "无法创建兼容包状态目录。" "Unable to create the compatibility package state directory."
    chmod 0755 "$state_dir" 2>/dev/null || true
    local snap_root
    snap_root="$(mktemp -d "$state_dir/.apply.XXXXXXXX")" || die \
        "无法创建兼容包回滚快照目录。" "Unable to create compatibility rollback snapshot directory."
    local -a snapshot_paths=()
    local p
    for p in "${LEGACY_TURNIP_ICD}" "${LEGACY_TURNIP_LIB}" "${LEGACY_TURNIP_LIB_REAL}" "${LEGACY_COMPAT_PAYLOAD[@]}"; do
        [[ -n "$p" ]] && snapshot_paths+=("$p")
    done
    while IFS= read -r p; do
        [[ -n "$p" ]] && snapshot_paths+=("$p")
    done < <(legacy_compat_current_state_paths || true)
    if ! legacy_compat_snapshot_paths "$snap_root/snap" "${snapshot_paths[@]}"; then
        rm -rf -- "$snap_root" || true
        die "无法快照现有 Turnip 兼容包文件。" "Failed to snapshot existing Turnip compatibility files."
    fi
    local rollback_deb=''
    if [[ -n "$installed_version" ]]; then
        rollback_deb="$snap_root/previous.deb"
        if ! legacy_compat_cache_valid "$installed_version" "$rollback_deb"; then
            rm -rf -- "$snap_root" || true
            die "已安装的 droidspaces-turnip-icd（${installed_version}）缺少有效回滚缓存，拒绝更新；请先修复缓存或重新安装兼容包。" \
                "Installed droidspaces-turnip-icd (${installed_version}) has no valid rollback cache; refusing to update until the cache is repaired or the package is reinstalled."
        fi
    fi

    local install_log="$snap_root/dpkg.log"
    if ! DEBIAN_FRONTEND=noninteractive dpkg -i -- "$LEGACY_COMPAT_DEB" >"$install_log" 2>&1; then
        legacy_compat_fail_apply "$snap_root" "$install_log" "$installed_version" "$rollback_deb" \
            "安装 droidspaces-turnip-icd 失败" \
            "Failed to install droidspaces-turnip-icd"
    fi
    local check_version
    check_version="$(legacy_compat_installed_version 2>/dev/null || true)"
    if [[ "$check_version" != "$LEGACY_COMPAT_VERSION" ]]; then
        legacy_compat_fail_apply "$snap_root" "$install_log" "$installed_version" "$rollback_deb" \
            "droidspaces-turnip-icd 安装后包状态验证失败" \
            "Post-install verification of droidspaces-turnip-icd failed"
    fi
    if ! legacy_compat_save_cache "$LEGACY_COMPAT_DEB" "$LEGACY_COMPAT_VERSION"; then
        legacy_compat_fail_apply "$snap_root" "$install_log" "$installed_version" "$rollback_deb" \
            "无法保存 droidspaces-turnip-icd 回滚缓存" \
            "Failed to save the droidspaces-turnip-icd rollback cache"
    fi
    rm -rf -- "$snap_root" || true
    log "已安装/更新 droidspaces-turnip-icd ${LEGACY_COMPAT_VERSION}（Provides: vulkan-icd；依赖：${LEGACY_COMPAT_DEPS:-none}）。" \
        "Installed/updated droidspaces-turnip-icd ${LEGACY_COMPAT_VERSION} (Provides: vulkan-icd; depends: ${LEGACY_COMPAT_DEPS:-none})."
}

legacy_compat_remove_package() {
    local force="${1:-false}"
    legacy_compat_require_tools
    if ! legacy_compat_is_installed; then
        log "droidspaces-turnip-icd 未安装。" "droidspaces-turnip-icd is not installed."
        return 0
    fi
    if [[ "$force" != true ]]; then
        command -v apt-get >/dev/null 2>&1 || die \
            "缺少 apt-get，无法验证依赖后卸载兼容包。" \
            "apt-get is required to verify reverse dependencies before removing the compatibility package."
        local simulation
        if ! simulation="$(LC_ALL=C apt-get -s remove --purge droidspaces-turnip-icd 2>&1)"; then
            die "无法通过 apt-get 模拟卸载 droidspaces-turnip-icd；拒绝卸载。" \
                "Unable to simulate removal of droidspaces-turnip-icd via apt-get; refusing to uninstall."
        fi
        local -a collateral=()
        local line action package
        while IFS= read -r line; do
            case "$line" in
                Remv\ *|Purg\ *)
                    action="${line%% *}"
                    package="${line#* }"
                    package="${package%% *}"
                    [[ "${package%:arm64}" == droidspaces-turnip-icd ]] || collateral+=("$package")
                    ;;
            esac
        done <<< "$simulation"
        if ((${#collateral[@]} > 0)); then
            die "卸载 droidspaces-turnip-icd 需要同时移除依赖应用（${collateral[*]}）；已拒绝，未移除任何应用。" \
                "Removing droidspaces-turnip-icd would also remove dependent packages (${collateral[*]}); refused without removing any application."
        fi
    fi

    local state_dir
    state_dir="$(rooted_path /var/lib/droidspaces-turnip-icd)"
    mkdir -p -- "$state_dir" || die \
        "无法访问兼容包状态目录。" "Unable to access the compatibility package state directory."
    chmod 0755 "$state_dir" 2>/dev/null || true
    local snap_root
    snap_root="$(mktemp -d "$state_dir/.remove.XXXXXXXX")" || die \
        "无法创建兼容包卸载快照。" "Unable to create compatibility removal snapshot."
    local -a snapshot_paths=()
    local p
    while IFS= read -r p; do
        [[ -n "$p" ]] && snapshot_paths+=("$p")
    done < <(legacy_compat_current_state_paths || true)
    mapfile -t snapshot_paths < <(printf '%s\n' "${snapshot_paths[@]}" | awk 'NF && !seen[$0]++')
    local rollback_deb="$snap_root/previous.deb"
    if ! legacy_compat_try_repair_cache_for_installed "$rollback_deb"; then
        rm -rf -- "$snap_root" || true
        die "无法准备有效的兼容包回滚缓存，拒绝卸载。" "Cannot prepare a valid compatibility rollback package. Refusing removal."
    fi
    ((${#snapshot_paths[@]} > 0)) && {
        legacy_compat_snapshot_paths "$snap_root/snap" "${snapshot_paths[@]}" || die \
            "无法快照兼容包文件。" "Failed to snapshot compatibility package files."
    }
    if ! DEBIAN_FRONTEND=noninteractive dpkg --remove droidspaces-turnip-icd >"$snap_root/dpkg.log" 2>&1; then
        local rollback_ok=true preserved_log=''
        if [[ -f "$snap_root/snap/state.json" ]]; then
            legacy_compat_restore_paths "$snap_root/snap" || rollback_ok=false
        fi
        if [[ -n "$rollback_deb" && -f "$rollback_deb" ]]; then
            DEBIAN_FRONTEND=noninteractive dpkg -i -- "$rollback_deb" >/dev/null 2>&1 || rollback_ok=false
        fi
        preserved_log="$(legacy_compat_preserve_state_log "$snap_root/dpkg.log" last-remove-failed.log 2>/dev/null || true)"
        if [[ "$rollback_ok" == true ]]; then
            rm -rf -- "$snap_root" || true
            die "卸载 droidspaces-turnip-icd 失败，已回滚（日志：${preserved_log:-$snap_root/dpkg.log}）。" \
                "Failed to remove droidspaces-turnip-icd; rolled back (log: ${preserved_log:-$snap_root/dpkg.log})."
        fi
        printf '[install-mesa] %s\n' "$(msg \
            "警告：droidspaces-turnip-icd 卸载回滚不完整，已保留快照 ${snap_root} 与日志 ${snap_root}/dpkg.log${preserved_log:+（副本：${preserved_log}）}。" \
            "Warning: droidspaces-turnip-icd removal rollback was incomplete; retained snapshot ${snap_root} and log ${snap_root}/dpkg.log${preserved_log:+ (copy: ${preserved_log})}.")" >&2
        die "卸载 droidspaces-turnip-icd 失败且回滚不完整，请检查快照 ${snap_root}（日志：${snap_root}/dpkg.log）。" \
            "Failed to remove droidspaces-turnip-icd and rollback was incomplete; inspect snapshot ${snap_root} (log: ${snap_root}/dpkg.log)."
    fi
    rm -rf -- "$(rooted_path /var/lib/droidspaces-turnip-icd)" || true
    rm -rf -- "$snap_root" || true
    log "已卸载 droidspaces-turnip-icd。" "Removed droidspaces-turnip-icd."
}

legacy_compat_prepare_update() {
    LEGACY_COMPAT_ROLLBACK_ACTIVE=false
    LEGACY_COMPAT_ROLLBACK_DIR=""
    legacy_compat_is_installed || return 0
    legacy_compat_require_tools
    legacy_compat_detect_turnip || die "现有 Turnip 驱动状态异常：$LEGACY_TURNIP_ERROR" \
        "Existing Turnip driver state is invalid: $LEGACY_TURNIP_ERROR"
    if [[ -n "${WORK_DIR:-}" && -f "$WORK_DIR/archive.list" ]]; then
        grep -Eq '(^|/)vulkan/icd\.d/freedreno_icd[^/]*\.json$' "$WORK_DIR/archive.list" && \
            grep -Eq '(^|/)libvulkan_freedreno\.so([.0-9]*)?$' "$WORK_DIR/archive.list" || die \
                "待安装归档不包含完整的 Turnip ICD 与驱动库，拒绝破坏现有 droidspaces-turnip-icd 兼容包。" \
                "The archive lacks a complete Turnip ICD and driver library; refusing to break the existing droidspaces-turnip-icd package."
    fi
    local dir="$WORK_DIR/legacy-compat-rollback"
    mkdir -p -- "$dir" || return 1
    local -a paths=("$LEGACY_TURNIP_ICD" "$LEGACY_TURNIP_LIB" "$LEGACY_TURNIP_LIB_REAL")
    local p
    while IFS= read -r p; do
        [[ -n "$p" ]] && paths+=("$p")
    done < <(legacy_compat_current_state_paths || true)
    mapfile -t paths < <(printf '%s\n' "${paths[@]}" | awk 'NF && !seen[$0]++')
    legacy_compat_snapshot_paths "$dir/snap" "${paths[@]}" || return 1
    legacy_compat_try_repair_cache_for_installed "$dir/previous.deb" || return 1
    LEGACY_COMPAT_ROLLBACK_DIR="$dir"
    LEGACY_COMPAT_ROLLBACK_ACTIVE=true
}

legacy_compat_rollback_update() {
    [[ "${LEGACY_COMPAT_ROLLBACK_ACTIVE:-false}" == true ]] || return 0
    local dir="$LEGACY_COMPAT_ROLLBACK_DIR" rollback_ok=true
    DEBIAN_FRONTEND=noninteractive dpkg -i -- "$dir/previous.deb" >/dev/null 2>&1 || rollback_ok=false
    legacy_compat_restore_paths "$dir/snap" || rollback_ok=false
    rm -rf -- "$dir" || true
    LEGACY_COMPAT_ROLLBACK_ACTIVE=false
    LEGACY_COMPAT_ROLLBACK_DIR=""
    [[ "$rollback_ok" == true ]]
}

legacy_compat_sync_after_mesa_change() {
    [[ "${LEGACY_COMPAT_ROLLBACK_ACTIVE:-false}" == true ]] || return 0
    if ! ( legacy_compat_apply sync ); then
        legacy_compat_rollback_update || die \
            "旧版 droidspaces-turnip-icd 同步失败且回滚不完整。" \
            "Legacy droidspaces-turnip-icd sync failed and rollback was incomplete."
        die "旧版 droidspaces-turnip-icd 同步失败。" \
            "Failed to synchronize legacy droidspaces-turnip-icd."
    fi
    rm -rf -- "$LEGACY_COMPAT_ROLLBACK_DIR" || true
    LEGACY_COMPAT_ROLLBACK_ACTIVE=false
    LEGACY_COMPAT_ROLLBACK_DIR=""
}

legacy_compat_prepare_uninstall_restore() {
    LEGACY_COMPAT_UNINSTALL_ACTIVE=false
    LEGACY_COMPAT_UNINSTALL_DIR=""
    legacy_compat_is_installed || return 0
    legacy_compat_require_tools
    local dir
    dir="$(mktemp -d "${WORK_DIR:-/tmp}/legacy-compat-uninstall.XXXXXXXX")" || return 1
    local -a paths=()
    local p
    while IFS= read -r p; do
        [[ -n "$p" ]] && paths+=("$p")
    done < <(legacy_compat_current_state_paths || true)
    if ((${#paths[@]} > 0)); then
        legacy_compat_snapshot_paths "$dir/snap" "${paths[@]}" || return 1
    fi
    legacy_compat_try_repair_cache_for_installed "$dir/previous.deb" || return 1
    LEGACY_COMPAT_UNINSTALL_DIR="$dir"
    LEGACY_COMPAT_UNINSTALL_ACTIVE=true
}

legacy_compat_restore_after_uninstall() {
    [[ "${LEGACY_COMPAT_UNINSTALL_ACTIVE:-false}" == true ]] || return 0
    local dir="$LEGACY_COMPAT_UNINSTALL_DIR"
    if [[ -f "$dir/snap/state.json" ]]; then
        legacy_compat_restore_paths "$dir/snap" || true
    fi
    if [[ -f "$dir/previous.deb" ]]; then
        DEBIAN_FRONTEND=noninteractive dpkg -i -- "$dir/previous.deb" >/dev/null 2>&1 || true
    fi
    rm -rf -- "$dir" || true
    LEGACY_COMPAT_UNINSTALL_ACTIVE=false
    LEGACY_COMPAT_UNINSTALL_DIR=""
}

auto_register_adreno_manifest() {
    local version="${1:-system}"
    declare -F gpu_cfg_manifest_dir >/dev/null 2>&1 || return 0
    local manifest_dir policy_file selected_file adreno_active=false
    manifest_dir="$(gpu_cfg_manifest_dir)"
    policy_file="$(gpu_cfg_policy_file)"
    selected_file="$(gpu_cfg_selected_file)"
    if [[ -f "$policy_file" && ! -L "$policy_file" ]] && gpu_read_policy "$policy_file"; then
        if [[ "${GPU_POLICY[MODE]}" == manual && ( "${GPU_POLICY[DRIVER_ID]:-}" == adreno || "${GPU_POLICY[PROVIDER]:-}" == adreno ) ]]; then
            adreno_active=true
        fi
    fi
    if [[ -f "$selected_file" && ! -L "$selected_file" ]] && gpu_read_selected "$selected_file"; then
        [[ "${GPU_SELECTED[PROVIDER]}" != adreno ]] || adreno_active=true
    fi
    if [[ -w "$manifest_dir" || ( ! -e "$manifest_dir" && -w "$(dirname -- "$manifest_dir")" ) || "$EUID" -eq 0 ]]; then
        if [[ "$adreno_active" == true ]]; then
            register_system_manifest adreno "$version"
        else
            ( register_system_manifest adreno "$version" ) || true
        fi
    elif [[ "$adreno_active" == true ]]; then
        die "Adreno 驱动处于激活状态，但无法写入清单目录 ${manifest_dir} 以同步版本。" \
            "Adreno driver is active, but manifest directory ${manifest_dir} is not writable to sync version."
    fi
}

main() {
    detect_language
    parse_arguments "$@"
    local install_mode
    if ! install_mode="$(get_install_mode)"; then
        die "GPU 安装模式标记损坏或不可读（/etc/droidspaces/gpu-install-mode）。" \
            "GPU install-mode marker is corrupt or unreadable (/etc/droidspaces/gpu-install-mode)."
    fi
    case "$MALI_ACTION" in
        install)
            if [[ "$MALI_PROVIDER" == adreno ]]; then
                [[ "$install_mode" == universal ]] || die \
                    "--install-adreno 仅用于通用镜像；旧版覆盖安装镜像请使用 install-mesa --1。" \
                    "--install-adreno is only for universal images; use install-mesa --1 on legacy overlay images."
                [[ "$INSTALL_SCOPE" != media ]] || die \
                    "不能同时使用 --install-adreno 与 --media-only；请单独运行 --media-only 更新媒体驱动。" \
                    "Do not combine --install-adreno with --media-only; run --media-only separately to update the media driver."
            fi
            install_mali_driver "$@"
            return 0
            ;;
        uninstall)
            if [[ "$MALI_PROVIDER" == adreno ]]; then
                [[ "$install_mode" == universal ]] || die \
                    "--uninstall-adreno 仅用于通用镜像；旧版覆盖安装镜像请使用 install-mesa --uninstall。" \
                    "--uninstall-adreno is only for universal images; use install-mesa --uninstall on legacy overlay images."
                if [[ "$INSTALL_SCOPE" != mesa ]]; then
                    detect_target
                fi
            fi
            uninstall_mali_driver "$@"
            return 0
            ;;
        register-adreno)
            if [[ "$install_mode" == universal ]]; then
                die "通用镜像的 Adreno 驱动位于隔离前缀，请使用 --install-adreno；禁止注册 /usr 系统 Adreno 清单。" \
                    "Universal image Adreno drivers live in an isolated prefix; use --install-adreno and do not register a /usr system Adreno manifest."
            fi
            register_system_manifest adreno "${MALI_DRIVER_VERSION:-system}" "$@"
            return 0
            ;;
        register-software)
            register_system_manifest software "${MALI_DRIVER_VERSION:-system}" "$@"
            return 0
            ;;
        install-turnip-icd-compat)
            if [[ "$install_mode" == universal ]]; then
                die "通用镜像由 APT 管理官方 Mesa 与 vulkan-icd，不需要旧版 droidspaces-turnip-icd。" \
                    "Universal images manage official Mesa and vulkan-icd with APT; legacy droidspaces-turnip-icd is not needed."
            fi
            detect_target
            [[ "$PACKAGE_MANAGER" == apt ]] || die \
                "droidspaces-turnip-icd 兼容包仅支持 Debian/Ubuntu APT 系统。" \
                "droidspaces-turnip-icd compatibility packaging supports Debian/Ubuntu APT systems only."
            if ! run_as_system_root_allowed; then
                require_root "$@"
            fi
            ensure_work_dir
            legacy_compat_apply install
            return 0
            ;;
        uninstall-turnip-icd-compat)
            if [[ "$install_mode" == universal ]]; then
                die "通用镜像由 APT 管理官方 Mesa 与 vulkan-icd，不使用旧版 droidspaces-turnip-icd。" \
                    "Universal images manage official Mesa and vulkan-icd with APT and do not use legacy droidspaces-turnip-icd."
            fi
            detect_target
            [[ "$PACKAGE_MANAGER" == apt ]] || die \
                "droidspaces-turnip-icd 兼容包仅支持 Debian/Ubuntu APT 系统。" \
                "droidspaces-turnip-icd compatibility packaging supports Debian/Ubuntu APT systems only."
            if ! run_as_system_root_allowed; then
                require_root "$@"
            fi
            ensure_work_dir
            legacy_compat_remove_package false
            return 0
            ;;
    esac

    # Universal image: route legacy Mesa install/update/uninstall entry points
    # to the isolated Adreno driver. Media-only operations keep the existing
    # independent media driver path.
    if [[ "$install_mode" == universal && "$INSTALL_SCOPE" != media ]]; then
        if [[ "$UNINSTALL" == true ]]; then
            if [[ "$INSTALL_SCOPE" != mesa ]]; then
                detect_target
            fi
            MALI_PROVIDER=adreno
            uninstall_mali_driver "$@"
            return 0
        fi
        if [[ "$CHOOSE_VERSION" == true && "$INSTALL_SCOPE" == media ]]; then
            die '版本选择只能用于安装 Mesa。' 'Version selection only applies when installing Mesa.'
        fi
        MALI_PROVIDER=adreno
        install_mali_driver "$@"
        return 0
    fi

    detect_target
    check_architecture
    if ! run_as_system_root_allowed; then
        require_root "$@"
    fi
    ds_operation_begin mesa
    ds_operation_snapshot_installer_config
    if [[ "$CHOOSE_VERSION" == true && ( "$INSTALL_SCOPE" == media || "$UNINSTALL" == true ) ]]; then
        die '版本选择只能用于安装 Mesa。' 'Version selection only applies when installing Mesa.'
    fi
    if [[ "$UNINSTALL" == true ]]; then
        if [[ "$INSTALL_SCOPE" == media ]]; then
            uninstall_media_driver
            return
        fi
        if [[ "$PACKAGE_MANAGER" == apt ]]; then
            ensure_work_dir
            legacy_compat_prepare_uninstall_restore || die \
                "无法为 droidspaces-turnip-icd 准备卸载回滚快照。" \
                "Unable to prepare a removal rollback snapshot for droidspaces-turnip-icd."
            if [[ "${LEGACY_COMPAT_UNINSTALL_ACTIVE:-false}" == true ]]; then
                if ! ( legacy_compat_remove_package true ); then
                    legacy_compat_restore_after_uninstall || true
                    die "无法在恢复发行版 Mesa 前移除 droidspaces-turnip-icd，已回滚。" \
                        "Unable to remove droidspaces-turnip-icd before restoring distribution Mesa; rolled back."
                fi
            fi
        fi
        [[ "$INSTALL_SCOPE" != mesa ]] || preserve_media
        uninstall_mesa
        if [[ "${LEGACY_COMPAT_UNINSTALL_ACTIVE:-false}" == true ]]; then
            rm -rf -- "$LEGACY_COMPAT_UNINSTALL_DIR" || true
            LEGACY_COMPAT_UNINSTALL_ACTIVE=false
            LEGACY_COMPAT_UNINSTALL_DIR=""
        fi
        if [[ "$INSTALL_SCOPE" == all ]]; then
            uninstall_media_driver
        fi
        restore_preserved_media || die '无法恢复现有媒体驱动。' 'Could not restore the existing media driver.'
        return
    fi
    select_download_source
    require_commands
    install_mesa
    log "所选驱动安装完成。" "Selected driver installation completed."
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
