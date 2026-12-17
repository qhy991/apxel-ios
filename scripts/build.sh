#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
out="$PWD/.build/DerivedData"
config="${CONFIGURATION:-Debug}"
case "$config" in Debug|Release) ;; *) echo "Expected Debug or Release" >&2; exit 64 ;; esac
args=(-project app/Apxel.xcodeproj -scheme Apxel -configuration "$config" -derivedDataPath "$out")
if [[ "${OMNI_BENCH:-0}" == 1 ]]; then
    args+=('OTHER_SWIFT_FLAGS=$(inherited) -D OMNI_BENCH')
fi
case "${1:-sim}" in
    sim)
        xcodebuild "${args[@]}" -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' build
        echo "$out/Build/Products/$config-iphonesimulator/Apxel.app"
        ;;
    ios)
        : "${DEVELOPMENT_TEAM:?Set your Apple team ID}"
        : "${BUNDLE_ID:?Set a unique bundle identifier}"
        export MLX_ROOT="${MLX_ROOT:-$PWD/.build/mlx-ios}"
        library="$PWD/.build/cargo/aarch64-apple-ios/release/libapxrun.a"
        if [[ ! -f "$MLX_ROOT/lib/mlx.metallib" ]]; then
            echo "Run scripts/bootstrap.sh before building for a device." >&2
            exit 1
        fi
        ./scripts/bootstrap.sh
        app="$out/Build/Products/$config-iphoneos/Apxel.app"
        xcodebuild "${args[@]}" -sdk iphoneos -destination 'generic/platform=iOS' \
            -allowProvisioningUpdates DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" \
            PRODUCT_BUNDLE_IDENTIFIER="$BUNDLE_ID" APXEL_LIBAPXRUN="$library" build
        cp "$MLX_ROOT/lib/mlx.metallib" "$app/"
        # A previous incremental build may have included the optional encoder.
        rm -rf "$app/MemoryEncoder"
        if [[ -n "${MEMORY_ENCODER:-}" ]]; then
            mkdir "$app/MemoryEncoder"
            cp -R "$MEMORY_ENCODER"/{words.bin,vocab.txt,MemoryEncoder.mlmodelc} "$app/MemoryEncoder/"
        fi
        identity=$(codesign -dvv "$app" 2>&1 | sed -n 's/^Authority=\(Apple Development: .*\)$/\1/p')
        [[ -n "$identity" ]] || { echo "Missing development signing identity" >&2; exit 1; }
        codesign -d --entitlements - --xml "$app" > "$out/entitlements.plist"
        codesign --force --sign "$identity" --entitlements "$out/entitlements.plist" "$app"
        codesign --verify --deep --strict "$app"
        echo "$app"
        ;;
    *) echo "Usage: scripts/build.sh sim|ios" >&2; exit 64 ;;
esac
