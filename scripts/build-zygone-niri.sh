#!/usr/bin/env bash
# Build vanilla upstream Niri + xwayland-satellite for Zygone Wayland (Debian 13 / Ubuntu 26.04 ARM64).
# Produces a single native `zygone-niri` .deb without modifying or replacing system xwayland.
set -euo pipefail

: "${BUILD_TARGET:?BUILD_TARGET is required (ubuntu2604 or debian13)}"
JOBS="${JOBS:-4}"
NIRI_REPO="${NIRI_REPO:-https://github.com/niri-wm/niri.git}"
NIRI_REF="${NIRI_REF:-main}"
SATELLITE_REPO="${SATELLITE_REPO:-https://github.com/Supreeeme/xwayland-satellite.git}"
SATELLITE_REF="${SATELLITE_REF:-main}"
OUTPUT_ROOT="${OUTPUT_ROOT:-/build}"

export LANG=C.UTF-8 LC_ALL=C.UTF-8 GIT_TERMINAL_PROMPT=0 DEBIAN_FRONTEND=noninteractive

die() { printf 'build-zygone-niri: %s\n' "$*" >&2; exit 1; }
log() { printf '\n==> [zygone-niri/%s] %s\n' "$BUILD_TARGET" "$*"; }

[[ "$(uname -m)" == aarch64 ]] || die "Native aarch64 container required"
case "$BUILD_TARGET" in
    ubuntu2604|debian13) ;;
    *) die "Unsupported target for zygone-niri: $BUILD_TARGET (expected ubuntu2604 or debian13)" ;;
esac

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

build_deps=(
    build-essential cmake meson ninja-build pkgconf ccache python3 curl ca-certificates git
    dpkg-dev debhelper fakeroot xz-utils file binutils
    clang libclang-dev libpipewire-0.3-dev libinput-dev libudev-dev libseat-dev
    libdisplay-info-dev libgbm-dev libegl-dev libgles-dev libxkbcommon-dev
    libwayland-dev libpango1.0-dev libcairo2-dev libpixman-1-dev libfontconfig-dev
    libxcb1-dev libxcb-composite0-dev libxcb-randr0-dev libxcb-res0-dev
    libxcb-cursor-dev libx11-xcb-dev libdrm-dev libsystemd-dev wayland-protocols xkb-data
)
if [[ "$BUILD_TARGET" == debian13 ]]; then
    build_deps+=(rustup)
else
    build_deps+=(cargo rustc)
fi

log "Installing build dependencies"
apt-get install -y --no-install-recommends "${build_deps[@]}"

WORK_DIR="$OUTPUT_ROOT/work"
PAYLOAD_DIR="$OUTPUT_ROOT/payload"
mkdir -p "$WORK_DIR/src" "$PAYLOAD_DIR"
export CARGO_HOME="$WORK_DIR/cargo-home"
export CARGO_TARGET_DIR="$WORK_DIR/cargo-target"

if [[ "$BUILD_TARGET" == debian13 ]]; then
    export RUSTUP_HOME="$WORK_DIR/rustup"
    log "Installing stable Rust toolchain via rustup"
    rustup toolchain install stable --profile minimal --no-self-update
    rustup default stable
    cargo_bin="$(rustup which cargo)"
    export PATH="${cargo_bin%/*}:$PATH"
fi

rustc --version
cargo --version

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

NIRI_SRC="$WORK_DIR/src/niri"
SAT_SRC="$WORK_DIR/src/xwayland-satellite"
clone_repo niri "$NIRI_REPO" "$NIRI_REF" "$NIRI_SRC"
clone_repo xwayland-satellite "$SATELLITE_REPO" "$SATELLITE_REF" "$SAT_SRC"

NIRI_COMMIT="$(git -C "$NIRI_SRC" rev-parse HEAD)"
[[ "$NIRI_COMMIT" =~ ^[0-9a-f]{40}$ ]] || die "Invalid niri commit: $NIRI_COMMIT"

cargo_version() {
    python3 - "$1" <<'PY'
import sys, tomllib
with open(sys.argv[1], "rb") as stream:
    data = tomllib.load(stream)
version = data.get("package", {}).get("version")
if not isinstance(version, str):
    version = data.get("workspace", {}).get("package", {}).get("version")
if not isinstance(version, str) or not version:
    raise SystemExit("Cargo version not found")
print(version)
PY
}

NIRI_VERSION="$(cargo_version "$NIRI_SRC/Cargo.toml")"
[[ "$NIRI_VERSION" =~ ^[0-9A-Za-z][0-9A-Za-z.+~_-]*$ ]] || die "Invalid niri version: $NIRI_VERSION"
log "Building vanilla niri $NIRI_VERSION ($NIRI_COMMIT)"

(cd "$NIRI_SRC" && cargo build --release --locked --jobs "$JOBS")
log "Building vanilla xwayland-satellite"
(cd "$SAT_SRC" && cargo build --release --locked --features systemd --jobs "$JOBS")

NIRI_BIN="$CARGO_TARGET_DIR/release/niri"
SAT_BIN="$CARGO_TARGET_DIR/release/xwayland-satellite"
[[ -x "$NIRI_BIN" && -x "$SAT_BIN" ]] || die "Compiled binaries missing"
"$NIRI_BIN" --version

