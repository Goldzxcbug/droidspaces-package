#!/usr/bin/env python3
"""Offline verification for the three-driver isolated GPU layout (Phase B1/B2).

Covers isolated Adreno installation, three-provider coexistence/switching,
software-mode cleanup, active upgrade rollback, zero-probe unselected updates,
selected.conf rename failure, concurrent session reads, legacy Issue #8
compatibility package lifecycle, media decode regression, and image mode routing.

All package manager operations use isolated PATH stubs and a temporary
DROIDSPACES_SYSTEM_ROOT; no host files, dpkg database, systemd or D-Bus state
is modified.
"""

from __future__ import annotations

import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import re
import shutil
import stat
import struct
import subprocess
import sys
import tarfile
import tempfile
import textwrap

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[2]
TUI_DIR = ROOT / "scripts" / "tui"
INSTALL_MESA = TUI_DIR / "install-mesa.sh"
GPU_INIT = TUI_DIR / "droidspaces-gpu-init.sh"
GPU_SESSION = TUI_DIR / "droidspaces-gpu-session.sh"
GPU_CLI = TUI_DIR / "droidspaces-gpu.sh"

_spec = importlib.util.spec_from_file_location(
    "ds_gpu_coexist_helpers", Path(__file__).with_name("test-gpu-coexistence.py")
)
base = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(base)

ELF_AARCH64_VK = base.ELF_AARCH64_VK
ELF_AARCH64_NOVK = base.ELF_AARCH64_NOVK
ELF_X86_64_VK = base.ELF_X86_64_VK
make_elf64 = base.make_elf64
make_deb = base.make_deb
make_alhkxsj_debs = base.make_alhkxsj_debs
make_lfdevs_tarball = base.make_lfdevs_tarball
parse_kv = base.parse_kv
run_cmd = base.run_cmd
clean_base_env = base.clean_base_env
compile_mock_gl_vk_libs = base.compile_mock_gl_vk_libs


def setup_env(tmp: Path, mode: str = "universal") -> dict[str, str]:
    env = base.build_fixture_env(tmp)
    marker_dir = tmp / "etc/droidspaces"
    marker_dir.mkdir(parents=True, exist_ok=True)
    marker = marker_dir / "gpu-install-mode"
    if mode == "universal":
        marker.write_text("universal\n", encoding="utf-8")
    elif mode == "legacy":
        marker.write_text("legacy\n", encoding="utf-8")
    env["DROIDSPACES_GPU_INSTALL_MODE_FILE"] = str(marker)
    rootfs = tmp / "rootfs"
    (rootfs / "etc").mkdir(parents=True, exist_ok=True)
    (rootfs / "etc/os-release").write_text(
        'ID=debian\nVERSION_ID="13"\nPRETTY_NAME="Debian 13"\n', encoding="utf-8"
    )
    (rootfs / "usr/share/vulkan/icd.d").mkdir(parents=True, exist_ok=True)
    (rootfs / "usr/lib/aarch64-linux-gnu/dri").mkdir(parents=True, exist_ok=True)
    (rootfs / "usr/lib/aarch64-linux-gnu/gbm").mkdir(parents=True, exist_ok=True)
    (rootfs / "usr/share/glvnd/egl_vendor.d").mkdir(parents=True, exist_ok=True)
    # Official Mesa sentinel files (must never be modified by isolated ops).
    (rootfs / "usr/share/vulkan/icd.d/freedreno_icd.aarch64.json").write_text(
        json.dumps({"ICD": {"library_path": "/usr/lib/aarch64-linux-gnu/libvulkan_freedreno.so"}}),
        encoding="utf-8",
    )
    (rootfs / "usr/lib/aarch64-linux-gnu/libvulkan_freedreno.so").write_bytes(ELF_AARCH64_VK)
    (rootfs / "usr/lib/aarch64-linux-gnu/libEGL_mesa.so.0").write_bytes(ELF_AARCH64_NOVK)
    (rootfs / "usr/lib/aarch64-linux-gnu/dri/swrast_dri.so").write_bytes(ELF_AARCH64_NOVK)
    env["DROIDSPACES_SYSTEM_ROOT"] = str(rootfs)
    env["DROIDSPACES_COMPONENT_STATE_DIR"] = str(tmp / "var/lib/droidspaces-tui/components")
    env["DROIDSPACES_OPERATION_DIR"] = str(tmp / "var/lib/droidspaces-tui/operations")
    (tmp / "dev/kgsl-3d0").write_text("", encoding="utf-8")
    (tmp / "dev/mali0").write_text("", encoding="utf-8")
    (tmp / "dev/dma_heap/system").write_text("", encoding="utf-8")
    return env


def tree_digest(root: Path) -> dict[str, tuple[str, str]]:
    out: dict[str, tuple[str, str]] = {}
    if not root.exists():
        return out
    for path in sorted(root.rglob("*")):
        rel = path.relative_to(root).as_posix()
        if path.is_symlink():
            out[rel] = ("symlink", os.readlink(path))
        elif path.is_file():
            out[rel] = ("file", hashlib.sha256(path.read_bytes()).hexdigest())
        elif path.is_dir():
            out[rel] = ("dir", stat.S_IMODE(path.stat().st_mode).__str__())
    return out


def make_tar(path: Path, files: dict[str, bytes], symlinks: dict[str, str] | None = None) -> None:
    with tarfile.open(path, "w:gz") as tf:
        for rel, data in files.items():
            info = tarfile.TarInfo(rel)
            info.size = len(data)
            info.mode = 0o755 if ".so" in rel else 0o644
            info.mtime = 0
            tf.addfile(info, io.BytesIO(data))
        for rel, target in (symlinks or {}).items():
            info = tarfile.TarInfo(rel)
            info.type = tarfile.SYMTYPE
            info.linkname = target
            info.mode = 0o777
            info.mtime = 0
            tf.addfile(info)


