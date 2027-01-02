#!/usr/bin/env bash
set -euo pipefail

# One-shot GPU driver detection and validation initializer.
# Installed to /usr/local/libexec/droidspaces/gpu-init (mode 0755).

DS_GPU_INIT_SCRIPT_PATH="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/$(basename -- "${BASH_SOURCE[0]}")"
DS_GPU_INIT_LIB_DIR="${DROIDSPACES_GPU_LIB_DIR:-${DS_GPU_INIT_SCRIPT_PATH%/*}/lib}"
if [[ ! -f "$DS_GPU_INIT_LIB_DIR/gpu-common.sh" ]]; then
    DS_GPU_INIT_LIB_DIR="${DS_GPU_INIT_SCRIPT_PATH%/*}/../lib/droidspaces/tui"
    [[ -f "$DS_GPU_INIT_LIB_DIR/gpu-common.sh" ]] || DS_GPU_INIT_LIB_DIR=/usr/local/lib/droidspaces/tui
fi
# shellcheck source=lib/gpu-common.sh
source "$DS_GPU_INIT_LIB_DIR/gpu-common.sh"

FORCE_REDETECT=false
FORCE_AUTO=false
DRY_RUN=false
PROBE_CANDIDATE_ARGS=()

usage() {
    cat <<'EOF'
Usage: gpu-init [--force-redetect] [--force-auto] [--dry-run] [--help]
       gpu-init --probe-candidate DRIVER_ID [RENDERER] [DRM_NODE] [MANIFEST_FILE] [MALI_DEVICE]

Initializes /var/lib/droidspaces-gpu/selected.conf on first desktop start
according to /etc/droidspaces/gpu.conf and installed driver manifests.

Options:
  --force-redetect   Re-run detection even if selected.conf already exists
  --force-auto       Treat policy as MODE=auto for this run without editing gpu.conf
  --dry-run          Evaluate and probe without modifying selected.conf or attempts
  --probe-candidate  Probe a single candidate manifest without writing state
  -h, --help         Show this help message
EOF
}

init_log() {
    local msg="$1" runtime_dir
    runtime_dir="$(gpu_cfg_runtime_dir)"
    gpu_log_bounded "$runtime_dir/init.log" "$msg" || true
}

init_err() {
    local msg="$1"
    printf 'gpu-init: %s\n' "$msg" >&2
    init_log "ERROR: $msg"
}

host_arch_matches() {
    local manifest_arch="${1,,}" host_arch="${DROIDSPACES_GPU_ARCH:-$(uname -m)}"
    host_arch="${host_arch,,}"
    case "$host_arch:$manifest_arch" in
        aarch64:aarch64|aarch64:arm64|arm64:aarch64|arm64:arm64) return 0 ;;
        *) [[ "$host_arch" == "$manifest_arch" ]] ;;
    esac
}

manifest_paths_exist() {
    local prefix="${GPU_MANIFEST[PREFIX]}" icd="${GPU_MANIFEST[ICD_PATH]:-}" icd_lib="${GPU_MANIFEST[ICD_LIB_PATH]:-}"
    local lib_dirs="${GPU_MANIFEST[LIB_DIRS]:-}" drirc="${GPU_MANIFEST[DRIRC_DIR]:-}" dir
    if [[ "$prefix" != /usr ]]; then
        gpu_dir_accessible_for_probe "$prefix" || return 1
    fi
    if [[ -n "$icd" ]]; then
        gpu_path_readable_for_probe "$icd" || return 1
    fi
    if [[ -n "$icd_lib" ]]; then
        gpu_path_readable_for_probe "$icd_lib" || return 1
    fi
    if [[ -n "$lib_dirs" ]]; then
        local IFS=':'
        for dir in $lib_dirs; do
            gpu_dir_accessible_for_probe "$dir" || return 1
        done
    fi
    if [[ -n "$drirc" ]]; then
        gpu_dir_accessible_for_probe "$drirc" || return 1
    fi
    return 0
}

manifest_validate_icd_binding() {
    local target_renderer="${1:-}"
    local family="${GPU_MANIFEST[GPU_FAMILY]:-}"
    local provider="${GPU_MANIFEST[PROVIDER]:-}"
    local driver_id="${GPU_MANIFEST[DRIVER_ID]:-}"
    local icd="${GPU_MANIFEST[ICD_PATH]:-}"
    local icd_lib="${GPU_MANIFEST[ICD_LIB_PATH]:-}"
    local lib_dirs="${GPU_MANIFEST[LIB_DIRS]:-}"

    if [[ -z "$icd" ]]; then
        if [[ -n "$icd_lib" ]]; then
            init_err "Manifest '$driver_id' sets ICD_LIB_PATH without ICD_PATH."
            return 1
        fi
        if [[ ( "$family" == mali-kbase || "$family" == adreno-kgsl ) && "$target_renderer" == zink ]]; then
            init_err "Manifest for '$driver_id' ($family/$target_renderer) requires ICD_PATH."
            return 1
        fi
        return 0
    fi

    if [[ -z "$icd_lib" ]]; then
        init_err "Manifest '$driver_id' sets ICD_PATH without required ICD_LIB_PATH: $icd"
        return 1
    fi
    gpu_path_readable_for_probe "$icd_lib" || {
        init_err "Manifest '$driver_id' ICD_LIB_PATH is missing or unreadable by probe user: $icd_lib"
        return 1
    }

    command -v python3 >/dev/null 2>&1 || {
        init_err "python3 is required to validate ICD manifest: $icd"
        return 1
    }

    local resolved_lib=''
    resolved_lib="$(python3 - "$icd" "$lib_dirs" "$icd_lib" <<'PY'
import json, os, re, struct, sys

def elf_is_et_dyn_and_exports(path, target):
    try:
        with open(path, "rb") as f:
            data = f.read()
    except OSError:
        return False
    if len(data) < 52 or data[:4] != b"\x7fELF":
        return False
    ei_class, ei_data = data[4], data[5]
    if ei_class not in (1, 2) or ei_data not in (1, 2):
        return False
    end = "<" if ei_data == 1 else ">"
    e_type = struct.unpack_from(end + "H", data, 16)[0]
    if e_type != 3:  # ET_DYN
        return False
    if ei_class == 2:
        if len(data) < 64:
            return False
        e_shoff = struct.unpack_from(end + "Q", data, 40)[0]
        e_shentsize, e_shnum = struct.unpack_from(end + "HH", data, 58)
        sh_fmt, sym_fmt, sym_min = end + "IIQQQQIIQQ", end + "IBBHQQ", 24
    else:
        e_shoff = struct.unpack_from(end + "I", data, 32)[0]
        e_shentsize, e_shnum = struct.unpack_from(end + "HH", data, 46)
        sh_fmt, sym_fmt, sym_min = end + "IIIIIIIIII", end + "IIIBBH", 16
    if e_shoff == 0 or e_shentsize < struct.calcsize(sh_fmt):
        return False
    if e_shnum == 0:
        if e_shoff + e_shentsize > len(data):
            return False
        e_shnum = struct.unpack_from(sh_fmt, data, e_shoff)[5]
    if e_shoff + e_shentsize * e_shnum > len(data):
        return False
    shdrs = [struct.unpack_from(sh_fmt, data, e_shoff + i * e_shentsize) for i in range(e_shnum)]
    for sh in shdrs:
        sh_type, sh_offset, sh_size, sh_link, sh_entsize = sh[1], sh[4], sh[5], sh[6], sh[9]
        if sh_type != 11 or sh_entsize < sym_min or sh_link >= len(shdrs):  # SHT_DYNSYM
            continue
        if sh_offset + sh_size > len(data):
            continue
        st = shdrs[sh_link]
        if st[1] != 3 or st[4] + st[5] > len(data):  # SHT_STRTAB
            continue
        strtab = data[st[4]:st[4] + st[5]]
        for off in range(sh_offset, sh_offset + sh_size - sym_min + 1, sh_entsize):
            if ei_class == 2:
                st_name, st_info, st_other, st_shndx = struct.unpack_from(sym_fmt, data, off)[:4]
            else:
                st_name, _, _, st_info, st_other, st_shndx = struct.unpack_from(sym_fmt, data, off)
            bind, sym_type, vis = st_info >> 4, st_info & 0xF, st_other & 0x3
            if st_shndx == 0 or bind not in (1, 2) or sym_type not in (2, 10) or vis not in (0, 3):
                continue
            if st_name >= len(strtab):
                continue
            nul = strtab.find(b"\x00", st_name)
            raw = strtab[st_name:nul] if nul != -1 else strtab[st_name:]
            name = raw.decode("utf-8", "ignore")
            if name == target or name.startswith(target + "@"):
                return True
    return False

icd_path, lib_dirs_raw, manifest_icd_lib = sys.argv[1], sys.argv[2], sys.argv[3]
if not manifest_icd_lib:
    sys.exit(1)
try:
    with open(icd_path, "r", encoding="utf-8") as f:
        data = json.load(f)
    icd = data["ICD"]
    raw_lib = icd["library_path"]
    if not isinstance(raw_lib, str) or not raw_lib:
        sys.exit(1)
except (OSError, ValueError, TypeError, KeyError):
    sys.exit(1)

cand = ""
if raw_lib.startswith("/"):
    cand = raw_lib
elif "/" in raw_lib:
    cand = os.path.join(os.path.dirname(icd_path), raw_lib)
else:
    search_dirs = [d for d in lib_dirs_raw.split(":") if d]
    search_dirs.extend(["/usr/lib/aarch64-linux-gnu", "/usr/lib64", "/usr/lib"])
    for d in search_dirs:
        p = os.path.join(d, raw_lib)
        if os.path.isfile(p) and os.access(p, os.R_OK):
            cand = p
            break

if not cand:
    sys.exit(1)
resolved = os.path.realpath(cand)
if not os.path.isfile(resolved) or not os.access(resolved, os.R_OK) or os.path.getsize(resolved) <= 0:
    sys.exit(1)
if not re.search(r"\.so(\.[0-9]+)*$", os.path.basename(resolved)):
    sys.exit(1)
if not elf_is_et_dyn_and_exports(resolved, "vk_icdGetInstanceProcAddr"):
    sys.exit(1)
if os.path.realpath(manifest_icd_lib) != resolved:
    sys.exit(1)
print(resolved)
PY
)" || {
        init_err "Manifest '$driver_id' ICD JSON or library_path is invalid/mismatched: $icd"
        return 1
    }

    gpu_path_readable_for_probe "$resolved_lib" || {
        init_err "Manifest '$driver_id' ICD library is unreadable by probe user: $resolved_lib"
        return 1
    }

    if ! gpu_validate_icd_for_provider "$provider" "$icd" "$resolved_lib"; then
        local cls
        cls="$(gpu_classify_icd "$icd" "$resolved_lib")"
        init_err "Manifest '$driver_id' provider/ICD mismatch: PROVIDER='$provider' cannot use ICD '$icd' (lib '$resolved_lib', classified as '$cls')."
        return 1
    fi
    if [[ -n "$driver_id" && "$driver_id" != "$provider" ]]; then
        if ! gpu_validate_icd_for_provider "$driver_id" "$icd" "$resolved_lib"; then
            init_err "Manifest '$driver_id' DRIVER_ID/ICD mismatch for ICD '$icd'."
            return 1
        fi
    fi
    return 0
}

