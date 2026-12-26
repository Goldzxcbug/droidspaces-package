#!/usr/bin/env bash
# Build vanilla upstream MangoWC + wlroots (with wayland,drm,libinput backends) + scenefx
# for Zygone Wayland across Ubuntu 26.04, Debian 13, Fedora 43/44/45, and Arch Linux ARM.
# Produces native `zygone-mango` (.deb / .rpm / .pkg.tar.zst) without replacing system Xwayland.
set -euo pipefail

: "${BUILD_TARGET:?BUILD_TARGET is required}"
JOBS="${JOBS:-4}"
MANGO_REPO="${MANGO_REPO:-https://github.com/DreamMaoMao/mango.git}"
MANGO_REF="${MANGO_REF:-c67213ce117d33c8d2c40b2550ae844e0fecaf65}"
WLROOTS_REPO="${WLROOTS_REPO:-https://gitlab.freedesktop.org/wlroots/wlroots.git}"
WLROOTS_REF="${WLROOTS_REF:-d783533489e1f75d6886c2ab5c5960090ef268f8}"
SCENEFX_REPO="${SCENEFX_REPO:-https://github.com/wlrfx/scenefx.git}"
SCENEFX_REF="${SCENEFX_REF:-37ccd723bef49e6891156ffafce8f549f01446cc}"
OUTPUT_ROOT="${OUTPUT_ROOT:-/build}"

export LANG=C.UTF-8 LC_ALL=C.UTF-8 GIT_TERMINAL_PROMPT=0 GIT_PAGER=cat DEBIAN_FRONTEND=noninteractive

die() { printf 'build-zygone-mango: %s\n' "$*" >&2; exit 1; }
log() { printf '\n==> [zygone-mango/%s] %s\n' "$BUILD_TARGET" "$*"; }

[[ "$(uname -m)" == aarch64 ]] || die "Native aarch64 container required"

case "$BUILD_TARGET" in
    ubuntu2604|debian13)
        PKG_FORMAT=deb
        PREFIX="/usr/lib/zygone-mango"
        ;;
    fedora43|fedora44|fedora45)
        PKG_FORMAT=rpm
        PREFIX="/usr/lib64/zygone-mango"
        ;;
    arch)
        PKG_FORMAT=arch
        PREFIX="/usr/lib/zygone-mango"
        ;;
    *)
        die "Unsupported target for zygone-mango: $BUILD_TARGET"
        ;;
