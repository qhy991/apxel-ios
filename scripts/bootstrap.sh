#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD"
mkdir -p .build
export IPHONEOS_DEPLOYMENT_TARGET=17.4

checkout() {
    local repo="$1" dir="$2" revision="$3"
    if [[ ! -d "$dir/.git" ]]; then
        git init -q "$dir"
        git -C "$dir" remote add origin "$repo"
    fi
    if ! git -C "$dir" rev-parse --verify HEAD >/dev/null 2>&1; then
        git -C "$dir" fetch --depth=1 origin "$revision"
        git -C "$dir" checkout --detach "$revision"
    fi
    if [[ "$(git -C "$dir" rev-parse HEAD)" != "$revision" ]]; then
        echo "Expected $dir at $revision. Move your checkout aside to retry." >&2
        exit 1
    fi
}

checkout https://github.com/qhy991/apxinf-metal.git engine/apxinf 94bb6f28c449d9105bfe451fffa83a7c7187d898
if [[ -z "${MLX_ROOT:-}" ]]; then
    checkout https://github.com/ml-explore/mlx.git .build/mlx 36969c094354086e15d2a327a9c50feb20b9cf11
    # Upstream invokes the macOS Metal compiler even for a cross build.
    for file in CMakeLists.txt mlx/backend/metal/kernels/CMakeLists.txt mlx/distributed/jaccl/lib/CMakeLists.txt; do
        sed -i '' -e 's/-sdk macosx/-sdk iphoneos/g' -e 's/-mmacosx-version-min/-miphoneos-version-min/g' ".build/mlx/$file"
    done
    export MLX_ROOT="$root/.build/mlx-ios"
    cmake -S .build/mlx -B .build/mlx-build -DCMAKE_SYSTEM_NAME=iOS \
        -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_SYSROOT=iphoneos \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$IPHONEOS_DEPLOYMENT_TARGET" \
        -DCMAKE_INSTALL_PREFIX="$MLX_ROOT" -DCMAKE_BUILD_TYPE=Release \
        -DMLX_BUILD_TESTS=OFF -DMLX_BUILD_EXAMPLES=OFF -DMLX_BUILD_BENCHMARKS=OFF \
        -DMLX_BUILD_PYTHON_BINDINGS=OFF -DBUILD_SHARED_LIBS=OFF
    cmake --build .build/mlx-build --target install --parallel "${JOBS:-6}"
fi
[[ -f "$MLX_ROOT/lib/libmlx.a" && -f "$MLX_ROOT/lib/mlx.metallib" ]] || {
    echo "Missing iOS library or shaders in $MLX_ROOT/lib" >&2
    exit 1
}
export CARGO_TARGET_DIR="$root/.build/cargo"
bridge=$(bash engine/whisper/prepare.sh)
cargo build --manifest-path "$bridge/Cargo.toml" --locked --release --target aarch64-apple-ios
