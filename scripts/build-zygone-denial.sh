#!/usr/bin/env bash
# Build Denial compositor with --backend winit (nested Wayland backend for Zygone)
# across Ubuntu 26.04, Debian 13, Fedora 43/44/45, and Arch Linux ARM.
# Reuses prebuilt Flutter engine, dart_shell, and denial-desktop assets from the
# repository's anland-denial-packages Release, and produces native `zygone-denial`
# (.deb / .rpm / .pkg.tar.zst) without replacing system Xwayland.
set -euo pipefail

: "${BUILD_TARGET:?BUILD_TARGET is required}"
JOBS="${JOBS:-4}"
DENIAL_REPO="${DENIAL_REPO:-https://github.com/denialwm/denial.git}"
DENIAL_REF="${DENIAL_REF:-ffdf3ffcdad38e533ae99e55d0afa54c90915ef9}"
DENIAL_VERSION="${DENIAL_VERSION:-0.7.10}"
ANLAND_REPO="${ANLAND_REPO:-https://github.com/SuperTurtleDev/anland.git}"
ANLAND_REF="${ANLAND_REF:-legacy}"
RELEASE_REPOSITORY="${RELEASE_REPOSITORY:-Goldzxcbug/droidspaces-package}"
ANLAND_DENIAL_TAG="${ANLAND_DENIAL_TAG:-anland-denial-packages}"
ANLAND_DENIAL_MANIFEST="${ANLAND_DENIAL_MANIFEST:-anland-denial-manifest}"
PATCHES_DIR="${PATCHES_DIR:-/run/patches/denial-winit}"
OUTPUT_ROOT="${OUTPUT_ROOT:-/build}"

export LANG=C.UTF-8 LC_ALL=C.UTF-8 GIT_TERMINAL_PROMPT=0 GIT_PAGER=cat DEBIAN_FRONTEND=noninteractive

die() { printf 'build-zygone-denial: %s\n' "$*" >&2; exit 1; }
log() { printf '\n==> [zygone-denial/%s] %s\n' "$BUILD_TARGET" "$*"; }

[[ "$(uname -m)" == aarch64 ]] || die "Native aarch64 container required"
[[ -f "$PATCHES_DIR/winit.patch" ]] || die "Missing patch file: $PATCHES_DIR/winit.patch"
[[ -d "$PATCHES_DIR/winit_backend" ]] || die "Missing winit_backend directory: $PATCHES_DIR/winit_backend"
[[ -f "$PATCHES_DIR/startup-zygone.sh" ]] || die "Missing launcher script: $PATCHES_DIR/startup-zygone.sh"

case "$BUILD_TARGET" in
    ubuntu2604|debian13) PKG_FORMAT=deb ;;
    fedora43|fedora44|fedora45) PKG_FORMAT=rpm ;;
    arch) PKG_FORMAT=arch ;;
    *) die "Unsupported target for zygone-denial: $BUILD_TARGET" ;;
esac

PREFIX="/usr/lib/zygone-denial"
PKG_NAME="zygone-denial"

log "Installing distribution build dependencies"
case "$BUILD_TARGET" in
    ubuntu2604|debian13)
        if [[ -f /run/retry-apt-update.sh ]]; then
            # shellcheck disable=SC1091
            source /run/retry-apt-update.sh
            if [[ "$BUILD_TARGET" == ubuntu2604 ]]; then
                configure_ubuntu_apt_https
            fi
            retry_apt_update
        else
            apt-get update
        fi
        apt-get install -y --no-install-recommends \
            build-essential pkgconf python3 curl ca-certificates git \
            dpkg-dev debhelper fakeroot patch xz-utils zstd unzip file binutils \
            rustup clang lld llvm \
            libpipewire-0.3-dev libpulse-dev libegl-dev libgles-dev libgbm-dev \
            libdrm-dev libinput-dev libseat-dev libxkbcommon-dev libwayland-dev \
            libudev-dev libpam0g-dev libfontconfig-dev libfreetype-dev libglib2.0-dev \
            libunwind-dev libffi-dev zlib1g-dev libvulkan-dev xkb-data wayland-protocols \
            polkitd libpolkit-agent-1-0 libpolkit-gobject-1-0
        ;;
    fedora43|fedora44|fedora45)
        dnf install -y --setopt=install_weak_deps=False \
            gcc gcc-c++ pkgconf-pkg-config python3 curl ca-certificates git-core \
            rpm-build rpmdevtools cpio patch tar xz zstd unzip file binutils \
            rustup clang lld llvm \
            pipewire-devel pulseaudio-libs-devel libglvnd-devel mesa-libgbm-devel \
            libdrm-devel libinput-devel libseat-devel libxkbcommon-devel \
            wayland-devel wayland-protocols-devel systemd-devel pam-devel \
            fontconfig-devel freetype-devel glib2-devel libunwind-devel \
            libffi-devel zlib-devel vulkan-loader-devel xkeyboard-config polkit
        ;;
    arch)
        pacman -Syu --noconfirm
        pacman -S --noconfirm --needed \
            base-devel git ca-certificates sudo python curl tar xz zstd unzip \
            file binutils patch clang lld llvm rustup pkgconf \
            libpipewire libpulse libglvnd mesa libdrm libinput seatd \
            libxkbcommon wayland wayland-protocols systemd-libs pam \
            fontconfig freetype2 glib2 libunwind libffi zlib vulkan-headers \
            xkeyboard-config polkit
        ;;
