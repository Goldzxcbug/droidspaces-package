#!/usr/bin/env bash
set -euo pipefail

# 在目标 ARM64 发行版容器内原生编译并打包 Mission Center。
# 支持现代原生动态链接目标（debian13、ubuntu2510、ubuntu2604、fedora43、fedora44、fedora45、arch）。

: "${BUILD_TARGET:?缺少 BUILD_TARGET}"
: "${MC_REPO:?缺少 MC_REPO}"
: "${MC_COMMIT:?缺少 MC_COMMIT}"
: "${MC_VERSION:?缺少 MC_VERSION}"
: "${MC_BASE_VERSION:?缺少 MC_BASE_VERSION}"

readonly RUST_TOOLCHAIN="${RUST_TOOLCHAIN:-1.100.1}"
readonly JOBS="${JOBS:-$(nproc)}"
readonly OUTPUT_ROOT="${OUTPUT_ROOT:-/build}"
readonly CARGO_CACHE_DIR="${CARGO_CACHE_DIR:-/cargo-cache}"
readonly SRC_DIR="/tmp/mission-center"
readonly BUILD_DIR="$SRC_DIR/_build"
readonly STAGE_DIR="/tmp/mission-center-stage"
readonly PKG_DIR="$OUTPUT_ROOT/packages"

log() {
  printf '[mission-center:%s] %s\n' "$BUILD_TARGET" "$*"
}

die() {
  printf '[mission-center:%s] error: %s\n' "$BUILD_TARGET" "$*" >&2
  exit 1
}

[[ "$(uname -m)" == aarch64 ]] || die "必须在原生 aarch64 容器内运行，当前架构：$(uname -m)"

install_build_deps() {
  case "$BUILD_TARGET" in
    ubuntu2510|ubuntu2604|debian13)
      # shellcheck disable=SC1091
      source /run/retry-apt-update.sh
      if [[ "$BUILD_TARGET" == ubuntu* ]]; then
        configure_ubuntu_apt_https
      fi
      retry_apt_update
      local -a deb_pkgs=(
        binutils
        build-essential
        ca-certificates
        cmake
        curl
        desktop-file-utils
        dpkg-dev
        fakeroot
        file
        gettext
        gir1.2-adw-1
        gir1.2-gtk-4.0
        git
        libadwaita-1-dev
        libdbus-1-dev
        libdrm-dev
        libgbm-dev
        libudev-dev
        lld
        meson
        ninja-build
        patch
        pkg-config
        python3
        python3-gi
        xz-utils
      )
      if [[ "$BUILD_TARGET" == ubuntu2604 ]]; then
        deb_pkgs+=(blueprint-compiler)
      fi
      DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${deb_pkgs[@]}"
      ;;
    fedora43|fedora44|fedora45)
      local -a rpm_pkgs=(
        ca-certificates
        cmake
        curl
        desktop-file-utils
        file
        findutils
        gcc
        gcc-c++
        gettext
        git
        gobject-introspection
        libadwaita-devel
        dbus-devel
        libdrm-devel
        mesa-libgbm-devel
        systemd-devel
        lld
        make
        meson
        ninja-build
        patch
        pkgconfig
        python3
        python3-gobject-base
        rpm-build
        rpmdevtools
        tar
        xz
      )
      if [[ "$BUILD_TARGET" != fedora43 ]]; then
        rpm_pkgs+=(blueprint-compiler)
      fi
      dnf install -y --setopt=install_weak_deps=False "${rpm_pkgs[@]}"
      ;;
    arch)
      pacman -Syu --noconfirm
      pacman -S --noconfirm --needed \
        base-devel \
        blueprint-compiler \
        ca-certificates \
        cmake \
        curl \
        dbus \
        desktop-file-utils \
        file \
        gettext \
        git \
        libadwaita \
        libdrm \
        lld \
        mesa \
        meson \
        ninja \
        patch \
        pkgconf \
        python \
        python-gobject \
        sudo \
        systemd-libs
      ;;
    *)
      die "不支持的原生构建目标：$BUILD_TARGET"
      ;;
  esac

  if ! command -v python >/dev/null 2>&1; then
    ln -sf "$(command -v python3)" /usr/local/bin/python
  fi
}