esac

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
        for srcfile in /etc/apt/sources.list.d/*.sources; do
            [[ -f "$srcfile" ]] || continue
            sed -i 's/^Types: deb$/Types: deb deb-src/' "$srcfile"
        done
        if [[ "$BUILD_TARGET" == debian13 ]]; then
            cat > /etc/apt/sources.list.d/zygone-ci-backports.sources <<'SOURCES'
Types: deb deb-src
URIs: http://deb.debian.org/debian
Suites: trixie-backports
Components: main
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
SOURCES
        fi
        if declare -F retry_apt_update >/dev/null 2>&1; then
            retry_apt_update
        else
            apt-get update
        fi
        apt-get install -y --no-install-recommends \
            build-essential cmake meson ninja-build pkgconf ccache python3 curl ca-certificates git \
            dpkg-dev debhelper fakeroot quilt patch xz-utils unzip zip file binutils patchelf \
            libpipewire-0.3-dev libinput-dev libudev-dev libseat-dev libdisplay-info-dev \
            libgbm-dev libegl-dev libgles-dev libvulkan-dev glslang-tools \
            libpcre2-dev libcjson-dev libpango1.0-dev libpixman-1-dev \
            libwayland-dev libdrm-dev libxkbcommon-dev libffi-dev libexpat1-dev \
            libxml2-dev bison libxcb1-dev libxcb-render0-dev libxcb-randr0-dev \
            libxcb-xfixes0-dev libxcb-icccm4-dev libxcb-composite0-dev \
            libxcb-errors-dev libxcb-ewmh-dev libxcb-res0-dev libxcb-shape0-dev \
            libxcb-shm0-dev xkb-data hwdata wayland-protocols xwayland
        ;;
    fedora43|fedora44|fedora45)
        dnf install -y --setopt=install_weak_deps=False \
            gcc gcc-c++ make cmake meson ninja-build pkgconf-pkg-config ccache python3 \
            git-core curl ca-certificates patch tar xz unzip zip file binutils \
            rpm-build rpmdevtools cpio util-linux findutils diffutils patchelf \
            pipewire-devel libinput-devel systemd-devel libseat-devel \
            libdisplay-info-devel libglvnd-devel mesa-libgbm-devel libdrm-devel \
            libxkbcommon-devel wayland-devel wayland-protocols-devel pixman-devel \
            libxcb-devel xcb-util-wm-devel xcb-util-errors-devel \
            cjson-devel pango-devel pcre2-devel hwdata-devel libX11-devel libXcursor-devel \
            xorg-x11-server-Xwayland-devel
        ;;
    arch)
        pacman -Syu --noconfirm
        pacman -S --noconfirm --needed \
            base-devel git ca-certificates sudo python patchelf cmake meson ninja pkgconf \
            wayland wayland-protocols libdrm libinput seatd systemd-libs libxkbcommon pixman \
            cairo pango libxcb xcb-util-wm xcb-util-errors mesa libglvnd libdisplay-info \
            hwdata cjson libpipewire pcre2 xorg-xwayland xkeyboard-config
        ;;
esac

WORK_DIR="$OUTPUT_ROOT/work"
PAYLOAD_DIR="$OUTPUT_ROOT/payload"
SRC_DIR="$WORK_DIR/src"
BUILD_DIR="$WORK_DIR/build"
STAGE="$WORK_DIR/stage"
mkdir -p "$WORK_DIR/downloads" "$SRC_DIR" "$BUILD_DIR" "$STAGE" "$PAYLOAD_DIR"

unset PKG_CONFIG_PATH PKG_CONFIG_LIBDIR CMAKE_PREFIX_PATH LD_LIBRARY_PATH DESTDIR
export PATH="$STAGE$PREFIX/bin:$PATH"
export PKG_CONFIG_PATH="$STAGE$PREFIX/lib/pkgconfig:$STAGE$PREFIX/share/pkgconfig"
export LD_LIBRARY_PATH="$STAGE$PREFIX/lib"

stage_pc() {
    local pc
    [[ -d "$STAGE$PREFIX" ]] || return 0
    while IFS= read -r -d '' pc; do
        sed -i "s|=$PREFIX|=$STAGE$PREFIX|g" "$pc"
    done < <(find "$STAGE$PREFIX" -name '*.pc' -print0)
}

build_meson_into_stage() {
    local name="$1" src="$2"
    shift 2
    local bdir="$BUILD_DIR/$name"
    log "Meson build: $name"
    meson setup "$bdir" "$src" --prefix="$PREFIX" --libdir=lib --buildtype=release \
        --wrap-mode=nodownload "$@"
    meson compile -C "$bdir" -j "$JOBS"
    DESTDIR="$STAGE" meson install -C "$bdir" --no-rebuild
    stage_pc
}

fetch_tarball() {
    local name="$1" url="$2" sha="$3" dest="$4"
    local archive="$WORK_DIR/downloads/${url##*/}"
    log "Fetching verified tarball for $name"
    curl -fL --retry 3 --connect-timeout 30 -o "$archive.part" "$url"
    printf '%s  %s\n' "$sha" "$archive.part" | sha256sum -c -
    mv -- "$archive.part" "$archive"
    rm -rf -- "$dest"
    mkdir -p "$dest"
    tar -xf "$archive" -C "$dest" --strip-components=1
}

fetch_apt_source() {
    local pkg="$1" dest="$2"
    local tmp="$WORK_DIR/apt-src/$pkg"
    rm -rf -- "$tmp" "$dest"
    mkdir -p "$tmp"
    (cd "$tmp" && apt-get source "$pkg")
    local extracted
    extracted="$(find "$tmp" -mindepth 1 -maxdepth 1 -type d | head -n 1)"
    [[ -n "$extracted" && -d "$extracted" ]] || die "apt-get source $pkg failed"
    mv -- "$extracted" "$dest"
}

