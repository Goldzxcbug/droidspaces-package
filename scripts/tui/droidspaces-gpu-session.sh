#!/usr/bin/env bash
set -euo pipefail

# Zero-probe GPU session wrapper.
# Installed to /usr/local/libexec/droidspaces/gpu-session-exec (mode 0755).
# STRICT ZERO-PROBE INVARIANT:
#   - NEVER reads /sys
#   - NEVER executes gpu-init, vulkaninfo, eglinfo, or glxinfo
#   - NEVER hashes .so files or creates graphical contexts

DS_GPU_SESSION_SCRIPT_PATH="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/$(basename -- "${BASH_SOURCE[0]}")"
DS_GPU_SESSION_LIB_DIR="${DROIDSPACES_GPU_LIB_DIR:-${DS_GPU_SESSION_SCRIPT_PATH%/*}/lib}"
if [[ ! -f "$DS_GPU_SESSION_LIB_DIR/gpu-common.sh" ]]; then
    DS_GPU_SESSION_LIB_DIR="${DS_GPU_SESSION_SCRIPT_PATH%/*}/../lib/droidspaces/tui"
    [[ -f "$DS_GPU_SESSION_LIB_DIR/gpu-common.sh" ]] || DS_GPU_SESSION_LIB_DIR=/usr/local/lib/droidspaces/tui
fi
# shellcheck source=lib/gpu-common.sh
source "$DS_GPU_SESSION_LIB_DIR/gpu-common.sh"

PRINT_ENV=false
DRY_RUN=false
NO_DRM_CAPABLE=false

readonly -a GPU_CLEAR_VARS=(
    VK_DRIVER_FILES VK_ICD_FILENAMES
    MESA_LOADER_DRIVER_OVERRIDE GALLIUM_DRIVER
    FD_FORCE_KGSL FD_DEV_FEATURES TURNIP_KMD TU_DEBUG
    MESA_VK_DEVICE_SELECT_FORCE_DEFAULT_DEVICE
    MESA_VK_DEVICE_SELECT_FORCE_DEFAULT_DEVICE_DRI3
    LIBGL_ALWAYS_SOFTWARE LIBGL_KOPPER_DRI2
    PANVK_KBASE_DEVICE PAN_KMOD_RESTRICT_TO_BACKENDS PANVK_KBASE_WSI_NATIVE
    EGL_PLATFORM
    ANLAND_DRM_DEVICE XWAYLAND_GBM_DEVICE
    XWAYLAND_FORCE_SURFACELESS XWAYLAND_SURFACELESS_DEVICE
    ANLAND_NO_DRM_DEVICE ANLAND_SKIP_IMPLICIT_SYNC_WAIT
    LIBGL_DRIVERS_PATH __EGL_VENDOR_LIBRARY_DIRS GBM_BACKENDS_PATH
    DRIRC_CONFIGDIR
    ANLAND_GPU_FAMILY ANLAND_MALI_PROVIDER ANLAND_MALI_ICD
    ANLAND_MALI_RENDERER ANLAND_MALI_DEVICE ANLAND_MALI_CAPABILITIES
    ANLAND_MALI_SKIP_IMPLICIT_SYNC_WAIT
    ANLAND_ADRENO_ICD ANLAND_ADRENO_FD_DEV_FEATURES
    ANLAND_ADRENO_SKIP_IMPLICIT_SYNC_WAIT ANLAND_ADRENO_RENDERER
    ANLAND_SOFTWARE_ICD ANLAND_SOFTWARE_RENDERER
    ANLAND_GPU_MANIFEST_FILE ANLAND_GPU_PROFILE_FILE ANLAND_GPU_LIB_DIRS
)

