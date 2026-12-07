#!/usr/bin/env bash
# Inline lib/operation-common.sh into an installer script for standalone release assets.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
LIB_PATH="$SCRIPT_DIR/tui/lib/operation-common.sh"

die() { printf 'render-standalone-installer: %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<'HELP'
Usage: render-standalone-installer.sh [--lib PATH] INPUT OUTPUT

Replaces the operation-common loader block in INPUT with the contents of
scripts/tui/lib/operation-common.sh, verifies shell syntax, and writes OUTPUT
as an executable standalone installer.
HELP
}

main() {
    local input='' output='' output_dir tmp_output=''
    while (($#)); do
        case "$1" in
            --lib)
                (($# >= 2)) || die '--lib requires a path'
                LIB_PATH="$2"
                shift 2
                ;;
            -h|--help)
                usage
                return 0
                ;;
            --)
                shift
                break
                ;;
            -*)
                die "unsupported option: $1"
                ;;
            *)
                if [[ -z "$input" ]]; then
                    input="$1"
                elif [[ -z "$output" ]]; then
                    output="$1"
                else
                    die "unexpected argument: $1"
                fi
                shift
                ;;
        esac
    done
    while (($#)); do
        if [[ -z "$input" ]]; then
            input="$1"
        elif [[ -z "$output" ]]; then
            output="$1"
        else
            die "unexpected argument: $1"
        fi
        shift
    done

    [[ -n "$input" && -n "$output" ]] || die 'INPUT and OUTPUT are required'
    [[ -f "$input" && ! -L "$input" ]] || die "input script not found: $input"
    [[ -f "$LIB_PATH" && ! -L "$LIB_PATH" ]] || die "operation-common library not found: $LIB_PATH"

    output_dir="$(dirname -- "$output")"
    mkdir -p -- "$output_dir"
    tmp_output="$(mktemp "$output_dir/.standalone-installer.XXXXXXXX")"
    trap 'rm -f -- "${tmp_output:-}"' EXIT

    awk -v lib_path="$LIB_PATH" '
        BEGIN {
            in_block = 0
            begin_count = 0
            end_count = 0
        }
        $0 == "# BEGIN DROIDSPACES SOURCE operation-common" {
            begin_count += 1
            if (in_block) exit 2
            in_block = 1
            print "# BEGIN DROIDSPACES SHARED operations"
            line_no = 0
            while ((getline lib_line < lib_path) > 0) {
                line_no += 1
                if (line_no == 1 && lib_line == "#!/usr/bin/env bash") continue
                print lib_line
            }
            close(lib_path)
            print "# END DROIDSPACES SHARED operations"
            next
        }
        $0 == "# END DROIDSPACES SOURCE operation-common" {
            end_count += 1
            if (!in_block) exit 3
            in_block = 0
            next
        }
        !in_block { print }
        END {
            if (begin_count != 1 || end_count != 1 || in_block) exit 4
        }
    ' "$input" > "$tmp_output" || die "failed to inline operation-common into $input"

    bash -n "$tmp_output" || die "syntax check failed for rendered installer: $input"
    chmod 0755 -- "$tmp_output"
    mv -f -- "$tmp_output" "$output"
    tmp_output=''
}

main "$@"