# Bootstrap private dependencies only when distribution versions fall below wlroots minimums.
BOOTSTRAP_BUILT=()
if [[ "$PKG_FORMAT" == deb ]]; then
    if ! pkg-config --exists 'wayland-server >= 1.24' || ! pkg-config --exists 'wayland-client >= 1.24'; then
        fetch_tarball wayland \
            "https://gitlab.freedesktop.org/wayland/wayland/-/releases/1.24.0/downloads/wayland-1.24.0.tar.xz" \
            "82892487a01ad67b334eca83b54317a7c86a03a89cfadacfef5211f11a5d0536" \
            "$SRC_DIR/wayland"
        build_meson_into_stage wayland "$SRC_DIR/wayland" -Dtests=false -Ddocumentation=false
        BOOTSTRAP_BUILT+=(wayland)
    fi
    if ! pkg-config --exists 'libdrm >= 2.4.129'; then
        fetch_tarball libdrm \
            "https://dri.freedesktop.org/libdrm/libdrm-2.4.129.tar.xz" \
            "5978183f978d697e26a50ba066174964efb0ab97caa1ecaa1b861fbe5ddf77dc" \
            "$SRC_DIR/libdrm"
        build_meson_into_stage libdrm "$SRC_DIR/libdrm" \
            -Dauto_features=disabled -Dfreedreno=enabled -Damdgpu=enabled -Dnouveau=enabled -Dradeon=enabled -Dtests=false
        BOOTSTRAP_BUILT+=(libdrm)
    fi
    if ! pkg-config --exists 'wayland-protocols >= 1.47'; then
        fetch_tarball wayland-protocols \
            "https://deb.debian.org/debian/pool/main/w/wayland-protocols/wayland-protocols_1.50.orig.tar.xz" \
            "4460c20cfcf68b994a5ee206ed15fc19ad312f16c96075186e83b0e3f4aa48a5" \
            "$SRC_DIR/wayland-protocols"
        build_meson_into_stage wayland-protocols "$SRC_DIR/wayland-protocols" -Dtests=false
        BOOTSTRAP_BUILT+=(wayland-protocols)
    fi
    if ! pkg-config --exists 'xkbcommon >= 1.11'; then
        fetch_apt_source libxkbcommon "$SRC_DIR/libxkbcommon"
        build_meson_into_stage libxkbcommon "$SRC_DIR/libxkbcommon" \
            -Denable-wayland=false -Denable-x11=false -Denable-tools=false -Denable-docs=false \
            -Denable-xkbregistry=false -Dxkb-config-root=/usr/share/X11/xkb \
            -Dxkb-config-extra-path=/etc/xkb -Dx-locale-root=/usr/share/X11/locale
        BOOTSTRAP_BUILT+=(libxkbcommon)
    fi
    if ! pkg-config --exists 'pixman-1 >= 0.46'; then
        fetch_tarball pixman \
            "https://cairographics.org/releases/pixman-0.46.4.tar.gz" \
            "d09c44ebc3bd5bee7021c79f922fe8fb2fb57f7320f55e97ff9914d2346a591c" \
            "$SRC_DIR/pixman"
        build_meson_into_stage pixman "$SRC_DIR/pixman" -Dtests=disabled -Ddemos=disabled -Dgtk=disabled
        BOOTSTRAP_BUILT+=(pixman)
    fi
fi

for requirement in 'wayland-server >= 1.24' 'wayland-client >= 1.24' 'wayland-protocols >= 1.47' \
    'libdrm >= 2.4.129' 'xkbcommon >= 1.11' 'pixman-1 >= 0.46'; do
    pkg-config --print-errors --exists "$requirement"
done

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

clone_repo wlroots "$WLROOTS_REPO" "$WLROOTS_REF" "$SRC_DIR/wlroots"
clone_repo scenefx "$SCENEFX_REPO" "$SCENEFX_REF" "$SRC_DIR/scenefx"
clone_repo mango "$MANGO_REPO" "$MANGO_REF" "$SRC_DIR/mango"

