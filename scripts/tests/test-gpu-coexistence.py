#!/usr/bin/env python3
"""Offline verification suite for universal multi-GPU coexistence & first-boot init (Phase B).
Runs completely offline in a TemporaryDirectory with mock /dev, mock ELF64 AArch64 .so,
mock .deb/.tar.gz archives, and a counting mock probe script.
"""

from __future__ import annotations

import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import stat
import struct
import subprocess
import sys
import tarfile
import tempfile
import time

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[2]
TUI_DIR = ROOT / "scripts" / "tui"
GPU_INIT = TUI_DIR / "droidspaces-gpu-init.sh"
GPU_SESSION = TUI_DIR / "droidspaces-gpu-session.sh"
GPU_CLI = TUI_DIR / "droidspaces-gpu.sh"
INSTALL_MESA = TUI_DIR / "install-mesa.sh"
ZYGONE_CLI = TUI_DIR / "droidspaces-zygone.sh"
PACKAGE_TUI = ROOT / "scripts" / "package-tui.sh"
ANLAND_GPU_PROFILE = ROOT.parent / "Gold_anland/producers/common/startup/gpu-profile.sh"


def make_elf64(machine: int, with_vk_sym: bool = True) -> bytes:
    """Build valid minimal ELF64 LSB ET_DYN object with SHT_DYNSYM + SHT_STRTAB."""
    dynstr = bytearray(b"\x00")
    if with_vk_sym:
        name_off = len(dynstr)
        dynstr.extend(b"vk_icdGetInstanceProcAddr\x00")
    else:
        name_off = len(dynstr)
        dynstr.extend(b"dummy_other_sym\x00")

    # Align dynstr to 8 bytes
    while len(dynstr) % 8 != 0:
        dynstr.append(0)

    # Dynsym: entry 0 (null), entry 1 (vk_icdGetInstanceProcAddr or dummy_other_sym)
    # Elf64_Sym: st_name(I), st_info(B), st_other(B), st_shndx(H), st_value(Q), st_size(Q) = 24 bytes
    sym0 = struct.pack("<IBBHQQ", 0, 0, 0, 0, 0, 0)
    # STB_GLOBAL(1)<<4 | STT_FUNC(2) = 0x12, STV_DEFAULT = 0, st_shndx = 1 (defined)
    sym1 = struct.pack("<IBBHQQ", name_off, 0x12, 0, 1, 0x1000, 16)
    dynsym = sym0 + sym1

    ehdr_size = 64
    dynsym_off = ehdr_size
    dynstr_off = dynsym_off + len(dynsym)
    shstrtab = b"\x00.dynsym\x00.dynstr\x00.shstrtab\x00"
    while len(shstrtab) % 8 != 0:
        shstrtab += b"\x00"
    shstr_off = dynstr_off + len(dynstr)
    shoff = shstr_off + len(shstrtab)

    # Elf64_Ehdr (64 bytes)
    ehdr = struct.pack(
        "<16sHHIQQQIHHHHHH",
        b"\x7fELF\x02\x01\x01" + b"\x00" * 9,
        3,          # e_type = ET_DYN
        machine,    # e_machine = 0xB7 (AArch64) or 0x3E (x86_64)
        1,          # e_version
        0, 0,       # e_entry, e_phoff
        shoff,      # e_shoff
        0,          # e_flags
        64, 0, 0,   # e_ehsize, e_phentsize, e_phnum
        64, 4, 3,   # e_shentsize, e_shnum, e_shstrndx
    )

    # Elf64_Shdr: 0=NULL, 1=.dynsym (SHT_DYNSYM=11, sh_link=2), 2=.dynstr (SHT_STRTAB=3), 3=.shstrtab (SHT_STRTAB=3)
    sh0 = struct.pack("<IIQQQQIIQQ", 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    sh1 = struct.pack("<IIQQQQIIQQ", 1, 11, 2, dynsym_off, dynsym_off, len(dynsym), 2, 1, 8, 24)
    sh2 = struct.pack("<IIQQQQIIQQ", 9, 3, 2, dynstr_off, dynstr_off, len(dynstr), 0, 0, 1, 0)
    sh3 = struct.pack("<IIQQQQIIQQ", 17, 3, 0, shstr_off, shstr_off, len(shstrtab), 0, 0, 1, 0)

    return ehdr + dynsym + bytes(dynstr) + shstrtab + sh0 + sh1 + sh2 + sh3


ELF_AARCH64_VK = make_elf64(0xB7, with_vk_sym=True)
ELF_AARCH64_NOVK = make_elf64(0xB7, with_vk_sym=False)
ELF_X86_64_VK = make_elf64(0x3E, with_vk_sym=True)


def make_tar_gz(path: Path, files: dict[str, bytes]) -> None:
    with tarfile.open(path, "w:gz") as tf:
        for rel, data in files.items():
            info = tarfile.TarInfo(rel)
            info.size = len(data)
            info.mode = 0o755 if ".so" in rel else 0o644
            tf.addfile(info, io.BytesIO(data))


def ar_member(name: str, data: bytes) -> bytes:
    header = (
        f"{name:<16}"
        f"{0:<12}"
        f"{0:<6}"
        f"{0:<6}"
        f"{100644:<8}"
        f"{len(data):<10}"
        "`\n"
    ).encode("ascii")
    assert len(header) == 60
    pad = b"\n" if len(data) % 2 == 1 else b""
    return header + data + pad


def make_deb(path: Path, package: str, version: str, arch: str, files: dict[str, bytes]) -> None:
    ctrl_buf = io.BytesIO()
    control_text = (
        f"Package: {package}\n"
        f"Version: {version}\n"
        f"Architecture: {arch}\n"
        f"Maintainer: Test <test@localhost>\n"
        f"Description: Mock Mali package\n"
    ).encode("utf-8")
    with tarfile.open(fileobj=ctrl_buf, mode="w:gz") as tf:
        info = tarfile.TarInfo("./control")
        info.size = len(control_text)
        info.mode = 0o644
        tf.addfile(info, io.BytesIO(control_text))

    data_buf = io.BytesIO()
    with tarfile.open(fileobj=data_buf, mode="w:gz") as tf:
        for rel, content in files.items():
            info = tarfile.TarInfo(f"./{rel.lstrip('/')}")
            info.size = len(content)
            info.mode = 0o755 if ".so" in rel else 0o644
            tf.addfile(info, io.BytesIO(content))

    ar_bytes = b"!<arch>\n"
    ar_bytes += ar_member("debian-binary", b"2.0\n")
    ar_bytes += ar_member("control.tar.gz", ctrl_buf.getvalue())
    ar_bytes += ar_member("data.tar.gz", data_buf.getvalue())
    path.write_bytes(ar_bytes)


_ENV_ALLOWLIST = ("PATH", "HOME", "USER", "LOGNAME", "LANG", "LC_ALL", "TMPDIR", "TERM", "CC")


def clean_base_env(extra_path_prefix: Path | None = None) -> dict[str, str]:
    """Return a minimal allowlisted environment free of host desktop/session/GPU vars."""
    env: dict[str, str] = {}
    for key in _ENV_ALLOWLIST:
        val = os.environ.get(key)
        if val is not None:
            env[key] = val
    base_path = env.get("PATH", "/usr/bin:/bin")
    env["PATH"] = f"{extra_path_prefix}:{base_path}" if extra_path_prefix is not None else base_path
    return env


def build_fixture_env(tmp: Path) -> dict[str, str]:
    for sub in ("etc/droidspaces", "var/lib/droidspaces-gpu", "usr/share/droidspaces/gpu", "run/droidspaces-gpu", "run/user", "opt/droidspaces/gpu", "dev/dri", "dev/dma_heap", "bin"):
        (tmp / sub).mkdir(parents=True, exist_ok=True)
    # Fail-closed guard stubs so offline tests can NEVER mutate the host's
    # systemd user manager or D-Bus activation environment.
    guard_bin = tmp / "bin"
    for blocked_cmd in ("systemctl", "dbus-update-activation-environment"):
        stub = guard_bin / blocked_cmd
        stub.write_text(
            f"#!/usr/bin/env bash\n"
            f"echo 'ERROR: offline test attempted to invoke host {blocked_cmd}:' \"$*\" >&2\n"
            f"exit 99\n",
            encoding="utf-8",
        )
        stub.chmod(0o755)
    env = clean_base_env(guard_bin)
    env.update({
        "XDG_RUNTIME_DIR": str(tmp / "run/user"),
        "DROIDSPACES_GPU_POLICY_FILE": str(tmp / "etc/droidspaces/gpu.conf"),
        "DROIDSPACES_GPU_SELECTED_FILE": str(tmp / "var/lib/droidspaces-gpu/selected.conf"),
        "DROIDSPACES_GPU_MANIFEST_DIR": str(tmp / "usr/share/droidspaces/gpu"),
        "DROIDSPACES_GPU_RUNTIME_DIR": str(tmp / "run/droidspaces-gpu"),
        "DROIDSPACES_GPU_PREFIX_ROOT": str(tmp / "opt/droidspaces/gpu"),
        "DROIDSPACES_GPU_DEV_ROOT": str(tmp / "dev"),
        "DROIDSPACES_GPU_SYSFS_ROOT": str(tmp / "sys"),
        "DROIDSPACES_GPU_ARCH": "aarch64",
        "DROIDSPACES_GPU_INIT_BIN": str(GPU_INIT),
        "NO_COLOR": "1",
    })
    if ANLAND_GPU_PROFILE.is_file():
        env["ANLAND_GPU_PROFILE_SCRIPT"] = str(ANLAND_GPU_PROFILE)
    return env


def create_counting_probe(path: Path, count_log: Path, mode_file: Path) -> None:
    path.write_text(f"""#!/usr/bin/env bash
set -euo pipefail
printf 'driver=%s family=%s renderer=%s\\n' "${{DROIDSPACES_PROBE_DRIVER_ID:-}}" "${{DROIDSPACES_PROBE_GPU_FAMILY:-}}" "${{DROIDSPACES_PROBE_RENDERER:-}}" >> {str(count_log)!r}
mode="$(cat {str(mode_file)!r} 2>/dev/null || echo ok)"
case "$mode" in
    ok) exit 0 ;;
    fail) exit 1 ;;
    fail_alhkxsj_pass_lfdevs)
        if [[ "${{DROIDSPACES_PROBE_DRIVER_ID:-}}" == mali-alhkxsj ]]; then exit 1; fi
        exit 0
        ;;
    timeout_first)
        if [[ "${{DROIDSPACES_PROBE_DRIVER_ID:-}}" == mali-alhkxsj ]]; then sleep 3; fi
        exit 0
        ;;
    *) exit 1 ;;
esac
""", encoding="utf-8")
    path.chmod(0o755)


def run_cmd(cmd: list[str], env: dict[str, str], check: bool = True) -> subprocess.CompletedProcess[str]:
    try:
        return subprocess.run(cmd, env=env, text=True, capture_output=True, check=check)
    except subprocess.CalledProcessError as exc:
        if hasattr(exc, "add_note"):
            exc.add_note(f"stdout: {exc.stdout}\nstderr: {exc.stderr}")
        raise


def compile_mock_gl_vk_libs(lib_dir: Path, state_dir: Path) -> Path:
    """Compile host-native mock libvulkan.so.1, libEGL.so.1, and libGLESv2.so.2
    controlled dynamically via files in state_dir (for offline native probe testing).
    """
    lib_dir.mkdir(parents=True, exist_ok=True)
    state_dir.mkdir(parents=True, exist_ok=True)
    sd = str(state_dir)

    vk_c = lib_dir / "mock_vk.c"
    vk_c.write_text(f"""
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void read_tok(const char *name, char *buf, size_t n, const char *def) {{
    char path[1024];
    snprintf(path, sizeof(path), "{sd}/%s", name);
    FILE *f = fopen(path, "r");
    if (!f) {{ snprintf(buf, n, "%s", def); return; }}
    if (!fgets(buf, (int)n, f)) {{ fclose(f); snprintf(buf, n, "%s", def); return; }}
    fclose(f);
    size_t len = strlen(buf);
    while (len > 0 && (buf[len-1] == '\\n' || buf[len-1] == '\\r' || buf[len-1] == ' ')) buf[--len] = 0;
    if (!buf[0]) snprintf(buf, n, "%s", def);
}}

static void log_event(const char *msg) {{
    char path[1024];
    snprintf(path, sizeof(path), "{sd}/vk.log");
    FILE *f = fopen(path, "a");
    if (f) {{ fprintf(f, "%s\\n", msg); fclose(f); }}
}}

static int g_inst, g_phys, g_dev, g_q, g_cb;
static uint64_t g_pool = 1, g_fence = 1;

typedef struct {{
    uint32_t sType;
    void *pNext;
    uint32_t driverID;
    char driverName[256];
    char driverInfo[256];
    uint8_t conformanceVersion[4];
}} DriverProps;

typedef struct {{
    uint32_t sType;
    void *pNext;
    uint32_t apiVersion;
    uint32_t driverVersion;
    uint32_t vendorID;
    uint32_t deviceID;
    uint32_t deviceType;
    char deviceName[256];
    uint8_t uuid[16];
    uint8_t rest[700];
}} Props2;

void vkGetPhysicalDeviceProperties2(void *phys, Props2 *p2) {{
    (void)phys;
    char mode[128]; read_tok("vk_mode", mode, sizeof(mode), "mali_g720");
    memset(&p2->apiVersion, 0, 824);
    p2->apiVersion = (1u << 22) | (3u << 12);
    const char *dname = "Mali-G720", *drv = "panvk";
    uint32_t dtype = 1;
    if (strcmp(mode, "mali_g925") == 0) {{ dname = "Mali-G925"; drv = "panvk"; dtype = 1; }}
    else if (strcmp(mode, "adreno740") == 0) {{ dname = "Turnip Adreno (TM) 740"; drv = "turnip"; dtype = 1; }}
    else if (strcmp(mode, "cpu_only") == 0) {{ dname = "llvmpipe (LLVM 19.1.7, 256 bits)"; drv = "llvmpipe"; dtype = 4; }}
    p2->deviceType = dtype;
    strncpy(p2->deviceName, dname, 255);
    DriverProps *dp = (DriverProps *)p2->pNext;
    if (dp && dp->sType == 1000196000) {{
        strncpy(dp->driverName, drv, 255);
        strncpy(dp->driverInfo, drv, 255);
    }}
}}

void *vkGetInstanceProcAddr(void *inst, const char *name) {{
    (void)inst;
    if (name && strcmp(name, "vkGetPhysicalDeviceProperties2") == 0)
        return (void *)vkGetPhysicalDeviceProperties2;
    return NULL;
}}

int32_t vkCreateInstance(const void *ci, const void *alloc, void **out) {{
    (void)ci; (void)alloc;
    *out = &g_inst;
    return 0;
}}
void vkDestroyInstance(void *inst, const void *alloc) {{ (void)inst; (void)alloc; log_event("vkDestroyInstance"); }}

int32_t vkEnumeratePhysicalDevices(void *inst, uint32_t *count, void **arr) {{
    (void)inst;
    char mode[128]; read_tok("vk_mode", mode, sizeof(mode), "mali_g720");
    if (strcmp(mode, "zero_devs") == 0) {{ *count = 0; return 0; }}
    if (!arr) {{ *count = 1; return 0; }}
    if (*count >= 1) {{ arr[0] = &g_phys; *count = 1; }}
    return 0;
}}

void vkGetPhysicalDeviceProperties(void *phys, uint8_t *buf) {{
    (void)phys;
    char mode[128]; read_tok("vk_mode", mode, sizeof(mode), "mali_g720");
    memset(buf, 0, 824);
    uint32_t api_ver = (1u << 22) | (3u << 12);
    uint32_t dtype = 1;
    const char *dname = "Mali-G720";
    if (strcmp(mode, "mali_g925") == 0) {{ dname = "Mali-G925"; dtype = 1; }}
    else if (strcmp(mode, "adreno740") == 0) {{ dname = "Turnip Adreno (TM) 740"; dtype = 1; }}
    else if (strcmp(mode, "cpu_only") == 0) {{ dname = "llvmpipe (LLVM 19.1.7, 256 bits)"; dtype = 4; }}
    memcpy(buf + 0, &api_ver, 4);
    memcpy(buf + 16, &dtype, 4);
    strncpy((char *)(buf + 20), dname, 255);
}}

void vkGetPhysicalDeviceQueueFamilyProperties(void *phys, uint32_t *count, uint32_t *arr) {{
    (void)phys;
    if (!arr) {{ *count = 1; return; }}
    if (*count >= 1) {{
        arr[0] = 0x1; /* VK_QUEUE_GRAPHICS_BIT */
        arr[1] = 1;   /* queueCount */
        arr[2] = 0;
        arr[3] = 1; arr[4] = 1; arr[5] = 1;
        *count = 1;
    }}
}}

int32_t vkCreateDevice(void *phys, const void *ci, const void *alloc, void **out) {{
    (void)phys; (void)ci; (void)alloc;
    char fail[32]; read_tok("vk_fail_create_device", fail, sizeof(fail), "0");
    if (strcmp(fail, "1") == 0) {{ log_event("vkCreateDevice:FAIL"); return -3; }}
    *out = &g_dev;
    log_event("vkCreateDevice:OK");
    return 0;
}}
void vkDestroyDevice(void *d, const void *a) {{ (void)d; (void)a; log_event("vkDestroyDevice"); }}
void vkGetDeviceQueue(void *d, uint32_t qf, uint32_t qi, void **out) {{ (void)d; (void)qf; (void)qi; *out = &g_q; }}
int32_t vkCreateCommandPool(void *d, const void *ci, const void *a, uint64_t *out) {{ (void)d; (void)ci; (void)a; *out = g_pool; return 0; }}
void vkDestroyCommandPool(void *d, uint64_t p, const void *a) {{ (void)d; (void)p; (void)a; log_event("vkDestroyCommandPool"); }}
int32_t vkAllocateCommandBuffers(void *d, const void *ai, void **out) {{ (void)d; (void)ai; *out = &g_cb; return 0; }}
void vkFreeCommandBuffers(void *d, uint64_t p, uint32_t c, void **arr) {{ (void)d; (void)p; (void)c; (void)arr; log_event("vkFreeCommandBuffers"); }}
int32_t vkBeginCommandBuffer(void *cb, const void *bi) {{ (void)cb; (void)bi; return 0; }}
int32_t vkEndCommandBuffer(void *cb) {{ (void)cb; return 0; }}
int32_t vkCreateFence(void *d, const void *ci, const void *a, uint64_t *out) {{ (void)d; (void)ci; (void)a; *out = g_fence; return 0; }}
void vkDestroyFence(void *d, uint64_t f, const void *a) {{ (void)d; (void)f; (void)a; log_event("vkDestroyFence"); }}

int32_t vkQueueSubmit(void *q, uint32_t sc, const void *si, uint64_t f) {{
    (void)q; (void)sc; (void)si; (void)f;
    char fail[32]; read_tok("vk_fail_submit", fail, sizeof(fail), "0");
    if (strcmp(fail, "1") == 0) {{ log_event("vkQueueSubmit:FAIL"); return -4; }}
    log_event("vkQueueSubmit:OK");
    return 0;
}}
int32_t vkWaitForFences(void *d, uint32_t fc, const uint64_t *f, uint32_t wa, uint64_t to) {{
    (void)d; (void)fc; (void)f; (void)wa; (void)to;
    char fail[64]; read_tok("vk_fail_wait", fail, sizeof(fail), "0");
    char mode[128]; read_tok("vk_mode", mode, sizeof(mode), "mali_g720");
    if (strcmp(fail, "1") == 0) {{ log_event("vkWaitForFences:FAIL"); return -4; }}
    if (strcmp(fail, "timeout_quiesce") == 0 || strcmp(fail, "timeout_stuck") == 0 ||
        strcmp(mode, "fence_timeout_quiesce") == 0 || strcmp(mode, "fence_timeout_stuck") == 0) {{
        log_event("vkWaitForFences:TIMEOUT");
        return 2; /* VK_TIMEOUT */
    }}
    log_event("vkWaitForFences:OK");
    return 0;
}}
int32_t vkDeviceWaitIdle(void *d) {{
    (void)d;
    char fail[64]; read_tok("vk_fail_wait", fail, sizeof(fail), "0");
    char mode[128]; read_tok("vk_mode", mode, sizeof(mode), "mali_g720");
    if (strcmp(fail, "timeout_stuck") == 0 || strcmp(mode, "fence_timeout_stuck") == 0) {{
        log_event("vkDeviceWaitIdle:TIMEOUT");
        return 2; /* VK_TIMEOUT */
    }}
    log_event("vkDeviceWaitIdle:OK");
    return 0;
}}
int32_t vkQueueWaitIdle(void *q) {{
    (void)q;
    char fail[64]; read_tok("vk_fail_wait", fail, sizeof(fail), "0");
    char mode[128]; read_tok("vk_mode", mode, sizeof(mode), "mali_g720");
    if (strcmp(fail, "timeout_stuck") == 0 || strcmp(mode, "fence_timeout_stuck") == 0) {{
        log_event("vkQueueWaitIdle:TIMEOUT");
        return 2; /* VK_TIMEOUT */
    }}
    log_event("vkQueueWaitIdle:OK");
    return 0;
}}
""")

    egl_c = lib_dir / "mock_egl.c"
    egl_c.write_text(f"""
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void read_tok(const char *name, char *buf, size_t n, const char *def) {{
    char path[1024];
    snprintf(path, sizeof(path), "{sd}/%s", name);
    FILE *f = fopen(path, "r");
    if (!f) {{ snprintf(buf, n, "%s", def); return; }}
    if (!fgets(buf, (int)n, f)) {{ fclose(f); snprintf(buf, n, "%s", def); return; }}
    fclose(f);
    size_t len = strlen(buf);
    while (len > 0 && (buf[len-1] == '\\n' || buf[len-1] == '\\r' || buf[len-1] == ' ')) buf[--len] = 0;
    if (!buf[0]) snprintf(buf, n, "%s", def);
}}

static void write_tok(const char *name, const char *val) {{
    char path[1024];
    snprintf(path, sizeof(path), "{sd}/%s", name);
    FILE *f = fopen(path, "w");
    if (f) {{ fputs(val, f); fclose(f); }}
}}

static int g_dpy_sl, g_dpy_dev0, g_dpy_dev1, g_dpy_def;
static int g_dev0, g_dev1, g_cfg, g_ctx, g_surf;

static uint32_t eglQueryDevicesEXT_impl(int32_t max_d, void **devs, int32_t *num) {{
    char mode[128]; read_tok("egl_mode", mode, sizeof(mode), "zink_mali");
    if (strcmp(mode, "headless_multi_device") == 0) {{
        *num = 2;
        if (devs && max_d >= 2) {{ devs[0] = &g_dev0; devs[1] = &g_dev1; }}
        return 1;
    }}
    *num = 0;
    return 1;
}}

static const char *eglQueryDeviceStringEXT_impl(void *dev, int32_t name) {{
    if (name != 0x3055) return "";
    if (dev == &g_dev0) return "EGL_MESA_device_software";
    if (dev == &g_dev1) return "EGL_EXT_device_drm";
    return "";
}}

void *eglGetPlatformDisplay(uint32_t plat, void *nat, const intptr_t *att) {{
    (void)att;
    if (plat == 0x31DD) return &g_dpy_sl;
    if (plat == 0x313F) {{
        if (nat == &g_dev0) return &g_dpy_dev0;
        if (nat == &g_dev1) return &g_dpy_dev1;
    }}
    return NULL;
}}

static void *eglGetPlatformDisplayEXT_impl(uint32_t plat, void *nat, const int32_t *att) {{
    (void)att;
    return eglGetPlatformDisplay(plat, nat, NULL);
}}

void *eglGetProcAddress(const char *proc) {{
    if (!proc) return NULL;
    if (strcmp(proc, "eglQueryDevicesEXT") == 0) return (void *)eglQueryDevicesEXT_impl;
    if (strcmp(proc, "eglQueryDeviceStringEXT") == 0) return (void *)eglQueryDeviceStringEXT_impl;
    if (strcmp(proc, "eglGetPlatformDisplayEXT") == 0) return (void *)eglGetPlatformDisplayEXT_impl;
    return NULL;
}}

void *eglGetDisplay(void *nat) {{ (void)nat; return &g_dpy_def; }}

uint32_t eglInitialize(void *dpy, int32_t *maj, int32_t *min) {{
    char mode[128]; read_tok("egl_mode", mode, sizeof(mode), "zink_mali");
    if (strcmp(mode, "fail") == 0) return 0;
    if (strcmp(mode, "headless_multi_device") == 0) {{
        if (dpy == &g_dpy_sl || dpy == &g_dpy_def) return 0;
    }}
    if (maj) *maj = 1;
    if (min) *min = 5;
    return 1;
}}
uint32_t eglTerminate(void *dpy) {{ (void)dpy; return 1; }}
uint32_t eglBindAPI(uint32_t api) {{ (void)api; return 1; }}
const char *eglQueryString(void *dpy, int32_t name) {{
    (void)dpy;
    if (name == 0x3055) return "EGL_KHR_surfaceless_context";
    return "Mesa Project";
}}
uint32_t eglChooseConfig(void *d, const int32_t *a, void **c, int32_t cs, int32_t *nc) {{
    (void)d; (void)a;
    if (cs >= 1 && c) c[0] = &g_cfg;
    if (nc) *nc = 1;
    return 1;
}}
void *eglCreateContext(void *d, void *c, void *s, const int32_t *a) {{ (void)d; (void)c; (void)s; (void)a; return &g_ctx; }}
uint32_t eglDestroyContext(void *d, void *c) {{ (void)d; (void)c; return 1; }}
void *eglCreatePbufferSurface(void *d, void *c, const int32_t *a) {{ (void)d; (void)c; (void)a; return &g_surf; }}
uint32_t eglDestroySurface(void *d, void *s) {{ (void)d; (void)s; return 1; }}
uint32_t eglMakeCurrent(void *dpy, void *ds, void *rs, void *ctx) {{
    (void)ds; (void)rs;
    if (!ctx) return 1;
    char mode[128]; read_tok("egl_mode", mode, sizeof(mode), "zink_mali");
    if (strcmp(mode, "headless_multi_device") == 0) {{
        if (dpy == &g_dpy_dev0) write_tok("active_renderer", "llvmpipe (LLVM 19.1.7, 256 bits)");
        else if (dpy == &g_dpy_dev1) write_tok("active_renderer", "zink Vulkan 1.3(Mali-G925 (PANVK))");
        else write_tok("active_renderer", "");
    }} else if (strcmp(mode, "sw_only") == 0 || strcmp(mode, "llvmpipe") == 0) {{
        write_tok("active_renderer", "llvmpipe (LLVM 19.1.7, 256 bits)");
    }} else if (strcmp(mode, "softpipe") == 0) {{
        write_tok("active_renderer", "softpipe");
    }} else if (strcmp(mode, "vendor_only") == 0) {{
        write_tok("active_renderer", "");
    }} else if (strcmp(mode, "zink_llvmpipe") == 0) {{
        write_tok("active_renderer", "zink Vulkan 1.3(llvmpipe (LLVM 19.1.7))");
    }} else if (strcmp(mode, "fd740") == 0) {{
        write_tok("active_renderer", "FD740");
    }} else if (strcmp(mode, "zink_adreno") == 0) {{
        write_tok("active_renderer", "zink Vulkan 1.3(Turnip Adreno (TM) 740)");
    }} else if (strcmp(mode, "zink_mali") == 0) {{
        write_tok("active_renderer", "zink Vulkan 1.3(Mali-G720 (PANVK))");
    }} else if (strcmp(mode, "panfrost_mali") == 0) {{
        write_tok("active_renderer", "Mali-G720 (PANFROST)");
    }} else {{
        write_tok("active_renderer", mode);
    }}
    return 1;
}}
""")

    gles_c = lib_dir / "mock_gles.c"
    gles_c.write_text(f"""
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void read_tok(const char *name, char *buf, size_t n, const char *def) {{
    char path[1024];
    snprintf(path, sizeof(path), "{sd}/%s", name);
    FILE *f = fopen(path, "r");
    if (!f) {{ snprintf(buf, n, "%s", def); return; }}
    if (!fgets(buf, (int)n, f)) {{ fclose(f); snprintf(buf, n, "%s", def); return; }}
    fclose(f);
    size_t len = strlen(buf);
    while (len > 0 && (buf[len-1] == '\\n' || buf[len-1] == '\\r' || buf[len-1] == ' ')) buf[--len] = 0;
    if (!buf[0]) snprintf(buf, n, "%s", def);
}}

static char g_rend[256];
static float g_cr = 0, g_cg = 0, g_cb = 0, g_ca = 0;

const unsigned char *glGetString(uint32_t name) {{
    if (name == 0x1F00) return (const unsigned char *)"ARM";
    if (name == 0x1F01) {{
        read_tok("active_renderer", g_rend, sizeof(g_rend), "");
        if (strcmp(g_rend, "EMPTY") == 0) return (const unsigned char *)"";
        return (const unsigned char *)g_rend;
    }}
    return (const unsigned char *)"";
}}

uint32_t glGetError(void) {{
    char mode[64]; read_tok("gl_mode", mode, sizeof(mode), "ok");
    if (strcmp(mode, "err") == 0) return 0x0502;
    return 0;
}}

void glGenFramebuffers(int32_t n, uint32_t *ids) {{ if (n > 0 && ids) ids[0] = 1; }}
void glDeleteFramebuffers(int32_t n, const uint32_t *ids) {{ (void)n; (void)ids; }}
void glBindFramebuffer(uint32_t t, uint32_t f) {{ (void)t; (void)f; }}
void glGenTextures(int32_t n, uint32_t *ids) {{ if (n > 0 && ids) ids[0] = 1; }}
void glDeleteTextures(int32_t n, const uint32_t *ids) {{ (void)n; (void)ids; }}
void glBindTexture(uint32_t t, uint32_t x) {{ (void)t; (void)x; }}
void glTexImage2D(uint32_t t, int32_t l, int32_t ifmt, int32_t w, int32_t h, int32_t b, uint32_t f, uint32_t ty, const void *p) {{
    (void)t; (void)l; (void)ifmt; (void)w; (void)h; (void)b; (void)f; (void)ty; (void)p;
}}
void glFramebufferTexture2D(uint32_t t, uint32_t a, uint32_t tt, uint32_t x, int32_t l) {{
    (void)t; (void)a; (void)tt; (void)x; (void)l;
}}
uint32_t glCheckFramebufferStatus(uint32_t t) {{ (void)t; return 0x8CD5; }}
void glViewport(int32_t x, int32_t y, int32_t w, int32_t h) {{ (void)x; (void)y; (void)w; (void)h; }}
void glClearColor(float r, float g, float b, float a) {{ g_cr = r; g_cg = g; g_cb = b; g_ca = a; }}
void glClear(uint32_t mask) {{ (void)mask; }}
void glFinish(void) {{}}

static uint8_t to_u8(float v) {{
    if (v <= 0.0f) return 0;
    if (v >= 1.0f) return 255;
    return (uint8_t)lrintf(v * 255.0f);
}}

void glReadPixels(int32_t x, int32_t y, int32_t w, int32_t h, uint32_t fmt, uint32_t ty, uint8_t *px) {{
    (void)x; (void)y; (void)w; (void)h; (void)fmt; (void)ty;
    char mode[64]; read_tok("gl_mode", mode, sizeof(mode), "ok");
    if (strcmp(mode, "zero") == 0) {{
        px[0] = 0; px[1] = 0; px[2] = 0; px[3] = 0;
    }} else if (strcmp(mode, "static_pass1") == 0) {{
        px[0] = 51; px[1] = 153; px[2] = 204; px[3] = 255;
    }} else {{
        px[0] = to_u8(g_cr);
        px[1] = to_u8(g_cg);
        px[2] = to_u8(g_cb);
        px[3] = to_u8(g_ca);
    }}
}}
""")

    cc = shutil.which("cc") or shutil.which("gcc")
    assert cc, "host C compiler (cc/gcc) required to build mock GL/VK libraries"
    cc_env = clean_base_env()
    subprocess.run([cc, "-shared", "-fPIC", "-Wl,-soname,libvulkan.so.1", "-o", str(lib_dir / "libvulkan.so.1"), str(vk_c)], env=cc_env, check=True)
    subprocess.run([cc, "-shared", "-fPIC", "-Wl,-soname,libEGL.so.1", "-o", str(lib_dir / "libEGL.so.1"), str(egl_c)], env=cc_env, check=True)
    subprocess.run([cc, "-shared", "-fPIC", "-Wl,-soname,libGLESv2.so.2", "-lm", "-o", str(lib_dir / "libGLESv2.so.2"), str(gles_c)], env=cc_env, check=True)
    return lib_dir


def make_lfdevs_tarball(dest: Path) -> None:
    icd = {"file_format_version": "1.0.0", "ICD": {"library_path": "libvulkan_panfrost.so", "api_version": "1.3.274"}}
    make_tar_gz(dest, {
        "usr/lib/aarch64-linux-gnu/libvulkan_panfrost.so": ELF_AARCH64_VK,
        "usr/lib/aarch64-linux-gnu/libEGL_mesa.so.0": ELF_AARCH64_NOVK,
        "usr/lib/aarch64-linux-gnu/dri/zink_dri.so": ELF_AARCH64_NOVK,
        "usr/share/vulkan/icd.d/panfrost_icd.aarch64.json": json.dumps(icd).encode("utf-8"),
        "usr/share/glvnd/egl_vendor.d/50_mesa.json": b'{"file_format_version":"1.0.0","ICD":{"library_path":"libEGL_mesa.so.0"}}\n',
    })


def make_alhkxsj_debs(vk_deb: Path, gl_deb: Path, version: str = "20261218-2", arch: str = "arm64", vk_elf: bytes = ELF_AARCH64_VK) -> None:
    icd = {"file_format_version": "1.0.0", "ICD": {"library_path": "/usr/lib/aarch64-linux-gnu/libvulkan_panfrost_kbase.so", "api_version": "1.3.290"}}
    make_deb(vk_deb, "panvk-vulkan", version, arch, {
        "usr/lib/aarch64-linux-gnu/libvulkan_panfrost_kbase.so": vk_elf,
        "usr/share/vulkan/icd.d/panfrost_kbase_icd.aarch64.json": json.dumps(icd).encode("utf-8"),
    })
    make_deb(gl_deb, "panfrost-zink-gl", version, arch, {
        "usr/lib/aarch64-linux-gnu/libEGL_mesa.so.0": ELF_AARCH64_NOVK,
        "usr/lib/aarch64-linux-gnu/dri/zink_dri.so": ELF_AARCH64_NOVK,
        "usr/lib/aarch64-linux-gnu/dri/panfrost_dri.so": ELF_AARCH64_NOVK,
        "usr/lib/aarch64-linux-gnu/gbm/dri_gbm.so": ELF_AARCH64_NOVK,
        "usr/share/glvnd/egl_vendor.d/50_mesa.json": b'{"file_format_version":"1.0.0","ICD":{"library_path":"libEGL_mesa.so.0"}}\n',
    })


def parse_kv(text: str) -> dict[str, str]:
    out: dict[str, str] = {}
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        out[k] = v
    return out


def test_t1_to_t5() -> None:
    with tempfile.TemporaryDirectory(prefix="ds-gpu-test-") as td:
        tmp = Path(td)
        env = build_fixture_env(tmp)
        probe_bin = tmp / "bin/mock-probe"
        probe_log = tmp / "probe-calls.log"
        probe_mode = tmp / "probe-mode"
        create_counting_probe(probe_bin, probe_log, probe_mode)
        env["DROIDSPACES_GPU_PROBE_BIN"] = str(probe_bin)

        # Mock /dev/mali0 + /dev/dma_heap/system
        (tmp / "dev/mali0").write_text("")
        (tmp / "dev/dma_heap/system").write_text("")

        # T5a: Isolated installs (mali-lfdevs tar.gz + mali-alhkxsj dual .deb)
        lf_tar = tmp / "lfdevs.tar.gz"
        make_lfdevs_tarball(lf_tar)
        run_cmd([
            "bash", str(INSTALL_MESA),
            "--install-mali", "mali-lfdevs",
            "--archive", str(lf_tar),
            "--driver-version", "pr153-c14ada1e",
            "--source-repo", "https://github.com/lfdevs/mesa-for-android-container",
            "--source-ref", "c14ada1e1732b174ca6ad4394f1572b7da081626",
            "--distro", "debian13", "--arch", "arm64", "--allow-unverified-elf",
        ], env)

        vk_deb = tmp / "panvk-vulkan-debian13-arm64.deb"
        gl_deb = tmp / "panfrost-zink-gl-debian13-arm64.deb"
        make_alhkxsj_debs(vk_deb, gl_deb, version="20261218-2")
        run_cmd([
            "bash", str(INSTALL_MESA),
            "--install-mali", "mali-alhkxsj",
            "--debs", str(vk_deb), str(gl_deb),
            "--driver-version", "20261218-2",
            "--source-repo", "https://github.com/Alhkxsj/mesa",
            "--source-ref", "kbase-20261208",
            "--distro", "debian13", "--arch", "arm64", "--allow-unverified-elf",
        ], env)

        # Verify --help exposes required flags for Phase C Dockerfile check
        help_out = run_cmd(["bash", str(INSTALL_MESA), "--help"], env).stdout
        for flag in ("--install-mali", "--register-adreno-manifest", "--register-software-manifest"):
            assert flag in help_out, f"Missing {flag} in install-mesa --help"

        # Verify ICD JSON library_path rewritten into isolated prefix
        al_manifest = parse_kv((tmp / "usr/share/droidspaces/gpu/mali-alhkxsj.manifest").read_text())
        assert al_manifest["PREFIX"] == str(tmp / "opt/droidspaces/gpu/mali-alhkxsj/20261218-2")
        assert al_manifest["STATUS"] == "unverified"
        icd_data = json.loads(Path(al_manifest["ICD_PATH"]).read_text())
        assert icd_data["ICD"]["library_path"].startswith(al_manifest["PREFIX"] + "/")
        assert Path(icd_data["ICD"]["library_path"]).is_file()
        assert not Path(env["DROIDSPACES_GPU_SELECTED_FILE"]).exists(), "Installing drivers must not trigger detection"

        # T5b: Wrong-arch (.deb amd64 and ELF x86_64) rejected with full rollback!
        bad_vk_deb = tmp / "bad-amd64.deb"
        make_alhkxsj_debs(bad_vk_deb, gl_deb, version="20261299-1", arch="amd64")
        res = run_cmd([
            "bash", str(INSTALL_MESA),
            "--install-mali", "mali-alhkxsj",
            "--debs", str(bad_vk_deb), str(gl_deb),
            "--driver-version", "20261299-1", "--allow-unverified-elf",
        ], env, check=False)
        assert res.returncode != 0, "amd64 deb must be rejected"
        assert parse_kv((tmp / "usr/share/droidspaces/gpu/mali-alhkxsj.manifest").read_text())["DRIVER_VERSION"] == "20261218-2"
        assert not (tmp / "opt/droidspaces/gpu/mali-alhkxsj/20261299-1").exists()

        bad_elf_deb = tmp / "bad-elf-x86.deb"
        make_alhkxsj_debs(bad_elf_deb, gl_deb, version="20261299-2", arch="arm64", vk_elf=ELF_X86_64_VK)
        res = run_cmd([
            "bash", str(INSTALL_MESA),
            "--install-mali", "mali-alhkxsj",
            "--debs", str(bad_elf_deb), str(gl_deb),
            "--driver-version", "20261299-2", "--allow-unverified-elf",
        ], env, check=False)
        assert res.returncode != 0, "x86_64 ELF inside arm64 deb must be rejected even with --allow-unverified-elf"
        assert parse_kv((tmp / "usr/share/droidspaces/gpu/mali-alhkxsj.manifest").read_text())["DRIVER_VERSION"] == "20261218-2"

        # Reject ELF64 AArch64 missing vk_icdGetInstanceProcAddr with full rollback
        novk_deb = tmp / "novk.deb"
        make_alhkxsj_debs(novk_deb, gl_deb, version="20261299-3", arch="arm64", vk_elf=ELF_AARCH64_NOVK)
        res = run_cmd([
            "bash", str(INSTALL_MESA),
            "--install-mali", "mali-alhkxsj",
            "--debs", str(novk_deb), str(gl_deb),
            "--driver-version", "20261299-3", "--allow-unverified-elf",
        ], env, check=False)
        assert res.returncode != 0, "ICD missing vk_icdGetInstanceProcAddr must be rejected"
        assert parse_kv((tmp / "usr/share/droidspaces/gpu/mali-alhkxsj.manifest").read_text())["DRIVER_VERSION"] == "20261218-2"

        # T1: Fresh first boot with CSF G925 hint -> 1 init round, 1 candidate probe, atomic selected.conf
        probe_mode.write_text("ok")
        env_t1 = {**env, "DROIDSPACES_GPU_MODEL_HINT": "Immortalis-G925"}
        run_cmd(["bash", str(GPU_INIT)], env_t1)
        calls = probe_log.read_text().splitlines()
        assert len(calls) == 1 and "driver=mali-alhkxsj" in calls[0], f"Unexpected T1 calls: {calls}"
        selected_path = Path(env["DROIDSPACES_GPU_SELECTED_FILE"])
        sel = parse_kv(selected_path.read_text())
        expected_sha = hashlib.sha256(
            (tmp / "usr/share/droidspaces/gpu/mali-alhkxsj.manifest").read_bytes()
        ).hexdigest()
        assert sel == {
            "SCHEMA": "1",
            "MODE": "auto",
            "GPU_FAMILY": "mali-kbase",
            "PROVIDER": "mali-alhkxsj",
            "RENDERER": "zink",
            "DRIVER_VERSION": "20261218-2",
            "DRM_RENDER_NODE": "none",
            "MALI_DEVICE": "/dev/mali0",
            "MANIFEST_SHA256": expected_sha,
        }, sel

        # T1b: Also works when /etc/droidspaces/gpu.conf MODE=auto already exists
        selected_path.unlink()
        (tmp / "run/droidspaces-gpu/attempts").unlink(missing_ok=True)
        Path(env["DROIDSPACES_GPU_POLICY_FILE"]).write_text("SCHEMA=1\nMODE=auto\n")
        probe_log.write_text("")
        run_cmd(["bash", str(GPU_INIT)], env_t1)
        assert len(probe_log.read_text().splitlines()) == 1

        # T2: 3 consecutive session launches + simulated container restart -> probe count stays 1!
        # Replace probe stub with always-fail stub to prove zero probes happen!
        mtime_before = selected_path.stat().st_mtime_ns
        content_before = selected_path.read_text()
        probe_mode.write_text("fail")
        for i in range(3):
            # Pollute caller env with stale KGSL vars and verify session wrapper cleans them!
            dirty_env = {
                **env,
                "MESA_LOADER_DRIVER_OVERRIDE": "kgsl",
                "GALLIUM_DRIVER": "kgsl",
                "FD_FORCE_KGSL": "1",
                "ANLAND_DRM_DEVICE": "/dev/dri/renderD128",
                "ANLAND_SKIP_IMPLICIT_SYNC_WAIT": "1",
            }
            out = run_cmd(["bash", str(GPU_SESSION), "--no-drm-capable", "--print-env"], dirty_env).stdout
            assert "export MESA_LOADER_DRIVER_OVERRIDE=zink" in out, out
            assert "export PANVK_KBASE_DEVICE=/dev/mali0" in out, out
            assert "export ANLAND_NO_DRM_DEVICE=1" in out, out
            assert "export ANLAND_SKIP_IMPLICIT_SYNC_WAIT=0" in out, out
            assert "unset FD_FORCE_KGSL" in out or "FD_FORCE_KGSL=1" not in out, out
            assert "mali-alhkxsj" in out and "mali-lfdevs" not in out, out

            # Real exec command check
            exec_out = run_cmd([
                "bash", str(GPU_SESSION), "--no-drm-capable", "--",
                "bash", "-c", 'printf "%s|%s|%s|%s\n" "${MESA_LOADER_DRIVER_OVERRIDE:-}" "${LD_LIBRARY_PATH:-}" "${FD_FORCE_KGSL:-unset}" "${VK_DRIVER_FILES:-}"',
            ], dirty_env).stdout.strip()
            parts = exec_out.split("|")
            assert parts[0] == "zink", exec_out
            assert "mali-alhkxsj" in parts[1] and "mali-lfdevs" not in parts[1], exec_out
            assert parts[2] == "unset", exec_out
            assert "panfrost_kbase_icd" in parts[3], exec_out

        # Xwayland belongs to a separate package and may be downgraded independently.
        marker = tmp / "xwayland-surfaceless"
        marker.write_text("1\n")
        xenv = {**dirty_env, "ANLAND_XWAYLAND_SURFACELESS_MARKER": str(marker),
                "XWAYLAND_FORCE_SURFACELESS": "1", "XWAYLAND_SURFACELESS_DEVICE": "/dev/mali9"}
        for capable, helper, enabled in [(True, ANLAND_GPU_PROFILE, True), (False, ANLAND_GPU_PROFILE, False),
                                         (True, tmp / "missing-profile", False)]:
            args = ["bash", str(GPU_SESSION)] + (["--no-drm-capable"] if capable else [])
            result = run_cmd(args + ["--print-env"], {**xenv, "ANLAND_GPU_PROFILE_SCRIPT": str(helper)}).stdout
            if enabled and helper.is_file():
                assert "export XWAYLAND_FORCE_SURFACELESS=1" in result, result
                assert "export XWAYLAND_SURFACELESS_DEVICE=/dev/mali0" in result, result
            else:
                assert "unset XWAYLAND_FORCE_SURFACELESS" in result and "unset XWAYLAND_SURFACELESS_DEVICE" in result, result
        marker.unlink()
        result = run_cmd(["bash", str(GPU_SESSION), "--no-drm-capable", "--print-env"], xenv).stdout
        assert "unset XWAYLAND_FORCE_SURFACELESS" in result and "unset XWAYLAND_SURFACELESS_DEVICE" in result, result

        # Simulated container restart: runtime attempts cleared, gpu-init invoked again
        (tmp / "run/droidspaces-gpu/attempts").unlink(missing_ok=True)
        run_cmd(["bash", str(GPU_INIT)], env_t1)
        assert len(probe_log.read_text().splitlines()) == 1, "T2 violated: probe ran on restart!"
        assert selected_path.read_text() == content_before
        assert selected_path.stat().st_mtime_ns == mtime_before

        # T5c: Updating unselected driver (mali-lfdevs) triggers 0 probes & keeps selected.conf untouched
        make_lfdevs_tarball(lf_tar)
        run_cmd([
            "bash", str(INSTALL_MESA),
            "--install-mali", "mali-lfdevs",
            "--archive", str(lf_tar),
            "--driver-version", "pr153-v2",
            "--allow-unverified-elf",
        ], env)
        assert len(probe_log.read_text().splitlines()) == 1
        assert selected_path.read_text() == content_before
        assert selected_path.stat().st_mtime_ns == mtime_before

        # T3: First candidate times out -> second candidate succeeds
        selected_path.unlink()
        (tmp / "run/droidspaces-gpu/attempts").unlink(missing_ok=True)
        probe_log.write_text("")
        probe_mode.write_text("timeout_first")
        env_t3 = {**env_t1, "DROIDSPACES_GPU_CANDIDATE_TIMEOUT": "1", "DROIDSPACES_GPU_GLOBAL_TIMEOUT": "10"}
        run_cmd(["bash", str(GPU_INIT)], env_t3)
        calls_t3 = probe_log.read_text().splitlines()
        assert len(calls_t3) == 2 and "mali-alhkxsj" in calls_t3[0] and "mali-lfdevs" in calls_t3[1], calls_t3
        assert parse_kv(selected_path.read_text())["PROVIDER"] == "mali-lfdevs"

        # T3b: All candidates fail -> bounded retries, no false success, no software caching, TUI recovery works
        selected_path.unlink()
        (tmp / "run/droidspaces-gpu/attempts").unlink(missing_ok=True)
        probe_log.write_text("")
        probe_mode.write_text("fail")
        r1 = run_cmd(["bash", str(GPU_INIT)], env_t1, check=False)
        r2 = run_cmd(["bash", str(GPU_INIT)], env_t1, check=False)
        r3 = run_cmd(["bash", str(GPU_INIT)], env_t1, check=False)
        assert r1.returncode != 0 and r2.returncode != 0 and r3.returncode != 0
        assert not selected_path.exists(), "Failed detection must not cache software mode"
        # Max attempts = 2 -> 3rd attempt must not run any extra probes!
        assert len(probe_log.read_text().splitlines()) == 4, probe_log.read_text()
        assert "droidspaces-gpu" in r3.stderr

        # Recover via TUI (--redetect after probe recovers)
        probe_mode.write_text("ok")
        probe_log.write_text("")
        run_cmd(["bash", str(GPU_CLI), "--redetect"], env_t1)
        assert parse_kv(selected_path.read_text())["PROVIDER"] == "mali-alhkxsj"
        assert len(probe_log.read_text().splitlines()) == 1

        # T4: Manual lock overrides auto and is never overwritten by gpu-init; --redetect failure preserves previous
        run_cmd(["bash", str(GPU_CLI), "--set-profile", "mali-lfdevs", "zink"], env)
        assert parse_kv(Path(env["DROIDSPACES_GPU_POLICY_FILE"]).read_text())["MODE"] == "manual"
        assert parse_kv(selected_path.read_text())["PROVIDER"] == "mali-lfdevs"
        probe_log.write_text("")
        run_cmd(["bash", str(GPU_INIT)], env_t1)
        assert parse_kv(selected_path.read_text())["PROVIDER"] == "mali-lfdevs"
        assert len(probe_log.read_text().splitlines()) == 0

        # --redetect fails -> restores previous manual lock!
        probe_mode.write_text("fail")
        redetect_fail = run_cmd(["bash", str(GPU_CLI), "--redetect"], env_t1, check=False)
        assert redetect_fail.returncode != 0
        assert parse_kv(Path(env["DROIDSPACES_GPU_POLICY_FILE"]).read_text())["MODE"] == "manual"
        assert parse_kv(selected_path.read_text())["PROVIDER"] == "mali-lfdevs"

        # --restore-previous works
        probe_mode.write_text("ok")
        run_cmd(["bash", str(GPU_CLI), "--set-profile", "mali-alhkxsj", "panfrost"], env)
        assert parse_kv(selected_path.read_text())["RENDERER"] == "panfrost"
        run_cmd(["bash", str(GPU_CLI), "--restore-previous"], env)
        assert parse_kv(selected_path.read_text())["PROVIDER"] == "mali-lfdevs"

        # Read-only status/diagnose do NOT trigger probes!
        probe_log.write_text("")
        st_out = run_cmd(["bash", str(GPU_CLI), "--profile-status"], env).stdout
        diag_out = run_cmd(["bash", str(GPU_CLI), "--diagnose"], env).stdout
        assert "unverified" in st_out and "mali-lfdevs" in st_out and "mali0" in diag_out
        assert probe_log.read_text() == "", "--profile-status/--diagnose must NEVER probe GPU"

        # Corrupt policy / selected.conf fail closed (never fall back to KGSL)
        saved_policy = Path(env["DROIDSPACES_GPU_POLICY_FILE"]).read_text()
        Path(env["DROIDSPACES_GPU_POLICY_FILE"]).write_text("SCHEMA=1\nMODE=$(id)\n")
        bad_init = run_cmd(["bash", str(GPU_INIT)], env, check=False)
        bad_sess = run_cmd(["bash", str(GPU_SESSION), "--print-env"], env, check=False)
        assert bad_init.returncode != 0 and bad_sess.returncode != 0
        assert "kgsl" not in bad_sess.stdout.lower()
        Path(env["DROIDSPACES_GPU_POLICY_FILE"]).write_text(saved_policy)

        saved_sel = selected_path.read_text()
        selected_path.write_text("SCHEMA=1\nEVIL_KEY=1\nPROVIDER=../bad\n")
        bad_sess2 = run_cmd(["bash", str(GPU_SESSION), "--print-env"], env, check=False)
        assert bad_sess2.returncode != 0
        assert "kgsl" not in bad_sess2.stdout.lower()
        selected_path.write_text(saved_sel)

        # Concurrent lock safety: two parallel --set-profile calls leave valid state with zero corruption
        p1 = subprocess.Popen(["bash", str(GPU_CLI), "--set-profile", "mali-lfdevs", "zink"], env=env)
        p2 = subprocess.Popen(["bash", str(GPU_CLI), "--set-profile", "mali-alhkxsj", "zink"], env=env)
        assert p1.wait() == 0 and p2.wait() == 0
        final_sel = parse_kv(selected_path.read_text())
        assert final_sel["PROVIDER"] in ("mali-lfdevs", "mali-alhkxsj")

        # Adreno + JM hint ordering check
        selected_path.unlink()
        Path(env["DROIDSPACES_GPU_POLICY_FILE"]).unlink()
        (tmp / "run/droidspaces-gpu/attempts").unlink(missing_ok=True)
        probe_log.write_text("")
        run_cmd(["bash", str(GPU_INIT)], {**env, "DROIDSPACES_GPU_MODEL_HINT": "Mali-G57"})
        assert "driver=mali-lfdevs" in probe_log.read_text().splitlines()[0]

        # Test uninstall-mali and register manifests
        run_cmd(["bash", str(INSTALL_MESA), "--uninstall-mali", "mali-alhkxsj"], env)
        assert not (tmp / "usr/share/droidspaces/gpu/mali-alhkxsj.manifest").exists()
        assert not (tmp / "opt/droidspaces/gpu/mali-alhkxsj").exists()
        run_cmd(["bash", str(INSTALL_MESA), "--register-adreno-manifest"], env)
        run_cmd(["bash", str(INSTALL_MESA), "--register-software-manifest"], env)
        assert parse_kv((tmp / "usr/share/droidspaces/gpu/adreno.manifest").read_text())["GPU_FAMILY"] == "adreno-kgsl"
        assert parse_kv((tmp / "usr/share/droidspaces/gpu/software.manifest").read_text())["GPU_FAMILY"] == "software"

        # Legacy passthrough when neither policy nor selected.conf exists
        selected_path.unlink(missing_ok=True)
        Path(env["DROIDSPACES_GPU_POLICY_FILE"]).unlink(missing_ok=True)
        legacy_out = run_cmd(["bash", str(GPU_SESSION), "--", "echo", "legacy-ok"], env).stdout.strip()
        assert legacy_out == "legacy-ok"

        # card0 without renderD* must NEVER be treated as a DRM render node
        (tmp / "dev/mali0").unlink()
        (tmp / "dev/dri/card0").write_text("")
        (tmp / "run/droidspaces-gpu/attempts").unlink(missing_ok=True)
        drm_mf = tmp / "usr/share/droidspaces/gpu/drm.manifest"
        drm_mf.write_text(
            "SCHEMA=1\nDRIVER_ID=drm\nGPU_FAMILY=drm\nPROVIDER=drm\n"
            "DRIVER_VERSION=system\nARCH=arm64\nPREFIX=/usr\nRENDERERS=mesa-drm\nSTATUS=verified\n"
        )
        probe_log.write_text("")
        card0_res = run_cmd(["bash", str(GPU_INIT)], env, check=False)
        assert card0_res.returncode != 0, "card0 alone must not match drm candidate"
        assert probe_log.read_text() == ""

        # Legacy droidspaces-gpu.sh --set / --set-option / --status & gpu_manifest_matches (panfrost/panvk/panfrost_kbase)
        legacy_env_file = tmp / "etc/legacy-environment"
        legacy_dri_dir = tmp / "legacy-dri"
        legacy_dri_dir.mkdir(parents=True, exist_ok=True)
        (legacy_dri_dir / "kgsl_dri.so").write_bytes(ELF_AARCH64_VK)
        (legacy_dri_dir / "zink_dri.so").write_bytes(ELF_AARCH64_VK)
        lg_env = {
            **env,
            "DROIDSPACES_GPU_ENV_FILE": str(legacy_env_file),
            "DROIDSPACES_GPU_DRI_DIR": str(legacy_dri_dir),
            "DROIDSPACES_DISPLAY_BACKEND": "anland-wayland",
            "DROIDSPACES_OPERATION_DIR": str(tmp / "ops"),
        }
        run_cmd(["bash", str(GPU_CLI), "--set", "opengl", "kgsl"], lg_env)
        assert "MESA_LOADER_DRIVER_OVERRIDE=kgsl" in legacy_env_file.read_text()
        assert "KGSL" in run_cmd(["bash", str(GPU_CLI), "--status", "saved", "opengl"], lg_env).stdout
        run_cmd(["bash", str(GPU_CLI), "--set-option", "present-wait-fence", "on"], lg_env)
        assert "MESA_DRI3_DISABLE_PRESENT_WAIT_FENCE=0" in legacy_env_file.read_text()

        # Verify gpu_manifest_matches recognizes panfrost, panfrost_kbase, panvk, turnip, lavapipe
        run_cmd([
            "bash", "-c",
            f'''set -e
            source {str(GPU_CLI)!r}
            gpu_manifest_matches {str(tmp / "opt/droidspaces/gpu/mali-lfdevs/pr153-v2/usr/share/vulkan/icd.d/panfrost_icd.aarch64.json")!r} panfrost
            gpu_manifest_matches {str(tmp / "opt/droidspaces/gpu/mali-lfdevs/pr153-v2/usr/share/vulkan/icd.d/panfrost_icd.aarch64.json")!r} panvk
            ''',
        ], env)


def test_review_fixes() -> None:
    """Verify the 6 adversarial review fixes:
    1. 10-column mali-kbase-distribution-manifest parsing in mali_online_fetch
    2. Built-in probe (vulkaninfo scoped to device fields + headless eglinfo multi-device)
    3. gpu-session-exec env hygiene (ANLAND_GPU_PROFILE_FILE isolation, adreno kgsl/zink, software ICD, drm, ANLAND_BACKEND_SUPPORTS_NO_DRM)
    4. validate_manual_mode updates selected.conf when DRM_RENDER_NODE changes
    """
    import hashlib

    with tempfile.TemporaryDirectory(prefix="ds-review-fixes-") as td:
        tmp = Path(td)
        env = build_fixture_env(tmp)

        # 1. Test mali_online_fetch with 10-column manifest matching distribute-mesa.yml (unified tag + clear naming)
        dl_src = tmp / "dl_src"
        dl_src.mkdir()
        vk_deb = dl_src / "Mali-Alhkxsj_20261218-2_vulkan_debian13_arm64.deb"
        gl_deb = dl_src / "Mali-Alhkxsj_20261218-2_gl_debian13_arm64.deb"
        make_alhkxsj_debs(vk_deb, gl_deb, version="20261218-2")

        def sha_size(p: Path) -> tuple[str, int]:
            b = p.read_bytes()
            return hashlib.sha256(b).hexdigest(), len(b)

        vk_sha, vk_sz = sha_size(vk_deb)
        gl_sha, gl_sz = sha_size(gl_deb)
        manifest_10col = (
            "format=1\n"
            "release_tag=mesa-for-android-container\n"
            "generated_at=2027-01-01T00:00:00Z\n\n"
            "sha256\tsize\tasset\tprovider\tversion\tsource_repo\tsource_ref\tdistro\tarch\tdepends\n"
            f"{vk_sha}\t{vk_sz}\tMali-Alhkxsj_20261218-2_vulkan_debian13_arm64.deb\tmali-alhkxsj\t20261218-2\thttps://github.com/Alhkxsj/mesa\tkbase-20261208\tdebian13\tarm64\tlibc6,libdrm2\n"
            f"{gl_sha}\t{gl_sz}\tMali-Alhkxsj_20261218-2_gl_debian13_arm64.deb\tmali-alhkxsj\t20261218-2\thttps://github.com/Alhkxsj/mesa\tkbase-20261208\tdebian13\tarm64\tlibglvnd0,libwayland-client0\n"
        )
        (dl_src / "mali-kbase-distribution-manifest").write_text(manifest_10col)
        work_fetch = tmp / "fetch_work"
        work_fetch.mkdir()
        fetch_out = run_cmd([
            "bash", "-c",
            f'''set -euo pipefail
            source {str(INSTALL_MESA)!r}
            download_file() {{
                local url="$1" dest="$2"
                cp -- "{str(dl_src)}/${{url##*/}}" "$dest"
            }}
            DOWNLOAD_SOURCE=1
            mali_online_fetch mali-alhkxsj {str(work_fetch)!r}
            printf 'ver=%s|arch=%s|debs=%s\\n' "$MALI_DRIVER_VERSION" "$MALI_ARCH" "${{#MALI_DEBS[@]}}"
            ''',
        ], env).stdout.strip()
        assert fetch_out == "ver=20261218-2|arch=arm64|debs=2", fetch_out

        # 2. Test built-in native probe (NO DROIDSPACES_GPU_PROBE_BIN) with real compiled mock libvulkan/libEGL/libGLESv2
        mock_lib_dir = tmp / "mock_native_libs"
        mock_state_dir = tmp / "mock_native_state"
        compile_mock_gl_vk_libs(mock_lib_dir, mock_state_dir)
        (tmp / "dev/mali0").write_text("")
        (tmp / "dev/dri/renderD128").write_text("")

        # Install mali-alhkxsj so manifest exists
        run_cmd([
            "bash", str(INSTALL_MESA),
            "--install-mali", "mali-alhkxsj",
            "--debs", str(vk_deb), str(gl_deb),
            "--driver-version", "20261218-2", "--allow-unverified-elf",
        ], env)

        vk_mode = mock_state_dir / "vk_mode"
        egl_mode = mock_state_dir / "egl_mode"
        (mock_state_dir / "gl_mode").write_text("ok")

        builtin_env = {k: v for k, v in env.items() if k != "DROIDSPACES_GPU_PROBE_BIN"}
        builtin_env["LD_LIBRARY_PATH"] = str(mock_lib_dir)

        # 2a: mali_g925 + headless_multi_device (skips EGL_MESA_device_software #0, uses #1) -> MUST SUCCEED
        vk_mode.write_text("mali_g925")
        egl_mode.write_text("headless_multi_device")
        run_cmd(["bash", str(GPU_INIT)], builtin_env)
        assert parse_kv(Path(env["DROIDSPACES_GPU_SELECTED_FILE"]).read_text())["PROVIDER"] == "mali-alhkxsj"

        # 2b: cpu_only Vulkan device -> MUST FAIL
        Path(env["DROIDSPACES_GPU_SELECTED_FILE"]).unlink()
        (tmp / "run/droidspaces-gpu/attempts").unlink(missing_ok=True)
        vk_mode.write_text("cpu_only")
        assert run_cmd(["bash", str(GPU_INIT)], builtin_env, check=False).returncode != 0

        # 2c: hw Vulkan + sw_only EGL -> MUST FAIL
        (tmp / "run/droidspaces-gpu/attempts").unlink(missing_ok=True)
        vk_mode.write_text("mali_g925")
        egl_mode.write_text("sw_only")
        assert run_cmd(["bash", str(GPU_INIT)], builtin_env, check=False).returncode != 0

        # 3. Test gpu-session-exec with adreno (kgsl & zink), software (with ICD), and drm against real gpu-profile.sh
        (tmp / "dev/kgsl-3d0").write_text("")
        sys_lib = tmp / "sys_lib"
        sys_lib.mkdir()
        (sys_lib / "libvulkan_freedreno.so").write_bytes(ELF_AARCH64_VK)
        (sys_lib / "libvulkan_lvp.so").write_bytes(ELF_AARCH64_VK)
        adreno_icd = tmp / "freedreno_icd.aarch64.json"
        adreno_icd.write_text(json.dumps({"file_format_version": "1.0.0", "ICD": {"library_path": str(sys_lib / "libvulkan_freedreno.so")}}))
        sw_icd = tmp / "lvp_icd.aarch64.json"
        sw_icd.write_text(json.dumps({"file_format_version": "1.0.0", "ICD": {"library_path": str(sys_lib / "libvulkan_lvp.so")}}))

        md = Path(env["DROIDSPACES_GPU_MANIFEST_DIR"])
        (md / "adreno.manifest").write_text(
            "SCHEMA=1\nDRIVER_ID=adreno\nGPU_FAMILY=adreno-kgsl\nPROVIDER=adreno\nDRIVER_VERSION=25.0\nARCH=arm64\n"
            f"PREFIX=/usr\nICD_PATH={adreno_icd}\nICD_LIB_PATH={sys_lib / 'libvulkan_freedreno.so'}\n"
            "RENDERERS=kgsl,zink\nCAPABILITIES=kgsl,turnip,zink\nSTATUS=verified\n"
        )
        (md / "software.manifest").write_text(
            "SCHEMA=1\nDRIVER_ID=software\nGPU_FAMILY=software\nPROVIDER=software\nDRIVER_VERSION=system\nARCH=arm64\n"
            f"PREFIX=/usr\nICD_PATH={sw_icd}\nICD_LIB_PATH={sys_lib / 'libvulkan_lvp.so'}\n"
            "RENDERERS=llvmpipe\nCAPABILITIES=software,llvmpipe\nSTATUS=verified\n"
        )
        (md / "drm.manifest").write_text(
            "SCHEMA=1\nDRIVER_ID=drm\nGPU_FAMILY=drm\nPROVIDER=drm\nDRIVER_VERSION=system\nARCH=arm64\n"
            "PREFIX=/usr\nRENDERERS=mesa-drm\nSTATUS=verified\n"
        )

        # Corrupt /etc/anland/gpu-profile.conf in caller env MUST be ignored because gpu-session-exec isolates ANLAND_GPU_PROFILE_FILE
        corrupt_anland = tmp / "corrupt-anland.conf"
        corrupt_anland.write_text("CORRUPT_BAD_KEY=$(evil)\n")
        corrupt_caller_env = {
            **env,
            "ANLAND_GPU_PROFILE_FILE": str(corrupt_anland),
            "ANLAND_ADRENO_FD_DEV_FEATURES": "stale=1",
            "ANLAND_ADRENO_SKIP_IMPLICIT_SYNC_WAIT": "0",
            "ANLAND_MALI_SKIP_IMPLICIT_SYNC_WAIT": "1",
            "ANLAND_BACKEND_SUPPORTS_NO_DRM": "1",
        }

        # 3a: Adreno kgsl with real gpu-profile.sh (and ANLAND_BACKEND_SUPPORTS_NO_DRM=0 explicitly passed)
        Path(env["DROIDSPACES_GPU_POLICY_FILE"]).write_text("SCHEMA=1\nMODE=manual\nDRIVER_ID=adreno\nGPU_FAMILY=adreno-kgsl\nRENDERER=kgsl\n")
        Path(env["DROIDSPACES_GPU_SELECTED_FILE"]).write_text("SCHEMA=1\nMODE=manual\nGPU_FAMILY=adreno-kgsl\nPROVIDER=adreno\nRENDERER=kgsl\nDRIVER_VERSION=25.0\nDRM_RENDER_NODE=none\n")
        adreno_out = run_cmd([
            "bash", str(GPU_SESSION), "--print-env",
        ], {**corrupt_caller_env, "ANLAND_BACKEND_SUPPORTS_NO_DRM": "0"}).stdout
        assert "export MESA_LOADER_DRIVER_OVERRIDE=kgsl" in adreno_out, adreno_out
        assert "export FD_FORCE_KGSL=1" in adreno_out, adreno_out
        assert f"export VK_DRIVER_FILES={adreno_icd}" in adreno_out, adreno_out
        assert "export ANLAND_BACKEND_SUPPORTS_NO_DRM=0" in adreno_out, adreno_out

        # 3b: Adreno zink (fallback mode checks ANLAND_ADRENO_RENDERER=zink & fallback exports zink + ICD)
        Path(env["DROIDSPACES_GPU_POLICY_FILE"]).write_text("SCHEMA=1\nMODE=manual\nDRIVER_ID=adreno\nGPU_FAMILY=adreno-kgsl\nRENDERER=zink\n")
        Path(env["DROIDSPACES_GPU_SELECTED_FILE"]).write_text("SCHEMA=1\nMODE=manual\nGPU_FAMILY=adreno-kgsl\nPROVIDER=adreno\nRENDERER=zink\nDRIVER_VERSION=25.0\nDRM_RENDER_NODE=none\n")
        zink_fb_out = run_cmd([
            "bash", str(GPU_SESSION), "--print-env",
        ], {**corrupt_caller_env, "ANLAND_GPU_PROFILE_SCRIPT": "/nonexistent/gpu-profile.sh"}).stdout
        assert "export MESA_LOADER_DRIVER_OVERRIDE=zink" in zink_fb_out, zink_fb_out
        assert "export GALLIUM_DRIVER=zink" in zink_fb_out, zink_fb_out
        assert f"export VK_DRIVER_FILES={adreno_icd}" in zink_fb_out, zink_fb_out
        assert "export ANLAND_ADRENO_RENDERER=zink" in zink_fb_out, zink_fb_out

        # 3c: Software with Lavapipe ICD (both real gpu-profile.sh and fallback)
        Path(env["DROIDSPACES_GPU_POLICY_FILE"]).write_text("SCHEMA=1\nMODE=manual\nDRIVER_ID=software\nGPU_FAMILY=software\nRENDERER=llvmpipe\n")
        Path(env["DROIDSPACES_GPU_SELECTED_FILE"]).write_text("SCHEMA=1\nMODE=manual\nGPU_FAMILY=software\nPROVIDER=software\nRENDERER=llvmpipe\nDRIVER_VERSION=system\nDRM_RENDER_NODE=none\n")
        sw_real_out = run_cmd(["bash", str(GPU_SESSION), "--print-env"], corrupt_caller_env).stdout
        assert "export LIBGL_ALWAYS_SOFTWARE=1" in sw_real_out, sw_real_out
        assert "export GALLIUM_DRIVER=llvmpipe" in sw_real_out, sw_real_out
        assert f"export ANLAND_SOFTWARE_ICD={sw_icd}" in sw_real_out, sw_real_out
        sw_fb_out = run_cmd([
            "bash", str(GPU_SESSION), "--print-env",
        ], {**corrupt_caller_env, "ANLAND_GPU_PROFILE_SCRIPT": "/nonexistent/gpu-profile.sh"}).stdout
        assert f"export VK_DRIVER_FILES={sw_icd}" in sw_fb_out, sw_fb_out

        # 3d: DRM profile against real gpu-profile.sh
        Path(env["DROIDSPACES_GPU_POLICY_FILE"]).write_text("SCHEMA=1\nMODE=manual\nDRIVER_ID=drm\nGPU_FAMILY=drm\nRENDERER=mesa-drm\nDRM_RENDER_NODE=/dev/dri/renderD128\n")
        Path(env["DROIDSPACES_GPU_SELECTED_FILE"]).write_text("SCHEMA=1\nMODE=manual\nGPU_FAMILY=drm\nPROVIDER=drm\nRENDERER=mesa-drm\nDRIVER_VERSION=system\nDRM_RENDER_NODE=/dev/dri/renderD128\n")
        drm_out = run_cmd(["bash", str(GPU_SESSION), "--print-env"], corrupt_caller_env).stdout
        assert "export ANLAND_DRM_DEVICE=/dev/dri/renderD128" in drm_out, drm_out
        assert "export XWAYLAND_GBM_DEVICE=/dev/dri/renderD128" in drm_out, drm_out

        # 4. Test validate_manual_mode updates selected.conf when DRM_RENDER_NODE changes in gpu.conf
        (tmp / "dev/dri/renderD129").write_text("")
        probe_bin = tmp / "bin/mock-probe-drm"
        probe_log = tmp / "probe-drm.log"
        probe_mode = tmp / "probe-drm-mode"
        probe_mode.write_text("ok")
        create_counting_probe(probe_bin, probe_log, probe_mode)
        drm_init_env = {**env, "DROIDSPACES_GPU_PROBE_BIN": str(probe_bin)}

        # Same DRM_RENDER_NODE -> 0 probes
        run_cmd(["bash", str(GPU_INIT)], drm_init_env)
        assert not probe_log.exists() or probe_log.read_text() == ""

        # Change DRM_RENDER_NODE in gpu.conf -> validates and updates selected.conf!
        Path(env["DROIDSPACES_GPU_POLICY_FILE"]).write_text("SCHEMA=1\nMODE=manual\nDRIVER_ID=drm\nGPU_FAMILY=drm\nRENDERER=mesa-drm\nDRM_RENDER_NODE=/dev/dri/renderD129\n")
        run_cmd(["bash", str(GPU_INIT)], drm_init_env)
        assert len(probe_log.read_text().splitlines()) == 1
        assert parse_kv(Path(env["DROIDSPACES_GPU_SELECTED_FILE"]).read_text())["DRM_RENDER_NODE"] == "/dev/dri/renderD129"


def test_round4_regressions() -> None:
    """Regression suite reproducing all Round 4 P1 & P2 findings."""
    with tempfile.TemporaryDirectory(prefix="ds-r4-reg-") as td:
        tmp = Path(td)
        env = build_fixture_env(tmp)
        (tmp / "dev/mali0").write_text("")
        (tmp / "dev/mali1").write_text("")
        (tmp / "dev/kgsl-3d0").write_text("")
        (tmp / "dev/dri/renderD128").write_text("")

        # --- P1 #2: Zero Vulkan devices + EGL vendor-string-only MUST FAIL ---
        mock_lib_dir = tmp / "r4_native_libs"
        mock_state_dir = tmp / "r4_native_state"
        compile_mock_gl_vk_libs(mock_lib_dir, mock_state_dir)
        (mock_state_dir / "vk_mode").write_text("zero_devs")
        (mock_state_dir / "egl_mode").write_text("vendor_only")
        (mock_state_dir / "gl_mode").write_text("ok")

        vk_deb_1 = tmp / "al_v1_vk.deb"
        gl_deb_1 = tmp / "al_v1_gl.deb"
        make_alhkxsj_debs(vk_deb_1, gl_deb_1, version="20261218-1")
        run_cmd([
            "bash", str(INSTALL_MESA),
            "--install-mali", "mali-alhkxsj",
            "--debs", str(vk_deb_1), str(gl_deb_1),
            "--driver-version", "20261218-1", "--allow-unverified-elf",
        ], env)

        builtin_env = {k: v for k, v in env.items() if k != "DROIDSPACES_GPU_PROBE_BIN"}
        builtin_env["LD_LIBRARY_PATH"] = str(mock_lib_dir)
        r_p1_2 = run_cmd(["bash", str(GPU_INIT)], builtin_env, check=False)
        assert r_p1_2.returncode != 0, "P1 #2: Zero Vulkan devices + EGL vendor-only must fail"
        assert not Path(env["DROIDSPACES_GPU_SELECTED_FILE"]).exists()

        # Also test zink(llvmpipe) EGL renderer -> MUST FAIL
        (mock_state_dir / "vk_mode").write_text("mali_g720")
        (mock_state_dir / "egl_mode").write_text("zink_llvmpipe")
        (tmp / "run/droidspaces-gpu/attempts").unlink(missing_ok=True)
        assert run_cmd(["bash", str(GPU_INIT)], builtin_env, check=False).returncode != 0

        # --- P1 #3: Manual switch (--set-profile) MUST probe candidate & abort on failure ---
        probe_bin = tmp / "bin/r4-probe"
        probe_log = tmp / "r4-probe.log"
        probe_mode = tmp / "r4-probe.mode"
        create_counting_probe(probe_bin, probe_log, probe_mode)
        p_env = {**env, "DROIDSPACES_GPU_PROBE_BIN": str(probe_bin)}

        probe_mode.write_text("ok")
        (tmp / "run/droidspaces-gpu/attempts").unlink(missing_ok=True)
        run_cmd(["bash", str(GPU_INIT)], p_env)
        assert parse_kv(Path(env["DROIDSPACES_GPU_SELECTED_FILE"]).read_text())["PROVIDER"] == "mali-alhkxsj"

        lf_tar = tmp / "lf_v1.tar.gz"
        make_lfdevs_tarball(lf_tar)
        run_cmd([
            "bash", str(INSTALL_MESA),
            "--install-mali", "mali-lfdevs",
            "--archive", str(lf_tar),
            "--driver-version", "pr153-v1", "--allow-unverified-elf",
        ], p_env)

        probe_log.write_text("")
        probe_mode.write_text("fail")
        r_set_fail = run_cmd(["bash", str(GPU_CLI), "--set-profile", "mali-lfdevs", "zink"], p_env, check=False)
        assert r_set_fail.returncode != 0, "P1 #3: --set-profile must fail when candidate probe fails"
        assert len(probe_log.read_text().splitlines()) >= 1, "P1 #3: --set-profile must invoke probe"
        assert parse_kv(Path(env["DROIDSPACES_GPU_SELECTED_FILE"]).read_text())["PROVIDER"] == "mali-alhkxsj"
        assert not Path(env["DROIDSPACES_GPU_POLICY_FILE"]).exists()

        # --- P1 #4: Active upgrade updates selected.conf / rolls back on probe fail; active uninstall transitions or rolls back ---
        # Lock mali-alhkxsj as manual first
        probe_mode.write_text("ok")
        run_cmd(["bash", str(GPU_CLI), "--set-profile", "mali-alhkxsj", "zink"], p_env)

        # Upgrade active mali-alhkxsj v1 -> v2 (probe passes) -> selected.conf updates to v2 & session uses v2
        vk_deb_2 = tmp / "al_v2_vk.deb"
        gl_deb_2 = tmp / "al_v2_gl.deb"
        make_alhkxsj_debs(vk_deb_2, gl_deb_2, version="20261218-2")
        probe_log.write_text("")
        run_cmd([
            "bash", str(INSTALL_MESA),
            "--install-mali", "mali-alhkxsj",
            "--debs", str(vk_deb_2), str(gl_deb_2),
            "--driver-version", "20261218-2", "--allow-unverified-elf",
        ], p_env)
        assert len(probe_log.read_text().splitlines()) == 1
        assert parse_kv(Path(env["DROIDSPACES_GPU_SELECTED_FILE"]).read_text())["DRIVER_VERSION"] == "20261218-2"
        assert parse_kv(Path(env["DROIDSPACES_GPU_POLICY_FILE"]).read_text())["MODE"] == "manual"
        sess_v2 = run_cmd(["bash", str(GPU_SESSION), "--print-env"], p_env).stdout
        assert "20261218-2" in sess_v2, sess_v2

        # Upgrade active mali-alhkxsj v2 -> v3 with FAILING probe -> rolls back to v2 cleanly!
        vk_deb_3 = tmp / "al_v3_vk.deb"
        gl_deb_3 = tmp / "al_v3_gl.deb"
        make_alhkxsj_debs(vk_deb_3, gl_deb_3, version="20261218-3")
        probe_mode.write_text("fail")
        r_upg_fail = run_cmd([
            "bash", str(INSTALL_MESA),
            "--install-mali", "mali-alhkxsj",
            "--debs", str(vk_deb_3), str(gl_deb_3),
            "--driver-version", "20261218-3", "--allow-unverified-elf",
        ], p_env, check=False)
        assert r_upg_fail.returncode != 0
        assert parse_kv((tmp / "usr/share/droidspaces/gpu/mali-alhkxsj.manifest").read_text())["DRIVER_VERSION"] == "20261218-2"
        assert parse_kv(Path(env["DROIDSPACES_GPU_SELECTED_FILE"]).read_text())["DRIVER_VERSION"] == "20261218-2"
        assert not (tmp / "opt/droidspaces/gpu/mali-alhkxsj/20261218-3").exists()

        # Upgrade UNSELECTED mali-lfdevs -> 0 probes & selected.conf untouched
        probe_log.write_text("")
        run_cmd([
            "bash", str(INSTALL_MESA),
            "--install-mali", "mali-lfdevs",
            "--archive", str(lf_tar),
            "--driver-version", "pr153-v2", "--allow-unverified-elf",
        ], p_env)
        assert probe_log.read_text() == ""
        assert parse_kv(Path(env["DROIDSPACES_GPU_SELECTED_FILE"]).read_text())["PROVIDER"] == "mali-alhkxsj"

        # Uninstall active mali-alhkxsj when NO replacement passes -> rolls back cleanly!
        r_uninst_fail = run_cmd(["bash", str(INSTALL_MESA), "--uninstall-mali", "mali-alhkxsj"], p_env, check=False)
        assert r_uninst_fail.returncode != 0
        assert (tmp / "usr/share/droidspaces/gpu/mali-alhkxsj.manifest").is_file()
        assert parse_kv(Path(env["DROIDSPACES_GPU_SELECTED_FILE"]).read_text())["PROVIDER"] == "mali-alhkxsj"
        assert "20261218-2" in run_cmd(["bash", str(GPU_SESSION), "--print-env"], p_env).stdout

        # Uninstall active mali-alhkxsj when mali-lfdevs passes -> transitions cleanly to mali-lfdevs!
        probe_mode.write_text("ok")
        run_cmd(["bash", str(INSTALL_MESA), "--uninstall-mali", "mali-alhkxsj"], p_env)
        assert not (tmp / "usr/share/droidspaces/gpu/mali-alhkxsj.manifest").exists()
        assert parse_kv(Path(env["DROIDSPACES_GPU_SELECTED_FILE"]).read_text())["PROVIDER"] == "mali-lfdevs"
        assert "pr153-v2" in run_cmd(["bash", str(GPU_SESSION), "--print-env"], p_env).stdout

        # --- P1 #5: Real ARM64 .so .dynsym export verification ---
        cross_gcc = shutil.which("aarch64-linux-gnu-gcc")
        if cross_gcc:
            c_dir = tmp / "arm64_so"
            c_dir.mkdir()
            cases = [
                ("str_only", 'const char *fake = "vk_icdGetInstanceProcAddr";\n', False),
                ("data_sym", 'void *vk_icdGetInstanceProcAddr = 0;\n', False),
                ("hidden_fn", '__attribute__((visibility("hidden"))) void *vk_icdGetInstanceProcAddr(void) { return 0; }\n', False),
                ("real_fn", 'void *vk_icdGetInstanceProcAddr(void) { return 0; }\n', True),
            ]
            for label, code, should_pass in cases:
                c_file = c_dir / f"{label}.c"
                so_file = c_dir / f"libvulkan_panfrost_kbase_{label}.so"
                c_file.write_text(code)
                subprocess.run([cross_gcc, "-shared", "-fPIC", "-o", str(so_file), str(c_file)], env=clean_base_env(), check=True)
                tar_p = c_dir / f"{label}.tar.gz"
                icd_json = json.dumps({"file_format_version": "1.0.0", "ICD": {"library_path": so_file.name}})
                make_tar_gz(tar_p, {
                    f"usr/lib/aarch64-linux-gnu/{so_file.name}": so_file.read_bytes(),
                    f"usr/share/vulkan/icd.d/panfrost_kbase_icd.{label}.json": icd_json.encode(),
                })
                res_so = run_cmd([
                    "bash", str(INSTALL_MESA),
                    "--install-mali", "mali-alhkxsj",
                    "--archive", str(tar_p),
                    "--driver-version", f"sym-{label}", "--allow-unverified-elf",
                ], p_env, check=False)
                if should_pass:
                    assert res_so.returncode == 0, f"Real exported function .so failed: {res_so.stderr}"
                else:
                    assert res_so.returncode != 0, f"Fake/non-exported .so ({label}) was wrongly accepted!"

            # Also verify Python SHT_DYNSYM fallback when readelf/nm are absent from PATH
            no_binutils_env = {**p_env, "PATH": "/usr/bin:/bin"}
            real_so = c_dir / "libvulkan_panfrost_kbase_real_fn.so"
            fake_so = c_dir / "libvulkan_panfrost_kbase_str_only.so"
            py_check_ok = run_cmd([
                "bash", "-c",
                f'source {str(INSTALL_MESA)!r}; readelf() {{ return 127; }}; nm() {{ return 127; }}; command() {{ if [[ "$2" == readelf || "$2" == nm ]]; then return 1; fi; builtin command "$@"; }}; validate_elf_exports_vk_icd {str(real_so)!r}',
            ], no_binutils_env, check=False)
            py_check_bad = run_cmd([
                "bash", "-c",
                f'source {str(INSTALL_MESA)!r}; readelf() {{ return 127; }}; nm() {{ return 127; }}; command() {{ if [[ "$2" == readelf || "$2" == nm ]]; then return 1; fi; builtin command "$@"; }}; validate_elf_exports_vk_icd {str(fake_so)!r}',
            ], no_binutils_env, check=False)
            assert py_check_ok.returncode == 0 and py_check_bad.returncode != 0

        # --- P1 #6: Legacy TUI (`droidspaces-gpu --set opengl llvmpipe`) under universal GPU mode ---
        sys_lib = tmp / "r4_sys_lib"
        sys_lib.mkdir()
        (sys_lib / "libvulkan_freedreno.so").write_bytes(ELF_AARCH64_VK)
        adreno_icd = tmp / "r4_freedreno_icd.json"
        adreno_icd.write_text(json.dumps({"file_format_version": "1.0.0", "ICD": {"library_path": str(sys_lib / "libvulkan_freedreno.so")}}))
        (tmp / "usr/share/droidspaces/gpu/adreno.manifest").write_text(
            "SCHEMA=1\nDRIVER_ID=adreno\nGPU_FAMILY=adreno-kgsl\nPROVIDER=adreno\nDRIVER_VERSION=25.0\nARCH=arm64\n"
            f"PREFIX=/usr\nICD_PATH={adreno_icd}\nICD_LIB_PATH={sys_lib / 'libvulkan_freedreno.so'}\n"
            "RENDERERS=kgsl,zink\nCAPABILITIES=kgsl,turnip,zink\nSTATUS=verified\n"
        )
        run_cmd(["bash", str(GPU_CLI), "--set-profile", "adreno", "kgsl"], p_env)

        dri_dir = tmp / "r4_dri"
        dri_dir.mkdir()
        (dri_dir / "swrast_dri.so").write_bytes(ELF_AARCH64_VK)
        (dri_dir / "kgsl_dri.so").write_bytes(ELF_AARCH64_VK)
        legacy_env_file = tmp / "etc/r4_environment"
        legacy_env_file.write_text("PATH=/usr/bin:/bin\n")
        tui_env = {
            **p_env,
            "DROIDSPACES_GPU_ENV_FILE": str(legacy_env_file),
            "DROIDSPACES_GPU_DRI_DIR": str(dri_dir),
            "DROIDSPACES_DISPLAY_BACKEND": "anland-wayland",
            "DROIDSPACES_OPERATION_DIR": str(tmp / "r4_ops"),
        }
        run_cmd(["bash", str(GPU_CLI), "--set", "opengl", "llvmpipe"], tui_env)
        probe_log.write_text("")
        for _ in range(3):
            out = run_cmd(["bash", str(GPU_SESSION), "--print-env"], tui_env).stdout
            assert "export LIBGL_ALWAYS_SOFTWARE=1" in out, out
            assert "export GALLIUM_DRIVER=llvmpipe" in out, out
            assert "MESA_LOADER_DRIVER_OVERRIDE=kgsl" not in out, out
            assert "FD_FORCE_KGSL=1" not in out, out
        assert probe_log.read_text() == ""

        # --- P2 #1: Zero /dev/mali* globbing in droidspaces-gpu-session.sh & honors MALI_DEVICE=/dev/mali1 ---
        session_src = GPU_SESSION.read_text()
        assert "gpu_first_mali_device" not in session_src, "P2 #1: gpu-session-exec must not scan /dev/mali*"
        Path(env["DROIDSPACES_GPU_POLICY_FILE"]).write_text(
            "SCHEMA=1\nMODE=manual\nDRIVER_ID=mali-lfdevs\nGPU_FAMILY=mali-kbase\nRENDERER=zink\nMALI_DEVICE=/dev/mali1\n"
        )
        Path(env["DROIDSPACES_GPU_SELECTED_FILE"]).write_text(
            "SCHEMA=1\nMODE=manual\nGPU_FAMILY=mali-kbase\nPROVIDER=mali-lfdevs\nRENDERER=zink\nDRIVER_VERSION=pr153-v2\nDRM_RENDER_NODE=none\nMALI_DEVICE=/dev/mali1\n"
        )
        m1_out = run_cmd(["bash", str(GPU_SESSION), "--print-env"], p_env).stdout
        assert "export ANLAND_MALI_DEVICE=/dev/mali1" in m1_out, m1_out

        # --- P2 #2: D-Bus & systemd user environment revokes stale vars when switching Mali -> Adreno ---
        dbus_bin = tmp / "dbus_bin"
        dbus_bin.mkdir()
        dbus_log = tmp / "dbus_calls.log"
        (dbus_bin / "dbus-update-activation-environment").write_text(
            f'#!/usr/bin/env bash\nprintf "dbus:%s\\n" "$*" >> {str(dbus_log)!r}\n'
        )
        (dbus_bin / "dbus-update-activation-environment").chmod(0o755)
        (dbus_bin / "systemctl").write_text(
            f'#!/usr/bin/env bash\nprintf "systemctl:%s\\n" "$*" >> {str(dbus_log)!r}\n'
        )
        (dbus_bin / "systemctl").chmod(0o755)

        run_cmd(["bash", str(GPU_CLI), "--set-profile", "adreno", "kgsl"], p_env)
        dbus_env = {
            **p_env,
            "PATH": f"{dbus_bin}:{p_env['PATH']}",
            "DBUS_SESSION_BUS_ADDRESS": "unix:path=/tmp/fake-bus",
        }
        run_cmd(["bash", str(GPU_SESSION), "--", "true"], dbus_env)
        dlog = dbus_log.read_text()
        assert "systemctl:--user unset-environment" in dlog, dlog
        assert "PANVK_KBASE_DEVICE" in dlog and "LIBGL_KOPPER_DRI2" in dlog, dlog
        assert "systemctl:--user import-environment" in dlog, dlog
        # Verify bare dbus clear (no --systemd on empty clear pairs) and --systemd on active exports
        dbus_lines = [l for l in dlog.splitlines() if l.startswith("dbus:")]
        assert any("--systemd" not in l and "PANVK_KBASE_DEVICE=" in l for l in dbus_lines), dbus_lines
        assert any(l.startswith("dbus:--systemd ") and "MESA_LOADER_DRIVER_OVERRIDE=kgsl" in l for l in dbus_lines), dbus_lines

        # --- Final audit fixes: Mali-only device legacy TUI checks (kgsl fails+rolls back; llvmpipe->zink picks Mali; vulkan:auto clears selected.conf) ---
        (tmp / "dev/kgsl-3d0").unlink()  # Mali-only device, adreno.manifest still exists
        (dri_dir / "zink_dri.so").write_bytes(ELF_AARCH64_VK)
        probe_mode.write_text("ok")
        run_cmd(["bash", str(GPU_CLI), "--set", "opengl", "llvmpipe"], tui_env)
        env_before_kgsl = legacy_env_file.read_text()
        sel_before_kgsl = Path(env["DROIDSPACES_GPU_SELECTED_FILE"]).read_text()

        # (a) --set opengl kgsl on Mali-only device MUST FAIL and roll back $GPU_ENV_FILE!
        r_kgsl_mali = run_cmd(["bash", str(GPU_CLI), "--set", "opengl", "kgsl"], tui_env, check=False)
        assert r_kgsl_mali.returncode != 0, "kgsl on Mali-only device must fail"
        assert legacy_env_file.read_text() == env_before_kgsl, "$GPU_ENV_FILE was not rolled back!"
        assert Path(env["DROIDSPACES_GPU_SELECTED_FILE"]).read_text() == sel_before_kgsl

        # (b) --set opengl zink after llvmpipe on Mali-only device MUST pick a working Mali provider (NOT adreno) & probe it!
        probe_log.write_text("")
        run_cmd(["bash", str(GPU_CLI), "--set", "opengl", "zink"], tui_env)
        zink_probe_text = probe_log.read_text()
        assert "mali-" in zink_probe_text and "adreno" not in zink_probe_text, zink_probe_text
        chosen_mali = parse_kv(Path(env["DROIDSPACES_GPU_SELECTED_FILE"]).read_text())["PROVIDER"]
        assert chosen_mali in ("mali-alhkxsj", "mali-lfdevs"), chosen_mali

        # (c) --set vulkan auto after llvmpipe/virpipe clears stale selected.conf so next gpu-init re-detects
        run_cmd(["bash", str(GPU_CLI), "--set", "opengl", "virpipe"], tui_env)
        assert parse_kv(Path(env["DROIDSPACES_GPU_SELECTED_FILE"]).read_text())["GPU_FAMILY"] == "inherit"
        run_cmd(["bash", str(GPU_CLI), "--set", "vulkan", "auto"], tui_env)
        assert parse_kv(Path(env["DROIDSPACES_GPU_POLICY_FILE"]).read_text())["MODE"] == "auto"
        assert not Path(env["DROIDSPACES_GPU_SELECTED_FILE"]).exists(), "vulkan:auto must clear stale selected.conf"
        assert Path(env["DROIDSPACES_GPU_SELECTED_FILE"] + ".prev").is_file()
        (tmp / "run/droidspaces-gpu/attempts").unlink(missing_ok=True)
        run_cmd(["bash", str(GPU_INIT)], p_env)
        assert parse_kv(Path(env["DROIDSPACES_GPU_SELECTED_FILE"]).read_text())["PROVIDER"] in ("mali-alhkxsj", "mali-lfdevs")


def test_round5_regressions() -> None:
    """Adversarial regressions reproducing all Round 5 P1 findings."""
    with tempfile.TemporaryDirectory(prefix="ds-r5-reg-") as td:
        tmp = Path(td)
        env = build_fixture_env(tmp)
        (tmp / "dev/mali0").write_text("")
        (tmp / "dev/kgsl-3d0").write_text("")

        probe_bin = tmp / "bin/r5-probe"
        probe_log = tmp / "r5-probe.log"
        probe_mode = tmp / "r5-probe.mode"
        create_counting_probe(probe_bin, probe_log, probe_mode)
        probe_mode.write_text("ok")
        p_env = {**env, "DROIDSPACES_GPU_PROBE_BIN": str(probe_bin)}

        # Install mali-alhkxsj v2 and activate it
        vk2 = tmp / "al_v2_vk.deb"
        gl2 = tmp / "al_v2_gl.deb"
        vk3 = tmp / "al_v3_vk.deb"
        gl3 = tmp / "al_v3_gl.deb"
        make_alhkxsj_debs(vk2, gl2, version="20261218-2")
        make_alhkxsj_debs(vk3, gl3, version="20261218-3")
        run_cmd([
            "bash", str(INSTALL_MESA),
            "--install-mali", "mali-alhkxsj",
            "--debs", str(vk2), str(gl2),
            "--driver-version", "20261218-2", "--allow-unverified-elf",
        ], p_env)
        run_cmd(["bash", str(GPU_CLI), "--set-profile", "mali-alhkxsj", "zink"], p_env)

        # 1a. Late write failure on active Mali upgrade (read-only selected.conf parent dir -> 0555)
        sel_dir = Path(env["DROIDSPACES_GPU_SELECTED_FILE"]).parent
        sel_dir.chmod(0o555)
        try:
            r_late = run_cmd([
                "bash", str(INSTALL_MESA),
                "--install-mali", "mali-alhkxsj",
                "--debs", str(vk3), str(gl3),
                "--driver-version", "20261218-3", "--allow-unverified-elf",
            ], p_env, check=False)
            assert r_late.returncode != 0, "Late selected.conf write failure must fail upgrade"
        finally:
            sel_dir.chmod(0o755)
        assert parse_kv((tmp / "usr/share/droidspaces/gpu/mali-alhkxsj.manifest").read_text())["DRIVER_VERSION"] == "20261218-2"
        assert parse_kv(Path(env["DROIDSPACES_GPU_SELECTED_FILE"]).read_text())["DRIVER_VERSION"] == "20261218-2"
        assert not (tmp / "opt/droidspaces/gpu/mali-alhkxsj/20261218-3").exists()
        assert "20261218-2" in run_cmd(["bash", str(GPU_SESSION), "--print-env"], p_env).stdout

        # 1b. Adreno update version sync & rollback on selected.conf write failure
        run_cmd(["bash", str(INSTALL_MESA), "--register-adreno-manifest", "--driver-version", "25.0.0"], p_env)
        run_cmd(["bash", str(GPU_CLI), "--set-profile", "adreno", "kgsl"], p_env)
        run_cmd(["bash", str(INSTALL_MESA), "--register-adreno-manifest", "--driver-version", "25.2.0"], p_env)
        assert parse_kv((tmp / "usr/share/droidspaces/gpu/adreno.manifest").read_text())["DRIVER_VERSION"] == "25.2.0"
        assert parse_kv(Path(env["DROIDSPACES_GPU_SELECTED_FILE"]).read_text())["DRIVER_VERSION"] == "25.2.0"
        assert "MESA_LOADER_DRIVER_OVERRIDE=kgsl" in run_cmd(["bash", str(GPU_SESSION), "--print-env"], p_env).stdout

        sel_dir.chmod(0o555)
        try:
            r_adreno_fail = run_cmd([
                "bash", str(INSTALL_MESA), "--register-adreno-manifest", "--driver-version", "25.3.0",
            ], p_env, check=False)
            assert r_adreno_fail.returncode != 0, "Adreno manifest update must fail if selected.conf sync fails"
        finally:
            sel_dir.chmod(0o755)
        assert parse_kv((tmp / "usr/share/droidspaces/gpu/adreno.manifest").read_text())["DRIVER_VERSION"] == "25.2.0"
        assert parse_kv(Path(env["DROIDSPACES_GPU_SELECTED_FILE"]).read_text())["DRIVER_VERSION"] == "25.2.0"

        # 2a. Probe attribution: Adreno 740 / Turnip / FD740 MUST be rejected by Mali probe (real native libs)!
        mock_lib_dir = tmp / "r5_native_libs"
        mock_state_dir = tmp / "r5_native_state"
        compile_mock_gl_vk_libs(mock_lib_dir, mock_state_dir)
        vk_attr = mock_state_dir / "vk_mode"
        egl_attr = mock_state_dir / "egl_mode"
        (mock_state_dir / "gl_mode").write_text("ok")

        builtin_env = {k: v for k, v in env.items() if k != "DROIDSPACES_GPU_PROBE_BIN"}
        builtin_env["LD_LIBRARY_PATH"] = str(mock_lib_dir)

        # Even with /dev/mali0 present and /dev/kgsl-3d0 absent, Adreno 740 output MUST NOT pass Mali probe!
        (tmp / "dev/kgsl-3d0").unlink()
        Path(env["DROIDSPACES_GPU_POLICY_FILE"]).unlink(missing_ok=True)
        Path(env["DROIDSPACES_GPU_SELECTED_FILE"]).unlink(missing_ok=True)
        (tmp / "run/droidspaces-gpu/attempts").unlink(missing_ok=True)
        vk_attr.write_text("adreno740")
        egl_attr.write_text("fd740")
        assert run_cmd(["bash", str(GPU_INIT)], builtin_env, check=False).returncode != 0
        assert not Path(env["DROIDSPACES_GPU_SELECTED_FILE"]).exists()

        egl_attr.write_text("zink_adreno")
        (tmp / "run/droidspaces-gpu/attempts").unlink(missing_ok=True)
        assert run_cmd(["bash", str(GPU_INIT)], builtin_env, check=False).returncode != 0
        assert not Path(env["DROIDSPACES_GPU_SELECTED_FILE"]).exists()

        # Mali-G720 succeeds for Mali, and is rejected for Adreno!
        vk_attr.write_text("mali_g720")
        egl_attr.write_text("zink_mali")
        (tmp / "run/droidspaces-gpu/attempts").unlink(missing_ok=True)
        run_cmd(["bash", str(GPU_INIT)], builtin_env)
        assert parse_kv(Path(env["DROIDSPACES_GPU_SELECTED_FILE"]).read_text())["PROVIDER"] == "mali-alhkxsj"
        (tmp / "dev/kgsl-3d0").write_text("")
        assert run_cmd(["bash", str(GPU_INIT), "--probe-candidate", "adreno", "zink"], builtin_env, check=False).returncode != 0

        # 2b. Never skip active upgrade probe when /dev/mali0 is missing (and DROIDSPACES_GPU_PROBE_BIN unset)!
        (tmp / "dev/mali0").unlink()
        r_no_dev = run_cmd([
            "bash", str(INSTALL_MESA),
            "--install-mali", "mali-alhkxsj",
            "--debs", str(vk3), str(gl3),
            "--driver-version", "20261218-3", "--allow-unverified-elf",
        ], builtin_env, check=False)
        assert r_no_dev.returncode != 0, "Active Mali upgrade MUST fail when /dev/mali0 is missing"
        assert parse_kv((tmp / "usr/share/droidspaces/gpu/mali-alhkxsj.manifest").read_text())["DRIVER_VERSION"] == "20261218-2"
        assert parse_kv(Path(env["DROIDSPACES_GPU_SELECTED_FILE"]).read_text())["DRIVER_VERSION"] == "20261218-2"

        # 3. Vulkan-ICD-only Mali package MUST NOT advertise zink!
        (tmp / "dev/mali0").write_text("")
        # Also verify upgrading active zink Mali driver with a Vulkan-ICD-only package is rejected & rolled back!
        al_vk_only_deb = tmp / "al-vk-only.deb"
        icd_al_only = {"file_format_version": "1.0.0", "ICD": {"library_path": "/usr/lib/aarch64-linux-gnu/libvulkan_panfrost_kbase.so", "api_version": "1.3.290"}}
        make_deb(al_vk_only_deb, "panvk-vulkan", "20261218-4", "arm64", {
            "usr/lib/aarch64-linux-gnu/libvulkan_panfrost_kbase.so": ELF_AARCH64_VK,
            "usr/share/vulkan/icd.d/panfrost_kbase_icd.aarch64.json": json.dumps(icd_al_only).encode(),
        })
        r_upg_vkonly = run_cmd([
            "bash", str(INSTALL_MESA),
            "--install-mali", "mali-alhkxsj",
            "--debs", str(al_vk_only_deb),
            "--driver-version", "20261218-4", "--allow-unverified-elf",
        ], p_env, check=False)
        assert r_upg_vkonly.returncode != 0, "Upgrading active zink driver with Vulkan-ICD-only package must roll back"
        assert parse_kv((tmp / "usr/share/droidspaces/gpu/mali-alhkxsj.manifest").read_text())["DRIVER_VERSION"] == "20261218-2"

        vk_only_tar = tmp / "mali-vk-only.tar.gz"
        icd_only = {"file_format_version": "1.0.0", "ICD": {"library_path": "libvulkan_panfrost.so", "api_version": "1.3.274"}}
        make_tar_gz(vk_only_tar, {
            "usr/lib/aarch64-linux-gnu/libvulkan_panfrost.so": ELF_AARCH64_VK,
            "usr/share/vulkan/icd.d/panfrost_icd.aarch64.json": json.dumps(icd_only).encode(),
        })
        run_cmd([
            "bash", str(INSTALL_MESA),
            "--install-mali", "mali-lfdevs",
            "--archive", str(vk_only_tar),
            "--driver-version", "vk-only-1", "--allow-unverified-elf",
        ], p_env)
        lf_mf = parse_kv((tmp / "usr/share/droidspaces/gpu/mali-lfdevs.manifest").read_text())
        assert lf_mf["RENDERERS"] == "none", lf_mf
        assert lf_mf["CAPABILITIES"] == "vulkan", lf_mf
        assert run_cmd(["bash", str(GPU_CLI), "--set-profile", "mali-lfdevs", "zink"], p_env, check=False).returncode != 0
        assert run_cmd(["bash", str(GPU_CLI), "--set-profile", "mali-lfdevs"], p_env, check=False).returncode != 0
        # Ensure gpu-init does NOT select Vulkan-ICD-only manifest as zink
        (tmp / "usr/share/droidspaces/gpu/mali-alhkxsj.manifest").unlink()
        (tmp / "usr/share/droidspaces/gpu/adreno.manifest").unlink()
        Path(env["DROIDSPACES_GPU_SELECTED_FILE"]).unlink()
        (tmp / "run/droidspaces-gpu/attempts").unlink(missing_ok=True)
        assert run_cmd(["bash", str(GPU_INIT)], p_env, check=False).returncode != 0
        # Ensure manual gpu.conf omitting RENDERER= (and --probe-candidate without renderer) reject RENDERERS=none!
        assert run_cmd(["bash", str(GPU_INIT), "--probe-candidate", "mali-lfdevs"], p_env, check=False).returncode != 0
        Path(env["DROIDSPACES_GPU_POLICY_FILE"]).write_text("SCHEMA=1\nMODE=manual\nDRIVER_ID=mali-lfdevs\n")
        assert run_cmd(["bash", str(GPU_INIT)], p_env, check=False).returncode != 0
        assert run_cmd(["bash", str(GPU_SESSION), "--print-env"], p_env, check=False).returncode != 0


def test_round6_regressions() -> None:
    """Comprehensive adversarial regressions for ALL Round 6 P1 fixes (P1-1, P1-2, P1-3)."""
    with tempfile.TemporaryDirectory(prefix="ds-r6-reg-") as td:
        tmp = Path(td)
        env = build_fixture_env(tmp)
        (tmp / "dev/mali0").write_text("")
        (tmp / "dev/kgsl-3d0").write_text("")

        probe_bin = tmp / "bin/r6-probe"
        probe_log = tmp / "r6-probe.log"
        probe_mode = tmp / "r6-probe.mode"
        create_counting_probe(probe_bin, probe_log, probe_mode)
        probe_mode.write_text("ok")
        p_env = {**env, "DROIDSPACES_GPU_PROBE_BIN": str(probe_bin)}

        # Install mali-alhkxsj v1, v2 and adreno
        vk1, gl1 = tmp / "al_v1_vk.deb", tmp / "al_v1_gl.deb"
        vk2, gl2 = tmp / "al_v2_vk.deb", tmp / "al_v2_gl.deb"
        make_alhkxsj_debs(vk1, gl1, version="20261218-1")
        make_alhkxsj_debs(vk2, gl2, version="20261218-2")
        run_cmd([
            "bash", str(INSTALL_MESA),
            "--install-mali", "mali-alhkxsj",
            "--debs", str(vk1), str(gl1),
            "--driver-version", "20261218-1", "--allow-unverified-elf",
        ], p_env)

        sys_lib = tmp / "r6_sys_lib"
        sys_lib.mkdir()
        (sys_lib / "libvulkan_freedreno.so").write_bytes(ELF_AARCH64_VK)
        (sys_lib / "libvulkan_lvp.so").write_bytes(ELF_AARCH64_VK)
        adreno_icd = tmp / "r6_freedreno_icd.json"
        adreno_icd.write_text(json.dumps({"file_format_version": "1.0.0", "ICD": {"library_path": str(sys_lib / "libvulkan_freedreno.so")}}))
        sw_icd = tmp / "r6_lvp_icd.json"
        sw_icd.write_text(json.dumps({"file_format_version": "1.0.0", "ICD": {"library_path": str(sys_lib / "libvulkan_lvp.so")}}))
        md = Path(env["DROIDSPACES_GPU_MANIFEST_DIR"])
        (md / "adreno.manifest").write_text(
            "SCHEMA=1\nDRIVER_ID=adreno\nGPU_FAMILY=adreno-kgsl\nPROVIDER=adreno\nDRIVER_VERSION=25.0\nARCH=arm64\n"
            f"PREFIX=/usr\nICD_PATH={adreno_icd}\nICD_LIB_PATH={sys_lib / 'libvulkan_freedreno.so'}\n"
            "RENDERERS=kgsl,zink\nCAPABILITIES=kgsl,turnip,zink\nSTATUS=verified\n"
        )
        (md / "software.manifest").write_text(
            "SCHEMA=1\nDRIVER_ID=software\nGPU_FAMILY=software\nPROVIDER=software\nDRIVER_VERSION=system\nARCH=arm64\n"
            f"PREFIX=/usr\nICD_PATH={sw_icd}\nICD_LIB_PATH={sys_lib / 'libvulkan_lvp.so'}\n"
            "RENDERERS=llvmpipe,softpipe\nCAPABILITIES=software,llvmpipe,softpipe\nSTATUS=verified\n"
        )

        # Activate mali-alhkxsj v1
        run_cmd(["bash", str(GPU_CLI), "--set-profile", "mali-alhkxsj", "zink"], p_env)
        pf = Path(env["DROIDSPACES_GPU_POLICY_FILE"])
        sf = Path(env["DROIDSPACES_GPU_SELECTED_FILE"])
        sel_dir = sf.parent

        # =====================================================================
        # P1-1a: Transactional rollback when selected.conf dir is read-only
        # =====================================================================
        orig_pf = pf.read_text()
        orig_sf = sf.read_text()
        orig_pf_prev = (pf.with_suffix(pf.suffix + ".prev")).read_text() if pf.with_suffix(pf.suffix + ".prev").exists() else None
        sel_dir.chmod(0o555)
        try:
            r_sp_fail = run_cmd(["bash", str(GPU_CLI), "--set-profile", "adreno", "kgsl"], p_env, check=False)
            assert r_sp_fail.returncode != 0, "P1-1a: --set-profile must fail when selected.conf dir is 0555"
        finally:
            sel_dir.chmod(0o755)
        assert pf.read_text() == orig_pf, f"P1-1a: gpu.conf was mutated on failed --set-profile!\n{pf.read_text()}"
        assert sf.read_text() == orig_sf
        cur_pf_prev = (pf.with_suffix(pf.suffix + ".prev")).read_text() if pf.with_suffix(pf.suffix + ".prev").exists() else None
        assert cur_pf_prev == orig_pf_prev, "P1-1a: gpu.conf.prev was mutated on failed --set-profile"
        sess_after = run_cmd(["bash", str(GPU_SESSION), "--print-env"], p_env).stdout
        assert "mali-alhkxsj" in sess_after and "20261218-1" in sess_after, sess_after

        # Legacy --set opengl llvmpipe when selected.conf dir is 0555 -> rolls back BOTH $GPU_ENV_FILE and gpu.conf!
        dri_dir = tmp / "r6_dri"
        dri_dir.mkdir()
        (dri_dir / "swrast_dri.so").write_bytes(ELF_AARCH64_VK)
        legacy_env = tmp / "etc/r6_environment"
        legacy_env.write_text("PATH=/usr/bin:/bin\n")
        tui_env = {
            **p_env,
            "DROIDSPACES_GPU_ENV_FILE": str(legacy_env),
            "DROIDSPACES_GPU_DRI_DIR": str(dri_dir),
            "DROIDSPACES_DISPLAY_BACKEND": "anland-wayland",
            "DROIDSPACES_OPERATION_DIR": str(tmp / "r6_ops"),
        }
        orig_legacy = legacy_env.read_text()
        sel_dir.chmod(0o555)
        try:
            r_leg_fail = run_cmd(["bash", str(GPU_CLI), "--set", "opengl", "llvmpipe"], tui_env, check=False)
            assert r_leg_fail.returncode != 0, "P1-1a: legacy --set must fail when selected.conf dir is 0555"
        finally:
            sel_dir.chmod(0o755)
        assert legacy_env.read_text() == orig_legacy, "P1-1a: legacy $GPU_ENV_FILE was not rolled back!"
        assert pf.read_text() == orig_pf, "P1-1a: gpu.conf was mutated on failed legacy --set!"
        assert sf.read_text() == orig_sf

        # =====================================================================
        # P1-1b: --redetect holds gpu.lock across probe; never overwrites concurrent --set-profile
        # =====================================================================
        slow_fail_probe = tmp / "bin/r6-slow-fail-probe"
        redetect_started = tmp / "r6-redetect-started"
        slow_fail_probe.write_text(f"""#!/usr/bin/env bash
touch {str(redetect_started)!r}
sleep 0.8
exit 1
""")
        slow_fail_probe.chmod(0o755)

        # Case 1: --redetect starts first (holding gpu.lock); concurrent --set-profile adreno waits & wins cleanly!
        redetect_started.unlink(missing_ok=True)
        r_env = {**env, "DROIDSPACES_GPU_PROBE_BIN": str(slow_fail_probe)}
        # Use a separate adreno-only winning probe for the concurrent --set-profile
        fast_adreno_probe = tmp / "bin/r6-fast-adreno"
        fast_adreno_probe.write_text("#!/usr/bin/env bash\nexit 0\n")
        fast_adreno_probe.chmod(0o755)
        sp_env = {**env, "DROIDSPACES_GPU_PROBE_BIN": str(fast_adreno_probe)}

        p_redetect = subprocess.Popen(["bash", str(GPU_CLI), "--redetect"], env=r_env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        deadline = time.monotonic() + 5.0
        while not redetect_started.exists() and time.monotonic() < deadline:
            time.sleep(0.05)
        assert redetect_started.exists(), "P1-1b: --redetect probe did not start"
        # While --redetect is running inside gpu.lock, launch --set-profile adreno kgsl
        p_set = subprocess.Popen(["bash", str(GPU_CLI), "--set-profile", "adreno", "kgsl"], env=sp_env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        p_redetect.wait(timeout=10)
        p_set.wait(timeout=10)
        assert p_redetect.returncode != 0
        assert p_set.returncode == 0, f"P1-1b: concurrent --set-profile failed: {p_set.stderr.read()}"
        # Because --redetect kept gpu.lock until rollback completed, --set-profile MUST be the final state!
        assert parse_kv(pf.read_text())["DRIVER_ID"] == "adreno", pf.read_text()
        assert parse_kv(sf.read_text())["PROVIDER"] == "adreno", sf.read_text()

        # Case 2: --set-profile runs first and wins while failing --redetect waits for lock -> failing --redetect MUST preserve adreno!
        run_cmd(["bash", str(GPU_CLI), "--set-profile", "mali-alhkxsj", "zink"], sp_env)
        slow_adreno_ok = tmp / "bin/r6-slow-adreno-ok"
        set_started = tmp / "r6-set-started"
        slow_adreno_ok.write_text(f"""#!/usr/bin/env bash
touch {str(set_started)!r}
sleep 0.6
exit 0
""")
        slow_adreno_ok.chmod(0o755)
        all_fail_probe = tmp / "bin/r6-all-fail"
        all_fail_probe.write_text("#!/usr/bin/env bash\nexit 1\n")
        all_fail_probe.chmod(0o755)
        p_set2 = subprocess.Popen(["bash", str(GPU_CLI), "--set-profile", "adreno", "kgsl"], env={**env, "DROIDSPACES_GPU_PROBE_BIN": str(slow_adreno_ok)}, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        deadline = time.monotonic() + 5.0
        while not set_started.exists() and time.monotonic() < deadline:
            time.sleep(0.05)
        assert set_started.exists()
        p_redetect2 = subprocess.Popen(["bash", str(GPU_CLI), "--redetect"], env={**env, "DROIDSPACES_GPU_PROBE_BIN": str(all_fail_probe)}, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        p_set2.wait(timeout=10)
        p_redetect2.wait(timeout=10)
        assert p_set2.returncode == 0
        assert p_redetect2.returncode != 0
        assert parse_kv(pf.read_text())["DRIVER_ID"] == "adreno", pf.read_text()
        assert parse_kv(sf.read_text())["PROVIDER"] == "adreno", sf.read_text()

        # =====================================================================
        # P1-1c: gpu-session-exec waits on shared flock -s during active Mali upgrade
        # =====================================================================
        run_cmd(["bash", str(GPU_CLI), "--set-profile", "mali-alhkxsj", "zink"], sp_env)
        upg_in_probe = tmp / "r6-upg-in-probe"
        slow_upg_probe = tmp / "bin/r6-slow-upg-probe"
        slow_upg_probe.write_text(f"""#!/usr/bin/env bash
touch {str(upg_in_probe)!r}
sleep 0.9
exit 0
""")
        slow_upg_probe.chmod(0o755)
        p_upg = subprocess.Popen([
            "bash", str(INSTALL_MESA),
            "--install-mali", "mali-alhkxsj",
            "--debs", str(vk2), str(gl2),
            "--driver-version", "20261218-2", "--allow-unverified-elf",
        ], env={**env, "DROIDSPACES_GPU_PROBE_BIN": str(slow_upg_probe)}, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        deadline = time.monotonic() + 5.0
        while not upg_in_probe.exists() and time.monotonic() < deadline:
            time.sleep(0.05)
        assert upg_in_probe.exists()
        t0 = time.monotonic()
        sess_during = run_cmd(["bash", str(GPU_SESSION), "--print-env"], env)
        elapsed = time.monotonic() - t0
        p_upg.wait(timeout=10)
        assert p_upg.returncode == 0, p_upg.stderr.read()
        assert elapsed >= 0.4, f"P1-1c: gpu-session-exec did not wait for shared lock (elapsed={elapsed:.2f}s)"
        assert "20261218-2" in sess_during.stdout, f"P1-1c: session saw stale/mixed version:\n{sess_during.stdout}"
        # Verify GPU_LOCK_FD is NOT leaked into exec'd desktop session command
        fd_out = run_cmd([
            "bash", str(GPU_SESSION), "--", "python3", "-c",
            "import os; print([int(f) for f in os.listdir('/proc/self/fd') if f.isdigit() and int(f) > 2 and os.path.realpath(f'/proc/self/fd/{f}').endswith('gpu.lock')])",
        ], env).stdout.strip()
        assert fd_out == "[]", f"P1-1c: gpu.lock fd leaked into exec'd process: {fd_out}"

        # =====================================================================
        # P1-2a: Explicit MALI_DEVICE pinning (mali1 pinned even after mali0 appears!)
        # =====================================================================
        (tmp / "dev/mali0").unlink()
        (tmp / "dev/mali1").write_text("")
        run_cmd(["bash", str(GPU_CLI), "--set-profile", "mali-alhkxsj", "zink"], sp_env)
        assert parse_kv(sf.read_text())["MALI_DEVICE"] == "/dev/mali1"
        assert parse_kv(pf.read_text())["MALI_DEVICE"] == "/dev/mali1"

        # Now /dev/mali0 appears alongside /dev/mali1!
        (tmp / "dev/mali0").write_text("")
        pin_log = tmp / "r6-pin.log"
        pin_probe = tmp / "bin/r6-pin-probe"
        pin_probe.write_text(f"""#!/usr/bin/env bash
printf 'mali=%s panvk=%s\\n' "${{DROIDSPACES_PROBE_MALI_DEVICE:-}}" "${{PANVK_KBASE_DEVICE:-}}" >> {str(pin_log)!r}
exit 0
""")
        pin_probe.chmod(0o755)
        vk3, gl3 = tmp / "al_v3_vk.deb", tmp / "al_v3_gl.deb"
        make_alhkxsj_debs(vk3, gl3, version="20261218-3")
        run_cmd([
            "bash", str(INSTALL_MESA),
            "--install-mali", "mali-alhkxsj",
            "--debs", str(vk3), str(gl3),
            "--driver-version", "20261218-3", "--allow-unverified-elf",
        ], {**env, "DROIDSPACES_GPU_PROBE_BIN": str(pin_probe)})
        pin_text = pin_log.read_text()
        assert "mali=/dev/mali1 panvk=/dev/mali1" in pin_text, f"P1-2a: probe did not pin /dev/mali1: {pin_text}"
        assert parse_kv(sf.read_text())["MALI_DEVICE"] == "/dev/mali1"

        # Remove /dev/mali1 (leaving /dev/mali0 present!) -> active upgrade MUST FAIL and roll back!
        (tmp / "dev/mali1").unlink()
        vk4, gl4 = tmp / "al_v4_vk.deb", tmp / "al_v4_gl.deb"
        make_alhkxsj_debs(vk4, gl4, version="20261218-4")
        r_mali1_gone = run_cmd([
            "bash", str(INSTALL_MESA),
            "--install-mali", "mali-alhkxsj",
            "--debs", str(vk4), str(gl4),
            "--driver-version", "20261218-4", "--allow-unverified-elf",
        ], {**env, "DROIDSPACES_GPU_PROBE_BIN": str(pin_probe)}, check=False)
        assert r_mali1_gone.returncode != 0, "P1-2a: upgrade MUST fail when pinned /dev/mali1 is missing even if /dev/mali0 exists"
        assert parse_kv((md / "mali-alhkxsj.manifest").read_text())["DRIVER_VERSION"] == "20261218-3"
        assert parse_kv(sf.read_text())["DRIVER_VERSION"] == "20261218-3"

        # =====================================================================
        # P1-2b: Root desktop-user privilege drop resolution & mock setpriv
        # =====================================================================
        common_sh = TUI_DIR / "lib/gpu-common.sh"
        # Priority 1: DROIDSPACES_GPU_PROBE_USER=root or bogus -> MUST fail closed
        assert run_cmd(["bash", "-c", f'source {str(common_sh)!r}; gpu_resolve_probe_user_for_uid 0'], {**env, "DROIDSPACES_GPU_PROBE_USER": "root"}, check=False).returncode != 0
        assert run_cmd(["bash", "-c", f'source {str(common_sh)!r}; gpu_resolve_probe_user_for_uid 0'], {**env, "DROIDSPACES_GPU_PROBE_USER": "nonexistent_user_r6_xyz"}, check=False).returncode != 0

        # Priority 1 valid numeric UID
        out_uid = run_cmd(["bash", "-c", f'source {str(common_sh)!r}; gpu_resolve_probe_user_for_uid 0 && printf "drop=%s uid=%s cmd=%s\\n" "$GPU_PROBE_DROP_PRIVS" "$GPU_PROBE_UID" "${{GPU_PROBE_PRIV_CMD[*]}}"'], {**env, "DROIDSPACES_GPU_PROBE_USER": "12345"}).stdout.strip()
        assert "drop=true uid=12345" in out_uid and "setpriv" in out_uid and "--clear-groups" in out_uid, out_uid

        # Priority 3: systemd service User=
        svc_file = tmp / "desktop-session.service"
        cur_user = os.environ.get("USER", "nobody")
        if cur_user == "root":
            cur_user = "nobody"
        svc_file.write_text(f"[Service]\nUser={cur_user}\nExecStart=/bin/true\n")
        out_svc = run_cmd(["bash", "-c", f'source {str(common_sh)!r}; gpu_resolve_probe_user_for_uid 0 && printf "user=%s cmd=%s\\n" "$GPU_PROBE_USER" "${{GPU_PROBE_PRIV_CMD[*]}}"'], {**env, "DROIDSPACES_DESKTOP_SERVICE_FILE": str(svc_file)}).stdout.strip()
        assert f"user={cur_user}" in out_svc and f"--reuid={cur_user}" in out_svc and "--init-groups" in out_svc, out_svc

        # Priority 4: selected.conf non-root owner UID (in current test tmp, owned by current non-root user)
        if os.geteuid() != 0:
            clean_p_env = {k: v for k, v in env.items() if k not in ("DROIDSPACES_GPU_PROBE_USER", "DROIDSPACES_DESKTOP_USER", "SUDO_USER")}
            out_owner = run_cmd(["bash", "-c", f'source {str(common_sh)!r}; gpu_resolve_probe_user_for_uid 0 && printf "drop=%s uid=%s\\n" "$GPU_PROBE_DROP_PRIVS" "$GPU_PROBE_UID"'], clean_p_env).stdout.strip()
            assert f"drop=true uid={os.geteuid()}" in out_owner, out_owner

        # Verify mock setpriv wrapper is invoked for both device rw test AND probe exec!
        sp_bin = tmp / "mock_setpriv_bin"
        sp_bin.mkdir()
        sp_log = tmp / "mock_setpriv.log"
        (sp_bin / "setpriv").write_text(f"""#!/usr/bin/env bash
printf '%s\\n' "$*" >> {str(sp_log)!r}
while (($# > 0)); do
    if [[ "$1" == -- ]]; then shift; break; fi
    shift
done
exec "$@"
""")
        (sp_bin / "setpriv").chmod(0o755)
        sp_test_out = run_cmd([
            "bash", "-c",
            f'''set -euo pipefail
            source {str(common_sh)!r}
            gpu_resolve_probe_user_for_uid 0
            gpu_dev_accessible_rw_for_probe {str(tmp / "dev")!r} /dev/mali0
            "${{GPU_PROBE_PRIV_CMD[@]}}" true
            ''',
        ], {**env, "PATH": f"{sp_bin}:{env['PATH']}", "DROIDSPACES_GPU_PROBE_USER": cur_user})
        assert sp_test_out.returncode == 0
        spl = sp_log.read_text()
        assert f"--reuid={cur_user}" in spl and "--init-groups" in spl and "test -r" in spl, spl

        # =====================================================================
        # P1-3a: Strict ICD <-> Provider matching (install-mesa & gpu-init)
        # =====================================================================
        # Alhkxsj deb installed as mali-lfdevs -> MUST FAIL!
        r_mis1 = run_cmd([
            "bash", str(INSTALL_MESA),
            "--install-mali", "mali-lfdevs",
            "--debs", str(vk1), str(gl1),
            "--driver-version", "bad-1", "--allow-unverified-elf",
        ], p_env, check=False)
        assert r_mis1.returncode != 0, "P1-3a: Alhkxsj driver installed as mali-lfdevs must fail"

        # lfdevs tarball installed as mali-alhkxsj -> MUST FAIL!
        lf_tar = tmp / "r6_lf.tar.gz"
        make_lfdevs_tarball(lf_tar)
        r_mis2 = run_cmd([
            "bash", str(INSTALL_MESA),
            "--install-mali", "mali-alhkxsj",
            "--archive", str(lf_tar),
            "--driver-version", "bad-2", "--allow-unverified-elf",
        ], p_env, check=False)
        assert r_mis2.returncode != 0, "P1-3a: lfdevs driver installed as mali-alhkxsj must fail"

        # Hand-crafted mislabeled manifest (mali-lfdevs.manifest -> Alhkxsj kbase ICD) rejected by gpu-init!
        al_icd_file = next((tmp / "opt/droidspaces/gpu/mali-alhkxsj/20261218-3").rglob("panfrost_kbase_icd*.json"))
        al_lib_file = next((tmp / "opt/droidspaces/gpu/mali-alhkxsj/20261218-3").rglob("libvulkan_panfrost_kbase.so"))
        al_prefix = tmp / "opt/droidspaces/gpu/mali-alhkxsj/20261218-3"
        mislabeled_mf = md / "mali-lfdevs.manifest"
        mislabeled_mf.write_text(
            "SCHEMA=1\nDRIVER_ID=mali-lfdevs\nGPU_FAMILY=mali-kbase\nPROVIDER=mali-lfdevs\n"
            "DRIVER_VERSION=fake-1\nARCH=arm64\n"
            f"PREFIX={al_prefix}\nLIB_DIRS={al_lib_file.parent}\n"
            f"ICD_PATH={al_icd_file}\nICD_LIB_PATH={al_lib_file}\n"
            "RENDERERS=zink\nCAPABILITIES=vulkan,zink\nSTATUS=verified\n"
        )
        assert run_cmd(["bash", str(GPU_INIT), "--probe-candidate", "mali-lfdevs", "zink", "none", str(mislabeled_mf), "/dev/mali0"], p_env, check=False).returncode != 0
        # Also test auto first-boot selection rejects mislabeled mali-lfdevs.manifest!
        (md / "mali-alhkxsj.manifest").unlink()
        (md / "adreno.manifest").unlink()
        pf.unlink(missing_ok=True)
        sf.unlink(missing_ok=True)
        (tmp / "run/droidspaces-gpu/attempts").unlink(missing_ok=True)
        assert run_cmd(["bash", str(GPU_INIT)], p_env, check=False).returncode != 0
        assert not sf.exists(), "P1-3a: auto gpu-init must not select mislabeled mali-lfdevs.manifest"

        # Restore valid mali-alhkxsj.manifest for P1-3c
        mislabeled_mf.unlink()
        run_cmd([
            "bash", str(INSTALL_MESA),
            "--install-mali", "mali-alhkxsj",
            "--debs", str(vk1), str(gl1),
            "--driver-version", "20261218-1", "--allow-unverified-elf",
        ], p_env)

        # =====================================================================
        # P1-3b: Strict DRI-dir scoping (zink_dri.so in unrelated dirs MUST NOT declare zink)
        # =====================================================================
        sneaky_tar = tmp / "r6_sneaky_zink.tar.gz"
        lf_icd = {"file_format_version": "1.0.0", "ICD": {"library_path": "libvulkan_panfrost.so", "api_version": "1.3.274"}}
        make_tar_gz(sneaky_tar, {
            "usr/lib/aarch64-linux-gnu/libvulkan_panfrost.so": ELF_AARCH64_VK,
            "usr/share/vulkan/icd.d/panfrost_icd.aarch64.json": json.dumps(lf_icd).encode(),
            "usr/share/doc/zink_dri.so": ELF_AARCH64_NOVK,
            "opt/misc/zink_dri.so": ELF_AARCH64_NOVK,
            "usr/lib/aarch64-linux-gnu/extra/zink_dri.so": ELF_AARCH64_NOVK,
            "usr/lib/aarch64-linux-gnu/dri/sub/zink_dri.so": ELF_AARCH64_NOVK,
            "usr/lib/aarch64-linux-gnu/zink_dri.so": ELF_AARCH64_NOVK,
        })
        run_cmd([
            "bash", str(INSTALL_MESA),
            "--install-mali", "mali-lfdevs",
            "--archive", str(sneaky_tar),
            "--driver-version", "sneaky-1", "--allow-unverified-elf",
        ], p_env)
        sneaky_mf = parse_kv((md / "mali-lfdevs.manifest").read_text())
        assert sneaky_mf["RENDERERS"] == "none", f"P1-3b: sneaky zink_dri.so declared renderers: {sneaky_mf}"
        assert sneaky_mf["CAPABILITIES"] == "vulkan", sneaky_mf

        # =====================================================================
        # P1-3c: Real native Vulkan submit + EGL/GLES two-color draw/readback probe
        # =====================================================================
        fake_cli_bin = tmp / "r6_fake_cli_bin"
        fake_cli_bin.mkdir()
        (fake_cli_bin / "vulkaninfo").write_text("#!/usr/bin/env bash\necho 'GPU0:'\necho 'deviceType = PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU'\necho 'deviceName = Mali-G720'\necho 'driverName = panvk'\n")
        (fake_cli_bin / "vulkaninfo").chmod(0o755)
        (fake_cli_bin / "eglinfo").write_text("#!/usr/bin/env bash\necho 'Surfaceless platform:'\necho 'OpenGL ES profile renderer: zink Vulkan 1.3(Mali-G720 (PANVK))'\n")
        (fake_cli_bin / "eglinfo").chmod(0o755)

        native_lib_dir = tmp / "r6_native_libs"
        native_state_dir = tmp / "r6_native_state"
        compile_mock_gl_vk_libs(native_lib_dir, native_state_dir)

        # Fake vulkaninfo/eglinfo alone WITHOUT working native libs MUST FAIL!
        no_native_env = {k: v for k, v in env.items() if k != "DROIDSPACES_GPU_PROBE_BIN"}
        no_native_env["PATH"] = f"{fake_cli_bin}:{no_native_env['PATH']}"
        no_native_env["LD_LIBRARY_PATH"] = str(tmp / "nonexistent_libs")
        assert run_cmd(["bash", str(GPU_INIT), "--probe-candidate", "mali-alhkxsj", "zink", "none", str(md / "mali-alhkxsj.manifest"), "/dev/mali0"], no_native_env, check=False).returncode != 0

        native_env = {k: v for k, v in env.items() if k != "DROIDSPACES_GPU_PROBE_BIN"}
        native_env["LD_LIBRARY_PATH"] = str(native_lib_dir)

        def set_native_state(vk_m="mali_g720", egl_m="zink_mali", gl_m="ok", fail_dev="0", fail_sub="0"):
            (native_state_dir / "vk_mode").write_text(vk_m)
            (native_state_dir / "egl_mode").write_text(egl_m)
            (native_state_dir / "gl_mode").write_text(gl_m)
            (native_state_dir / "vk_fail_create_device").write_text(fail_dev)
            (native_state_dir / "vk_fail_submit").write_text(fail_sub)
            (native_state_dir / "vk.log").unlink(missing_ok=True)

        cand_cmd = ["bash", str(GPU_INIT), "--probe-candidate", "mali-alhkxsj", "zink", "none", str(md / "mali-alhkxsj.manifest"), "/dev/mali0"]

        # Valid Vulkan submit + valid two-color EGL/GLES draw & readback -> PASSES!
        set_native_state()
        r_ok = run_cmd(cand_cmd, native_env)
        assert "vkQueueSubmit:OK" in (native_state_dir / "vk.log").read_text()
        assert r_ok.returncode == 0

        # vkQueueSubmit returning VK_ERROR_DEVICE_LOST -> MUST FAIL!
        set_native_state(fail_sub="1")
        assert run_cmd(cand_cmd, native_env, check=False).returncode != 0

        # vkCreateDevice failing -> MUST FAIL!
        set_native_state(fail_dev="1")
        assert run_cmd(cand_cmd, native_env, check=False).returncode != 0

        # CPU-only Vulkan device -> MUST FAIL!
        set_native_state(vk_m="cpu_only")
        assert run_cmd(cand_cmd, native_env, check=False).returncode != 0

        # Adreno 740 Vulkan device on mali-kbase -> MUST FAIL!
        set_native_state(vk_m="adreno740")
        assert run_cmd(cand_cmd, native_env, check=False).returncode != 0

        # glReadPixels returning zero color -> MUST FAIL!
        set_native_state(gl_m="zero")
        assert run_cmd(cand_cmd, native_env, check=False).returncode != 0

        # glReadPixels returning static pass1 color (fails pass2) -> MUST FAIL!
        set_native_state(gl_m="static_pass1")
        assert run_cmd(cand_cmd, native_env, check=False).returncode != 0

        # glGetError returning error -> MUST FAIL!
        set_native_state(gl_m="err")
        assert run_cmd(cand_cmd, native_env, check=False).returncode != 0

        # Multi-device EGL (Device #0 software skipped, Device #1 Mali-G925 passes two-color readback) -> PASSES!
        set_native_state(vk_m="mali_g925", egl_m="headless_multi_device", gl_m="ok")
        assert run_cmd(cand_cmd, native_env).returncode == 0


def test_round7_regressions() -> None:
    """Round 7 acceptance fixes:
    - P2-1: gpu_release_lock() must never redirect shell stderr to /dev/null
    - P1-2a: ICD_LIB_PATH missing/deleted & non-exporting ELF parity between init & session
    - P1-2b: Manual MALI_DEVICE=none with only /dev/mali1 agrees across init/session/upgrade
    - P1-3a: Software mode executes native Vulkan/EGL/GLES verification (no return 0 bypass)
    - P1-3b: Active Adreno/system manifest registration probes candidate before committing
    - P2-2: Vulkan probe quiesces before teardown after vkWaitForFences timeout
    """
    with tempfile.TemporaryDirectory(prefix="ds-r7-test-") as td:
        tmp = Path(td)
        env = build_fixture_env(tmp)
        md = tmp / "usr/share/droidspaces/gpu"
        pf = Path(env["DROIDSPACES_GPU_POLICY_FILE"])
        sf = Path(env["DROIDSPACES_GPU_SELECTED_FILE"])
        attempts = tmp / "run/droidspaces-gpu/attempts"

        probe_bin = tmp / "bin/mock-probe"
        probe_log = tmp / "r7-probe.log"
        probe_mode = tmp / "r7-probe-mode"
        create_counting_probe(probe_bin, probe_log, probe_mode)
        probe_mode.write_text("ok")
        p_env = {**env, "DROIDSPACES_GPU_PROBE_BIN": str(probe_bin)}

        def assert_no_host_guard_hit(res: subprocess.CompletedProcess[str]) -> None:
            assert "offline test attempted to invoke host" not in res.stderr, res.stderr

        # Install a valid mali-alhkxsj driver
        vk_deb = tmp / "r7_vk.deb"
        gl_deb = tmp / "r7_gl.deb"
        make_alhkxsj_debs(vk_deb, gl_deb, version="20261218-1")
        r_inst = run_cmd([
            "bash", str(INSTALL_MESA),
            "--install-mali", "mali-alhkxsj",
            "--debs", str(vk_deb), str(gl_deb),
            "--driver-version", "20261218-1", "--allow-unverified-elf",
        ], p_env)
        assert_no_host_guard_hit(r_inst)

        # Only /dev/mali1 exists (no /dev/mali0)
        (tmp / "dev/mali1").write_text("")
        (tmp / "dev/dma_heap/system").write_text("")
        (tmp / "dev/kgsl-3d0").write_text("")

        # =====================================================================
        # P1-2b: Manual MALI_DEVICE=none with only /dev/mali1
        # =====================================================================
        pf.write_text(
            "SCHEMA=1\nMODE=manual\nGPU_FAMILY=mali-kbase\nDRIVER_ID=mali-alhkxsj\n"
            "RENDERER=zink\nMALI_DEVICE=none\n"
        )
        sf.unlink(missing_ok=True)
        attempts.unlink(missing_ok=True)
        # No saved node yet. Even an accessible mali0 is not a verified choice.
        session_cmd = ["bash", str(GPU_SESSION), "--no-drm-capable", "--print-env"]
        (tmp / "dev/mali0").touch()
        missing = run_cmd(session_cmd, p_env, check=False)
        assert missing.returncode != 0 and "gpu-init" in missing.stderr, missing
        assert not sf.exists() and not probe_log.exists()
        (tmp / "dev/mali0").unlink()
        r_init = run_cmd(["bash", str(GPU_INIT)], p_env)
        assert_no_host_guard_hit(r_init)
        sel = parse_kv(sf.read_text())
        assert sel["MALI_DEVICE"] == "/dev/mali1", f"P1-2b init selected wrong mali device: {sel}"

        # Session must resolve /dev/mali1 (NOT /dev/mali0)
        r_sess = run_cmd(["bash", str(GPU_SESSION), "--no-drm-capable", "--print-env"], p_env)
        assert_no_host_guard_hit(r_sess)
        assert "export PANVK_KBASE_DEVICE=/dev/mali1" in r_sess.stdout, r_sess.stdout
        assert "export ANLAND_MALI_DEVICE=/dev/mali1" in r_sess.stdout, r_sess.stdout
        assert "/dev/mali0" not in r_sess.stdout, r_sess.stdout

        # Active Mali upgrade must probe /dev/mali1 (capture DROIDSPACES_PROBE_MALI_DEVICE)
        cap_probe = tmp / "bin/cap-probe"
        cap_log = tmp / "r7-cap-mali.log"
        cap_probe.write_text(
            f"#!/usr/bin/env bash\nprintf '%s\\n' \"${{DROIDSPACES_PROBE_MALI_DEVICE:-}}\" >> {str(cap_log)!r}\nexit 0\n",
            encoding="utf-8",
        )
        cap_probe.chmod(0o755)
        cap_env = {**env, "DROIDSPACES_GPU_PROBE_BIN": str(cap_probe)}
        vk_deb2 = tmp / "r7_vk2.deb"
        gl_deb2 = tmp / "r7_gl2.deb"
        make_alhkxsj_debs(vk_deb2, gl_deb2, version="20261218-2")
        r_upg = run_cmd([
            "bash", str(INSTALL_MESA),
            "--install-mali", "mali-alhkxsj",
            "--debs", str(vk_deb2), str(gl_deb2),
            "--driver-version", "20261218-2", "--allow-unverified-elf",
        ], cap_env)
        assert_no_host_guard_hit(r_upg)
        assert cap_log.read_text().strip().splitlines()[-1] == "/dev/mali1", cap_log.read_text()

        # An active install can precede gpu-init. Persist the node it probed so
        # a direct session uses exactly that node even if mali0 appears later.
        sf.unlink()
        cap_log.unlink()
        policy_before = pf.read_bytes()
        manifest_before = (md / "mali-alhkxsj.manifest").read_bytes()
        failed = run_cmd(r_upg.args, {**cap_env, "DROIDSPACES_GPU_PROBE_BIN": "/bin/false"}, check=False)
        assert failed.returncode != 0 and not sf.exists()
        assert (md / "mali-alhkxsj.manifest").read_bytes() == manifest_before
        run_cmd(r_upg.args, cap_env)
        assert pf.read_bytes() == policy_before
        saved = parse_kv(sf.read_text())
        assert saved["MODE"] == "manual" and saved["MALI_DEVICE"] == "/dev/mali1"
        assert saved["DRIVER_VERSION"] == "20261218-2"
        assert saved["MANIFEST_SHA256"] == hashlib.sha256((md / "mali-alhkxsj.manifest").read_bytes()).hexdigest()
        (tmp / "dev/mali0").touch()
        direct = run_cmd(session_cmd, cap_env)
        assert "export ANLAND_MALI_DEVICE=/dev/mali1" in direct.stdout, direct.stdout
        assert "export PANVK_KBASE_DEVICE=/dev/mali1" in direct.stdout, direct.stdout
        run_cmd(["bash", str(GPU_INIT)], cap_env)
        assert cap_log.read_text().splitlines() == ["/dev/mali1"]
        (tmp / "dev/mali0").unlink()

        # =====================================================================
        # P2-1: gpu_release_lock() must NOT silence stderr of exec'd command
        # =====================================================================
        r_err = run_cmd([
            "bash", str(GPU_SESSION), "--no-drm-capable", "--",
            "bash", "-c", "echo stderr-alive >&2",
        ], p_env)
        assert_no_host_guard_hit(r_err)
        assert "stderr-alive" in r_err.stderr, f"P2-1: stderr was silenced! stderr={r_err.stderr!r}"

        # Also test direct gpu_acquire_shared_lock + gpu_release_lock in subshell
        common_sh = TUI_DIR / "lib/gpu-common.sh"
        r_fd = run_cmd([
            "bash", "-c",
            f'set -euo pipefail; source {str(common_sh)!r}; gpu_acquire_shared_lock 5; gpu_release_lock; echo after-release >&2',
        ], p_env)
        assert "after-release" in r_fd.stderr, f"P2-1: direct release silenced stderr! {r_fd.stderr!r}"

        # =====================================================================
        # P1-2a: Missing/deleted ICD_LIB_PATH & non-exporting ELF parity
        # =====================================================================
        al_mf = md / "mali-alhkxsj.manifest"
        orig_al_mf_text = al_mf.read_text()
        no_lib_text = "\n".join(
            line for line in orig_al_mf_text.splitlines()
            if not line.startswith("ICD_LIB_PATH=")
        ) + "\n"
        al_mf.write_text(no_lib_text)
        # Session must fail when ICD_LIB_PATH is deleted
        r_s_nolib = run_cmd(["bash", str(GPU_SESSION), "--no-drm-capable", "--print-env"], p_env, check=False)
        assert r_s_nolib.returncode != 0, "P1-2a: gpu-session-exec must fail without ICD_LIB_PATH"
        # --probe-candidate must fail
        r_pc_nolib = run_cmd(["bash", str(GPU_INIT), "--probe-candidate", "mali-alhkxsj", "zink", "none", str(al_mf), "/dev/mali1"], p_env, check=False)
        assert r_pc_nolib.returncode != 0, "P1-2a: --probe-candidate must fail without ICD_LIB_PATH"
        # Manual init must fail
        sf.unlink(missing_ok=True)
        r_m_nolib = run_cmd(["bash", str(GPU_INIT), "--force-redetect"], p_env, check=False)
        assert r_m_nolib.returncode != 0, "P1-2a: manual gpu-init must fail without ICD_LIB_PATH"
        # Auto init must fail
        pf.write_text("SCHEMA=1\nMODE=auto\n")
        attempts.unlink(missing_ok=True)
        r_a_nolib = run_cmd(["bash", str(GPU_INIT), "--force-redetect"], p_env, check=False)
        assert r_a_nolib.returncode != 0, "P1-2a: auto gpu-init must fail without ICD_LIB_PATH"

        # Non-exporting ELF referenced by ICD manifest must fail in gpu-init directly
        novk_dir = tmp / "novk_icd"
        novk_dir.mkdir()
        novk_so = novk_dir / "libvulkan_panfrost_kbase.so"
        novk_so.write_bytes(ELF_AARCH64_NOVK)
        novk_json = novk_dir / "panfrost_kbase_icd.aarch64.json"
        novk_json.write_text(json.dumps({"file_format_version": "1.0.0", "ICD": {"library_path": str(novk_so), "api_version": "1.3.290"}}))
        novk_mf = tmp / "novk.manifest"
        novk_mf.write_text(
            "SCHEMA=1\nDRIVER_ID=mali-alhkxsj\nGPU_FAMILY=mali-kbase\nPROVIDER=mali-alhkxsj\n"
            f"DRIVER_VERSION=1.0\nARCH=arm64\nPREFIX={novk_dir}\nLIB_DIRS={novk_dir}\n"
            f"ICD_PATH={novk_json}\nICD_LIB_PATH={novk_so}\nRENDERERS=zink\nCAPABILITIES=vulkan,zink\nSTATUS=verified\n"
        )
        r_novk = run_cmd(["bash", str(GPU_INIT), "--probe-candidate", "mali-alhkxsj", "zink", "none", str(novk_mf), "/dev/mali1"], p_env, check=False)
        assert r_novk.returncode != 0, "P1-2a: gpu-init must reject ICD ELF missing vk_icdGetInstanceProcAddr"

        # Restore original manifest
        al_mf.write_text(orig_al_mf_text)

        # ICD_LIB_PATH set without ICD_PATH must fail in both init and session
        only_lib_mf = tmp / "only_lib.manifest"
        only_lib_mf.write_text(
            "SCHEMA=1\nDRIVER_ID=software\nGPU_FAMILY=software\nPROVIDER=software\n"
            f"DRIVER_VERSION=1.0\nARCH=arm64\nPREFIX=/usr\nLIB_DIRS={novk_dir}\n"
            f"ICD_PATH=\nICD_LIB_PATH={novk_so}\nRENDERERS=llvmpipe\nCAPABILITIES=software\nSTATUS=verified\n"
        )
        assert run_cmd(["bash", str(GPU_INIT), "--probe-candidate", "software", "llvmpipe", "none", str(only_lib_mf), "none"], p_env, check=False).returncode != 0

        # =====================================================================
        # P1-3a: Software mode runs native Vulkan/EGL/GLES verification
        # =====================================================================
        native_lib_dir = tmp / "r7_native_libs"
        native_state_dir = tmp / "r7_native_state"
        compile_mock_gl_vk_libs(native_lib_dir, native_state_dir)

        def set_r7_native(vk_m="cpu_only", egl_m="llvmpipe", gl_m="ok", fail_wait="0"):
            (native_state_dir / "vk_mode").write_text(vk_m)
            (native_state_dir / "egl_mode").write_text(egl_m)
            (native_state_dir / "gl_mode").write_text(gl_m)
            (native_state_dir / "vk_fail_create_device").write_text("0")
            (native_state_dir / "vk_fail_submit").write_text("0")
            (native_state_dir / "vk_fail_wait").write_text(fail_wait)
            (native_state_dir / "vk.log").unlink(missing_ok=True)

        sw_dir = tmp / "sw_icd"
        sw_dir.mkdir()
        sw_so = sw_dir / "libvulkan_lvp.so"
        sw_so.write_bytes(ELF_AARCH64_VK)
        sw_json = sw_dir / "lvp_icd.aarch64.json"
        sw_json.write_text(json.dumps({"file_format_version": "1.0.0", "ICD": {"library_path": str(sw_so), "api_version": "1.3.290"}}))
        sw_mf = md / "software.manifest"
        sw_mf.write_text(
            "SCHEMA=1\nDRIVER_ID=software\nGPU_FAMILY=software\nPROVIDER=software\n"
            f"DRIVER_VERSION=system\nARCH=arm64\nPREFIX=/usr\nLIB_DIRS={sw_dir}\n"
            f"ICD_PATH={sw_json}\nICD_LIB_PATH={sw_so}\n"
            "RENDERERS=llvmpipe,softpipe\nCAPABILITIES=software,llvmpipe,softpipe\nSTATUS=verified\n"
        )

        # Missing native libs -> MUST FAIL (no return 0 bypass!)
        sw_no_lib_env = {k: v for k, v in env.items() if k != "DROIDSPACES_GPU_PROBE_BIN"}
        sw_no_lib_env["LD_LIBRARY_PATH"] = str(tmp / "nonexistent_libs")
        r_sw_miss = run_cmd(["bash", str(GPU_INIT), "--probe-candidate", "software", "llvmpipe", "none", str(sw_mf), "none"], sw_no_lib_env, check=False)
        assert r_sw_miss.returncode != 0, "P1-3a: software mode must fail when native libs cannot load"

        sw_nat_env = {k: v for k, v in env.items() if k != "DROIDSPACES_GPU_PROBE_BIN"}
        sw_nat_env["LD_LIBRARY_PATH"] = str(native_lib_dir)

        # Working software Vulkan (CPU) + working llvmpipe EGL/GLES -> PASSES!
        set_r7_native(vk_m="cpu_only", egl_m="llvmpipe", gl_m="ok")
        r_sw_ok = run_cmd(["bash", str(GPU_INIT), "--probe-candidate", "software", "llvmpipe", "none", str(sw_mf), "none"], sw_nat_env)
        assert r_sw_ok.returncode == 0
        assert "vkQueueSubmit:OK" in (native_state_dir / "vk.log").read_text()

        # egl_mode=fail -> MUST FAIL!
        set_r7_native(vk_m="cpu_only", egl_m="fail", gl_m="ok")
        assert run_cmd(["bash", str(GPU_INIT), "--probe-candidate", "software", "llvmpipe", "none", str(sw_mf), "none"], sw_nat_env, check=False).returncode != 0

        # Hardware-only Vulkan device on software mode -> MUST FAIL!
        set_r7_native(vk_m="mali_g720", egl_m="llvmpipe", gl_m="ok")
        assert run_cmd(["bash", str(GPU_INIT), "--probe-candidate", "software", "llvmpipe", "none", str(sw_mf), "none"], sw_nat_env, check=False).returncode != 0

        # softpipe renderer requires softpipe (not llvmpipe)
        set_r7_native(vk_m="cpu_only", egl_m="llvmpipe", gl_m="ok")
        assert run_cmd(["bash", str(GPU_INIT), "--probe-candidate", "software", "softpipe", "none", str(sw_mf), "none"], sw_nat_env, check=False).returncode != 0
        set_r7_native(vk_m="cpu_only", egl_m="softpipe", gl_m="ok")
        assert run_cmd(["bash", str(GPU_INIT), "--probe-candidate", "software", "softpipe", "none", str(sw_mf), "none"], sw_nat_env).returncode == 0

        # =====================================================================
        # P2-2: Vulkan teardown ordering after vkWaitForFences timeout
        # =====================================================================
        hw_cand_cmd = ["bash", str(GPU_INIT), "--probe-candidate", "mali-alhkxsj", "zink", "none", str(al_mf), "/dev/mali1"]

        # Case 1: timeout then vkDeviceWaitIdle succeeds -> destroy in valid order
        set_r7_native(vk_m="mali_g720", egl_m="zink_mali", gl_m="ok", fail_wait="timeout_quiesce")
        r_to_ok = run_cmd(hw_cand_cmd, sw_nat_env, check=False)
        assert r_to_ok.returncode != 0, "P2-2: fence timeout must fail probe"
        events1 = (native_state_dir / "vk.log").read_text().splitlines()
        assert "vkWaitForFences:TIMEOUT" in events1, events1
        order_expected = [
            "vkDeviceWaitIdle:OK",
            "vkDestroyFence",
            "vkFreeCommandBuffers",
            "vkDestroyCommandPool",
            "vkDestroyDevice",
            "vkDestroyInstance",
        ]
        idxs = [events1.index(ev) for ev in order_expected]
        assert idxs == sorted(idxs), f"P2-2: invalid teardown order: {events1}"

        # Case 2: timeout then vkDeviceWaitIdle stays busy -> DO NOT destroy in-flight handles!
        set_r7_native(vk_m="mali_g720", egl_m="zink_mali", gl_m="ok", fail_wait="timeout_stuck")
        r_to_stuck = run_cmd(hw_cand_cmd, sw_nat_env, check=False)
        assert r_to_stuck.returncode != 0, "P2-2: stuck fence timeout must fail probe"
        assert "SyntaxWarning" not in r_to_stuck.stderr, r_to_stuck.stderr
        assert "failed to quiesce" in r_to_stuck.stderr, r_to_stuck.stderr
        events2 = (native_state_dir / "vk.log").read_text().splitlines()
        assert "vkWaitForFences:TIMEOUT" in events2 and "vkDeviceWaitIdle:TIMEOUT" in events2, events2
        for forbidden in ("vkDestroyFence", "vkFreeCommandBuffers", "vkDestroyCommandPool", "vkDestroyDevice", "vkDestroyInstance"):
            assert forbidden not in events2, f"P2-2: destroyed in-flight handle ({forbidden}): {events2}"

        # =====================================================================
        # P1-3b: Active Adreno manifest registration probes & rolls back on failure
        # =====================================================================
        ad_mf = md / "adreno.manifest"
        old_ad_mf = (
            "SCHEMA=1\nDRIVER_ID=adreno\nGPU_FAMILY=adreno-kgsl\nPROVIDER=adreno\n"
            "DRIVER_VERSION=25.1.0\nARCH=arm64\nDISTRO=system\n"
            "SOURCE_REPO=system\nSOURCE_REF=system\nSOURCE_SHA256=local\n"
            "PREFIX=/usr\nLIB_DIRS=/usr/lib\nDRI_DIRS=/usr/lib/dri\n"
            "EGL_VENDOR_DIR=\nGBM_BACKENDS_PATH=\nICD_PATH=\nICD_LIB_PATH=\n"
            "RENDERERS=kgsl,zink\nCAPABILITIES=kgsl,turnip,zink\nSTATUS=verified\n"
        )
        old_sel = (
            "SCHEMA=1\nMODE=auto\nGPU_FAMILY=adreno-kgsl\nPROVIDER=adreno\n"
            "RENDERER=kgsl\nDRIVER_VERSION=25.1.0\nDRM_RENDER_NODE=none\nMALI_DEVICE=none\n"
        )
        pf.write_text("SCHEMA=1\nMODE=auto\n")
        ad_mf.write_text(old_ad_mf)
        sf.write_text(old_sel)

        fail_probe_env = {**env, "DROIDSPACES_GPU_PROBE_BIN": str(probe_bin)}
        probe_mode.write_text("fail")
        r_ad_fail = run_cmd([
            "bash", str(INSTALL_MESA),
            "--register-adreno-manifest",
            "--driver-version", "25.9.0",
        ], fail_probe_env, check=False)
        assert_no_host_guard_hit(r_ad_fail)
        assert r_ad_fail.returncode != 0, "P1-3b: failing active Adreno registration must fail non-zero"
        assert ad_mf.read_text() == old_ad_mf, "P1-3b: adreno.manifest was not rolled back!"
        assert sf.read_text() == old_sel, "P1-3b: selected.conf was not rolled back!"
        assert not list(md.glob("adreno.manifest.candidate.*")), "P1-3b: candidate manifest leaked!"


def test_round8_regressions() -> None:
    """Round 8 acceptance regressions:
    - P1-1a: active upgrade Mali 1.0 -> 2.0 + --restore-previous (and double toggle)
             including stale gpu.conf.prev from an earlier adreno switch
    - P1-1b: Mali 1.0 active -> switch to software -> upgrade unselected Mali to 2.0 -> --restore-previous
    - P1-1c: unrecoverable restore refusals (missing 1.0 prefix, manifest.prev version gap, failing probe)
    - P1-3a: failing probe rejects --set-profile software and legacy --set software entries with rollback
    - P1-3b: software.manifest missing ICD_LIB_PATH fails closed on legacy software entries
    - Host env allowlist isolation check
    """
    # Host env allowlist check
    injected = {
        "KDE_FULL_SESSION": "true",
        "DESKTOP_SESSION": "plasma",
        "DBUS_SESSION_BUS_ADDRESS": "unix:path=/tmp/fake-host-dbus",
        "QT_IM_MODULE": "fcitx",
        "DXVK_ASYNC": "1",
        "LD_LIBRARY_PATH": "/tmp/fake-host-libs",
    }
    saved = {k: os.environ.get(k) for k in injected}
    try:
        os.environ.update(injected)
        with tempfile.TemporaryDirectory(prefix="ds-r8-env-") as env_td:
            fenv = build_fixture_env(Path(env_td))
            for k in injected:
                assert k not in fenv, f"Host env leak detected in build_fixture_env: {k}={fenv.get(k)!r}"
    finally:
        for k, v in saved.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v

    with tempfile.TemporaryDirectory(prefix="ds-r8-test-") as td:
        tmp = Path(td)
        env = build_fixture_env(tmp)
        md = tmp / "usr/share/droidspaces/gpu"
        pf = Path(env["DROIDSPACES_GPU_POLICY_FILE"])
        sf = Path(env["DROIDSPACES_GPU_SELECTED_FILE"])
        prefix_root = Path(env["DROIDSPACES_GPU_PREFIX_ROOT"])
        env_file = tmp / "etc/environment"
        desktop_cfg = tmp / "etc/droidspaces-desktop.conf"
        op_dir = tmp / "var/lib/droidspaces-tui/operations"
        dri_dir = tmp / "usr/lib/aarch64-linux-gnu/dri"
        sw_icd_dir = tmp / "sw_icd"
        for d in (op_dir, dri_dir, sw_icd_dir):
            d.mkdir(parents=True, exist_ok=True)
        (dri_dir / "swrast_dri.so").write_bytes(ELF_AARCH64_NOVK)
        sw_so = sw_icd_dir / "libvulkan_lvp.so"
        sw_so.write_bytes(ELF_AARCH64_VK)
        sw_json = sw_icd_dir / "lvp_icd.aarch64.json"
        sw_json.write_text(json.dumps({
            "file_format_version": "1.0.0",
            "ICD": {"library_path": str(sw_so), "api_version": "1.3.290"},
        }))
        desktop_cfg.write_text("DESKTOP=niri\nDISPLAY_BACKEND=anland-wayland\n")
        env_file.write_text("PATH=/usr/local/bin:/usr/bin:/bin\n")

        (tmp / "dev/mali0").write_text("")
        (tmp / "dev/kgsl-3d0").write_text("")
        (tmp / "dev/dma_heap/system").write_text("")

        probe_bin = tmp / "bin/mock-probe"
        probe_log = tmp / "r8-probe.log"
        probe_mode = tmp / "r8-probe-mode"
        create_counting_probe(probe_bin, probe_log, probe_mode)
        probe_mode.write_text("ok")

        r8_env = {
            **env,
            "DROIDSPACES_GPU_PROBE_BIN": str(probe_bin),
            "DROIDSPACES_GPU_ENV_FILE": str(env_file),
            "DROIDSPACES_DESKTOP_CONFIG": str(desktop_cfg),
            "DROIDSPACES_OPERATION_DIR": str(op_dir),
            "DROIDSPACES_GPU_DRI_DIR": str(dri_dir),
        }

        def assert_no_host_guard_hit(res: subprocess.CompletedProcess[str]) -> None:
            assert "offline test attempted to invoke host" not in res.stderr, res.stderr

        # Seed Adreno + software manifests
        ad_mf = md / "adreno.manifest"
        ad_mf.write_text(
            "SCHEMA=1\nDRIVER_ID=adreno\nGPU_FAMILY=adreno-kgsl\nPROVIDER=adreno\n"
            "DRIVER_VERSION=25.0.0\nARCH=arm64\nDISTRO=system\n"
            "SOURCE_REPO=system\nSOURCE_REF=system\nSOURCE_SHA256=local\n"
            "PREFIX=/usr\nLIB_DIRS=/usr/lib\nDRI_DIRS=/usr/lib/dri\n"
            "EGL_VENDOR_DIR=\nGBM_BACKENDS_PATH=\nICD_PATH=\nICD_LIB_PATH=\n"
            "RENDERERS=kgsl,zink\nCAPABILITIES=kgsl,turnip,zink\nSTATUS=verified\n"
        )
        sw_mf = md / "software.manifest"
        sw_mf_valid = (
            "SCHEMA=1\nDRIVER_ID=software\nGPU_FAMILY=software\nPROVIDER=software\n"
            f"DRIVER_VERSION=system\nARCH=arm64\nDISTRO=system\n"
            f"SOURCE_REPO=system\nSOURCE_REF=system\nSOURCE_SHA256=local\n"
            f"PREFIX=/usr\nLIB_DIRS={sw_icd_dir}\nDRI_DIRS={dri_dir}\n"
            f"EGL_VENDOR_DIR=\nGBM_BACKENDS_PATH=\nICD_PATH={sw_json}\nICD_LIB_PATH={sw_so}\n"
            "RENDERERS=llvmpipe,softpipe\nCAPABILITIES=software,llvmpipe,softpipe\nSTATUS=verified\n"
        )
        sw_mf.write_text(sw_mf_valid)

        def install_mali(ver: str) -> None:
            vk = tmp / f"r8_vk_{ver}.deb"
            gl = tmp / f"r8_gl_{ver}.deb"
            make_alhkxsj_debs(vk, gl, version=ver)
            r = run_cmd([
                "bash", str(INSTALL_MESA),
                "--install-mali", "mali-alhkxsj",
                "--debs", str(vk), str(gl),
                "--driver-version", ver, "--allow-unverified-elf",
            ], r8_env)
            assert_no_host_guard_hit(r)

        al_mf = md / "mali-alhkxsj.manifest"
        install_mali("1.0")

        # =====================================================================
        # P1-1a: adreno -> switch mali 1.0 -> active upgrade 1.0 -> 2.0
        #        -> --restore-previous -> double toggle back to 2.0
        # =====================================================================
        r = run_cmd(["bash", str(GPU_CLI), "--set-profile", "adreno", "kgsl"], r8_env)
        assert_no_host_guard_hit(r)
        r = run_cmd(["bash", str(GPU_CLI), "--set-profile", "mali-alhkxsj", "zink"], r8_env)
        assert_no_host_guard_hit(r)
        # Confirm gpu.conf.prev was originally adreno before the active upgrade
        assert parse_kv(Path(f"{pf}.prev").read_text())["DRIVER_ID"] == "adreno"

        install_mali("2.0")
        # Active upgrade must have synchronized gpu.conf.prev to mali-alhkxsj
        assert parse_kv(Path(f"{pf}.prev").read_text())["DRIVER_ID"] == "mali-alhkxsj"
        assert parse_kv(al_mf.read_text())["DRIVER_VERSION"] == "2.0"
        assert parse_kv(sf.read_text())["DRIVER_VERSION"] == "2.0"

        r_rest1 = run_cmd(["bash", str(GPU_CLI), "--restore-previous"], r8_env)
        assert_no_host_guard_hit(r_rest1)
        assert parse_kv(al_mf.read_text())["DRIVER_VERSION"] == "1.0"
        assert parse_kv(sf.read_text())["DRIVER_VERSION"] == "1.0"
        assert parse_kv(pf.read_text())["DRIVER_ID"] == "mali-alhkxsj"
        r_sess1 = run_cmd(["bash", str(GPU_SESSION), "--no-drm-capable", "--print-env"], r8_env)
        assert_no_host_guard_hit(r_sess1)
        assert f"/mali-alhkxsj/1.0" in r_sess1.stdout, r_sess1.stdout

        # Double restore toggles back cleanly to 2.0
        r_rest2 = run_cmd(["bash", str(GPU_CLI), "--restore-previous"], r8_env)
        assert_no_host_guard_hit(r_rest2)
        assert parse_kv(al_mf.read_text())["DRIVER_VERSION"] == "2.0"
        assert parse_kv(sf.read_text())["DRIVER_VERSION"] == "2.0"
        assert parse_kv(pf.read_text())["DRIVER_ID"] == "mali-alhkxsj"
        r_sess2 = run_cmd(["bash", str(GPU_SESSION), "--no-drm-capable", "--print-env"], r8_env)
        assert_no_host_guard_hit(r_sess2)
        assert f"/mali-alhkxsj/2.0" in r_sess2.stdout, r_sess2.stdout

        # =====================================================================
        # P1-1b: Mali 1.0 active -> switch to software -> upgrade unselected Mali to 2.0
        #        -> --restore-previous -> all match 1.0
        # =====================================================================
        r = run_cmd(["bash", str(GPU_CLI), "--restore-previous"], r8_env)
        assert_no_host_guard_hit(r)
        assert parse_kv(sf.read_text())["DRIVER_VERSION"] == "1.0"
        r = run_cmd(["bash", str(GPU_CLI), "--set-profile", "software", "llvmpipe"], r8_env)
        assert_no_host_guard_hit(r)
        assert parse_kv(sf.read_text())["PROVIDER"] == "software"
        install_mali("2.0")
        assert parse_kv(al_mf.read_text())["DRIVER_VERSION"] == "2.0"

        r_rest_b = run_cmd(["bash", str(GPU_CLI), "--restore-previous"], r8_env)
        assert_no_host_guard_hit(r_rest_b)
        assert parse_kv(al_mf.read_text())["DRIVER_VERSION"] == "1.0"
        assert parse_kv(sf.read_text())["PROVIDER"] == "mali-alhkxsj"
        assert parse_kv(sf.read_text())["DRIVER_VERSION"] == "1.0"
        assert parse_kv(pf.read_text())["DRIVER_ID"] == "mali-alhkxsj"
        r_sess_b = run_cmd(["bash", str(GPU_SESSION), "--no-drm-capable", "--print-env"], r8_env)
        assert_no_host_guard_hit(r_sess_b)
        assert "/mali-alhkxsj/1.0" in r_sess_b.stdout, r_sess_b.stdout

        # =====================================================================
        # P1-1c: Unrecoverable restore refusals preserve current working config
        # =====================================================================
        # Case 3: guaranteed-fail probe refuses restore back to software
        cur_pf, cur_sf, cur_al = pf.read_text(), sf.read_text(), al_mf.read_text()
        probe_mode.write_text("fail")
        r_fail_probe = run_cmd(["bash", str(GPU_CLI), "--restore-previous"], r8_env, check=False)
        assert_no_host_guard_hit(r_fail_probe)
        assert r_fail_probe.returncode != 0, "P1-1c case 3: failing probe must refuse --restore-previous"
        assert pf.read_text() == cur_pf and sf.read_text() == cur_sf and al_mf.read_text() == cur_al
        probe_mode.write_text("ok")

        # Case 2: Mali 1.0 active -> switch software -> upgrade unselected Mali 2.0 -> 3.0
        #         (manifest.prev is 2.0, not 1.0) -> --restore-previous MUST fail closed
        r = run_cmd(["bash", str(GPU_CLI), "--set-profile", "software", "llvmpipe"], r8_env)
        assert_no_host_guard_hit(r)
        install_mali("2.0")
        install_mali("3.0")
        assert parse_kv(Path(f"{al_mf}.prev").read_text())["DRIVER_VERSION"] == "2.0"
        cur_pf, cur_sf, cur_al = pf.read_text(), sf.read_text(), al_mf.read_text()
        r_gap = run_cmd(["bash", str(GPU_CLI), "--restore-previous"], r8_env, check=False)
        assert_no_host_guard_hit(r_gap)
        assert r_gap.returncode != 0, "P1-1c case 2: manifest.prev version gap must refuse --restore-previous"
        assert pf.read_text() == cur_pf and sf.read_text() == cur_sf and al_mf.read_text() == cur_al

        # Case 1: Delete 1.0 prefix while sf.prev=1.0 and mf.prev=1.0 -> MUST fail closed
        r = run_cmd(["bash", str(GPU_CLI), "--set-profile", "mali-alhkxsj", "zink"], r8_env)
        assert_no_host_guard_hit(r)
        install_mali("4.0")
        shutil.rmtree(prefix_root / "mali-alhkxsj/3.0")
        cur_pf, cur_sf, cur_al = pf.read_text(), sf.read_text(), al_mf.read_text()
        r_del = run_cmd(["bash", str(GPU_CLI), "--restore-previous"], r8_env, check=False)
        assert_no_host_guard_hit(r_del)
        assert r_del.returncode != 0, "P1-1c case 1: missing previous prefix must refuse --restore-previous"
        assert pf.read_text() == cur_pf and sf.read_text() == cur_sf and al_mf.read_text() == cur_al

        # =====================================================================
        # P1-3a: Guaranteed-fail probe rejects ALL software entries with rollback
        # =====================================================================
        orig_env_txt = "PATH=/usr/local/bin:/usr/bin:/bin\nGALLIUM_DRIVER=zink\n"
        env_file.write_text(orig_env_txt)
        probe_mode.write_text("fail")
        for args in (
            ["--set-profile", "software", "llvmpipe"],
            ["--set", "opengl", "llvmpipe"],
            ["--set", "opengl", "softpipe"],
            ["--set", "vulkan", "lavapipe", str(sw_json)],
        ):
            probe_log.unlink(missing_ok=True)
            res = run_cmd(["bash", str(GPU_CLI), *args], r8_env, check=False)
            assert_no_host_guard_hit(res)
            assert res.returncode != 0, f"P1-3a: {args} must fail under failing probe"
            assert probe_log.is_file() and probe_log.read_text().strip(), f"P1-3a: {args} did not invoke probe"
            assert env_file.read_text() == orig_env_txt, f"P1-3a: {args} failed to roll back GPU_ENV_FILE"
            assert pf.read_text() == cur_pf, f"P1-3a: {args} failed to preserve gpu.conf"
            assert sf.read_text() == cur_sf, f"P1-3a: {args} failed to preserve selected.conf"

        # =====================================================================
        # P1-3b: software.manifest missing ICD_LIB_PATH fails closed on legacy entries
        # =====================================================================
        probe_mode.write_text("ok")
        broken_sw_mf = "\n".join(
            line for line in sw_mf_valid.splitlines()
            if not line.startswith("ICD_LIB_PATH=")
        ) + "\n"
        sw_mf.write_text(broken_sw_mf)
        for args in (
            ["--set", "opengl", "llvmpipe"],
            ["--set", "opengl", "softpipe"],
            ["--set", "vulkan", "lavapipe"],
        ):
            res = run_cmd(["bash", str(GPU_CLI), *args], r8_env, check=False)
            assert_no_host_guard_hit(res)
            assert res.returncode != 0, f"P1-3b: {args} must fail closed when software.manifest lacks ICD_LIB_PATH"
            assert env_file.read_text() == orig_env_txt, f"P1-3b: {args} failed to preserve GPU_ENV_FILE"
            assert pf.read_text() == cur_pf, f"P1-3b: {args} failed to preserve gpu.conf"
            assert sf.read_text() == cur_sf, f"P1-3b: {args} failed to preserve selected.conf"
            assert sw_mf.read_text() == broken_sw_mf, f"P1-3b: {args} must not silently overwrite broken software.manifest"

        # Also verify direct gpu_sync_universal_profile vulkan lavapipe "" fails closed without overwriting
        r_direct_lvp = run_cmd([
            "bash", "-c",
            f'source {str(GPU_CLI)!r}; gpu_sync_universal_profile vulkan lavapipe ""',
        ], r8_env, check=False)
        assert_no_host_guard_hit(r_direct_lvp)
        assert r_direct_lvp.returncode != 0, "P1-3b: gpu_sync_universal_profile vulkan lavapipe must fail closed"
        assert sw_mf.read_text() == broken_sw_mf, "P1-3b: must not silently overwrite broken software.manifest"
        assert pf.read_text() == cur_pf and sf.read_text() == cur_sf


def test_round9_regressions() -> None:
    """Round 9 acceptance regressions:
    - P1a: Reject incomplete Mali backup on /dev/mali1-only device (no silent device rediscovery)
    - P1b: Enforce policy-vs-selected consistency (GPU_FAMILY, RENDERER, MALI_DEVICE, DRM_RENDER_NODE, inherit)
           and reject missing DRM_RENDER_NODE for drm backups
    - P2: Distinguish manifest identity beyond DRIVER_VERSION via MANIFEST_SHA256 (Lavapipe A <-> B restore toggle,
          tampered software.manifest.prev rejected, and gpu-init re-probes on same-version SHA mismatch)
    """
    with tempfile.TemporaryDirectory(prefix="ds-r9-test-") as td:
        tmp = Path(td)
        env = build_fixture_env(tmp)
        md = tmp / "usr/share/droidspaces/gpu"
        pf = Path(env["DROIDSPACES_GPU_POLICY_FILE"])
        sf = Path(env["DROIDSPACES_GPU_SELECTED_FILE"])
        env_file = tmp / "etc/environment"
        desktop_cfg = tmp / "etc/droidspaces-desktop.conf"
        op_dir = tmp / "var/lib/droidspaces-tui/operations"
        dri_dir = tmp / "usr/lib/aarch64-linux-gnu/dri"
        sw_icd_a_dir = tmp / "sw_icd_a"
        sw_icd_b_dir = tmp / "sw_icd_b"
        for d in (op_dir, dri_dir, sw_icd_a_dir, sw_icd_b_dir):
            d.mkdir(parents=True, exist_ok=True)
        (dri_dir / "swrast_dri.so").write_bytes(ELF_AARCH64_NOVK)
        desktop_cfg.write_text("DESKTOP=niri\nDISPLAY_BACKEND=anland-wayland\n")
        env_file.write_text("PATH=/usr/local/bin:/usr/bin:/bin\n")

        # Device has ONLY /dev/mali1 (no /dev/mali0)
        (tmp / "dev/mali1").write_text("")
        (tmp / "dev/dma_heap/system").write_text("")

        probe_bin = tmp / "bin/mock-probe"
        probe_log = tmp / "r9-probe.log"
        probe_mode = tmp / "r9-probe-mode"
        create_counting_probe(probe_bin, probe_log, probe_mode)
        probe_mode.write_text("ok")

        r9_env = {
            **env,
            "DROIDSPACES_GPU_PROBE_BIN": str(probe_bin),
            "DROIDSPACES_GPU_ENV_FILE": str(env_file),
            "DROIDSPACES_DESKTOP_CONFIG": str(desktop_cfg),
            "DROIDSPACES_OPERATION_DIR": str(op_dir),
            "DROIDSPACES_GPU_DRI_DIR": str(dri_dir),
        }

        def assert_no_host_guard_hit(res: subprocess.CompletedProcess[str]) -> None:
            assert "offline test attempted to invoke host" not in res.stderr, res.stderr

        def file_sha(p: Path) -> str:
            return hashlib.sha256(p.read_bytes()).hexdigest()

        # Two distinct valid Lavapipe ICDs with matching real ELF64 libraries
        sw_so_a = sw_icd_a_dir / "libvulkan_lvp.so"
        sw_so_a.write_bytes(ELF_AARCH64_VK)
        sw_json_a = sw_icd_a_dir / "lvp_icd_a.json"
        sw_json_a.write_text(json.dumps({
            "file_format_version": "1.0.0",
            "ICD": {"library_path": str(sw_so_a), "api_version": "1.3.290"},
        }))

        sw_so_b = sw_icd_b_dir / "libvulkan_lvp.so"
        sw_so_b.write_bytes(ELF_AARCH64_VK)
        sw_json_b = sw_icd_b_dir / "lvp_icd_b.json"
        sw_json_b.write_text(json.dumps({
            "file_format_version": "1.0.0",
            "ICD": {"library_path": str(sw_so_b), "api_version": "1.3.290"},
        }))

        # Seed software manifest with ICD A + install mali-alhkxsj + seed drm manifest
        sw_mf = md / "software.manifest"
        sw_mf.write_text(
            "SCHEMA=1\nDRIVER_ID=software\nGPU_FAMILY=software\nPROVIDER=software\n"
            "DRIVER_VERSION=system\nARCH=arm64\nDISTRO=system\n"
            "SOURCE_REPO=system\nSOURCE_REF=system\nSOURCE_SHA256=local\n"
            f"PREFIX=/usr\nLIB_DIRS={sw_icd_a_dir}\nDRI_DIRS={dri_dir}\n"
            f"EGL_VENDOR_DIR=\nGBM_BACKENDS_PATH=\nICD_PATH={sw_json_a}\nICD_LIB_PATH={sw_so_a}\n"
            "RENDERERS=llvmpipe,softpipe\nCAPABILITIES=software,llvmpipe,softpipe\nSTATUS=verified\n"
        )
        (md / "drm.manifest").write_text(
            "SCHEMA=1\nDRIVER_ID=drm\nGPU_FAMILY=drm\nPROVIDER=drm\n"
            "DRIVER_VERSION=system\nARCH=arm64\nDISTRO=system\n"
            "SOURCE_REPO=system\nSOURCE_REF=system\nSOURCE_SHA256=local\n"
            f"PREFIX=/usr\nLIB_DIRS={sw_icd_a_dir}\nDRI_DIRS={dri_dir}\n"
            "EGL_VENDOR_DIR=\nGBM_BACKENDS_PATH=\nICD_PATH=\nICD_LIB_PATH=\n"
            "RENDERERS=mesa-drm\nCAPABILITIES=drm\nSTATUS=verified\n"
        )

        vk = tmp / "r9_vk_1.deb"
        gl = tmp / "r9_gl_1.deb"
        make_alhkxsj_debs(vk, gl, version="1.0")
        r = run_cmd([
            "bash", str(INSTALL_MESA),
            "--install-mali", "mali-alhkxsj",
            "--debs", str(vk), str(gl),
            "--driver-version", "1.0", "--allow-unverified-elf",
        ], r9_env)
        assert_no_host_guard_hit(r)

        # =====================================================================
        # P1a: Incomplete Mali backup on /dev/mali1-only device
        # =====================================================================
        r = run_cmd(["bash", str(GPU_CLI), "--set-profile", "mali-alhkxsj", "zink"], r9_env)
        assert_no_host_guard_hit(r)
        assert parse_kv(sf.read_text())["MALI_DEVICE"] == "/dev/mali1"
        assert parse_kv(pf.read_text())["MALI_DEVICE"] == "/dev/mali1"

        r = run_cmd(["bash", str(GPU_CLI), "--set-profile", "software", "llvmpipe"], r9_env)
        assert_no_host_guard_hit(r)
        assert parse_kv(sf.read_text())["PROVIDER"] == "software"

        pf_prev = Path(f"{pf}.prev")
        sf_prev = Path(f"{sf}.prev")
        valid_pf_prev = pf_prev.read_text()
        valid_sf_prev = sf_prev.read_text()
        cur_pf = pf.read_text()
        cur_sf = sf.read_text()

        # Strip MALI_DEVICE from selected.conf.prev and set MALI_DEVICE=none in gpu.conf.prev
        sf_prev.write_text(
            "\n".join(l for l in valid_sf_prev.splitlines() if not l.startswith("MALI_DEVICE=")) + "\n"
        )
        pf_prev.write_text(
            "\n".join(
                "MALI_DEVICE=none" if l.startswith("MALI_DEVICE=") else l
                for l in valid_pf_prev.splitlines()
            ) + "\n"
        )
        r_inc = run_cmd(["bash", str(GPU_CLI), "--restore-previous"], r9_env, check=False)
        assert_no_host_guard_hit(r_inc)
        assert r_inc.returncode != 0, "P1a: incomplete Mali backup without MALI_DEVICE must fail closed"
        assert pf.read_text() == cur_pf and sf.read_text() == cur_sf
        sess_sw = run_cmd(["bash", str(GPU_SESSION), "--no-drm-capable", "--print-env"], r9_env)
        assert_no_host_guard_hit(sess_sw)
        assert "LIBGL_ALWAYS_SOFTWARE=1" in sess_sw.stdout, sess_sw.stdout

        # Also when MALI_DEVICE is completely absent from gpu.conf.prev as well
        pf_prev.write_text(
            "\n".join(l for l in valid_pf_prev.splitlines() if not l.startswith("MALI_DEVICE=")) + "\n"
        )
        r_inc2 = run_cmd(["bash", str(GPU_CLI), "--restore-previous"], r9_env, check=False)
        assert_no_host_guard_hit(r_inc2)
        assert r_inc2.returncode != 0, "P1a: Mali backup with absent MALI_DEVICE in both .prev files must fail closed"
        assert pf.read_text() == cur_pf and sf.read_text() == cur_sf

        # =====================================================================
        # P1b: Policy-vs-selected backup consistency checks
        # =====================================================================
        # 1. Mismatched GPU_FAMILY
        pf_prev.write_text(valid_pf_prev.replace("GPU_FAMILY=mali-kbase", "GPU_FAMILY=adreno-kgsl"))
        sf_prev.write_text(valid_sf_prev)
        r_fam = run_cmd(["bash", str(GPU_CLI), "--restore-previous"], r9_env, check=False)
        assert_no_host_guard_hit(r_fam)
        assert r_fam.returncode != 0, "P1b: mismatched GPU_FAMILY in .prev pair must fail closed"
        assert pf.read_text() == cur_pf and sf.read_text() == cur_sf

        # 2. Mismatched RENDERER
        pf_prev.write_text(valid_pf_prev.replace("RENDERER=zink", "RENDERER=panfrost"))
        sf_prev.write_text(valid_sf_prev)
        r_ren = run_cmd(["bash", str(GPU_CLI), "--restore-previous"], r9_env, check=False)
        assert_no_host_guard_hit(r_ren)
        assert r_ren.returncode != 0, "P1b: mismatched RENDERER in .prev pair must fail closed"
        assert pf.read_text() == cur_pf and sf.read_text() == cur_sf

        # 3. Mismatched MALI_DEVICE (/dev/mali0 vs /dev/mali1)
        pf_prev.write_text(valid_pf_prev.replace("MALI_DEVICE=/dev/mali1", "MALI_DEVICE=/dev/mali0"))
        sf_prev.write_text(valid_sf_prev)
        r_mdev = run_cmd(["bash", str(GPU_CLI), "--restore-previous"], r9_env, check=False)
        assert_no_host_guard_hit(r_mdev)
        assert r_mdev.returncode != 0, "P1b: mismatched MALI_DEVICE in .prev pair must fail closed"
        assert pf.read_text() == cur_pf and sf.read_text() == cur_sf

        # 4. Mismatched inherit (policy=inherit, selected GPU_FAMILY=inherit but PROVIDER!=inherit)
        pf_prev.write_text("SCHEMA=1\nMODE=manual\nDRIVER_ID=inherit\nGPU_FAMILY=inherit\nPROVIDER=inherit\nRENDERER=inherit\n")
        sf_prev.write_text("SCHEMA=1\nMODE=manual\nGPU_FAMILY=inherit\nPROVIDER=mali-alhkxsj\nRENDERER=inherit\nDRIVER_VERSION=system\nDRM_RENDER_NODE=none\n")
        r_inh = run_cmd(["bash", str(GPU_CLI), "--restore-previous"], r9_env, check=False)
        assert_no_host_guard_hit(r_inh)
        assert r_inh.returncode != 0, "P1b: inconsistent inherit .prev pair must fail closed"
        assert pf.read_text() == cur_pf and sf.read_text() == cur_sf

        # 5. Missing DRM_RENDER_NODE (none) in drm backup (even when /dev/dri/renderD128 exists)
        (tmp / "dev/dri/renderD128").parent.mkdir(parents=True, exist_ok=True)
        (tmp / "dev/dri/renderD128").write_text("")
        pf_prev.write_text("SCHEMA=1\nMODE=manual\nDRIVER_ID=drm\nGPU_FAMILY=drm\nPROVIDER=drm\nRENDERER=mesa-drm\nDRM_RENDER_NODE=none\n")
        sf_prev.write_text("SCHEMA=1\nMODE=manual\nGPU_FAMILY=drm\nPROVIDER=drm\nRENDERER=mesa-drm\nDRIVER_VERSION=system\nDRM_RENDER_NODE=none\n")
        r_drm = run_cmd(["bash", str(GPU_CLI), "--restore-previous"], r9_env, check=False)
        assert_no_host_guard_hit(r_drm)
        assert r_drm.returncode != 0, "P1b: drm backup missing DRM_RENDER_NODE must fail closed"
        assert pf.read_text() == cur_pf and sf.read_text() == cur_sf

        # 6. Mismatched DRM_RENDER_NODE between policy and selected
        (tmp / "dev/dri/renderD129").write_text("")
        pf_prev.write_text("SCHEMA=1\nMODE=manual\nDRIVER_ID=drm\nGPU_FAMILY=drm\nPROVIDER=drm\nRENDERER=mesa-drm\nDRM_RENDER_NODE=/dev/dri/renderD128\n")
        sf_prev.write_text("SCHEMA=1\nMODE=manual\nGPU_FAMILY=drm\nPROVIDER=drm\nRENDERER=mesa-drm\nDRIVER_VERSION=system\nDRM_RENDER_NODE=/dev/dri/renderD129\n")
        r_drm_mm = run_cmd(["bash", str(GPU_CLI), "--restore-previous"], r9_env, check=False)
        assert_no_host_guard_hit(r_drm_mm)
        assert r_drm_mm.returncode != 0, "P1b: mismatched DRM_RENDER_NODE in .prev pair must fail closed"
        assert pf.read_text() == cur_pf and sf.read_text() == cur_sf

        # =====================================================================
        # P2: Same-version different Lavapipe ICD restore (MANIFEST_SHA256)
        # =====================================================================
        r_a = run_cmd(["bash", str(GPU_CLI), "--set", "vulkan", "lavapipe", str(sw_json_a)], r9_env)
        assert_no_host_guard_hit(r_a)
        sha_a = file_sha(sw_mf)
        assert parse_kv(sw_mf.read_text())["ICD_PATH"] == str(sw_json_a)
        assert parse_kv(sw_mf.read_text())["DRIVER_VERSION"] == "system"
        assert parse_kv(sf.read_text())["MANIFEST_SHA256"] == sha_a
        sess_a = run_cmd(["bash", str(GPU_SESSION), "--no-drm-capable", "--print-env"], r9_env)
        assert_no_host_guard_hit(sess_a)
        assert f"VK_DRIVER_FILES={sw_json_a}" in sess_a.stdout, sess_a.stdout

        r_b = run_cmd(["bash", str(GPU_CLI), "--set", "vulkan", "lavapipe", str(sw_json_b)], r9_env)
        assert_no_host_guard_hit(r_b)
        sha_b = file_sha(sw_mf)
        assert sha_b != sha_a
        assert parse_kv(sw_mf.read_text())["ICD_PATH"] == str(sw_json_b)
        assert parse_kv(sw_mf.read_text())["DRIVER_VERSION"] == "system"
        assert parse_kv(sf.read_text())["MANIFEST_SHA256"] == sha_b
        sess_b = run_cmd(["bash", str(GPU_SESSION), "--no-drm-capable", "--print-env"], r9_env)
        assert_no_host_guard_hit(sess_b)
        assert f"VK_DRIVER_FILES={sw_json_b}" in sess_b.stdout, sess_b.stdout

        # Restore previous -> MUST restore ICD A!
        r_r1 = run_cmd(["bash", str(GPU_CLI), "--restore-previous"], r9_env)
        assert_no_host_guard_hit(r_r1)
        assert parse_kv(sw_mf.read_text())["ICD_PATH"] == str(sw_json_a)
        assert parse_kv(sf.read_text())["MANIFEST_SHA256"] == sha_a
        sess_r1 = run_cmd(["bash", str(GPU_SESSION), "--no-drm-capable", "--print-env"], r9_env)
        assert_no_host_guard_hit(sess_r1)
        assert f"VK_DRIVER_FILES={sw_json_a}" in sess_r1.stdout, sess_r1.stdout

        # Second restore -> MUST toggle cleanly back to ICD B!
        r_r2 = run_cmd(["bash", str(GPU_CLI), "--restore-previous"], r9_env)
        assert_no_host_guard_hit(r_r2)
        assert parse_kv(sw_mf.read_text())["ICD_PATH"] == str(sw_json_b)
        assert parse_kv(sf.read_text())["MANIFEST_SHA256"] == sha_b
        sess_r2 = run_cmd(["bash", str(GPU_SESSION), "--no-drm-capable", "--print-env"], r9_env)
        assert_no_host_guard_hit(sess_r2)
        assert f"VK_DRIVER_FILES={sw_json_b}" in sess_r2.stdout, sess_r2.stdout

        # Tamper with software.manifest.prev so its SHA-256 no longer matches selected.conf.prev
        sw_mf_prev = Path(f"{sw_mf}.prev")
        sw_mf_prev.write_text(sw_mf_prev.read_text() + "# tampered\n")
        cur_pf, cur_sf, cur_sw = pf.read_text(), sf.read_text(), sw_mf.read_text()
        r_tamp = run_cmd(["bash", str(GPU_CLI), "--restore-previous"], r9_env, check=False)
        assert_no_host_guard_hit(r_tamp)
        assert r_tamp.returncode != 0, "P2: tampered software.manifest.prev must fail closed"
        assert pf.read_text() == cur_pf and sf.read_text() == cur_sf and sw_mf.read_text() == cur_sw
        sess_tamp = run_cmd(["bash", str(GPU_SESSION), "--no-drm-capable", "--print-env"], r9_env)
        assert_no_host_guard_hit(sess_tamp)
        assert f"VK_DRIVER_FILES={sw_json_b}" in sess_tamp.stdout, sess_tamp.stdout

        # Also verify gpu-init manual fast-path detects same-version MANIFEST_SHA256 mismatch and re-probes
        sw_mf.write_text(sw_mf.read_text() + "# updated-comment\n")
        new_sha = file_sha(sw_mf)
        assert new_sha != sha_b
        probe_log.unlink(missing_ok=True)
        r_init = run_cmd(["bash", str(GPU_INIT)], r9_env)
        assert_no_host_guard_hit(r_init)
        assert probe_log.is_file() and probe_log.read_text().strip(), "P2: gpu-init must re-probe on same-version MANIFEST_SHA256 mismatch"
        assert parse_kv(sf.read_text())["MANIFEST_SHA256"] == new_sha


def test_round10_regressions() -> None:
    """Round 10 acceptance regressions:
    - P1a: Symmetric inherit validation & DRIVER_ID/PROVIDER consistency in gpu_read_policy/gpu_read_selected
    - P1b: Complete backup (missing selected.conf.prev) & policy-vs-selected MODE consistency in --restore-previous
    - P2a: Ambiguous legacy same-version restore (missing MANIFEST_SHA256 when manifest != manifest.prev) fails closed
    - P2b: Session wrapper validates MANIFEST_SHA256 drift with zero hardware probes
    """
    common_sh = TUI_DIR / "lib/gpu-common.sh"

    with tempfile.TemporaryDirectory(prefix="ds-r10-test-") as td:
        tmp = Path(td)
        env = build_fixture_env(tmp)
        md = tmp / "usr/share/droidspaces/gpu"
        pf = Path(env["DROIDSPACES_GPU_POLICY_FILE"])
        sf = Path(env["DROIDSPACES_GPU_SELECTED_FILE"])
        env_file = tmp / "etc/environment"
        desktop_cfg = tmp / "etc/droidspaces-desktop.conf"
        op_dir = tmp / "var/lib/droidspaces-tui/operations"
        dri_dir = tmp / "usr/lib/aarch64-linux-gnu/dri"
        sw_icd_a_dir = tmp / "sw_icd_a"
        sw_icd_b_dir = tmp / "sw_icd_b"
        for d in (op_dir, dri_dir, sw_icd_a_dir, sw_icd_b_dir):
            d.mkdir(parents=True, exist_ok=True)
        (dri_dir / "swrast_dri.so").write_bytes(ELF_AARCH64_NOVK)
        desktop_cfg.write_text("DESKTOP=niri\nDISPLAY_BACKEND=anland-wayland\n")
        env_file.write_text("PATH=/usr/local/bin:/usr/bin:/bin\n")

        (tmp / "dev/mali1").write_text("")
        (tmp / "dev/dma_heap/system").write_text("")

        probe_bin = tmp / "bin/mock-probe"
        probe_log = tmp / "r10-probe.log"
        probe_mode = tmp / "r10-probe-mode"
        create_counting_probe(probe_bin, probe_log, probe_mode)
        probe_mode.write_text("ok")

        r10_env = {
            **env,
            "DROIDSPACES_GPU_PROBE_BIN": str(probe_bin),
            "DROIDSPACES_GPU_ENV_FILE": str(env_file),
            "DROIDSPACES_DESKTOP_CONFIG": str(desktop_cfg),
            "DROIDSPACES_OPERATION_DIR": str(op_dir),
            "DROIDSPACES_GPU_DRI_DIR": str(dri_dir),
        }

        def assert_no_host_guard_hit(res: subprocess.CompletedProcess[str]) -> None:
            assert "offline test attempted to invoke host" not in res.stderr, res.stderr

        def file_sha(p: Path) -> str:
            return hashlib.sha256(p.read_bytes()).hexdigest()

        def probe_count() -> int:
            return len(probe_log.read_text().splitlines()) if probe_log.exists() else 0

        def install_mali(ver: str) -> None:
            vk = tmp / f"r10_vk_{ver}.deb"
            gl = tmp / f"r10_gl_{ver}.deb"
            make_alhkxsj_debs(vk, gl, version=ver)
            r = run_cmd([
                "bash", str(INSTALL_MESA),
                "--install-mali", "mali-alhkxsj",
                "--debs", str(vk), str(gl),
                "--driver-version", ver, "--allow-unverified-elf",
            ], r10_env)
            assert_no_host_guard_hit(r)

        def snapshot_state() -> dict[str, bytes]:
            files = sorted({*md.glob("*.manifest*"), pf, Path(f"{pf}.prev"), sf, Path(f"{sf}.prev")})
            return {str(p): p.read_bytes() for p in files if p.exists()}

        # Two distinct valid Lavapipe ICDs
        sw_so_a = sw_icd_a_dir / "libvulkan_lvp.so"
        sw_so_a.write_bytes(ELF_AARCH64_VK)
        sw_json_a = sw_icd_a_dir / "lvp_icd_a.json"
        sw_json_a.write_text(json.dumps({
            "file_format_version": "1.0.0",
            "ICD": {"library_path": str(sw_so_a), "api_version": "1.3.290"},
        }))
        sw_so_b = sw_icd_b_dir / "libvulkan_lvp.so"
        sw_so_b.write_bytes(ELF_AARCH64_VK)
        sw_json_b = sw_icd_b_dir / "lvp_icd_b.json"
        sw_json_b.write_text(json.dumps({
            "file_format_version": "1.0.0",
            "ICD": {"library_path": str(sw_so_b), "api_version": "1.3.290"},
        }))

        sw_mf = md / "software.manifest"
        sw_mf.write_text(
            "SCHEMA=1\nDRIVER_ID=software\nGPU_FAMILY=software\nPROVIDER=software\n"
            "DRIVER_VERSION=system\nARCH=arm64\nDISTRO=system\n"
            "SOURCE_REPO=system\nSOURCE_REF=system\nSOURCE_SHA256=local\n"
            f"PREFIX=/usr\nLIB_DIRS={sw_icd_a_dir}\nDRI_DIRS={dri_dir}\n"
            f"EGL_VENDOR_DIR=\nGBM_BACKENDS_PATH=\nICD_PATH={sw_json_a}\nICD_LIB_PATH={sw_so_a}\n"
            "RENDERERS=llvmpipe,softpipe\nCAPABILITIES=software,llvmpipe,softpipe\nSTATUS=verified\n"
        )
        install_mali("1.0")

        # =====================================================================
        # P1a: Direct gpu_read_policy / gpu_read_selected validation
        # =====================================================================
        bad_pol_conflict = tmp / "bad_pol_conflict.conf"
        bad_pol_conflict.write_text("SCHEMA=1\nMODE=manual\nDRIVER_ID=mali-alhkxsj\nPROVIDER=software\nGPU_FAMILY=mali-kbase\nRENDERER=zink\n")
        assert run_cmd(["bash", "-c", f'source {str(common_sh)!r}; gpu_read_policy {str(bad_pol_conflict)!r}'], r10_env, check=False).returncode != 0

        bad_pol_half_inh = tmp / "bad_pol_half_inh.conf"
        bad_pol_half_inh.write_text("SCHEMA=1\nMODE=manual\nDRIVER_ID=inherit\nGPU_FAMILY=mali-kbase\nPROVIDER=inherit\nRENDERER=inherit\n")
        assert run_cmd(["bash", "-c", f'source {str(common_sh)!r}; gpu_read_policy {str(bad_pol_half_inh)!r}'], r10_env, check=False).returncode != 0

        bad_pol_auto_inh = tmp / "bad_pol_auto_inh.conf"
        bad_pol_auto_inh.write_text("SCHEMA=1\nMODE=auto\nGPU_FAMILY=inherit\n")
        assert run_cmd(["bash", "-c", f'source {str(common_sh)!r}; gpu_read_policy {str(bad_pol_auto_inh)!r}'], r10_env, check=False).returncode != 0

        bad_sel_fam = tmp / "bad_sel_fam.conf"
        bad_sel_fam.write_text("SCHEMA=1\nMODE=auto\nGPU_FAMILY=inherit\nPROVIDER=mali-alhkxsj\nRENDERER=zink\nDRIVER_VERSION=1.0\nDRM_RENDER_NODE=none\n")
        assert run_cmd(["bash", "-c", f'source {str(common_sh)!r}; gpu_read_selected {str(bad_sel_fam)!r}'], r10_env, check=False).returncode != 0

        bad_sel_prov = tmp / "bad_sel_prov.conf"
        bad_sel_prov.write_text("SCHEMA=1\nMODE=auto\nGPU_FAMILY=mali-kbase\nPROVIDER=inherit\nRENDERER=zink\nDRIVER_VERSION=1.0\nDRM_RENDER_NODE=none\n")
        assert run_cmd(["bash", "-c", f'source {str(common_sh)!r}; gpu_read_selected {str(bad_sel_prov)!r}'], r10_env, check=False).returncode != 0

        bad_sel_node = tmp / "bad_sel_node.conf"
        bad_sel_node.write_text("SCHEMA=1\nMODE=manual\nGPU_FAMILY=inherit\nPROVIDER=inherit\nRENDERER=inherit\nDRIVER_VERSION=system\nDRM_RENDER_NODE=none\nMALI_DEVICE=/dev/mali1\n")
        assert run_cmd(["bash", "-c", f'source {str(common_sh)!r}; gpu_read_selected {str(bad_sel_node)!r}'], r10_env, check=False).returncode != 0

        # =====================================================================
        # P1b: Restore refusals (manual-no-selection, auto-bad-family,
        #      auto-bad-provider, manual-bad-provider, manual-mismatched-mode)
        # =====================================================================
        pf_prev = Path(f"{pf}.prev")
        sf_prev = Path(f"{sf}.prev")

        # auto-bad-family & auto-bad-provider
        pf.write_text("SCHEMA=1\nMODE=auto\n")
        run_cmd(["bash", str(GPU_INIT)], r10_env)
        run_cmd(["bash", str(GPU_CLI), "--set-profile", "software", "llvmpipe"], r10_env)
        valid_auto_sf_prev = sf_prev.read_text()

        for case_name, old, new in (
            ("auto-bad-family", "GPU_FAMILY=mali-kbase", "GPU_FAMILY=inherit"),
            ("auto-bad-provider", "PROVIDER=mali-alhkxsj", "PROVIDER=inherit"),
        ):
            sf_prev.write_text(valid_auto_sf_prev.replace(old, new))
            snap_before = snapshot_state()
            probes_before = probe_count()
            res = run_cmd(["bash", str(GPU_CLI), "--restore-previous"], r10_env, check=False)
            assert_no_host_guard_hit(res)
            assert res.returncode != 0, f"P1 {case_name}: must fail closed"
            assert probe_count() == probes_before, f"P1 {case_name}: must perform zero probes"
            assert snapshot_state() == snap_before, f"P1 {case_name}: state must be unchanged"

        # manual-bad-provider & manual-mismatched-mode
        run_cmd(["bash", str(GPU_CLI), "--set-profile", "mali-alhkxsj", "zink"], r10_env)
        run_cmd(["bash", str(GPU_CLI), "--set-profile", "software", "llvmpipe"], r10_env)
        valid_man_pf_prev = pf_prev.read_text()
        valid_man_sf_prev = sf_prev.read_text()

        pf_prev.write_text(valid_man_pf_prev.replace("PROVIDER=mali-alhkxsj", "PROVIDER=software"))
        sf_prev.write_text(valid_man_sf_prev)
        snap_before = snapshot_state()
        probes_before = probe_count()
        res = run_cmd(["bash", str(GPU_CLI), "--restore-previous"], r10_env, check=False)
        assert_no_host_guard_hit(res)
        assert res.returncode != 0, "P1 manual-bad-provider: must fail closed"
        assert probe_count() == probes_before, "P1 manual-bad-provider: must perform zero probes"
        assert snapshot_state() == snap_before, "P1 manual-bad-provider: state must be unchanged"

        pf_prev.write_text(valid_man_pf_prev)
        sf_prev.write_text(valid_man_sf_prev.replace("MODE=manual", "MODE=auto"))
        snap_before = snapshot_state()
        probes_before = probe_count()
        res = run_cmd(["bash", str(GPU_CLI), "--restore-previous"], r10_env, check=False)
        assert_no_host_guard_hit(res)
        assert res.returncode != 0, "P1 manual-mismatched-mode: must fail closed"
        assert probe_count() == probes_before, "P1 manual-mismatched-mode: must perform zero probes"
        assert snapshot_state() == snap_before, "P1 manual-mismatched-mode: state must be unchanged"

        # manual-no-selection: Mali 1.0 -> software -> upgrade unselected Mali to 2.0 -> delete selected.conf.prev
        pf_prev.write_text(valid_man_pf_prev)
        sf_prev.write_text(valid_man_sf_prev)
        assert parse_kv(sf_prev.read_text())["DRIVER_VERSION"] == "1.0"
        install_mali("2.0")
        sf_prev.unlink()
        snap_before = snapshot_state()
        probes_before = probe_count()
        res = run_cmd(["bash", str(GPU_CLI), "--restore-previous"], r10_env, check=False)
        assert_no_host_guard_hit(res)
        assert res.returncode != 0, "P1 manual-no-selection: must fail closed"
        assert probe_count() == probes_before, "P1 manual-no-selection: must perform zero probes"
        assert snapshot_state() == snap_before, "P1 manual-no-selection: state must be unchanged"
        sess_sw = run_cmd(["bash", str(GPU_SESSION), "--no-drm-capable", "--print-env"], r10_env)
        assert_no_host_guard_hit(sess_sw)
        assert "ANLAND_GPU_FAMILY=software" in sess_sw.stdout, sess_sw.stdout

        # =====================================================================
        # P2a: Legacy same-version ambiguity (missing MANIFEST_SHA256)
        # =====================================================================
        run_cmd(["bash", str(GPU_CLI), "--set", "vulkan", "lavapipe", str(sw_json_a)], r10_env)
        run_cmd(["bash", str(GPU_CLI), "--set", "vulkan", "lavapipe", str(sw_json_b)], r10_env)
        assert parse_kv(sw_mf.read_text())["ICD_PATH"] == str(sw_json_b)
        assert parse_kv(Path(f"{sw_mf}.prev").read_text())["ICD_PATH"] == str(sw_json_a)
        assert parse_kv(sw_mf.read_text())["DRIVER_VERSION"] == "system"
        assert parse_kv(Path(f"{sw_mf}.prev").read_text())["DRIVER_VERSION"] == "system"

        # Simulate legacy selected.conf.prev lacking MANIFEST_SHA256
        sf_prev.write_text(
            "\n".join(l for l in sf_prev.read_text().splitlines() if not l.startswith("MANIFEST_SHA256=")) + "\n"
        )
        snap_before = snapshot_state()
        probes_before = probe_count()
        res_amb = run_cmd(["bash", str(GPU_CLI), "--restore-previous"], r10_env, check=False)
        assert_no_host_guard_hit(res_amb)
        assert res_amb.returncode != 0, "P2a: ambiguous legacy same-version restore must fail closed"
        assert probe_count() == probes_before, "P2a: ambiguous restore must perform zero probes"
        assert snapshot_state() == snap_before, "P2a: ambiguous restore must preserve ICD B unchanged"
        assert parse_kv(sw_mf.read_text())["ICD_PATH"] == str(sw_json_b)

        # =====================================================================
        # P2b: Session wrapper detects MANIFEST_SHA256 drift with zero probes
        # =====================================================================
        sha_b = file_sha(sw_mf)
        assert parse_kv(sf.read_text())["MANIFEST_SHA256"] == sha_b
        # Overwrite active software.manifest with same-version Lavapipe A
        sw_mf.write_bytes(Path(f"{sw_mf}.prev").read_bytes())
        assert file_sha(sw_mf) != sha_b
        probes_before = probe_count()
        res_drift = run_cmd(["bash", str(GPU_SESSION), "--no-drm-capable", "--print-env"], r10_env, check=False)
        assert_no_host_guard_hit(res_drift)
        assert res_drift.returncode != 0, "P2b: session wrapper must reject manifest digest drift"
        assert "digest mismatch" in res_drift.stderr, res_drift.stderr
        assert probe_count() == probes_before, "P2b: session wrapper must perform zero hardware probes"


def test_zygone_regression() -> None:
    with tempfile.TemporaryDirectory(prefix="ds-zg-gpu-") as td:
        tmp = Path(td)
        env = build_fixture_env(tmp)
        desktop_cfg = tmp / "etc/droidspaces-desktop.conf"
        env_file = tmp / "etc/environment"
        os_rel = tmp / "etc/os-release"
        desktop_cfg.write_text("DESKTOP=niri\nDISPLAY_BACKEND=zygone-wayland\n")
        env_file.write_text(
            "PATH=/usr/local/bin:/usr/bin:/bin\n"
            "ANLAND_DRM_DEVICE=/dev/dri/renderD128\n"
            "ANLAND_SKIP_IMPLICIT_SYNC_WAIT=1\n"
            "MESA_LOADER_DRIVER_OVERRIDE=kgsl\n"
            "GALLIUM_DRIVER=kgsl\n"
            "FD_FORCE_KGSL=1\n"
        )
        os_rel.write_text('ID=debian\nVERSION_ID="13"\nPRETTY_NAME="Debian 13"\n')

        zg_env = {
            **env,
            "DROIDSPACES_DESKTOP_CONFIG": str(desktop_cfg),
            "DROIDSPACES_GPU_ENV_FILE": str(env_file),
            "DROIDSPACES_OS_RELEASE": str(os_rel),
            "DROIDSPACES_ROOT_PREFIX": str(tmp),
            "DROIDSPACES_COMPONENT_STATE_DIR": str(tmp / "state"),
            "DROIDSPACES_OPERATION_DIR": str(tmp / "ops"),
        }

        # Case 1: Universal GPU / Mali -> switching back to anland-wayland MUST strip KGSL & renderD128
        (tmp / "dev/mali0").write_text("")
        Path(env["DROIDSPACES_GPU_SELECTED_FILE"]).write_text(
            "SCHEMA=1\nMODE=auto\nGPU_FAMILY=mali-kbase\nPROVIDER=mali-alhkxsj\nRENDERER=zink\nDRIVER_VERSION=20261218-2\nDRM_RENDER_NODE=none\n"
        )
        run_cmd([
            "bash", "-c",
            f'source {str(ZYGONE_CLI)!r}; zg_detect_system; zg_read_desktop_config; zg_update_environment_for_backend anland-wayland',
        ], zg_env)
        text = env_file.read_text()
        for forbidden in ("ANLAND_DRM_DEVICE=", "ANLAND_SKIP_IMPLICIT_SYNC_WAIT=", "XWAYLAND_GBM_DEVICE=", "MESA_LOADER_DRIVER_OVERRIDE=kgsl", "GALLIUM_DRIVER=kgsl", "FD_FORCE_KGSL="):
            assert forbidden not in text, f"Forbidden Adreno var {forbidden} leaked into Mali env:\n{text}"
        assert "ANLAND=1" in text and "XDG_CURRENT_DESKTOP=niri" in text

        # Case 2: Legacy Adreno (no universal GPU config, /dev/kgsl-3d0 present) -> preserves Adreno defaults!
        Path(env["DROIDSPACES_GPU_SELECTED_FILE"]).unlink()
        (tmp / "dev/mali0").unlink()
        (tmp / "dev/kgsl-3d0").write_text("")
        env_file.write_text("PATH=/usr/local/bin:/usr/bin:/bin\n")
        run_cmd([
            "bash", "-c",
            f'source {str(ZYGONE_CLI)!r}; zg_detect_system; zg_read_desktop_config; zg_update_environment_for_backend anland-wayland',
        ], zg_env)
        legacy_text = env_file.read_text()
        assert "ANLAND_DRM_DEVICE=/dev/dri/renderD128" in legacy_text
        assert "ANLAND_SKIP_IMPLICIT_SYNC_WAIT=1" in legacy_text
        assert "MESA_LOADER_DRIVER_OVERRIDE=kgsl" in legacy_text
        assert "FD_FORCE_KGSL=1" in legacy_text

        # Embedded start-desktop-session template invokes gpu-session-exec for Anland sessions
        tmpl = run_cmd([
            "bash", "-c", f'source {str(ZYGONE_CLI)!r}; zg_start_desktop_session_content'
        ], zg_env).stdout
        session = tmp / "start-desktop-session.sh"
        session.write_text(tmpl)
        wrapper = tmp / "gpu-session-exec"
        wrapper.write_text('#!/bin/bash\nprintf "%s|%s|%s" "$ANLAND_BACKEND_SUPPORTS_NO_DRM" "${ANLAND_GPU_PROFILE_SCRIPT:-}" "$*"\n')
        wrapper.chmod(0o755)
        kwin = tmp / "kwin"
        kwin.mkdir()
        (kwin / "gpu-profile.sh").touch()
        for desktop, binary, capable in [("kde", "startplasma-wayland", 0), ("kde", "startplasma-wayland", 1),
                                          ("kde-mobile", "startplasmamobile", 1), ("niri", "/usr/bin/niri-anland", 1),
                                          ("gnome", "gnome-session --session=gnome", 0)]:
            if capable:
                (kwin / "no-drm").write_text("1\n")
            desktop_cfg.write_text(f"DESKTOP={desktop}\nDISPLAY_BACKEND=anland-wayland\n")
            case_env = {**env, "DROIDSPACES_DESKTOP_CONFIG": str(desktop_cfg), "DROIDSPACES_SESSION_DRY_RUN": "true",
                        "DROIDSPACES_GPU_SESSION_EXEC": str(wrapper), "ANLAND_KWIN_GPU_DIR": str(kwin)}
            command = run_cmd(["bash", str(session)], case_env).stdout
            result = run_cmd(["bash", "-c", command], case_env).stdout
            assert result.startswith(f"{capable}|") and result.endswith(f"|-- {binary}"), result
            if desktop.startswith("kde"):
                assert f"|{kwin}/gpu-profile.sh|" in result, result


def test_packaging() -> None:
    with tempfile.TemporaryDirectory(prefix="ds-pkg-gpu-") as td:
        out_dir = Path(td)
        base_env = clean_base_env()
        run_cmd([
            "bash", str(PACKAGE_TUI),
            "--output", str(out_dir),
            "--revision", "a" * 40,
        ], {**base_env, "SOURCE_DATE_EPOCH": "1700000000"})

        bundle = out_dir / "Gold-bug-tui.tar.gz"
        assert bundle.is_file()
        assert (out_dir / "Gold-bug-tui-manifest").is_file()
        assert (out_dir / "install-tui.sh").is_file()

        unpack = out_dir / "unpack"
        unpack.mkdir()
        with tarfile.open(bundle, "r:gz") as tf:
            tf.extractall(unpack, filter="tar")

        files_manifest = (unpack / "tui/Gold-bug-tui-files").read_text()
        expected = {
            "lib/gpu-common.sh": ("library", "/usr/local/lib/droidspaces/tui/gpu-common.sh", 0o644),
            "droidspaces-gpu-init.sh": ("libexec", "/usr/local/libexec/droidspaces/gpu-init", 0o755),
            "droidspaces-gpu-session.sh": ("libexec", "/usr/local/libexec/droidspaces/gpu-session-exec", 0o755),
            "droidspaces-gpu.sh": ("tui", "/usr/local/bin/droidspaces-gpu", 0o755),
            "install-mesa.sh": ("installer", "/usr/local/sbin/install-mesa", 0o755),
            "droidspaces-zygone.sh": ("tui", "/usr/local/bin/droidspaces-zygone", 0o755),
        }
        rows = {}
        for line in files_manifest.splitlines():
            parts = line.split("\t")
            if len(parts) == 5 and parts[0] != "sha256":
                rows[parts[4]] = (parts[2], parts[3])
        for asset, (role, target, mode) in expected.items():
            assert rows.get(asset) == (role, target), f"Mismatch for {asset}: {rows.get(asset)}"
            staged = unpack / "tui" / asset
            assert staged.is_file()
            assert stat.S_IMODE(staged.stat().st_mode) == mode
            run_cmd(["bash", "-n", str(staged)], base_env)

        # Verify install-tui.sh manifest/bundle parser accepts the generated bundle (including libexec role)
        run_cmd([
            "bash", "-c",
            f'''set -e
            source {str(TUI_DIR / "install-tui.sh")!r}
            MANIFEST_PATH={str(out_dir / "Gold-bug-tui-manifest")!r}
            parse_manifest
            validate_bundle_archive {str(bundle)!r} {str(out_dir / "members.list")!r}
            parse_files_manifest {str(unpack / "tui")!r}
            ''',
        ], base_env)

        # Verify standalone install-mesa.sh rendering works cleanly
        standalone = out_dir / "install-mesa-standalone.sh"
        run_cmd(["bash", str(ROOT / "scripts/render-standalone-installer.sh"), str(INSTALL_MESA), str(standalone)], base_env)
        sa_help = run_cmd(["bash", str(standalone), "--help"], base_env).stdout
        assert "--uninstall" in sa_help and "--mesa-only" in sa_help


if __name__ == "__main__":
    test_t1_to_t5()
    test_review_fixes()
    test_round4_regressions()
    test_round5_regressions()
    test_round6_regressions()
    test_round7_regressions()
    test_round8_regressions()
    test_round9_regressions()
    test_round10_regressions()
    test_zygone_regression()
    test_packaging()
    print("GPU coexistence checks (T1-T5, review fixes, Round 4, 5, 6, 7, 8, 9 & 10 regressions, Zygone regression, packaging) passed")