esac

WORK_DIR="$OUTPUT_ROOT/work"
PAYLOAD_DIR="$OUTPUT_ROOT/payload"
SRC_DIR="$WORK_DIR/src"
REUSE_DIR="$WORK_DIR/reuse"
RUNTIME="$WORK_DIR/runtime"
mkdir -p "$WORK_DIR/downloads" "$SRC_DIR" "$REUSE_DIR" "$RUNTIME" "$PAYLOAD_DIR"

curl_download() {
    local url="$1" dest="$2"
    local -a auth=()
    if [[ -n "${GH_TOKEN:-}" ]]; then
        auth=(-H "Authorization: Bearer $GH_TOKEN")
    fi
    curl -fL --retry 3 --retry-delay 2 --connect-timeout 30 "${auth[@]}" -o "$dest.part" "$url"
    mv -- "$dest.part" "$dest"
}

log "Downloading prebuilt Flutter engine, shell, and desktop assets from $RELEASE_REPOSITORY ($ANLAND_DENIAL_TAG)"
RELEASE_BASE="https://github.com/${RELEASE_REPOSITORY}/releases/download/${ANLAND_DENIAL_TAG}"
MANIFEST_FILE="$WORK_DIR/downloads/$ANLAND_DENIAL_MANIFEST"
curl_download "$RELEASE_BASE/$ANLAND_DENIAL_MANIFEST" "$MANIFEST_FILE"

