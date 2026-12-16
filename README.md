# Apxel for iOS

[简体中文](README.zh-CN.md) · [Apache-2.0](LICENSE)

Run chat, speech synthesis, transcription and text classification on an iPhone. Apxel uses SwiftUI, a Swift package for model management, and a Rust bridge to [ApxInf Metal](https://github.com/qhy991/apxinf-metal) and [MLX](https://github.com/ml-explore/mlx). Inference runs locally. Download a model once or import its files from a computer.

## Try the UI on a Mac

Use an Apple silicon Mac with full Xcode selected and an iOS simulator already booted. The simulator builds the interface and download manager. Metal inference requires a physical iPhone.

~~~
git clone https://github.com/qhy991/apxel-ios.git
cd apxel-ios
swift test --package-path app/ApxelKit
./scripts/build.sh sim
xcrun simctl install booted .build/DerivedData/Build/Products/Debug-iphonesimulator/Apxel.app
xcrun simctl launch booted org.example.apxel
~~~

## Build and install on iPhone

The deployment target is iOS 17.4. The build was exercised with Xcode 27.2, Rust 1.100 and CMake 4.5. Install Git, CMake, Rust via rustup, the iOS SDK and the Xcode Metal Toolchain. Sign in to Xcode, connect a paired iPhone with Developer Mode enabled and use your own Apple team ID and a unique bundle ID. Signing must support the increased memory limit entitlement in Apxel.entitlements.

~~~
rustup target add aarch64-apple-ios
xcrun -sdk iphoneos metal --version
./scripts/bootstrap.sh
export DEVELOPMENT_TEAM=YOUR_TEAM_ID
export BUNDLE_ID=org.example.yourname.apxel
./scripts/build.sh ios
xcrun devicectl list devices
export DEVICE=YOUR_DEVICE_IDENTIFIER
xcrun devicectl device install app --device "$DEVICE" .build/DerivedData/Build/Products/Debug-iphoneos/Apxel.app
xcrun devicectl device process launch --device "$DEVICE" "$BUNDLE_ID"
~~~

The bootstrap script fetches pinned Git revisions into engine/apxinf and .build/mlx, targets the iOS Metal compiler, builds MLX and builds the locked Rust static library. The first run requires network access and can take several minutes. Set JOBS=4 to reduce concurrent MLX compilation. For an existing compatible iOS build, export MLX_ROOT as the absolute directory containing include, lib/libmlx.a and lib/mlx.metallib before running both scripts.

Use scripts/build.sh ios after edits. It rebuilds the bridge, links the app, copies mlx.metallib beside the executable, signs with the app’s own entitlements and verifies the signature. Opening the Xcode project alone skips these steps. If signing fails, check the team, bundle ID and profile in Xcode. No provisioning profile, distribution certificate or prebuilt app is included.

## Pick a model

Open **Deploy**, choose a task and select a model. Tap **Download model**. The default source is **ModelScope**. You can select **Hugging Face** under **Download source**. The app remembers your choice. Review the linked model card and terms, then confirm. Cellular downloads are off by default. Keep the app in the foreground. Pause saves the partial file, and Resume requests the missing bytes even after restarting the app. If the server ignores Range, that file starts over. A failed digest discards the staged set. You can remove a partial download or delete an installed model in Deploy.

| Task | Model and upstream terms | Download |
| --- | --- | ---: |
| Chat | [Qwen3 0.6B](https://huggingface.co/Qwen/Qwen3-0.6B) · recommended first run | 1.52 GB |
| Chat | [LFM3 1.7B MLX 4-bit](https://huggingface.co/LiquidAI/LFM3-1.7B-MLX-4bit) | 0.99 GB |
| Chat | [LFM3 1.7B](https://huggingface.co/LiquidAI/LFM3-1.7B) | 3.48 GB |
| Chat | [MiniCPM5 2B](https://huggingface.co/openbmb/MiniCPM5-2B) | 5.04 GB |
| Chat | [MiniCPM5 15B Q3](https://huggingface.co/openbmb/MiniCPM5-15B-A2.5B-Q3_gud-LCO-GGUF) · [tokenizer and template](https://huggingface.co/openbmb/MiniCPM5-15B-A2.5B) | 6.83 GB |
| Speech | [Qwen3 TTS 1.7B CustomVoice](https://huggingface.co/Qwen/Qwen3-TTS-12Hz-1.7B-CustomVoice) | 4.52 GB |
| Transcription | [Whisper Large v3 Turbo 4-bit](https://huggingface.co/mlx-community/whisper-large-v3-turbo-4bit) | 0.46 GB |
| Classification | [d3-lite](https://huggingface.co/vllm-sr/d3-lite) | 1.73 GB |
| Classification | [Clef Flash 4-bit](https://huggingface.co/mlx-community/clef-flash-4bit) · experimental | 6.21 GB |

Sizes are rounded decimal file totals. Allow additional storage during replacement. Memory use depends on the checkpoint, prompt length and iOS process limit. Some phones cannot load the larger models. Start with Qwen3 for chat and d3-lite for classification. Clef has only been verified on Mac in this release. Classification accepts text and 2–8 labels. Changing active chat models clears the current conversation after confirmation. The fixed reference benchmark is specific to MiniCPM5 15B.

## Downloads and privacy

Each provider has its own pinned revisions. Both providers use the same file sizes and SHA-256 digests, so you can pause, switch sources and resume. The app contacts the selected source without automatic failover. The host and its CDN receive the download request. Apxel checks size and SHA-256 for each file before installing the verified folder under Documents/Models. Other import options support Files, folders and a custom HTTP(S) base URL. Use HTTPS or a trusted local network. Preserve relative paths, including the speech_tokenizer subfolder for TTS. Custom sources must match the catalog exactly. Pause and resume apply to the built-in catalog.

Models, recordings and exported files can be accessed through the app’s Documents folder. Keep private data out of issue reports. Review the terms of each model before use or redistribution. The Apache license covers the app source. This repository ships no weights.

## Development

- [ModelManifest.swift](app/ApxelKit/Sources/ApxelKit/ModelManifest.swift) and [OnlineCatalog.swift](app/ApxelKit/Sources/ApxelKit/OnlineCatalog.swift) define supported files, pinned revisions and digests. A new architecture also needs engine support.
- [ModelStore.swift](app/ApxelKit/Sources/ApxelKit/ModelStore.swift) handles verification and placement. [HostedDownload.swift](app/ApxelKit/Sources/ApxelKit/HostedDownload.swift) streams downloads to disk.
- [apxrun.h](engine/apxrun/include/apxrun.h) defines the C boundary. Keep Metal work on the engine thread.
- Run the offline suite with `swift test --package-path app/ApxelKit`. Run `APXEL_LIVE_DOWNLOAD=1 swift test --package-path app/ApxelKit --filter CatalogTests` to test ModelScope resume and switching from Hugging Face with Qwen files (about 11 MB).
- For a signed device with Qwen3 installed, launch with `--model qwen3-0.6b --tab Chat --smoke-chat` for a short fixed prompt. A launch with `--model qwen3-0.6b --download` starts that catalog download with cellular disabled.

Contributions are welcome. Include a reproducible case, the model ID, the OS and hardware family and relevant test results. Remove personal identifiers, prompts, recordings and signing data.