MANGO_COMMIT="$(git -C "$SRC_DIR/mango" rev-parse HEAD)"
[[ "$MANGO_COMMIT" =~ ^[0-9a-f]{40}$ ]] || die "Invalid mango commit: $MANGO_COMMIT"

# Build wlroots with drm,libinput (the Wayland nested backend is built unconditionally by wlroots
# whenever wayland-client is present; -Dbackends only lists auto/drm/libinput/x11).
build_meson_into_stage wlroots "$SRC_DIR/wlroots" \
    -Dwerror=false -Dexamples=false -Dbackends=drm,libinput -Drenderers=gles2 \
    -Dallocators=gbm -Dsession=enabled -Dlibliftoff=disabled -Dxwayland=enabled

wlroots_symbols="$(nm -D --defined-only "$STAGE$PREFIX/lib"/libwlroots*.so* 2>/dev/null || true)"
if ! grep -Eq ' T wlr_wl_backend_create($|@)' <<< "$wlroots_symbols"; then
    die "wlroots was not built with the Wayland nested backend (missing wlr_wl_backend_create)"
fi

build_meson_into_stage scenefx "$SRC_DIR/scenefx" \
    -Dexamples=false -Dcolor-management=disabled

build_meson_into_stage mango "$SRC_DIR/mango" \
    --sysconfdir=/etc -Dxwayland=enabled

MANGO_VERSION="$(meson introspect --projectinfo "$BUILD_DIR/mango" | python3 -c 'import json,sys; print(json.load(sys.stdin)["version"])')"
[[ "$MANGO_VERSION" =~ ^[0-9A-Za-z][0-9A-Za-z.+~_-]*$ ]] || die "Invalid mango version: $MANGO_VERSION"
log "Staging zygone-mango $MANGO_VERSION ($MANGO_COMMIT)"

PKG_NAME="zygone-mango"
RUNTIME="$WORK_DIR/runtime"
rm -rf -- "$RUNTIME"
mkdir -p "$RUNTIME"

for dep in "${BOOTSTRAP_BUILT[@]}"; do
    DESTDIR="$RUNTIME" meson install -C "$BUILD_DIR/$dep" --no-rebuild
done
for comp in wlroots scenefx mango; do
    DESTDIR="$RUNTIME" meson install -C "$BUILD_DIR/$comp" --no-rebuild
done

# Keep only runtime artifacts inside private prefix (strip headers/pkgconfig/static libs/systemd/etc).
rm -rf -- \
    "$RUNTIME$PREFIX/include" \
    "$RUNTIME$PREFIX/lib/pkgconfig" \
    "$RUNTIME$PREFIX/share/pkgconfig" \
    "$RUNTIME$PREFIX/lib/systemd" \
    "$RUNTIME$PREFIX/share/wayland-sessions"
find "$RUNTIME$PREFIX/lib" -type f -name '*.a' -delete 2>/dev/null || true

[[ -x "$RUNTIME$PREFIX/bin/mango" ]] || die "Missing $PREFIX/bin/mango"
[[ -x "$RUNTIME$PREFIX/bin/mmsg" ]] || die "Missing $PREFIX/bin/mmsg"

# Ensure /etc/mango/config.conf exists in runtime root.
mkdir -p "$RUNTIME/etc/mango" "$RUNTIME/usr/bin" "$RUNTIME/usr/share/wayland-sessions"
if [[ ! -f "$RUNTIME/etc/mango/config.conf" ]]; then
    if [[ -f "$SRC_DIR/mango/config.conf" ]]; then
        install -m 0644 "$SRC_DIR/mango/config.conf" "$RUNTIME/etc/mango/config.conf"
    elif [[ -f "$RUNTIME$PREFIX/etc/mango/config.conf" ]]; then
        install -m 0644 "$RUNTIME$PREFIX/etc/mango/config.conf" "$RUNTIME/etc/mango/config.conf"
        rm -rf -- "$RUNTIME$PREFIX/etc"
    else
        die "Could not locate Mango default config.conf"
    fi