install_blueprint_compiler_if_needed() {
  case "$BUILD_TARGET" in
    debian13|ubuntu2510|fedora43) ;;
    *) return 0 ;;
  esac

  local bp_ver="0.22.2"
  local bp_mm="${bp_ver%.*}"
  local bp_sha="231d72efbac931c235ac3e022fe94982095c20d88721d9a8dcf60152f2017e07"
  local bp_work="/tmp/blueprint-compiler-build"
  local bp_tar="$bp_work/blueprint-compiler-${bp_ver}.tar.xz"

  log "安装 blueprint-compiler ${bp_ver}（满足 Mission Center >= 0.19.0 构建要求）"
  rm -rf "$bp_work"
  mkdir -p "$bp_work"
  curl -fsSL --retry 5 --retry-delay 3 \
    "https://download.gnome.org/sources/blueprint-compiler/${bp_mm}/blueprint-compiler-${bp_ver}.tar.xz" \
    -o "$bp_tar"
  printf '%s  %s\n' "$bp_sha" "$bp_tar" | sha256sum -c -
  tar -xf "$bp_tar" -C "$bp_work"
  meson setup "$bp_work/build" "$bp_work/blueprint-compiler-${bp_ver}" \
    --prefix=/usr --buildtype=release
  ninja -C "$bp_work/build" install
  rm -rf "$bp_work"
  blueprint-compiler --version
}

install_rust_toolchain() {
  export RUSTUP_HOME="/tmp/rustup"
  export CARGO_HOME="/tmp/cargo"
  mkdir -p "$RUSTUP_HOME" "$CARGO_HOME" "$CARGO_CACHE_DIR"

  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs \
    | sh -s -- --profile=minimal --default-toolchain="$RUST_TOOLCHAIN" -y --no-modify-path

  export PATH="$CARGO_HOME/bin:$PATH"
  rustc --version
  cargo --version
}

checkout_source() {
  rm -rf "$SRC_DIR"
  git init --quiet "$SRC_DIR"
  git -C "$SRC_DIR" remote add origin "$MC_REPO"
  git -C "$SRC_DIR" fetch --quiet --depth=1 origin "$MC_COMMIT"
  git -C "$SRC_DIR" checkout --quiet --detach FETCH_HEAD
  [[ "$(git -C "$SRC_DIR" rev-parse HEAD)" == "$MC_COMMIT" ]] || die "源码提交校验失败"

  git -C "$SRC_DIR" submodule update --init --recursive --depth=1
  log "源码与子模块检出完成：$(git -C "$SRC_DIR" rev-parse --short HEAD)"
}

apply_distro_compat_patches() {
  case "$BUILD_TARGET" in
    ubuntu2510|fedora43)
      log "应用 GNOME 49 / libadwaita 1.8 特性兼容补丁（不改上游源码仓库）"
      python3 - "$SRC_DIR" <<'PY'
import pathlib, sys

src = pathlib.Path(sys.argv[1])
for rel in ("Cargo.toml", "subprojects/graph-widget/Cargo.toml"):
    p = src / rel
    if not p.is_file():
        continue
    text = p.read_text(encoding="utf-8")
    text = text.replace('"v1_9"', '"v1_8"')
    text = text.replace('"gnome_50"', '"gnome_48"')
    text = text.replace('"v4_22"', '"v4_20"')
    p.write_text(text, encoding="utf-8")
PY
      ;;
    debian13)
      log "应用 Debian 13（GTK 4.18 / libadwaita 1.7）特性与快捷键对话框兼容补丁"
      python3 - "$SRC_DIR" <<'PY'
import pathlib, re, sys

src = pathlib.Path(sys.argv[1])
for rel in ("Cargo.toml", "subprojects/graph-widget/Cargo.toml"):
    p = src / rel
    if not p.is_file():
        continue
    text = p.read_text(encoding="utf-8")
    text = text.replace('"v1_9"', '"v1_7"')
    text = text.replace('"v1_8"', '"v1_7"')
    text = text.replace('"gnome_50"', '"gnome_48"')
    text = text.replace('"v4_22"', '"v4_18"')
    text = text.replace('"v4_20"', '"v4_18"')
    p.write_text(text, encoding="utf-8")