strip_gpu_prefix_from_ld_library_path() {
    local current="${LD_LIBRARY_PATH:-}" prefix_root
    prefix_root="$(gpu_cfg_prefix_root)"
    prefix_root="${prefix_root%/}"
    [[ -n "$current" ]] || return 0
    local -a kept=()
    local IFS=':' entry
    for entry in $current; do
        [[ -n "$entry" ]] || continue
        case "$entry" in
            "$prefix_root"|"$prefix_root"/*) continue ;;
        esac
        kept+=("$entry")
    done
    local joined=''
    if ((${#kept[@]} > 0)); then
        printf -v joined '%s:' "${kept[@]}"
        joined="${joined%:}"
    fi
    printf '%s' "$joined"
}

read_mali_model_hint() {
    local sysfs_root candidate content
    if [[ -n "${DROIDSPACES_GPU_MODEL_HINT:-}" ]]; then
        printf '%s' "$DROIDSPACES_GPU_MODEL_HINT"
        return 0
    fi
    sysfs_root="$(gpu_cfg_sysfs_root)"
    sysfs_root="${sysfs_root%/}"
    shopt -s nullglob
    for candidate in \
        "$sysfs_root"/class/misc/mali*/device/gpuinfo \
        "$sysfs_root"/devices/platform/*/gpuinfo \
        "$sysfs_root"/class/misc/mali*/device/of_node/compatible; do
        if [[ -f "$candidate" && -r "$candidate" ]]; then
            content="$(tr '\0\n' '  ' < "$candidate" 2>/dev/null || true)"
            if [[ -n "$content" ]]; then
                shopt -u nullglob
                printf '%s' "$content"
                return 0
            fi
        fi
    done
    shopt -u nullglob
    return 0
}

mali_candidate_order() {
    local hint="$1"
    local h="${hint,,}"
    if [[ "$h" =~ (g925|g720|g725|g620|g625|csf) ]]; then
        printf '%s\n' mali-alhkxsj mali-lfdevs
    elif [[ "$h" =~ (g57|g68|g76|g77|g78|g52|g72|g31|g51|jm) ]]; then
        printf '%s\n' mali-lfdevs mali-alhkxsj
    else
        printf '%s\n' mali-alhkxsj mali-lfdevs
    fi
}

run_candidate_probe() {
    local driver_id="$1" family="$2" provider="$3" renderer="$4" drm_node="$5" mali_dev="$6"
    local eff_timeout="$7" dev_root="$8"
    local prefix="${GPU_MANIFEST[PREFIX]}"
    local lib_dirs="${GPU_MANIFEST[LIB_DIRS]:-}"
    local dri_dirs="${GPU_MANIFEST[DRI_DIRS]:-}"
    local egl_vendor="${GPU_MANIFEST[EGL_VENDOR_DIR]:-}"
    local gbm_path="${GPU_MANIFEST[GBM_BACKENDS_PATH]:-}"
    local drirc_dir="${GPU_MANIFEST[DRIRC_DIR]:-}"
    if [[ -z "$drirc_dir" && "$prefix" != /usr ]]; then
        local drirc_cand
        for drirc_cand in "$prefix/usr/share/drirc.d" "$prefix/share/drirc.d" "$prefix/etc/drirc.d"; do
            if [[ -d "$drirc_cand" ]]; then
                drirc_dir="$drirc_cand"
                break
            fi
        done
    fi
    local icd_path="${GPU_MANIFEST[ICD_PATH]:-}"
    local mali_short='' caller_ld='' combined_ld=''
    local probe_home="${GPU_PROBE_HOME:-${HOME:-/tmp}}"
    local -a env_args=(
        -i
        "PATH=${PATH:-/usr/local/bin:/usr/bin:/bin}"
        "HOME=$probe_home"
        "DROIDSPACES_GPU_DEV_ROOT=$dev_root"
        "DROIDSPACES_PROBE_DRIVER_ID=$driver_id"
        "DROIDSPACES_PROBE_GPU_FAMILY=$family"
        "DROIDSPACES_PROBE_PROVIDER=$provider"
        "DROIDSPACES_PROBE_RENDERER=$renderer"
        "DROIDSPACES_PROBE_PREFIX=$prefix"
        "DROIDSPACES_PROBE_ICD_PATH=$icd_path"
        "DROIDSPACES_PROBE_MALI_DEVICE=$mali_dev"
        "DROIDSPACES_PROBE_DRM_NODE=$drm_node"
    )
    [[ -z "${GPU_PROBE_USER:-}" ]] || env_args+=("USER=$GPU_PROBE_USER" "LOGNAME=$GPU_PROBE_USER")
    [[ -z "${XDG_RUNTIME_DIR:-}" ]] || env_args+=("XDG_RUNTIME_DIR=$XDG_RUNTIME_DIR")

    # Preserve non-GPU-prefix LD_LIBRARY_PATH entries after driver lib_dirs so
    # isolated /opt/droidspaces/gpu/* providers remain strictly separated.
    caller_ld="$(strip_gpu_prefix_from_ld_library_path)"
    if [[ "$prefix" != /usr ]]; then
        combined_ld="$lib_dirs"
        if [[ -n "$caller_ld" ]]; then
            combined_ld="${combined_ld:+${combined_ld}:}${caller_ld}"
        fi
        [[ -z "$combined_ld" ]] || env_args+=("LD_LIBRARY_PATH=$combined_ld")
        [[ -z "$dri_dirs" ]] || env_args+=("LIBGL_DRIVERS_PATH=$dri_dirs")
        [[ -z "$egl_vendor" ]] || env_args+=("__EGL_VENDOR_LIBRARY_DIRS=$egl_vendor")
        [[ -z "$gbm_path" ]] || env_args+=("GBM_BACKENDS_PATH=$gbm_path")
        [[ -z "$drirc_dir" ]] || env_args+=("DRIRC_CONFIGDIR=$drirc_dir")
    else
        [[ -z "$caller_ld" ]] || env_args+=("LD_LIBRARY_PATH=$caller_ld")
    fi

    case "$family" in
        adreno-kgsl)
            env_args+=("MESA_LOADER_DRIVER_OVERRIDE=$renderer" "GALLIUM_DRIVER=$renderer" "FD_FORCE_KGSL=1")
            [[ -z "$icd_path" ]] || env_args+=("VK_DRIVER_FILES=$icd_path")
            ;;
        mali-kbase)
            mali_short="$(gpu_mali_short_provider "$provider" 2>/dev/null || printf '%s' "$provider")"
            [[ -z "$icd_path" ]] || env_args+=("VK_DRIVER_FILES=$icd_path")
            if [[ "$renderer" == zink ]]; then
                env_args+=("MESA_LOADER_DRIVER_OVERRIDE=zink" "GALLIUM_DRIVER=zink")
                if [[ "$mali_short" == lfdevs ]]; then
                    env_args+=("LIBGL_KOPPER_DRI2=1")
                else
                    env_args+=("PANVK_KBASE_DEVICE=$mali_dev" "PAN_KMOD_RESTRICT_TO_BACKENDS=kbase" "PANVK_KBASE_WSI_NATIVE=1")
                fi
            else
                env_args+=("MESA_LOADER_DRIVER_OVERRIDE=panfrost" "GALLIUM_DRIVER=panfrost" "PANVK_KBASE_DEVICE=$mali_dev" "PAN_KMOD_RESTRICT_TO_BACKENDS=kbase")
            fi
            ;;
        drm)
            [[ "$drm_node" == none ]] || env_args+=("ANLAND_DRM_DEVICE=$drm_node" "XWAYLAND_GBM_DEVICE=$drm_node")
            [[ -z "$icd_path" ]] || env_args+=("VK_DRIVER_FILES=$icd_path")
            ;;
        software)
            env_args+=("LIBGL_ALWAYS_SOFTWARE=1" "GALLIUM_DRIVER=${renderer:-llvmpipe}")
            [[ -z "$icd_path" ]] || env_args+=("VK_DRIVER_FILES=$icd_path")
            ;;
    esac

    local -a priv_cmd=()
    if [[ "${GPU_PROBE_DROP_PRIVS:-false}" == true ]]; then
        priv_cmd=("${GPU_PROBE_PRIV_CMD[@]}")
    fi

    local rc=0
    if [[ -n "${DROIDSPACES_GPU_PROBE_BIN:-}" ]]; then
        [[ -x "$DROIDSPACES_GPU_PROBE_BIN" ]] || {
            init_err "Configured DROIDSPACES_GPU_PROBE_BIN is not executable: $DROIDSPACES_GPU_PROBE_BIN"
            return 1
        }
        timeout -k 1 "$eff_timeout" "${priv_cmd[@]}" env "${env_args[@]}" "$DROIDSPACES_GPU_PROBE_BIN" || rc=$?
    else
        command -v python3 >/dev/null 2>&1 || {
            init_err "python3 is required for the native GPU verification probe."
            return 1
        }
        local native_probe_py
        native_probe_py="$(cat <<'PY'
import ctypes
import errno
import fcntl
import os
import re
import stat
import struct
import sys

def dev_map(dev_root, logical):
    dr = (dev_root or "/dev").rstrip("/") or "/dev"
    if dr != "/dev" and logical.startswith("/dev/"):
        return f"{dr}/{logical[5:]}"
    return logical

def check_dev_rw(dev_root, logical):
    if not logical or logical == "none":
        return False
    mapped = dev_map(dev_root, logical)
    try:
        st = os.stat(mapped)
    except OSError:
        return False
    if (dev_root or "/dev").rstrip("/") == "/dev":
        if not stat.S_ISCHR(st.st_mode):
            return False
    else:
        if stat.S_ISDIR(st.st_mode):
            return False
    return os.access(mapped, os.R_OK | os.W_OK)