fi

cat > "$RUNTIME/usr/bin/mango" <<EOF
#!/bin/sh
export LD_LIBRARY_PATH="$PREFIX/lib\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}"
has_config=0
for arg in "\$@"; do
    case "\$arg" in
        -c|--config|-c*|--config=*) has_config=1 ;;
    esac
done
if [ "\$has_config" -eq 0 ] && [ ! -f "\${XDG_CONFIG_HOME:-\$HOME/.config}/mango/config.conf" ]; then
    set -- -c "/etc/mango/config.conf" "\$@"
fi
exec "$PREFIX/bin/mango" "\$@"
EOF
chmod 0755 "$RUNTIME/usr/bin/mango"

cat > "$RUNTIME/usr/bin/mmsg" <<EOF
#!/bin/sh
export LD_LIBRARY_PATH="$PREFIX/lib\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}"
exec "$PREFIX/bin/mmsg" "\$@"
EOF
chmod 0755 "$RUNTIME/usr/bin/mmsg"

cat > "$RUNTIME/usr/share/wayland-sessions/mango.desktop" <<'EOF'
[Desktop Entry]
Name=Mango
Comment=MangoWC Wayland compositor
Exec=/usr/bin/mango
Type=Application
DesktopNames=mango
EOF
chmod 0644 "$RUNTIME/usr/share/wayland-sessions/mango.desktop"

# Set private RPATH and verify ELF linkage.
while IFS= read -r -d '' file; do
    [[ "$(head -c 4 "$file")" == $'\x7fELF' ]] || continue
    patchelf --set-rpath "$PREFIX/lib" "$file"
    strip --strip-unneeded "$file" 2>/dev/null || true
    linkage="$(env LD_LIBRARY_PATH="$RUNTIME$PREFIX/lib" ldd "$file")"
    [[ "$linkage" != *'not found'* ]] || die "Unresolved shared library in $file: $linkage"
done < <(find "$RUNTIME$PREFIX" -type f -print0)

# Collect licenses.
mkdir -p "$RUNTIME/usr/share/licenses/$PKG_NAME"
for comp in mango wlroots scenefx "${BOOTSTRAP_BUILT[@]}"; do
    [[ -d "$SRC_DIR/$comp" ]] || continue
    while IFS= read -r -d '' file; do
        install -Dm0644 "$file" "$RUNTIME/usr/share/licenses/$PKG_NAME/$comp/${file##*/}"
    done < <(find "$SRC_DIR/$comp" -maxdepth 1 -type f \( -iname 'LICENSE*' -o -iname 'COPYING*' \) -print0)
done