readonly -a GPU_PROPAGATE_ALLOWLIST=(
    VK_DRIVER_FILES
    MESA_LOADER_DRIVER_OVERRIDE GALLIUM_DRIVER
    FD_FORCE_KGSL FD_DEV_FEATURES
    MESA_VK_DEVICE_SELECT_FORCE_DEFAULT_DEVICE
    LIBGL_ALWAYS_SOFTWARE LIBGL_KOPPER_DRI2
    PANVK_KBASE_DEVICE PAN_KMOD_RESTRICT_TO_BACKENDS PANVK_KBASE_WSI_NATIVE
    ANLAND_DRM_DEVICE XWAYLAND_GBM_DEVICE
    XWAYLAND_FORCE_SURFACELESS XWAYLAND_SURFACELESS_DEVICE
    ANLAND_NO_DRM_DEVICE ANLAND_SKIP_IMPLICIT_SYNC_WAIT
    LD_LIBRARY_PATH LIBGL_DRIVERS_PATH __EGL_VENDOR_LIBRARY_DIRS GBM_BACKENDS_PATH
    DRIRC_CONFIGDIR
    ANLAND_GPU_FAMILY ANLAND_MALI_PROVIDER ANLAND_MALI_ICD
    ANLAND_MALI_RENDERER ANLAND_MALI_DEVICE ANLAND_MALI_CAPABILITIES
    ANLAND_ADRENO_ICD ANLAND_ADRENO_RENDERER
    ANLAND_SOFTWARE_ICD ANLAND_SOFTWARE_RENDERER
    ANLAND_GPU_MANIFEST_FILE ANLAND_BACKEND_SUPPORTS_NO_DRM
)

usage() {
    cat <<'EOF'
Usage: gpu-session-exec [--print-env] [--dry-run] [--no-drm-capable] [--help] [--] COMMAND [ARGS...]

Applies the already-selected GPU driver profile and isolated library environment
with zero hardware probing, then execs COMMAND.
EOF
}