def is_sw_text(s):
    return any(tok in s for tok in ("llvmpipe", "lavapipe", "swiftshader", "softpipe", "swrast"))

def vk_attr_ok(family, dev_name, drv_name, drv_info):
    if not dev_name or dev_name.strip().lower() in ("", "none", "n/a", "na", "unknown", "(null)"):
        return False
    blob = f"{dev_name} {drv_name} {drv_info}".lower()
    if family == "software":
        return is_sw_text(blob)
    if is_sw_text(blob):
        return False
    if family == "mali-kbase":
        if any(t in blob for t in ("adreno", "turnip", "freedreno", "kgsl", "qualcomm")):
            return False
        return any(t in blob for t in ("mali", "immortalis", "panvk", "panfrost", "arm"))
    if family == "adreno-kgsl":
        if any(t in blob for t in ("mali", "immortalis", "panvk", "panfrost")):
            return False
        return any(t in blob for t in ("adreno", "turnip", "freedreno", "kgsl", "qualcomm"))
    return True

def gl_attr_ok(family, renderer, gl_renderer):
    rval = (gl_renderer or "").strip().lower()
    if rval in ("", "none", "n/a", "na", "unknown", "(null)"):
        return False
    if family == "software":
        if not is_sw_text(rval):
            return False
        if renderer in ("llvmpipe", "softpipe"):
            return renderer in rval
        return True
    if is_sw_text(rval):
        return False
    if family == "mali-kbase":
        if re.search(r"(adreno|turnip|freedreno|kgsl|fd[0-9]{3}|qualcomm)", rval):
            return False
        if renderer == "zink":
            return ("zink" in rval) and any(t in rval for t in ("mali", "immortalis", "panvk", "panfrost", "arm"))
        if renderer == "panfrost":
            return ("zink" not in rval) and any(t in rval for t in ("mali", "immortalis", "panfrost"))
        return False
    if family == "adreno-kgsl":
        if any(t in rval for t in ("mali", "immortalis", "panvk", "panfrost")):
            return False
        if renderer == "zink":
            return ("zink" in rval) and bool(re.search(r"(adreno|turnip|freedreno|kgsl|fd[0-9]{3}|qualcomm)", rval))
        if renderer == "kgsl":
            return ("zink" not in rval) and bool(re.search(r"(adreno|freedreno|fd[0-9]{3}|kgsl)", rval))
        return False
    return True

def load_cdll(names):
    for name in names:
        try:
            return ctypes.CDLL(name)
        except OSError:
            continue
    return None

# --- Vulkan native structs (LP64 ABI exact via ctypes.Structure) ---
class VkApplicationInfo(ctypes.Structure):
    _fields_ = [
        ("sType", ctypes.c_uint32),
        ("pNext", ctypes.c_void_p),
        ("pApplicationName", ctypes.c_char_p),
        ("applicationVersion", ctypes.c_uint32),
        ("pEngineName", ctypes.c_char_p),
        ("engineVersion", ctypes.c_uint32),
        ("apiVersion", ctypes.c_uint32),
    ]

class VkInstanceCreateInfo(ctypes.Structure):
    _fields_ = [
        ("sType", ctypes.c_uint32),
        ("pNext", ctypes.c_void_p),
        ("flags", ctypes.c_uint32),
        ("pApplicationInfo", ctypes.POINTER(VkApplicationInfo)),
        ("enabledLayerCount", ctypes.c_uint32),
        ("ppEnabledLayerNames", ctypes.c_void_p),
        ("enabledExtensionCount", ctypes.c_uint32),
        ("ppEnabledExtensionNames", ctypes.c_void_p),
    ]

class VkQueueFamilyProperties(ctypes.Structure):
    _fields_ = [
        ("queueFlags", ctypes.c_uint32),
        ("queueCount", ctypes.c_uint32),
        ("timestampValidBits", ctypes.c_uint32),
        ("minImageTransferGranularity", ctypes.c_uint32 * 3),
    ]

class VkDeviceQueueCreateInfo(ctypes.Structure):
    _fields_ = [
        ("sType", ctypes.c_uint32),
        ("pNext", ctypes.c_void_p),
        ("flags", ctypes.c_uint32),
        ("queueFamilyIndex", ctypes.c_uint32),
        ("queueCount", ctypes.c_uint32),
        ("pQueuePriorities", ctypes.POINTER(ctypes.c_float)),
    ]

class VkDeviceCreateInfo(ctypes.Structure):
    _fields_ = [
        ("sType", ctypes.c_uint32),
        ("pNext", ctypes.c_void_p),
        ("flags", ctypes.c_uint32),
        ("queueCreateInfoCount", ctypes.c_uint32),
        ("pQueueCreateInfos", ctypes.POINTER(VkDeviceQueueCreateInfo)),
        ("enabledLayerCount", ctypes.c_uint32),
        ("ppEnabledLayerNames", ctypes.c_void_p),
        ("enabledExtensionCount", ctypes.c_uint32),
        ("ppEnabledExtensionNames", ctypes.c_void_p),
        ("pEnabledFeatures", ctypes.c_void_p),
    ]

class VkCommandPoolCreateInfo(ctypes.Structure):
    _fields_ = [
        ("sType", ctypes.c_uint32),
        ("pNext", ctypes.c_void_p),
        ("flags", ctypes.c_uint32),
        ("queueFamilyIndex", ctypes.c_uint32),
    ]

class VkCommandBufferAllocateInfo(ctypes.Structure):
    _fields_ = [
        ("sType", ctypes.c_uint32),
        ("pNext", ctypes.c_void_p),
        ("commandPool", ctypes.c_uint64),
        ("level", ctypes.c_uint32),
        ("commandBufferCount", ctypes.c_uint32),
    ]

class VkCommandBufferBeginInfo(ctypes.Structure):
    _fields_ = [
        ("sType", ctypes.c_uint32),
        ("pNext", ctypes.c_void_p),
        ("flags", ctypes.c_uint32),
        ("pInheritanceInfo", ctypes.c_void_p),
    ]

class VkFenceCreateInfo(ctypes.Structure):
    _fields_ = [
        ("sType", ctypes.c_uint32),
        ("pNext", ctypes.c_void_p),
        ("flags", ctypes.c_uint32),
    ]

class VkSubmitInfo(ctypes.Structure):
    _fields_ = [
        ("sType", ctypes.c_uint32),
        ("pNext", ctypes.c_void_p),
        ("waitSemaphoreCount", ctypes.c_uint32),
        ("pWaitSemaphores", ctypes.c_void_p),
        ("pWaitDstStageMask", ctypes.c_void_p),
        ("commandBufferCount", ctypes.c_uint32),
        ("pCommandBuffers", ctypes.POINTER(ctypes.c_void_p)),
        ("signalSemaphoreCount", ctypes.c_uint32),
        ("pSignalSemaphores", ctypes.c_void_p),
    ]

class VkPhysicalDeviceDriverProperties(ctypes.Structure):
    _fields_ = [
        ("sType", ctypes.c_uint32),
        ("pNext", ctypes.c_void_p),
        ("driverID", ctypes.c_uint32),
        ("driverName", ctypes.c_char * 256),
        ("driverInfo", ctypes.c_char * 256),
        ("conformanceVersion", ctypes.c_uint8 * 4),
    ]

