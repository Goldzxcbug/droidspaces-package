#!/usr/bin/env python3
"""Offline Zygone release -> installer -> TUI checks. No device or network needed."""

import importlib.util
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
from unittest.mock import patch

sys.dont_write_bytecode = True
SCRIPTS = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("release", SCRIPTS / "release-zygone-compositor.py")
release = importlib.util.module_from_spec(spec)
spec.loader.exec_module(release)


def archive(root, target, filename):
    arch = release.arch_for_target(target)
    path = root / f"zygone-denial-{target}-0.7.10-{arch}.tar.gz"
    info = (
        f"compositor=denial\ntarget={target}\nversion=0.7.10\n"
        f"source_commit={'a' * 40}\nbuild_time=2026-12-27T00:00:00Z\n"
    )
    with tarfile.open(path, "w:gz") as output:
        for name, data in [(".zygone-denial-build-info", info.encode()), (filename, b"pkg")]:
            entry = tarfile.TarInfo(f"zygone-denial-packages/{target}/{name}")
            entry.size = len(data)
            output.addfile(entry, io.BytesIO(data))


def run(script, **kwargs):
    return subprocess.run(
        ["bash", "-c", script], cwd=SCRIPTS.parent, check=True, text=True,
        stdout=subprocess.PIPE, env={**os.environ, **kwargs},
    ).stdout


def check_status(version, status, comparison, force="false", offline="false"):
    result = json.loads(run(r"""
        source scripts/tui/droidspaces-tui.sh
        SYSTEM_ID=ubuntu SYSTEM_VERSION=26.04 ARCHITECTURE=aarch64
        DOWNLOAD_SOURCE=1 STATUS_OUTPUT=json FORCE_COMPONENT_REFRESH=$FORCE
        # Allow running the fixture on hosts without Debian tooling.
        if ! command -v dpkg >/dev/null; then
            dpkg() {
                case "$2:$3:$4" in
                    0.7.10+zygone1:lt:0.7.10+zygone2|0.7.10+zygone3:gt:0.7.10+zygone2) return 0 ;;
                    *) return 1 ;;
                esac
            }
        fi
        dpkg-query() {
            [[ "${!#}" == zygone-denial ]] || return 1
            printf 'hi \t%s\n' "$INSTALLED"
        }
        curl() {
            [[ "$OFFLINE" == false ]] || return 7
            [[ "$*" == *"/anland-denial-packages/zygone-denial-manifest "* ]] || return 22
            while [[ "$1" != --output ]]; do shift; done
            [[ "${2##*/}" == zygone-denial.manifest ]] || return 22
            cp "$RELEASE_DIR/zygone-denial-manifest" "$2" && printf 200
        }
        detect_desktop_component
        start_component_version_checks
        while component_versions_pending; do poll_component_version_checks; sleep 0.02; done
        [[ "$DESKTOP_COMPONENT" == zygone-denial ]] || exit 1
        print_component_diagnostics
    """, INSTALLED=version, FORCE=force, OFFLINE=offline))
    components = {c["component"]: c for c in result["components"]}
    assert "denial" not in components and "zygone-niri" not in components
    item = components["zygone-denial"]
    assert item["current"] == version and item["query_status"] == status, item
    assert item["comparison"] == comparison, item
    return item["available"]


def check_menu(root, backend, desktop, keys, version):
    (root / "desktop").write_text(f"DESKTOP={desktop}\nDISPLAY_BACKEND={backend}\n")
    return run(r"""
        source scripts/tui/droidspaces-tui.sh
        SYSTEM_ID=ubuntu SYSTEM_VERSION=26.04 ARCHITECTURE=aarch64
        DOWNLOAD_SOURCE=3
        detect_desktop_component
        start_component_version_checks() {
            for key in denial zygone-denial zygone-hyprland; do
                COMPONENT_INSTALLED[$key]=true
                COMPONENT_CURRENT_VERSIONS[$key]="$VERSION"
                COMPONENT_UPSTREAM_VERSIONS[$key]="$VERSION"
                COMPONENT_QUERY_STATUS[$key]=ready
            done
        }
        confirm_run() { return 0; }
        pause_menu() { :; }
        zygone_helper() { echo "Control opened"; }
        run_system_tool_as_root() { echo "System action=$*"; }
        resolve_installer() {
            case "$(installer_names "$1" | head -1)" in
                install-zygone-compositor.sh) echo mock_zygone ;;
                install-anland-denial.sh) echo mock_anland ;;
                *) return 1 ;;
            esac
        }
        mock_zygone() { echo "Zygone args=$*"; }
        mock_anland() { echo "Anland args=$*"; }
        main_menu <<< "$KEYS"
    """, KEYS=keys, VERSION=version)


