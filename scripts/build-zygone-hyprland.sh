#!/usr/bin/env bash
# Build vanilla upstream Hyprland stack + xdg-desktop-portal-hyprland for Zygone Wayland
# on Fedora 43/44/45 aarch64. Produces a private-prefix `zygone-hyprland` RPM without
# modifying or replacing system xorg-x11-server-Xwayland.
set -euo pipefail

: "${BUILD_TARGET:?BUILD_TARGET is required (fedora43, fedora44, or fedora45)}"
JOBS="${JOBS:-4}"
HYPRLAND_REF="${HYPRLAND_REF:-}"
XDPH_REF="${XDPH_REF:-}"
OUTPUT_ROOT="${OUTPUT_ROOT:-/build}"

export LANG=C.UTF-8 LC_ALL=C.UTF-8 GIT_TERMINAL_PROMPT=0 GIT_PAGER=cat

die() { printf 'build-zygone-hyprland: %s\n' "$*" >&2; exit 1; }
log() { printf '\n==> [zygone-hyprland/%s] %s\n' "$BUILD_TARGET" "$*"; }

[[ "$(uname -m)" == aarch64 ]] || die "Native aarch64 container required"
case "$BUILD_TARGET" in
    fedora43|fedora44|fedora45) ;;
    *) die "Unsupported target for zygone-hyprland: $BUILD_TARGET (expected fedora43/44/45)" ;;
esac

log "Installing Fedora build dependencies"
dnf install -y --setopt=install_weak_deps=False \
    gcc gcc-c++ make cmake meson ninja-build pkgconf-pkg-config ccache python3 \
    git-core curl ca-certificates patch tar xz unzip zip file binutils \
    rpm-build rpmdevtools cpio util-linux findutils diffutils patchelf xxd \
    pipewire-devel cairo-devel pango-devel libdrm-devel libxkbcommon-devel libuuid-devel \
    libglvnd-devel mesa-libgbm-devel libinput-devel libseat-devel libdisplay-info-devel systemd-devel \
    libxcb-devel xcb-util-wm-devel xcb-util-errors-devel libXcursor-devel libXcomposite-devel \
    libXfixes-devel libXrender-devel libX11-devel wayland-devel wayland-protocols-devel \
    libevdev-devel libei-devel libeis-devel libcanberra-devel sdbus-cpp-devel lcms2-devel \
    lua-devel muParser-devel pixman-devel re2-devel readline-devel \
    tomlplusplus-devel openssl-devel udis86-devel hwdata-devel \
    glslang-devel glm-devel libjpeg-turbo-devel libwebp-devel file-devel libspng-devel \
    librsvg2-devel libjxl-devel libheif-devel libzip-devel pugixml-devel \
    inih-devel qt6-qtbase-devel qt6-qtwayland-devel

WORK_DIR="$OUTPUT_ROOT/work"
PAYLOAD_DIR="$OUTPUT_ROOT/payload"
SOURCE_ROOT="$WORK_DIR/src"
BUILD_ROOT="$WORK_DIR/build"
PREFIX="/usr/lib64/zygone-hyprland"
STAGE="$BUILD_ROOT/stage"
TOOLS="$BUILD_ROOT/tools"
mkdir -p "$WORK_DIR/downloads" "$SOURCE_ROOT" "$BUILD_ROOT" "$STAGE" "$TOOLS" "$PAYLOAD_DIR"

export CCACHE_DIR="$WORK_DIR/ccache"
export CCACHE_BASEDIR="$WORK_DIR"
unset PKG_CONFIG_PATH PKG_CONFIG_LIBDIR CMAKE_PREFIX_PATH LD_LIBRARY_PATH DESTDIR