def probe_vulkan(family):
    vk = load_cdll(("libvulkan.so.1", "libvulkan.so"))
    if vk is None:
        sys.stderr.write("native-probe: failed to load libvulkan.so.1\n")
        return False

    try:
        vk.vkCreateInstance.argtypes = [ctypes.POINTER(VkInstanceCreateInfo), ctypes.c_void_p, ctypes.POINTER(ctypes.c_void_p)]
        vk.vkCreateInstance.restype = ctypes.c_int32
        vk.vkDestroyInstance.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
        vk.vkDestroyInstance.restype = None
        vk.vkEnumeratePhysicalDevices.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_uint32), ctypes.POINTER(ctypes.c_void_p)]
        vk.vkEnumeratePhysicalDevices.restype = ctypes.c_int32
        vk.vkGetPhysicalDeviceProperties.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
        vk.vkGetPhysicalDeviceProperties.restype = None
        vk.vkGetPhysicalDeviceQueueFamilyProperties.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_uint32), ctypes.POINTER(VkQueueFamilyProperties)]
        vk.vkGetPhysicalDeviceQueueFamilyProperties.restype = None
        vk.vkCreateDevice.argtypes = [ctypes.c_void_p, ctypes.POINTER(VkDeviceCreateInfo), ctypes.c_void_p, ctypes.POINTER(ctypes.c_void_p)]
        vk.vkCreateDevice.restype = ctypes.c_int32
        vk.vkDestroyDevice.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
        vk.vkDestroyDevice.restype = None
        vk.vkGetDeviceQueue.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_uint32, ctypes.POINTER(ctypes.c_void_p)]
        vk.vkGetDeviceQueue.restype = None
        vk.vkCreateCommandPool.argtypes = [ctypes.c_void_p, ctypes.POINTER(VkCommandPoolCreateInfo), ctypes.c_void_p, ctypes.POINTER(ctypes.c_uint64)]
        vk.vkCreateCommandPool.restype = ctypes.c_int32
        vk.vkDestroyCommandPool.argtypes = [ctypes.c_void_p, ctypes.c_uint64, ctypes.c_void_p]
        vk.vkDestroyCommandPool.restype = None
        vk.vkAllocateCommandBuffers.argtypes = [ctypes.c_void_p, ctypes.POINTER(VkCommandBufferAllocateInfo), ctypes.POINTER(ctypes.c_void_p)]
        vk.vkAllocateCommandBuffers.restype = ctypes.c_int32
        vk.vkFreeCommandBuffers.argtypes = [ctypes.c_void_p, ctypes.c_uint64, ctypes.c_uint32, ctypes.POINTER(ctypes.c_void_p)]
        vk.vkFreeCommandBuffers.restype = None
        vk.vkBeginCommandBuffer.argtypes = [ctypes.c_void_p, ctypes.POINTER(VkCommandBufferBeginInfo)]
        vk.vkBeginCommandBuffer.restype = ctypes.c_int32
        vk.vkEndCommandBuffer.argtypes = [ctypes.c_void_p]
        vk.vkEndCommandBuffer.restype = ctypes.c_int32
        vk.vkCreateFence.argtypes = [ctypes.c_void_p, ctypes.POINTER(VkFenceCreateInfo), ctypes.c_void_p, ctypes.POINTER(ctypes.c_uint64)]
        vk.vkCreateFence.restype = ctypes.c_int32
        vk.vkDestroyFence.argtypes = [ctypes.c_void_p, ctypes.c_uint64, ctypes.c_void_p]
        vk.vkDestroyFence.restype = None
        vk.vkQueueSubmit.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.POINTER(VkSubmitInfo), ctypes.c_uint64]
        vk.vkQueueSubmit.restype = ctypes.c_int32
        vk.vkWaitForFences.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.POINTER(ctypes.c_uint64), ctypes.c_uint32, ctypes.c_uint64]
        vk.vkWaitForFences.restype = ctypes.c_int32
        vk.vkQueueWaitIdle.argtypes = [ctypes.c_void_p]
        vk.vkQueueWaitIdle.restype = ctypes.c_int32
    except AttributeError as e:
        sys.stderr.write(f"native-probe: libvulkan missing symbol: {e}\n")
        return False

    get_inst_proc = getattr(vk, "vkGetInstanceProcAddr", None)
    if get_inst_proc is not None:
        get_inst_proc.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
        get_inst_proc.restype = ctypes.c_void_p
    dev_wait_idle = getattr(vk, "vkDeviceWaitIdle", None)
    if dev_wait_idle is not None:
        dev_wait_idle.argtypes = [ctypes.c_void_p]
        dev_wait_idle.restype = ctypes.c_int32

    instance = ctypes.c_void_p()
    rc = -1
    for api_ver in ((1 << 22) | (1 << 12), (1 << 22)):
        app_info = VkApplicationInfo(
            sType=0,
            pNext=None,
            pApplicationName=b"droidspaces-gpu-probe",
            applicationVersion=1,
            pEngineName=b"droidspaces-gpu-probe",
            engineVersion=1,
            apiVersion=api_ver,
        )
        ici = VkInstanceCreateInfo(
            sType=1,
            pNext=None,
            flags=0,
            pApplicationInfo=ctypes.pointer(app_info),
            enabledLayerCount=0,
            ppEnabledLayerNames=None,
            enabledExtensionCount=0,
            ppEnabledExtensionNames=None,
        )
        rc = vk.vkCreateInstance(ctypes.byref(ici), None, ctypes.byref(instance))
        if rc == 0 and instance.value:
            break
        if rc != -9:  # VK_ERROR_INCOMPATIBLE_DRIVER
            break
    if rc != 0 or not instance.value:
        sys.stderr.write(f"native-probe: vkCreateInstance failed (rc={rc})\n")
        return False

    skip_instance_destroy = False
    try:
        props2_fn = None
        if get_inst_proc is not None:
            p = get_inst_proc(instance, b"vkGetPhysicalDeviceProperties2")
            if p:
                props2_fn = ctypes.CFUNCTYPE(None, ctypes.c_void_p, ctypes.c_void_p)(p)

        count = ctypes.c_uint32(0)
        rc = vk.vkEnumeratePhysicalDevices(instance, ctypes.byref(count), None)
        if rc not in (0, 5) or count.value == 0:
            sys.stderr.write(f"native-probe: no Vulkan physical devices (rc={rc}, count={count.value})\n")
            return False

        phys_arr = (ctypes.c_void_p * count.value)()
        rc = vk.vkEnumeratePhysicalDevices(instance, ctypes.byref(count), phys_arr)
        if rc not in (0, 5) or count.value == 0:
            sys.stderr.write(f"native-probe: vkEnumeratePhysicalDevices failed (rc={rc})\n")
            return False

        for i in range(count.value):
            phys = ctypes.c_void_p(phys_arr[i])
            if not phys.value:
                continue
            props_buf = ctypes.create_string_buffer(1024)
            vk.vkGetPhysicalDeviceProperties(phys, props_buf)
            api_ver, _drv_ver, _vid, _did, dev_type = struct.unpack_from("<IIIII", props_buf.raw, 0)
            dev_name = props_buf.raw[20:276].split(b"\x00", 1)[0].decode("utf-8", "replace")
            drv_name = ""
            drv_info = ""
            if props2_fn is not None and api_ver >= ((1 << 22) | (2 << 12)):
                drv_props = VkPhysicalDeviceDriverProperties(sType=1000196000, pNext=None)
                p2_buf = ctypes.create_string_buffer(1040)
                struct.pack_into("<IIQ", p2_buf, 0, 1000059001, 0, ctypes.addressof(drv_props))
                props2_fn(phys, p2_buf)
                drv_name = bytes(drv_props.driverName).split(b"\x00", 1)[0].decode("utf-8", "replace")
                drv_info = bytes(drv_props.driverInfo).split(b"\x00", 1)[0].decode("utf-8", "replace")

            if family == "software":
                if dev_type != 4:  # VK_PHYSICAL_DEVICE_TYPE_CPU
                    continue
            else:
                if dev_type not in (1, 2, 3):  # INTEGRATED, DISCRETE, VIRTUAL
                    continue
            if not vk_attr_ok(family, dev_name, drv_name, drv_info):
                continue

            qcount = ctypes.c_uint32(0)
            vk.vkGetPhysicalDeviceQueueFamilyProperties(phys, ctypes.byref(qcount), None)
            if qcount.value == 0:
                continue
            qarr = (VkQueueFamilyProperties * qcount.value)()
            vk.vkGetPhysicalDeviceQueueFamilyProperties(phys, ctypes.byref(qcount), qarr)

            chosen_q = -1
            for qi in range(qcount.value):
                if qarr[qi].queueCount > 0 and (qarr[qi].queueFlags & 0x1):  # GRAPHICS
                    chosen_q = qi
                    break
            if chosen_q < 0:
                for qi in range(qcount.value):
                    if qarr[qi].queueCount > 0 and (qarr[qi].queueFlags & 0x2):  # COMPUTE
                        chosen_q = qi
                        break
            if chosen_q < 0:
                for qi in range(qcount.value):
                    if qarr[qi].queueCount > 0:
                        chosen_q = qi
                        break
            if chosen_q < 0:
                continue

            prio = (ctypes.c_float * 1)(1.0)
            qci = VkDeviceQueueCreateInfo(
                sType=2,
                pNext=None,
                flags=0,
                queueFamilyIndex=chosen_q,
                queueCount=1,
                pQueuePriorities=prio,
            )
            dci = VkDeviceCreateInfo(
                sType=3,
                pNext=None,
                flags=0,
                queueCreateInfoCount=1,
                pQueueCreateInfos=ctypes.pointer(qci),
                enabledLayerCount=0,
                ppEnabledLayerNames=None,
                enabledExtensionCount=0,
                ppEnabledExtensionNames=None,
                pEnabledFeatures=None,
            )
            device = ctypes.c_void_p()
            if vk.vkCreateDevice(phys, ctypes.byref(dci), None, ctypes.byref(device)) != 0 or not device.value:
                continue

            queue = ctypes.c_void_p()
            pool = ctypes.c_uint64(0)
            cmdbuf = ctypes.c_void_p()
            fence = ctypes.c_uint64(0)
            submitted = False
            completed = False
            try:
                vk.vkGetDeviceQueue(device, chosen_q, 0, ctypes.byref(queue))
                if not queue.value:
                    continue

                cpci = VkCommandPoolCreateInfo(sType=39, pNext=None, flags=0, queueFamilyIndex=chosen_q)
                if vk.vkCreateCommandPool(device, ctypes.byref(cpci), None, ctypes.byref(pool)) != 0 or not pool.value:
                    continue

                cbai = VkCommandBufferAllocateInfo(sType=40, pNext=None, commandPool=pool.value, level=0, commandBufferCount=1)
                if vk.vkAllocateCommandBuffers(device, ctypes.byref(cbai), ctypes.byref(cmdbuf)) != 0 or not cmdbuf.value:
                    continue

                cbbi = VkCommandBufferBeginInfo(sType=42, pNext=None, flags=0x1, pInheritanceInfo=None)
                if vk.vkBeginCommandBuffer(cmdbuf, ctypes.byref(cbbi)) != 0:
                    continue
                if vk.vkEndCommandBuffer(cmdbuf) != 0:
                    continue

                fci = VkFenceCreateInfo(sType=8, pNext=None, flags=0)
                if vk.vkCreateFence(device, ctypes.byref(fci), None, ctypes.byref(fence)) != 0 or not fence.value:
                    continue

                cb_arr = (ctypes.c_void_p * 1)(cmdbuf)
                si = VkSubmitInfo(
                    sType=4,
                    pNext=None,
                    waitSemaphoreCount=0,
                    pWaitSemaphores=None,
                    pWaitDstStageMask=None,
                    commandBufferCount=1,
                    pCommandBuffers=cb_arr,
                    signalSemaphoreCount=0,
                    pSignalSemaphores=None,
                )
                if vk.vkQueueSubmit(queue, 1, ctypes.byref(si), fence.value) != 0:
                    continue
                submitted = True
                if vk.vkWaitForFences(device, 1, ctypes.byref(fence), 1, 5_000_000_000) == 0:
                    completed = vk.vkQueueWaitIdle(queue) == 0
                    if completed:
                        return True
            finally:
                safe_to_destroy = True
                if submitted and not completed:
                    if dev_wait_idle is not None:
                        quiesce_rc = dev_wait_idle(device)
                    else:
                        quiesce_rc = vk.vkQueueWaitIdle(queue)
                    safe_to_destroy = quiesce_rc in (0, -4)  # VK_SUCCESS or VK_ERROR_DEVICE_LOST
                if safe_to_destroy:
                    if fence.value:
                        vk.vkDestroyFence(device, fence.value, None)
                    if cmdbuf.value and pool.value:
                        vk.vkFreeCommandBuffers(device, pool.value, 1, ctypes.byref(cmdbuf))
                    if pool.value:
                        vk.vkDestroyCommandPool(device, pool.value, None)
                    vk.vkDestroyDevice(device, None)
                else:
                    skip_instance_destroy = True
            if skip_instance_destroy:
                sys.stderr.write("native-probe: Vulkan device failed to quiesce after timeout; skipping teardown of in-flight resources\n")
                return False

        kind_label = "software" if family == "software" else "hardware"
        sys.stderr.write(f"native-probe: no matching {kind_label} Vulkan device passed submit check\n")
        return False
    finally:
        if not skip_instance_destroy:
            vk.vkDestroyInstance(instance, None)