app_rs = src / "src/application.rs"
app_text = app_rs.read_text(encoding="utf-8")
if "adw::ShortcutsDialog" not in app_text:
    raise SystemExit("src/application.rs missing adw::ShortcutsDialog")
app_rs.write_text(
    app_text.replace("adw::ShortcutsDialog", "adw::PreferencesDialog"),
    encoding="utf-8",
)

blp = src / "resources/ui/keyboard_shortcuts.blp"
blp_text = blp.read_text(encoding="utf-8")
title_match = re.search(r'Adw\.ShortcutsDialog\s+keyboard_shortcuts\s*\{\s*title:\s*([^;]+);', blp_text)
dialog_title = title_match.group(1).strip() if title_match else '_("Keyboard Shortcuts")'

sections = []
pos = 0
while True:
    m = re.search(r'Adw\.ShortcutsSection\s*\{', blp_text[pos:])
    if not m:
        break
    start = pos + m.end()
    depth = 1
    i = start
    while i < len(blp_text) and depth > 0:
        if blp_text[i] == '{':
            depth += 1
        elif blp_text[i] == '}':
            depth -= 1
        i += 1
    body = blp_text[start:i - 1]
    pos = i

    sec_title_m = re.search(r'title:\s*([^;]+);', body)
    sec_title = sec_title_m.group(1).strip() if sec_title_m else '""'
    items = []
    for item_m in re.finditer(r'Adw\.ShortcutsItem\s*\{([^}]*)\}', body, re.S):
        item_body = item_m.group(1)
        props = {}
        for key in ("title", "subtitle", "accelerator"):
            pm = re.search(rf'\b{key}:\s*([^;]+);', item_body)
            if pm:
                props[key] = pm.group(1).strip()
        if props:
            items.append(props)
    sections.append((sec_title, items))

if not sections:
    raise SystemExit("keyboard_shortcuts.blp missing Adw.ShortcutsSection blocks")

out = [
    "using Gtk 4.0;",
    "using Adw 1;",
    "",
    "Adw.PreferencesDialog keyboard_shortcuts {",
    f"  title: {dialog_title};",
    "",
    "  Adw.PreferencesPage {",
]
for sec_title, items in sections:
    out.extend([
        "    Adw.PreferencesGroup {",
        f"      title: {sec_title};",
        "",
        "      Box {",
        "        margin-top: 5;",
        "        margin-bottom: 5;",
        "        margin-start: 5;",
        "        orientation: vertical;",
        "        spacing: 7;",
        "",
    ])
    for props in items:
        out.append("        ShortcutsShortcut {")
        for key in ("title", "subtitle", "accelerator"):
            if key in props:
                out.append(f"          {key}: {props[key]};")
        out.append("        }")
    out.extend([
        "      }",
        "    }",
    ])
out.extend([
    "  }",
    "}",
    "",
])
blp.write_text("\n".join(out), encoding="utf-8")
PY
      ;;
    *)
      ;;
  esac
}