REUSE_ASSET="$(awk -F= -v key="$BUILD_TARGET" '$1 == key { print $2; exit }' "$MANIFEST_FILE")"
REUSE_SHA256="$(awk -F= -v key="${BUILD_TARGET}_sha256" '$1 == key { print $2; exit }' "$MANIFEST_FILE")"
[[ -n "$REUSE_ASSET" ]] || die "Target $BUILD_TARGET is not listed in $ANLAND_DENIAL_MANIFEST"
[[ "$REUSE_ASSET" != */* && "$REUSE_ASSET" == *.tar.gz ]] || die "Unsafe manifest asset name: $REUSE_ASSET"
[[ "$REUSE_SHA256" =~ ^[0-9a-fA-F]{64}$ ]] || die "Missing or invalid SHA-256 for $BUILD_TARGET in $ANLAND_DENIAL_MANIFEST"

REUSE_ARCHIVE="$WORK_DIR/downloads/$REUSE_ASSET"
curl_download "$RELEASE_BASE/$REUSE_ASSET" "$REUSE_ARCHIVE"
printf '%s  %s\n' "${REUSE_SHA256,,}" "$REUSE_ARCHIVE" | sha256sum -c -

REUSE_UNPACKED="$REUSE_DIR/archive"
rm -rf -- "$REUSE_UNPACKED"
mkdir -p "$REUSE_UNPACKED"
tar -xzf "$REUSE_ARCHIVE" -C "$REUSE_UNPACKED"
REUSE_PKG_DIR="$REUSE_UNPACKED/anland-denial-packages/$BUILD_TARGET"
[[ -d "$REUSE_PKG_DIR" ]] || die "Expected directory missing in archive: anland-denial-packages/$BUILD_TARGET"

extract_native_pkg() {
    local pkg="$1" dest="$2"
    rm -rf -- "$dest"
    mkdir -p "$dest"
    case "$PKG_FORMAT" in
        deb)
            dpkg-deb -x "$pkg" "$dest"
            ;;
        rpm)
            (cd "$dest" && rpm2cpio "$pkg" | cpio -idmu --quiet)
            ;;
        arch)
            tar -xf "$pkg" -C "$dest"
            ;;
    esac
}

find_reuse_pkg() {
    local kind="$1" found=""
    case "$PKG_FORMAT:$kind" in
        deb:engine) found="$(find "$REUSE_PKG_DIR" -maxdepth 1 -type f -name 'denial-anland-engine_*.deb' | sort | head -n 1)" ;;
        deb:wm) found="$(find "$REUSE_PKG_DIR" -maxdepth 1 -type f -name 'denial_*.deb' | sort | head -n 1)" ;;
        deb:de) found="$(find "$REUSE_PKG_DIR" -maxdepth 1 -type f -name 'denial-desktop_*.deb' | sort | head -n 1)" ;;
        rpm:engine) found="$(find "$REUSE_PKG_DIR" -maxdepth 1 -type f -name 'denial-anland-engine-*.rpm' | sort | head -n 1)" ;;
        rpm:wm) found="$(find "$REUSE_PKG_DIR" -maxdepth 1 -type f -name 'denial-[0-9]*.rpm' | sort | head -n 1)" ;;
        rpm:de) found="$(find "$REUSE_PKG_DIR" -maxdepth 1 -type f -name 'denial-desktop-*.rpm' | sort | head -n 1)" ;;
        arch:engine) found="$(find "$REUSE_PKG_DIR" -maxdepth 1 -type f -name 'denial-anland-engine-*.pkg.tar.*' | sort | head -n 1)" ;;
        arch:wm) found="$(find "$REUSE_PKG_DIR" -maxdepth 1 -type f -name 'denial-[0-9]*.pkg.tar.*' | sort | head -n 1)" ;;
        arch:de) found="$(find "$REUSE_PKG_DIR" -maxdepth 1 -type f -name 'denial-desktop-*.pkg.tar.*' | sort | head -n 1)" ;;
    esac
    printf '%s\n' "$found"
}

ENGINE_PKG="$(find_reuse_pkg engine)"
WM_PKG="$(find_reuse_pkg wm)"
DE_PKG="$(find_reuse_pkg de)"
[[ -n "$ENGINE_PKG" && -f "$ENGINE_PKG" ]] || die "Could not find denial-anland-engine package in $REUSE_ASSET"
[[ -n "$WM_PKG" && -f "$WM_PKG" ]] || die "Could not find denial WM package in $REUSE_ASSET"
[[ -n "$DE_PKG" && -f "$DE_PKG" ]] || die "Could not find denial-desktop package in $REUSE_ASSET"

log "Extracting Flutter engine from ${ENGINE_PKG##*/}"
extract_native_pkg "$ENGINE_PKG" "$REUSE_DIR/engine"
log "Extracting dart_shell assets from ${WM_PKG##*/}"
extract_native_pkg "$WM_PKG" "$REUSE_DIR/wm"
log "Extracting denial-desktop assets from ${DE_PKG##*/}"
extract_native_pkg "$DE_PKG" "$REUSE_DIR/de"
HAS_DESKTOP=true

clone_repo() {
    local name="$1" url="$2" ref="$3" dest="$4"
    log "Cloning $name ($url @ $ref)"
    rm -rf -- "$dest"
    git init --quiet "$dest"
    git -C "$dest" remote add origin "$url"
    if ! git -C "$dest" fetch --quiet --depth=1 origin "$ref"; then
        git -C "$dest" fetch --quiet --depth=1 origin HEAD
    fi
    git -C "$dest" checkout --quiet --detach FETCH_HEAD
}

clone_repo denial "$DENIAL_REPO" "$DENIAL_REF" "$SRC_DIR/denial"
DENIAL_COMMIT="$(git -C "$SRC_DIR/denial" rev-parse HEAD)"
[[ "$DENIAL_COMMIT" =~ ^[0-9a-f]{40}$ ]] || die "Invalid denial commit: $DENIAL_COMMIT"

clone_repo anland "$ANLAND_REPO" "$ANLAND_REF" "$SRC_DIR/anland"
ANLAND_PATCH="$SRC_DIR/anland/producers/denial/Arch_v5/denial.patch"
[[ -f "$ANLAND_PATCH" ]] || die "Missing Anland Denial base patch: $ANLAND_PATCH"

if [[ -f "$SRC_DIR/anland/producers/denial/Arch_v5/sources.conf" ]]; then
    sourced_version="$(awk -F= '$1 == "DENIAL_VERSION" { print $2; exit }' "$SRC_DIR/anland/producers/denial/Arch_v5/sources.conf" | tr -d '[:space:]')"
    if [[ -n "$sourced_version" ]]; then
        DENIAL_VERSION="$sourced_version"
    fi
fi

log "Applying Anland base patch and Zygone winit backend patch"
patch -d "$SRC_DIR/denial" -p1 --batch < "$ANLAND_PATCH"
patch -d "$SRC_DIR/denial" -p1 --batch --fuzz=0 < "$PATCHES_DIR/winit.patch"
cp -a "$PATCHES_DIR/winit_backend" "$SRC_DIR/denial/compositor/src/bin/deniald/winit_backend"

log "Configuring locked Rust toolchain"
export RUSTUP_HOME="$WORK_DIR/rustup"
export CARGO_HOME="$WORK_DIR/cargo-home"
export CARGO_TARGET_DIR="$WORK_DIR/cargo-target"
export PATH="$CARGO_HOME/bin:$PATH"
mkdir -p "$RUSTUP_HOME" "$CARGO_HOME" "$CARGO_TARGET_DIR"

RUSTUP_TOOLCHAIN="$(python3 - "$SRC_DIR/denial/rust-toolchain.toml" <<'PY'
import sys, tomllib
with open(sys.argv[1], "rb") as stream:
    print(tomllib.load(stream)["toolchain"]["channel"])
PY
)"
export RUSTUP_TOOLCHAIN

if ! command -v rustup >/dev/null 2>&1; then
    command -v rustup-init >/dev/null 2>&1 || die "Neither rustup nor rustup-init is installed"
    env RUSTUP_INIT_SKIP_PATH_CHECK=yes rustup-init -y --no-modify-path \
        --default-toolchain none --profile minimal
    hash -r