def optional_dmabuf_check(egl, dpy, egl_exts):
    if "egl_ext_image_dma_buf_import" not in egl_exts.lower():
        return True
    heap_path = None
    for cand in ("/dev/dma_heap/system", "/dev/dma_heap/system-uncached"):
        try:
            if stat.S_ISCHR(os.stat(cand).st_mode):
                heap_path = cand
                break
        except OSError:
            continue
    if heap_path is None:
        return True

    get_proc = egl.eglGetProcAddress
    p_create = get_proc(b"eglCreateImageKHR")
    p_destroy = get_proc(b"eglDestroyImageKHR")
    if not p_create or not p_destroy:
        return True
    eglCreateImageKHR = ctypes.CFUNCTYPE(ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_uint32, ctypes.c_void_p, ctypes.POINTER(ctypes.c_int32))(p_create)
    eglDestroyImageKHR = ctypes.CFUNCTYPE(ctypes.c_uint32, ctypes.c_void_p, ctypes.c_void_p)(p_destroy)

    heap_fd = -1
    dmabuf_fd = -1
    try:
        try:
            heap_fd = os.open(heap_path, os.O_RDWR | os.O_CLOEXEC)
        except OSError as e:
            if e.errno in (errno.EPERM, errno.EACCES, errno.ENODEV, errno.ENOENT):
                return True
            return True
        alloc = bytearray(struct.pack("<QIIQ", 64 * 64 * 4, 0, os.O_RDWR | os.O_CLOEXEC, 0))
        try:
            fcntl.ioctl(heap_fd, 0xC0184800, alloc, True)
        except OSError as e:
            if e.errno in (errno.ENOTTY, errno.EPERM, errno.EACCES, errno.EINVAL, errno.ENOSYS, errno.ENODEV):
                return True
            return False
        _len, dmabuf_fd, _flags, _hflags = struct.unpack_from("<QIIQ", alloc, 0)
        attribs = (ctypes.c_int32 * 13)(
            0x3057, 64,          # EGL_WIDTH
            0x3056, 64,          # EGL_HEIGHT
            0x3271, 0x34324241,  # EGL_LINUX_DRM_FOURCC_EXT, DRM_FORMAT_ABGR8888
            0x3272, dmabuf_fd,   # EGL_DMA_BUF_PLANE0_FD_EXT
            0x3273, 0,           # EGL_DMA_BUF_PLANE0_OFFSET_EXT
            0x3274, 256,         # EGL_DMA_BUF_PLANE0_PITCH_EXT
            0x3038,              # EGL_NONE
        )
        img = eglCreateImageKHR(dpy, None, 0x3270, None, attribs)  # EGL_LINUX_DMA_BUF_EXT
        if not img:
            sys.stderr.write("native-probe: eglCreateImageKHR DMA-BUF import failed\n")
            return False
        eglDestroyImageKHR(dpy, img)
        return True
    finally:
        if dmabuf_fd >= 0:
            try:
                os.close(dmabuf_fd)
            except OSError:
                pass
        if heap_fd >= 0:
            try:
                os.close(heap_fd)
            except OSError:
                pass

def probe_egl_gles(family, renderer):
    egl = load_cdll(("libEGL.so.1", "libEGL.so"))
    gles = load_cdll(("libGLESv2.so.2", "libGLESv2.so"))
    if egl is None or gles is None:
        sys.stderr.write("native-probe: failed to load libEGL.so.1 or libGLESv2.so.2\n")
        return False

    try:
        egl.eglGetProcAddress.argtypes = [ctypes.c_char_p]
        egl.eglGetProcAddress.restype = ctypes.c_void_p
        egl.eglGetDisplay.argtypes = [ctypes.c_void_p]
        egl.eglGetDisplay.restype = ctypes.c_void_p
        egl.eglInitialize.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_int32), ctypes.POINTER(ctypes.c_int32)]
        egl.eglInitialize.restype = ctypes.c_uint32
        egl.eglTerminate.argtypes = [ctypes.c_void_p]
        egl.eglTerminate.restype = ctypes.c_uint32
        egl.eglBindAPI.argtypes = [ctypes.c_uint32]
        egl.eglBindAPI.restype = ctypes.c_uint32
        egl.eglQueryString.argtypes = [ctypes.c_void_p, ctypes.c_int32]
        egl.eglQueryString.restype = ctypes.c_char_p
        egl.eglChooseConfig.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_int32), ctypes.POINTER(ctypes.c_void_p), ctypes.c_int32, ctypes.POINTER(ctypes.c_int32)]
        egl.eglChooseConfig.restype = ctypes.c_uint32
        egl.eglCreateContext.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p, ctypes.POINTER(ctypes.c_int32)]
        egl.eglCreateContext.restype = ctypes.c_void_p
        egl.eglDestroyContext.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
        egl.eglDestroyContext.restype = ctypes.c_uint32
        egl.eglCreatePbufferSurface.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.POINTER(ctypes.c_int32)]
        egl.eglCreatePbufferSurface.restype = ctypes.c_void_p
        egl.eglDestroySurface.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
        egl.eglDestroySurface.restype = ctypes.c_uint32
        egl.eglMakeCurrent.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p]
        egl.eglMakeCurrent.restype = ctypes.c_uint32

        gles.glGetString.argtypes = [ctypes.c_uint32]
        gles.glGetString.restype = ctypes.c_char_p
        gles.glGetError.argtypes = []
        gles.glGetError.restype = ctypes.c_uint32
        gles.glGenFramebuffers.argtypes = [ctypes.c_int32, ctypes.POINTER(ctypes.c_uint32)]
        gles.glGenFramebuffers.restype = None
        gles.glDeleteFramebuffers.argtypes = [ctypes.c_int32, ctypes.POINTER(ctypes.c_uint32)]
        gles.glDeleteFramebuffers.restype = None
        gles.glBindFramebuffer.argtypes = [ctypes.c_uint32, ctypes.c_uint32]
        gles.glBindFramebuffer.restype = None
        gles.glGenTextures.argtypes = [ctypes.c_int32, ctypes.POINTER(ctypes.c_uint32)]
        gles.glGenTextures.restype = None
        gles.glDeleteTextures.argtypes = [ctypes.c_int32, ctypes.POINTER(ctypes.c_uint32)]
        gles.glDeleteTextures.restype = None
        gles.glBindTexture.argtypes = [ctypes.c_uint32, ctypes.c_uint32]
        gles.glBindTexture.restype = None
        gles.glTexImage2D.argtypes = [ctypes.c_uint32, ctypes.c_int32, ctypes.c_int32, ctypes.c_int32, ctypes.c_int32, ctypes.c_int32, ctypes.c_uint32, ctypes.c_uint32, ctypes.c_void_p]
        gles.glTexImage2D.restype = None
        gles.glFramebufferTexture2D.argtypes = [ctypes.c_uint32, ctypes.c_uint32, ctypes.c_uint32, ctypes.c_uint32, ctypes.c_int32]
        gles.glFramebufferTexture2D.restype = None
        gles.glCheckFramebufferStatus.argtypes = [ctypes.c_uint32]
        gles.glCheckFramebufferStatus.restype = ctypes.c_uint32
        gles.glViewport.argtypes = [ctypes.c_int32, ctypes.c_int32, ctypes.c_int32, ctypes.c_int32]
        gles.glViewport.restype = None
        gles.glClearColor.argtypes = [ctypes.c_float, ctypes.c_float, ctypes.c_float, ctypes.c_float]
        gles.glClearColor.restype = None
        gles.glClear.argtypes = [ctypes.c_uint32]
        gles.glClear.restype = None
        gles.glFinish.argtypes = []
        gles.glFinish.restype = None
        gles.glReadPixels.argtypes = [ctypes.c_int32, ctypes.c_int32, ctypes.c_int32, ctypes.c_int32, ctypes.c_uint32, ctypes.c_uint32, ctypes.c_void_p]
        gles.glReadPixels.restype = None
    except AttributeError as e:
        sys.stderr.write(f"native-probe: libEGL/libGLESv2 missing symbol: {e}\n")
        return False

    get_plat_dpy = getattr(egl, "eglGetPlatformDisplay", None)
    if get_plat_dpy is not None:
        get_plat_dpy.argtypes = [ctypes.c_uint32, ctypes.c_void_p, ctypes.POINTER(ctypes.c_ssize_t)]
        get_plat_dpy.restype = ctypes.c_void_p
    get_plat_dpy_ext = None
    p = egl.eglGetProcAddress(b"eglGetPlatformDisplayEXT")
    if p:
        get_plat_dpy_ext = ctypes.CFUNCTYPE(ctypes.c_void_p, ctypes.c_uint32, ctypes.c_void_p, ctypes.POINTER(ctypes.c_int32))(p)

    def platform_display(plat_enum, native_dpy):
        if get_plat_dpy is not None:
            d = get_plat_dpy(plat_enum, native_dpy, None)
            if d:
                return d
        if get_plat_dpy_ext is not None:
            d = get_plat_dpy_ext(plat_enum, native_dpy, None)
            if d:
                return d
        return None

    displays = []
    # a. Surfaceless Mesa platform
    d = platform_display(0x31DD, None)
    if d:
        displays.append(d)

    # b. EGL_EXT_device_enumeration / EGL_PLATFORM_DEVICE_EXT
    #    Hardware mode skips software devices; software mode prefers software devices only.
    p_qd = egl.eglGetProcAddress(b"eglQueryDevicesEXT")
    p_qds = egl.eglGetProcAddress(b"eglQueryDeviceStringEXT")
    if p_qd and p_qds:
        eglQueryDevicesEXT = ctypes.CFUNCTYPE(ctypes.c_uint32, ctypes.c_int32, ctypes.POINTER(ctypes.c_void_p), ctypes.POINTER(ctypes.c_int32))(p_qd)
        eglQueryDeviceStringEXT = ctypes.CFUNCTYPE(ctypes.c_char_p, ctypes.c_void_p, ctypes.c_int32)(p_qds)
        num_devs = ctypes.c_int32(0)
        if eglQueryDevicesEXT(0, None, ctypes.byref(num_devs)) and num_devs.value > 0:
            devs = (ctypes.c_void_p * num_devs.value)()
            if eglQueryDevicesEXT(num_devs.value, devs, ctypes.byref(num_devs)):
                sw_displays = []
                for di in range(num_devs.value):
                    dev = ctypes.c_void_p(devs[di])
                    ext_raw = eglQueryDeviceStringEXT(dev, 0x3055)
                    ext_str = ext_raw.decode("utf-8", "replace").lower() if ext_raw else ""
                    is_sw_dev = "egl_mesa_device_software" in ext_str
                    if family == "software":
                        if not is_sw_dev:
                            continue
                        dd = platform_display(0x313F, dev)
                        if dd:
                            sw_displays.append(dd)
                    else:
                        if is_sw_dev:
                            continue
                        dd = platform_display(0x313F, dev)
                        if dd:
                            displays.append(dd)
                if sw_displays:
                    displays = sw_displays + displays

    # c. Default display fallback
    def_dpy = egl.eglGetDisplay(None)
    if def_dpy:
        displays.append(def_dpy)

    for dpy in displays:
        major = ctypes.c_int32(0)
        minor = ctypes.c_int32(0)
        if not egl.eglInitialize(dpy, ctypes.byref(major), ctypes.byref(minor)):
            continue
        ctx = None
        surf = None
        fbo = ctypes.c_uint32(0)
        tex = ctypes.c_uint32(0)
        try:
            if not egl.eglBindAPI(0x30A0):  # EGL_OPENGL_ES_API
                continue
            exts_raw = egl.eglQueryString(dpy, 0x3055)
            exts = exts_raw.decode("utf-8", "replace") if exts_raw else ""
            has_surfaceless = "EGL_KHR_surfaceless_context" in exts

            cfg = ctypes.c_void_p()
            ncfg = ctypes.c_int32(0)
            used_pbuffer = False
            if has_surfaceless:
                attribs_sl = (ctypes.c_int32 * 13)(
                    0x3040, 0x0004,  # EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT
                    0x3033, 0,       # EGL_SURFACE_TYPE, 0
                    0x3024, 8,       # EGL_RED_SIZE
                    0x3023, 8,       # EGL_GREEN_SIZE
                    0x3022, 8,       # EGL_BLUE_SIZE
                    0x3021, 8,       # EGL_ALPHA_SIZE
                    0x3038,          # EGL_NONE
                )
                if not egl.eglChooseConfig(dpy, attribs_sl, ctypes.byref(cfg), 1, ctypes.byref(ncfg)) or ncfg.value == 0:
                    cfg = ctypes.c_void_p()
            if not cfg.value:
                attribs_pb = (ctypes.c_int32 * 13)(
                    0x3040, 0x0004,  # EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT
                    0x3033, 0x0001,  # EGL_SURFACE_TYPE, EGL_PBUFFER_BIT
                    0x3024, 8,
                    0x3023, 8,
                    0x3022, 8,
                    0x3021, 8,
                    0x3038,
                )
                if not egl.eglChooseConfig(dpy, attribs_pb, ctypes.byref(cfg), 1, ctypes.byref(ncfg)) or ncfg.value == 0:
                    continue
                pb_attribs = (ctypes.c_int32 * 5)(0x3057, 16, 0x3056, 16, 0x3038)
                surf = egl.eglCreatePbufferSurface(dpy, cfg, pb_attribs)
                if not surf:
                    continue
                used_pbuffer = True

            ctx_attribs = (ctypes.c_int32 * 3)(0x3098, 2, 0x3038)  # EGL_CONTEXT_CLIENT_VERSION, 2
            ctx = egl.eglCreateContext(dpy, cfg, None, ctx_attribs)
            if not ctx:
                continue
            if not egl.eglMakeCurrent(dpy, surf if used_pbuffer else None, surf if used_pbuffer else None, ctx):
                continue

            rend_raw = gles.glGetString(0x1F01)  # GL_RENDERER
            vend_raw = gles.glGetString(0x1F00)  # GL_VENDOR
            gl_renderer = rend_raw.decode("utf-8", "replace") if rend_raw else ""
            gl_vendor = vend_raw.decode("utf-8", "replace") if vend_raw else ""
            if not gl_attr_ok(family, renderer, gl_renderer):
                continue
            if family != "software" and is_sw_text(gl_vendor.lower()):
                continue

            # Drain any stale errors
            for _ in range(8):
                if gles.glGetError() == 0:
                    break

            gles.glGenFramebuffers(1, ctypes.byref(fbo))
            gles.glBindFramebuffer(0x8D40, fbo.value)
            gles.glGenTextures(1, ctypes.byref(tex))
            gles.glBindTexture(0x0DE1, tex.value)
            gles.glTexImage2D(0x0DE1, 0, 0x1908, 16, 16, 0, 0x1908, 0x1401, None)
            gles.glFramebufferTexture2D(0x8D40, 0x8CE0, 0x0DE1, tex.value, 0)
            if gles.glCheckFramebufferStatus(0x8D40) != 0x8CD5:
                continue
            gles.glViewport(0, 0, 16, 16)

            def check_clear_color(fr, fg, fb, fa, exp):
                gles.glClearColor(fr, fg, fb, fa)
                gles.glClear(0x00004000)  # GL_COLOR_BUFFER_BIT
                gles.glFinish()
                px = (ctypes.c_uint8 * 4)(0, 0, 0, 0)
                gles.glReadPixels(8, 8, 1, 1, 0x1908, 0x1401, px)
                if gles.glGetError() != 0:
                    return False
                got = (px[0], px[1], px[2], px[3])
                return all(abs(g - e) <= 3 for g, e in zip(got, exp))

            if not check_clear_color(0.2, 0.6, 0.8, 1.0, (51, 153, 204, 255)):
                continue
            if not check_clear_color(0.8, 0.25, 0.4, 1.0, (204, 64, 102, 255)):
                continue

            if family != "software":
                if not optional_dmabuf_check(egl, dpy, exts):
                    continue

            return True
        finally:
            try:
                if fbo.value:
                    gles.glDeleteFramebuffers(1, ctypes.byref(fbo))
                if tex.value:
                    gles.glDeleteTextures(1, ctypes.byref(tex))
            except Exception:
                pass
            if ctx:
                egl.eglMakeCurrent(dpy, None, None, None)
                egl.eglDestroyContext(dpy, ctx)
            if surf:
                egl.eglDestroySurface(dpy, surf)
            egl.eglTerminate(dpy)

    sys.stderr.write("native-probe: no EGL/GLES display passed draw+readback verification\n")
    return False

