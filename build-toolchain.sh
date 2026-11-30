#!/usr/bin/env bash

set -euo pipefail

base="$(dirname "$(readlink -f "$0")")"
install_dir="${PROTON_INSTALL_DIR:-$base/install}"

# Function to show an informational message
function msg() {
    echo -e "\e[1;32m$*\e[0m"
}

function warn() {
    echo -e "\e[1;33m$*\e[0m" >&2
}

for cmd in file patchelf strip; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "Error: '$cmd' could not be found, please install it!" >&2
        exit 1
    fi
done

cd "$base"

# Avoid hardcoding the host distribution's default target triple when distributing
export DISTRIBUTING=1

# Don't touch pre-existing repo if running on CI
if [[ -d "$base/src/llvm-project" ]] && [[ -n ${GH_RUN_ID:-${GITHUB_ACTIONS:-}} ]]; then
    repo_flag=(--no-update)
else
    repo_flag=(--shallow-clone)
fi

# Determine LTO mode (full LTO requires >64 GiB RAM)
if [[ -n ${PROTON_LTO:-} ]]; then
    lto_type="$PROTON_LTO"
else
    mem_kib="$(awk '/MemTotal:/ {print $2}' /proc/meminfo 2>/dev/null || echo 0)"
    if ((mem_kib >= 60 * 1024 * 1024)); then
        lto_type="full"
    else
        warn "Less than 60 GiB RAM detected; using ThinLTO instead of full LTO (set PROTON_LTO=full to override)."
        lto_type="thin"
    fi
fi

llvm_args=(
    --install-folder "$install_dir"
    --targets ARM AArch64 X86
    --vendor-string "${PROTON_VENDOR:-Proton}"
    "${repo_flag[@]}"
)

read -ra pgo_benchmarks <<<"${PROTON_PGO:-kernel-defconfig}"
if [[ ${pgo_benchmarks[0]:-} != "none" ]]; then
    llvm_args+=(--pgo "${pgo_benchmarks[@]}")
fi

if [[ $lto_type != "none" ]]; then
    llvm_args+=(--lto "$lto_type")
fi

if [[ -n ${PROTON_LLVM_REF:-} ]]; then
    llvm_args+=(--ref "$PROTON_LLVM_REF")
fi

if [[ -n ${GITHUB_ACTIONS:-} ]]; then
    llvm_args+=(--no-ccache)
fi

if [[ $# -gt 0 ]]; then
    llvm_args+=("$@")
fi

# Build LLVM
msg "Building LLVM..."
./build-llvm.py "${llvm_args[@]}"

# Build binutils
msg "Building binutils..."
./build-binutils.py \
    --install-folder "$install_dir" \
    --targets arm aarch64 x86_64

# Remove unused products
msg "Removing unused products..."
rm -fr "$install_dir/include"
rm -f "$install_dir"/lib/*.a "$install_dir"/lib/*.la

# Strip remaining products
msg "Stripping remaining products..."
while IFS= read -r f; do
    strip --strip-unneeded "$f"
done < <(find "$install_dir" -type f -exec file {} + | grep -E ': *ELF .*(executable|shared object).*not stripped' | sed 's/: *ELF .*//')

# Set executable rpaths so setting LD_LIBRARY_PATH isn't necessary
msg "Setting library load paths for portability..."
while IFS= read -r bin; do
    echo "$bin"
    if [[ $bin == "$install_dir"/bin/* ]]; then
        patchelf --set-rpath '$ORIGIN/../lib' "$bin"
    else
        patchelf --set-rpath '$ORIGIN/../lib:$ORIGIN/../../lib' "$bin"
    fi
done < <(find "$install_dir" -mindepth 2 -maxdepth 3 -type f -exec file {} + | grep -E ': *ELF .* interpreter' | sed 's/: *ELF .*//')