build_and_stage() {
  rm -rf "$BUILD_DIR" "$STAGE_DIR"
  mkdir -p "$STAGE_DIR" "$CARGO_CACHE_DIR"

  # 通过环境变量覆盖 codegen-units 以跑满多核，零源码改动。
  export CARGO_PROFILE_RELEASE_CODEGEN_UNITS="${CARGO_PROFILE_RELEASE_CODEGEN_UNITS:-16}"
  export CARGO_BUILD_JOBS="$JOBS"
  export CARGO_NET_RETRY=10
  export LANG=C.UTF-8
  export LC_ALL=C.UTF-8

  log "配置 Meson 构建目录（version=$MC_VERSION）"
  meson setup "$BUILD_DIR" "$SRC_DIR" \
    --prefix=/usr \
    --buildtype=release \
    -Dversion="$MC_VERSION"

  # 复用持久化 Cargo 缓存目录，避免每次重新下载 crates。
  mkdir -p "$BUILD_DIR/subprojects/magpie"
  rm -rf "$BUILD_DIR/cargo-home" "$BUILD_DIR/subprojects/magpie/cargo-home"
  ln -s "$CARGO_CACHE_DIR" "$BUILD_DIR/cargo-home"
  ln -s "$CARGO_CACHE_DIR" "$BUILD_DIR/subprojects/magpie/cargo-home"

  log "开始编译 Mission Center 与 Magpie（jobs=$JOBS, codegen-units=$CARGO_PROFILE_RELEASE_CODEGEN_UNITS）"
  ninja -C "$BUILD_DIR" -j "$JOBS"

  log "安装到临时打包根目录：$STAGE_DIR"
  DESTDIR="$STAGE_DIR" ninja -C "$BUILD_DIR" install

  # 避免把运行期生成的 gschemas.compiled 打包进系统包，防止与系统 glib 冲突。
  rm -f "$STAGE_DIR/usr/share/glib-2.0/schemas/gschemas.compiled"

  # 验证核心产物完整存在且为 aarch64 ELF。
  local bin
  for bin in "$STAGE_DIR/usr/bin/missioncenter" "$STAGE_DIR/usr/bin/missioncenter-magpie"; do
    [[ -x "$bin" ]] || die "缺少可执行文件：$bin"
    file "$bin" | grep -q 'ARM aarch64' || die "二进制不是 aarch64：$bin"
    strip --strip-unneeded "$bin" || true
  done

  for required in \
    "$STAGE_DIR/usr/share/applications/io.missioncenter.MissionCenter.desktop" \
    "$STAGE_DIR/usr/share/glib-2.0/schemas/io.missioncenter.MissionCenter.gschema.xml" \
    "$STAGE_DIR/usr/share/missioncenter/missioncenter.gresource" \
    "$STAGE_DIR/usr/share/missioncenter/hw.db"; do
    [[ -f "$required" ]] || die "缺少安装文件：$required"
  done

  # 随包附带 GPL-3.0 许可证与容器适配说明。
  install -d "$STAGE_DIR/usr/share/doc/mission-center"
  install -m 0644 "$SRC_DIR/COPYING" "$STAGE_DIR/usr/share/doc/mission-center/COPYING"
  if [[ -f "$SRC_DIR/CONTAINER_COMPAT.md" ]]; then
    install -m 0644 "$SRC_DIR/CONTAINER_COMPAT.md" "$STAGE_DIR/usr/share/doc/mission-center/CONTAINER_COMPAT.md"
  fi
}

package_deb() {
  local short_sha deb_version deb_root shlib_work shlibs_depends installed_size deb_file
  short_sha="${MC_COMMIT:0:7}"
  # 仅使用 GitHub Release 不会改写的字符（避免 + / ~ 被静默替换为 .）。
  deb_version="${MC_BASE_VERSION}.droidspaces.${short_sha}-1.${BUILD_TARGET}"
  deb_root="/tmp/mission-center-deb"
  shlib_work="/tmp/mission-center-shlibdeps"

  rm -rf "$deb_root" "$shlib_work"
  mkdir -p "$deb_root/DEBIAN" "$shlib_work/debian" "$PKG_DIR"
  cp -a "$STAGE_DIR/." "$deb_root/"

  # 构造最小 debian/control 供 dpkg-shlibdeps 解析运行期共享库依赖。
  cat > "$shlib_work/debian/control" <<'CONTROL'
Source: mission-center
Section: utils
Priority: optional
Maintainer: Droidspaces Packaging <noreply@github.com>

Package: mission-center
Architecture: arm64
Description: Monitor system resource usage (Droidspaces container edition)
CONTROL

  shlibs_depends="$(
    cd "$shlib_work"
    dpkg-shlibdeps -O \
      "$deb_root/usr/bin/missioncenter" \
      "$deb_root/usr/bin/missioncenter-magpie" \
      | sed -n 's/^shlibs:Depends=//p'
  )"
  [[ -n "$shlibs_depends" ]] || die "dpkg-shlibdeps 未能解析到运行期依赖"
  log "解析到运行期共享库依赖：$shlibs_depends"

  installed_size="$(du -sk "$deb_root/usr" | awk '{print $1}')"

  cat > "$deb_root/DEBIAN/control" <<EOF