def main():
    family = os.environ.get("DROIDSPACES_PROBE_GPU_FAMILY", "")
    renderer = os.environ.get("DROIDSPACES_PROBE_RENDERER", "")
    icd_path = os.environ.get("DROIDSPACES_PROBE_ICD_PATH", "")
    mali_dev = os.environ.get("DROIDSPACES_PROBE_MALI_DEVICE", "")
    drm_node = os.environ.get("DROIDSPACES_PROBE_DRM_NODE", "")
    dev_root = os.environ.get("DROIDSPACES_GPU_DEV_ROOT", "/dev")

    if family == "software":
        if icd_path:
            if not probe_vulkan(family):
                return 1
        if not probe_egl_gles(family, renderer):
            return 1
        return 0
    if family == "adreno-kgsl":
        if not check_dev_rw(dev_root, "/dev/kgsl-3d0"):
            sys.stderr.write("native-probe: /dev/kgsl-3d0 missing or not r/w\n")
            return 1
    elif family == "mali-kbase":
        if not check_dev_rw(dev_root, mali_dev):
            sys.stderr.write(f"native-probe: Mali device '{mali_dev}' missing or not r/w\n")
            return 1
    elif family == "drm":
        if drm_node == "none" or not check_dev_rw(dev_root, drm_node):
            sys.stderr.write(f"native-probe: DRM node '{drm_node}' missing or not r/w\n")
            return 1
    else:
        sys.stderr.write(f"native-probe: unsupported family '{family}'\n")
        return 1

    if renderer == "zink" or icd_path:
        if not probe_vulkan(family):
            return 1

    if not probe_egl_gles(family, renderer):
        return 1

    return 0

if __name__ == "__main__":
    sys.exit(main())
PY
)"
        timeout -k 1 "$eff_timeout" "${priv_cmd[@]}" env "${env_args[@]}" python3 -c "$native_probe_py" || rc=$?
    fi
    return "$rc"
}

check_device_for_family() {
    local family="$1" dev_root="$2" mali_dev="$3" drm_node="$4"
    case "$family" in
        adreno-kgsl)
            gpu_dev_accessible_rw_for_probe "$dev_root" /dev/kgsl-3d0
            ;;
        mali-kbase)
            [[ -n "$mali_dev" && "$mali_dev" != none ]] && gpu_dev_accessible_rw_for_probe "$dev_root" "$mali_dev"
            ;;
        drm)
            [[ -n "$drm_node" && "$drm_node" != none ]] && gpu_dev_accessible_rw_for_probe "$dev_root" "$drm_node"
            ;;
        software)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