fi
if ! rustup run "$RUSTUP_TOOLCHAIN" rustc --version >/dev/null 2>&1; then
    rustup toolchain install "$RUSTUP_TOOLCHAIN" --profile minimal --no-self-update
fi
CARGO_BIN="$(rustup which --toolchain "$RUSTUP_TOOLCHAIN" cargo)"
export PATH="${CARGO_BIN%/*}:$PATH"
rustc --version
cargo --version

log "Building deniald and denialctl with --features winit"
export DENIAL_BUILD_VERSION="$DENIAL_VERSION"
cargo build \
    --manifest-path "$SRC_DIR/denial/compositor/Cargo.toml" \
    --release \
    --locked \
    --jobs "$JOBS" \
    --features winit \
    --bin deniald \
    --bin denialctl

[[ -x "$CARGO_TARGET_DIR/release/deniald" ]] || die "Built deniald binary missing"
[[ -x "$CARGO_TARGET_DIR/release/denialctl" ]] || die "Built denialctl binary missing"

log "Staging zygone-denial runtime layout ($DENIAL_VERSION / $DENIAL_COMMIT)"
WM_ROOT="$RUNTIME$PREFIX/wm"
mkdir -p \
    "$WM_ROOT/flutter/lib" \
    "$WM_ROOT/flutter/data" \
    "$WM_ROOT/shell/lib" \
    "$WM_ROOT/shell/data" \
    "$RUNTIME/usr/bin" \
    "$RUNTIME/usr/share/denial" \
    "$RUNTIME/usr/share/wayland-sessions" \
    "$RUNTIME/usr/share/licenses/$PKG_NAME"

# 1. Install newly compiled winit-enabled binaries and Zygone launcher.
install -m 0755 "$CARGO_TARGET_DIR/release/deniald" "$WM_ROOT/deniald"
install -m 0755 "$CARGO_TARGET_DIR/release/denialctl" "$WM_ROOT/denialctl"
install -m 0755 "$PATCHES_DIR/startup-zygone.sh" "$RUNTIME/usr/bin/denial-zygone"
ln -sf "../lib/zygone-denial/wm/denialctl" "$RUNTIME/usr/bin/denialctl"
printf '%s\n' "$DENIAL_VERSION" > "$RUNTIME/usr/share/denial/version"

# 2. Install reused Flutter engine (excluding any Anland bridge/producer libraries).
ENGINE_SO="$REUSE_DIR/engine/usr/lib/denial-anland/flutter/lib/libflutter_engine.so"
ENGINE_ICU="$REUSE_DIR/engine/usr/lib/denial-anland/flutter/data/icudtl.dat"
[[ -f "$ENGINE_SO" ]] || die "Reused engine missing libflutter_engine.so"
[[ -f "$ENGINE_ICU" ]] || die "Reused engine missing icudtl.dat"
install -m 0755 "$ENGINE_SO" "$WM_ROOT/flutter/lib/libflutter_engine.so"
install -m 0644 "$ENGINE_ICU" "$WM_ROOT/flutter/data/icudtl.dat"

# 3. Install reused dart_shell AOT snapshot & Flutter assets and wire relative symlinks.
SHELL_APP="$REUSE_DIR/wm/usr/lib/denial-anland/wm/shell/lib/libapp.so"
SHELL_ASSETS="$REUSE_DIR/wm/usr/lib/denial-anland/wm/shell/data/flutter_assets"
[[ -f "$SHELL_APP" ]] || die "Reused WM missing shell/lib/libapp.so"
[[ -d "$SHELL_ASSETS" ]] || die "Reused WM missing shell/data/flutter_assets"
install -m 0644 "$SHELL_APP" "$WM_ROOT/shell/lib/libapp.so"
cp -a "$SHELL_ASSETS" "$WM_ROOT/shell/data/flutter_assets"
ln -sf "../../flutter/lib/libflutter_engine.so" "$WM_ROOT/shell/lib/libflutter_engine.so"
ln -sf "../../flutter/data/icudtl.dat" "$WM_ROOT/shell/data/icudtl.dat"

if [[ -d "$REUSE_DIR/wm/usr/share/denial/dictionaries" ]]; then
    cp -a "$REUSE_DIR/wm/usr/share/denial/dictionaries" "$RUNTIME/usr/share/denial/"
fi
if [[ -d "$REUSE_DIR/wm/usr/share/doc/denial" ]]; then
    mkdir -p "$RUNTIME/usr/share/doc"
    cp -a "$REUSE_DIR/wm/usr/share/doc/denial" "$RUNTIME/usr/share/doc/"
fi