# Prepare wayland-protocols 1.50 privately in $TOOLS (required by aquamarine 0.16 / Hyprland 0.57+).
WP_VERSION="1.50"
WP_URL="https://deb.debian.org/debian/pool/main/w/wayland-protocols/wayland-protocols_1.50.orig.tar.xz"
WP_SHA256="4460c20cfcf68b994a5ee206ed15fc19ad312f16c96075186e83b0e3f4aa48a5"
WP_ARCHIVE="$WORK_DIR/downloads/wayland-protocols-${WP_VERSION}.tar.xz"
log "Fetching wayland-protocols ${WP_VERSION}"
curl -fL --retry 3 --connect-timeout 30 -o "$WP_ARCHIVE.part" "$WP_URL"
printf '%s  %s\n' "$WP_SHA256" "$WP_ARCHIVE.part" | sha256sum -c -
mv -- "$WP_ARCHIVE.part" "$WP_ARCHIVE"
mkdir -p "$SOURCE_ROOT/wayland-protocols"
tar -xf "$WP_ARCHIVE" -C "$SOURCE_ROOT/wayland-protocols" --strip-components=1
meson setup "$BUILD_ROOT/wayland-protocols" "$SOURCE_ROOT/wayland-protocols" \
    --prefix="$TOOLS" --libdir=lib --wrap-mode=nodownload -Dtests=false
meson compile -C "$BUILD_ROOT/wayland-protocols" -j "$JOBS"
meson install -C "$BUILD_ROOT/wayland-protocols" --no-rebuild

declare -A REPO_URLS=(
    [hyprwayland-scanner]="https://github.com/hyprwm/hyprwayland-scanner.git"
    [hyprland-protocols]="https://github.com/hyprwm/hyprland-protocols.git"
    [hyprutils]="https://github.com/hyprwm/hyprutils.git"
    [hyprlang]="https://github.com/hyprwm/hyprlang.git"
    [hyprgraphics]="https://github.com/hyprwm/hyprgraphics.git"
    [hyprwire]="https://github.com/hyprwm/hyprwire.git"
    [hyprcursor]="https://github.com/hyprwm/hyprcursor.git"
    [glaze]="https://github.com/stephenberry/glaze.git"
    [aquamarine]="https://github.com/hyprwm/aquamarine.git"
    [hyprland]="https://github.com/hyprwm/Hyprland.git"
    [xdg-desktop-portal-hyprland]="https://github.com/hyprwm/xdg-desktop-portal-hyprland.git"
)

declare -A REPO_REVS=(
    [hyprwayland-scanner]="62e62c1ca23da17612c6890d4ad2064f575643db"
    [hyprland-protocols]="cd1aba6bd78775825eb230b3a4274c48b6705eb7"
    [hyprutils]="73d41c6ad7ca5a13b059ac31980731afbfc825a3"
    [hyprlang]="9508458be316a0d70d37ebed1ab725ccd10411ff"
    [hyprgraphics]="ade4ef0a887d2740efb9c9af2ddb175633365e1b"
    [hyprwire]="a546e42d45e161682f729ebf52375bd4800d7041"
    [hyprcursor]="2dda8586322cfc7c03532687de248ee851a49738"
    [glaze]="b518eec7a22e56ffa238b072c07f47efa7cea97f"
    [aquamarine]="b77d67648336223a6c8fb88844ae316e7b72b574"
    [hyprland]="${HYPRLAND_REF:-11cbc6c577b84ffb1edf4df3fc5b6128c3ae6947}"
    [xdg-desktop-portal-hyprland]="${XDPH_REF:-01e13c0a027a2d177df4dead76ac9d069e2cc8e6}"
)

declare -A RESOLVED_COMMITS=()
for name in hyprwayland-scanner hyprland-protocols hyprutils hyprlang hyprgraphics \
    hyprwire hyprcursor glaze aquamarine hyprland xdg-desktop-portal-hyprland; do
    url="${REPO_URLS[$name]}"
    rev="${REPO_REVS[$name]}"
    dest="$SOURCE_ROOT/$name"
    log "Cloning $name ($rev)"
    git init --quiet "$dest"
    git -C "$dest" remote add origin "$url"
    git -C "$dest" fetch --quiet --depth=1 origin "$rev"
    git -C "$dest" checkout --quiet --detach FETCH_HEAD
    RESOLVED_COMMITS[$name]="$(git -C "$dest" rev-parse HEAD)"