def check_system_packages(root):
    (root / "desktop").write_text("DESKTOP=kde-mobile\nDISPLAY_BACKEND=zygone-wayland\n")
    state = json.loads(run(r"""
        source scripts/tui/droidspaces-tui.sh
        SYSTEM_ID=ubuntu SYSTEM_VERSION=26.04 ARCHITECTURE=aarch64 STATUS_OUTPUT=json
        apt-cache() {
            [[ "$*" == "policy kwin-wayland" ]] || return 1
            printf ' Candidate: 4:6.6.4-1\n 500 repo arm64 Packages\n'
        }
        dpkg-query() { [[ "${!#}" == kwin-wayland ]] && printf 'ii \t4:6.6.4-1\n'; }
        curl() { return 7; }
        detect_desktop_component
        start_component_version_checks
        while component_versions_pending; do poll_component_version_checks; sleep 0.02; done
        print_component_diagnostics
    """))
    kde = next(item for item in state["components"] if item["component"] == "zygone-kde")
    assert kde["system_package"] == "kwin-wayland" and kde["comparison"] == "equal", kde
    run(r"""
        set -e
        source scripts/tui/droidspaces-tui.sh
        ARCHITECTURE=aarch64 SYSTEM_ID=debian SYSTEM_VERSION=13
        apt-get() { echo "apt $*"; }
        apt-cache() {
            [[ "$*" == "-t trixie-backports policy hyprland" ]] || return 1
            printf 'Candidate: 0.55.2-1~bpo13+1\n 990 trixie-backports/main arm64 Packages\n'
        }
        [[ $(zygone_candidate_version hyprland) == 0.55.2-1~bpo13+1 ]]
        [[ $(zygone_system_package zygone-gnome) == mutter-common ]]
        [[ $(update_zygone_system_package zygone-hyprland install) == *'hyprland/trixie-backports xdg-desktop-portal-hyprland/trixie-backports' ]]
        [[ $(update_zygone_system_package zygone-gnome refresh) == 'apt update' ]]
        apt-cache() { printf 'Candidate: 1.0\n 100 /var/lib/dpkg/status\n'; }
        ! zygone_candidate_version hyprland || exit 1
        SYSTEM_ID=fedora SYSTEM_VERSION=44
        rpm() { return 0; }
        timeout() { [[ "$*" == *'repoquery'* ]] && echo '1:26.1-1.fc44'; }
        dnf() { echo "dnf $*"; }
        [[ $(zygone_candidate_version niri) == 1:26.1-1.fc44 ]]
        COMPONENT_CURRENT_VERSIONS[zygone-niri]=26.1-1.fc44
        COMPONENT_UPSTREAM_VERSIONS[zygone-niri]=1:26.1-1.fc44
        [[ $(component_version_comparison zygone-niri) == older ]]
        [[ $(update_zygone_system_package zygone-niri install) == 'dnf --refresh upgrade niri xwayland-satellite' ]]
        SYSTEM_ID=arch SYSTEM_VERSION=
        pacman() {
            if [[ "$1" == -Si ]]; then echo 'Version : 6.7.1-2'; else echo "pacman $*"; fi
        }
        [[ $(zygone_candidate_version kwin) == 6.7.1-2 ]]
        [[ $(update_zygone_system_package zygone-kde install) == 'pacman -Syu --needed kwin' ]]
        ! update_zygone_system_package zygone-denial install || exit 1
        ! update_zygone_system_package zygone-invalid install || exit 1
        for system in ubuntu:26.04 debian:13 fedora:43 fedora:44 fedora:45 arch:; do
            SYSTEM_ID="${system%:*}" SYSTEM_VERSION="${system#*:}"
            for name in kde gnome niri hyprland mango denial; do
                component_supported "zygone-$name"
                if zygone_system_package "zygone-$name" >/dev/null; then
                    ! component_release_parts "zygone-$name" >/dev/null || exit 1
                else
                    component_release_parts "zygone-$name" >/dev/null
                fi
            done
        done
    """)