# 4. Install reused denial-desktop assets (settings, polkit, portal, plugins) without Anland launchers or Xwayland.
if [[ "$HAS_DESKTOP" == true ]]; then
    if [[ -d "$REUSE_DIR/de/usr/bin" ]]; then
        while IFS= read -r -d '' bin_file; do
            base="${bin_file##*/}"
            case "$base" in
                denial|denial-anland|denial-anlandctl|denial-session|denialctl|Xwayland) continue ;;
            esac
            cp -a "$bin_file" "$RUNTIME/usr/bin/$base"
        done < <(find "$REUSE_DIR/de/usr/bin" -mindepth 1 -maxdepth 1 -print0)
    fi
    for rel_dir in \
        usr/lib/denial \
        usr/lib/denial-apps \
        usr/lib/systemd/user \
        usr/share/denial \
        usr/share/xdg-desktop-portal \
        usr/share/dbus-1 \
        usr/share/applications \
        usr/share/icons \
        usr/share/doc/denial-plugin-manager \
        etc/xdg/xdg-desktop-portal-wlr \
        etc/geoclue; do
        if [[ -d "$REUSE_DIR/de/$rel_dir" ]]; then
            mkdir -p "$RUNTIME/${rel_dir%/*}"
            cp -a "$REUSE_DIR/de/$rel_dir" "$RUNTIME/${rel_dir%/*}/"
        fi
    done
    if [[ -f "$REUSE_DIR/de/usr/lib/denial-anland/wm/shell/.denial-ui-source.json" ]]; then
        install -m 0644 "$REUSE_DIR/de/usr/lib/denial-anland/wm/shell/.denial-ui-source.json" \
            "$WM_ROOT/shell/.denial-ui-source.json"
    fi
fi

# Never ship Anland-specific bridges or patched Xwayland.
[[ ! -e "$RUNTIME/usr/bin/Xwayland" ]] || die "Refusing to ship Xwayland in zygone-denial"
[[ ! -e "$WM_ROOT/libanland_denial_bridge.so" ]] || die "Refusing to ship libanland_denial_bridge.so"
[[ ! -e "$WM_ROOT/libdisplay_producer.so" ]] || die "Refusing to ship libdisplay_producer.so"

cat > "$RUNTIME/usr/share/wayland-sessions/denial-zygone.desktop" <<'EOF'
[Desktop Entry]
Name=Denial (Zygone)
Comment=Denial Wayland compositor on Zygone (winit backend)
Exec=/usr/bin/denial-zygone
TryExec=/usr/bin/denial-zygone
Type=Application
DesktopNames=Denial
EOF
chmod 0644 "$RUNTIME/usr/share/wayland-sessions/denial-zygone.desktop"

# Collect licenses from Denial source and reused engine/desktop packages.
install -m 0644 "$SRC_DIR/denial/LICENSE" "$RUNTIME/usr/share/licenses/$PKG_NAME/LICENSE"
if [[ -d "$SRC_DIR/denial/LICENSES" ]]; then
    cp -a "$SRC_DIR/denial/LICENSES/." "$RUNTIME/usr/share/licenses/$PKG_NAME/"
fi
for lic_dir in \
    "$REUSE_DIR/engine/usr/share/licenses/denial-anland-engine" \
    "$REUSE_DIR/de/usr/share/licenses/denial-desktop"; do
    if [[ -d "$lic_dir" ]]; then
        cp -a "$lic_dir/." "$RUNTIME/usr/share/licenses/$PKG_NAME/"
    fi
done
for extra_lic in denial-plugin-manager denial/settings; do
    if [[ -d "$REUSE_DIR/de/usr/share/licenses/$extra_lic" ]]; then
        mkdir -p "$RUNTIME/usr/share/licenses/$PKG_NAME/${extra_lic##*/}"
        cp -a "$REUSE_DIR/de/usr/share/licenses/$extra_lic/." "$RUNTIME/usr/share/licenses/$PKG_NAME/${extra_lic##*/}/"
    fi
done

log "Verifying staged ELF binaries and launcher"
check_elf() {
    local file="$1" dynamic deps
    readelf -h "$file" | grep -q 'Machine:.*AArch64' || die "Not an AArch64 ELF: $file"
    dynamic="$(readelf -d "$file")"
    if grep -E '(RPATH|RUNPATH)' <<< "$dynamic" | grep -Eq '/(home|data|cache|build)/'; then
        die "Build path leaked into RPATH/RUNPATH: $file"
    fi
    if [[ "$dynamic" == *'(NEEDED)'* ]]; then
        deps="$(env -u LD_LIBRARY_PATH ldd "$file")" || die "ldd failed: $file"
        [[ "$deps" != *'not found'* ]] || die "Missing shared library in $file: $deps"
    fi
}

check_elf "$WM_ROOT/deniald"
check_elf "$WM_ROOT/denialctl"
check_elf "$WM_ROOT/flutter/lib/libflutter_engine.so"
check_elf "$WM_ROOT/shell/lib/libapp.so"