Package: mission-center
Version: ${deb_version}
Architecture: arm64
Maintainer: Droidspaces Packaging <noreply@github.com>
Section: utils
Priority: optional
Installed-Size: ${installed_size}
Depends: ${shlibs_depends}, hicolor-icon-theme, adwaita-icon-theme
Recommends: dmidecode, mesa-utils, vulkan-tools
Provides: missioncenter
Conflicts: missioncenter
Replaces: missioncenter
Homepage: https://github.com/Goldzxcbug/mission-center
Description: Monitor CPU, Memory, Disk, Network, GPU, Battery and NPU usage
 Mission Center is a GTK4 / libadwaita system monitor powered by Magpie.
 This Droidspaces build includes container and Android ARM64 SoC hardware
 compatibility fallbacks (Qualcomm Adreno KGSL, UFS/loop rootfs disks,
 sysfs Wi-Fi/thermal, Android power_supply and Hexagon NPU).
EOF

  cat > "$deb_root/DEBIAN/postinst" <<'POSTINST'
#!/bin/sh
set -e
if command -v glib-compile-schemas >/dev/null 2>&1 && [ -d /usr/share/glib-2.0/schemas ]; then
  glib-compile-schemas /usr/share/glib-2.0/schemas >/dev/null 2>&1 || true
fi
if command -v update-desktop-database >/dev/null 2>&1 && [ -d /usr/share/applications ]; then
  update-desktop-database -q /usr/share/applications >/dev/null 2>&1 || true
fi
if command -v gtk-update-icon-cache >/dev/null 2>&1 && [ -d /usr/share/icons/hicolor ]; then
  gtk-update-icon-cache -q -t -f /usr/share/icons/hicolor >/dev/null 2>&1 || true
fi
POSTINST

  cat > "$deb_root/DEBIAN/postrm" <<'POSTRM'
#!/bin/sh
set -e
if command -v glib-compile-schemas >/dev/null 2>&1 && [ -d /usr/share/glib-2.0/schemas ]; then
  glib-compile-schemas /usr/share/glib-2.0/schemas >/dev/null 2>&1 || true
fi
if command -v update-desktop-database >/dev/null 2>&1 && [ -d /usr/share/applications ]; then
  update-desktop-database -q /usr/share/applications >/dev/null 2>&1 || true
fi
if command -v gtk-update-icon-cache >/dev/null 2>&1 && [ -d /usr/share/icons/hicolor ]; then
  gtk-update-icon-cache -q -t -f /usr/share/icons/hicolor >/dev/null 2>&1 || true
fi
POSTRM

  chmod 0755 "$deb_root/DEBIAN/postinst" "$deb_root/DEBIAN/postrm"

  deb_file="$PKG_DIR/mission-center-${BUILD_TARGET}_${deb_version}_arm64.deb"
  dpkg-deb --root-owner-group --build -Zxz "$deb_root" "$deb_file"

  log "校验 .deb 元数据与文件清单"
  dpkg-deb --info "$deb_file"
  dpkg-deb --contents "$deb_file" | sed -n '1,40p'

  log "在容器内做 APT 实装冒烟测试"
  DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "$deb_file"
  /usr/bin/missioncenter-magpie --help >/dev/null
  test -f /usr/share/applications/io.missioncenter.MissionCenter.desktop
  test -f /usr/share/glib-2.0/schemas/gschemas.compiled
}