case "$PKG_FORMAT" in
    deb)
        PKG_VERSION="${MANGO_VERSION}+zygone1"
        mkdir -p "$RUNTIME/DEBIAN" "$WORK_DIR/metadata/debian" "$RUNTIME/usr/share/doc/$PKG_NAME"
        cat "$RUNTIME/usr/share/licenses/$PKG_NAME"/*/* > "$RUNTIME/usr/share/doc/$PKG_NAME/copyright" 2>/dev/null || true
        declare -a shlibargs=()
        while IFS= read -r -d '' file; do
            [[ "$(head -c 4 "$file")" == $'\x7fELF' ]] || continue
            shlibargs+=("-e$file")
        done < <(find "$RUNTIME$PREFIX" -type f -print0)
        cat > "$WORK_DIR/metadata/debian/control" <<EOF
Source: $PKG_NAME
Section: x11
Priority: optional
Maintainer: Droidspaces <build@localhost>

Package: $PKG_NAME
Architecture: arm64
Description: Vanilla upstream MangoWC for Zygone Wayland
EOF
        depends="$(cd "$WORK_DIR/metadata" && dpkg-shlibdeps --ignore-missing-info -O "-l$RUNTIME$PREFIX/lib" "${shlibargs[@]}")"
        depends="${depends#shlibs:Depends=}"
        [[ -n "$depends" ]] || die "Empty deb runtime dependencies"
        cat > "$RUNTIME/DEBIAN/control" <<EOF
Package: $PKG_NAME
Version: $PKG_VERSION
Architecture: arm64
Section: x11
Priority: optional
Maintainer: Droidspaces <build@localhost>
Provides: mango
Conflicts: mango-anland
Depends: $depends, bash, procps, util-linux, xwayland, xkb-data, hwdata, libegl-mesa0, libgl1-mesa-dri
Description: Vanilla upstream MangoWC + wlroots (wayland backend) + SceneFX for Zygone
 Installed under $PREFIX without replacing system Xwayland.
EOF
        printf '/etc/mango/config.conf\n' > "$RUNTIME/DEBIAN/conffiles"
        DEB_PATH="$PAYLOAD_DIR/${PKG_NAME}_${PKG_VERSION}_arm64.deb"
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
    "/", "/etc", "/etc/xdg", "/usr", "/usr/bin", "/usr/lib", "/usr/lib64", "/usr/libexec",
    "/usr/share", "/usr/share/doc", "/usr/share/licenses", "/usr/share/applications",
    "/usr/share/wayland-sessions", "/usr/share/dbus-1", "/usr/share/dbus-1/services",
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
        SONAMES="$(find "$RUNTIME$PREFIX" -type f -name '*.so*' -exec readelf -d {} \; 2>/dev/null \
            | sed -n 's/.*(SONAME).*\[\(.*\)\].*/\1/p' | sort -u | sed 's/[.]/\\./g' | paste -sd '|')"
        SPEC="$RPM_TOP/SPECS/$PKG_NAME.spec"
        cat > "$SPEC" <<EOF
%global debug_package %{nil}
%global _build_id_links none
%global __strip /usr/bin/true
%global __provides_exclude_from ^/usr/lib64/zygone-mango/.*$
Name: $PKG_NAME
Version: $MANGO_VERSION
Release: 1.zygone%{?dist}
Summary: Vanilla upstream MangoWC for Zygone Wayland
License: GPL-3.0-only AND MIT
URL: https://github.com/DreamMaoMao/mango
Source0: runtime.tar.xz
Source1: files.list
ExclusiveArch: aarch64
Conflicts: mango-anland
Requires: bash, procps-ng, util-linux, xorg-x11-server-Xwayland, xkeyboard-config, hwdata
EOF
        if [[ -n "$SONAMES" ]]; then
            printf '%%global __requires_exclude ^(%s)(\\(.*\\))?$\n' "$SONAMES" >> "$SPEC"
        fi
        cat >> "$SPEC" <<'EOF'
%description
Vanilla upstream MangoWC compositor with private wlroots (wayland/drm/libinput
backends) and SceneFX installed under /usr/lib64/zygone-mango without replacing
system Xwayland.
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
        cat > "$ARCH_STAGE/PKGBUILD" <<EOF
pkgname=$PKG_NAME
pkgver=$MANGO_VERSION
pkgrel=1
pkgdesc='Vanilla upstream MangoWC with private wlroots (wayland backend) and SceneFX for Zygone'
arch=(aarch64)
url='https://github.com/DreamMaoMao/mango'
license=(GPL-3.0-only MIT)
depends=(bash glibc cairo pango 'pixman>=0.43' 'libdrm>=2.4.129' libinput seatd systemd-libs
    'wayland>=1.24' 'libxkbcommon>=1.11' libxcb xcb-util-wm xcb-util-errors
    mesa libglvnd libdisplay-info hwdata cjson libpipewire pcre2 xorg-xwayland
    xkeyboard-config procps-ng util-linux)
conflicts=(mango-anland)
provides=(mango)
backup=(etc/mango/config.conf)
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

printf '%s\n' "$MANGO_VERSION" > "$OUTPUT_ROOT/.version"
printf '%s\n' "$MANGO_COMMIT" > "$OUTPUT_ROOT/.source-commit"
chmod -R a+rX "$PAYLOAD_DIR"
chmod a+r "$OUTPUT_ROOT/.version" "$OUTPUT_ROOT/.source-commit"
log "Finished zygone-mango (version=$MANGO_VERSION, commit=$MANGO_COMMIT)"