if [[ "$HAS_DESKTOP" == true ]]; then
    for desktop_bin in denial-settings denial-polkit-agent denial-portal denial-plugins; do
        [[ -x "$RUNTIME/usr/bin/$desktop_bin" ]] || die "Missing or non-executable desktop binary: /usr/bin/$desktop_bin"
        resolved_bin="$(readlink -f "$RUNTIME/usr/bin/$desktop_bin")"
        [[ -f "$resolved_bin" ]] || die "Broken desktop binary symlink: /usr/bin/$desktop_bin"
        check_elf "$resolved_bin"
    done
    [[ -x "$RUNTIME/usr/lib/denial/dart-sdk/bin/dart" ]] || die "Missing bundled Dart SDK"
    "$RUNTIME/usr/lib/denial/dart-sdk/bin/dart" --version
    "$RUNTIME/usr/bin/denial-plugins" --help >/dev/null
    [[ -r "$RUNTIME/usr/bin/denial-plugins.installation.json" ]] || die "Missing denial-plugins.installation.json"
    [[ -r "$RUNTIME/usr/lib/denial/plugin-build-kit/kit.json" ]] || die "Missing plugin-build-kit/kit.json"
    cmp "$RUNTIME/usr/lib/denial/plugin-build-kit/runtime/.denial-ui-source.json" \
        "$WM_ROOT/shell/.denial-ui-source.json"
    for req_file in \
        usr/share/denial/settings/SOURCE_LOCK.json \
        usr/lib/systemd/user/denial-session.target \
        usr/lib/systemd/user/denial-polkit-agent.service \
        usr/lib/systemd/user/denial-portal.service \
        usr/share/xdg-desktop-portal/portals/denial.portal \
        usr/share/xdg-desktop-portal/denial-portals.conf \
        usr/share/dbus-1/services/org.freedesktop.impl.portal.desktop.denial.service \
        etc/xdg/xdg-desktop-portal-wlr/Denial \
        etc/geoclue/conf.d/90-denial.conf \
        usr/share/applications/org.denialwm.Settings.desktop \
        usr/share/applications/org.denialwm.Welcome.desktop; do
        [[ -r "$RUNTIME/$req_file" ]] || die "Missing desktop integration file: /$req_file"
    done
fi

python3 - "$RUNTIME" <<'PY_SYMLINKS'
import os, pathlib, sys
root = pathlib.Path(sys.argv[1]).resolve()
broken = []
for path_obj in sorted(root.rglob("*")):
    if not path_obj.is_symlink():
        continue
    target = os.readlink(path_obj)
    resolved = (root / target.lstrip("/")) if target.startswith("/") else (path_obj.parent / target)
    if not resolved.exists():
        broken.append(f"{path_obj.relative_to(root)} -> {target}")
if broken:
    raise SystemExit("Broken symlinks in staged package:\n  " + "\n  ".join(broken))
PY_SYMLINKS

"$WM_ROOT/deniald" --help | grep -Fq 'winit' || die "deniald --help does not advertise winit backend"
REPORTED_VERSION="$("$WM_ROOT/deniald" --version)"
[[ "$REPORTED_VERSION" == *"$DENIAL_VERSION"* ]] || die "Unexpected deniald --version output: $REPORTED_VERSION"
DENIAL_ZYGONE_PREFIX="$WM_ROOT" "$RUNTIME/usr/bin/denial-zygone" --version | grep -Fq "$DENIAL_VERSION" || \
    die "denial-zygone --version verification failed"

PKG_VERSION_CLEAN="${DENIAL_VERSION//-/.}"

log "Packaging native $PKG_FORMAT package for $BUILD_TARGET"
case "$PKG_FORMAT" in
    deb)
        DEB_VERSION="${DENIAL_VERSION/-/+}+zygone2"
        mkdir -p "$RUNTIME/DEBIAN" "$WORK_DIR/metadata/debian" "$RUNTIME/usr/share/doc/$PKG_NAME"
        cp -f "$RUNTIME/usr/share/licenses/$PKG_NAME/LICENSE" "$RUNTIME/usr/share/doc/$PKG_NAME/copyright"

        declare -a shlibargs=()
        while IFS= read -r -d '' file; do
            [[ "$(head -c 4 "$file")" == $'\x7fELF' ]] || continue
            readelf -d "$file" 2>/dev/null | grep -q '(NEEDED)' || continue
            shlibargs+=("-e$file")
        done < <(find "$WM_ROOT" "$RUNTIME/usr/bin" "$RUNTIME/usr/lib/denial-apps" -type f -print0)

        cat > "$WORK_DIR/metadata/debian/control" <<EOF
Source: $PKG_NAME
Section: x11
Priority: optional
Maintainer: Droidspaces <build@localhost>

Package: $PKG_NAME
Architecture: arm64
Description: Denial compositor with winit nested Wayland backend for Zygone
EOF
        depends="$(cd "$WORK_DIR/metadata" && dpkg-shlibdeps --ignore-missing-info -O "-l$WM_ROOT/flutter/lib" "${shlibargs[@]}")"
        depends="${depends#shlibs:Depends=}"
        [[ -n "$depends" ]] || die "Empty deb runtime dependencies"

        extra_deps="bash, coreutils, util-linux, procps, binutils, dbus, libfontconfig1, libpulse0, xkb-data, libegl-mesa0, libgl1-mesa-dri, xwayland"
        if [[ "$HAS_DESKTOP" == true ]]; then
            extra_deps+=", git, unzip, xz-utils, zlib1g, xdg-utils, zenity, polkitd, libvulkan1, xdg-desktop-portal, xdg-desktop-portal-gtk, xdg-desktop-portal-wlr"
        fi
        cat > "$RUNTIME/DEBIAN/control" <<EOF