session_err() {
    printf 'gpu-session-exec: %s\n' "$1" >&2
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

clear_stale_gpu_vars() {
    local var cleaned_ld
    for var in "${GPU_CLEAR_VARS[@]}"; do
        unset "$var"
    done
    cleaned_ld="$(strip_gpu_prefix_from_ld_library_path)"
    if [[ -n "$cleaned_ld" ]]; then
        export LD_LIBRARY_PATH="$cleaned_ld"
    else
        unset LD_LIBRARY_PATH
    fi
}

verify_manifest_paths() {
    local prefix="${GPU_MANIFEST[PREFIX]}" icd="${GPU_MANIFEST[ICD_PATH]:-}" icd_lib="${GPU_MANIFEST[ICD_LIB_PATH]:-}"
    local lib_dirs="${GPU_MANIFEST[LIB_DIRS]:-}" drirc="${GPU_MANIFEST[DRIRC_DIR]:-}" dir
    if [[ "$prefix" != /usr ]]; then
        [[ -d "$prefix" ]] || {
            session_err "Driver prefix missing: $prefix"
            return 1
        }
    fi
    if [[ -z "$icd" && -n "$icd_lib" ]]; then
        session_err "Driver manifest sets ICD_LIB_PATH without ICD_PATH: $icd_lib"
        return 1
    fi
    if [[ -n "$icd" ]]; then
        [[ -f "$icd" && -r "$icd" ]] || {
            session_err "Driver ICD manifest missing or unreadable: $icd"
            return 1
        }
        [[ -n "$icd_lib" && -f "$icd_lib" && -r "$icd_lib" ]] || {
            session_err "Driver ICD library missing or unreadable: ${icd_lib:-<empty>}"
            return 1
        }
    fi
    if [[ -n "$lib_dirs" ]]; then
        local IFS=':'
        for dir in $lib_dirs; do
            [[ -d "$dir" ]] || {
                session_err "Driver library directory missing: $dir"
                return 1
            }
        done
    fi
    if [[ -n "$drirc" ]]; then
        [[ -d "$drirc" && -r "$drirc" ]] || {
            session_err "Driver drirc directory missing: $drirc"
            return 1
        }
    fi
    return 0
}

apply_fallback_profile() {
    local family="$1" driver_id="$2" renderer="$3" drm_node="$4" mali_dev="$5"
    local icd_path="${GPU_MANIFEST[ICD_PATH]:-}" icd_lib="${GPU_MANIFEST[ICD_LIB_PATH]:-}" mali_short=''
    if [[ -n "$icd_path" ]]; then
        local lib_check="$icd_lib"
        if [[ -z "$lib_check" ]] && command -v python3 >/dev/null 2>&1; then
            lib_check="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["ICD"]["library_path"])' "$icd_path" 2>/dev/null || true)"
        fi
        if ! gpu_validate_icd_for_provider "$driver_id" "$icd_path" "$lib_check"; then
            session_err "Provider/ICD mismatch for '$driver_id': ICD='$icd_path' lib='$lib_check'."
            return 1
        fi
    fi
    case "$family" in
        mali-kbase)
            mali_short="$(gpu_mali_short_provider "$driver_id" 2>/dev/null || printf '%s' "$driver_id")"
            export ANLAND_SKIP_IMPLICIT_SYNC_WAIT=0
            if [[ "${ANLAND_BACKEND_SUPPORTS_NO_DRM:-0}" == 1 ]]; then
                export ANLAND_NO_DRM_DEVICE=1
            fi
            if [[ "$renderer" == zink ]]; then
                [[ -z "$icd_path" ]] || export VK_DRIVER_FILES="$icd_path"
                export MESA_LOADER_DRIVER_OVERRIDE=zink
                export GALLIUM_DRIVER=zink
                if [[ "$mali_short" == lfdevs ]]; then
                    export LIBGL_KOPPER_DRI2=1
                else
                    export PANVK_KBASE_DEVICE="$mali_dev"
                    export PAN_KMOD_RESTRICT_TO_BACKENDS=kbase
                    export PANVK_KBASE_WSI_NATIVE=1
                fi
            else
                export MESA_LOADER_DRIVER_OVERRIDE=panfrost
                export GALLIUM_DRIVER=panfrost
                export PANVK_KBASE_DEVICE="$mali_dev"
                export PAN_KMOD_RESTRICT_TO_BACKENDS=kbase
                [[ -z "$icd_path" ]] || export VK_DRIVER_FILES="$icd_path"
            fi
            ;;
        adreno-kgsl)
            export MESA_VK_DEVICE_SELECT_FORCE_DEFAULT_DEVICE=1
            export FD_DEV_FEATURES="${FD_DEV_FEATURES:-enable_tp_ubwc_flag_hint=1}"
            export ANLAND_SKIP_IMPLICIT_SYNC_WAIT="${ANLAND_SKIP_IMPLICIT_SYNC_WAIT:-1}"
            if [[ "$renderer" == zink ]]; then
                export MESA_LOADER_DRIVER_OVERRIDE=zink
                export GALLIUM_DRIVER=zink
                [[ -z "$icd_path" ]] || export VK_DRIVER_FILES="$icd_path"
            else
                export MESA_LOADER_DRIVER_OVERRIDE=kgsl
                export GALLIUM_DRIVER=kgsl
                export FD_FORCE_KGSL=1
                [[ -z "$icd_path" ]] || export VK_DRIVER_FILES="$icd_path"
            fi
            if [[ -n "$drm_node" && "$drm_node" != none ]]; then
                export ANLAND_DRM_DEVICE="$drm_node"
                export XWAYLAND_GBM_DEVICE="$drm_node"
            fi
            ;;
        drm)
            if [[ -n "$drm_node" && "$drm_node" != none ]]; then
                export ANLAND_DRM_DEVICE="$drm_node"
                export XWAYLAND_GBM_DEVICE="$drm_node"
            fi
            ;;
        software)
            export LIBGL_ALWAYS_SOFTWARE=1
            export GALLIUM_DRIVER="${renderer:-llvmpipe}"
            [[ -z "$icd_path" ]] || export VK_DRIVER_FILES="$icd_path"
            ;;
    esac
}

