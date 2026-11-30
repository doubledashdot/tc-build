#!/usr/bin/env bash

set -euo pipefail

base="$(dirname "$(readlink -f "$0")")"
install_dir="${ELECTRON_INSTALL_DIR:-$base/install}"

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

cd "$base" || exit 1

# Avoid hardcoding the host distribution's default target triple when distributing
export DISTRIBUTING=1

# Don't touch pre-existing repo if running on CI
if [[ -d "$base/src/llvm-project" ]] && [[ -n ${GH_RUN_ID:-${GITHUB_ACTIONS:-}} ]]; then
    repo_flag=(--no-update)
else
    repo_flag=(--shallow-clone)
fi

# Determine LTO mode (full LTO requires >64 GiB RAM)
if [[ -n ${ELECTRON_LTO:-} ]]; then
    lto_type="$ELECTRON_LTO"
else
    mem_kib="$(awk '/MemTotal:/ {print $2}' /proc/meminfo 2>/dev/null || echo 0)"
    if ((mem_kib >= 60 * 1024 * 1024)); then
        lto_type="full"
    else
        warn "Less than 60 GiB RAM detected; using ThinLTO instead of full LTO (set ELECTRON_LTO=full to override)."
        lto_type="thin"
    fi
fi

llvm_args=(
    --install-folder "$install_dir"
    --targets ARM AArch64 X86
    --vendor-string "${ELECTRON_VENDOR:-Electron}"
    "${repo_flag[@]}"
)

read -ra pgo_benchmarks <<<"${ELECTRON_PGO:-kernel-defconfig}"
if [[ ${pgo_benchmarks[0]:-} != "none" ]]; then
    llvm_args+=(--pgo "${pgo_benchmarks[@]}")
fi

if [[ $lto_type != "none" ]]; then
    llvm_args+=(--lto "$lto_type")
fi

enable_bolt="${ELECTRON_BOLT:-1}"
if [[ $enable_bolt == "1" || $enable_bolt == "true" ]]; then
    llvm_args+=(--bolt)
fi

if [[ -n ${ELECTRON_LLVM_REF:-} ]]; then
    llvm_args+=(--ref "$ELECTRON_LLVM_REF")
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
        # shellcheck disable=SC2016  # $ORIGIN is an ELF rpath token, not a shell variable
        patchelf --set-rpath '$ORIGIN/../lib' "$bin"
    else
        # shellcheck disable=SC2016  # $ORIGIN is an ELF rpath token, not a shell variable
        patchelf --set-rpath '$ORIGIN/../lib:$ORIGIN/../../lib' "$bin"
    fi
done < <(find "$install_dir" -mindepth 2 -maxdepth 3 -type f -exec file {} + | grep -E ': *ELF .* interpreter' | sed 's/: *ELF .*//')

# Create Android triple compatibility symlinks for vdso32 / legacy Snapdragon Makefiles
msg "Creating Android triple compatibility symlinks..."
pushd "$install_dir/bin" >/dev/null || exit 1
for tool in addr2line ar as c++filt elfedit gprof ld ld.bfd nm objcopy objdump ranlib readelf size strings strip; do
    if [[ -e "aarch64-linux-gnu-$tool" ]]; then
        ln -sf "aarch64-linux-gnu-$tool" "aarch64-linux-android-$tool"
    fi
    if [[ -e "arm-linux-gnueabi-$tool" ]]; then
        ln -sf "arm-linux-gnueabi-$tool" "arm-linux-androideabi-$tool"
    fi
done
popd >/dev/null || exit 1