done

HYPRLAND_COMMIT="${RESOLVED_COMMITS[hyprland]}"
[[ "$HYPRLAND_COMMIT" =~ ^[0-9a-f]{40}$ ]] || die "Invalid Hyprland commit: $HYPRLAND_COMMIT"

HYPRLAND_VERSION=""
if [[ -f "$SOURCE_ROOT/hyprland/VERSION" ]]; then
    HYPRLAND_VERSION="$(tr -d '[:space:]' < "$SOURCE_ROOT/hyprland/VERSION")"
fi
if [[ ! "$HYPRLAND_VERSION" =~ ^[0-9][0-9A-Za-z.+~_]*$ ]]; then
    HYPRLAND_VERSION="0.0.git.${HYPRLAND_COMMIT:0:12}"
fi
log "Building vanilla Hyprland $HYPRLAND_VERSION ($HYPRLAND_COMMIT)"

if [[ "$BUILD_TARGET" == fedora43 ]]; then
    # Fedora 43's libstdc++ predates C++23 std::ranges::starts_with and std::string_view::subview.
    python3 - "$SOURCE_ROOT/hyprland" <<'PY_F43_COMPAT'
import pathlib, sys
root = pathlib.Path(sys.argv[1])
misc = root / "src/helpers/MiscFunctions.cpp"
text = misc.read_text()
old = "std::ranges::starts_with(str_view, prefixes)"
new = "(std::ranges::mismatch(str_view, prefixes).in2 == prefixes.end())"
if old in text:
    misc.write_text(text.replace(old, new, 1))
s1 = root / "src/ipc/s1/S1.cpp"
text = s1.read_text()
old = "request.subview(i, 2)"
new = "std::string_view(request).substr(i, 2)"
if old in text:
    s1.write_text(text.replace(old, new, 1))
PY_F43_COMPAT
fi

# hyprutils >= 0.14 marks CSharedPointer::operator bool() explicit.
python3 - "$SOURCE_ROOT/xdg-desktop-portal-hyprland" <<'PY_XDPH_COMPAT'
import pathlib, sys
root = pathlib.Path(sys.argv[1])
patches = [
    ("src/portals/Screencopy.cpp", "return m_sState.toplevel;", "return static_cast<bool>(m_sState.toplevel);"),
    ("src/shared/ToplevelManager.cpp", "(uintptr_t)m_pManager,", "(uintptr_t)m_pManager.get(),"),
]
for rel, old, new in patches:
    path = root / rel
    if path.is_file():
        text = path.read_text()
        if old in text:
            path.write_text(text.replace(old, new, 1))
PY_XDPH_COMPAT

export PATH="$TOOLS/bin:$STAGE$PREFIX/bin:$PATH"
export PKG_CONFIG_PATH="$TOOLS/lib/pkgconfig:$TOOLS/share/pkgconfig:$STAGE$PREFIX/lib/pkgconfig:$STAGE$PREFIX/share/pkgconfig"
export CMAKE_PREFIX_PATH="$TOOLS:$STAGE$PREFIX"
export LD_LIBRARY_PATH="$STAGE$PREFIX/lib"
export GIT_COMMIT_HASH="$HYPRLAND_COMMIT"
export GIT_TAG="v${HYPRLAND_VERSION}"

# Build host tools into $TOOLS.
cmake -S "$SOURCE_ROOT/hyprwayland-scanner" -B "$BUILD_ROOT/hyprwayland-scanner" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$TOOLS" -DCMAKE_INSTALL_BINDIR=bin -DCMAKE_INSTALL_LIBDIR=lib
cmake --build "$BUILD_ROOT/hyprwayland-scanner" --parallel "$JOBS"
cmake --install "$BUILD_ROOT/hyprwayland-scanner"

