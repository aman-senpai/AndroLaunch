#!/usr/bin/env bash
#
# macho-deps.sh — Mach-O dependency closure, install-name rewriting and
# allowlist enforcement for the AndroLaunch native libraries.
#
# The app ships native code only (no adb/scrcpy CLI). Every non-system dylib a
# shipped Mach-O loads must live next to it inside Contents/Frameworks and be
# reached through @loader_path. A Release build must never point at Homebrew,
# a build prefix, or any other absolute path.
#
# Usage:
#   macho-deps.sh closure <output-dir> <macho>...
#       Recursively copies the non-system dependencies of <macho> into
#       <output-dir>, rewrites their install names and the load commands of
#       <macho> to "@loader_path/<basename>", drops absolute LC_RPATH entries,
#       adds "@loader_path", and re-signs what it touched. <macho> is expected
#       to live in <output-dir> (or to have only system dependencies).
#
#   macho-deps.sh check [--mode strict|debug] [--allowlist FILE]
#                       [--universal] <macho>...
#       Verifies load commands. strict: only /usr/lib and /System/Library are
#       accepted as system paths; every other dependency must be
#       @loader_path/<name> present next to the Mach-O and matching the
#       allowlist; absolute LC_RPATH entries fail. debug: absolute third-party
#       paths are accepted as long as they exist. --universal additionally
#       requires arm64 and x86_64 slices.
#
#   macho-deps.sh list <macho>
#       Prints non-system dependency basenames.
#
# Environment:
#   MACHO_DEP_SEARCH_PATHS   colon-separated extra directories for @rpath
#   MACHO_SIGN_IDENTITY      codesign identity for closure (default: "-")
#   MACHO_NO_SIGN=1          do not re-sign rewritten Mach-O files
set -euo pipefail

usage() {
    sed -n '2,38p' "$0"
    exit 2
}

is_system_dep() {
    case "$1" in
        /usr/lib/*|/System/Library/*|/System/iOSSupport/*) return 0 ;;
        *) return 1 ;;
    esac
}

deps_of() {
    otool -L "$1" | awk '!/\(architecture/ && /^[\t ]/ { print $1 }'
}

rpaths_of() {
    otool -l "$1" | awk '
        $1 == "cmd" && $2 == "LC_RPATH" { want = 1; next }
        want && $1 == "path" { print $2; want = 0 }
    '
}

basename_of() {
    printf '%s\n' "${1##*/}"
}

sign_one() {
    local file="$1"
    [ "${MACHO_NO_SIGN:-0}" = "1" ] && return 0
    local identity="${MACHO_SIGN_IDENTITY:--}"
    [ -n "$identity" ] || identity="-"
    local timestamp=--timestamp
    if [ "$identity" = "-" ]; then timestamp=--timestamp=none; fi
    codesign --force --sign "$identity" "$timestamp" "$file" >/dev/null
    codesign --verify --strict "$file" >/dev/null
}