probe_single_candidate() {
    local driver_id="$1" req_renderer="${2:-}" req_drm="${3:-}" custom_manifest="${4:-}" req_mali="${5:-}"
    local manifest_dir dev_root manifest_file mali_dev='' drm_node='none' renderer family
    local cand_timeout global_timeout eff_timeout

    gpu_resolve_probe_user || {
        init_err "Cannot resolve non-root desktop user for candidate probe."
        return 1
    }

    manifest_dir="$(gpu_cfg_manifest_dir)"
    dev_root="$(gpu_cfg_dev_root)"
    manifest_file="${custom_manifest:-$manifest_dir/${driver_id}.manifest}"

    if ! gpu_read_manifest "$manifest_file"; then
        init_err "Candidate '$driver_id' manifest missing or invalid: $manifest_file"
        return 1
    fi
    host_arch_matches "${GPU_MANIFEST[ARCH]}" || {
        init_err "Candidate '$driver_id' architecture mismatch (${GPU_MANIFEST[ARCH]})."
        return 1
    }
    manifest_paths_exist || {
        init_err "Candidate '$driver_id' required library/ICD files missing or unreadable by probe user."
        return 1
    }

    family="${GPU_MANIFEST[GPU_FAMILY]}"
    renderer="${req_renderer:-${GPU_MANIFEST[RENDERERS]%%,*}}"
    if ! gpu_validate_renderer "$renderer" || ! gpu_manifest_supports_renderer "${GPU_MANIFEST[RENDERERS]}" "$renderer"; then
        init_err "Candidate '$driver_id' does not support renderer '$renderer' (${GPU_MANIFEST[RENDERERS]})."
        return 1
    fi
    manifest_validate_icd_binding "$renderer" || return 1

    if [[ "$family" == mali-kbase ]]; then
        if [[ -n "$req_mali" && "$req_mali" != auto ]]; then
            if ! gpu_validate_mali_node_value "$req_mali" || [[ "$req_mali" == none ]]; then
                init_err "Invalid explicit MALI_DEVICE '$req_mali' for candidate '$driver_id'."
                return 1
            fi
            mali_dev="$req_mali"
        else
            mali_dev="$(gpu_first_mali_device_for_probe "$dev_root" || true)"
        fi
    else
        mali_dev='none'
    fi

    if [[ "$family" == drm ]]; then
        if [[ -n "$req_drm" && "$req_drm" != auto ]]; then
            if ! gpu_validate_drm_node_value "$req_drm" || [[ "$req_drm" == none ]]; then
                init_err "Invalid explicit DRM_RENDER_NODE '$req_drm' for candidate '$driver_id'."
                return 1
            fi
            drm_node="$req_drm"
        else
            drm_node="$(gpu_first_drm_render_node_for_probe "$dev_root" || printf 'none')"
        fi
    else
        if [[ -n "$req_drm" && "$req_drm" != auto ]]; then
            drm_node="$req_drm"
        else
            drm_node="$(gpu_first_drm_render_node_for_probe "$dev_root" || printf 'none')"
        fi
    fi

    if ! check_device_for_family "$family" "$dev_root" "$mali_dev" "$drm_node"; then
        init_err "Required device node for '$driver_id' ($family, mali=${mali_dev:-none}, drm=$drm_node) is missing or inaccessible in $dev_root."
        return 1
    fi

    cand_timeout="${DROIDSPACES_GPU_CANDIDATE_TIMEOUT:-12}"
    global_timeout="${DROIDSPACES_GPU_GLOBAL_TIMEOUT:-40}"
    eff_timeout="$cand_timeout"
    (( eff_timeout <= global_timeout )) || eff_timeout="$global_timeout"

    init_log "Probing explicit candidate: $driver_id ($family/$renderer, mali=${mali_dev:-none}, drm=$drm_node)"
    run_candidate_probe "$driver_id" "$family" "${GPU_MANIFEST[PROVIDER]}" "$renderer" "$drm_node" "${mali_dev:-none}" "$eff_timeout" "$dev_root"
}

validate_manual_mode() {
    local policy_driver="${GPU_POLICY[DRIVER_ID]:-${GPU_POLICY[PROVIDER]:-}}"
    local policy_family="${GPU_POLICY[GPU_FAMILY]:-}"
    local policy_renderer="${GPU_POLICY[RENDERER]:-}"
    local selected_file manifest_dir manifest_file dev_root mali_dev drm_node
    local cand_timeout global_timeout eff_timeout

    selected_file="$(gpu_cfg_selected_file)"
    manifest_dir="$(gpu_cfg_manifest_dir)"
    dev_root="$(gpu_cfg_dev_root)"

    if [[ "$policy_family" == inherit || "$policy_driver" == inherit ]]; then
        if [[ "$DRY_RUN" == true ]]; then
            printf 'DRY-RUN: manual inherit passthrough\n'
            return 0
        fi
        if [[ "$FORCE_REDETECT" == false && -e "$selected_file" && ! -L "$selected_file" ]]; then
            if gpu_read_selected "$selected_file" && \
               [[ "${GPU_SELECTED[MODE]}" == manual && "${GPU_SELECTED[GPU_FAMILY]}" == inherit ]]; then
                return 0
            fi
        fi
        gpu_write_selected_file manual inherit inherit inherit system none none || {
            init_err "Failed to write $selected_file atomically."
            return 1
        }
        return 0
    fi

    gpu_resolve_probe_user || {
        init_err "Cannot resolve non-root desktop user for manual profile validation."
        return 1
    }

    manifest_file="$manifest_dir/${policy_driver}.manifest"

    if ! gpu_read_manifest "$manifest_file"; then
        init_err "Manual profile '$policy_driver' manifest missing or invalid: $manifest_file. Run 'droidspaces-gpu' to configure."
        return 1
    fi
    host_arch_matches "${GPU_MANIFEST[ARCH]}" || {
        init_err "Manual profile '$policy_driver' architecture mismatch (${GPU_MANIFEST[ARCH]})."
        return 1
    }
    manifest_paths_exist || {
        init_err "Manual profile '$policy_driver' required library/ICD files missing or unreadable by probe user. Reinstall driver or run 'droidspaces-gpu'."
        return 1
    }

    local family="${GPU_MANIFEST[GPU_FAMILY]}"
    local version="${GPU_MANIFEST[DRIVER_VERSION]}"
    local renderer="$policy_renderer"
    if [[ -z "$renderer" ]]; then
        renderer="${GPU_MANIFEST[RENDERERS]%%,*}"
    fi
    if ! gpu_validate_renderer "$renderer" || ! gpu_manifest_supports_renderer "${GPU_MANIFEST[RENDERERS]}" "$renderer"; then
        init_err "Manual profile '$policy_driver' does not support renderer '$renderer' (available: ${GPU_MANIFEST[RENDERERS]})."
        return 1
    fi
    manifest_validate_icd_binding "$renderer" || return 1

    mali_dev="${GPU_POLICY[MALI_DEVICE]:-}"
    if [[ -z "$mali_dev" || "$mali_dev" == none ]]; then
        if [[ "$family" == mali-kbase ]]; then
            if [[ "$FORCE_REDETECT" == false && -e "$selected_file" && ! -L "$selected_file" ]] && \
               gpu_read_selected "$selected_file" && \
               [[ "${GPU_SELECTED[PROVIDER]}" == "$policy_driver" && \
                  -n "${GPU_SELECTED[MALI_DEVICE]:-}" && "${GPU_SELECTED[MALI_DEVICE]}" != none ]]; then
                mali_dev="${GPU_SELECTED[MALI_DEVICE]}"
            else
                mali_dev="$(gpu_first_mali_device_for_probe "$dev_root" || true)"
            fi
        else
            mali_dev='none'
        fi
    fi
    drm_node="$(gpu_first_drm_render_node_for_probe "$dev_root" || printf 'none')"
    if [[ -n "${GPU_POLICY[DRM_RENDER_NODE]:-}" ]]; then
        drm_node="${GPU_POLICY[DRM_RENDER_NODE]}"
    fi

    if ! check_device_for_family "$family" "$dev_root" "$mali_dev" "$drm_node"; then
        init_err "Required device node for manual profile '$policy_driver' ($family) is missing or inaccessible in $dev_root. Run 'droidspaces-gpu' to recover."
        return 1
    fi

    # If selected.conf already matches manual policy and not --force-redetect, avoid extra probes.
    if [[ "$FORCE_REDETECT" == false && -e "$selected_file" && ! -L "$selected_file" ]]; then
        if gpu_read_selected "$selected_file" && \
           [[ "${GPU_SELECTED[MODE]}" == manual && \
              "${GPU_SELECTED[PROVIDER]}" == "$policy_driver" && \
              "${GPU_SELECTED[GPU_FAMILY]}" == "$family" && \
              "${GPU_SELECTED[RENDERER]}" == "$renderer" && \
              "${GPU_SELECTED[DRIVER_VERSION]}" == "$version" && \
              "${GPU_SELECTED[DRM_RENDER_NODE]:-}" == "$drm_node" && \
              "${GPU_SELECTED[MALI_DEVICE]:-none}" == "${mali_dev:-none}" ]]; then
            local sha_ok=true
            if [[ -n "${GPU_SELECTED[MANIFEST_SHA256]:-}" ]]; then
                [[ "$(gpu_file_sha256 "$manifest_file" 2>/dev/null || true)" == "${GPU_SELECTED[MANIFEST_SHA256]}" ]] || sha_ok=false
            fi
            if [[ "$sha_ok" == true ]]; then
                init_log "Manual selection already valid ($policy_driver/$renderer); skipping probe."
                return 0
            fi
        fi
    fi

    cand_timeout="${DROIDSPACES_GPU_CANDIDATE_TIMEOUT:-12}"
    global_timeout="${DROIDSPACES_GPU_GLOBAL_TIMEOUT:-40}"
    eff_timeout="$cand_timeout"
    (( eff_timeout <= global_timeout )) || eff_timeout="$global_timeout"

    init_log "Validating manual GPU profile: $policy_driver ($family/$renderer)"
    if ! run_candidate_probe "$policy_driver" "$family" "${GPU_MANIFEST[PROVIDER]}" "$renderer" "$drm_node" "${mali_dev:-none}" "$eff_timeout" "$dev_root"; then
        init_err "Manual GPU profile '$policy_driver' ($renderer) probe failed; preserving existing configuration without switching providers. Run 'droidspaces-gpu' to inspect or change."
        return 1
    fi

    if [[ "$DRY_RUN" == true ]]; then
        printf 'DRY-RUN: manual profile validated: driver=%s family=%s renderer=%s version=%s drm=%s mali=%s\n' \
            "$policy_driver" "$family" "$renderer" "$version" "$drm_node" "${mali_dev:-none}"
        return 0
    fi

    gpu_write_selected_file manual "$family" "$policy_driver" "$renderer" "$version" "$drm_node" "${mali_dev:-none}" || {
        init_err "Failed to write $selected_file atomically."
        return 1
    }
    init_log "Validated and saved manual GPU profile: $policy_driver ($renderer, $version)"
    return 0
}

read_and_increment_attempts() {
    local runtime_dir attempts_file max_attempts current=0
    runtime_dir="$(gpu_cfg_runtime_dir)"
    attempts_file="$runtime_dir/attempts"
    max_attempts="${DROIDSPACES_GPU_MAX_ATTEMPTS:-2}"
    [[ "$max_attempts" =~ ^[1-9][0-9]*$ ]] || max_attempts=2

    [[ ! -L "$attempts_file" ]] || {
        init_err "Unsafe attempts file symlink: $attempts_file"
        return 1
    }
    if [[ -f "$attempts_file" && -r "$attempts_file" ]]; then
        current="$(tr -d '[:space:]' < "$attempts_file" 2>/dev/null || printf '0')"
        [[ "$current" =~ ^[0-9]+$ ]] || current=0
    fi

    if [[ "$FORCE_REDETECT" == false && "$DRY_RUN" == false ]]; then
        if (( current >= max_attempts )); then
            init_err "GPU auto-detection retry limit reached ($current/$max_attempts attempts this boot). Run 'droidspaces-gpu' to diagnose or re-detect."
            return 1
        fi
    fi

    if [[ "$DRY_RUN" == false ]]; then
        local next=$((current + 1))
        [[ "$FORCE_REDETECT" == false ]] || next=1
        gpu_atomic_write "$attempts_file" 0644 "${next}"$'\n' || {
            init_err "Failed to update $attempts_file"
            return 1
        }
    fi
    return 0
}