PKG_NAME="zygone-niri"
PKG_VERSION="${NIRI_VERSION}+zygone1"
STAGE="$WORK_DIR/stage/$PKG_NAME"
rm -rf -- "$STAGE"
mkdir -p \
    "$STAGE/DEBIAN" \
    "$STAGE/usr/bin" \
    "$STAGE/etc/niri" \
    "$STAGE/usr/share/wayland-sessions" \
    "$STAGE/usr/share/doc/$PKG_NAME" \
    "$WORK_DIR/metadata/debian"

install -m 0755 "$NIRI_BIN" "$STAGE/usr/bin/niri"
install -m 0755 "$SAT_BIN" "$STAGE/usr/bin/xwayland-satellite"
strip --strip-unneeded "$STAGE/usr/bin/niri" "$STAGE/usr/bin/xwayland-satellite" || true

if [[ -f "$NIRI_SRC/resources/niri-session" ]]; then
    install -m 0755 "$NIRI_SRC/resources/niri-session" "$STAGE/usr/bin/niri-session"
else
    cat > "$STAGE/usr/bin/niri-session" <<'EOF'
#!/bin/sh
exec /usr/bin/niri --session "$@"
EOF
    chmod 0755 "$STAGE/usr/bin/niri-session"
fi

if [[ -f "$NIRI_SRC/resources/default-config.kdl" ]]; then
    install -m 0644 "$NIRI_SRC/resources/default-config.kdl" "$STAGE/etc/niri/config.kdl"
    install -m 0644 "$NIRI_SRC/resources/default-config.kdl" "$STAGE/usr/share/doc/$PKG_NAME/default-config.kdl"
else
    cat > "$STAGE/etc/niri/config.kdl" <<'EOF'
hotkey-overlay {
    skip-at-startup
}
EOF
    chmod 0644 "$STAGE/etc/niri/config.kdl"
fi

if [[ -f "$NIRI_SRC/resources/niri.desktop" ]]; then
    install -m 0644 "$NIRI_SRC/resources/niri.desktop" "$STAGE/usr/share/wayland-sessions/niri.desktop"
else
    cat > "$STAGE/usr/share/wayland-sessions/niri.desktop" <<'EOF'
[Desktop Entry]
Name=Niri
Comment=A scrollable-tiling Wayland compositor
Exec=niri-session
Type=Application
DesktopNames=niri
EOF
    chmod 0644 "$STAGE/usr/share/wayland-sessions/niri.desktop"
fi

{
    [[ -f "$NIRI_SRC/LICENSE" ]] && cat "$NIRI_SRC/LICENSE"
    printf '\n---\n\n'
    [[ -f "$SAT_SRC/LICENSE" ]] && cat "$SAT_SRC/LICENSE"
} > "$STAGE/usr/share/doc/$PKG_NAME/copyright"

cat > "$WORK_DIR/metadata/debian/control" <<EOF
Source: $PKG_NAME
Section: x11
Priority: optional
Maintainer: Droidspaces <build@localhost>

Package: $PKG_NAME
Architecture: arm64
Description: Vanilla upstream Niri and xwayland-satellite for Zygone Wayland
EOF

shlibs_depends="$(cd "$WORK_DIR/metadata" && dpkg-shlibdeps --ignore-missing-info -O \
    "-e$STAGE/usr/bin/niri" "-e$STAGE/usr/bin/xwayland-satellite")"
shlibs_depends="${shlibs_depends#shlibs:Depends=}"
[[ -n "$shlibs_depends" ]] || die "dpkg-shlibdeps produced empty Depends"

cat > "$STAGE/DEBIAN/control" <<EOF
Package: $PKG_NAME
Version: $PKG_VERSION
Architecture: arm64
Section: x11
Priority: optional
Maintainer: Droidspaces <build@localhost>
Provides: niri, xwayland-satellite
Conflicts: niri-anland
Replaces: xwayland-satellite
Depends: $shlibs_depends, xwayland, xkb-data, bash, procps, util-linux, dbus
Recommends: xdg-desktop-portal-gtk
Description: Vanilla upstream Niri + xwayland-satellite for Zygone Wayland ($BUILD_TARGET)
 Built from upstream niri and xwayland-satellite without replacing system Xwayland.
EOF

printf '/etc/niri/config.kdl\n' > "$STAGE/DEBIAN/conffiles"

DEB_PATH="$PAYLOAD_DIR/${PKG_NAME}_${PKG_VERSION}_arm64.deb"
dpkg-deb --root-owner-group -Zxz --build "$STAGE" "$DEB_PATH"
dpkg-deb --contents "$DEB_PATH" >/dev/null
[[ "$(dpkg-deb -f "$DEB_PATH" Package)" == "$PKG_NAME" ]] || die "Unexpected deb Package name"
[[ "$(dpkg-deb -f "$DEB_PATH" Architecture)" == arm64 ]] || die "Unexpected deb Architecture"

for binary in "$STAGE/usr/bin/niri" "$STAGE/usr/bin/xwayland-satellite"; do
    linkage="$(env -u LD_LIBRARY_PATH ldd "$binary")"
    [[ "$linkage" != *'not found'* ]] || die "Missing shared library in $binary: $linkage"
done

printf '%s\n' "$NIRI_VERSION" > "$OUTPUT_ROOT/.version"
printf '%s\n' "$NIRI_COMMIT" > "$OUTPUT_ROOT/.source-commit"
chmod -R a+rX "$PAYLOAD_DIR"
chmod a+r "$OUTPUT_ROOT/.version" "$OUTPUT_ROOT/.source-commit"
log "Built $DEB_PATH (version=$NIRI_VERSION, commit=$NIRI_COMMIT)"