cmake -S "$SOURCE_ROOT/hyprland-protocols" -B "$BUILD_ROOT/hyprland-protocols" -G Ninja \
    -DCMAKE_INSTALL_PREFIX="$TOOLS" -DCMAKE_INSTALL_LIBDIR=lib -DCMAKE_INSTALL_DATADIR=share
cmake --build "$BUILD_ROOT/hyprland-protocols" --parallel "$JOBS"
cmake --install "$BUILD_ROOT/hyprland-protocols"

stage_pc() {
    local pc
    while IFS= read -r -d '' pc; do
        sed -i "s|=$PREFIX|=$STAGE$PREFIX|g" "$pc"
    done < <(find "$STAGE$PREFIX" -name '*.pc' -print0)
}

# Build vanilla Hyprland stack into $PREFIX (aquamarine builds native Wayland backend by default).
for name in hyprutils hyprlang hyprgraphics hyprwire hyprcursor glaze aquamarine hyprland xdg-desktop-portal-hyprland; do
    log "Configuring and building $name"
    args=(
        -S "$SOURCE_ROOT/$name"
        -B "$BUILD_ROOT/$name"
        -G Ninja
        -DCMAKE_BUILD_TYPE=Release
        -DCMAKE_INSTALL_PREFIX="$PREFIX"
        -DCMAKE_INSTALL_LIBDIR=lib
        -DCMAKE_INSTALL_LIBEXECDIR=libexec
        -DCMAKE_INSTALL_INCLUDEDIR=include
        -DFETCHCONTENT_FULLY_DISCONNECTED=ON
        -DBUILD_TESTING=OFF
        "-DCMAKE_INSTALL_RPATH=$PREFIX/lib"
        "-DCMAKE_BUILD_RPATH=$STAGE$PREFIX/lib"
    )
    if [[ "$name" == aquamarine || "$name" == hyprland || "$name" == xdg-desktop-portal-hyprland ]]; then
        args+=("-Dhyprwayland-scanner_DIR=$TOOLS/lib/cmake/hyprwayland-scanner")
    fi
    if [[ "$name" == glaze ]]; then
        args+=(-Dglaze_BUILD_TESTS=OFF -Dglaze_BUILD_EXAMPLES=OFF)
    fi
    if [[ "$name" == hyprland ]]; then
        args+=(-DNO_HYPRPM=OFF -DBUILD_HYPRTESTER=OFF -DCMAKE_DISABLE_PRECOMPILE_HEADERS=ON)
    fi
    cmake "${args[@]}"
    cmake --build "$BUILD_ROOT/$name" --parallel "$JOBS"
    DESTDIR="$STAGE" cmake --install "$BUILD_ROOT/$name"
    stage_pc
done

# Stage final RPM payload tree.
PACKAGE="$BUILD_ROOT/runtime"
rm -rf -- "$PACKAGE"
mkdir -p "$PACKAGE"
for name in hyprutils hyprlang hyprgraphics hyprwire hyprcursor glaze aquamarine hyprland xdg-desktop-portal-hyprland; do
    DESTDIR="$PACKAGE" cmake --install "$BUILD_ROOT/$name"
done

# Locate xdg-desktop-portal-hyprland binary under private prefix.
XDPH_BIN=""
for candidate in \
    "$PACKAGE$PREFIX/libexec/xdg-desktop-portal-hyprland" \
    "$PACKAGE$PREFIX/lib/xdg-desktop-portal-hyprland" \
    "$PACKAGE$PREFIX/bin/xdg-desktop-portal-hyprland"; do
    if [[ -x "$candidate" ]]; then
        XDPH_BIN="${candidate#"$PACKAGE"}"
        break
    fi
done
[[ -n "$XDPH_BIN" ]] || die "xdg-desktop-portal-hyprland binary not found in staged install"

