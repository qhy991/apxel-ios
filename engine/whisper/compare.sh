#!/bin/bash
# Compare reference and fused Whisper on caller-supplied synthetic mono WAVs.
set -euo pipefail
if [[ $# -lt 2 ]]; then
    echo "Usage: $0 MODEL_DIRECTORY FIXTURE.wav [...]" >&2
    exit 2
fi
here=$(cd "$(dirname "$0")" && pwd)
export CARGO_TARGET_DIR="$here/../../.build/whisper-check"
: "${MLX_ROOT:?Set MLX_ROOT to a macOS MLX installation}"
export DYLD_LIBRARY_PATH="$MLX_ROOT/lib${DYLD_LIBRARY_PATH:+:$DYLD_LIBRARY_PATH}"
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
model=$1
shift
build_and_run() {
    local bridge=$1 dest=$2
    shift 2
    cargo build --locked --release --manifest-path "$bridge/Cargo.toml" --target aarch64-apple-darwin
    clang -O2 -I"$bridge/include" "$here/compare.c" \
        "$CARGO_TARGET_DIR/aarch64-apple-darwin/release/libapxrun.a" \
        -framework Foundation -framework Accelerate -framework Metal -framework QuartzCore \
        -L"$MLX_ROOT/lib" -lmlx -lc++ -o "$scratch/check"
    "$scratch/check" "$model" "$scratch/$dest" "$@"
}
build_and_run "$here/../apxrun" reference "$@"
build_and_run "$("$here/prepare.sh")" fused "$@"
for ((i=1; i<=$#; ++i)); do
    cmp -s "$scratch/reference.$i" "$scratch/fused.$i" || {
        echo "Transcript differs at input $i" >&2
        exit 1
    }
done
echo "Matched $# transcripts"