# resolve_dep <dependency> <root-macho> [search dir...]
resolve_dep() {
    local dep="$1" root="$2"
    shift 2
    local dir name
    case "$dep" in
        @loader_path/*)
            dir="$(cd "$(dirname "$root")" && pwd)"
            printf '%s\n' "$dir/${dep#@loader_path/}"
            return 0
            ;;
        @executable_path/*)
            return 1
            ;;
        @rpath/*)
            name="${dep#@rpath/}"
            for dir in "$@"; do
                if [ -f "$dir/$name" ]; then
                    printf '%s\n' "$dir/$name"
                    return 0
                fi
            done
            return 1
            ;;
        /*)
            if [ -f "$dep" ]; then
                printf '%s\n' "$dep"
                return 0
            fi
            return 1
            ;;
        *)
            return 1
            ;;
    esac
}

strip_absolute_rpaths() {
    local file="$1" path
    local archs
    archs="$(lipo -archs "$file" 2>/dev/null || true)"
    if [ "$(printf '%s' "$archs" | wc -w | tr -d ' ')" -gt 1 ]; then
        local tmpdir
        tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/macho-rpath.XXXXXX")"
        trap 'rm -rf "$tmpdir"' RETURN
        local thin
        for arch in $archs; do
            thin="$tmpdir/$arch"
            lipo -thin "$arch" "$file" -output "$thin"
            strip_absolute_rpaths "$thin"
            lipo -create "$thin" -output "$tmpdir/$arch-merged"
            mv "$tmpdir/$arch-merged" "$thin"
        done
        lipo -create $(for arch in $archs; do printf '%s ' "$tmpdir/$arch"; done) -output "$tmpdir/merged"
        mv "$tmpdir/merged" "$file"
        rm -rf "$tmpdir"
        trap - RETURN
        return 0
    fi
    while IFS= read -r path; do
        [ -n "$path" ] || continue
        case "$path" in
            @*) continue ;;
        esac
        install_name_tool -delete_rpath "$path" "$file" 2>/dev/null || true
    done < <(rpaths_of "$file")
    if ! rpaths_of "$file" | grep -qx '@loader_path'; then
        install_name_tool -add_rpath '@loader_path' "$file" 2>/dev/null || true
    fi
}

cmd_closure() {
    set +u
    [ $# -ge 2 ] || usage
    local out="$1"
    shift
    mkdir -p "$out"
    out="$(cd "$out" && pwd)"

    local -a search=("$out")
    local root
    for root in "$@"; do
        search+=("$(cd "$(dirname "$root")" && pwd)")
    done
    if [ -n "${MACHO_DEP_SEARCH_PATHS:-}" ]; then
        local entry
        IFS=':' read -r -a entries <<<"$MACHO_DEP_SEARCH_PATHS"
        for entry in "${entries[@]}"; do
            [ -n "$entry" ] && search+=("$entry")
        done
    fi

    local -a queue=("$@")
    local -a copied=()
    local file dep resolved name
    while [ ${#queue[@]} -gt 0 ]; do
        file="${queue[0]}"
        queue=("${queue[@]:1}")
        strip_absolute_rpaths "$file"
        while IFS= read -r dep; do
            [ -n "$dep" ] || continue
            if is_system_dep "$dep"; then
                continue
            fi
            if ! resolved="$(resolve_dep "$dep" "$file" "${search[@]}")"; then
                printf 'error: cannot resolve dependency %s of %s\n' "$dep" "$file" >&2
                exit 1
            fi
            name="$(basename_of "$resolved")"
            local found=0
            for copied_file in ${copied[@]+"${copied[@]}"}; do
                [ "$copied_file" = "$name" ] && found=1
            done
            if [ -f "$out/$name" ] && [ "$found" -eq 0 ]; then
                copied+=("$name")
                queue+=("$out/$name")
            fi
            if [ ! -f "$out/$name" ] && [ "$found" -eq 0 ]; then
                cp -f "$resolved" "$out/$name"
                chmod 755 "$out/$name"
                copied+=("$name")
                queue+=("$out/$name")
                printf '  bundled %s\n' "$name"
            fi
            install_name_tool -change "$dep" "@loader_path/$name" "$file"
        done < <(deps_of "$file")
    done

    for name in ${copied[@]+"${copied[@]}"}; do
        install_name_tool -id "@loader_path/$name" "$out/$name"
        strip_absolute_rpaths "$out/$name"
        sign_one "$out/$name"
    done
    for root in "$@"; do
        name="$(basename_of "$root")"
        install_name_tool -id "@loader_path/$name" "$root"
        strip_absolute_rpaths "$root"
        sign_one "$root"
    done
}

allowlisted() {
    local name="$1" file="$2" pattern
    [ -f "$file" ] || return 1
    while IFS= read -r pattern; do
        pattern="${pattern%%#*}"
        pattern="$(printf '%s' "$pattern" | tr -d '[:space:]')"
        [ -n "$pattern" ] || continue
        # shellcheck disable=SC2254
        case "$name" in
            $pattern) return 0 ;;
        esac
    done <"$file"
    return 1
}

cmd_check() {
    local mode="debug" allowlist="" universal=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --mode) mode="$2"; shift 2 ;;
            --allowlist) allowlist="$2"; shift 2 ;;
            --universal) universal=1; shift ;;
            --) shift; break ;;
            -*) echo "error: unknown option $1" >&2; exit 2 ;;
            *) break ;;
        esac
    done
    [ "$mode" = "strict" ] || [ "$mode" = "debug" ] || {
        echo "error: --mode must be strict or debug" >&2
        exit 2
    }
    [ $# -ge 1 ] || usage
    if [ "$mode" = "strict" ] && [ -z "$allowlist" ]; then
        echo "error: strict mode requires --allowlist" >&2
        exit 2
    fi

    local failed=0
    local root dir dep name path archs
    for root in "$@"; do
        if [ ! -f "$root" ]; then
            printf '  FAIL  missing Mach-O: %s\n' "$root" >&2
            failed=$((failed + 1))
            continue
        fi
        dir="$(cd "$(dirname "$root")" && pwd)"
        if [ "$universal" = "1" ]; then
            archs="$(lipo -archs "$root" 2>/dev/null || true)"
            case " $archs " in
                *" arm64 "*) ;;
                *) printf '  FAIL  %s is missing the arm64 slice (%s)\n' "$root" "$archs" >&2; failed=$((failed + 1)) ;;
            esac
            case " $archs " in
                *" x86_64 "*) ;;
                *) printf '  FAIL  %s is missing the x86_64 slice (%s)\n' "$root" "$archs" >&2; failed=$((failed + 1)) ;;
            esac
        fi
        if [ "$mode" = "strict" ]; then
            while IFS= read -r path; do
                [ -n "$path" ] || continue
                case "$path" in
                    @*) ;;
                    *)
                        printf '  FAIL  %s has absolute LC_RPATH %s\n' "$root" "$path" >&2
                        failed=$((failed + 1))
                        ;;
                esac
            done < <(rpaths_of "$root")
        fi
        while IFS= read -r dep; do
            [ -n "$dep" ] || continue
            is_system_dep "$dep" && continue
            case "$dep" in
                @loader_path/*)
                    name="${dep#@loader_path/}"
                    if [ ! -f "$dir/$name" ]; then
                        printf '  FAIL  %s loads %s but %s is not embedded\n' "$root" "$dep" "$name" >&2
                        failed=$((failed + 1))
                    elif [ "$mode" = "strict" ] && ! allowlisted "$name" "$allowlist"; then
                        printf '  FAIL  %s loads %s which is not in the dependency allowlist\n' "$root" "$name" >&2
                        failed=$((failed + 1))
                    fi
                    ;;
                @rpath/*|@executable_path/*)
                    if [ "$mode" = "strict" ]; then
                        printf '  FAIL  %s has non-relocatable dependency %s\n' "$root" "$dep" >&2
                        failed=$((failed + 1))
                    fi
                    ;;
                /*)
                    if [ "$mode" = "strict" ]; then
                        printf '  FAIL  %s depends on absolute path %s\n' "$root" "$dep" >&2
                        failed=$((failed + 1))
                    elif [ ! -f "$dep" ]; then
                        printf '  FAIL  %s depends on missing %s\n' "$root" "$dep" >&2
                        failed=$((failed + 1))
                    fi
                    ;;
                *)
                    printf '  FAIL  %s has unknown dependency %s\n' "$root" "$dep" >&2
                    failed=$((failed + 1))
                    ;;
            esac
        done < <(deps_of "$root")
    done
    if [ "$failed" -gt 0 ]; then
        printf 'Mach-O dependency check failed (%d problem(s), mode=%s)\n' "$failed" "$mode" >&2
        return 1
    fi
    printf 'macho-deps: %d Mach-O file(s) ok (mode=%s%s)\n' "$#" "$mode" \
        "$([ "$universal" = 1 ] && echo ', universal')"
}

cmd_list() {
    [ $# -eq 1 ] || usage
    local dep
    while IFS= read -r dep; do
        is_system_dep "$dep" && continue
        basename_of "$dep"
    done < <(deps_of "$1")
}

command="${1:-}"
[ -n "$command" ] || usage
shift || true
case "$command" in
    closure) cmd_closure "$@" ;;
    check) cmd_check "$@" ;;
    list) cmd_list "$@" ;;
    -h|--help) usage ;;
    *) echo "error: unknown command $command" >&2; usage ;;
esac
