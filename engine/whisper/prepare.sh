#!/bin/bash
# Stage only the Rust dependencies for the app. Never edit a developer's
# ApxInf worktree. The normal apxrun manifest remains the reference build.
set -euo pipefail
engine=$(cd "$(dirname "$0")/.." && pwd)
out="${CARGO_TARGET_DIR:?Set CARGO_TARGET_DIR}/apxel-source"
mkdir -p "$out/apxinf/crates" "$out/apxrun"
file=apxinf-model/src/metal_whisper/encoder.rs
source="$engine/apxinf/crates/$file"
destination="$out/apxinf/crates/$file"
tmp=$(mktemp "$out/encoder.XXXXXXXX")
trap 'rm -f "$tmp"' EXIT
patch -s -F 0 -o "$tmp" "$source" < "$engine/whisper/attention.patch" >&2
rsync -a --delete --exclude="/$file" "$engine/apxinf/crates/" "$out/apxinf/crates/"
rsync -a --delete --exclude=/target/ "$engine/apxrun/" "$out/apxrun/"
if ! cmp -s "$tmp" "$destination"; then mv "$tmp" "$destination"; fi
echo "$out/apxrun"