Package: $PKG_NAME
Version: $DEB_VERSION
Architecture: arm64
Section: x11
Priority: optional
Maintainer: Droidspaces <build@localhost>
Conflicts: denial, denial-desktop, denial-anland-engine, denial-flutter-engine, denial-plugin-manager
Depends: $depends, $extra_deps
Description: Denial Wayland compositor and Flutter desktop shell for Zygone
 Compiled with --features winit for nested Wayland presentation under Zygone.
 Installed under $PREFIX without replacing system Xwayland.
EOF
        if [[ -d "$RUNTIME/etc" ]]; then
            find "$RUNTIME/etc" -type f -printf '/etc/%P\n' | sort > "$RUNTIME/DEBIAN/conffiles"
        fi
        DEB_PATH="$PAYLOAD_DIR/${PKG_NAME}_${DEB_VERSION}_arm64.deb"
        dpkg-deb --root-owner-group -Zxz --build "$RUNTIME" "$DEB_PATH"
        dpkg-deb --contents "$DEB_PATH" >/dev/null
        [[ "$(dpkg-deb -f "$DEB_PATH" Package)" == "$PKG_NAME" ]] || die "Unexpected deb Package"
        [[ "$(dpkg-deb -f "$DEB_PATH" Architecture)" == arm64 ]] || die "Unexpected deb Arch"
        log "Built $DEB_PATH"
        ;;
    rpm)
        RPM_TOP="$WORK_DIR/rpm/$PKG_NAME"
        mkdir -p "$RPM_TOP"/{SPECS,SOURCES,BUILD,BUILDROOT,RPMS,SRPMS}
        tar -cJf "$RPM_TOP/SOURCES/runtime.tar.xz" -C "$RUNTIME" .
        python3 - "$RUNTIME" "$RPM_TOP/SOURCES/files.list" <<'PY'
from pathlib import Path
import sys

stage, output = map(Path, sys.argv[1:])
standard = {
    "/", "/etc", "/etc/xdg", "/etc/geoclue", "/etc/geoclue/conf.d",
    "/usr", "/usr/bin", "/usr/lib", "/usr/lib64", "/usr/libexec",
    "/usr/lib/systemd", "/usr/lib/systemd/user",
    "/usr/share", "/usr/share/doc", "/usr/share/licenses", "/usr/share/applications",
    "/usr/share/icons", "/usr/share/wayland-sessions", "/usr/share/dbus-1",
    "/usr/share/dbus-1/services", "/usr/share/xdg-desktop-portal",
    "/usr/share/xdg-desktop-portal/portals",
}
lines = []
for path_obj in sorted(stage.rglob("*")):
    path = "/" + path_obj.relative_to(stage).as_posix()
    if any(ch in path for ch in '\n\r%"'):
        raise SystemExit("unsafe RPM path: " + path)
    if path_obj.is_symlink() or path_obj.is_file():
        tag = "%config(noreplace) " if path.startswith("/etc/") and not path_obj.is_symlink() else ""
        if path.startswith("/usr/share/licenses/") and not path_obj.is_symlink():
            tag = "%license "
        lines.append(tag + '"' + path + '"')
    elif path_obj.is_dir() and path not in standard:
        lines.append('%dir "' + path + '"')
if not lines:
    raise SystemExit("empty runtime stage")
output.write_text("\n".join(lines) + "\n", encoding="utf-8")
PY
        SONAMES="$(find "$RUNTIME/usr/lib" -type f -name '*.so*' -exec readelf -d {} \; 2>/dev/null \
            | sed -n 's/.*(SONAME).*\[\(.*\)\].*/\1/p' | sort -u | sed 's/[.]/\\./g' | paste -sd '|')"
        rpm_requires="bash, coreutils, util-linux, procps-ng, binutils, dbus, fontconfig, pulseaudio-libs, xkeyboard-config, xorg-x11-server-Xwayland"
        if [[ "$HAS_DESKTOP" == true ]]; then
            rpm_requires+=", git-core, unzip, xz, zlib, xdg-utils, zenity, polkit, vulkan-loader, xdg-desktop-portal, xdg-desktop-portal-gtk, xdg-desktop-portal-wlr"
        fi
        SPEC="$RPM_TOP/SPECS/$PKG_NAME.spec"
        cat > "$SPEC" <<EOF
%global debug_package %{nil}
%global _build_id_links none
%global __strip /usr/bin/true
%global __provides_exclude_from ^/usr/lib/(zygone-denial|denial)/.*$
Name: $PKG_NAME
Version: $PKG_VERSION_CLEAN
Release: 2.zygone%{?dist}
Summary: Denial Wayland compositor and Flutter shell for Zygone (winit backend)
License: GPL-3.0-or-later AND BSD-3-Clause AND Apache-2.0
URL: https://github.com/denialwm/denial
Source0: runtime.tar.xz
Source1: files.list
ExclusiveArch: aarch64
Conflicts: denial, denial-desktop, denial-anland-engine
Requires: $rpm_requires
EOF
        if [[ -n "$SONAMES" ]]; then
            printf '%%global __requires_exclude ^(%s)(\\(.*\\))?$\n' "$SONAMES" >> "$SPEC"
        fi
        cat >> "$SPEC" <<'EOF'