mkdir -p \
    "$PACKAGE/usr/bin" \
    "$PACKAGE/usr/libexec" \
    "$PACKAGE/usr/share/xdg-desktop-portal/portals" \
    "$PACKAGE/usr/share/dbus-1/services" \
    "$PACKAGE/usr/share/wayland-sessions"

write_wrapper() {
    local target="$1" binary="$2"
    cat > "$target" <<EOF
#!/bin/sh
export LD_LIBRARY_PATH="$PREFIX/lib\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}"
exec "$binary" "\$@"
EOF
    chmod 0755 "$target"
}

[[ -x "$PACKAGE$PREFIX/bin/Hyprland" ]] || die "Missing $PREFIX/bin/Hyprland"
[[ -x "$PACKAGE$PREFIX/bin/hyprctl" ]] || die "Missing $PREFIX/bin/hyprctl"
write_wrapper "$PACKAGE/usr/bin/Hyprland" "$PREFIX/bin/Hyprland"
write_wrapper "$PACKAGE/usr/bin/hyprctl" "$PREFIX/bin/hyprctl"
if [[ -x "$PACKAGE$PREFIX/bin/start-hyprland" ]]; then
    write_wrapper "$PACKAGE/usr/bin/start-hyprland" "$PREFIX/bin/start-hyprland"
fi
if [[ -x "$PACKAGE$PREFIX/bin/hyprpm" ]]; then
    write_wrapper "$PACKAGE/usr/bin/hyprpm" "$PREFIX/bin/hyprpm"
fi
if [[ -x "$PACKAGE$PREFIX/bin/hyprland-share-picker" ]]; then
    write_wrapper "$PACKAGE/usr/bin/hyprland-share-picker" "$PREFIX/bin/hyprland-share-picker"
fi
write_wrapper "$PACKAGE/usr/libexec/xdg-desktop-portal-hyprland" "$XDPH_BIN"

if [[ -f "$PACKAGE$PREFIX/share/xdg-desktop-portal/portals/hyprland.portal" ]]; then
    install -m 0644 "$PACKAGE$PREFIX/share/xdg-desktop-portal/portals/hyprland.portal" \
        "$PACKAGE/usr/share/xdg-desktop-portal/portals/hyprland.portal"
else
    cat > "$PACKAGE/usr/share/xdg-desktop-portal/portals/hyprland.portal" <<'EOF'
[portal]
DBusName=org.freedesktop.impl.portal.desktop.hyprland
Interfaces=org.freedesktop.impl.portal.Screenshot;org.freedesktop.impl.portal.ScreenCast;org.freedesktop.impl.portal.GlobalShortcuts;
UseIn=Hyprland;
EOF
    chmod 0644 "$PACKAGE/usr/share/xdg-desktop-portal/portals/hyprland.portal"
fi

cat > "$PACKAGE/usr/share/dbus-1/services/org.freedesktop.impl.portal.desktop.hyprland.service" <<'EOF'
[D-BUS Service]
Name=org.freedesktop.impl.portal.desktop.hyprland
Exec=/usr/libexec/xdg-desktop-portal-hyprland
EOF
chmod 0644 "$PACKAGE/usr/share/dbus-1/services/org.freedesktop.impl.portal.desktop.hyprland.service"

cat > "$PACKAGE/usr/share/wayland-sessions/hyprland.desktop" <<'EOF'
[Desktop Entry]
Name=Hyprland
Comment=An intelligent dynamic tiling Wayland compositor
Exec=/usr/bin/Hyprland
Type=Application
DesktopNames=Hyprland
EOF
chmod 0644 "$PACKAGE/usr/share/wayland-sessions/hyprland.desktop"

# Collect upstream licenses.
for name in hyprutils hyprlang hyprgraphics hyprwire hyprcursor glaze aquamarine hyprland xdg-desktop-portal-hyprland; do
    while IFS= read -r -d '' file; do
        install -Dm0644 "$file" "$PACKAGE/usr/share/licenses/zygone-hyprland/$name/${file##*/}"
    done < <(find "$SOURCE_ROOT/$name" -maxdepth 1 -type f \( -iname 'LICENSE*' -o -iname 'COPYING*' \) -print0)