def make_aarch64_elf_with_soname(soname: str) -> bytes:
    dynstr = b"\x00" + soname.encode("utf-8") + b"\x00"
    while len(dynstr) % 8:
        dynstr += b"\x00"
    dynamic = struct.pack("<qQ", 14, 1) + struct.pack("<qQ", 0, 0)
    shstrtab = b"\x00.dynstr\x00.dynamic\x00.shstrtab\x00"
    while len(shstrtab) % 8:
        shstrtab += b"\x00"
    ehdr_size = 64
    dynstr_off = ehdr_size
    dynamic_off = dynstr_off + len(dynstr)
    shstr_off = dynamic_off + len(dynamic)
    shoff = shstr_off + len(shstrtab)
    ehdr = struct.pack(
        "<16sHHIQQQIHHHHHH",
        b"\x7fELF\x02\x01\x01" + b"\x00" * 9,
        3,
        0xB7,
        1,
        0,
        0,
        shoff,
        0,
        64,
        0,
        0,
        64,
        4,
        3,
    )
    sh0 = struct.pack("<IIQQQQIIQQ", 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    sh1 = struct.pack("<IIQQQQIIQQ", 1, 3, 0, dynstr_off, dynstr_off, len(dynstr), 0, 0, 1, 0)
    sh2 = struct.pack("<IIQQQQIIQQ", 9, 6, 0, dynamic_off, dynamic_off, len(dynamic), 1, 0, 8, 16)
    sh3 = struct.pack("<IIQQQQIIQQ", 18, 3, 0, shstr_off, shstr_off, len(shstrtab), 0, 0, 1, 0)
    return ehdr + dynstr + dynamic + shstrtab + sh0 + sh1 + sh2 + sh3


def make_adreno_tarball(
    dest: Path,
    icd_lib: str = "/usr/lib/aarch64-linux-gnu/libvulkan_freedreno.so",
    icd_name: str = "freedreno_icd.aarch64.json",
    with_abs_symlink: bool = True,
    extra_files: dict[str, bytes] | None = None,
    extra_symlinks: dict[str, str] | None = None,
    vk_elf: bytes = ELF_AARCH64_VK,
    icd_json_override: bytes | None = None,
) -> None:
    files = {
        "usr/lib/aarch64-linux-gnu/libvulkan_freedreno.so": vk_elf,
        "usr/lib/aarch64-linux-gnu/libEGL_mesa.so.0.0.0": ELF_AARCH64_NOVK,
        "usr/lib/aarch64-linux-gnu/libGLX_mesa.so.0.0.0": ELF_AARCH64_NOVK,
        "usr/lib/aarch64-linux-gnu/libgbm.so.1.0.0": ELF_AARCH64_NOVK,
        "usr/lib/aarch64-linux-gnu/libgallium-25.0.0-devel.so": ELF_AARCH64_NOVK,
        "usr/lib/aarch64-linux-gnu/dri/libdril_dri.so": ELF_AARCH64_NOVK,
        "usr/lib/aarch64-linux-gnu/gbm/dri_gbm.so": ELF_AARCH64_NOVK,
        "usr/share/vulkan/icd.d/" + icd_name: icd_json_override
        or json.dumps(
            {"file_format_version": "1.0.0", "ICD": {"library_path": icd_lib, "api_version": "1.4.363"}}
        ).encode(),
        "usr/share/glvnd/egl_vendor.d/50_mesa.json": b'{"file_format_version":"1.0.0","ICD":{"library_path":"libEGL_mesa.so.0"}}\n',
        "usr/share/drirc.d/00-turnip-defaults.conf": b"<driconf/>\n",
    }
    if extra_files:
        files.update(extra_files)
    symlinks = {
        "usr/lib/aarch64-linux-gnu/libEGL_mesa.so.0": "libEGL_mesa.so.0.0.0",
        "usr/lib/aarch64-linux-gnu/libGLX_mesa.so.0": "libGLX_mesa.so.0.0.0",
        "usr/lib/aarch64-linux-gnu/libgbm.so.1": "libgbm.so.1.0.0",
        "usr/lib/aarch64-linux-gnu/dri/kgsl_dri.so": "libdril_dri.so",
        "usr/lib/aarch64-linux-gnu/dri/zink_dri.so": "libdril_dri.so",
        "usr/lib/aarch64-linux-gnu/dri/swrast_dri.so": (
            "/usr/lib/aarch64-linux-gnu/dri/libdril_dri.so" if with_abs_symlink else "libdril_dri.so"
        ),
    }
    if extra_symlinks:
        symlinks.update(extra_symlinks)
    make_tar(dest, files, symlinks)


def install_adreno(tmp: Path, env: dict[str, str], archive: Path, version: str = "25.0.0", extra: list[str] | None = None) -> None:
    cmd = [
        "bash", str(INSTALL_MESA),
        "--install-adreno",
        "--archive", str(archive),
        "--mesa-only",
        "--driver-version", version,
        "--source-repo", "https://github.com/lfdevs/mesa-for-android-container",
        "--source-ref", "test-ref",
        "--distro", "debian13",
        "--arch", "arm64",
        "--allow-unverified-elf",
    ]
    if extra:
        cmd.extend(extra)
    run_cmd(cmd, env)


def install_lfdevs(tmp: Path, env: dict[str, str], version: str = "pr153-c14ada1e") -> None:
    archive = tmp / f"lfdevs-{version}.tar.gz"
    icd = {"file_format_version": "1.0.0", "ICD": {"library_path": "libvulkan_panfrost.so", "api_version": "1.3.274"}}
    make_tar(
        archive,
        {
            "usr/lib/aarch64-linux-gnu/libvulkan_panfrost.so": ELF_AARCH64_VK,
            "usr/lib/aarch64-linux-gnu/libEGL_mesa.so.0": ELF_AARCH64_NOVK,
            "usr/lib/aarch64-linux-gnu/dri/libdril_dri.so": ELF_AARCH64_NOVK,
            "usr/lib/aarch64-linux-gnu/gbm/dri_gbm.so": ELF_AARCH64_NOVK,
            "usr/share/vulkan/icd.d/panfrost_icd.aarch64.json": json.dumps(icd).encode(),
            "usr/share/glvnd/egl_vendor.d/50_mesa.json": b'{"file_format_version":"1.0.0","ICD":{"library_path":"libEGL_mesa.so.0"}}\n',
        },
        {
            "usr/lib/aarch64-linux-gnu/dri/zink_dri.so": "libdril_dri.so",
            "usr/lib/aarch64-linux-gnu/dri/panfrost_dri.so": "libdril_dri.so",
        },
    )
    run_cmd([
        "bash", str(INSTALL_MESA),
        "--install-mali", "mali-lfdevs",
        "--archive", str(archive),
        "--driver-version", version,
        "--source-repo", "https://github.com/lfdevs/mesa-for-android-container",
        "--source-ref", "c14ada1e1732b174ca6ad4394f1572b7da081626",
        "--distro", "debian13", "--arch", "arm64", "--allow-unverified-elf",
    ], env)


def install_alhkxsj(tmp: Path, env: dict[str, str], version: str = "20261218-2") -> None:
    vk = tmp / f"al-{version}-vk.deb"
    gl = tmp / f"al-{version}-gl.deb"
    make_alhkxsj_debs(vk, gl, version=version)
    run_cmd([
        "bash", str(INSTALL_MESA),
        "--install-mali", "mali-alhkxsj",
        "--debs", str(vk), str(gl),
        "--driver-version", version,
        "--source-repo", "https://github.com/Alhkxsj/mesa",
        "--source-ref", "kbase-20261208",
        "--distro", "debian13", "--arch", "arm64", "--allow-unverified-elf",
    ], env)


def create_probe(path: Path, log: Path, mode: Path) -> None:
    path.write_text(f"""#!/usr/bin/env bash
set -euo pipefail
printf 'driver=%s family=%s renderer=%s drm=%s mali=%s icd=%s\\n' \\
  "${{DROIDSPACES_PROBE_DRIVER_ID:-}}" "${{DROIDSPACES_PROBE_GPU_FAMILY:-}}" \\
  "${{DROIDSPACES_PROBE_RENDERER:-}}" "${{DROIDSPACES_PROBE_DRM_NODE:-}}" \\
  "${{DROIDSPACES_PROBE_MALI_DEVICE:-}}" "${{DROIDSPACES_PROBE_ICD_PATH:-}}" >> {str(log)!r}
mode="$(cat {str(mode)!r} 2>/dev/null || echo ok)"
case "$mode" in
    ok) exit 0 ;;
    fail) exit 1 ;;
    sleep_ok) sleep 1; exit 0 ;;
    sleep_fail) sleep 1; exit 1 ;;
    *) exit 1 ;;
esac
""", encoding="utf-8")
    path.chmod(0o755)


def write_software_fixture(tmp: Path, env: dict[str, str]) -> dict[str, str]:
    rootfs = Path(env["DROIDSPACES_SYSTEM_ROOT"])
    icd = rootfs / "usr/share/vulkan/icd.d/lvp_icd.aarch64.json"
    lib = rootfs / "usr/lib/aarch64-linux-gnu/libvulkan_lvp.so"
    icd.write_text(
        json.dumps({"file_format_version": "1.0.0", "ICD": {"library_path": str(lib)}}),
        encoding="utf-8",
    )
    lib.write_bytes(ELF_AARCH64_VK)
    md = Path(env["DROIDSPACES_GPU_MANIFEST_DIR"])
    content = (
        "SCHEMA=1\nDRIVER_ID=software\nGPU_FAMILY=software\nPROVIDER=software\n"
        "DRIVER_VERSION=system\nARCH=arm64\nDISTRO=system\nSOURCE_REPO=system\nSOURCE_REF=system\nSOURCE_SHA256=local\n"
        "PREFIX=/usr\nLIB_DIRS=\nDRI_DIRS=\nEGL_VENDOR_DIR=\nGBM_BACKENDS_PATH=\n"
        f"ICD_PATH={icd}\nICD_LIB_PATH={lib}\n"
        "RENDERERS=llvmpipe,softpipe\nCAPABILITIES=software,llvmpipe,softpipe\nSTATUS=verified\n"
    )
    (md / "software.manifest").write_text(content, encoding="utf-8")
    return parse_kv(content)


def assert_no_other_provider(env_out: str, keep: str, others: list[str], label: str) -> None:
    for other in others:
        if other == keep:
            continue
        assert other not in env_out, f"{label}: unexpected {other} in session env:\n{env_out}"


# ---------------------------------------------------------------------------
# 1. Isolated Adreno install and negative cases
# ---------------------------------------------------------------------------

def test_adreno_isolated_install() -> None:
    with tempfile.TemporaryDirectory(prefix="ds-three-adreno-") as td:
        tmp = Path(td)
        env = setup_env(tmp)
        rootfs = Path(env["DROIDSPACES_SYSTEM_ROOT"])
        official_before = tree_digest(rootfs / "usr")
        archive = tmp / "mesa-for-android-container_25.0.0_debian_trixie_arm64.tar.gz"
        make_adreno_tarball(archive)
        install_adreno(tmp, env, archive)

        manifest_path = tmp / "usr/share/droidspaces/gpu/adreno.manifest"
        mf = parse_kv(manifest_path.read_text())
        prefix = f"{tmp}/opt/droidspaces/gpu/adreno/25.0.0"
        assert mf["PREFIX"] == prefix, mf
        assert mf["GPU_FAMILY"] == "adreno-kgsl"
        assert mf["PROVIDER"] == "adreno"
        assert mf["DRIVER_VERSION"] == "25.0.0"
        assert mf["ARCH"] == "arm64"
        assert mf["RENDERERS"] == "kgsl,zink", mf
        assert mf["CAPABILITIES"] == "kgsl,turnip,zink", mf
        assert mf["ICD_PATH"].startswith(prefix + "/")
        assert Path(mf["ICD_PATH"]).is_file()
        assert Path(mf["ICD_LIB_PATH"]).is_file()
        icd_data = json.loads(Path(mf["ICD_PATH"]).read_text())
        assert icd_data["ICD"]["library_path"].startswith(prefix + "/")
        assert Path(icd_data["ICD"]["library_path"]).is_file()
        assert Path(mf["DRIRC_DIR"] if "DRIRC_DIR" in mf else prefix + "/usr/share/drirc.d").is_dir()
        # EGL vendor JSON must be rewritten into the isolated prefix.
        egl_json = Path(mf["EGL_VENDOR_DIR"]) / "50_mesa.json"
        egl_data = json.loads(egl_json.read_text())
        assert egl_data["ICD"]["library_path"].startswith(prefix + "/"), egl_data
        assert Path(egl_data["ICD"]["library_path"]).is_file()
        # DRI/GBM dirs and files exist; absolute symlink was relocated relative.
        assert (Path(mf["DRI_DIRS"]) / "kgsl_dri.so").is_file()
        assert (Path(mf["DRI_DIRS"]) / "zink_dri.so").is_file()
        assert (Path(mf["GBM_BACKENDS_PATH"]) / "dri_gbm.so").is_file()
        swrast = Path(prefix) / "usr/lib/aarch64-linux-gnu/dri/swrast_dri.so"
        assert swrast.is_symlink()
        assert not os.readlink(swrast).startswith("/")
        assert swrast.resolve().is_file()
        for p in Path(prefix).rglob("*"):
            if p.is_symlink():
                target = os.readlink(p)
                assert not target.startswith("/"), f"absolute symlink left: {p} -> {target}"
        # No state or selection side effects; no host/dpkg ops.
        assert not Path(env["DROIDSPACES_GPU_SELECTED_FILE"]).exists()
        assert not Path(env["DROIDSPACES_GPU_POLICY_FILE"]).exists()
        assert tree_digest(rootfs / "usr") == official_before, "isolated Adreno install changed /usr"
        assert not list((tmp / "usr/share/droidspaces/gpu").glob("*.prev")), "unselected install must not create .prev"
        # Media is not installed by --mesa-only.
        assert not (rootfs / "usr/lib/aarch64-linux-gnu/dri/msm_drm_drv_video.so").exists()

        # Unselected install must be idempotent (same version manifest) and not create duplicate ICDs.
        install_adreno(tmp, env, archive)
        assert list((tmp / "usr/share/droidspaces/gpu").glob("adreno.manifest.candidate.*")) == []

        # Negative: non-aarch64 ELF ICD rejected with no prefix/manifest change.
        bad_arch = tmp / "adreno-x86.tar.gz"
        make_adreno_tarball(bad_arch, vk_elf=ELF_X86_64_VK)
        res = run_cmd([
            "bash", str(INSTALL_MESA), "--install-adreno", "--archive", str(bad_arch),
            "--mesa-only", "--driver-version", "26.0.0", "--allow-unverified-elf",
        ], env, check=False)
        assert res.returncode != 0
        assert not (tmp / "opt/droidspaces/gpu/adreno/26.0.0").exists()
        assert parse_kv(manifest_path.read_text())["DRIVER_VERSION"] == "25.0.0"

        # Negative: wrong provider ICD (panfrost in adreno package) rejected.
        bad_icd = tmp / "adreno-panfrost.tar.gz"
        make_adreno_tarball(
            bad_icd,
            icd_name="panfrost_icd.aarch64.json",
            icd_json_override=json.dumps({"ICD": {"library_path": "/usr/lib/aarch64-linux-gnu/libvulkan_panfrost.so"}}).encode(),
            extra_files={"usr/lib/aarch64-linux-gnu/libvulkan_panfrost.so": ELF_AARCH64_VK},
        )
        res = run_cmd([
            "bash", str(INSTALL_MESA), "--install-adreno", "--archive", str(bad_icd),
            "--mesa-only", "--driver-version", "26.0.1", "--allow-unverified-elf",
        ], env, check=False)
        assert res.returncode != 0

        # Negative: escaping relative symlink rejected.
        escape = tmp / "adreno-escape.tar.gz"
        make_adreno_tarball(escape, extra_symlinks={"usr/lib/aarch64-linux-gnu/evil.so": "../../../../etc/passwd"})
        res = run_cmd([
            "bash", str(INSTALL_MESA), "--install-adreno", "--archive", str(escape),
            "--mesa-only", "--driver-version", "26.0.2", "--allow-unverified-elf",
        ], env, check=False)
        assert res.returncode != 0

        # Negative: absolute symlink whose target is absent from payload rejected.
        abs_missing = tmp / "adreno-abs-missing.tar.gz"
        make_adreno_tarball(abs_missing, extra_symlinks={"usr/lib/aarch64-linux-gnu/missing.so": "/opt/not-in-payload.so"})
        res = run_cmd([
            "bash", str(INSTALL_MESA), "--install-adreno", "--archive", str(abs_missing),
            "--mesa-only", "--driver-version", "26.0.3", "--allow-unverified-elf",
        ], env, check=False)
        assert res.returncode != 0

        # Negative: forbidden core lib cannot be put on isolated LD_LIBRARY_PATH.
        bad_core = tmp / "adreno-libc.tar.gz"
        make_adreno_tarball(bad_core, extra_files={"usr/lib/aarch64-linux-gnu/libc.so.6": ELF_AARCH64_VK})
        res = run_cmd([
            "bash", str(INSTALL_MESA), "--install-adreno", "--archive", str(bad_core),
            "--mesa-only", "--driver-version", "26.0.4", "--allow-unverified-elf",
        ], env, check=False)
        assert res.returncode != 0
        assert parse_kv(manifest_path.read_text())["DRIVER_VERSION"] == "25.0.0"


# ---------------------------------------------------------------------------
# 2. Three providers coexist, switch repeatedly, and software cleans env
# ---------------------------------------------------------------------------

def test_three_driver_switch_and_software() -> None:
    with tempfile.TemporaryDirectory(prefix="ds-three-switch-") as td:
        tmp = Path(td)
        env = setup_env(tmp)
        probe_bin = tmp / "bin/three-probe"
        probe_log = tmp / "three-probe.log"
        probe_mode = tmp / "three-probe.mode"
        create_probe(probe_bin, probe_log, probe_mode)
        probe_mode.write_text("ok")
        env["DROIDSPACES_GPU_PROBE_BIN"] = str(probe_bin)
        prefix_root = str(tmp / "opt/droidspaces/gpu")

        archive = tmp / "adreno.tar.gz"
        make_adreno_tarball(archive)
        install_adreno(tmp, env, archive)
        install_lfdevs(tmp, env)
        install_alhkxsj(tmp, env)
        for provider, ver in (("adreno", "25.0.0"), ("mali-lfdevs", "pr153-c14ada1e"), ("mali-alhkxsj", "20261218-2")):
            mf = parse_kv((tmp / f"usr/share/droidspaces/gpu/{provider}.manifest").read_text())
            assert mf["PREFIX"] == f"{prefix_root}/{provider}/{ver}", mf
            assert Path(mf["PREFIX"]).is_dir()
        assert not Path(env["DROIDSPACES_GPU_SELECTED_FILE"]).exists()

        sequence = [
            ("adreno", "kgsl", "adreno"),
            ("adreno", "zink", "adreno"),
            ("mali-lfdevs", "zink", "mali-lfdevs"),
            ("mali-alhkxsj", "zink", "mali-alhkxsj"),
            ("mali-alhkxsj", "panfrost", "mali-alhkxsj"),
            ("adreno", "kgsl", "adreno"),
            ("mali-lfdevs", "zink", "mali-lfdevs"),
            ("adreno", "kgsl", "adreno"),
        ]
        others = ["adreno", "mali-lfdevs", "mali-alhkxsj"]
        for provider, renderer, expected in sequence:
            run_cmd(["bash", str(GPU_CLI), "--set-profile", provider, renderer], env)
            sel = parse_kv(Path(env["DROIDSPACES_GPU_SELECTED_FILE"]).read_text())
            assert sel["PROVIDER"] == provider and sel["RENDERER"] == renderer, sel
            assert sel["GPU_FAMILY"] == ("adreno-kgsl" if provider == "adreno" else "mali-kbase")
            out = run_cmd(["bash", str(GPU_SESSION), "--no-drm-capable", "--print-env"], env).stdout
            assert f"export VK_DRIVER_FILES={prefix_root}/{provider}/" in out, out
            assert f"export LD_LIBRARY_PATH={prefix_root}/{provider}/" in out, out
            assert f"export LIBGL_DRIVERS_PATH={prefix_root}/{provider}/" in out, out
            assert f"export __EGL_VENDOR_LIBRARY_DIRS={prefix_root}/{provider}/" in out, out
            assert f"export GBM_BACKENDS_PATH={prefix_root}/{provider}/" in out, out
            if provider == "adreno":
                assert f"export DRIRC_CONFIGDIR={prefix_root}/{provider}/" in out, out
            assert_no_other_provider(out, expected, others, f"switch {provider} {renderer}")

        # Software profile and env hygiene: no custom prefix survives, even from dirty env.
        write_software_fixture(tmp, env)
        run_cmd(["bash", str(GPU_CLI), "--set-profile", "software", "llvmpipe"], env)
        sel = parse_kv(Path(env["DROIDSPACES_GPU_SELECTED_FILE"]).read_text())
        assert sel["PROVIDER"] == "software" and sel["RENDERER"] == "llvmpipe"
        dirty = {
            **env,
            "LD_LIBRARY_PATH": f"{prefix_root}/adreno/25.0.0/usr/lib/aarch64-linux-gnu:/usr/lib/keep",
            "MESA_LOADER_DRIVER_OVERRIDE": "kgsl",
            "GALLIUM_DRIVER": "kgsl",
            "FD_FORCE_KGSL": "1",
            "ANLAND_DRM_DEVICE": "/dev/dri/renderD128",
            "ANLAND_SKIP_IMPLICIT_SYNC_WAIT": "1",
            "PANVK_KBASE_DEVICE": "/dev/mali0",
            "LIBGL_DRIVERS_PATH": f"{prefix_root}/mali-lfdevs/pr153-c14ada1e/usr/lib/aarch64-linux-gnu/dri",
            "__EGL_VENDOR_LIBRARY_DIRS": f"{prefix_root}/mali-lfdevs/pr153-c14ada1e/usr/share/glvnd/egl_vendor.d",
            "GBM_BACKENDS_PATH": f"{prefix_root}/mali-lfdevs/pr153-c14ada1e/usr/lib/aarch64-linux-gnu/gbm",
            "DRIRC_CONFIGDIR": f"{prefix_root}/mali-alhkxsj/20261218-2/usr/share/drirc.d",
        }
        out = run_cmd(["bash", str(GPU_SESSION), "--print-env"], dirty).stdout
        assert "export LIBGL_ALWAYS_SOFTWARE=1" in out, out
        assert "export GALLIUM_DRIVER=llvmpipe" in out, out
        assert f"export VK_DRIVER_FILES={Path(env['DROIDSPACES_SYSTEM_ROOT'])}/usr/share/vulkan/icd.d/lvp_icd.aarch64.json" in out, out
        assert "export LD_LIBRARY_PATH=/usr/lib/keep" in out, out
        assert prefix_root not in out, f"software session leaked custom prefix:\n{out}"
        for token in (
            "export MESA_LOADER_DRIVER_OVERRIDE=kgsl",
            "export FD_FORCE_KGSL=1",
            "export ANLAND_DRM_DEVICE=/dev/dri/renderD128",
            "export PANVK_KBASE_DEVICE=",
            "export LIBGL_DRIVERS_PATH=",
            "export __EGL_VENDOR_LIBRARY_DIRS=",
            "export GBM_BACKENDS_PATH=",
            "export DRIRC_CONFIGDIR=",
        ):
            assert token not in out, f"software session leaked {token}:\n{out}"


# ---------------------------------------------------------------------------
# 3. Lifecycle: unselected zero-probe update, active upgrade rollback, uninstall
# ---------------------------------------------------------------------------

def test_lifecycle_and_rollback() -> None:
    with tempfile.TemporaryDirectory(prefix="ds-three-life-") as td:
        tmp = Path(td)
        env = setup_env(tmp)
        probe_bin = tmp / "bin/three-probe"
        probe_log = tmp / "three-probe.log"
        probe_mode = tmp / "three-probe.mode"
        create_probe(probe_bin, probe_log, probe_mode)
        probe_mode.write_text("ok")
        env["DROIDSPACES_GPU_PROBE_BIN"] = str(probe_bin)
        rootfs = Path(env["DROIDSPACES_SYSTEM_ROOT"])
        official_before = tree_digest(rootfs / "usr")

        archive1 = tmp / "adreno-1.tar.gz"
        make_adreno_tarball(archive1)
        install_adreno(tmp, env, archive1, "25.0.0")
        install_lfdevs(tmp, env, "pr153-v1")
        install_alhkxsj(tmp, env, "1.0")
        run_cmd(["bash", str(GPU_CLI), "--set-profile", "adreno", "kgsl"], env)

        selected = Path(env["DROIDSPACES_GPU_SELECTED_FILE"])
        policy = Path(env["DROIDSPACES_GPU_POLICY_FILE"])
        manifest = tmp / "usr/share/droidspaces/gpu/adreno.manifest"
        sel_before = selected.read_text()
        mtime_before = selected.stat().st_mtime_ns
        policy_before = policy.read_text()
        manifest_before = manifest.read_text()
        probe_log.write_text("")

        # Unselected driver update: zero probes, selected.conf untouched.
        install_lfdevs(tmp, env, "pr153-v2")
        assert probe_log.read_text() == "", "unselected update must not probe"
        assert selected.read_text() == sel_before
        assert selected.stat().st_mtime_ns == mtime_before
        assert parse_kv((tmp / "usr/share/droidspaces/gpu/mali-lfdevs.manifest").read_text())["DRIVER_VERSION"] == "pr153-v2"

        # Active upgrade probe failure -> complete rollback including .prev files.
        archive2 = tmp / "adreno-2.tar.gz"
        make_adreno_tarball(archive2)
        probe_mode.write_text("fail")
        res = run_cmd([
            "bash", str(INSTALL_MESA), "--install-adreno", "--archive", str(archive2),
            "--mesa-only", "--driver-version", "25.1.0", "--allow-unverified-elf",
        ], env, check=False)
        assert res.returncode != 0, "active upgrade probe failure must fail"
        assert manifest.read_text() == manifest_before
        assert selected.read_text() == sel_before
        assert policy.read_text() == policy_before
        assert not (tmp / "opt/droidspaces/gpu/adreno/25.1.0").exists()
        for path in (manifest, selected, policy):
            assert not Path(str(path) + ".prev").exists(), f"rollback must restore absence of {path}.prev"
        out = run_cmd(["bash", str(GPU_SESSION), "--print-env"], env).stdout
        assert "25.0.0" not in out or f"{tmp}/opt/droidspaces/gpu/adreno/25.0.0" in out
        assert f"{tmp}/opt/droidspaces/gpu/adreno/25.0.0" in out

        # Active upgrade success validates the saved renderer and updates selected+manifest atomically.
        probe_mode.write_text("ok")
        probe_log.write_text("")
        install_adreno(tmp, env, archive2, "25.1.0")
        calls = probe_log.read_text().splitlines()
        assert len(calls) == 1 and "driver=adreno" in calls[0] and "renderer=kgsl" in calls[0] and "drm=none" in calls[0] and "mali=none" in calls[0], calls
        assert parse_kv(manifest.read_text())["DRIVER_VERSION"] == "25.1.0"
        sel = parse_kv(selected.read_text())
        assert sel["DRIVER_VERSION"] == "25.1.0" and sel["PROVIDER"] == "adreno" and sel["RENDERER"] == "kgsl"
        assert parse_kv(policy.read_text())["MODE"] == "manual"
        out = run_cmd(["bash", str(GPU_SESSION), "--print-env"], env).stdout
        assert f"{tmp}/opt/droidspaces/gpu/adreno/25.1.0" in out
        assert tree_digest(rootfs / "usr") == official_before

        # Active Mali upgrade preserves saved mali1 device, even when mali0 exists.
        (tmp / "dev/mali1").write_text("", encoding="utf-8")
        lf_manifest = tmp / "usr/share/droidspaces/gpu/mali-lfdevs.manifest"
        lf_sel = parse_kv((tmp / "usr/share/droidspaces/gpu/mali-lfdevs.manifest").read_text())
        lf_sha = hashlib.sha256(lf_manifest.read_bytes()).hexdigest()
        policy.write_text(
            "SCHEMA=1\nMODE=manual\nDRIVER_ID=mali-lfdevs\nGPU_FAMILY=mali-kbase\n"
            "PROVIDER=mali-lfdevs\nRENDERER=zink\nDRM_RENDER_NODE=none\nMALI_DEVICE=/dev/mali1\n",
            encoding="utf-8",
        )
        selected.write_text(
            "SCHEMA=1\nMODE=manual\nGPU_FAMILY=mali-kbase\nPROVIDER=mali-lfdevs\nRENDERER=zink\n"
            f"DRIVER_VERSION={lf_sel['DRIVER_VERSION']}\nDRM_RENDER_NODE=none\nMALI_DEVICE=/dev/mali1\n"
            f"MANIFEST_SHA256={lf_sha}\n",
            encoding="utf-8",
        )
        probe_log.write_text("")
        install_lfdevs(tmp, env, "pr153-v3")
        calls = probe_log.read_text().splitlines()
        assert calls and "mali=/dev/mali1" in calls[0], calls
        assert parse_kv(selected.read_text())["MALI_DEVICE"] == "/dev/mali1"
        # Remove saved mali1: upgrade must refuse and roll back, not fall back to mali0.
        lf_manifest = tmp / "usr/share/droidspaces/gpu/mali-lfdevs.manifest"
        lf_before = lf_manifest.read_text()
        sel_before = selected.read_text()
        (tmp / "dev/mali1").unlink()
        probe_mode.write_text("ok")
        probe_log.write_text("")
        archive_v4 = tmp / "lfdevs-v4.tar.gz"
        make_lfdevs_tarball(archive_v4)
        res = run_cmd([
            "bash", str(INSTALL_MESA), "--install-mali", "mali-lfdevs", "--archive", str(archive_v4),
            "--driver-version", "pr153-v4", "--allow-unverified-elf",
        ], env, check=False)
        assert res.returncode != 0, "missing saved mali1 must reject active upgrade"
        assert lf_manifest.read_text() == lf_before
        assert selected.read_text() == sel_before
        assert not (tmp / "opt/droidspaces/gpu/mali-lfdevs/pr153-v4").exists()
        assert tree_digest(rootfs / "usr") == official_before

        # Inactive uninstall removes only the requested provider.
        run_cmd(["bash", str(INSTALL_MESA), "--uninstall-mali", "mali-alhkxsj", "--mesa-only"], env)
        assert not (tmp / "usr/share/droidspaces/gpu/mali-alhkxsj.manifest").exists()
        assert not (tmp / "opt/droidspaces/gpu/mali-alhkxsj").exists()
        assert (tmp / "opt/droidspaces/gpu/adreno/25.1.0").is_dir()

        # Active Adreno uninstall with no hardware replacement refuses and rolls back.
        probe_mode.write_text("ok")
        run_cmd(["bash", str(GPU_CLI), "--set-profile", "adreno", "kgsl"], env)
        assert parse_kv(selected.read_text())["PROVIDER"] == "adreno"
        (tmp / "dev/mali0").unlink()
        res = run_cmd(["bash", str(INSTALL_MESA), "--uninstall-adreno", "--mesa-only"], env, check=False)
        assert res.returncode != 0
        assert (tmp / "opt/droidspaces/gpu/adreno/25.1.0").is_dir()
        assert selected.exists() and parse_kv(selected.read_text())["PROVIDER"] == "adreno"
        assert manifest.exists()
        # Restore mali0, then active uninstall can transition to mali-lfdevs.
        (tmp / "dev/mali0").write_text("", encoding="utf-8")
        probe_mode.write_text("ok")
        res = run_cmd(["bash", str(INSTALL_MESA), "--uninstall-adreno", "--mesa-only"], env)
        assert res.returncode == 0
        assert not (tmp / "usr/share/droidspaces/gpu/adreno.manifest").exists()
        assert not (tmp / "opt/droidspaces/gpu/adreno").exists()
        sel = parse_kv(selected.read_text())
        assert sel["PROVIDER"] == "mali-lfdevs", sel
        assert parse_kv(policy.read_text())["MODE"] == "auto"
        assert tree_digest(rootfs / "usr") == official_before


# ---------------------------------------------------------------------------
# 4. Last rename failure and concurrent upgrade/session
# ---------------------------------------------------------------------------

def test_rename_failure_and_concurrency() -> None:
    with tempfile.TemporaryDirectory(prefix="ds-three-tx-") as td:
        tmp = Path(td)
        env = setup_env(tmp)
        probe_bin = tmp / "bin/three-probe"
        probe_log = tmp / "three-probe.log"
        probe_mode = tmp / "three-probe.mode"
        create_probe(probe_bin, probe_log, probe_mode)
        probe_mode.write_text("ok")
        env["DROIDSPACES_GPU_PROBE_BIN"] = str(probe_bin)
        archive1 = tmp / "adreno-1.tar.gz"
        make_adreno_tarball(archive1)
        install_adreno(tmp, env, archive1, "25.0.0")
        run_cmd(["bash", str(GPU_CLI), "--set-profile", "adreno", "kgsl"], env)
        selected = Path(env["DROIDSPACES_GPU_SELECTED_FILE"])
        manifest = tmp / "usr/share/droidspaces/gpu/adreno.manifest"
        policy = Path(env["DROIDSPACES_GPU_POLICY_FILE"])
        before = {p: p.read_text() for p in (selected, manifest, policy)}
        mv_log = tmp / "mv-calls.log"
        real_mv = shutil.which("mv")
        assert real_mv
        mv_stub = tmp / "bin/mv"
        mv_stub.write_text(f"""#!/usr/bin/env bash
printf '%s\\n' "$*" >> {str(mv_log)!r}
last=""
for arg in "$@"; do last="$arg"; done
if [[ "$last" == {str(selected)!r} && ! -e {str(tmp / 'mv-failed-once')!r} ]]; then
    : > {str(tmp / 'mv-failed-once')!r}
    exit 1
fi
exec {real_mv!r} "$@"
""", encoding="utf-8")
        mv_stub.chmod(0o755)
        env_mv = {**env, "PATH": f"{tmp / 'bin'}:{env['PATH']}"}
        archive2 = tmp / "adreno-2.tar.gz"
        make_adreno_tarball(archive2)
        res = run_cmd([
            "bash", str(INSTALL_MESA), "--install-adreno", "--archive", str(archive2),
            "--mesa-only", "--driver-version", "25.1.0", "--allow-unverified-elf",
        ], env_mv, check=False)
        assert res.returncode != 0, "selected.conf final rename failure must fail upgrade"
        assert (tmp / "mv-failed-once").exists()
        for p, text in before.items():
            assert p.read_text() == text, f"rollback failed for {p}"
        for p in before:
            assert not Path(str(p) + ".prev").exists(), f"rollback must restore absence of {p}.prev"
        assert not (tmp / "opt/droidspaces/gpu/adreno/25.1.0").exists()
        out = run_cmd(["bash", str(GPU_SESSION), "--print-env"], env).stdout
        assert f"{tmp}/opt/droidspaces/gpu/adreno/25.0.0" in out

        # Concurrent active upgrade (slow probe under exclusive lock) + session readers.
        probe_mode.write_text("sleep_ok")
        archive3 = tmp / "adreno-3.tar.gz"
        make_adreno_tarball(archive3)
        upgrade = subprocess.Popen(
            [
                "bash", str(INSTALL_MESA), "--install-adreno", "--archive", str(archive3),
                "--mesa-only", "--driver-version", "25.2.0", "--allow-unverified-elf",
            ],
            env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        )
        import time
        time.sleep(0.2)
        readers = [
            subprocess.Popen(
                ["bash", str(GPU_SESSION), "--print-env"], env=env, text=True,
                stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            )
            for _ in range(4)
        ]
        up_out, up_err = upgrade.communicate(timeout=30)
        assert upgrade.returncode == 0, (up_out, up_err)
        results = []
        for proc in readers:
            out, err = proc.communicate(timeout=30)
            assert proc.returncode == 0, (out, err)
            results.append(out)
        assert all((f"{tmp}/opt/droidspaces/gpu/adreno/25.2.0" in r) or (f"{tmp}/opt/droidspaces/gpu/adreno/25.0.0" in r) for r in results)
        sel = parse_kv(selected.read_text())
        assert sel["DRIVER_VERSION"] == "25.2.0"
        assert Path(selected).read_text() and parse_kv(manifest.read_text())["DRIVER_VERSION"] == "25.2.0"


# ---------------------------------------------------------------------------
# 5. Legacy Issue #8 compatibility package lifecycle (stubbed dpkg/apt)
# ---------------------------------------------------------------------------

def _dpkg_stub(dest: Path) -> None:
    script = r'''#!/usr/bin/env python3
import io, json, os, sys, tarfile, time

state = os.environ["FAKE_DPKG_STATE"]
root = os.environ["DROIDSPACES_SYSTEM_ROOT"]
os.makedirs(state, exist_ok=True)

def pkg_state(name):
    p = os.path.join(state, name + ".json")
    if not os.path.exists(p):
        return None
    return json.load(open(p, encoding="utf-8"))

def all_pkgs():
    out = []
    for fn in sorted(os.listdir(state)):
        if fn.endswith(".json"):
            out.append(json.load(open(os.path.join(state, fn), encoding="utf-8")))
    return out

def parse_ar(data):
    if not data.startswith(b"!<arch>\n"):
        raise SystemExit("not an ar archive")
    pos = 8
    members = {}
    while pos + 60 <= len(data):
        hdr = data[pos:pos+60]
        name = hdr[0:16].decode("ascii", "replace").strip().rstrip("/")
        size = int(hdr[48:58].decode("ascii").strip() or "0")
        pos += 60
        members[name] = data[pos:pos+size]
        pos += size + (size % 2)
    return members

def read_deb(path):
    members = parse_ar(open(path, "rb").read())
    ctrl_tar = tarfile.open(fileobj=io.BytesIO(members["control.tar.gz"]), mode="r:gz")
    ctrl_text = ""
    for m in ctrl_tar.getmembers():
        if os.path.basename(m.name) == "control":
            ctrl_text = ctrl_tar.extractfile(m).read().decode("utf-8")
    fields, last = {}, None
    for line in ctrl_text.splitlines():
        if line.startswith(" ") and last:
            fields[last] += "\n" + line.strip()
        elif ":" in line:
            k, v = line.split(":", 1)
            last = k.strip()
            fields[last] = v.strip()
    data_tar = tarfile.open(fileobj=io.BytesIO(members["data.tar.gz"]), mode="r:gz")
    files, symlinks = {}, {}
    for m in data_tar.getmembers():
        rel = m.name.lstrip("./")
        if not rel:
            continue
        if m.issym():
            symlinks[rel] = m.linkname
        elif m.isfile():
            files[rel] = data_tar.extractfile(m).read()
    return fields, files, symlinks

def apply_files(files, symlinks):
    for rel, data in files.items():
        dst = os.path.join(root, rel)
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        if os.path.lexists(dst):
            os.unlink(dst)
        with open(dst, "wb") as fh:
            fh.write(data)
        os.chmod(dst, 0o644)
    for rel, target in symlinks.items():
        dst = os.path.join(root, rel)
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        if os.path.lexists(dst):
            os.unlink(dst)
        if target.startswith("/") and root != "/":
            # Keep absolute target meaning /usr/... on the real target root.
            pass
        os.symlink(target, dst)

def remove_files(pkg):
    for rel in pkg.get("files", []):
        dst = os.path.join(root, rel.lstrip("/"))
        if os.path.islink(dst) or os.path.isfile(dst):
            os.unlink(dst)

args = sys.argv[1:]
if not args:
    raise SystemExit(2)
if args[0] == "-i" or args[0] == "--install":
    deb = args[-1]
    with open(os.path.join(state, "install.log"), "a") as log:
        print(deb, file=log)
    fail_before = os.path.exists(os.path.join(state, "fail_install_before"))
    fail_after = os.path.exists(os.path.join(state, "fail_install_after"))
    if fail_before:
        raise SystemExit(1)
    fields, files, symlinks = read_deb(deb)
    name = fields["Package"]
    old = pkg_state(name)
    if old:
        remove_files(old)
    apply_files(files, symlinks)
    new = {
        "package": name,
        "version": fields["Version"],
        "provides": fields.get("Provides", ""),
        "depends": fields.get("Depends", ""),
        "arch": fields.get("Architecture", ""),
        "files": ["/" + rel for rel in list(files) + list(symlinks)],
    }
    with open(os.path.join(state, name + ".json"), "w", encoding="utf-8") as fh:
        json.dump(new, fh)
    if fail_after:
        raise SystemExit(1)
    sys.exit(0)
if args[0] in ("--remove", "-r"):
    name = args[-1]
    pkg = pkg_state(name)
    if not pkg:
        raise SystemExit(1)
    if os.path.exists(os.path.join(state, "fail_remove")):
        raise SystemExit(1)
    remove_files(pkg)
    os.unlink(os.path.join(state, name + ".json"))
    sys.exit(0)
raise SystemExit(2)
'''
    dest.write_text(script, encoding="utf-8")
    dest.chmod(0o755)


def _dpkg_query_stub(dest: Path) -> None:
    script = r'''#!/usr/bin/env python3
import json, os, sys

state = os.environ["FAKE_DPKG_STATE"]
root = os.environ["DROIDSPACES_SYSTEM_ROOT"]

def pkgs():
    out = []
    if not os.path.isdir(state):
        return out
    for fn in sorted(os.listdir(state)):
        if fn.endswith(".json"):
            out.append(json.load(open(os.path.join(state, fn), encoding="utf-8")))
    return out

args = sys.argv[1:]
fmt = ""
target = ""
if "-W" in args or "--show" in args:
    i = args.index("-W") if "-W" in args else args.index("--show")
    if "-f" in args:
        fmt = args[args.index("-f") + 1]
    elif any(a.startswith("-f=") for a in args):
        fmt = next(a[3:] for a in args if a.startswith("-f="))
    rest = [a for a in args if not a.startswith("-") and a != fmt]
    if rest:
        target = rest[-1]
    if "${Provides}" in fmt:
        for p in pkgs():
            arch = p.get("arch", "arm64")
            name = p["package"] + (":" + arch if "binary:Package" in fmt else "")
            print(f"{name}\t{p.get('status', 'ii ')}\t{p.get('provides','')}\t{arch}")
        sys.exit(0)
    if "db:Status-Abbrev" in fmt and "Version" in fmt:
        for p in pkgs():
            if target and p["package"] != target:
                continue
            print(f"ii\t{p['version']}")
        sys.exit(0)
    if "Version" in fmt:
        for p in pkgs():
            if p["package"] == target:
                sys.stdout.write(p["version"])
                sys.exit(0)
        sys.exit(1)
if "-S" in args or "--search" in args:
    path = args[-1]
    for p in pkgs():
        if path in p.get("files", []):
            print(f"{p['package']}: {path}")
            sys.exit(0)
    sys.exit(1)
if "-L" in args or "--listfiles" in args:
    pkg = args[-1]
    for p in pkgs():
        if p["package"] == pkg:
            for f in p.get("files", []):
                print(f)
            sys.exit(0)
    sys.exit(1)
sys.exit(1)
'''
    dest.write_text(script, encoding="utf-8")
    dest.chmod(0o755)


def _apt_stub(dest: Path) -> None:
    script = r'''#!/usr/bin/env bash
set -euo pipefail
state="${FAKE_DPKG_STATE:?}"
printf '%s\n' "$*" >> "$state/apt.log"
if [[ "${1:-}" == "-s" && "${2:-}" == "remove" ]]; then
    printf 'Purg droidspaces-turnip-icd:arm64 [1.0]\n'
    if [[ -n "${FAKE_APT_COLLATERAL:-}" ]]; then
        printf 'Remv %s [1.0]\n' "$FAKE_APT_COLLATERAL"
    fi
    exit 0
fi
if [[ "${1:-}" == "remove" ]]; then
    exit 0
fi
exit 0
'''
    dest.write_text(script, encoding="utf-8")
    dest.chmod(0o755)


def _setup_compat_env(tmp: Path) -> tuple[dict[str, str], Path, Path]:
    env = setup_env(tmp, mode="legacy")
    rootfs = Path(env["DROIDSPACES_SYSTEM_ROOT"])
    # Legacy overlay Turnip files directly under /usr of the target rootfs.
    icd = rootfs / "usr/share/vulkan/icd.d/freedreno_icd.aarch64.json"
    lib = rootfs / "usr/lib/aarch64-linux-gnu/libvulkan_freedreno.so"
    icd.write_text(json.dumps({"file_format_version": "1.0.0", "ICD": {"library_path": "/usr/lib/aarch64-linux-gnu/libvulkan_freedreno.so"}}), encoding="utf-8")
    lib.write_bytes(ELF_AARCH64_VK)
    state = tmp / "fake-dpkg-state"
    state.mkdir(parents=True, exist_ok=True)
    bin_dir = tmp / "compat-bin"
    bin_dir.mkdir(parents=True, exist_ok=True)
    _dpkg_stub(bin_dir / "dpkg")
    _dpkg_query_stub(bin_dir / "dpkg-query")
    _apt_stub(bin_dir / "apt-get")
    env["FAKE_DPKG_STATE"] = str(state)
    env["PATH"] = f"{bin_dir}:{env['PATH']}"
    return env, rootfs, state


def _installed_compat(state: Path) -> dict | None:
    p = state / "droidspaces-turnip-icd.json"
    return json.loads(p.read_text()) if p.exists() else None


def test_legacy_turnip_icd_compat() -> None:
    with tempfile.TemporaryDirectory(prefix="ds-three-compat-") as td:
        tmp = Path(td)
        env, rootfs, state = _setup_compat_env(tmp)
        cmd = ["bash", str(INSTALL_MESA), "--install-turnip-icd-compat"]

        # An ARM32 provider cannot satisfy an ARM64 application's dependency.
        foreign = state / "vulkan-armhf.json"
        foreign.write_text(json.dumps({"package": "vulkan-armhf", "version": "1",
                                      "arch": "armhf", "provides": "vulkan-icd", "files": []}))
        # Install compat package; validate Provides and managed files.
        run_cmd(cmd, env)
        pkg = _installed_compat(state)
        assert pkg is not None
        assert pkg["provides"] == "vulkan-icd"
        foreign.unlink()
        assert pkg["arch"] == "arm64"
        assert pkg["version"].startswith("1.0+")
        assert "/usr/share/vulkan/icd.d/freedreno_icd.aarch64.json" in pkg["files"]
        assert "/usr/lib/aarch64-linux-gnu/libvulkan_freedreno.so" in pkg["files"]
        assert "mesa-vulkan-drivers" not in pkg["provides"]
        # Generated deb control/payload checks.
        cache_deb = rootfs / "var/lib/droidspaces-turnip-icd/last.deb"
        assert cache_deb.is_file()
        ver1 = pkg["version"]
        icd_listing = sorted(p.name for p in (rootfs / "usr/share/vulkan/icd.d").iterdir())
        assert icd_listing.count("freedreno_icd.aarch64.json") == 1
        assert not any(n.startswith("droidspaces") for n in icd_listing)

        # Repeated install is idempotent (no duplicate registration/package churn).
        log_before = (state / "apt.log").read_text() if (state / "apt.log").exists() else ""
        res = run_cmd(cmd, env)
        msg = res.stdout + res.stderr
        assert ("已是所需版本" in msg) or ("already at the required version" in msg) or ("未重复安装" in msg), msg
        assert _installed_compat(state)["version"] == ver1
        log_after = (state / "apt.log").read_text() if (state / "apt.log").exists() else ""
        assert log_after == log_before

        # Upgrade failure after partial dpkg apply rolls back old package/files.
        lib = rootfs / "usr/lib/aarch64-linux-gnu/libvulkan_freedreno.so"
        old_lib = lib.read_bytes()
        (state / "fail_install_after").write_text("1")
        (rootfs / "var/lib/droidspaces-tui/components").mkdir(parents=True, exist_ok=True)
        (rootfs / "var/lib/droidspaces-tui/components/mesa.version").write_text("99.0.0\n")
        res = run_cmd(cmd, env, check=False)
        assert res.returncode != 0, "compat upgrade failure must fail"
        assert _installed_compat(state)["version"] == ver1
        assert lib.read_bytes() == old_lib
        (state / "fail_install_after").unlink()
        # Re-run succeeds and records a newer version.
        run_cmd(cmd, env)
        pkg2 = _installed_compat(state)
        assert pkg2["version"] != ver1
        assert lib.read_bytes() == old_lib
        assert "/usr/lib/aarch64-linux-gnu/libvulkan_freedreno.so" in pkg2["files"]
        ver2 = pkg2["version"]

        # Removal with dependent application is refused; app is not removed.
        env_guard = {**env, "FAKE_APT_COLLATERAL": "chatgpt-arm64"}
        res = run_cmd(["bash", str(INSTALL_MESA), "--uninstall-turnip-icd-compat"], env_guard, check=False)
        assert res.returncode != 0
        assert "chatgpt-arm64" in (res.stdout + res.stderr)
        assert _installed_compat(state) is not None
        assert lib.is_file() and (rootfs / "usr/share/vulkan/icd.d/freedreno_icd.aarch64.json").is_file()

        # Removal without dependents removes package, files, and cache.
        res = run_cmd(["bash", str(INSTALL_MESA), "--uninstall-turnip-icd-compat"], env)
        assert _installed_compat(state) is None
        assert not lib.exists()
        assert not (rootfs / "usr/share/vulkan/icd.d/freedreno_icd.aarch64.json").exists()
        assert not (rootfs / "var/lib/droidspaces-turnip-icd").exists()
        # Uninstall again is idempotent.
        run_cmd(["bash", str(INSTALL_MESA), "--uninstall-turnip-icd-compat"], env)

        # Existing provider package means no compat package is installed.
        other_state = state / "mesa-vulkan-drivers.json"
        other_state.write_text(json.dumps({
            "package": "mesa-vulkan-drivers", "version": "25.0.0-1",
            "provides": "vulkan-icd", "depends": "", "arch": "arm64",
            "files": ["/usr/share/vulkan/icd.d/freedreno_icd.aarch64.json"],
        }), encoding="utf-8")
        res = run_cmd(cmd, env)
        msg = res.stdout + res.stderr
        assert ("已有满足 vulkan-icd 的软件包" in msg) or ("already provided" in msg), msg
        assert _installed_compat(state) is None
        # A held but fully installed provider still satisfies the dependency.
        other_state.write_text(json.dumps({**json.loads(other_state.read_text()), "status": "hi "}))
        run_cmd(cmd, env)
        assert _installed_compat(state) is None
        other_state.unlink()

        # Missing driver: refuses and never registers an empty/fake package.
        icd = rootfs / "usr/share/vulkan/icd.d/freedreno_icd.aarch64.json"
        assert not icd.exists()
        res = run_cmd(cmd, env, check=False)
        assert res.returncode != 0
        assert _installed_compat(state) is None
        # Wrong provider JSON only -> refuses.
        icd.write_text("{}", encoding="utf-8")
        res = run_cmd(cmd, env, check=False)
        assert res.returncode != 0
        assert _installed_compat(state) is None
        # Duplicate ICD JSONs -> refuses duplicate registration.
        lib.write_bytes(ELF_AARCH64_VK)
        icd.write_text(json.dumps({"ICD": {"library_path": "/usr/lib/aarch64-linux-gnu/libvulkan_freedreno.so"}}), encoding="utf-8")
        dup = rootfs / "usr/share/vulkan/icd.d/freedreno_icd.json"
        dup.write_text(icd.read_text(), encoding="utf-8")
        res = run_cmd(cmd, env, check=False)
        assert res.returncode != 0
        dup.unlink()

        # Files owned by a real driver package: compat package strictly depends on it
        # and does not duplicate the owned payload files.
        owner_state = state / "droidspaces-turnip-driver.json"
        owner_state.write_text(json.dumps({
            "package": "droidspaces-turnip-driver", "version": "7.7",
            "provides": "", "depends": "", "arch": "arm64",
            "files": [
                "/usr/share/vulkan/icd.d/freedreno_icd.aarch64.json",
                "/usr/lib/aarch64-linux-gnu/libvulkan_freedreno.so",
            ],
        }), encoding="utf-8")
        run_cmd(cmd, env)
        pkg3 = _installed_compat(state)
        assert pkg3 is not None
        assert "droidspaces-turnip-driver (= 7.7)" in pkg3["depends"], pkg3
        # Its own file list should not include paths owned by the real package.
        assert "/usr/share/vulkan/icd.d/freedreno_icd.aarch64.json" not in pkg3["files"]
        assert "/usr/lib/aarch64-linux-gnu/libvulkan_freedreno.so" not in pkg3["files"]
        # Empty data.tar is legitimate when the driver is owned by a strict dependency.
        stamp = cache_deb.stat().st_mtime_ns
        run_cmd(cmd, env)
        assert cache_deb.stat().st_mtime_ns == stamp
        run_cmd(["bash", str(INSTALL_MESA), "--uninstall-turnip-icd-compat"], env)
        owner_state.unlink()

        # Universal image mode refuses legacy compat operations.
        (tmp / "etc/droidspaces/gpu-install-mode").write_text("universal\n")
        res = run_cmd(cmd, env, check=False)
        assert res.returncode != 0
        assert "APT" in (res.stdout + res.stderr) or "旧版" in (res.stdout + res.stderr)


def test_legacy_mesa_update_sync_and_rollback() -> None:
    with tempfile.TemporaryDirectory(prefix="ds-three-legacy-sync-") as td:
        tmp = Path(td)
        env, rootfs, state = _setup_compat_env(tmp)
        hold = rootfs / "etc/apt/preferences.d/hold-anland-package"
        hold.parent.mkdir(parents=True, exist_ok=True)
        hold_content = "# /etc/apt/preferences.d/hold-anland-package\nPin-Priority: -1\n"
        hold.write_text(hold_content, encoding="utf-8")
        run_cmd(["bash", str(INSTALL_MESA), "--install-turnip-icd-compat"], env)
        ver_old = _installed_compat(state)["version"]
        lib = rootfs / "usr/lib/aarch64-linux-gnu/libvulkan_freedreno.so"
        old_bytes = lib.read_bytes()
        work = tmp / "legacy-work"
        work.mkdir()
        (work / "archive.list").write_text(
            "./usr/share/vulkan/icd.d/freedreno_icd.aarch64.json\n"
            "./usr/lib/aarch64-linux-gnu/libvulkan_freedreno.so\n",
            encoding="utf-8",
        )
        new_bytes = old_bytes + b"\x00"

        def run_sync(fail_after: bool) -> subprocess.CompletedProcess[str]:
            marker = state / "fail_install_after"
            if fail_after:
                marker.write_text("1")
            elif marker.exists():
                marker.unlink()
            script = f"""
set -euo pipefail
source {str(INSTALL_MESA)!r}
WORK_DIR={str(work)!r}
export WORK_DIR
legacy_compat_prepare_update
python3 - <<'PY2'
from pathlib import Path
Path({str(lib)!r}).write_bytes(Path({str(lib)!r}).read_bytes() + b"\\x00")
PY2
legacy_compat_sync_after_mesa_change
"""
            return run_cmd(["bash", "-c", script], env, check=False)

        # Failed legacy update sync rolls back Turnip files and package version.
        res = run_sync(True)
        assert res.returncode != 0, (res.stdout, res.stderr)
        assert lib.read_bytes() == old_bytes
        assert _installed_compat(state)["version"] == ver_old
        assert hold.read_text() == hold_content

        # Successful legacy update sync upgrades compat package and keeps holds untouched.
        res = run_sync(False)
        assert res.returncode == 0, (res.stdout, res.stderr)
        assert lib.read_bytes() == new_bytes
        new_pkg = _installed_compat(state)
        assert new_pkg is not None and new_pkg["version"] != ver_old
        assert "/usr/lib/aarch64-linux-gnu/libvulkan_freedreno.so" in new_pkg["files"]
        assert hold.read_text() == hold_content, "legacy hold protection must not be modified"


# ---------------------------------------------------------------------------
# 6. Media decode + isolated Adreno online flow with stub curl
# ---------------------------------------------------------------------------

def _install_curl_stub(bin_dir: Path, release_dir: Path) -> None:
    script = f'''#!/usr/bin/env bash
set -euo pipefail
dest=""
url=""
prev=""
for arg in "$@"; do
    if [[ "$prev" == "-o" ]]; then dest="$arg"; fi
    if [[ "$arg" == http* ]]; then url="$arg"; fi
    prev="$arg"
done
name="${{url##*/}}"
src="{release_dir}/$name"
[[ -f "$src" ]] || exit 22
cp -- "$src" "$dest"
'''
    p = bin_dir / "curl"
    p.write_text(script, encoding="utf-8")
    p.chmod(0o755)
    uname = bin_dir / "uname"
    uname.write_text(
        '#!/usr/bin/env bash\n'
        'if [[ "${1:-}" == "-m" ]]; then echo aarch64; else /usr/bin/uname "$@" 2>/dev/null || echo Linux; fi\n',
        encoding="utf-8",
    )
    uname.chmod(0o755)
    ldconfig = bin_dir / "ldconfig"
    ldconfig.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
    ldconfig.chmod(0o755)
    ldd = bin_dir / "ldd"
    ldd.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
    ldd.chmod(0o755)


def _write_release_fixture(release_dir: Path, tmp: Path) -> tuple[Path, bytes, str]:
    archive = tmp / "mesa-for-android-container_25.0.0_debian_trixie_arm64.tar.gz"
    make_adreno_tarball(archive)
    media_bytes = ELF_AARCH64_NOVK
    media_name = "msm_drm_drv_video.so"
    archive_bytes = archive.read_bytes()
    sums_bytes = f"{hashlib.sha256(media_bytes).hexdigest()}  {media_name}\n".encode()
    manifest = (
        "format=1\n"
        "release_tag=mesa-for-android-container\n"
        "media_tag=test-media-1\n"
        "sha256\tsize\tasset\n"
        f"{hashlib.sha256(archive_bytes).hexdigest()}\t{len(archive_bytes)}\t{archive.name}\n"
        f"{hashlib.sha256(media_bytes).hexdigest()}\t{len(media_bytes)}\t{media_name}\n"
        f"{hashlib.sha256(sums_bytes).hexdigest()}\t{len(sums_bytes)}\tSHA256SUMS\n"
    )
    (release_dir / "mesa-distribution-manifest").write_text(manifest, encoding="utf-8")
    (release_dir / "mesa-versions-manifest").write_text(
        "format=1\nsha256\tsize\tasset\n"
        f"{hashlib.sha256(archive_bytes).hexdigest()}\t{len(archive_bytes)}\t{archive.name}\n",
        encoding="utf-8",
    )
    (release_dir / archive.name).write_bytes(archive_bytes)
    (release_dir / media_name).write_bytes(media_bytes)
    (release_dir / "SHA256SUMS").write_bytes(sums_bytes)
    return archive, media_bytes, "test-media-1"


def test_media_decode_and_online_isolated() -> None:
    with tempfile.TemporaryDirectory(prefix="ds-three-media-") as td:
        tmp = Path(td)
        env = setup_env(tmp)
        release = tmp / "release"
        release.mkdir()
        bin_dir = tmp / "net-bin"
        bin_dir.mkdir()
        _install_curl_stub(bin_dir, release)
        _write_release_fixture(release, tmp)
        env["PATH"] = f"{bin_dir}:{env['PATH']}"
        rootfs = Path(env["DROIDSPACES_SYSTEM_ROOT"])
        official_before = tree_digest(rootfs / "usr")

        # media-only install writes rooted independent driver and version record.
        run_cmd(["bash", str(INSTALL_MESA), "--media-only", "--1"], env)
        media_path = rootfs / "usr/lib/aarch64-linux-gnu/dri/msm_drm_drv_video.so"
        assert media_path.is_file() and media_path.read_bytes() == ELF_AARCH64_NOVK
        video_version = Path(env["DROIDSPACES_COMPONENT_STATE_DIR"]) / "video.version"
        assert video_version.is_file()
        text = video_version.read_text()
        assert "test-media-1" in text
        assert hashlib.sha256(ELF_AARCH64_NOVK).hexdigest() in text

        # media update with invalid checksum fails and leaves the existing driver intact.
        manifest = release / "mesa-distribution-manifest"
        saved_manifest = manifest.read_text()
        bad_manifest = saved_manifest.replace(
            f"{hashlib.sha256(ELF_AARCH64_NOVK).hexdigest()}\t{len(ELF_AARCH64_NOVK)}\tmsm_drm_drv_video.so",
            f"{'0'*64}\t{len(ELF_AARCH64_NOVK)}\tmsm_drm_drv_video.so",
        )
        manifest.write_text(bad_manifest, encoding="utf-8")
        res = run_cmd(["bash", str(INSTALL_MESA), "--media-only", "--1"], env, check=False)
        assert res.returncode != 0
        assert media_path.read_bytes() == ELF_AARCH64_NOVK
        manifest.write_text(saved_manifest, encoding="utf-8")

        # media-only uninstall removes driver and state.
        run_cmd(["bash", str(INSTALL_MESA), "--media-only", "--1", "--uninstall"], env)
        assert not media_path.exists()
        assert not video_version.exists()

        # Online isolated Adreno install includes media transaction, no /usr Mesa overwrite.
        run_cmd(["bash", str(INSTALL_MESA), "--install-adreno", "--1"], env)
        mf = parse_kv((tmp / "usr/share/droidspaces/gpu/adreno.manifest").read_text())
        assert mf["PREFIX"].endswith("/opt/droidspaces/gpu/adreno/25.0.0")
        assert Path(mf["ICD_PATH"]).is_file()
        assert media_path.is_file() and media_path.read_bytes() == ELF_AARCH64_NOVK
        assert video_version.is_file()
        assert tree_digest(rootfs / "usr") != official_before  # only media driver added
        added = set(tree_digest(rootfs / "usr")) - set(official_before)
        assert added == {"lib/aarch64-linux-gnu/dri/msm_drm_drv_video.so"}, added
        # Legacy universal --1 route also routes to isolated install (update same version).
        media_path.unlink()
        video_version.unlink()
        run_cmd(["bash", str(INSTALL_MESA), "--1"], env)
        assert Path(mf["ICD_PATH"]).is_file()
        assert media_path.read_bytes() == ELF_AARCH64_NOVK and video_version.is_file()
        assert not (tmp / "usr/share/droidspaces/gpu/adreno.manifest.prev").exists()
        # Universal --install-adreno must not touch system /usr Mesa files/ownership.
        assert (rootfs / "usr/share/vulkan/icd.d/freedreno_icd.aarch64.json").read_text() == json.dumps(
            {"ICD": {"library_path": "/usr/lib/aarch64-linux-gnu/libvulkan_freedreno.so"}}
        )
        # Active uninstall in universal via --uninstall --mesa-only removes isolated prefix only.
        run_cmd(["bash", str(INSTALL_MESA), "--uninstall-adreno", "--mesa-only"], env)
        assert not (tmp / "opt/droidspaces/gpu/adreno").exists()
        assert media_path.is_file(), "--mesa-only uninstall must preserve media driver"
        assert (rootfs / "usr/share/vulkan/icd.d/freedreno_icd.aarch64.json").is_file()


# ---------------------------------------------------------------------------
# 7. TUI universal/legacy entry points and probe privilege drop/permissions
# ---------------------------------------------------------------------------

def test_tui_universal_entry_points() -> None:
    with tempfile.TemporaryDirectory(prefix="ds-three-tui-") as td:
        tmp = Path(td)
        marker = tmp / "gpu-install-mode"
        marker.write_text("universal\n", encoding="utf-8")
        log = tmp / "invocations.log"
        tui = TUI_DIR / "droidspaces-tui.sh"
        base_script = f"""
set -euo pipefail
source {str(tui)!r}
clear_screen() {{ :; }}
draw_header() {{ :; }}
source_label() {{ printf 'test'; }}
confirm_run() {{ return 0; }}
pause_menu() {{ :; }}
component_supported() {{ return 0; }}
resolve_installer() {{ printf '%s' /bin/true; }}
invoke_component_installer() {{
    local comp="$1" installer="$2"; shift 2
    printf '%s|%s\\n' "$comp" "$*" >> {str(log)!r}
    return 0
}}
"""
        env = base.clean_base_env()
        env.update({
            "DROIDSPACES_GPU_INSTALL_MODE_FILE": str(marker),
            "DOWNLOAD_SOURCE": "1",
            "LANG": "C",
            "LC_ALL": "C",
        })
        run_cmd(["bash", "-c", base_script + "\nDOWNLOAD_SOURCE=1 run_component mesa Test\n"], env)
        run_cmd(["bash", "-c", base_script + "\nDOWNLOAD_SOURCE=1 run_component mesa Test --media-only\n"], env)
        run_cmd(["bash", "-c", base_script + "\nDOWNLOAD_SOURCE=1 run_component mesa Test --choose-version --mesa-only\n"], env)
        run_cmd(["bash", "-c", base_script + "\nCOMPONENT_INSTALLED[mesa]=true\nrun_component_uninstall mesa Test\n"], env)
        lines = log.read_text().splitlines()
        assert lines[0].endswith("|--1 --install-adreno"), lines
        assert lines[1].endswith("|--1 --media-only"), lines
        assert "--install-adreno" in lines[2] and "--choose-version" in lines[2], lines
        assert lines[3].endswith("|--uninstall-adreno"), lines

        marker.write_text("legacy\n", encoding="utf-8")
        log.write_text("", encoding="utf-8")
        run_cmd(["bash", "-c", base_script + "\nDOWNLOAD_SOURCE=1 run_component mesa Test\n"], env)
        run_cmd(["bash", "-c", base_script + "\nCOMPONENT_INSTALLED[mesa]=true\nrun_component_uninstall mesa Test\n"], env)
        lines = log.read_text().splitlines()
        assert lines[0].endswith("|--1"), lines
        assert lines[1].endswith("|--uninstall"), lines


def test_probe_privdrop_and_device_permission() -> None:
    with tempfile.TemporaryDirectory(prefix="ds-three-priv-") as td:
        tmp = Path(td)
        env = base.build_fixture_env(tmp)
        env["FAKE_PRIV_LOG"] = str(tmp / "priv.log")
        dev_file = tmp / "dev/kgsl-3d0"
        dev_file.write_text("", encoding="utf-8")
        fake_setpriv = tmp / "bin/setpriv"
        fake_setpriv.write_text(f"""#!/usr/bin/env bash
set -euo pipefail
printf '%s\\n' "$*" >> "$FAKE_PRIV_LOG"
reuid=''
while (($# > 0)); do
    case "$1" in
        --reuid=*) reuid="${{1#--reuid=}}" ;;
        --) shift; break ;;
    esac
    shift
done
if [[ "$reuid" == "12345" ]]; then
    # Simulate a desktop user that cannot read a 0600 file owned by uid 1000.
    target="${{@: -1}}"
    mode="$(stat -c '%a' "$target" 2>/dev/null || echo 000)"
    if [[ "$mode" == 600 || "$mode" == 400 ]]; then exit 1; fi
fi
exec "$@"
""", encoding="utf-8")
        fake_setpriv.chmod(0o755)
        env["PATH"] = f"{tmp / 'bin'}:{env['PATH']}"
        env["DROIDSPACES_GPU_PROBE_USER"] = "12345"
        common = TUI_DIR / "lib/gpu-common.sh"
        script = f"""
source {str(common)!r}
gpu_resolve_probe_user_for_uid 0
printf 'drop=%s uid=%s\\n' "$GPU_PROBE_DROP_PRIVS" "$GPU_PROBE_UID"
if gpu_dev_accessible_rw_for_probe {str(tmp / 'dev')!r} /dev/kgsl-3d0; then echo accessible; else echo denied; fi
"""
        dev_file.chmod(0o600)
        out = run_cmd(["bash", "-c", script], env).stdout
        assert "drop=true uid=12345" in out, out
        assert "denied" in out, out
        assert "test -r" in (tmp / "priv.log").read_text()
        dev_file.chmod(0o666)
        (tmp / "priv.log").write_text("", encoding="utf-8")
        out = run_cmd(["bash", "-c", script], env).stdout
        assert "accessible" in out, out
        # Failing closed for root/invalid explicit probe user is still enforced.
        res = run_cmd(["bash", "-c", f"source {str(common)!r}; gpu_resolve_probe_user_for_uid 0"], {**env, "DROIDSPACES_GPU_PROBE_USER": "root"}, check=False)
        assert res.returncode != 0


def test_same_version_different_manifest_restore() -> None:
    with tempfile.TemporaryDirectory(prefix="ds-three-restore-") as td:
        tmp = Path(td)
        env = setup_env(tmp)
        probe_bin = tmp / "bin/restore-probe"
        probe_log = tmp / "restore-probe.log"
        probe_mode = tmp / "restore-probe.mode"
        create_probe(probe_bin, probe_log, probe_mode)
        probe_mode.write_text("ok")
        env["DROIDSPACES_GPU_PROBE_BIN"] = str(probe_bin)
        write_software_fixture(tmp, env)
        md = Path(env["DROIDSPACES_GPU_MANIFEST_DIR"])
        manifest = md / "software.manifest"
        rootfs = Path(env["DROIDSPACES_SYSTEM_ROOT"])
        run_cmd(["bash", str(GPU_CLI), "--set-profile", "software", "llvmpipe"], env)
        icd_a = manifest.read_text()
        icd_a_path = parse_kv(icd_a)["ICD_PATH"]
        (md / "software.manifest.prev").write_text(icd_a, encoding="utf-8")
        # Same DRIVER_VERSION but a different Lavapipe ICD/manifest identity.
        icd_b_path = rootfs / "usr/share/vulkan/icd.d/lvp_icd_b.aarch64.json"
        lib_b_path = rootfs / "usr/lib/aarch64-linux-gnu/libvulkan_lvp_b.so"
        lib_b_path.write_bytes(ELF_AARCH64_VK)
        icd_b_path.write_text(
            json.dumps({"file_format_version": "1.0.0", "ICD": {"library_path": str(lib_b_path)}}),
            encoding="utf-8",
        )
        manifest_b = icd_a.replace(icd_a_path, str(icd_b_path)).replace(
            str(rootfs / "usr/lib/aarch64-linux-gnu/libvulkan_lvp.so"), str(lib_b_path)
        )
        manifest.write_text(manifest_b, encoding="utf-8")
        run_cmd(["bash", str(GPU_CLI), "--set-profile", "software", "llvmpipe"], env)
        selected = Path(env["DROIDSPACES_GPU_SELECTED_FILE"])
        sha_a = hashlib.sha256(icd_a.encode()).hexdigest()
        sha_b = hashlib.sha256(manifest_b.encode()).hexdigest()
        assert parse_kv(selected.read_text())["MANIFEST_SHA256"] == sha_b
        run_cmd(["bash", str(GPU_CLI), "--restore-previous"], env)
        assert manifest.read_text() == icd_a
        assert parse_kv(selected.read_text())["MANIFEST_SHA256"] == sha_a
        out = run_cmd(["bash", str(GPU_SESSION), "--print-env"], env).stdout
        assert f"export VK_DRIVER_FILES={icd_a_path}" in out, out


def test_llvm_and_generic_library_isolation() -> None:
    with tempfile.TemporaryDirectory(prefix="ds-three-llvm-") as td:
        tmp = Path(td)
        env = setup_env(tmp)
        archive = tmp / "mesa-for-android-container_25.0.0_debian_trixie_arm64.tar.gz"
        make_adreno_tarball(archive)
        install_adreno(tmp, env, archive, "25.0.0")
        manifest = tmp / "usr/share/droidspaces/gpu/adreno.manifest"
        manifest_before = manifest.read_text()

        # Generic LLVM library by filename must be rejected.
        llvm_file = tmp / "adreno-llvm-file.tar.gz"
        make_adreno_tarball(
            llvm_file,
            extra_files={"usr/lib/aarch64-linux-gnu/libLLVM.so.21.1": ELF_AARCH64_NOVK},
        )
        res = run_cmd([
            "bash", str(INSTALL_MESA), "--install-adreno", "--archive", str(llvm_file),
            "--mesa-only", "--driver-version", "26.1.0", "--allow-unverified-elf",
        ], env, check=False)
        assert res.returncode != 0, "libLLVM.so must not be exposed on LD_LIBRARY_PATH"
        assert "libLLVM" in (res.stdout + res.stderr), res.stderr

        # Forbidden library alias (symlink) must be rejected.
        llvm_alias = tmp / "adreno-llvm-alias.tar.gz"
        make_adreno_tarball(
            llvm_alias,
            extra_symlinks={"usr/lib/aarch64-linux-gnu/libLLVM.so.21": "libEGL_mesa.so.0.0.0"},
        )
        res = run_cmd([
            "bash", str(INSTALL_MESA), "--install-adreno", "--archive", str(llvm_alias),
            "--mesa-only", "--driver-version", "26.1.1", "--allow-unverified-elf",
        ], env, check=False)
        assert res.returncode != 0, "forbidden symlink alias must be rejected"

        # Allowed-looking graphic filename carrying a forbidden SONAME must be rejected.
        soname_file = tmp / "adreno-llvm-soname.tar.gz"
        make_adreno_tarball(
            soname_file,
            extra_files={
                "usr/lib/aarch64-linux-gnu/libgbm_runtime.so.1": make_aarch64_elf_with_soname("libLLVM.so.21.1")
            },
        )
        res = run_cmd([
            "bash", str(INSTALL_MESA), "--install-adreno", "--archive", str(soname_file),
            "--mesa-only", "--driver-version", "26.1.2", "--allow-unverified-elf",
        ], env, check=False)
        assert res.returncode != 0, "forbidden SONAME must be rejected"
        assert "libLLVM" in (res.stdout + res.stderr), res.stderr

        assert manifest.read_text() == manifest_before
        assert not (tmp / "opt/droidspaces/gpu/adreno/26.1.0").exists()
        assert not (tmp / "opt/droidspaces/gpu/adreno/26.1.1").exists()
        assert not (tmp / "opt/droidspaces/gpu/adreno/26.1.2").exists()
        prefix = tmp / "opt/droidspaces/gpu/adreno/25.0.0"
        assert not list(prefix.rglob("libLLVM.so*"))
        out = run_cmd(["bash", str(GPU_SESSION), "--print-env"], env, check=False)
        assert str(prefix) not in out.stderr


def test_same_version_payload_immutability() -> None:
    with tempfile.TemporaryDirectory(prefix="ds-three-samever-") as td:
        tmp = Path(td)
        env = setup_env(tmp)
        probe_bin = tmp / "bin/same-probe"
        probe_log = tmp / "same-probe.log"
        probe_mode = tmp / "same-probe.mode"
        create_probe(probe_bin, probe_log, probe_mode)
        probe_mode.write_text("ok")
        env["DROIDSPACES_GPU_PROBE_BIN"] = str(probe_bin)

        archive_a = tmp / "adreno-a.tar.gz"
        archive_b = tmp / "adreno-b.tar.gz"
        make_adreno_tarball(archive_a, vk_elf=ELF_AARCH64_VK)
        make_adreno_tarball(archive_b, vk_elf=ELF_AARCH64_VK + b"\x00B")
        install_adreno(tmp, env, archive_a, "25.0.0")
        run_cmd(["bash", str(GPU_CLI), "--set-profile", "adreno", "kgsl"], env)
        manifest = tmp / "usr/share/droidspaces/gpu/adreno.manifest"
        selected = Path(env["DROIDSPACES_GPU_SELECTED_FILE"])
        policy = Path(env["DROIDSPACES_GPU_POLICY_FILE"])
        prefix = tmp / "opt/droidspaces/gpu/adreno/25.0.0"
        lib = prefix / "usr/lib/aarch64-linux-gnu/libvulkan_freedreno.so"
        state_before = {p: p.read_bytes() for p in (manifest, selected, policy)}
        tree_before = tree_digest(prefix)
        lib_sha = hashlib.sha256(lib.read_bytes()).hexdigest()

        # Same version, different binary content must be rejected without touching state.
        res = run_cmd([
            "bash", str(INSTALL_MESA), "--install-adreno", "--archive", str(archive_b),
            "--mesa-only", "--driver-version", "25.0.0", "--allow-unverified-elf",
        ], env, check=False)
        assert res.returncode != 0, "same-version different payload overwrite must be rejected"
        assert "拒绝覆盖" in (res.stdout + res.stderr) or "Refusing to overwrite" in (res.stdout + res.stderr), res.stderr
        for p, data in state_before.items():
            assert p.read_bytes() == data, f"state changed after rejected overwrite: {p}"
        assert tree_digest(prefix) == tree_before
        assert hashlib.sha256(lib.read_bytes()).hexdigest() == lib_sha
        out = run_cmd(["bash", str(GPU_SESSION), "--print-env"], env).stdout
        assert f"export LD_LIBRARY_PATH={prefix}/usr/lib/aarch64-linux-gnu" in out, out
        assert "export VK_DRIVER_FILES=" in out and str(prefix) in out
        # --restore-previous still yields the original library for the same version.
        run_cmd(["bash", str(GPU_CLI), "--restore-previous"], env, check=False)
        assert hashlib.sha256(lib.read_bytes()).hexdigest() == lib_sha

        # Byte-identical same-version reinstall is idempotent and keeps the same files.
        install_adreno(tmp, env, archive_a, "25.0.0")
        assert tree_digest(prefix) == tree_before
        assert hashlib.sha256(lib.read_bytes()).hexdigest() == lib_sha

        # Mali lfdevs: same-version different lib must also be rejected.
        install_lfdevs(tmp, env, "pr153-v1")
        lf_manifest = tmp / "usr/share/droidspaces/gpu/mali-lfdevs.manifest"
        lf_prefix = tmp / "opt/droidspaces/gpu/mali-lfdevs/pr153-v1"
        lf_lib = lf_prefix / "usr/lib/aarch64-linux-gnu/libvulkan_panfrost.so"
        lf_mf_before = lf_manifest.read_bytes()
        lf_lib_sha = hashlib.sha256(lf_lib.read_bytes()).hexdigest()
        lf_tree = tree_digest(lf_prefix)
        lf_changed = tmp / "lfdevs-same-version-changed.tar.gz"
        icd = {"file_format_version": "1.0.0", "ICD": {"library_path": "libvulkan_panfrost.so", "api_version": "1.3.274"}}
        make_tar(
            lf_changed,
            {
                "usr/lib/aarch64-linux-gnu/libvulkan_panfrost.so": ELF_AARCH64_VK + b"X",
                "usr/lib/aarch64-linux-gnu/libEGL_mesa.so.0": ELF_AARCH64_NOVK,
                "usr/lib/aarch64-linux-gnu/dri/libdril_dri.so": ELF_AARCH64_NOVK,
                "usr/lib/aarch64-linux-gnu/gbm/dri_gbm.so": ELF_AARCH64_NOVK,
                "usr/share/vulkan/icd.d/panfrost_icd.aarch64.json": json.dumps(icd).encode(),
                "usr/share/glvnd/egl_vendor.d/50_mesa.json": b'{"file_format_version":"1.0.0","ICD":{"library_path":"libEGL_mesa.so.0"}}\n',
            },
            {
                "usr/lib/aarch64-linux-gnu/dri/zink_dri.so": "libdril_dri.so",
                "usr/lib/aarch64-linux-gnu/dri/panfrost_dri.so": "libdril_dri.so",
            },
        )
        res = run_cmd([
            "bash", str(INSTALL_MESA), "--install-mali", "mali-lfdevs", "--archive", str(lf_changed),
            "--driver-version", "pr153-v1", "--allow-unverified-elf",
        ], env, check=False)
        assert res.returncode != 0, "same-version Mali overwrite must be rejected"
        assert lf_manifest.read_bytes() == lf_mf_before
        assert tree_digest(lf_prefix) == lf_tree
        assert hashlib.sha256(lf_lib.read_bytes()).hexdigest() == lf_lib_sha

        # Alhkxsj dual package: same-version GL-only content change must be rejected.
        vk1 = tmp / "al-same-vk.deb"
        gl1 = tmp / "al-same-gl.deb"
        make_alhkxsj_debs(vk1, gl1, version="1.0")
        run_cmd([
            "bash", str(INSTALL_MESA), "--install-mali", "mali-alhkxsj",
            "--debs", str(vk1), str(gl1), "--driver-version", "1.0", "--allow-unverified-elf",
        ], env)
        al_manifest = tmp / "usr/share/droidspaces/gpu/mali-alhkxsj.manifest"
        al_prefix = tmp / "opt/droidspaces/gpu/mali-alhkxsj/1.0"
        al_mf_before = al_manifest.read_bytes()
        al_tree = tree_digest(al_prefix)
        gl_changed = tmp / "al-same-gl-changed.deb"
        make_deb(gl_changed, "panfrost-zink-gl", "1.0", "arm64", {
            "usr/lib/aarch64-linux-gnu/libEGL_mesa.so.0": ELF_AARCH64_NOVK,
            "usr/lib/aarch64-linux-gnu/dri/zink_dri.so": ELF_AARCH64_NOVK + b"Z",
            "usr/lib/aarch64-linux-gnu/dri/panfrost_dri.so": ELF_AARCH64_NOVK,
            "usr/lib/aarch64-linux-gnu/gbm/dri_gbm.so": ELF_AARCH64_NOVK,
            "usr/share/glvnd/egl_vendor.d/50_mesa.json": b'{"file_format_version":"1.0.0","ICD":{"library_path":"libEGL_mesa.so.0"}}\n',
        })
        res = run_cmd([
            "bash", str(INSTALL_MESA), "--install-mali", "mali-alhkxsj",
            "--debs", str(vk1), str(gl_changed), "--driver-version", "1.0", "--allow-unverified-elf",
        ], env, check=False)
        assert res.returncode != 0, "same-version Alhkxsj GL-only overwrite must be rejected"
        assert al_manifest.read_bytes() == al_mf_before
        assert tree_digest(al_prefix) == al_tree


def test_identical_reinstall_preserves_rollback() -> None:
    for provider, active in (("adreno", True), ("mali-lfdevs", True),
                             ("mali-alhkxsj", True), ("adreno", False)):
        with tempfile.TemporaryDirectory(prefix="ds-identical-reinstall-") as td:
            tmp = Path(td)
            env = setup_env(tmp)
            probes = tmp / "probes"
            create_probe(tmp / "probe", probes, tmp / "mode")
            env["DROIDSPACES_GPU_PROBE_BIN"] = str(tmp / "probe")
            cli = ["bash", str(GPU_CLI)]
            mf = Path(env["DROIDSPACES_GPU_MANIFEST_DIR"]) / f"{provider}.manifest"
            pf = Path(env["DROIDSPACES_GPU_POLICY_FILE"])
            sf = Path(env["DROIDSPACES_GPU_SELECTED_FILE"])

            def command(version: str) -> list[str]:
                archive = tmp / f"{version}.tar.gz"
                lib = ELF_AARCH64_VK + version.encode()
                if provider == "adreno":
                    make_adreno_tarball(archive, vk_elf=lib)
                    args = ["--install-adreno", "--mesa-only", "--archive", str(archive)]
                elif provider == "mali-lfdevs":
                    make_lfdevs_tarball(archive)
                    args = ["--install-mali", provider, "--archive", str(archive)]
                else:
                    vk, gl = tmp / f"{version}-vk.deb", tmp / f"{version}-gl.deb"
                    make_alhkxsj_debs(vk, gl, version=version, vk_elf=lib)
                    args = ["--install-mali", provider, "--debs", str(vk), str(gl)]
                return ["bash", str(INSTALL_MESA), *args, "--driver-version", version, "--allow-unverified-elf"]

            old, new = command("24.0.0"), command("25.0.0")
            run_cmd(old, env)
            run_cmd([*cli, "--set-profile", provider, "kgsl" if provider == "adreno" else "zink"], env)
            original = parse_kv(mf.read_text())
            old_bytes = Path(original["ICD_LIB_PATH"]).read_bytes()
            if not active:
                write_software_fixture(tmp, env)
                run_cmd([*cli, "--set-profile", "software", "llvmpipe"], env)
            run_cmd(new, env)
            files = [p for f in (mf, pf, sf) for p in (f, Path(str(f) + ".prev"))]
            before = {p: p.read_bytes() for p in [*files, probes]}
            run_cmd(new, env)
            for path, content in before.items():
                assert path.read_bytes() == content, (provider, active, path)
            run_cmd([*cli, "--restore-previous"], env)
            assert parse_kv(sf.read_text())["DRIVER_VERSION"] == "24.0.0"
            assert parse_kv(mf.read_text()) == original
            out = run_cmd(["bash", str(GPU_SESSION), "--print-env"], env).stdout
            assert original["ICD_PATH"] in out and "/25.0.0/" not in out, out
            assert Path(original["ICD_LIB_PATH"]).read_bytes() == old_bytes
            # An explicit switch to another version already on disk still commits.
            run_cmd(new, env)
            assert parse_kv(sf.read_text())["DRIVER_VERSION"] == "25.0.0"


def test_media_failure_transaction_rollback() -> None:
    for label, with_old_media in (("no-old-media", False), ("with-old-media", True)):
        with tempfile.TemporaryDirectory(prefix=f"ds-three-media-tx-{label}-") as td:
            tmp = Path(td)
            env = setup_env(tmp)
            probe_bin = tmp / "bin/media-probe"
            probe_log = tmp / "media-probe.log"
            probe_mode = tmp / "media-probe.mode"
            create_probe(probe_bin, probe_log, probe_mode)
            probe_mode.write_text("ok")
            env["DROIDSPACES_GPU_PROBE_BIN"] = str(probe_bin)
            release = tmp / "release"
            release.mkdir()
            net_bin = tmp / "net-bin"
            net_bin.mkdir()
            _install_curl_stub(net_bin, release)
            _write_release_fixture(release, tmp)
            env["PATH"] = f"{net_bin}:{env['PATH']}"
            rootfs = Path(env["DROIDSPACES_SYSTEM_ROOT"])
            component_dir = Path(env["DROIDSPACES_COMPONENT_STATE_DIR"])

            archive24 = tmp / "adreno-24.tar.gz"
            make_adreno_tarball(archive24)
            install_adreno(tmp, env, archive24, "24.0.0")
            run_cmd(["bash", str(GPU_CLI), "--set-profile", "adreno", "kgsl"], env)
            media_path = rootfs / "usr/lib/aarch64-linux-gnu/dri/msm_drm_drv_video.so"
            video_version = component_dir / "video.version"
            if with_old_media:
                run_cmd(["bash", str(INSTALL_MESA), "--media-only", "--1"], env)
                assert media_path.is_file() and video_version.is_file()

            manifest = tmp / "usr/share/droidspaces/gpu/adreno.manifest"
            selected = Path(env["DROIDSPACES_GPU_SELECTED_FILE"])
            policy = Path(env["DROIDSPACES_GPU_POLICY_FILE"])
            state_paths = [manifest, selected, policy]

            def state_snapshot() -> dict[str, bytes | None]:
                snap: dict[str, bytes | None] = {}
                for p in state_paths:
                    snap[str(p)] = p.read_bytes() if p.exists() else None
                    prev = Path(str(p) + ".prev")
                    snap[str(prev)] = prev.read_bytes() if prev.exists() else None
                return snap

            before = state_snapshot()
            prefix24 = tmp / "opt/droidspaces/gpu/adreno/24.0.0"
            prefix25 = tmp / "opt/droidspaces/gpu/adreno/25.0.0"
            prefix_before = tree_digest(prefix24)
            media_before = media_path.read_bytes() if media_path.exists() else None
            video_before = video_version.read_bytes() if video_version.exists() else None
            components_before = tree_digest(component_dir)
            usr_before = tree_digest(rootfs / "usr")

            real_mv = shutil.which("mv")
            assert real_mv
            mv_bin = tmp / "mv-bin"
            mv_bin.mkdir()
            marker = tmp / "media-mv-failed"
            mv_stub = mv_bin / "mv"
            mv_stub.write_text(f"""#!/usr/bin/env bash
set -euo pipefail
last=""
for arg in "$@"; do last="$arg"; done
if [[ "$last" == {str(media_path)!r} && ! -e {str(marker)!r} ]]; then
    : > {str(marker)!r}
    exit 1
fi
exec {real_mv!r} "$@"
""", encoding="utf-8")
            mv_stub.chmod(0o755)
            env_fail = {**env, "PATH": f"{mv_bin}:{env['PATH']}"}

            res = run_cmd(["bash", str(INSTALL_MESA), "--install-adreno", "--1"], env_fail, check=False)
            assert res.returncode != 0, f"{label}: media install failure must fail transaction"
            assert marker.exists(), f"{label}: injected media mv failure was not hit"
            assert state_snapshot() == before, f"{label}: manifest/selected/policy/.prev changed on rollback"
            assert not prefix25.exists(), f"{label}: new Adreno prefix left behind"
            assert tree_digest(prefix24) == prefix_before, f"{label}: old Adreno prefix changed"
            assert (media_path.read_bytes() if media_path.exists() else None) == media_before, f"{label}: media state changed"
            assert (video_version.read_bytes() if video_version.exists() else None) == video_before, f"{label}: video version changed"
            assert tree_digest(component_dir) == components_before, f"{label}: component state changed"
            assert tree_digest(rootfs / "usr") == usr_before, f"{label}: /usr changed"
            assert not list(media_path.parent.glob("msm_drm_drv_video.so.*")), f"{label}: media temp files left"
            out = run_cmd(["bash", str(GPU_SESSION), "--print-env"], env).stdout
            assert f"export LD_LIBRARY_PATH={prefix24}/usr/lib/aarch64-linux-gnu" in out, out
            assert "24.0.0" in out and "25.0.0" not in out, out


def test_compat_first_install_failure_and_cache_repair() -> None:
    with tempfile.TemporaryDirectory(prefix="ds-three-compat-tx-") as td:
        tmp = Path(td)
        env, rootfs, state = _setup_compat_env(tmp)
        icd = rootfs / "usr/share/vulkan/icd.d/freedreno_icd.aarch64.json"
        lib = rootfs / "usr/lib/aarch64-linux-gnu/libvulkan_freedreno.so"
        icd_before = icd.read_bytes()
        lib_before = lib.read_bytes()
        cmd = ["bash", str(INSTALL_MESA), "--install-turnip-icd-compat"]
        (state / "fail_install_after").write_text("1", encoding="utf-8")
        res = run_cmd(cmd, env, check=False)
        assert res.returncode != 0, "first compat install failure must fail"
        assert _installed_compat(state) is None, "failed first install left a package record"
        assert icd.read_bytes() == icd_before and lib.read_bytes() == lib_before, "unmanaged files not restored"
        cache = rootfs / "var/lib/droidspaces-turnip-icd/last.deb"
        assert not cache.exists()
        fail_log = rootfs / "var/lib/droidspaces-turnip-icd/last-install-failed.log"
        assert fail_log.is_file(), "failed install log was not preserved"
        assert str(fail_log) in (res.stdout + res.stderr), res.stderr
        assert not list((rootfs / "var/lib/droidspaces-turnip-icd").glob(".apply.*"))
        (state / "fail_install_after").unlink()

        # Retry without fault installs cleanly and stores the rollback cache.
        run_cmd(cmd, env)
        pkg = _installed_compat(state)
        assert pkg is not None and pkg["version"].startswith("1.0+")
        assert cache.is_file() and cache.stat().st_size > 0
        version = pkg["version"]

        # Same version with missing or corrupt cache must repair the cache in place.
        cache.unlink()
        res = run_cmd(cmd, env)
        assert cache.is_file(), "same-version run did not restore missing rollback cache"
        assert "修复" in (res.stdout + res.stderr) or "repaired" in (res.stdout + res.stderr), res.stdout + res.stderr
        assert _installed_compat(state)["version"] == version
        cache.write_bytes(b"corrupt-cache")
        res = run_cmd(cmd, env)
        assert cache.read_bytes().startswith(b"!<arch>\n"), "corrupt rollback cache was not replaced"
        assert _installed_compat(state)["version"] == version
        assert lib.read_bytes() == lib_before

    with tempfile.TemporaryDirectory(prefix="ds-three-compat-rollback-warn-") as td:
        tmp = Path(td)
        env, rootfs, state = _setup_compat_env(tmp)
        icd = rootfs / "usr/share/vulkan/icd.d/freedreno_icd.aarch64.json"
        lib = rootfs / "usr/lib/aarch64-linux-gnu/libvulkan_freedreno.so"
        icd_before = icd.read_bytes()
        lib_before = lib.read_bytes()
        (state / "fail_install_after").write_text("1", encoding="utf-8")
        (state / "fail_remove").write_text("1", encoding="utf-8")
        res = run_cmd(["bash", str(INSTALL_MESA), "--install-turnip-icd-compat"], env, check=False)
        assert res.returncode != 0
        message = res.stdout + res.stderr
        assert "回滚不完整" in message or "rollback was incomplete" in message, message
        assert "已回滚" not in message and "rolled back" not in message.lower(), message
        assert icd.read_bytes() == icd_before and lib.read_bytes() == lib_before
        assert _installed_compat(state) is not None, "simulated failed removal expected package state to remain"
        state_dir = rootfs / "var/lib/droidspaces-turnip-icd"
        snap_dirs = list(state_dir.glob(".apply.*"))
        assert len(snap_dirs) == 1, f"incomplete rollback snapshot not retained: {snap_dirs}"
        assert (snap_dirs[0] / "dpkg.log").is_file()
        assert (state_dir / "last-install-failed.log").is_file()
        assert str(snap_dirs[0]) in message, message


def test_compat_payload_cache_integrity() -> None:
    cmd = ["bash", str(INSTALL_MESA), "--install-turnip-icd-compat"]
    with tempfile.TemporaryDirectory(prefix="ds-compat-cache-") as td:
        env, rootfs, state = _setup_compat_env(Path(td))
        run_cmd(cmd, env)
        cache = rootfs / "var/lib/droidspaces-turnip-icd/last.deb"
        digest = cache.with_suffix(".deb.sha256")
        original = cache.read_bytes()
        start = original.index(b"data.tar.gz")
        corrupt = bytearray(original)
        corrupt[start + 60 + 16] ^= 1
        original_pkg = _installed_compat(state)
        drivers = tree_digest(rootfs / "usr")
        calls = (state / "install.log").read_bytes()
        assert digest.read_text().strip() == hashlib.sha256(original).hexdigest()
        # Exercise both the whole-deb digest and structural checks even when
        # the sidecar was generated over an already damaged archive.
        for damaged, update_digest in ((original[:start], False), (original[:start], True),
                                       (bytes(corrupt), True), (original, False)):
            cache.write_bytes(damaged)
            if update_digest:
                digest.write_text(hashlib.sha256(damaged).hexdigest() + "\n")
            elif damaged == original:
                digest.unlink()  # migrate a pre-checksum cache
            run_cmd(cmd, env)
            assert cache.read_bytes() == original
            assert digest.read_text().strip() == hashlib.sha256(original).hexdigest()
            assert _installed_compat(state) == original_pkg
            assert (state / "install.log").read_bytes() == calls

        # A different version cannot be used to regenerate the old package.
        version = rootfs / "var/lib/droidspaces-tui/components/mesa.version"
        version.parent.mkdir(parents=True, exist_ok=True)
        version.write_text("26.0.0\n")
        (state / "fail_install_after").touch()
        for damaged in (original[:start], bytes(corrupt), original):
            cache.write_bytes(damaged)
            if damaged == original:
                digest.write_text("0" * 64 + "\n")
            result = run_cmd(cmd, env, check=False)
            assert result.returncode != 0
            assert (state / "install.log").read_bytes() == calls
            assert _installed_compat(state) == original_pkg
            assert tree_digest(rootfs / "usr") == drivers


def test_root_uninstall_component_record_isolation() -> None:
    with tempfile.TemporaryDirectory(prefix="ds-three-uninstall-") as td:
        tmp = Path(td)
        env = setup_env(tmp)
        component_dir = Path(env["DROIDSPACES_COMPONENT_STATE_DIR"])
        component_dir.mkdir(parents=True, exist_ok=True)
        mesa_version = component_dir / "mesa.version"
        mesa_packages = component_dir / "mesa.packages.tsv"
        mesa_version.write_text("25.0.0\n")
        mesa_packages.write_text("mesa\t25.0.0\n")
        script = f"""
set -euo pipefail
source {str(INSTALL_MESA)!r}
MALI_PROVIDER=mali-lfdevs
INSTALL_SCOPE=mesa
MEDIA_DRIVER_INSTALL_PATH={str(tmp / 'no-media')!r}
isolated_cleanup_after_uninstall mali-lfdevs 0
[[ -f {str(mesa_version)!r} && -f {str(mesa_packages)!r} ]] || exit 41
isolated_cleanup_after_uninstall mali-alhkxsj 0
[[ -f {str(mesa_version)!r} && -f {str(mesa_packages)!r} ]] || exit 42
isolated_cleanup_after_uninstall adreno 0
[[ ! -e {str(mesa_version)!r} && ! -e {str(mesa_packages)!r} ]] || exit 43
"""
        res = run_cmd(["bash", "-c", script], env, check=False)
        assert res.returncode == 0, (res.returncode, res.stdout, res.stderr)


def test_alhkxsj_dual_package_binding() -> None:
    with tempfile.TemporaryDirectory(prefix="ds-three-alhkxsj-bind-") as td:
        tmp = Path(td)
        env = setup_env(tmp)
        vk1, gl1 = tmp / "vk-1.0.deb", tmp / "gl-1.0.deb"
        vk2, gl2 = tmp / "vk-2.0.deb", tmp / "gl-2.0.deb"
        make_alhkxsj_debs(vk1, gl1, version="1.0")
        make_alhkxsj_debs(vk2, gl2, version="2.0")
        vk1_sha = hashlib.sha256(vk1.read_bytes()).hexdigest()
        gl1_sha = hashlib.sha256(gl1.read_bytes()).hexdigest()
        manifest = tmp / "usr/share/droidspaces/gpu/mali-alhkxsj.manifest"

        def install_pair(vk: Path, gl: Path, version: str, check: bool = True):
            return run_cmd([
                "bash", str(INSTALL_MESA), "--install-mali", "mali-alhkxsj",
                "--debs", str(vk), str(gl), "--driver-version", version, "--allow-unverified-elf",
            ], env, check=check)

        # Mixed 1.0/2.0 packages must be rejected even when --driver-version matches 1.0.
        res = install_pair(vk1, gl2, "1.0", check=False)
        assert res.returncode != 0, "mixed Vulkan 1.0 + GL 2.0 must be rejected"
        assert not manifest.exists()
        assert not (tmp / "opt/droidspaces/gpu/mali-alhkxsj").exists()

        # Single Vulkan or single GL package is incomplete.
        res = run_cmd([
            "bash", str(INSTALL_MESA), "--install-mali", "mali-alhkxsj",
            "--debs", str(vk1), "--driver-version", "1.0", "--allow-unverified-elf",
        ], env, check=False)
        assert res.returncode != 0, "single Alhkxsj package must be rejected"
        res = install_pair(vk2, gl1, "1.0", check=False)
        assert res.returncode != 0, "mixed 2.0/1.0 packages must be rejected"
        assert not manifest.exists()

        # Correct same-version pair installs regardless of argument order and records both digests.
        install_pair(gl1, vk1, "1.0")
        mf = parse_kv(manifest.read_text())
        assert mf["DRIVER_VERSION"] == "1.0"
        assert mf["SOURCE_SHA256"] == f"sha256:{vk1_sha}:{gl1_sha}", mf
        assert vk1_sha in manifest.read_text() and gl1_sha in manifest.read_text()
        script = f"""
set -euo pipefail
source {str(TUI_DIR / 'lib' / 'gpu-common.sh')!r}
gpu_read_manifest {str(manifest)!r}
printf '%s\\n' "${{GPU_MANIFEST[SOURCE_SHA256]}}"
"""
        out = run_cmd(["bash", "-c", script], env).stdout.strip()
        assert out == f"sha256:{vk1_sha}:{gl1_sha}", out
        prefix = tmp / "opt/droidspaces/gpu/mali-alhkxsj/1.0"
        assert (prefix / "usr/share/vulkan/icd.d/panfrost_kbase_icd.aarch64.json").is_file()
        assert (prefix / "usr/lib/aarch64-linux-gnu/dri/zink_dri.so").is_file()

        # Byte-identical same-version reinstall is idempotent.
        tree_before = tree_digest(prefix)
        install_pair(vk1, gl1, "1.0")
        assert tree_digest(prefix) == tree_before

        # Changing only the GL package's version cannot update a Vulkan 1.0 install.
        res = install_pair(vk1, gl2, "2.0", check=False)
        assert res.returncode != 0, "GL-only version update must be rejected"
        assert parse_kv(manifest.read_text())["SOURCE_SHA256"] == f"sha256:{vk1_sha}:{gl1_sha}"
        assert not (tmp / "opt/droidspaces/gpu/mali-alhkxsj/2.0").exists()

        # Changing only GL payload at the same version is rejected by payload immutability.
        gl_changed = tmp / "gl-same-version-changed.deb"
        make_deb(gl_changed, "panfrost-zink-gl", "1.0", "arm64", {
            "usr/lib/aarch64-linux-gnu/libEGL_mesa.so.0": ELF_AARCH64_NOVK,
            "usr/lib/aarch64-linux-gnu/dri/zink_dri.so": ELF_AARCH64_NOVK + b"changed",
            "usr/lib/aarch64-linux-gnu/dri/panfrost_dri.so": ELF_AARCH64_NOVK,
            "usr/lib/aarch64-linux-gnu/gbm/dri_gbm.so": ELF_AARCH64_NOVK,
            "usr/share/glvnd/egl_vendor.d/50_mesa.json": b'{"file_format_version":"1.0.0","ICD":{"library_path":"libEGL_mesa.so.0"}}\n',
        })
        res = install_pair(vk1, gl_changed, "1.0", check=False)
        assert res.returncode != 0, "same-version GL-only payload change must be rejected"
        assert tree_digest(prefix) == tree_before
        assert parse_kv(manifest.read_text())["SOURCE_SHA256"] == f"sha256:{vk1_sha}:{gl1_sha}"

        # Alhkxsj package version must match the explicit --driver-version metadata.
        res = install_pair(vk2, gl2, "1.0", check=False)
        assert res.returncode != 0, "driver-version/package-version mismatch must be rejected"

    # Online path must preserve both package identities and reject version mismatch.
    with tempfile.TemporaryDirectory(prefix="ds-three-alhkxsj-online-") as td:
        tmp = Path(td)
        env = setup_env(tmp)
        release = tmp / "release"
        release.mkdir()
        net_bin = tmp / "net-bin"
        net_bin.mkdir()
        _install_curl_stub(net_bin, release)
        env["PATH"] = f"{net_bin}:{env['PATH']}"
        vk1, gl1 = tmp / "vk1.deb", tmp / "gl1.deb"
        vk2, gl2 = tmp / "vk2.deb", tmp / "gl2.deb"
        make_alhkxsj_debs(vk1, gl1, version="1.0")
        make_alhkxsj_debs(vk2, gl2, version="2.0")
        asset_vk = "Mali-Alhkxsj_1.0_vulkan_debian13_arm64.deb"
        asset_gl = "Mali-Alhkxsj_1.0_gl_debian13_arm64.deb"
        shutil.copy(vk1, release / asset_vk)
        shutil.copy(gl2, release / asset_gl)

        def write_online_manifest(vk_file: Path, gl_file: Path, vk_ver: str, gl_ver: str) -> None:
            vk_b, gl_b = vk_file.read_bytes(), gl_file.read_bytes()
            text = (
                "format=1\nrelease_tag=mesa-for-android-container\n\n"
                "sha256\tsize\tasset\tprovider\tversion\tsource_repo\tsource_ref\tdistro\tarch\tdepends\n"
                f"{hashlib.sha256(vk_b).hexdigest()}\t{len(vk_b)}\t{asset_vk}\tmali-alhkxsj\t{vk_ver}\t"
                "https://github.com/Alhkxsj/mesa\tkbase-test\tdebian13\tarm64\tlibc6,libdrm2\n"
                f"{hashlib.sha256(gl_b).hexdigest()}\t{len(gl_b)}\t{asset_gl}\tmali-alhkxsj\t{gl_ver}\t"
                "https://github.com/Alhkxsj/mesa\tkbase-test\tdebian13\tarm64\tlibglvnd0\n"
            )
            (release / "mali-kbase-distribution-manifest").write_text(text, encoding="utf-8")

        write_online_manifest(vk1, gl2, "1.0", "2.0")
        res = run_cmd([
            "bash", str(INSTALL_MESA), "--install-mali", "mali-alhkxsj", "--1",
            "--allow-unverified-elf",
        ], env, check=False)
        assert res.returncode != 0, "online mixed 1.0/2.0 Alhkxsj packages must be rejected"
        assert not (tmp / "usr/share/droidspaces/gpu/mali-alhkxsj.manifest").exists()
        assert not (tmp / "opt/droidspaces/gpu/mali-alhkxsj").exists()

        shutil.copy(gl1, release / asset_gl)
        write_online_manifest(vk1, gl1, "1.0", "1.0")
        run_cmd([
            "bash", str(INSTALL_MESA), "--install-mali", "mali-alhkxsj", "--1",
            "--allow-unverified-elf",
        ], env)
        mf = parse_kv((tmp / "usr/share/droidspaces/gpu/mali-alhkxsj.manifest").read_text())
        expected_sha = (
            f"sha256:{hashlib.sha256(vk1.read_bytes()).hexdigest()}:"
            f"{hashlib.sha256(gl1.read_bytes()).hexdigest()}"
        )
        assert mf["DRIVER_VERSION"] == "1.0"
        assert mf["SOURCE_SHA256"] == expected_sha, mf


def _install_dpkg_deb_and_dpkg_stubs(bin_dir: Path) -> None:
    """Install offline Python stubs for dpkg-deb (-f, --contents) and dpkg (--compare-versions)."""
    dpkg_deb = bin_dir / "dpkg-deb"
    dpkg_deb.write_text(r'''#!/usr/bin/env python3
import io
import os
import sys
import tarfile

def parse_ar(data: bytes) -> dict[str, bytes]:
    if not data.startswith(b"!<arch>\n"):
        raise SystemExit("not an ar archive")
    pos = 8
    members: dict[str, bytes] = {}
    while pos + 60 <= len(data):
        hdr = data[pos:pos + 60]
        name = hdr[0:16].decode("ascii", "replace").strip().rstrip("/")
        size = int(hdr[48:58].decode("ascii").strip() or "0")
        pos += 60
        members[name] = data[pos:pos + size]
        pos += size + (size % 2)
    return members

def find_member(members: dict[str, bytes], prefix: str) -> bytes:
    for name, payload in members.items():
        if name.startswith(prefix):
            return payload
    raise SystemExit(f"missing {prefix} member")

def read_control(deb_path: str) -> dict[str, str]:
    members = parse_ar(open(deb_path, "rb").read())
    ctrl_data = find_member(members, "control.tar")
    ctrl_text = ""
    with tarfile.open(fileobj=io.BytesIO(ctrl_data), mode="r:*") as tf:
        for m in tf.getmembers():
            if os.path.basename(m.name) == "control":
                f = tf.extractfile(m)
                if f is not None:
                    ctrl_text = f.read().decode("utf-8")
                break
    fields: dict[str, str] = {}
    last = None
    for line in ctrl_text.splitlines():
        if line.startswith((" ", "\t")) and last is not None:
            fields[last] += " " + line.strip()
        elif ":" in line:
            k, v = line.split(":", 1)
            last = k.strip()
            fields[last] = v.strip()
    return fields

def list_contents(deb_path: str) -> None:
    members = parse_ar(open(deb_path, "rb").read())
    data_bytes = find_member(members, "data.tar")
    with tarfile.open(fileobj=io.BytesIO(data_bytes), mode="r:*") as tf:
        for m in tf.getmembers():
            if m.isdir():
                mode = "drwxr-xr-x"
                rest = m.name
            elif m.issym():
                mode = "lrwxrwxrwx"
                rest = f"{m.name} -> {m.linkname}"
            elif m.islnk():
                mode = "hrw-r--r--"
                rest = f"{m.name} link to {m.linkname}"
            else:
                mode = "-rwxr-xr-x" if (m.mode & 0o111) else "-rw-r--r--"
                rest = m.name
            print(f"{mode} 0/0 {m.size} 2026-01-01 00:00 {rest}")

args = sys.argv[1:]
if len(args) == 3 and args[0] == "-f":
    fields = read_control(args[1])
    val = fields.get(args[2], "")
    if val:
        print(val)
    sys.exit(0)
if len(args) == 2 and args[0] in ("--contents", "-c"):
    list_contents(args[1])
    sys.exit(0)
raise SystemExit(f"unsupported dpkg-deb invocation: {args}")
''', encoding="utf-8")
    dpkg_deb.chmod(0o755)

    dpkg = bin_dir / "dpkg"
    dpkg.write_text(r'''#!/usr/bin/env python3
import sys

def split_evr(ver: str) -> tuple[int, str, str]:
    epoch = 0
    rest = ver
    if ":" in rest:
        e_str, rest = rest.split(":", 1)
        epoch = int(e_str)
    if "-" in rest:
        upstream, revision = rest.rsplit("-", 1)
    else:
        upstream, revision = rest, "0"
    return epoch, upstream, revision

def order_char(ch: str) -> int:
    if ch == "~":
        return -1
    if ch == "":
        return 0
    if ch.isdigit():
        return 0
    if ch.isalpha():
        return ord(ch)
    return ord(ch) + 256

def cmp_part(a: str, b: str) -> int:
    ia = ib = 0
    na, nb = len(a), len(b)
    while ia < na or ib < nb:
        first_diff = 0
        while (ia < na and not a[ia].isdigit()) or (ib < nb and not b[ib].isdigit()):
            ac = order_char(a[ia] if ia < na else "")
            bc = order_char(b[ib] if ib < nb else "")
            if ac != bc:
                return -1 if ac < bc else 1
            ia += 1 if ia < na else 0
            ib += 1 if ib < nb else 0
        while ia < na and a[ia] == "0":
            ia += 1
        while ib < nb and b[ib] == "0":
            ib += 1
        while ia < na and a[ia].isdigit() and ib < nb and b[ib].isdigit():
            if first_diff == 0 and a[ia] != b[ib]:
                first_diff = -1 if a[ia] < b[ib] else 1
            ia += 1
            ib += 1
        if ia < na and a[ia].isdigit():
            return 1
        if ib < nb and b[ib].isdigit():
            return -1
        if first_diff != 0:
            return first_diff
    return 0

def cmp_ver(v1: str, v2: str) -> int:
    e1, u1, r1 = split_evr(v1)
    e2, u2, r2 = split_evr(v2)
    if e1 != e2:
        return -1 if e1 < e2 else 1
    rc = cmp_part(u1, u2)
    if rc != 0:
        return rc
    return cmp_part(r1, r2)

args = sys.argv[1:]
if len(args) == 4 and args[0] == "--compare-versions":
    c = cmp_ver(args[1], args[3])
    op = args[2]
    ok = {
        "<<": c < 0,
        "lt": c < 0,
        "<=": c <= 0,
        "le": c <= 0,
        "=": c == 0,
        "eq": c == 0,
        ">=": c >= 0,
        "ge": c >= 0,
        ">>": c > 0,
        "gt": c > 0,
    }.get(op)
    if ok is None:
        raise SystemExit(2)
    sys.exit(0 if ok else 1)
raise SystemExit(f"unsupported dpkg invocation: {args}")
''', encoding="utf-8")
    dpkg.chmod(0o755)


def _make_custom_deb(
    path: Path,
    package: str,
    version: str,
    arch: str,
    files: dict[str, bytes],
    depends: str = "",
    symlinks: dict[str, str] | None = None,
) -> None:
    ctrl_buf = io.BytesIO()
    lines = [
        f"Package: {package}",
        f"Version: {version}",
        f"Architecture: {arch}",
    ]
    if depends:
        lines.append(f"Depends: {depends}")
    lines.extend([
        "Maintainer: Test <test@localhost>",
        "Description: Mock Mali package",
    ])
    control_text = ("\n".join(lines) + "\n").encode("utf-8")
    with tarfile.open(fileobj=ctrl_buf, mode="w:gz") as tf:
        info = tarfile.TarInfo("./control")
        info.size = len(control_text)
        info.mode = 0o644
        tf.addfile(info, io.BytesIO(control_text))

    data_buf = io.BytesIO()
    with tarfile.open(fileobj=data_buf, mode="w:gz") as tf:
        for rel, content in files.items():
            # Preserve explicit ".." segments when testing path traversal rejection.
            tar_name = rel if rel.startswith("./") or rel.startswith("../") else f"./{rel.lstrip('/')}"
            info = tarfile.TarInfo(tar_name)
            info.size = len(content)
            info.mode = 0o755 if ".so" in rel else 0o644
            tf.addfile(info, io.BytesIO(content))
        for rel, target in (symlinks or {}).items():
            info = tarfile.TarInfo(f"./{rel.lstrip('/')}")
            info.type = tarfile.SYMTYPE
            info.linkname = target
            info.mode = 0o777
            tf.addfile(info)

    ar_bytes = b"!<arch>\n"
    ar_bytes += base.ar_member("debian-binary", b"2.0\n")
    ar_bytes += base.ar_member("control.tar.gz", ctrl_buf.getvalue())
    ar_bytes += base.ar_member("data.tar.gz", data_buf.getvalue())
    path.write_bytes(ar_bytes)


def test_alhkxsj_versioned_egl_payload() -> None:
    # Upstream GL deb ships real files only. No package triggers run under /opt.
    with tempfile.TemporaryDirectory() as directory:
        tmp = Path(directory)
        env = setup_env(tmp)
        official = tree_digest(tmp / "rootfs")
        version = "26.3.0~devel+kbase20261208-26"
        vk, gl = tmp / "vk.deb", tmp / "gl.deb"
        make_alhkxsj_debs(vk, gl, version)
        lib = "usr/lib/aarch64-linux-gnu/"
        vendor = "usr/share/glvnd/egl_vendor.d/50_mesa.json"
        abis = ("libEGL_mesa.so.0", "libGLX_mesa.so.0", "libgbm.so.1")
        files = {lib + abi + ".0.0": make_aarch64_elf_with_soname(abi) for abi in abis}
        files[lib + "dri/libdril_dri.so"] = ELF_AARCH64_NOVK
        links = {lib + "dri/" + r + "_dri.so": "libdril_dri.so" for r in ("zink", "panfrost")}
        cmd = ["bash", str(INSTALL_MESA), "--install-mali", "mali-alhkxsj", "--debs", str(vk), str(gl),
               "--source-repo", "https://github.com/Alhkxsj/mesa", "--source-ref", "kbase-20261208"]
        prefix = Path(env["DROIDSPACES_GPU_PREFIX_ROOT"]) / "mali-alhkxsj" / version
        manifest = Path(env["DROIDSPACES_GPU_MANIFEST_DIR"]) / "mali-alhkxsj.manifest"
        # Start with an empty prefix so same-version immutability cannot mask these failures.
        for extra, aliases in [
            ({lib + abis[0] + ".0.0": make_aarch64_elf_with_soname(abis[1])}, {}),
            ({lib + abis[1] + ".0.1": make_aarch64_elf_with_soname(abis[1])}, {}),
            ({}, {lib + abis[2]: abis[0] + ".0.0"}),
            ({vendor: b"{}"}, {}),
            ({vendor: b'{"file_format_version":"1.0.0","ICD":{"library_path":"libgbm.so.1"}}'}, {}),
            ({}, {"usr/share/glvnd": "../lib"}),
        ]:
            _make_custom_deb(gl, "mesa-panfrost-gl-kbase", version, "arm64", files | extra, symlinks=links | aliases)
            result = run_cmd(cmd, env, check=False)
            assert result.returncode != 0 and not prefix.exists() and not manifest.exists(), result
        _make_custom_deb(gl, "mesa-panfrost-gl-kbase", version, "arm64", files, symlinks=links)
        run_cmd(cmd, env)
        fields = parse_kv(manifest.read_text())
        assert fields["RENDERERS"] == "zink,panfrost"
        assert Path(fields["EGL_VENDOR_DIR"]) == (prefix / vendor).parent
        assert json.loads((prefix / vendor).read_text())["ICD"]["library_path"] == str(prefix / lib / (abis[0] + ".0.0"))
        for abi in abis:
            assert os.readlink(prefix / lib / abi) == abi + ".0.0"
        before = tree_digest(prefix), manifest.read_bytes()
        run_cmd(cmd, env)
        assert before == (tree_digest(prefix), manifest.read_bytes())
        assert tree_digest(tmp / "rootfs") == official


def _write_manifest_fixture(
    md: Path,
    driver_id: str,
    family: str,
    version: str,
    renderers: str,
    prefix: Path,
    icd_path: Path | None = None,
    icd_lib: Path | None = None,
) -> Path:
    md.mkdir(parents=True, exist_ok=True)
    mf = md / f"{driver_id}.manifest"
    content = (
        "SCHEMA=1\n"
        f"DRIVER_ID={driver_id}\n"
        f"GPU_FAMILY={family}\n"
        f"PROVIDER={driver_id}\n"
        f"DRIVER_VERSION={version}\n"
        "ARCH=arm64\n"
        "DISTRO=debian13\n"
        "SOURCE_REPO=https://example.invalid/test\n"
        "SOURCE_REF=test-ref\n"
        f"SOURCE_SHA256={'a' * 64}\n"
        f"PREFIX={prefix}\n"
        f"LIB_DIRS={prefix}/usr/lib/aarch64-linux-gnu\n"
        f"DRI_DIRS={prefix}/usr/lib/aarch64-linux-gnu/dri\n"
        f"EGL_VENDOR_DIR={prefix}/usr/share/glvnd/egl_vendor.d\n"
        f"GBM_BACKENDS_PATH={prefix}/usr/lib/aarch64-linux-gnu/gbm\n"
        f"ICD_PATH={icd_path or ''}\n"
        f"ICD_LIB_PATH={icd_lib or ''}\n"
        f"RENDERERS={renderers}\n"
        f"CAPABILITIES={renderers}\n"
        "STATUS=verified\n"
    )
    mf.write_text(content, encoding="utf-8")
    return mf


def _run_interactive(cmd: list[str], env: dict[str, str], stdin_data: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        cmd,
        env=env,
        input=stdin_data,
        text=True,
        capture_output=True,
        check=False,
    )


def _make_minimal_bin_without_sudo(dest: Path) -> Path:
    dest.mkdir(parents=True, exist_ok=True)
    needed = (
        "bash", "env", "dirname", "basename", "readlink", "cat", "awk", "sed",
        "grep", "mkdir", "mktemp", "rm", "cp", "mv", "chmod", "stat", "tail",
        "head", "id", "tr", "python3", "stty", "sleep", "touch", "printf", "sh",
    )
    for name in needed:
        target = shutil.which(name)
        if target:
            link = dest / name
            if not link.exists():
                link.symlink_to(target)
    assert shutil.which("sudo", path=str(dest)) is None
    return dest


def test_tui_elevation_drivers_status_and_redetect_confirm() -> None:
    with tempfile.TemporaryDirectory(prefix="ds-three-p1p2-") as td:
        tmp = Path(td)
        env = setup_env(tmp)
        env["DS_UI_LANGUAGE"] = "en_US.UTF-8"
        md = Path(env["DROIDSPACES_GPU_MANIFEST_DIR"])
        prefix_root = Path(env["DROIDSPACES_GPU_PREFIX_ROOT"])
        policy = Path(env["DROIDSPACES_GPU_POLICY_FILE"])
        selected = Path(env["DROIDSPACES_GPU_SELECTED_FILE"])

        probe_bin = tmp / "bin/counting-probe"
        probe_log = tmp / "probe.log"
        probe_mode = tmp / "probe.mode"
        create_probe(probe_bin, probe_log, probe_mode)
        probe_mode.write_text("ok", encoding="utf-8")
        env["DROIDSPACES_GPU_PROBE_BIN"] = str(probe_bin)

        # Populate all three isolated driver manifests + software manifest.
        adreno_prefix = prefix_root / "adreno/25.0.0"
        lf_prefix = prefix_root / "mali-lfdevs/1.0"
        al_prefix = prefix_root / "mali-alhkxsj/2.0"
        for p in (adreno_prefix, lf_prefix, al_prefix):
            (p / "usr/lib/aarch64-linux-gnu/dri").mkdir(parents=True, exist_ok=True)
            (p / "usr/lib/aarch64-linux-gnu/gbm").mkdir(parents=True, exist_ok=True)
            (p / "usr/share/glvnd/egl_vendor.d").mkdir(parents=True, exist_ok=True)
            (p / "usr/share/vulkan/icd.d").mkdir(parents=True, exist_ok=True)
        adreno_icd = adreno_prefix / "usr/share/vulkan/icd.d/freedreno_icd.aarch64.json"
        adreno_lib = adreno_prefix / "usr/lib/aarch64-linux-gnu/libvulkan_freedreno.so"
        adreno_icd.write_text(
            json.dumps({"file_format_version": "1.0.0", "ICD": {"library_path": str(adreno_lib)}}),
            encoding="utf-8",
        )
        adreno_lib.write_bytes(ELF_AARCH64_VK)
        lf_icd = lf_prefix / "usr/share/vulkan/icd.d/panfrost_icd.aarch64.json"
        lf_lib = lf_prefix / "usr/lib/aarch64-linux-gnu/libvulkan_panfrost.so"
        lf_icd.write_text(
            json.dumps({"file_format_version": "1.0.0", "ICD": {"library_path": str(lf_lib)}}),
            encoding="utf-8",
        )
        lf_lib.write_bytes(ELF_AARCH64_VK)
        al_icd = al_prefix / "usr/share/vulkan/icd.d/panfrost_kbase_icd.aarch64.json"
        al_lib = al_prefix / "usr/lib/aarch64-linux-gnu/libvulkan_panfrost_kbase.so"
        al_icd.write_text(
            json.dumps({"file_format_version": "1.0.0", "ICD": {"library_path": str(al_lib)}}),
            encoding="utf-8",
        )
        al_lib.write_bytes(ELF_AARCH64_VK)

        _write_manifest_fixture(md, "adreno", "adreno-kgsl", "25.0.0", "kgsl,zink", adreno_prefix, adreno_icd, adreno_lib)
        _write_manifest_fixture(md, "mali-lfdevs", "mali-kbase", "1.0", "zink", lf_prefix, lf_icd, lf_lib)
        _write_manifest_fixture(md, "mali-alhkxsj", "mali-kbase", "2.0", "panfrost,zink", al_prefix, al_icd, al_lib)
        write_software_fixture(tmp, env)

        # Stub install-mesa logger.
        install_log = tmp / "install-mesa.log"
        install_stub = tmp / "bin/stub-install-mesa"
        install_stub.write_text(
            f"#!/usr/bin/env bash\nprintf '%s\\n' \"$*\" >> {str(install_log)!r}\nexit 0\n",
            encoding="utf-8",
        )
        install_stub.chmod(0o755)
        env["DROIDSPACES_GPU_INSTALL_MESA_BIN"] = str(install_stub)

        # ------------------------------------------------------------------
        # P2: Three-driver install/update TUI menu (`drivers`)
        # ------------------------------------------------------------------
        # zh_CN.UTF-8 defaults to --3 (CNB mirror).
        env_zh = {**env, "DS_UI_LANGUAGE": "zh_CN.UTF-8"}
        install_log.write_text("", encoding="utf-8")
        res = _run_interactive(
            ["bash", str(GPU_CLI), "drivers"],
            env_zh,
            "1\n\n\n2\n2\n\n3\n1\n\n0\n",
        )
        assert res.returncode == 0, (res.stdout, res.stderr)
        assert "adreno" in res.stdout.lower() and "v25.0.0" in res.stdout, res.stdout
        assert "mali lfdevs" in res.stdout.lower() and "v1.0" in res.stdout, res.stdout
        assert "mali alhkxsj" in res.stdout.lower() and "v2.0" in res.stdout, res.stdout
        assert "--3" in res.stdout, res.stdout
        assert probe_log.read_text(encoding="utf-8") == "" if probe_log.exists() else True
        lines = install_log.read_text(encoding="utf-8").splitlines()
        assert lines == [
            "--install-adreno --3",
            "--install-mali mali-lfdevs --2",
            "--install-mali mali-alhkxsj --1",
        ], lines

        # en_US.UTF-8 defaults to --1 (GitHub Official).
        env_en = {**env, "DS_UI_LANGUAGE": "en_US.UTF-8"}
        install_log.write_text("", encoding="utf-8")
        res = _run_interactive(
            ["bash", str(GPU_CLI), "drivers"],
            env_en,
            "1\n\n\n2\n\n\n3\n3\n\n0\n",
        )
        assert res.returncode == 0, (res.stdout, res.stderr)
        assert "--1" in res.stdout, res.stdout
        assert probe_log.read_text(encoding="utf-8") == "" if probe_log.exists() else True
        lines = install_log.read_text(encoding="utf-8").splitlines()
        assert lines == [
            "--install-adreno --1",
            "--install-mali mali-lfdevs --1",
            "--install-mali mali-alhkxsj --3",
        ], lines

        # ------------------------------------------------------------------
        # P1: Normal-user privilege elevation via sudo stub
        # ------------------------------------------------------------------
        sudo_log = tmp / "sudo.log"
        sudo_stub = tmp / "bin/sudo"
        sudo_stub.write_text(
            f"#!/usr/bin/env bash\nprintf '%s\\n' \"$*\" >> {str(sudo_log)!r}\nexit 0\n",
            encoding="utf-8",
        )
        sudo_stub.chmod(0o755)
        policy.write_text("SCHEMA=1\nMODE=auto\n", encoding="utf-8")
        if os.geteuid() != 0:
            # Force profile elevation path by setting selected file to the protected system path
            # while keeping policy file inside tmp (so MODE=auto is deterministic and host is untouched).
            env_priv_profile = {
                **env_en,
                "DROIDSPACES_GPU_SELECTED_FILE": "/var/lib/droidspaces-gpu/selected.conf",
            }
            sudo_log.write_text("", encoding="utf-8")
            res = _run_interactive(
                ["bash", str(GPU_CLI), "profile"],
                env_priv_profile,
                "3\n\n4\n\n0\n",
            )
            assert res.returncode == 0, (res.stdout, res.stderr)
            sudo_lines = sudo_log.read_text(encoding="utf-8").splitlines()
            assert len(sudo_lines) == 2, sudo_lines
            assert sudo_lines[0].startswith("-- env ") and "--redetect" in sudo_lines[0], sudo_lines[0]
            assert f"DROIDSPACES_GPU_POLICY_FILE={policy}" in sudo_lines[0], sudo_lines[0]
            assert "DROIDSPACES_GPU_SELECTED_FILE=/var/lib/droidspaces-gpu/selected.conf" in sudo_lines[0], sudo_lines[0]
            assert f"DROIDSPACES_GPU_MANIFEST_DIR={md}" in sudo_lines[0], sudo_lines[0]
            assert sudo_lines[1].startswith("-- env ") and "--restore-previous" in sudo_lines[1], sudo_lines[1]
            assert f"DROIDSPACES_GPU_POLICY_FILE={policy}" in sudo_lines[1], sudo_lines[1]

            # Force drivers elevation path by setting prefix root to the protected system path
            # while keeping manifest dir inside tmp (so menu displays fixture versions and host is untouched).
            env_priv_drivers = {
                **env_en,
                "DROIDSPACES_GPU_PREFIX_ROOT": "/opt/droidspaces/gpu",
            }
            sudo_log.write_text("", encoding="utf-8")
            install_log.write_text("", encoding="utf-8")
            res = _run_interactive(
                ["bash", str(GPU_CLI), "drivers"],
                env_priv_drivers,
                "1\n1\n\n2\n2\n\n3\n3\n\n0\n",
            )
            assert res.returncode == 0, (res.stdout, res.stderr)
            assert install_log.read_text(encoding="utf-8") == "", "sudo stub must intercept before direct exec"
            sudo_lines = sudo_log.read_text(encoding="utf-8").splitlines()
            assert len(sudo_lines) == 3, sudo_lines
            assert "DROIDSPACES_GPU_PREFIX_ROOT=/opt/droidspaces/gpu" in sudo_lines[0], sudo_lines[0]
            assert f"{install_stub} --install-adreno --1" in sudo_lines[0], sudo_lines[0]
            assert f"{install_stub} --install-mali mali-lfdevs --2" in sudo_lines[1], sudo_lines[1]
            assert f"{install_stub} --install-mali mali-alhkxsj --3" in sudo_lines[2], sudo_lines[2]

            # Missing sudo from PATH fails cleanly with an error mentioning sudo.
            no_sudo_bin = _make_minimal_bin_without_sudo(tmp / "no-sudo-bin")
            env_no_sudo_profile = {**env_priv_profile, "PATH": str(no_sudo_bin)}
            res = run_cmd(
                ["bash", "-c", f"source {str(GPU_CLI)!r}; gpu_exec_privileged --redetect"],
                env_no_sudo_profile,
                check=False,
            )
            assert res.returncode != 0, (res.stdout, res.stderr)
            assert "sudo" in (res.stdout + res.stderr).lower(), (res.stdout, res.stderr)

            env_no_sudo_drivers = {**env_priv_drivers, "PATH": str(no_sudo_bin)}
            res = run_cmd(
                ["bash", "-c", f"source {str(GPU_CLI)!r}; gpu_exec_install_mesa_privileged --install-adreno --1"],
                env_no_sudo_drivers,
                check=False,
            )
            assert res.returncode != 0, (res.stdout, res.stderr)
            assert "sudo" in (res.stdout + res.stderr).lower(), (res.stdout, res.stderr)

            res = _run_interactive(["bash", str(GPU_CLI), "profile"], env_no_sudo_profile, "3\n\n0\n")
            assert "sudo" in (res.stdout + res.stderr).lower(), (res.stdout, res.stderr)
            res = _run_interactive(["bash", str(GPU_CLI), "drivers"], env_no_sudo_drivers, "1\n\n\n0\n")
            assert "sudo" in (res.stdout + res.stderr).lower(), (res.stdout, res.stderr)
        else:
            # When executed as root (e.g. Docker CI), verify direct privileged execution works without sudo.
            res = _run_interactive(["bash", str(GPU_CLI), "profile"], env_en, "3\n\n0\n")
            assert res.returncode == 0, (res.stdout, res.stderr)

        # ------------------------------------------------------------------
        # P2: Running session vs Next-boot GPU status display (--profile-status)
        # ------------------------------------------------------------------
        policy.write_text("SCHEMA=1\nMODE=auto\n", encoding="utf-8")
        selected.write_text(
            "SCHEMA=1\nMODE=auto\nGPU_FAMILY=mali-kbase\nPROVIDER=mali-lfdevs\n"
            "RENDERER=zink\nDRIVER_VERSION=1.0\nDRM_RENDER_NODE=none\nMALI_DEVICE=/dev/mali1\n",
            encoding="utf-8",
        )
        probe_log.write_text("", encoding="utf-8")

        # 1. Outside desktop session (no ANLAND_* / session GPU env vars).
        res = run_cmd(["bash", str(GPU_CLI), "--profile-status"], env_en)
        out = res.stdout
        assert "STATUS=unset" in out and "outside desktop session" in out.lower(), out
        assert "PROVIDER=mali-lfdevs" in out and "DRIVER_VERSION=1.0" in out and "MALI_DEVICE=/dev/mali1" in out, out
        assert "Session Restart Notice" not in out, out
        assert probe_log.read_text(encoding="utf-8") == ""

        # 2. Running session matches next-boot saved driver.
        env_match = {
            **env_en,
            "ANLAND_GPU_FAMILY": "mali-kbase",
            "ANLAND_MALI_PROVIDER": "mali-lfdevs",
            "ANLAND_MALI_RENDERER": "zink",
            "ANLAND_MALI_DEVICE": "/dev/mali1",
            "ANLAND_GPU_LIB_DIRS": str(lf_prefix / "usr/lib/aarch64-linux-gnu"),
        }
        res = run_cmd(["bash", str(GPU_CLI), "--profile-status"], env_match)
        out = res.stdout
        assert "STATUS=unset" not in out, out
        assert out.count("PROVIDER=mali-lfdevs") >= 2, out
        assert out.count("DRIVER_VERSION=1.0") >= 2, out
        assert out.count("MALI_DEVICE=/dev/mali1") >= 2, out
        assert "Session Restart Notice" not in out, out
        assert probe_log.read_text(encoding="utf-8") == ""

        # 3. Running mali-lfdevs v1.0 while next-boot is switched to mali-alhkxsj v2.0.
        selected.write_text(
            "SCHEMA=1\nMODE=manual\nGPU_FAMILY=mali-kbase\nPROVIDER=mali-alhkxsj\n"
            "RENDERER=panfrost\nDRIVER_VERSION=2.0\nDRM_RENDER_NODE=none\nMALI_DEVICE=/dev/mali0\n",
            encoding="utf-8",
        )
        policy.write_text(
            "SCHEMA=1\nMODE=manual\nDRIVER_ID=mali-alhkxsj\nGPU_FAMILY=mali-kbase\n"
            "PROVIDER=mali-alhkxsj\nRENDERER=panfrost\nDRM_RENDER_NODE=none\nMALI_DEVICE=/dev/mali0\n",
            encoding="utf-8",
        )
        res = run_cmd(["bash", str(GPU_CLI), "--profile-status"], env_match)
        out = res.stdout
        running_section, _, rest = out.partition("Next-Boot Selected GPU Result")
        assert "PROVIDER=mali-lfdevs" in running_section and "DRIVER_VERSION=1.0" in running_section, running_section
        assert "RENDERER=zink" in running_section and "MALI_DEVICE=/dev/mali1" in running_section, running_section
        assert "PROVIDER=mali-alhkxsj" in rest and "DRIVER_VERSION=2.0" in rest, rest
        assert "RENDERER=panfrost" in rest and "MALI_DEVICE=/dev/mali0" in rest, rest
        assert "Session Restart Notice" in out and "restart desktop session" in out.lower(), out
        assert probe_log.read_text(encoding="utf-8") == ""

        # 4. Version drift: running mali-lfdevs v1.0 via LD_LIBRARY_PATH while next-boot is mali-lfdevs v2.0.
        policy.write_text("SCHEMA=1\nMODE=auto\n", encoding="utf-8")
        selected.write_text(
            "SCHEMA=1\nMODE=auto\nGPU_FAMILY=mali-kbase\nPROVIDER=mali-lfdevs\n"
            "RENDERER=zink\nDRIVER_VERSION=2.0\nDRM_RENDER_NODE=none\nMALI_DEVICE=/dev/mali1\n",
            encoding="utf-8",
        )
        env_drift = {
            **env_en,
            "ANLAND_GPU_FAMILY": "mali-kbase",
            "ANLAND_MALI_PROVIDER": "mali-lfdevs",
            "ANLAND_MALI_RENDERER": "zink",
            "ANLAND_MALI_DEVICE": "/dev/mali1",
            "LD_LIBRARY_PATH": str(lf_prefix / "usr/lib/aarch64-linux-gnu"),
        }
        res = run_cmd(["bash", str(GPU_CLI), "--profile-status"], env_drift)
        out = res.stdout
        running_section, _, rest = out.partition("Next-Boot Selected GPU Result")
        assert "DRIVER_VERSION=1.0" in running_section, running_section
        assert "DRIVER_VERSION=2.0" in rest, rest
        assert "Session Restart Notice" in out and "restart desktop session" in out.lower(), out

        # 5. LIBGL_ALWAYS_SOFTWARE and PANVK_KBASE_DEVICE fallbacks when ANLAND_GPU_FAMILY is unset.
        env_sw_fallback = {**env_en, "LIBGL_ALWAYS_SOFTWARE": "1"}
        res = run_cmd(["bash", str(GPU_CLI), "--profile-status"], env_sw_fallback)
        running_section, _, _ = res.stdout.partition("Next-Boot Selected GPU Result")
        assert "GPU_FAMILY=software" in running_section and "RENDERER=llvmpipe" in running_section, running_section

        env_panvk_fallback = {
            **env_en,
            "PANVK_KBASE_DEVICE": "/dev/mali1",
            "VK_ICD_FILENAMES": str(lf_prefix / "usr/share/vulkan/icd.d/panfrost_icd.aarch64.json"),
        }
        res = run_cmd(["bash", str(GPU_CLI), "--profile-status"], env_panvk_fallback)
        running_section, _, _ = res.stdout.partition("Next-Boot Selected GPU Result")
        assert "GPU_FAMILY=mali-kbase" in running_section and "PROVIDER=mali-lfdevs" in running_section, running_section
        assert "MALI_DEVICE=/dev/mali1" in running_section and "DRIVER_VERSION=1.0" in running_section, running_section

        # 6. Legacy overlay image routes drivers [1] Adreno to plain --<source> (without --install-adreno).
        legacy_mode_file = tmp / "etc/droidspaces/gpu-install-mode-legacy"
        legacy_mode_file.write_text("legacy\n", encoding="utf-8")
        install_log.write_text("", encoding="utf-8")
        env_legacy_drivers = {**env_en, "DROIDSPACES_GPU_INSTALL_MODE_FILE": str(legacy_mode_file)}
        res = _run_interactive(["bash", str(GPU_CLI), "drivers"], env_legacy_drivers, "1\n\n\n0\n")
        assert res.returncode == 0, (res.stdout, res.stderr)
        legacy_calls = [ln.strip() for ln in install_log.read_text(encoding="utf-8").splitlines() if ln.strip()]
        assert legacy_calls == ["--1"], f"legacy mode Adreno menu must invoke --1 without --install-adreno: {legacy_calls}"
        assert probe_log.read_text(encoding="utf-8") == ""

        # ------------------------------------------------------------------
        # P2: Manual-lock confirmation before re-detection
        # ------------------------------------------------------------------
        manual_policy = (
            "SCHEMA=1\nMODE=manual\nDRIVER_ID=mali-lfdevs\nGPU_FAMILY=mali-kbase\n"
            "PROVIDER=mali-lfdevs\nRENDERER=zink\nDRM_RENDER_NODE=none\nMALI_DEVICE=/dev/mali0\n"
        )
        policy.write_text(manual_policy, encoding="utf-8")
        probe_log.write_text("", encoding="utf-8")

        # Cancel with 'n': keeps MODE=manual and triggers zero probes.
        res = _run_interactive(["bash", str(GPU_CLI), "profile"], env_en, "3\nn\n\n0\n")
        assert res.returncode == 0, (res.stdout, res.stderr)
        assert "manual" in res.stdout.lower() and "cancel" in res.stdout.lower(), res.stdout
        assert parse_kv(policy.read_text(encoding="utf-8"))["MODE"] == "manual"
        assert probe_log.read_text(encoding="utf-8") == ""

        # Confirm with 'y': cancels manual lock, runs probe, switches to MODE=auto.
        res = _run_interactive(["bash", str(GPU_CLI), "profile"], env_en, "3\ny\n\n0\n")
        assert res.returncode == 0, (res.stdout, res.stderr)
        assert parse_kv(policy.read_text(encoding="utf-8"))["MODE"] == "auto"
        assert probe_log.read_text(encoding="utf-8").strip() != ""

        # Non-interactive --redetect succeeds without stdin confirmation.
        policy.write_text(manual_policy, encoding="utf-8")
        probe_log.write_text("", encoding="utf-8")
        res = subprocess.run(
            ["bash", str(GPU_CLI), "--redetect"],
            env=env_en,
            stdin=subprocess.DEVNULL,
            text=True,
            capture_output=True,
            check=False,
        )
        assert res.returncode == 0, (res.stdout, res.stderr)
        assert parse_kv(policy.read_text(encoding="utf-8"))["MODE"] == "auto"
        assert probe_log.read_text(encoding="utf-8").strip() != ""


def test_mali_distribution_workflow_and_dual_package_validator() -> None:
    wf_path = ROOT / ".github/workflows/distribute-mesa.yml"
    wf_text = wf_path.read_text(encoding="utf-8")

    m_input = re.search(r"(?ms)^      distribute_mali_kbase:\n((?:        .*\n)+)", wf_text)
    assert m_input is not None, "distribute_mali_kbase input missing in distribute-mesa.yml"
    input_block = m_input.group(1)
    assert re.search(r"(?m)^\s+type:\s*boolean\s*$", input_block), input_block
    assert re.search(r"(?m)^\s+default:\s*true\s*$", input_block), input_block

    # Verify unified mesa-for-android-container release tag, aligned Alhkxsj build job, and clear asset naming.
    assert "mesa-mali-kbase" not in wf_text, "distribute-mesa.yml must not publish to legacy mesa-mali-kbase tag"
    assert "  build-mali-lfdevs:" in wf_text and "  build-mali-alhkxsj:" in wf_text, "aligned Mali build jobs required"
    assert "  distribute-mali-kbase:" not in wf_text, "Mali must be published via unified distribute job"
    assert "mali_alhkxsj_build_from_source:" in wf_text, "mali_alhkxsj_build_from_source input missing"
    assert "Adreno-lfdevs_" in wf_text and "Mali-lfdevs_" in wf_text and "Mali-Alhkxsj_" in wf_text
    assert "~alhkxsj." not in wf_text, "avoid '~' in GitHub Release asset names"
    assert "IFS=' | '" not in wf_text, "multi-char IFS join bug must not reappear"

    # Exercise the actual awk program with both Debian 12 asset names.
    bookworm_awk = wf_text.split('previous_bookworm="$(awk', 1)[1].split("'\n", 1)[1].split("' \"$bookworm_dir/", 1)[0]
    header = "sha256\tsize\tasset\n"
    rows = ["a" * 64 + "\t100\t" + name + "\n" for name in (
        "Adreno-lfdevs_27.0.0-devel-1_debian12_arm64.tar.gz",
        "mesa-for-android-container_27.0.0-devel-1_debian_bookworm_arm64.tar.gz")]
    for data in ("", *rows, "".join(rows)):
        proc = subprocess.run(["awk", "-F", "\t", bookworm_awk], input=header + data,
                              text=True, capture_output=True, env=clean_base_env())
        assert proc.returncode == (0 if data in rows else 1), proc.stderr
        if data in rows:
            assert proc.stdout == data

    # Verify install-mesa.sh & droidspaces-tui.sh support new clear naming + backward-compatible legacy naming + unified tag.
    naming_script = f"""
set -euo pipefail
source {str(INSTALL_MESA)!r}
[[ "$MALI_DISTRIBUTION_TAG" == "mesa-for-android-container" ]]
for pair in \
  "Adreno-lfdevs_26.1.0-devel_debian13_arm64.tar.gz:26.1.0-devel" \
  "Adreno-lfdevs_26.1.0-devel_ubuntu26.04_arm64.tar.gz:26.1.0-devel" \
  "Adreno-lfdevs_26.1.0-devel_fedora45_arm64.tar.gz:26.1.0-devel" \
  "Adreno-lfdevs_26.1.0-devel_archlinux_arm64.tar:26.1.0-devel" \
  "mesa-for-android-container_26.1.0-devel_debian_trixie_arm64.tar.gz:26.1.0-devel" \
  "mesa-for-android-container_26.1.0-devel_ubuntu_resolute_arm64.tar.gz:26.1.0-devel"; do
  name="${{pair%%:*}}"
  want="${{pair#*:}}"
  got="$(mesa_archive_version "$name")"
  [[ "$got" == "$want" ]] || {{ echo "version mismatch for $name: got=$got want=$want" >&2; exit 1; }}
done
"""
    run_cmd(["bash", "-c", naming_script], clean_base_env())

    tui_naming_script = f"""
set -euo pipefail
source {str(TUI_DIR / 'droidspaces-tui.sh')!r}
SYSTEM_ID=debian
SYSTEM_VERSION=13
mf_new="$(mktemp)"
mf_old="$(mktemp)"
trap 'rm -f -- "$mf_new" "$mf_old"' EXIT
cat > "$mf_new" <<'EOF'
format=1
release_tag=mesa-for-android-container

sha256	size	asset
aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa	100	Adreno-lfdevs_26.1.0-devel_debian13_arm64.tar.gz
EOF
cat > "$mf_old" <<'EOF'
format=1
release_tag=mesa-for-android-container

sha256	size	asset
aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa	100	mesa-for-android-container_26.0.0_debian_trixie_arm64.tar.gz
EOF
[[ "$(parse_component_manifest_version mesa "$mf_new")" == "26.1.0-devel" ]]
[[ "$(parse_component_manifest_version mesa "$mf_old")" == "26.0.0" ]]
"""
    run_cmd(["bash", "-c", tui_naming_script], clean_base_env())

    m_py = re.search(
        r"python3 - \"\$asset_dir/\$LFDEVS_ASSET\" \"\$asset_dir/\$vk_deb\" \"\$asset_dir/\$gl_deb\" \"\$eval_report\" <<'PY'\n"
        r"(.*?)\n          PY\n",
        wf_text,
        re.DOTALL,
    )
    assert m_py is not None, "embedded Python verifier script missing in distribute-mesa.yml"
    validator_src = textwrap.dedent(m_py.group(1))

    # Ensure CI & publish workflows invoke the offline GPU regression tests.
    for rel_wf in (".github/workflows/ci-gpu-regression.yml", ".github/workflows/publish-tui.yml"):
        p = ROOT / rel_wf
        assert p.is_file(), f"missing workflow: {rel_wf}"
        content = p.read_text(encoding="utf-8")
        assert "scripts/tests/test-gpu-coexistence.py" in content, rel_wf
        assert "scripts/tests/test-gpu-three-driver.py" in content, rel_wf

    with tempfile.TemporaryDirectory(prefix="ds-mali-validator-") as td:
        tmp = Path(td)
        bin_dir = tmp / "bin"
        bin_dir.mkdir(parents=True, exist_ok=True)
        _install_dpkg_deb_and_dpkg_stubs(bin_dir)
        env = clean_base_env(bin_dir)

        validator = tmp / "verify_mali_kbase.py"
        validator.write_text(validator_src, encoding="utf-8")

        valid_lfdevs = tmp / "lfdevs-valid.tar.gz"
        make_tar(
            valid_lfdevs,
            {
                "usr/lib/aarch64-linux-gnu/libvulkan_panfrost.so": ELF_AARCH64_VK,
                "usr/share/vulkan/icd.d/panfrost_icd.aarch64.json": b'{"ICD":{"library_path":"libvulkan_panfrost.so"}}\n',
            },
        )
        vk_files = {
            "usr/lib/aarch64-linux-gnu/libvulkan_panfrost_kbase.so": ELF_AARCH64_VK,
            "usr/share/vulkan/icd.d/panfrost_kbase_icd.aarch64.json": b'{"ICD":{"library_path":"libvulkan_panfrost_kbase.so"}}\n',
        }
        gl_files = {
            "usr/lib/aarch64-linux-gnu/libEGL_mesa.so.0": ELF_AARCH64_NOVK,
            "usr/lib/aarch64-linux-gnu/dri/zink_dri.so": ELF_AARCH64_NOVK,
            "usr/lib/aarch64-linux-gnu/dri/panfrost_dri.so": ELF_AARCH64_NOVK,
        }

        def run_validator(lf: Path, vk: Path, gl: Path, report: Path) -> subprocess.CompletedProcess[str]:
            return run_cmd(
                [sys.executable, "-B", str(validator), str(lf), str(vk), str(gl), str(report)],
                env,
                check=False,
            )

        # Valid dual-package pair with satisfied inter-package Depends.
        vk_ok = tmp / "vk-ok.deb"
        gl_ok = tmp / "gl-ok.deb"
        _make_custom_deb(
            vk_ok, "panvk-vulkan", "26.0.0-1", "arm64", vk_files,
            depends="libc6, panfrost-zink-gl (= 26.0.0-1)",
        )
        _make_custom_deb(
            gl_ok, "panfrost-zink-gl", "26.0.0-1", "arm64", gl_files,
            depends="libglvnd0, panvk-vulkan (>= 26.0.0)",
        )
        report = tmp / "report-ok.env"
        res = run_validator(valid_lfdevs, vk_ok, gl_ok, report)
        assert res.returncode == 0, (res.stdout, res.stderr)
        report_text = report.read_text(encoding="utf-8")
        assert "vk_pkg=panvk-vulkan" in report_text and "gl_pkg=panfrost-zink-gl" in report_text, report_text
        assert "vk_ver=26.0.0-1" in report_text and "gl_ver=26.0.0-1" in report_text, report_text

        # Rejection matrix.
        cases: list[tuple[str, Path, Path, Path]] = []

        # 1. Version mismatch.
        gl_ver_bad = tmp / "gl-ver-bad.deb"
        _make_custom_deb(gl_ver_bad, "panfrost-zink-gl", "26.0.0-2", "arm64", gl_files)
        cases.append(("version mismatch", valid_lfdevs, vk_ok, gl_ver_bad))

        # 2. Duplicate Package name.
        gl_dup_pkg = tmp / "gl-dup-pkg.deb"
        _make_custom_deb(gl_dup_pkg, "panvk-vulkan", "26.0.0-1", "arm64", gl_files)
        cases.append(("duplicate Package name", valid_lfdevs, vk_ok, gl_dup_pkg))

        # 3. Vulkan deb containing GL/Zink DRI .so.
        vk_gl_leak = tmp / "vk-gl-leak.deb"
        _make_custom_deb(
            vk_gl_leak, "panvk-vulkan", "26.0.0-1", "arm64",
            {**vk_files, "usr/lib/aarch64-linux-gnu/dri/zink_dri.so": ELF_AARCH64_NOVK},
        )
        cases.append(("Vulkan deb GL/Zink leak", valid_lfdevs, vk_gl_leak, gl_ok))

        # 4. GL deb containing Vulkan ICD JSON or libvulkan*.so*.
        gl_vk_leak = tmp / "gl-vk-leak.deb"
        _make_custom_deb(
            gl_vk_leak, "panfrost-zink-gl", "26.0.0-1", "arm64",
            {**gl_files, "usr/share/vulkan/icd.d/panfrost_kbase_icd.aarch64.json": b"{}\n"},
        )
        cases.append(("GL deb Vulkan ICD leak", valid_lfdevs, vk_ok, gl_vk_leak))

        gl_vk_lib_leak = tmp / "gl-vk-lib-leak.deb"
        _make_custom_deb(
            gl_vk_lib_leak, "panfrost-zink-gl", "26.0.0-1", "arm64",
            {**gl_files, "usr/lib/aarch64-linux-gnu/libvulkan_panfrost_kbase.so": ELF_AARCH64_VK},
        )
        cases.append(("GL deb libvulkan leak", valid_lfdevs, vk_ok, gl_vk_lib_leak))

        # 5. Path traversal ('..') in deb and in lfdevs tarball.
        vk_trav = tmp / "vk-trav.deb"
        _make_custom_deb(
            vk_trav, "panvk-vulkan", "26.0.0-1", "arm64",
            {**vk_files, "./usr/../etc/evil": b"bad"},
        )
        cases.append(("deb path traversal", valid_lfdevs, vk_trav, gl_ok))

        lfdevs_trav = tmp / "lfdevs-trav.tar.gz"
        make_tar(
            lfdevs_trav,
            {
                "usr/lib/aarch64-linux-gnu/libvulkan_panfrost.so": ELF_AARCH64_VK,
                "usr/share/vulkan/icd.d/panfrost_icd.aarch64.json": b'{"ICD":{"library_path":"libvulkan_panfrost.so"}}\n',
                "usr/../etc/evil": b"bad",
            },
        )
        cases.append(("lfdevs path traversal", lfdevs_trav, vk_ok, gl_ok))

        # 6. Wrong architecture (amd64).
        vk_amd64 = tmp / "vk-amd64.deb"
        _make_custom_deb(vk_amd64, "panvk-vulkan", "26.0.0-1", "amd64", vk_files)
        cases.append(("wrong architecture", valid_lfdevs, vk_amd64, gl_ok))

        # 7. Malformed Depends.
        for label, bad_deps in (
            ("empty Depends clause", "libc6, , libdrm2"),
            ("unclosed paren in Depends", "panfrost-zink-gl (= 26.0.0-1"),
            ("bad Depends operator", "panfrost-zink-gl (== 26.0.0-1)"),
        ):
            vk_bad_dep = tmp / f"vk-bad-dep-{len(cases)}.deb"
            _make_custom_deb(vk_bad_dep, "panvk-vulkan", "26.0.0-1", "arm64", vk_files, depends=bad_deps)
            cases.append((label, valid_lfdevs, vk_bad_dep, gl_ok))

        # 8. Unsatisfied inter-package Depends constraints.
        vk_unsat_ge = tmp / "vk-unsat-ge.deb"
        _make_custom_deb(
            vk_unsat_ge, "panvk-vulkan", "26.0.0-1", "arm64", vk_files,
            depends="panfrost-zink-gl (>= 99.0.0)",
        )
        cases.append(("unsatisfied inter-package >=", valid_lfdevs, vk_unsat_ge, gl_ok))

        gl_unsat_lt = tmp / "gl-unsat-lt.deb"
        _make_custom_deb(
            gl_unsat_lt, "panfrost-zink-gl", "26.0.0-1", "arm64", gl_files,
            depends="panvk-vulkan (<< 26.0.0-1)",
        )
        cases.append(("unsatisfied inter-package <<", valid_lfdevs, vk_ok, gl_unsat_lt))

        for label, lf, vk, gl in cases:
            out_report = tmp / "report-fail.env"
            if out_report.exists():
                out_report.unlink()
            res = run_validator(lf, vk, gl, out_report)
            assert res.returncode != 0, f"validator must reject {label}, stdout={res.stdout!r} stderr={res.stderr!r}"
            assert not out_report.exists(), f"rejected case {label} must not write eval_report"


def _compress_zstd(raw: bytes) -> bytes:
    zstd_bin = shutil.which("zstd")
    if zstd_bin:
        return subprocess.check_output([zstd_bin, "-q"], input=raw)
    import compression.zstd as zstd  # type: ignore[import-not-found]
    return zstd.compress(raw)


def _make_zst_deb(
    path: Path,
    package: str,
    version: str,
    arch: str,
    files: dict[str, bytes],
    symlinks: dict[str, str] | None = None,
) -> None:
    ctrl_buf = io.BytesIO()
    control_text = (
        f"Package: {package}\n"
        f"Version: {version}\n"
        f"Architecture: {arch}\n"
        f"Maintainer: Test <test@localhost>\n"
        f"Description: Mock Mali zstd deb\n"
    ).encode("utf-8")
    with tarfile.open(fileobj=ctrl_buf, mode="w") as tf:
        info = tarfile.TarInfo("./control")
        info.size = len(control_text)
        info.mode = 0o644
        tf.addfile(info, io.BytesIO(control_text))

    data_buf = io.BytesIO()
    with tarfile.open(fileobj=data_buf, mode="w") as tf:
        for rel, content in files.items():
            tar_name = (
                rel
                if rel.startswith(("./", "../", "/")) or ".." in rel.split("/")
                else f"./{rel}"
            )
            info = tarfile.TarInfo(tar_name)
            info.size = len(content)
            info.mode = 0o755 if ".so" in rel else 0o644
            tf.addfile(info, io.BytesIO(content))
        for rel, target in (symlinks or {}).items():
            tar_name = rel if rel.startswith(("./", "../", "/")) else f"./{rel}"
            info = tarfile.TarInfo(tar_name)
            info.type = tarfile.SYMTYPE
            info.linkname = target
            info.mode = 0o777
            tf.addfile(info)

    ar_bytes = b"!<arch>\n"
    ar_bytes += base.ar_member("debian-binary", b"2.0\n")
    ar_bytes += base.ar_member("control.tar.zst", _compress_zstd(ctrl_buf.getvalue()))
    ar_bytes += base.ar_member("data.tar.zst", _compress_zstd(data_buf.getvalue()))
    path.write_bytes(ar_bytes)


def _make_arch_pkg(
    path: Path,
    files: dict[str, bytes],
    symlinks: dict[str, str] | None = None,
    hardlinks: dict[str, str] | None = None,
    comp: str = "zst",
    include_meta: bool = True,
) -> None:
    tar_buf = io.BytesIO()
    with tarfile.open(fileobj=tar_buf, mode="w") as tf:
        if include_meta:
            for meta_name, meta_body in (
                (".PKGINFO", b"pkgname = mock-adreno\npkgver = 27.0.0-1\narch = aarch64\n"),
                (".MTREE", b"#mtree\n"),
                (".BUILDINFO", b"format = 2\n"),
                (".INSTALL", b"post_install() { :; }\n"),
                (".CHANGELOG", b"2026-01-01 test\n"),
            ):
                info = tarfile.TarInfo(meta_name)
                info.size = len(meta_body)
                info.mode = 0o644
                tf.addfile(info, io.BytesIO(meta_body))
        for rel, data in files.items():
            info = tarfile.TarInfo(rel)
            info.size = len(data)
            info.mode = 0o755 if ".so" in rel else 0o644
            tf.addfile(info, io.BytesIO(data))
        for rel, target in (symlinks or {}).items():
            info = tarfile.TarInfo(rel)
            info.type = tarfile.SYMTYPE
            info.linkname = target
            info.mode = 0o777
            tf.addfile(info)
        for rel, target in (hardlinks or {}).items():
            info = tarfile.TarInfo(rel)
            info.type = tarfile.LNKTYPE
            info.linkname = target
            tf.addfile(info)

    raw_tar = tar_buf.getvalue()
    if comp == "zst":
        path.write_bytes(_compress_zstd(raw_tar))
    elif comp == "xz":
        import lzma
        path.write_bytes(lzma.compress(raw_tar))
    elif comp == "gz":
        import gzip
        path.write_bytes(gzip.compress(raw_tar))
    elif comp == "none":
        path.write_bytes(raw_tar)
    else:
        raise ValueError(f"unsupported comp: {comp}")


def _build_restricted_bin_without_dpkg_ar(dest: Path) -> Path:
    dest.mkdir(parents=True, exist_ok=True)
    # Fail-closed guard stubs for host systemd/D-Bus.
    for blocked_cmd in ("systemctl", "dbus-update-activation-environment"):
        stub = dest / blocked_cmd
        stub.write_text(
            f"#!/usr/bin/env bash\necho 'ERROR: blocked {blocked_cmd}' >&2\nexit 99\n",
            encoding="utf-8",
        )
        stub.chmod(0o755)
    needed = (
        "awk", "basename", "bash", "cat", "chmod", "cmp", "cp", "cut", "date",
        "dirname", "env", "find", "flock", "grep", "head", "id", "ln", "mkdir",
        "mktemp", "mv", "od", "printf", "python3", "readlink", "rm", "sed",
        "sh", "sha256sum", "sort", "stat", "tail", "tr", "uname", "wc", "zstd",
    )
    for name in needed:
        resolved = shutil.which(name)
        if resolved and not (dest / name).exists():
            (dest / name).symlink_to(resolved)
    assert shutil.which("dpkg-deb", path=str(dest)) is None
    assert shutil.which("ar", path=str(dest)) is None
    assert shutil.which("python3", path=str(dest)) is not None
    assert shutil.which("zstd", path=str(dest)) is not None
    return dest


def test_cross_distro_archive_and_zst_deb_support() -> None:
    with tempfile.TemporaryDirectory(prefix="ds-xdistro-") as td:
        tmp = Path(td)
        env = setup_env(tmp)
        rootfs = Path(env["DROIDSPACES_SYSTEM_ROOT"])
        official_before = tree_digest(rootfs / "usr")

        # 1. Pure-Python .deb (control.tar.zst + data.tar.zst) with both dpkg-deb and ar absent.
        restricted_bin = _build_restricted_bin_without_dpkg_ar(tmp / "restricted-bin")
        env_no_dpkg_ar = {**env, "PATH": str(restricted_bin)}

        vk_zst = tmp / "alhkxsj-vk-zst.deb"
        gl_zst = tmp / "alhkxsj-gl-zst.deb"
        vk_files = {
            "usr/lib/aarch64-linux-gnu/libvulkan_panfrost_kbase.so": ELF_AARCH64_VK,
            "usr/share/vulkan/icd.d/panfrost_kbase_icd.aarch64.json": json.dumps(
                {"file_format_version": "1.0.0", "ICD": {"library_path": "/usr/lib/aarch64-linux-gnu/libvulkan_panfrost_kbase.so"}}
            ).encode(),
        }
        gl_files = {
            "usr/lib/aarch64-linux-gnu/libEGL_mesa.so.0.0.0": make_aarch64_elf_with_soname("libEGL_mesa.so.0"),
            "usr/lib/aarch64-linux-gnu/libGLX_mesa.so.0.0.0": make_aarch64_elf_with_soname("libGLX_mesa.so.0"),
            "usr/lib/aarch64-linux-gnu/libgbm.so.1.0.0": make_aarch64_elf_with_soname("libgbm.so.1"),
            "usr/lib/aarch64-linux-gnu/dri/libdril_dri.so": ELF_AARCH64_NOVK,
            "usr/lib/aarch64-linux-gnu/gbm/dri_gbm.so": ELF_AARCH64_NOVK,
            "usr/share/glvnd/egl_vendor.d/50_mesa.json": b'{"file_format_version":"1.0.0","ICD":{"library_path":"libEGL_mesa.so.0"}}\n',
        }
        gl_links = {
            "usr/lib/aarch64-linux-gnu/dri/zink_dri.so": "libdril_dri.so",
            "usr/lib/aarch64-linux-gnu/dri/panfrost_dri.so": "libdril_dri.so",
        }
        _make_zst_deb(vk_zst, "mesa-panvk-kbase", "26.3.0-zst1", "arm64", vk_files)
        _make_zst_deb(gl_zst, "mesa-panfrost-gl-kbase", "26.3.0-zst1", "arm64", gl_files, symlinks=gl_links)

        run_cmd([
            "bash", str(INSTALL_MESA),
            "--install-mali", "mali-alhkxsj",
            "--debs", str(vk_zst), str(gl_zst),
            "--source-repo", "https://github.com/Alhkxsj/mesa",
            "--source-ref", "kbase-zst",
            "--distro", "arch",
            "--arch", "arm64",
            "--allow-unverified-elf",
        ], env_no_dpkg_ar)

        mali_mf = parse_kv((tmp / "usr/share/droidspaces/gpu/mali-alhkxsj.manifest").read_text())
        assert mali_mf["DRIVER_VERSION"] == "26.3.0-zst1", mali_mf
        assert mali_mf["RENDERERS"] == "zink,panfrost", mali_mf
        assert Path(mali_mf["ICD_PATH"]).is_file()
        assert Path(mali_mf["ICD_LIB_PATH"]).is_file()
        assert tree_digest(rootfs / "usr") == official_before

        # Wrong-arch zst deb must be rejected without dpkg-deb/ar.
        vk_amd64 = tmp / "alhkxsj-vk-amd64.deb"
        _make_zst_deb(vk_amd64, "mesa-panvk-kbase", "26.3.0-zst2", "amd64", vk_files)
        res = run_cmd([
            "bash", str(INSTALL_MESA), "--install-mali", "mali-alhkxsj",
            "--debs", str(vk_amd64), str(gl_zst), "--allow-unverified-elf",
        ], env_no_dpkg_ar, check=False)
        assert res.returncode != 0, "amd64 zst deb must be rejected"

        # 2a. Arch Linux Adreno uncompressed .tar bundle containing split .pkg.tar.zst + .sig.
        arch_vk_pkg = tmp / "vulkan-freedreno-27.0.0-1-aarch64.pkg.tar.zst"
        arch_mesa_pkg = tmp / "mesa-27.0.0-1-aarch64.pkg.tar.zst"
        _make_arch_pkg(
            arch_vk_pkg,
            files={
                "usr/lib/libvulkan_freedreno.so": ELF_AARCH64_VK,
                "usr/share/vulkan/icd.d/freedreno_icd.aarch64.json": json.dumps(
                    {"file_format_version": "1.0.0", "ICD": {"library_path": "/usr/lib/libvulkan_freedreno.so", "api_version": "1.4.363"}}
                ).encode(),
            },
        )
        _make_arch_pkg(
            arch_mesa_pkg,
            files={
                "usr/lib/libEGL_mesa.so.0.0.0": ELF_AARCH64_NOVK,
                "usr/lib/libGLX_mesa.so.0.0.0": ELF_AARCH64_NOVK,
                "usr/lib/libgbm.so.1.0.0": ELF_AARCH64_NOVK,
                "usr/lib/dri/libdril_dri.so": ELF_AARCH64_NOVK,
                "usr/lib/gbm/dri_gbm.so": ELF_AARCH64_NOVK,
                "usr/share/glvnd/egl_vendor.d/50_mesa.json": b'{"file_format_version":"1.0.0","ICD":{"library_path":"libEGL_mesa.so.0"}}\n',
                "usr/share/drirc.d/00-turnip-defaults.conf": b"<driconf/>\n",
            },
            symlinks={
                "usr/lib/libEGL_mesa.so.0": "libEGL_mesa.so.0.0.0",
                "usr/lib/libGLX_mesa.so.0": "libGLX_mesa.so.0.0.0",
                "usr/lib/libgbm.so.1": "libgbm.so.1.0.0",
                "usr/lib/dri/kgsl_dri.so": "libdril_dri.so",
                "usr/lib/dri/zink_dri.so": "libdril_dri.so",
                "usr/lib/dri/swrast_dri.so": "/usr/lib/dri/libdril_dri.so",
            },
            hardlinks={
                "usr/lib/dri/virtio_gpu_dri.so": "usr/lib/dri/libdril_dri.so",
            },
        )
        arch_bundle = tmp / "Adreno-lfdevs_27.0.0_archlinux_arm64.tar"
        with tarfile.open(arch_bundle, "w") as outer:
            for member_path in (arch_vk_pkg, arch_mesa_pkg):
                outer.add(member_path, arcname=member_path.name)
            sig_info = tarfile.TarInfo(arch_vk_pkg.name + ".sig")
            sig_data = b"mock-pgp-sig\n"
            sig_info.size = len(sig_data)
            outer.addfile(sig_info, io.BytesIO(sig_data))

        # Omit --driver-version to verify auto version detection from Arch bundle filename.
        run_cmd([
            "bash", str(INSTALL_MESA),
            "--install-adreno",
            "--archive", str(arch_bundle),
            "--mesa-only",
            "--distro", "arch",
            "--arch", "arm64",
            "--allow-unverified-elf",
        ], env)

        adreno_mf_path = tmp / "usr/share/droidspaces/gpu/adreno.manifest"
        adreno_mf = parse_kv(adreno_mf_path.read_text())
        arch_prefix = Path(tmp / "opt/droidspaces/gpu/adreno/27.0.0")
        assert adreno_mf["DRIVER_VERSION"] == "27.0.0", adreno_mf
        assert adreno_mf["PREFIX"] == str(arch_prefix), adreno_mf
        assert adreno_mf["RENDERERS"] == "kgsl,zink", adreno_mf
        assert Path(adreno_mf["ICD_PATH"]).is_file()
        assert Path(adreno_mf["ICD_LIB_PATH"]).is_file()
        icd_json = json.loads(Path(adreno_mf["ICD_PATH"]).read_text())
        assert icd_json["ICD"]["library_path"] == f"{arch_prefix}/usr/lib/libvulkan_freedreno.so", icd_json
        assert (arch_prefix / "usr/lib/dri/virtio_gpu_dri.so").is_file()
        for meta in (".PKGINFO", ".MTREE", ".BUILDINFO", ".INSTALL", ".CHANGELOG"):
            assert not (arch_prefix / meta).exists(), f"Arch metadata leaked into prefix: {meta}"
        assert not list(arch_prefix.rglob("*.sig"))
        assert tree_digest(rootfs / "usr") == official_before

        # 2b. Direct single .pkg.tar.zst archive install.
        direct_pkg = tmp / "mesa-adreno-27.1.0-1-aarch64.pkg.tar.zst"
        _make_arch_pkg(
            direct_pkg,
            files={
                "usr/lib/libvulkan_freedreno.so": ELF_AARCH64_VK,
                "usr/lib/libEGL_mesa.so.0.0.0": ELF_AARCH64_NOVK,
                "usr/lib/dri/libdril_dri.so": ELF_AARCH64_NOVK,
                "usr/lib/gbm/dri_gbm.so": ELF_AARCH64_NOVK,
                "usr/share/vulkan/icd.d/freedreno_icd.aarch64.json": json.dumps(
                    {"file_format_version": "1.0.0", "ICD": {"library_path": "/usr/lib/libvulkan_freedreno.so"}}
                ).encode(),
                "usr/share/glvnd/egl_vendor.d/50_mesa.json": b'{"file_format_version":"1.0.0","ICD":{"library_path":"libEGL_mesa.so.0"}}\n',
            },
            symlinks={
                "usr/lib/libEGL_mesa.so.0": "libEGL_mesa.so.0.0.0",
                "usr/lib/dri/kgsl_dri.so": "libdril_dri.so",
                "usr/lib/dri/zink_dri.so": "libdril_dri.so",
            },
        )
        run_cmd([
            "bash", str(INSTALL_MESA),
            "--install-adreno",
            "--archive", str(direct_pkg),
            "--mesa-only",
            "--driver-version", "27.1.0",
            "--distro", "arch",
            "--arch", "arm64",
            "--allow-unverified-elf",
        ], env)
        direct_prefix = Path(tmp / "opt/droidspaces/gpu/adreno/27.1.0")
        assert parse_kv(adreno_mf_path.read_text())["DRIVER_VERSION"] == "27.1.0"
        assert (direct_prefix / "usr/lib/libvulkan_freedreno.so").is_file()
        for meta in (".PKGINFO", ".MTREE", ".BUILDINFO", ".INSTALL", ".CHANGELOG"):
            assert not (direct_prefix / meta).exists(), f"Arch metadata leaked into direct pkg prefix: {meta}"

        # 2c. Plain uncompressed rootfs .tar (without inner .pkg.tar.*).
        plain_tar = tmp / "adreno-plain-27.2.0.tar"
        _make_arch_pkg(
            plain_tar,
            files={
                "usr/lib/libvulkan_freedreno.so": ELF_AARCH64_VK,
                "usr/lib/libEGL_mesa.so.0.0.0": ELF_AARCH64_NOVK,
                "usr/lib/dri/libdril_dri.so": ELF_AARCH64_NOVK,
                "usr/lib/gbm/dri_gbm.so": ELF_AARCH64_NOVK,
                "usr/share/vulkan/icd.d/freedreno_icd.aarch64.json": json.dumps(
                    {"file_format_version": "1.0.0", "ICD": {"library_path": "/usr/lib/libvulkan_freedreno.so"}}
                ).encode(),
                "usr/share/glvnd/egl_vendor.d/50_mesa.json": b'{"file_format_version":"1.0.0","ICD":{"library_path":"libEGL_mesa.so.0"}}\n',
            },
            symlinks={
                "usr/lib/libEGL_mesa.so.0": "libEGL_mesa.so.0.0.0",
                "usr/lib/dri/kgsl_dri.so": "libdril_dri.so",
            },
            comp="none",
            include_meta=False,
        )
        run_cmd([
            "bash", str(INSTALL_MESA),
            "--install-adreno",
            "--archive", str(plain_tar),
            "--mesa-only",
            "--driver-version", "27.2.0",
            "--distro", "arch",
            "--arch", "arm64",
            "--allow-unverified-elf",
        ], env)
        assert parse_kv(adreno_mf_path.read_text())["DRIVER_VERSION"] == "27.2.0"

        # 3. Negative path-traversal and unsafe symlink tests (.pkg.tar.zst, .tar, .deb).
        adreno_before = adreno_mf_path.read_text()
        mali_before = (tmp / "usr/share/droidspaces/gpu/mali-alhkxsj.manifest").read_text()

        # 3a. Malicious .pkg.tar.zst: parent traversal, absolute path, escaping symlink.
        bad_pkg_trav = tmp / "evil-trav.pkg.tar.zst"
        _make_arch_pkg(bad_pkg_trav, files={"../etc/evil": b"bad", "usr/lib/libvulkan_freedreno.so": ELF_AARCH64_VK})
        bad_pkg_abs = tmp / "evil-abs.pkg.tar.zst"
        _make_arch_pkg(bad_pkg_abs, files={"/etc/evil": b"bad", "usr/lib/libvulkan_freedreno.so": ELF_AARCH64_VK})
        bad_pkg_sym = tmp / "evil-sym.pkg.tar.zst"
        _make_arch_pkg(
            bad_pkg_sym,
            files={"usr/lib/libvulkan_freedreno.so": ELF_AARCH64_VK},
            symlinks={"usr/lib/escape.so": "../../../../etc/passwd"},
        )
        for idx, bad_pkg in enumerate((bad_pkg_trav, bad_pkg_abs, bad_pkg_sym), start=1):
            res = run_cmd([
                "bash", str(INSTALL_MESA), "--install-adreno", "--archive", str(bad_pkg),
                "--mesa-only", "--driver-version", f"28.0.{idx}", "--allow-unverified-elf",
            ], env, check=False)
            assert res.returncode != 0, f"malicious pkg must be rejected: {bad_pkg}"
            assert not (tmp / f"opt/droidspaces/gpu/adreno/28.0.{idx}").exists()

        # 3b. Malicious outer .tar: traversal member, inner traversal pkg, unexpected payload file.
        bad_outer_trav = tmp / "evil-outer-trav.tar"
        with tarfile.open(bad_outer_trav, "w") as outer:
            info = tarfile.TarInfo("../escape.pkg.tar.zst")
            payload = arch_vk_pkg.read_bytes()
            info.size = len(payload)
            outer.addfile(info, io.BytesIO(payload))
        bad_outer_inner = tmp / "evil-outer-inner.tar"
        with tarfile.open(bad_outer_inner, "w") as outer:
            outer.add(bad_pkg_trav, arcname="vulkan-freedreno.pkg.tar.zst")
        bad_outer_unexpected = tmp / "evil-outer-unexpected.tar"
        with tarfile.open(bad_outer_unexpected, "w") as outer:
            outer.add(arch_vk_pkg, arcname=arch_vk_pkg.name)
            extra_info = tarfile.TarInfo("unexpected.sh")
            extra_info.size = 4
            outer.addfile(extra_info, io.BytesIO(b"bad\n"))
        for idx, bad_tar in enumerate((bad_outer_trav, bad_outer_inner, bad_outer_unexpected), start=10):
            res = run_cmd([
                "bash", str(INSTALL_MESA), "--install-adreno", "--archive", str(bad_tar),
                "--mesa-only", "--driver-version", f"28.0.{idx}", "--allow-unverified-elf",
            ], env, check=False)
            assert res.returncode != 0, f"malicious outer tar must be rejected: {bad_tar}"
            assert not (tmp / f"opt/droidspaces/gpu/adreno/28.0.{idx}").exists()
        assert adreno_mf_path.read_text() == adreno_before

        # 3c. Malicious .deb (zst, without dpkg-deb/ar): traversal, absolute path, escaping symlink, symlink-dir write.
        bad_deb_trav = tmp / "evil-trav.deb"
        _make_zst_deb(bad_deb_trav, "mesa-panvk-kbase", "26.3.0-bad1", "arm64", {**vk_files, "../etc/evil": b"bad"})
        bad_deb_abs = tmp / "evil-abs.deb"
        _make_zst_deb(bad_deb_abs, "mesa-panvk-kbase", "26.3.0-bad2", "arm64", {**vk_files, "/etc/evil": b"bad"})
        bad_deb_sym = tmp / "evil-sym.deb"
        _make_zst_deb(
            bad_deb_sym, "mesa-panvk-kbase", "26.3.0-bad3", "arm64", vk_files,
            symlinks={"usr/lib/aarch64-linux-gnu/escape.so": "../../../../etc/passwd"},
        )
        bad_deb_symdir = tmp / "evil-symdir.deb"
        symdir_buf = io.BytesIO()
        with tarfile.open(fileobj=symdir_buf, mode="w") as tf:
            for rel, content in vk_files.items():
                info = tarfile.TarInfo(f"./{rel}")
                info.size = len(content)
                info.mode = 0o755 if ".so" in rel else 0o644
                tf.addfile(info, io.BytesIO(content))
            s = tarfile.TarInfo("./usr/evil_dir")
            s.type = tarfile.SYMTYPE
            s.linkname = "/etc"
            tf.addfile(s)
            f = tarfile.TarInfo("./usr/evil_dir/pwn")
            f.size = 3
            tf.addfile(f, io.BytesIO(b"pwn"))
        ctrl_symdir = io.BytesIO()
        ctrl_txt = b"Package: mesa-panvk-kbase\nVersion: 26.3.0-bad4\nArchitecture: arm64\n"
        with tarfile.open(fileobj=ctrl_symdir, mode="w") as tf:
            ci = tarfile.TarInfo("./control")
            ci.size = len(ctrl_txt)
            tf.addfile(ci, io.BytesIO(ctrl_txt))
        bad_deb_symdir.write_bytes(
            b"!<arch>\n"
            + base.ar_member("debian-binary", b"2.0\n")
            + base.ar_member("control.tar.zst", _compress_zstd(ctrl_symdir.getvalue()))
            + base.ar_member("data.tar.zst", _compress_zstd(symdir_buf.getvalue()))
        )
        for idx, (bad_vk, bad_ver) in enumerate((
            (bad_deb_trav, "26.3.0-bad1"),
            (bad_deb_abs, "26.3.0-bad2"),
            (bad_deb_sym, "26.3.0-bad3"),
            (bad_deb_symdir, "26.3.0-bad4"),
        ), start=1):
            bad_gl = tmp / f"gl-bad-{idx}.deb"
            _make_zst_deb(bad_gl, "mesa-panfrost-gl-kbase", bad_ver, "arm64", gl_files, symlinks=gl_links)
            res = run_cmd([
                "bash", str(INSTALL_MESA), "--install-mali", "mali-alhkxsj",
                "--debs", str(bad_vk), str(bad_gl), "--allow-unverified-elf",
            ], env_no_dpkg_ar, check=False)
            assert res.returncode != 0, f"malicious deb must be rejected: {bad_vk}"
            assert not (tmp / f"opt/droidspaces/gpu/mali-alhkxsj/{bad_ver}").exists()
        assert (tmp / "usr/share/droidspaces/gpu/mali-alhkxsj.manifest").read_text() == mali_before

        # 4. Offline --install-adreno --archive with custom prefix root and unset DROIDSPACES_SYSTEM_ROOT
        #    must NOT invoke detect_target or read host /etc/os-release, and must preserve explicit --distro.
        detect_log = tmp / "detect-target.log"
        env_no_sysroot = {k: v for k, v in env.items() if k != "DROIDSPACES_SYSTEM_ROOT"}
        run_cmd([
            "bash", str(INSTALL_MESA),
            "--install-adreno",
            "--archive", str(direct_pkg),
            "--mesa-only",
            "--driver-version", "27.3.0",
            "--distro", "archlinux",
            "--arch", "arm64",
            "--allow-unverified-elf",
        ], env_no_sysroot)
        assert parse_kv(adreno_mf_path.read_text())["DRIVER_VERSION"] == "27.3.0"
        assert parse_kv(adreno_mf_path.read_text())["DISTRO"] == "archlinux"

        pm_guard_script = f"""
set -euo pipefail
source {str(INSTALL_MESA)!r}
detect_target() {{
    printf 'called\\n' > {str(detect_log)!r}
    exit 99
}}
MALI_PROVIDER=adreno
MALI_ARCHIVE={str(direct_pkg)!r}
MALI_DRIVER_VERSION=27.3.1
MALI_DISTRO=archlinux
MALI_ALLOW_UNVERIFIED_ELF=true
INSTALL_SCOPE=mesa
PACKAGE_MANAGER=""
install_mali_driver
printf 'PM=%s\\n' "$PACKAGE_MANAGER"
"""
        pm_res = run_cmd(["bash", "-c", pm_guard_script], env_no_sysroot)
        assert not detect_log.exists(), "offline install with custom prefix root must not invoke detect_target"
        assert "PM=\n" in pm_res.stdout, pm_res.stdout
        assert parse_kv(adreno_mf_path.read_text())["DISTRO"] == "archlinux"

        # Protected detect_target helper: only runs for default /opt/droidspaces/gpu with empty system_root,
        # preserves explicit MALI_DISTRO, and gracefully leaves PACKAGE_MANAGER empty on unsupported hosts.
        helper_script = f"""
set -euo pipefail
source {str(INSTALL_MESA)!r}
system_root() {{ printf ''; }}
MALI_PROVIDER=adreno
MALI_DISTRO=archlinux
PACKAGE_MANAGER=""
DETECTED_DISTRO="debian13"
detect_target() {{
    PACKAGE_MANAGER=pacman
    DETECTED_DISTRO=arch
}}
adreno_maybe_detect_target "/opt/droidspaces/gpu"
printf 'OK_PM=%s OK_DET=%s OK_MALI=%s\\n' "$PACKAGE_MANAGER" "$DETECTED_DISTRO" "$MALI_DISTRO"

PACKAGE_MANAGER=""
detect_target() {{
    die "不支持当前系统 MockOS。" "Unsupported system: MockOS."
}}
adreno_maybe_detect_target "/opt/droidspaces/gpu"
printf 'FAIL_PM=%s\\n' "$PACKAGE_MANAGER"
"""
        helper_res = run_cmd(["bash", "-c", helper_script], env_no_sysroot)
        assert "OK_PM=pacman OK_DET=arch OK_MALI=archlinux" in helper_res.stdout, helper_res.stdout
        assert "FAIL_PM=\n" in helper_res.stdout, helper_res.stdout
        assert tree_digest(rootfs / "usr") == official_before


def _raw_ar_header(name_field: bytes, size_field: bytes, trailer: bytes = b"`\n") -> bytes:
    assert len(name_field) == 16
    assert len(size_field) == 10
    assert len(trailer) == 2
    return name_field + (b"0" * 12) + (b"0" * 6) + (b"0" * 6) + b"100644  " + size_field + trailer


def test_p2_ar_hardening_and_chained_symlink_escape() -> None:
    with tempfile.TemporaryDirectory(prefix="ds-p2-hardening-") as td:
        tmp = Path(td)
        env = setup_env(tmp)
        rootfs = Path(env["DROIDSPACES_SYSTEM_ROOT"])
        official_before = tree_digest(rootfs / "usr")
        restricted_bin = _build_restricted_bin_without_dpkg_ar(tmp / "restricted-bin")
        env_no_dpkg_ar = {**env, "PATH": str(restricted_bin)}

        vk_files = {
            "usr/lib/aarch64-linux-gnu/libvulkan_panfrost_kbase.so": ELF_AARCH64_VK,
            "usr/share/vulkan/icd.d/panfrost_kbase_icd.aarch64.json": json.dumps(
                {"file_format_version": "1.0.0", "ICD": {"library_path": "/usr/lib/aarch64-linux-gnu/libvulkan_panfrost_kbase.so"}}
            ).encode(),
        }
        gl_files = {
            "usr/lib/aarch64-linux-gnu/libEGL_mesa.so.0.0.0": make_aarch64_elf_with_soname("libEGL_mesa.so.0"),
            "usr/lib/aarch64-linux-gnu/libGLX_mesa.so.0.0.0": make_aarch64_elf_with_soname("libGLX_mesa.so.0"),
            "usr/lib/aarch64-linux-gnu/libgbm.so.1.0.0": make_aarch64_elf_with_soname("libgbm.so.1"),
            "usr/lib/aarch64-linux-gnu/dri/libdril_dri.so": ELF_AARCH64_NOVK,
            "usr/lib/aarch64-linux-gnu/gbm/dri_gbm.so": ELF_AARCH64_NOVK,
            "usr/share/glvnd/egl_vendor.d/50_mesa.json": b'{"file_format_version":"1.0.0","ICD":{"library_path":"libEGL_mesa.so.0"}}\n',
        }
        gl_links = {
            "usr/lib/aarch64-linux-gnu/dri/zink_dri.so": "libdril_dri.so",
            "usr/lib/aarch64-linux-gnu/dri/panfrost_dri.so": "libdril_dri.so",
        }

        # 1. Chained relative symlink escape (a/b/c -> ../.. and a/b/d -> c/../../etc/passwd)
        #    and symlink loop must be rejected in .pkg.tar.zst, .deb, and isolated_relocate_staging_symlinks.
        chained_links = {
            "a/b/c": "../..",
            "a/b/d": "c/../../etc/passwd",
        }
        loop_links = {
            "a/b/loop1": "loop2",
            "a/b/loop2": "loop1",
        }
        for label, bad_links in (("chain", chained_links), ("loop", loop_links)):
            bad_pkg = tmp / f"adreno-{label}.pkg.tar.zst"
            _make_arch_pkg(
                bad_pkg,
                files={
                    "usr/lib/libvulkan_freedreno.so": ELF_AARCH64_VK,
                    "usr/share/vulkan/icd.d/freedreno_icd.aarch64.json": json.dumps(
                        {"file_format_version": "1.0.0", "ICD": {"library_path": "/usr/lib/libvulkan_freedreno.so"}}
                    ).encode(),
                },
                symlinks=bad_links,
            )
            res = run_cmd([
                "bash", str(INSTALL_MESA), "--install-adreno", "--archive", str(bad_pkg),
                "--mesa-only", "--driver-version", f"29.0.{label}", "--allow-unverified-elf",
            ], env, check=False)
            assert res.returncode != 0, f"{label} symlink in .pkg.tar.zst must be rejected"
            assert not (tmp / f"opt/droidspaces/gpu/adreno/29.0.{label}").exists()

            bad_vk_deb = tmp / f"mali-vk-{label}.deb"
            good_gl_deb = tmp / f"mali-gl-{label}.deb"
            _make_zst_deb(bad_vk_deb, "mesa-panvk-kbase", f"26.4.0-{label}", "arm64", vk_files, symlinks=bad_links)
            _make_zst_deb(good_gl_deb, "mesa-panfrost-gl-kbase", f"26.4.0-{label}", "arm64", gl_files, symlinks=gl_links)
            for test_env, tag in ((env_no_dpkg_ar, "py"), (env, "default")):
                res = run_cmd([
                    "bash", str(INSTALL_MESA), "--install-mali", "mali-alhkxsj",
                    "--debs", str(bad_vk_deb), str(good_gl_deb), "--allow-unverified-elf",
                ], test_env, check=False)
                assert res.returncode != 0, f"{label} symlink in .deb ({tag}) must be rejected"
                assert not (tmp / f"opt/droidspaces/gpu/mali-alhkxsj/26.4.0-{label}").exists()

            stage_dir = tmp / f"stage-{label}"
            (stage_dir / "a/b").mkdir(parents=True, exist_ok=True)
            for rel, tgt in bad_links.items():
                os.symlink(tgt, stage_dir / rel)
            reloc_res = run_cmd([
                "bash", "-c",
                f"set -euo pipefail; source {str(INSTALL_MESA)!r}; isolated_relocate_staging_symlinks {str(stage_dir)!r}",
            ], env, check=False)
            assert reloc_res.returncode != 0, f"isolated_relocate_staging_symlinks must reject {label}"

        # 2. Hardened ar parser: truncated trailing header, blank/negative/non-digit size, invalid trailer magic.
        good_vk = tmp / "good-vk.deb"
        good_gl = tmp / "good-gl.deb"
        _make_zst_deb(good_vk, "mesa-panvk-kbase", "26.5.0-1", "arm64", vk_files)
        _make_zst_deb(good_gl, "mesa-panfrost-gl-kbase", "26.5.0-1", "arm64", gl_files, symlinks=gl_links)
        base_bytes = good_vk.read_bytes()

        malformed_debs: list[tuple[str, bytes]] = [
            ("trunc-1b", base_bytes + b"X"),
            ("trunc-20b", base_bytes + b"trailing-header-part"),
            ("trunc-59b", base_bytes + (b"Z" * 59)),
            ("blank-size", base_bytes + _raw_ar_header(b"extra.txt       ", b"          ")),
            ("neg-size", base_bytes + _raw_ar_header(b"extra.txt       ", b"-1        ")),
            ("alpha-size", base_bytes + _raw_ar_header(b"extra.txt       ", b"12ab      ")),
            ("bad-magic", base_bytes + _raw_ar_header(b"extra.txt       ", b"0         ", trailer=b"XX")),
        ]
        for label, payload in malformed_debs:
            bad_deb = tmp / f"malformed-{label}.deb"
            bad_deb.write_bytes(payload)
            v1 = run_cmd([
                "bash", "-c",
                f"set -euo pipefail; source {str(INSTALL_MESA)!r}; validate_deb_arm64 {str(bad_deb)!r}",
            ], env_no_dpkg_ar, check=False)
            assert v1.returncode != 0, f"validate_deb_arm64 must reject {label}"
            v2 = run_cmd([
                "bash", "-c",
                f"set -euo pipefail; source {str(INSTALL_MESA)!r}; validate_alhkxsj_dual_debs {str(bad_deb)!r} {str(good_gl)!r}",
            ], env_no_dpkg_ar, check=False)
            assert v2.returncode != 0, f"validate_alhkxsj_dual_debs must reject {label}"

        # Odd-sized final member with NO trailing padding byte must still be accepted.
        def _build_tar_bytes(files_map: dict[str, bytes], symlinks_map: dict[str, str] | None = None) -> bytes:
            buf = io.BytesIO()
            with tarfile.open(fileobj=buf, mode="w") as tf:
                for rel, content in files_map.items():
                    info = tarfile.TarInfo(f"./{rel}")
                    info.size = len(content)
                    info.mode = 0o755 if ".so" in rel else 0o644
                    tf.addfile(info, io.BytesIO(content))
                for rel, tgt in (symlinks_map or {}).items():
                    info = tarfile.TarInfo(f"./{rel}")
                    info.type = tarfile.SYMTYPE
                    info.linkname = tgt
                    info.mode = 0o777
                    tf.addfile(info)
            return buf.getvalue()

        def _make_ctrl_zst(pkg: str, ver: str) -> bytes:
            ctrl_txt = f"Package: {pkg}\nVersion: {ver}\nArchitecture: arm64\n".encode()
            return _compress_zstd(_build_tar_bytes({"control": ctrl_txt}))

        odd_vk_deb = tmp / "odd-eof-vk.deb"
        odd_ctrl_zst = _make_ctrl_zst("mesa-panvk-kbase", "26.5.0-1")
        odd_data_zst = _compress_zstd(_build_tar_bytes(vk_files))
        odd_tail = b"123"  # odd length (3 bytes), intentionally omit trailing \n padding at EOF
        odd_vk_deb.write_bytes(
            b"!<arch>\n"
            + base.ar_member("debian-binary", b"2.0\n")
            + base.ar_member("control.tar.zst", odd_ctrl_zst)
            + base.ar_member("data.tar.zst", odd_data_zst)
            + _raw_ar_header(b"note.txt        ", f"{len(odd_tail):<10}".encode("ascii"))
            + odd_tail
        )
        run_cmd([
            "bash", "-c",
            f"set -euo pipefail; source {str(INSTALL_MESA)!r}; validate_deb_arm64 {str(odd_vk_deb)!r}; validate_alhkxsj_dual_debs {str(odd_vk_deb)!r} {str(good_gl)!r}",
        ], env_no_dpkg_ar)

        # 3. GNU // extended long filename table (and BSD #1/<len>) ar archives parse cleanly end-to-end.
        gnu_vk = tmp / "gnu-longname-vk.deb"
        gnu_gl = tmp / "gnu-longname-gl.deb"
        gnu_ver = "26.6.0-gnu1"
        gnu_strtab = b"debian-binary/\ncontrol.tar.zst/\ndata.tar.zst/\n"
        off_deb = 0
        off_ctrl = gnu_strtab.index(b"control.tar.zst/")
        off_data = gnu_strtab.index(b"data.tar.zst/")

        def _gnu_ar_member(ref: str, data: bytes) -> bytes:
            pad = b"\n" if len(data) % 2 else b""
            return _raw_ar_header(f"{ref:<16}".encode("ascii"), f"{len(data):<10}".encode("ascii")) + data + pad

        gnu_vk.write_bytes(
            b"!<arch>\n"
            + _gnu_ar_member("//", gnu_strtab)
            + _gnu_ar_member(f"/{off_deb}", b"2.0\n")
            + _gnu_ar_member(f"/{off_ctrl}", _make_ctrl_zst("mesa-panvk-kbase", gnu_ver))
            + _gnu_ar_member(f"/{off_data}", _compress_zstd(_build_tar_bytes(vk_files)))
        )

        # Also exercise BSD #1/<len> long filenames on the GL deb.
        def _bsd_ar_member(name: str, data: bytes) -> bytes:
            name_bytes = name.encode("utf-8")
            body = name_bytes + data
            pad = b"\n" if len(body) % 2 else b""
            return _raw_ar_header(f"#1/{len(name_bytes):<13}".encode("ascii"), f"{len(body):<10}".encode("ascii")) + body + pad

        gnu_gl.write_bytes(
            b"!<arch>\n"
            + _bsd_ar_member("debian-binary", b"2.0\n")
            + _bsd_ar_member("control.tar.zst", _make_ctrl_zst("mesa-panfrost-gl-kbase", gnu_ver))
            + _bsd_ar_member("data.tar.zst", _compress_zstd(_build_tar_bytes(gl_files, gl_links)))
        )

        run_cmd([
            "bash", str(INSTALL_MESA),
            "--install-mali", "mali-alhkxsj",
            "--debs", str(gnu_vk), str(gnu_gl),
            "--source-repo", "https://github.com/Alhkxsj/mesa",
            "--source-ref", "kbase-gnu-bsd-ar",
            "--distro", "archlinux",
            "--arch", "arm64",
            "--allow-unverified-elf",
        ], env_no_dpkg_ar)
        gnu_mf = parse_kv((tmp / "usr/share/droidspaces/gpu/mali-alhkxsj.manifest").read_text())
        assert gnu_mf["DRIVER_VERSION"] == gnu_ver, gnu_mf
        assert Path(gnu_mf["ICD_PATH"]).is_file()
        assert Path(gnu_mf["ICD_LIB_PATH"]).is_file()
        assert tree_digest(rootfs / "usr") == official_before


def main() -> None:
    test_adreno_isolated_install()
    test_three_driver_switch_and_software()
    test_lifecycle_and_rollback()
    test_rename_failure_and_concurrency()
    test_legacy_turnip_icd_compat()
    test_legacy_mesa_update_sync_and_rollback()
    test_media_decode_and_online_isolated()
    test_tui_universal_entry_points()
    test_probe_privdrop_and_device_permission()
    test_same_version_different_manifest_restore()
    test_llvm_and_generic_library_isolation()
    test_same_version_payload_immutability()
    test_identical_reinstall_preserves_rollback()
    test_media_failure_transaction_rollback()
    test_compat_first_install_failure_and_cache_repair()
    test_compat_payload_cache_integrity()
    test_root_uninstall_component_record_isolation()
    test_alhkxsj_dual_package_binding()
    test_alhkxsj_versioned_egl_payload()
    test_tui_elevation_drivers_status_and_redetect_confirm()
    test_mali_distribution_workflow_and_dual_package_validator()
    test_cross_distro_archive_and_zst_deb_support()
    test_p2_ar_hardening_and_chained_symlink_escape()
    print("Three-driver GPU isolation, legacy #8 compatibility, media and lifecycle checks passed")


if __name__ == "__main__":
    main()