%description
Denial Wayland compositor compiled with --features winit for nested Wayland
presentation under Zygone, bundled with its private Flutter runtime under
/usr/lib/zygone-denial without replacing system Xwayland.
%prep
%build
%install
mkdir -p %{buildroot}
tar -xJf %{SOURCE0} -C %{buildroot}
%files -f %{SOURCE1}
%defattr(-,root,root,-)
EOF
        rpmbuild -bb --define "_topdir $RPM_TOP" --define "_smp_build_ncpus $JOBS" "$SPEC"
        RPM_PATH="$(find "$RPM_TOP/RPMS" -type f -name "${PKG_NAME}-*.rpm" ! -name '*debug*' | head -n 1)"
        [[ -n "$RPM_PATH" && -f "$RPM_PATH" ]] || die "Expected RPM output not found"
        [[ "$(rpm -qp --qf '%{NAME}|%{ARCH}' "$RPM_PATH")" == "${PKG_NAME}|aarch64" ]] || die "Unexpected RPM metadata"
        cp -v "$RPM_PATH" "$PAYLOAD_DIR/"
        log "Built $RPM_PATH"
        ;;
    arch)
        ARCH_STAGE="$WORK_DIR/arch-pkg"
        rm -rf -- "$ARCH_STAGE"
        mkdir -p "$ARCH_STAGE"
        tar -cJf "$ARCH_STAGE/runtime.tar.xz" -C "$RUNTIME" .
        arch_deps="glibc gcc-libs fontconfig freetype2 glib2 libglvnd mesa libdrm libinput seatd libxkbcommon xkeyboard-config wayland systemd-libs libpipewire libpulse pam dbus bash coreutils util-linux procps-ng binutils xorg-xwayland"
        if [[ "$HAS_DESKTOP" == true ]]; then
            arch_deps+=" polkit git unzip xz zlib xdg-utils zenity xdg-desktop-portal xdg-desktop-portal-gtk xdg-desktop-portal-wlr vulkan-icd-loader vulkan-driver"
        fi
        backup_entries=()
        if [[ -f "$RUNTIME/etc/xdg/xdg-desktop-portal-wlr/Denial" ]]; then
            backup_entries+=("'etc/xdg/xdg-desktop-portal-wlr/Denial'")
        fi
        if [[ -f "$RUNTIME/etc/geoclue/conf.d/90-denial.conf" ]]; then
            backup_entries+=("'etc/geoclue/conf.d/90-denial.conf'")
        fi
        cat > "$ARCH_STAGE/PKGBUILD" <<EOF
pkgname=$PKG_NAME
pkgver=$PKG_VERSION_CLEAN
pkgrel=2
pkgdesc='Denial Wayland compositor and Flutter desktop shell for Zygone (winit backend)'
arch=(aarch64)
url='https://github.com/denialwm/denial'
license=(GPL-3.0-or-later BSD-3-Clause Apache-2.0)
depends=($arch_deps)
conflicts=(denial denial-desktop denial-anland-engine denial-anland-wm denial-anland-de)
backup=(${backup_entries[*]:-})
options=(!strip !debug !lto)
source=('runtime.tar.xz')
sha256sums=('SKIP')

package() {
    tar -xJf "\$srcdir/runtime.tar.xz" -C "\$pkgdir"
}
EOF
        if ! id -u builder >/dev/null 2>&1; then
            useradd -m -s /bin/bash builder
        fi
        chown -R builder:builder "$ARCH_STAGE"
        su -s /bin/bash builder -c "cd '$ARCH_STAGE' && PKGDEST='$ARCH_STAGE' makepkg -f --noconfirm --nodeps"
        PKG_PATH="$(find "$ARCH_STAGE" -maxdepth 1 -type f -name "${PKG_NAME}-*.pkg.tar.*" ! -name '*-debug-*' | head -n 1)"
        [[ -n "$PKG_PATH" && -f "$PKG_PATH" ]] || die "Expected Arch package output not found"
        pacman -Qip "$PKG_PATH" >/dev/null
        cp -v "$PKG_PATH" "$PAYLOAD_DIR/"
        log "Built $PKG_PATH"
        ;;
esac

printf '%s\n' "$PKG_VERSION_CLEAN" > "$OUTPUT_ROOT/.version"
printf '%s\n' "$DENIAL_COMMIT" > "$OUTPUT_ROOT/.source-commit"
chmod -R a+rX "$PAYLOAD_DIR"
chmod a+r "$OUTPUT_ROOT/.version" "$OUTPUT_ROOT/.source-commit"
log "Finished zygone-denial (version=$PKG_VERSION_CLEAN, commit=$DENIAL_COMMIT)"
