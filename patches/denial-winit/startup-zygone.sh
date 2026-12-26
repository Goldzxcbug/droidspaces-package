#!/usr/bin/env bash
set -euo pipefail

LAUNCHER="$(readlink -f -- "${BASH_SOURCE[0]}")"
LAUNCHER_BIN="$(dirname -- "$LAUNCHER")"
[[ "${LAUNCHER_BIN##*/}" == bin ]] || LAUNCHER_BIN=/usr/bin
PREFIX="${DENIAL_PREFIX:-$(dirname -- "$LAUNCHER_BIN")}"
[[ "$PREFIX" == /* ]] || { printf 'denial-zygone: DENIAL_PREFIX must be absolute.\n' >&2; exit 1; }
BIN_DIR="$PREFIX/bin"
DENIAL_ZYGONE_PREFIX="${DENIAL_ZYGONE_PREFIX:-$PREFIX/lib/zygone-denial/wm}"
DENIALD="$DENIAL_ZYGONE_PREFIX/deniald"
DENIAL_BUNDLE="${DENIAL_FLUTTER_BUNDLE:-$DENIAL_ZYGONE_PREFIX/shell}"
DENIAL_VERSION_FILE="$PREFIX/share/denial/version"

usage() {
    cat <<'EOF'
Usage: denial-zygone [OPTIONS] [-- DENIALD_ARGS...]

Launch Denial compositor on a host Wayland display (Zygone) using --backend winit.
Desktop services (Settings, Polkit, portals, plugins) are enabled automatically
when the desktop integration marker (.denial-ui-source.json) is present.

Options:
  --check       Verify binaries, Flutter bundle, desktop files, and host WAYLAND_DISPLAY socket.
  --version,-V  Print Denial version and exit.
  --wm-only     Disable desktop services/polkit agent and run compositor/shell only.
  --help,-h     Show this help message.

Environment:
  WAYLAND_DISPLAY         Host Wayland socket (absolute path or under XDG_RUNTIME_DIR).
  DENIAL_SUPER_MODIFIER   Optional Super modifier override passed through to deniald.
  DENIAL_SHELL_PROFILE    Optional shell profile override passed through to deniald.
  DENIAL_WINIT_DESKTOP    Set by launcher (1 for full desktop, 0 for --wm-only).
  DENIAL_ZYGONE_XWAYLAND  Set to 0 to disable Xwayland (auto-disabled if Xwayland is absent).
EOF
}

resolve_wayland_socket() {
    local display="${WAYLAND_DISPLAY:-}"
    if [[ -z "$display" && -S /run/zygone/wayland-0 ]]; then
        export WAYLAND_DISPLAY=/run/zygone/wayland-0
        display="$WAYLAND_DISPLAY"
    fi
    [[ -n "$display" ]] || return 1
    if [[ "$display" == /* ]]; then
        printf '%s\n' "$display"
    else
        local runtime_dir="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
        printf '%s/%s\n' "${runtime_dir%/}" "$display"
    fi
}

ensure_runtime_dir() {
    if [[ -z "${XDG_RUNTIME_DIR:-}" || ! -d "${XDG_RUNTIME_DIR:-}" || ! -w "${XDG_RUNTIME_DIR:-}" ]]; then
        local fallback="/tmp/runtime-$(id -u)"
        mkdir -p "$fallback"
        chmod 0700 "$fallback" 2>/dev/null || true
        export XDG_RUNTIME_DIR="$fallback"
    fi
}

check_layout() {
    local full="${1:-0}"
    local ok=0
    local desktop_bin req_file
    if [[ ! -x "$DENIALD" ]]; then
        printf 'denial-zygone: missing executable: %s\n' "$DENIALD" >&2
        ok=1
    fi
    if [[ ! -f "$DENIAL_BUNDLE/lib/libapp.so" ]]; then
        printf 'denial-zygone: missing Flutter app snapshot: %s\n' "$DENIAL_BUNDLE/lib/libapp.so" >&2
        ok=1
    fi
    if [[ ! -f "$DENIAL_BUNDLE/lib/libflutter_engine.so" ]]; then
        printf 'denial-zygone: missing Flutter engine: %s\n' "$DENIAL_BUNDLE/lib/libflutter_engine.so" >&2
        ok=1
    fi
    if [[ ! -f "$DENIAL_BUNDLE/data/icudtl.dat" ]]; then
        printf 'denial-zygone: missing ICU data: %s\n' "$DENIAL_BUNDLE/data/icudtl.dat" >&2
        ok=1
    fi
    if [[ ! -d "$DENIAL_BUNDLE/data/flutter_assets" ]]; then
        printf 'denial-zygone: missing Flutter assets directory: %s\n' "$DENIAL_BUNDLE/data/flutter_assets" >&2
        ok=1
    fi
    if [[ "$full" == 1 ]]; then
        for desktop_bin in "$BIN_DIR/denial-settings" "$BIN_DIR/denial-polkit-agent" "$BIN_DIR/denial-portal" "$BIN_DIR/denial-plugins" "$PREFIX/lib/denial/dart-sdk/bin/dart"; do
            if [[ ! -x "$desktop_bin" ]]; then
                printf 'denial-zygone: missing executable desktop component: %s\n' "$desktop_bin" >&2
                ok=1
            fi
        done
        for req_file in "$BIN_DIR/denial-plugins.installation.json" "$PREFIX/lib/denial/plugin-build-kit/kit.json" "$DENIAL_BUNDLE/.denial-ui-source.json"; do
            if [[ ! -r "$req_file" ]]; then
                printf 'denial-zygone: missing desktop metadata: %s\n' "$req_file" >&2
                ok=1
            fi
        done
    fi
    return "$ok"
}

main() {
    local check_only=false
    local wm_only=false
    local -a pass_args=()
    local has_no_xwayland=false
    local has_no_polkit=false

    while (($# > 0)); do
        case "$1" in
            -h|--help)
                usage
                exit 0
                ;;
            -V|--version)
                if [[ -x "$DENIALD" ]]; then
                    exec "$DENIALD" --version
                elif [[ -r "$DENIAL_VERSION_FILE" ]]; then
                    printf 'denial %s\n' "$(tr -d '[:space:]' < "$DENIAL_VERSION_FILE")"
                    exit 0
                else
                    printf 'denial-zygone: deniald not installed at %s\n' "$DENIALD" >&2
                    exit 1
                fi
                ;;
            --check)
                check_only=true
                shift
                ;;
            --wm-only)
                wm_only=true
                shift
                ;;
            --)
                shift
                while (($# > 0)); do
                    [[ "$1" == --no-xwayland ]] && has_no_xwayland=true
                    [[ "$1" == --no-polkit-agent ]] && has_no_polkit=true
                    pass_args+=("$1")
                    shift
                done
                ;;
            *)
                [[ "$1" == --no-xwayland ]] && has_no_xwayland=true
                [[ "$1" == --no-polkit-agent ]] && has_no_polkit=true
                pass_args+=("$1")
                shift
                ;;
        esac
    done

    local full=0
    if [[ "$wm_only" == false && -f "$DENIAL_BUNDLE/.denial-ui-source.json" ]]; then
        full=1
    fi

    check_layout "$full"
    ensure_runtime_dir

    local socket_path=""
    if ! socket_path="$(resolve_wayland_socket)"; then
        printf 'denial-zygone: WAYLAND_DISPLAY is not set (expected host Wayland socket such as /run/zygone/wayland-0).\n' >&2
        exit 1
    fi

    if [[ "$check_only" == true ]]; then
        if [[ ! -S "$socket_path" ]]; then
            printf 'denial-zygone: host Wayland socket is not ready: %s\n' "$socket_path" >&2
            exit 1
        fi
        printf 'denial-zygone: ok (binary=%s bundle=%s wayland=%s desktop=%s)\n' "$DENIALD" "$DENIAL_BUNDLE" "$socket_path" "$full"
        exit 0
    fi

    local waited=0
    while [[ ! -S "$socket_path" && "$waited" -lt 50 ]]; do
        sleep 0.1
        waited=$((waited + 1))
    done
    if [[ ! -S "$socket_path" ]]; then
        printf 'denial-zygone: host Wayland socket did not appear: %s\n' "$socket_path" >&2
        exit 1
    fi

    export XDG_CURRENT_DESKTOP="${XDG_CURRENT_DESKTOP:-Denial}"
    export XDG_SESSION_TYPE="wayland"
    export XDG_SESSION_DESKTOP="${XDG_SESSION_DESKTOP:-Denial}"
    export DESKTOP_SESSION="${DESKTOP_SESSION:-Denial}"
    export DENIAL_WINIT_DESKTOP="$full"
    export DENIAL_COMPOSITOR_BINARY="${DENIAL_COMPOSITOR_BINARY:-$DENIALD}"
    export DENIAL_CONTROL_TOOL="${DENIAL_CONTROL_TOOL:-$BIN_DIR/denialctl}"
    export DENIAL_SETTINGS_BINARY="${DENIAL_SETTINGS_BINARY:-$BIN_DIR/denial-settings}"
    export DENIAL_POLKIT_BINARY="${DENIAL_POLKIT_BINARY:-$BIN_DIR/denial-polkit-agent}"
    export DENIAL_PLUGINS_BINARY="${DENIAL_PLUGINS_BINARY:-$BIN_DIR/denial-plugins}"
    export QT_QPA_PLATFORM="${QT_QPA_PLATFORM:-wayland;xcb}"
    export QT_QPA_PLATFORMTHEME="${QT_QPA_PLATFORMTHEME-xdgdesktopportal}"
    export GDK_BACKEND="${GDK_BACKEND:-wayland}"
    if [[ -n "${DENIAL_SUPER_MODIFIER:-}" ]]; then
        export DENIAL_SUPER_MODIFIER
    fi
    if [[ -n "${DENIAL_SHELL_PROFILE:-}" ]]; then
        export DENIAL_SHELL_PROFILE
    fi

    local -a cmd=(
        "$DENIALD"
        --backend winit
        --wayland
        --flutter-bundle "$DENIAL_BUNDLE"
    )

    if [[ "$has_no_xwayland" == false ]]; then
        if [[ "${DENIAL_ZYGONE_XWAYLAND:-1}" == "0" ]] || ! command -v Xwayland >/dev/null 2>&1; then
            cmd+=(--no-xwayland)
        fi
    fi

    if [[ "$has_no_polkit" == false ]]; then
        if [[ "$full" != 1 ]] || ! [[ -x "$DENIAL_POLKIT_BINARY" ]]; then
            cmd+=(--no-polkit-agent)
        fi
    fi

    if ((${#pass_args[@]} > 0)); then
        cmd+=("${pass_args[@]}")
    fi

    if [[ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ]]; then
        if [[ -S "$XDG_RUNTIME_DIR/bus" ]]; then
            export DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/bus"
        elif command -v dbus-run-session >/dev/null 2>&1; then
            exec dbus-run-session -- "${cmd[@]}"
        fi
    fi
    exec "${cmd[@]}"
}

main "$@"