def test(root):
    archive(root, "ubuntu2604", "zygone-denial_0.7.10+zygone2_arm64.deb")
    archive(root, "fedora44", "zygone-denial-0.7.10-2.zygone.fc44.aarch64.rpm")
    archive(root, "arch", "zygone-denial-0.7.10-2-aarch64.pkg.tar.zst")
    with patch.object(release, "gh", return_value=subprocess.CompletedProcess([], 1, "", "404")):
        release.release_packages()
    path = root / "zygone-denial-manifest"
    manifest = release.read_manifest(path)
    assert manifest["fedora44_package_version"] == "0.7.10-2.zygone.fc44"
    assert manifest["arch_package_version"] == "0.7.10-2"
    (root / "desktop").write_text("DESKTOP=denial\nDISPLAY_BACKEND=zygone-wayland\n")
    run(r"""
        source scripts/tui/install-zygone-compositor.sh
        STATE_NAME=zygone-denial PACKAGE_DIR="$RELEASE_DIR" PACKAGE_TYPE=deb
        dpkg-query() { printf 'hi \t0.7.10+zygone2\n'; }
        printf 'source_commit=%040d\n' 1 > "$PACKAGE_DIR/.zygone-denial-build-info"
        record_version_state 0.7.10
    """)
    assert check_status("0.7.10+zygone2", "ready", "changed") == "0.7.10+zygone2"
    (root / "state/zygone-denial.source-commit").write_text("a" * 40 + "\n")
    check_status("0.7.10+zygone2", "cached", "equal")
    check_status("0.7.10+zygone2", "stale", "equal", force="true", offline="true")
    (root / "state/zygone-denial.packages.tsv").unlink()
    check_status("0.7.10+zygone1", "cached", "older")
    check_status("0.7.10+zygone3", "cached", "newer")
    old = path.read_text().replace("ubuntu2604_package_version=0.7.10+zygone2\n", "")
    path.write_text(old)
    assert check_status("0.7.10+zygone1", "ready", "unknown", force="true") == "0.7.10"
    path.write_text(old + "ubuntu2604=bad\n")
    check_status("0.7.10+zygone1", "stale", "unknown", force="true")
    run(r"""
        set -e
        source scripts/tui/droidspaces-tui.sh
        ARCHITECTURE=aarch64 SYSTEM_ID=fedora SYSTEM_VERSION=44
        component_supported zygone-hyprland
        [[ $(zygone_system_package zygone-niri) == niri ]]
        [[ $(parse_component_manifest_version zygone-denial "$RELEASE_DIR/zygone-denial-manifest") == 0.7.10-2.zygone.fc44 ]]
        SYSTEM_ID=arch
        [[ $(parse_component_manifest_version zygone-denial "$RELEASE_DIR/zygone-denial-manifest") == 0.7.10-2 ]]
        SYSTEM_ID=debian SYSTEM_VERSION=13
        component_supported zygone-niri
        component_supported zygone-mango
        [[ $(zygone_system_package zygone-hyprland) == hyprland ]]
        [[ $(component_release_manifest_name denial) == anland-denial-manifest ]]
        [[ $(component_release_manifest_name zygone-denial) == zygone-denial-manifest ]]
    """)

    for backend, label, version, args in [
        ("zygone-wayland", "Zygone", "0.7.10+zygone2", "denial "),
        ("anland-wayland", "Anland", "0.7.10", ""),
    ]:
        menu = check_menu(root, backend, "denial", "2\n1\n2\n2\nq", version)
        assert f"[2] {label} Denial" in menu and "[P]" not in menu
        assert "Installed" in menu and "Available" in menu and version in menu
        assert f"{label} args={args}--3" in menu and f"{label} args={args}--uninstall" in menu
    menu = check_menu(root, "zygone-wayland", "denial", "z\nq", "0.7.10")
    assert "[Z] Zygone control" in menu and "Control opened" in menu
    menu = check_menu(root, "zygone-wayland", "hyprland", "2\n2\n1\n2\nr\nq", "0.55")
    assert "System package" in menu and "Candidate" in menu and "[2] Uninstall" not in menu
    assert "System action=zygone-system zygone-hyprland install" in menu
    assert "System action=zygone-system zygone-hyprland refresh" in menu
    assert "Control opened" not in menu and "Zygone args=" not in menu
    menu = check_menu(root, "x11", "none", "2\n12\n1\nq", "0.7.10")
    assert "[7] Anland Denial" in menu and "[12] Zygone Denial" in menu
    assert "Zygone args=denial --3" in menu


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory, patch.dict(os.environ, {
        "COMPOSITOR": "denial", "BUILD_TARGET_INPUT": "all", "GITHUB_SHA": "f" * 40,
        "GITHUB_REPOSITORY": "local/test", "RELEASE_DIR": directory,
        "DROIDSPACES_DESKTOP_CONFIG": directory + "/desktop",
        "DROIDSPACES_COMPONENT_STATE_DIR": directory + "/state",
        "DROIDSPACES_TUI_CACHE_DIR": directory + "/cache",
        "DROIDSPACES_TUI_CACHE_TTL": "900",
    }):
        test(Path(directory))
        check_system_packages(Path(directory))
    print("Zygone update checks passed")