package_rpm() {
  local short_sha rpm_top spec_file rpm_file
  short_sha="${MC_COMMIT:0:7}"
  rpm_top="/tmp/mission-center-rpmbuild"
  spec_file="$rpm_top/SPECS/mission-center.spec"

  rm -rf "$rpm_top"
  mkdir -p "$rpm_top"/{BUILD,BUILDROOT,RPMS,SOURCES,SPECS,SRPMS} "$PKG_DIR"
  tar -C "$STAGE_DIR" -cf "$rpm_top/SOURCES/mission-center-stage.tar" .

  cat > "$spec_file" <<EOF
%global debug_package %{nil}

Name:           mission-center
Version:        ${MC_BASE_VERSION}
Release:        1.droidspaces.${short_sha}%{?dist}
Summary:        Monitor system resource usage (Droidspaces container edition)
License:        GPL-3.0-or-later
URL:            https://github.com/Goldzxcbug/mission-center
Source0:        mission-center-stage.tar
Requires:       hicolor-icon-theme
Requires:       adwaita-icon-theme
Provides:       missioncenter = %{version}-%{release}
Conflicts:      missioncenter

%description
Mission Center is a GTK4 / libadwaita system monitor powered by Magpie,
built with Droidspaces container and Android ARM64 SoC hardware support.

%prep
%setup -q -c -T

%install
tar -xf %{SOURCE0} -C %{buildroot}

%files
/usr/bin/missioncenter
/usr/bin/missioncenter-magpie
/usr/share/applications/io.missioncenter.MissionCenter.desktop
/usr/share/glib-2.0/schemas/io.missioncenter.MissionCenter.gschema.xml
/usr/share/icons/hicolor
/usr/share/locale
/usr/share/metainfo/io.missioncenter.MissionCenter.metainfo.xml
/usr/share/missioncenter
/usr/share/doc/mission-center

%post
glib-compile-schemas /usr/share/glib-2.0/schemas >/dev/null 2>&1 || :
update-desktop-database -q /usr/share/applications >/dev/null 2>&1 || :
gtk-update-icon-cache -q -t -f /usr/share/icons/hicolor >/dev/null 2>&1 || :

%postun
glib-compile-schemas /usr/share/glib-2.0/schemas >/dev/null 2>&1 || :
update-desktop-database -q /usr/share/applications >/dev/null 2>&1 || :
gtk-update-icon-cache -q -t -f /usr/share/icons/hicolor >/dev/null 2>&1 || :
EOF

  rpmbuild --define "_topdir $rpm_top" -bb "$spec_file"
  rpm_file="$(find "$rpm_top/RPMS/aarch64" -maxdepth 1 -type f -name 'mission-center-*.rpm' | sed -n '1p')"
  [[ -f "$rpm_file" ]] || die "未生成 RPM 软件包"
  local pkg_vr out_rpm
  pkg_vr="$(rpm -qp --queryformat '%{VERSION}-%{RELEASE}' "$rpm_file")"
  out_rpm="$PKG_DIR/mission-center-${BUILD_TARGET}-${pkg_vr}.aarch64.rpm"
  cp -a "$rpm_file" "$out_rpm"

  log "在容器内做 DNF 实装冒烟测试"
  dnf install -y --setopt=install_weak_deps=False "$out_rpm"
  /usr/bin/missioncenter-magpie --help >/dev/null
  test -f /usr/share/applications/io.missioncenter.MissionCenter.desktop
}