main() {
    while (($# > 0)); do
        case "$1" in
            --force-redetect) FORCE_REDETECT=true; shift ;;
            --force-auto) FORCE_AUTO=true; shift ;;
            --dry-run) DRY_RUN=true; shift ;;
            --probe-candidate)
                (($# >= 2)) && [[ -n "$2" ]] || { printf 'gpu-init: --probe-candidate requires DRIVER_ID\n' >&2; return 2; }
                shift
                PROBE_CANDIDATE_ARGS=("$1")
                shift
                while (($# > 0)) && [[ "$1" != -* ]]; do
                    PROBE_CANDIDATE_ARGS+=("$1")
                    shift
                done
                ;;
            -h|--help) usage; return 0 ;;
            *) printf 'gpu-init: unsupported option: %s\n' "$1" >&2; return 2 ;;
        esac
    done

    if [[ "${DROIDSPACES_GPU_LOCK_HELD:-0}" != 1 ]]; then
        gpu_acquire_lock 30 || {
            printf 'gpu-init: failed to acquire GPU lock; another GPU operation is active.\n' >&2
            return 75
        }
        trap 'gpu_release_lock' EXIT
    fi

    if ((${#PROBE_CANDIDATE_ARGS[@]} > 0)); then
        probe_single_candidate "${PROBE_CANDIDATE_ARGS[@]}"
        return $?
    fi

    local policy_file selected_file manifest_dir dev_root
    policy_file="$(gpu_cfg_policy_file)"
    selected_file="$(gpu_cfg_selected_file)"
    manifest_dir="$(gpu_cfg_manifest_dir)"
    dev_root="$(gpu_cfg_dev_root)"

    local mode='auto'
    if [[ "$FORCE_AUTO" == false && ( -e "$policy_file" || -L "$policy_file" ) ]]; then
        if ! gpu_read_policy "$policy_file"; then
            init_err "Corrupt GPU policy file: $policy_file (preserved for inspection). Run 'droidspaces-gpu' to repair or restore."
            return 1
        fi
        mode="${GPU_POLICY[MODE]}"
    fi

    if [[ "$mode" == manual ]]; then
        validate_manual_mode
        return $?
    fi

    # MODE=auto (or policy absent or --force-auto)
    if [[ "$FORCE_REDETECT" == false && ( -e "$selected_file" || -L "$selected_file" ) ]]; then
        if ! gpu_read_selected "$selected_file"; then
            init_err "Corrupt GPU selected state file: $selected_file (preserved for inspection). Run 'droidspaces-gpu --redetect' or 'droidspaces-gpu --restore-previous' to recover."
            return 1
        fi
        local auto_valid=false
        if [[ "${GPU_SELECTED[GPU_FAMILY]}" == inherit || "${GPU_SELECTED[PROVIDER]}" == inherit ]]; then
            auto_valid=true
        else
            local auto_mf="$manifest_dir/${GPU_SELECTED[PROVIDER]}.manifest"
            if [[ -f "$auto_mf" && ! -L "$auto_mf" ]] && gpu_read_manifest "$auto_mf" && \
               [[ "${GPU_MANIFEST[DRIVER_VERSION]}" == "${GPU_SELECTED[DRIVER_VERSION]}" ]]; then
                if [[ -z "${GPU_SELECTED[MANIFEST_SHA256]:-}" ]] || \
                   [[ "$(gpu_file_sha256 "$auto_mf" 2>/dev/null || true)" == "${GPU_SELECTED[MANIFEST_SHA256]}" ]]; then
                    auto_valid=true
                fi
            fi
        fi
        if [[ "$auto_valid" == true ]]; then
            init_log "Valid selected.conf present (${GPU_SELECTED[PROVIDER]}/${GPU_SELECTED[RENDERER]}); exiting with zero probes."
            return 0
        fi
        init_log "Saved selected.conf (${GPU_SELECTED[PROVIDER]}) no longer matches installed manifest; re-running auto-detection."
    fi

    gpu_resolve_probe_user || {
        init_err "Cannot resolve non-root desktop user for GPU auto-detection."
        return 1
    }

    read_and_increment_attempts || return 1

    # Check accessible hardware nodes & allocators
    local has_kgsl=false mali_dev='' drm_node='none' allocators=()
    if gpu_dev_accessible_rw_for_probe "$dev_root" /dev/kgsl-3d0; then
        has_kgsl=true
    fi
    mali_dev="$(gpu_first_mali_device_for_probe "$dev_root" || true)"
    drm_node="$(gpu_first_drm_render_node_for_probe "$dev_root" || printf 'none')"
    for alloc in /dev/dma_heap/system /dev/dma_heap/system-uncached /dev/ion; do
        if [[ -e "$(gpu_dev_map "$dev_root" "$alloc")" ]]; then
            allocators+=("$alloc")
        fi
    done
    init_log "Hardware scan: kgsl=$has_kgsl mali=${mali_dev:-none} drm=$drm_node allocators=${allocators[*]:-none}"

    # Build ordered candidate list from installed manifests
    local -a candidates=()
    local -A seen_cand=()
    local hint mali_id

    if [[ "$has_kgsl" == true && -f "$manifest_dir/adreno.manifest" ]]; then
        candidates+=("adreno")
        seen_cand["adreno"]=1
    fi
    if [[ -n "$mali_dev" ]]; then
        hint="$(read_mali_model_hint)"
        while IFS= read -r mali_id; do
            [[ -n "$mali_id" && -z "${seen_cand[$mali_id]+present}" ]] || continue
            if [[ -f "$manifest_dir/${mali_id}.manifest" ]]; then
                candidates+=("$mali_id")
                seen_cand["$mali_id"]=1
            fi
        done < <(mali_candidate_order "$hint")
    fi
    if [[ "$drm_node" != none && -f "$manifest_dir/drm.manifest" && -z "${seen_cand[drm]+present}" ]]; then
        candidates+=("drm")
        seen_cand["drm"]=1
    fi

    if ((${#candidates[@]} == 0)); then
        init_err "No matching GPU hardware and driver manifest candidates found (kgsl=$has_kgsl, mali=${mali_dev:-none}, drm=$drm_node). Run 'droidspaces-gpu' to configure or install a driver."
        return 1
    fi

    local cand_timeout="${DROIDSPACES_GPU_CANDIDATE_TIMEOUT:-12}"
    local global_timeout="${DROIDSPACES_GPU_GLOBAL_TIMEOUT:-40}"
    [[ "$cand_timeout" =~ ^[1-9][0-9]*$ ]] || cand_timeout=12
    [[ "$global_timeout" =~ ^[1-9][0-9]*$ ]] || global_timeout=40
    local start_ts now_ts remaining eff_timeout
    start_ts="$(date +%s)"

    local driver_id manifest_file family renderer version rc
    for driver_id in "${candidates[@]}"; do
        now_ts="$(date +%s)"
        remaining=$((global_timeout - (now_ts - start_ts)))
        if ((remaining <= 0)); then
            init_err "Global GPU detection timeout (${global_timeout}s) exceeded. Run 'droidspaces-gpu' to configure manually or re-detect."
            return 1
        fi
        eff_timeout="$cand_timeout"
        (( eff_timeout <= remaining )) || eff_timeout="$remaining"

        manifest_file="$manifest_dir/${driver_id}.manifest"
        if ! gpu_read_manifest "$manifest_file"; then
            init_log "Skipping invalid manifest: $manifest_file"
            continue
        fi
        if ! host_arch_matches "${GPU_MANIFEST[ARCH]}"; then
            init_log "Skipping $driver_id: arch mismatch (${GPU_MANIFEST[ARCH]})"
            continue
        fi
        if ! manifest_paths_exist; then
            init_log "Skipping $driver_id: required paths missing on disk"
            continue
        fi

        family="${GPU_MANIFEST[GPU_FAMILY]}"
        version="${GPU_MANIFEST[DRIVER_VERSION]}"
        if [[ "$family" == mali-kbase ]] && gpu_manifest_supports_renderer "${GPU_MANIFEST[RENDERERS]}" zink; then
            renderer=zink
        elif [[ "$family" == adreno-kgsl ]] && gpu_manifest_supports_renderer "${GPU_MANIFEST[RENDERERS]}" kgsl; then
            renderer=kgsl
        else
            renderer="${GPU_MANIFEST[RENDERERS]%%,*}"
        fi
        gpu_validate_renderer "$renderer" || continue
        if ! manifest_validate_icd_binding "$renderer"; then
            init_log "Skipping $driver_id: ICD/provider validation failed"
            continue
        fi

        local cand_drm='none' cand_mali='none'
        [[ "$family" != drm ]] || cand_drm="$drm_node"
        [[ "$family" != mali-kbase ]] || cand_mali="${mali_dev:-none}"

        init_log "Probing candidate: $driver_id ($family/$renderer, timeout=${eff_timeout}s)"
        rc=0
        run_candidate_probe "$driver_id" "$family" "${GPU_MANIFEST[PROVIDER]}" "$renderer" "$cand_drm" "$cand_mali" "$eff_timeout" "$dev_root" || rc=$?
        if ((rc == 0)); then
            if [[ "$DRY_RUN" == true ]]; then
                printf 'DRY-RUN: would select driver=%s family=%s renderer=%s version=%s drm=%s mali=%s\n' \
                    "$driver_id" "$family" "$renderer" "$version" "$cand_drm" "$cand_mali"
                return 0
            fi
            gpu_write_selected_file auto "$family" "$driver_id" "$renderer" "$version" "$cand_drm" "$cand_mali" || {
                init_err "Failed to write $selected_file atomically."
                return 1
            }
            init_log "Selected GPU driver: $driver_id ($family/$renderer, version=$version, drm=$cand_drm, mali=$cand_mali)"
            return 0
        elif ((rc == 124 || rc == 137)); then
            init_log "Candidate $driver_id timed out after ${eff_timeout}s (rc=$rc)"
        else
            init_log "Candidate $driver_id failed probe (rc=$rc)"
        fi
    done

    init_err "All GPU candidates failed (${candidates[*]}). Will not silently fall back to software mode; run 'droidspaces-gpu' to diagnose or select a profile manually."
    return 1
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