done

# Fix RPATH and verify ELF linkage.
while IFS= read -r -d '' file; do
    [[ "$(head -c 4 "$file")" == $'\x7fELF' ]] || continue
    patchelf --set-rpath "$PREFIX/lib" "$file"
    linkage="$(env LD_LIBRARY_PATH="$PACKAGE$PREFIX/lib" ldd "$file")"
    [[ "$linkage" != *'not found'* ]] || die "Unresolved shared library in $file: $linkage"
done < <(find "$PACKAGE$PREFIX" -type f -print0)

# Build native aarch64 RPM.
PKG_NAME="zygone-hyprland"
RPM_TOP="$WORK_DIR/rpm/$PKG_NAME"
mkdir -p "$RPM_TOP"/{SPECS,SOURCES,BUILD,BUILDROOT,RPMS,SRPMS}
tar -cJf "$RPM_TOP/SOURCES/runtime.tar.xz" -C "$PACKAGE" .

python3 - "$PACKAGE" "$RPM_TOP/SOURCES/files.list" <<'PY'
from pathlib import Path
import sys

stage, output = map(Path, sys.argv[1:])
standard = {
    "/", "/etc", "/etc/xdg", "/usr", "/usr/bin", "/usr/lib", "/usr/lib64", "/usr/libexec",
    "/usr/share", "/usr/share/doc", "/usr/share/licenses", "/usr/share/applications",
    "/usr/share/wayland-sessions", "/usr/share/dbus-1", "/usr/share/dbus-1/services",
    "/usr/lib/systemd", "/usr/lib/systemd/user",
    "/usr/share/xdg-desktop-portal", "/usr/share/xdg-desktop-portal/portals",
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

SONAMES="$(find "$PACKAGE$PREFIX" -type f -name '*.so*' -exec readelf -d {} \; 2>/dev/null \
    | sed -n 's/.*(SONAME).*\[\(.*\)\].*/\1/p' | sort -u | sed 's/[.]/\\./g' | paste -sd '|')"

SPEC="$RPM_TOP/SPECS/$PKG_NAME.spec"
cat > "$SPEC" <<EOF
%global debug_package %{nil}
%global _build_id_links none
%global __strip /usr/bin/true
%global __provides_exclude_from ^/usr/lib64/zygone-hyprland/.*$
Name: $PKG_NAME
Version: $HYPRLAND_VERSION
Release: 1.zygone%{?dist}
Summary: Vanilla upstream Hyprland stack for Zygone Wayland
License: BSD-3-Clause AND MIT
URL: https://github.com/hyprwm/Hyprland
Source0: runtime.tar.xz
Source1: files.list
ExclusiveArch: aarch64
Conflicts: hyprland-anland
Requires: bash, procps-ng, util-linux, dbus, xkeyboard-config, xorg-x11-server-Xwayland, xdg-desktop-portal
EOF
if [[ -n "$SONAMES" ]]; then
    printf '%%global __requires_exclude ^(%s)(\\(.*\\))?$\n' "$SONAMES" >> "$SPEC"
fi
cat >> "$SPEC" <<'EOF'
%description
Vanilla upstream Hyprland compositor stack and xdg-desktop-portal-hyprland
installed under /usr/lib64/zygone-hyprland without replacing system Xwayland.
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

printf '%s\n' "$HYPRLAND_VERSION" > "$OUTPUT_ROOT/.version"
printf '%s\n' "$HYPRLAND_COMMIT" > "$OUTPUT_ROOT/.source-commit"
chmod -R a+rX "$PAYLOAD_DIR"
chmod a+r "$OUTPUT_ROOT/.version" "$OUTPUT_ROOT/.source-commit"
log "Built $RPM_PATH (version=$HYPRLAND_VERSION, commit=$HYPRLAND_COMMIT)"