package_arch() {
  local short_sha pkg_work pkg_file
  short_sha="${MC_COMMIT:0:7}"
  pkg_work="/tmp/mission-center-archpkg"

  rm -rf "$pkg_work"
  mkdir -p "$pkg_work" "$PKG_DIR"
  tar -C "$STAGE_DIR" -cf "$pkg_work/mission-center-stage.tar" .

  cat > "$pkg_work/PKGBUILD" <<EOF
pkgname=mission-center
pkgver=${MC_BASE_VERSION}.droidspaces.${short_sha}
pkgrel=1
pkgdesc='Monitor system resource usage (Droidspaces container edition)'
arch=('aarch64')
url='https://github.com/Goldzxcbug/mission-center'
license=('GPL-3.0-or-later')
depends=('gtk4' 'libadwaita' 'libdrm' 'mesa' 'systemd-libs' 'dbus' 'hicolor-icon-theme' 'adwaita-icon-theme')
provides=('missioncenter')
conflicts=('missioncenter')
options=('!strip' '!debug')
source=('mission-center-stage.tar')
sha256sums=('SKIP')

package() {
  tar -xf "\$srcdir/mission-center-stage.tar" -C "\$pkgdir"
}
EOF

  id -u builder >/dev/null 2>&1 || useradd -m -s /bin/bash builder
  chown -R builder:builder "$pkg_work"
  su -s /bin/bash builder -c "cd '$pkg_work' && PKGEXT='.pkg.tar.zst' makepkg -f --noconfirm"

  pkg_file="$(find "$pkg_work" -maxdepth 1 -type f -name 'mission-center-*.pkg.tar.zst' | sed -n '1p')"
  [[ -f "$pkg_file" ]] || die "未生成 Arch 软件包"
  local pkg_ver out_pkg
  pkg_ver="$(pacman -Qp "$pkg_file" | awk 'NR == 1 {print $2}')"
  out_pkg="$PKG_DIR/mission-center-${BUILD_TARGET}-${pkg_ver}-aarch64.pkg.tar.zst"
  cp -a "$pkg_file" "$out_pkg"

  log "在容器内做 Pacman 实装冒烟测试"
  if grep -Eq '^[[:space:]]*#?[[:space:]]*LocalFileSigLevel[[:space:]]*=' /etc/pacman.conf; then
    sed -i -E 's/^[[:space:]]*#?[[:space:]]*LocalFileSigLevel[[:space:]]*=.*/LocalFileSigLevel = Optional/' /etc/pacman.conf
  else
    sed -i '/^\[options\][[:space:]]*$/a LocalFileSigLevel = Optional' /etc/pacman.conf
  fi
  pacman -U --noconfirm "$out_pkg"
  /usr/bin/missioncenter-magpie --help >/dev/null
  test -f /usr/share/applications/io.missioncenter.MissionCenter.desktop
}

finalize_outputs() {
  local build_time pkg_file pkg_name
  build_time="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

  shopt -s nullglob
  local -a pkg_files=(
    "$PKG_DIR"/mission-center-"${BUILD_TARGET}"_*.deb
    "$PKG_DIR"/mission-center-"${BUILD_TARGET}"-*.rpm
    "$PKG_DIR"/mission-center-"${BUILD_TARGET}"-*.pkg.tar.zst
  )
  shopt -u nullglob
  [[ "${#pkg_files[@]}" -eq 1 ]] || die "期望生成 1 个原生软件包，实际找到 ${#pkg_files[@]} 个"

  pkg_file="${pkg_files[0]}"
  pkg_name="$(basename "$pkg_file")"
  cp -a "$pkg_file" "$OUTPUT_ROOT/$pkg_name"

  {
    printf 'format=1\n'
    printf 'target=%s\n' "$BUILD_TARGET"
    printf 'architecture=%s\n' "$(uname -m)"
    printf 'package_name=%s\n' "$pkg_name"
    printf 'mission_center_repo=%s\n' "$MC_REPO"
    printf 'mission_center_commit=%s\n' "$MC_COMMIT"
    printf 'mission_center_version=%s\n' "$MC_VERSION"
    printf 'build_time=%s\n' "$build_time"
  } > "$OUTPUT_ROOT/mission-center-build-info-${BUILD_TARGET}.txt"

  if [[ -d "$CARGO_CACHE_DIR" ]]; then
    chmod -R a+rX "$CARGO_CACHE_DIR" 2>/dev/null || true
  fi
  log "原生软件包产物已就绪：$OUTPUT_ROOT/$pkg_name"
  ls -lh "$OUTPUT_ROOT/$pkg_name"
}

main() {
  mkdir -p "$OUTPUT_ROOT" "$PKG_DIR"
  install_build_deps
  install_blueprint_compiler_if_needed
  install_rust_toolchain
  checkout_source
  apply_distro_compat_patches
  build_and_stage

  case "$BUILD_TARGET" in
    ubuntu2510|ubuntu2604|debian13) package_deb ;;
    fedora43|fedora44|fedora45) package_rpm ;;
    arch) package_arch ;;
  esac

  finalize_outputs
}

main "$@"
