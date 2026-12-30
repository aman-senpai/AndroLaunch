# common.sh — shared helpers for native/deps/scripts/*.sh.
# Sourced, not executed. Logs go to stderr unless noted; callers that promise
# "prefix on stdout" keep stdout clean.
set -euo pipefail

ANDROLAUNCH_MACOS_DEPLOYMENT_TARGET="${ANDROLAUNCH_MACOS_DEPLOYMENT_TARGET:-15.3}"

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
info() { printf '  %s\n' "$*" >&2; }
step() { printf '\n== %s ==\n' "$*" >&2; }

sha256_of() { shasum -a 256 "$1" | awk '{print $1}'; }

verify_sha256() {
  local file="$1" expected="$2" actual
  actual="$(sha256_of "$file")"
  [ "$actual" = "$expected" ] || die "checksum mismatch for $file: $actual != $expected"
  info "sha256 ok: $(basename "$file")"
}

download() {
  local url="$1" destination="$2"
  if [ -s "$destination" ]; then return 0; fi
  mkdir -p "$(dirname "$destination")"
  info "downloading $(basename "$destination")"
  curl --fail --location --silent --show-error --retry 3 --retry-all-errors \
    --connect-timeout 20 --output "$destination" "$url"
}

download_verified() {
  local url="$1" destination="$2" expected="$3"
  if [ -s "$destination" ]; then
    if [ "$(sha256_of "$destination")" = "$expected" ]; then return 0; fi
    rm -f "$destination"
  fi
  download "$url" "$destination"
  verify_sha256 "$destination" "$expected"
}

# host_arch: arm64 or x86_64 for the build host.
host_arch() {
  case "$(uname -m)" in
    arm64) printf 'arm64\n' ;;
    x86_64) printf 'x86_64\n' ;;
    *) die "unsupported host arch: $(uname -m)" ;;
  esac
}

# validate_arch <arch>
validate_arch() {
  case "$1" in
    arm64|x86_64) ;;
    *) die "arch must be arm64 or x86_64 (got: ${1:-})" ;;
  esac
}

# write_cc_wrappers <dir> <arch>
# Compiler launchers that force -arch <arch>. Meson/CMake use them as CC/CXX
# so the non-host slice builds with the Xcode compiler.
write_cc_wrappers() {
  local dir="$1" arch="$2"
  mkdir -p "$dir"
  cat >"$dir/cc-$arch" <<EOF
#!/bin/sh
exec /usr/bin/clang -arch $arch "\$@"
EOF
  cat >"$dir/cxx-$arch" <<EOF
#!/bin/sh
exec /usr/bin/clang++ -arch $arch "\$@"
EOF
  chmod +x "$dir/cc-$arch" "$dir/cxx-$arch"
}

# meson_cross_file <path> <arch> <wrapper-dir> <root-prefix>
# Cross file for building the non-host macOS slice on Apple clang.
meson_cross_file() {
  local path="$1" arch="$2" wrappers="$3" root_prefix="${4:-}"
  cat >"$path" <<EOF
[binaries]
c = '$wrappers/cc-$arch'
cpp = '$wrappers/cxx-$arch'
pkgconfig = 'pkg-config'
ar = 'ar'
strip = 'strip'

[properties]
root = '$root_prefix'
osx_version_min = '$ANDROLAUNCH_MACOS_DEPLOYMENT_TARGET'

[host_machine]
system = 'darwin'
cpu_family = '$arch'
cpu = '$arch'
endian = 'little'

[built-in options]
c_args = ['-arch', '$arch', '-mmacosx-version-min=$ANDROLAUNCH_MACOS_DEPLOYMENT_TARGET']
cpp_args = ['-arch', '$arch', '-mmacosx-version-min=$ANDROLAUNCH_MACOS_DEPLOYMENT_TARGET']
EOF
}

# lipo_merge <output> <aarch64> <x86_64>
lipo_merge() {
  lipo -create "$2" "$3" -output "$1"
  info "universal: $(lipo -archs "$1")"
}