propagate_user_session_env() {
    local var
    local -a exports=()
    local -a names=()
    local -a unset_clear_pairs=()
    local -a unset_names=()
    for var in "${GPU_PROPAGATE_ALLOWLIST[@]}"; do
        if [[ -n "${!var+x}" ]]; then
            exports+=("$var=${!var}")
            names+=("$var")
        fi
    done
    for var in "${GPU_CLEAR_VARS[@]}" LD_LIBRARY_PATH; do
        if [[ -z "${!var+x}" ]]; then
            unset_clear_pairs+=("$var=")
            unset_names+=("$var")
        fi
    done

    if [[ -n "${DBUS_SESSION_BUS_ADDRESS:-}" || -S "${XDG_RUNTIME_DIR:-/nonexistent}/bus" ]]; then
        if command -v dbus-update-activation-environment >/dev/null 2>&1; then
            if ((${#unset_clear_pairs[@]} > 0)); then
                dbus-update-activation-environment "${unset_clear_pairs[@]}" >/dev/null 2>&1 || true
            fi
            if ((${#exports[@]} > 0)); then
                dbus-update-activation-environment --systemd "${exports[@]}" >/dev/null 2>&1 || true
            fi
        fi
        if command -v systemctl >/dev/null 2>&1; then
            if ((${#unset_names[@]} > 0)); then
                systemctl --user unset-environment "${unset_names[@]}" >/dev/null 2>&1 || true
            fi
            if ((${#names[@]} > 0)); then
                systemctl --user import-environment "${names[@]}" >/dev/null 2>&1 || true
            fi
        fi
    fi
}

print_resolved_env() {
    local var
    for var in "${GPU_CLEAR_VARS[@]}"; do
        if [[ -z "${!var+x}" ]]; then
            printf 'unset %s\n' "$var"
        fi
    done
    for var in "${GPU_PROPAGATE_ALLOWLIST[@]}"; do
        if [[ -n "${!var+x}" ]]; then
            printf 'export %s=%q\n' "$var" "${!var}"
        fi
    done
}

main() {
    while (($# > 0)); do
        case "$1" in
            --print-env) PRINT_ENV=true; shift ;;
            --dry-run) DRY_RUN=true; shift ;;
            --no-drm-capable) NO_DRM_CAPABLE=true; shift ;;
            -h|--help) usage; return 0 ;;
            --) shift; break ;;
            -*)
                session_err "unsupported option: $1"
                return 2
                ;;
            *) break ;;
        esac
    done

    local policy_file selected_file manifest_dir dev_root
    policy_file="$(gpu_cfg_policy_file)"
    selected_file="$(gpu_cfg_selected_file)"
    manifest_dir="$(gpu_cfg_manifest_dir)"
    dev_root="$(gpu_cfg_dev_root)"

    # Serialize reads against concurrent driver upgrades/switches/redetects.
    gpu_acquire_shared_lock "${DROIDSPACES_GPU_LOCK_TIMEOUT:-45}" || {
        session_err "Failed to acquire shared GPU lock; another GPU transaction is active."
        return 75
    }
    trap 'gpu_release_lock' EXIT

    local has_policy=false has_selected=false
    if [[ -e "$policy_file" || -L "$policy_file" ]]; then
        has_policy=true
        if ! gpu_read_policy "$policy_file"; then
            session_err "Corrupt GPU policy file: $policy_file (fail-closed; refusing silent fallback). Run 'droidspaces-gpu' to inspect or restore."
            return 1
        fi
    fi
    if [[ -e "$selected_file" || -L "$selected_file" ]]; then
        has_selected=true
        if ! gpu_read_selected "$selected_file"; then
            session_err "Corrupt GPU selected file: $selected_file (fail-closed; refusing silent fallback). Run 'droidspaces-gpu --redetect' or 'droidspaces-gpu --restore-previous'."
            return 1
        fi
    fi

    # Legacy pre-universal image: neither policy nor selected.conf exists -> untouched passthrough.
    if [[ "$has_policy" == false && "$has_selected" == false ]]; then
        gpu_release_lock
        trap - EXIT
        if [[ "$PRINT_ENV" == true || "$DRY_RUN" == true ]]; then
            printf '# Legacy mode: no %s or %s present; passthrough\n' "$policy_file" "$selected_file"
            return 0
        fi
        (($# > 0)) || { session_err "no command specified"; return 2; }
        exec "$@"
    fi

    local driver_id='' family='' renderer='' drm_node='none' mali_dev=''
    if [[ "$has_policy" == true && "${GPU_POLICY[MODE]}" == manual ]]; then
        driver_id="${GPU_POLICY[DRIVER_ID]:-${GPU_POLICY[PROVIDER]:-}}"
        family="${GPU_POLICY[GPU_FAMILY]:-}"
        renderer="${GPU_POLICY[RENDERER]:-}"
        if [[ ( "$family" == inherit || "$driver_id" == inherit ) && \
              ( -z "$family" || "$family" == inherit ) && \
              ( -z "$driver_id" || "$driver_id" == inherit ) && \
              ( -z "$renderer" || "$renderer" == inherit ) ]]; then
            family=inherit
            driver_id=inherit
            renderer=inherit
        fi
        drm_node="${GPU_POLICY[DRM_RENDER_NODE]:-none}"
        if [[ -z "${GPU_POLICY[DRM_RENDER_NODE]:-}" && "$has_selected" == true && "${GPU_SELECTED[PROVIDER]}" == "$driver_id" ]]; then
            drm_node="${GPU_SELECTED[DRM_RENDER_NODE]:-none}"
        fi
        mali_dev="${GPU_POLICY[MALI_DEVICE]:-}"
        if [[ ( -z "$mali_dev" || "$mali_dev" == none ) && "$has_selected" == true && "${GPU_SELECTED[PROVIDER]}" == "$driver_id" ]]; then
            mali_dev="${GPU_SELECTED[MALI_DEVICE]:-}"
        fi
    elif [[ "$has_selected" == true ]]; then
        driver_id="${GPU_SELECTED[PROVIDER]}"
        family="${GPU_SELECTED[GPU_FAMILY]}"
        renderer="${GPU_SELECTED[RENDERER]}"
        drm_node="${GPU_SELECTED[DRM_RENDER_NODE]}"
        mali_dev="${GPU_SELECTED[MALI_DEVICE]:-}"
    else
        session_err "GPU policy is auto ($policy_file), but $selected_file is missing. Run '/usr/local/libexec/droidspaces/gpu-init' or 'droidspaces-gpu'."
        return 1
    fi

    if [[ "$family" == inherit && "$driver_id" == inherit ]]; then
        if [[ -n "$renderer" && "$renderer" != inherit ]]; then
            session_err "Inconsistent inherit GPU selection (renderer=$renderer)."
            return 1
        fi
        export ANLAND_GPU_DEV_ROOT="$dev_root"
        export ANLAND_GPU_FAMILY=inherit
        export ANLAND_GPU_PROFILE_FILE='/nonexistent/anland-gpu-profile-disabled'
        unset ANLAND_GPU_MANIFEST_FILE
        local profile_script="${ANLAND_GPU_PROFILE_SCRIPT:-/usr/lib/anland/gpu-profile.sh}"
        if [[ -f "$profile_script" && -r "$profile_script" ]]; then
            # shellcheck disable=SC1090
            source "$profile_script"
            anland_gpu_profile_apply || return 1
        fi
        gpu_release_lock
        trap - EXIT
        if [[ "$PRINT_ENV" == true || "$DRY_RUN" == true ]]; then
            print_resolved_env
            return 0
        fi
        (($# > 0)) || { session_err "no command specified"; return 2; }
        propagate_user_session_env
        exec "$@"
    fi
    if [[ "$family" == inherit || "$driver_id" == inherit || "$renderer" == inherit ]]; then
        session_err "Inconsistent inherit GPU selection (family=${family:-unset}, driver_id=${driver_id:-unset}, renderer=${renderer:-unset})."
        return 1
    fi

    local manifest_file="$manifest_dir/${driver_id}.manifest"
    if ! gpu_read_manifest "$manifest_file"; then
        session_err "Installed driver manifest missing or corrupt: $manifest_file. Run 'droidspaces-gpu' to recover."
        return 1
    fi

    if [[ -n "$family" && "$family" != "${GPU_MANIFEST[GPU_FAMILY]}" ]]; then
        session_err "GPU family mismatch between selection ($family) and manifest (${GPU_MANIFEST[GPU_FAMILY]})."
        return 1
    fi
    family="${GPU_MANIFEST[GPU_FAMILY]}"
    if [[ "${GPU_MANIFEST[DRIVER_ID]}" != "$driver_id" && "${GPU_MANIFEST[PROVIDER]}" != "$driver_id" ]]; then
        session_err "Driver ID mismatch in manifest $manifest_file."
        return 1
    fi
    if [[ "$has_selected" == true && "${GPU_SELECTED[PROVIDER]}" == "$driver_id" ]]; then
        if [[ "${GPU_SELECTED[DRIVER_VERSION]}" != "${GPU_MANIFEST[DRIVER_VERSION]}" ]]; then
            session_err "Driver version mismatch between selected.conf (${GPU_SELECTED[DRIVER_VERSION]}) and manifest (${GPU_MANIFEST[DRIVER_VERSION]}). Run 'droidspaces-gpu --redetect' or reinstall."
            return 1
        fi
        if [[ -n "${GPU_SELECTED[MANIFEST_SHA256]:-}" ]]; then
            local cur_mf_sha=''
            cur_mf_sha="$(gpu_file_sha256 "$manifest_file" 2>/dev/null || true)"
            if [[ -z "$cur_mf_sha" || "$cur_mf_sha" != "${GPU_SELECTED[MANIFEST_SHA256]}" ]]; then
                session_err "Driver manifest digest mismatch between selected.conf (${GPU_SELECTED[MANIFEST_SHA256]}) and $manifest_file (${cur_mf_sha:-unreadable}). Run 'droidspaces-gpu --redetect' or reinstall."
                return 1
            fi
        fi
    fi
    if [[ -z "$renderer" ]]; then
        renderer="${GPU_MANIFEST[RENDERERS]%%,*}"
    fi
    if ! gpu_validate_renderer "$renderer" || ! gpu_manifest_supports_renderer "${GPU_MANIFEST[RENDERERS]}" "$renderer"; then
        session_err "Selected renderer '$renderer' is not supported by $driver_id (${GPU_MANIFEST[RENDERERS]})."
        return 1
    fi

    if [[ "$family" != mali-kbase ]]; then
        mali_dev='none'
    elif [[ -z "$mali_dev" || "$mali_dev" == none ]]; then
        session_err "No MALI_DEVICE saved for $driver_id. Run '/usr/local/libexec/droidspaces/gpu-init' or set MALI_DEVICE in $policy_file."
        return 1
    fi
    verify_manifest_paths || return 1

    local caller_no_drm="${ANLAND_BACKEND_SUPPORTS_NO_DRM:-0}"
    clear_stale_gpu_vars

    local prefix="${GPU_MANIFEST[PREFIX]}"
    local lib_dirs="${GPU_MANIFEST[LIB_DIRS]:-}"
    local dri_dirs="${GPU_MANIFEST[DRI_DIRS]:-}"
    local egl_vendor="${GPU_MANIFEST[EGL_VENDOR_DIR]:-}"
    local gbm_path="${GPU_MANIFEST[GBM_BACKENDS_PATH]:-}"
    local drirc_dir="${GPU_MANIFEST[DRIRC_DIR]:-}"
    if [[ -z "$drirc_dir" && "$prefix" != /usr ]]; then
        local drirc_cand
        for drirc_cand in "$prefix/usr/share/drirc.d" "$prefix/share/drirc.d" "$prefix/etc/drirc.d"; do
            if [[ -d "$drirc_cand" && -r "$drirc_cand" ]]; then
                drirc_dir="$drirc_cand"
                break
            fi
        done
    fi
    local icd_path="${GPU_MANIFEST[ICD_PATH]:-}"
    local caps="${GPU_MANIFEST[CAPABILITIES]:-}"

    if [[ "$prefix" != /usr ]]; then
        if [[ -n "$lib_dirs" ]]; then
            export LD_LIBRARY_PATH="${lib_dirs}${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
        fi
        [[ -z "$dri_dirs" ]] || export LIBGL_DRIVERS_PATH="$dri_dirs"
        [[ -z "$egl_vendor" ]] || export __EGL_VENDOR_LIBRARY_DIRS="$egl_vendor"
        [[ -z "$gbm_path" ]] || export GBM_BACKENDS_PATH="$gbm_path"
        [[ -z "$drirc_dir" ]] || export DRIRC_CONFIGDIR="$drirc_dir"
    fi

    export ANLAND_GPU_DEV_ROOT="$dev_root"
    export ANLAND_GPU_MANIFEST_FILE="$manifest_file"
    export ANLAND_GPU_PROFILE_FILE='/nonexistent/anland-gpu-profile-disabled'
    export ANLAND_GPU_FAMILY="$family"
    if [[ "$NO_DRM_CAPABLE" == true ]]; then
        export ANLAND_BACKEND_SUPPORTS_NO_DRM=1
    elif [[ "$caller_no_drm" == 1 || "${caller_no_drm,,}" == true || "${caller_no_drm,,}" == yes || "${caller_no_drm,,}" == on ]]; then
        export ANLAND_BACKEND_SUPPORTS_NO_DRM=1
    else
        export ANLAND_BACKEND_SUPPORTS_NO_DRM=0
    fi

    if [[ "$family" == mali-kbase ]]; then
        local mali_short
        mali_short="$(gpu_mali_short_provider "$driver_id" || true)"
        export ANLAND_MALI_PROVIDER="$mali_short"
        export ANLAND_MALI_ICD="$icd_path"
        export ANLAND_MALI_RENDERER="$renderer"
        export ANLAND_MALI_DEVICE="$mali_dev"
        [[ -z "$caps" ]] || export ANLAND_MALI_CAPABILITIES="$caps"
    elif [[ "$family" == adreno-kgsl ]]; then
        export ANLAND_ADRENO_RENDERER="$renderer"
        [[ -z "$icd_path" ]] || export ANLAND_ADRENO_ICD="$icd_path"
        [[ "$drm_node" == none ]] || export ANLAND_DRM_DEVICE="$drm_node"
    elif [[ "$family" == drm ]]; then
        [[ "$drm_node" == none ]] || export ANLAND_DRM_DEVICE="$drm_node"
    elif [[ "$family" == software ]]; then
        export ANLAND_SOFTWARE_RENDERER="$renderer"
        [[ -z "$icd_path" ]] || export ANLAND_SOFTWARE_ICD="$icd_path"
    fi

    if [[ -n "$lib_dirs" ]]; then
        export ANLAND_GPU_LIB_DIRS="${lib_dirs}:/usr/lib/aarch64-linux-gnu:/usr/lib64:/usr/lib:/lib/aarch64-linux-gnu:/usr/local/lib"
    fi

    local profile_script="${ANLAND_GPU_PROFILE_SCRIPT:-/usr/lib/anland/gpu-profile.sh}"
    if [[ -f "$profile_script" && -r "$profile_script" ]]; then
        # shellcheck disable=SC1090
        source "$profile_script"
        anland_gpu_profile_apply || return 1
        if [[ "$family" == software && -n "$renderer" ]]; then
            export GALLIUM_DRIVER="$renderer"
        fi
    else
        apply_fallback_profile "$family" "$driver_id" "$renderer" "$drm_node" "$mali_dev" || return 1
    fi

    gpu_release_lock
    trap - EXIT

    if [[ "$PRINT_ENV" == true || "$DRY_RUN" == true ]]; then
        print_resolved_env
        return 0
    fi

    (($# > 0)) || { session_err "no command specified"; return 2; }
    propagate_user_session_env
    exec "$@"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
