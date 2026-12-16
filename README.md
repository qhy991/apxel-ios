<p align="center">
  <img src="app/Assets.xcassets/ApxelMark.imageset/Apxel.png" width="108" alt="Apxel">
</p>
<h1 align="center">Apxel</h1>
<p align="center"><strong>Ask your iPhone about a photo and a recording in the same question.</strong></p>
<p align="center"><a href="README.zh-CN.md">简体中文</a> · <a href="#build-and-install-on-iphone">Build for iPhone</a> · <a href="#pick-a-model">10 models</a> · <a href="LICENSE">Apache-2.0</a></p>
<p align="center">
  <img src="docs/catalog-en.png" width="258" alt="Apxel · LFM3-Omni-2B">
  &nbsp;&nbsp;
  <img src="docs/omni-en.png" width="258" alt="Apxel · Omni">
</p>

Apxel is a SwiftUI app for local inference on iOS 17.4+. Download a model once and use it offline. Alongside multimodal questions, you can chat, synthesize speech, transcribe recordings and classify text. The screenshots above show the simulator UI.

## Try Omni

1. On a physical iPhone, choose **Deploy → Omni → Download model**. The three files total 1.41 GB. ModelScope is the default. You can switch to Hugging Face before downloading or after pausing.
2. Tap **Open Omni → Explore the Apxel logo**, then send the suggested question. This example uses the bundled icon, so you can try it without opening your photo library.
3. Choose a photo and record or import up to 30 seconds of audio. Try asking *Which part of the photo does the speaker describe?* Reuse the attachments for a new question, or tap **Follow up** to carry over the last two exchanges. Expand **Included messages** to review them. Changing attachments resets this history.
4. Use the speaker button to read the answer aloud with the iOS system voice. Tap again to stop.

**Scope** · LFM3-Omni-2B accepts one image, mono audio and text together. The app fits images into a 384 × 384 frame and returns up to 192 text tokens. The model outputs text only. The speaker button uses iOS speech synthesis. For Qwen3-TTS, use the separate Speech tab. Video input is unsupported. Image prompts, joint image and audio prompts, and repeated questions with the same attachments have been verified on iPhone 17 Pro. The simulator covers import and UI.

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
| **Omni** | [LFM3 Omni 2B Q4_K_M](https://modelscope.cn/models/LiquidAI/LFM3-Omni-2B-GGUF) · [tokenizer](https://modelscope.cn/models/LiquidAI/LFM3-Omni-2B-MLX-4bit) | **1.41 GB** |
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

## How Omni runs

Swift prepares the photo and 16 kHz audio locally. [OmniSession](app/Apxel/OmniSession.swift) sends them to the [Rust bridge](engine/apxrun/src/omni) on the same engine thread used for chat. The bridge reads GGUF through [ApxInf Metal](https://github.com/qhy991/apxinf-metal), maps quantized matrices and uses its Q4_K and Q6_K kernels with [MLX](https://github.com/ml-explore/mlx). It opens the projector on the first media request.

The pinned engine already includes the causal depthwise convolution and half-split RoPE shader bodies shared with [MetalInfer](https://github.com/qhy991/metalinfer). No extra checkout is required. The [fused QK kernel](engine/apxrun/src/omni/fused.rs) combines RMS normalization and rotation for 16 query and 4 key heads. Its tests compare BF16 output with the original ApxInf operations.

Opening Omni prepares the text weights on the engine thread. Reusing identical attachments skips encoding and the corresponding part of the decoder prefill. Only the media prefix is reused automatically. Each question gets its own preallocated KV cache. Closing the sheet releases the model and attachment cache. The audio downsampler processes long recordings in overlapping blocks of 512 frames.

## Development

- [ModelManifest.swift](app/ApxelKit/Sources/ApxelKit/ModelManifest.swift) and [OnlineCatalog.swift](app/ApxelKit/Sources/ApxelKit/OnlineCatalog.swift) define supported files, pinned revisions and digests. A new architecture also needs engine support.
- [ModelStore.swift](app/ApxelKit/Sources/ApxelKit/ModelStore.swift) handles verification and placement. [HostedDownload.swift](app/ApxelKit/Sources/ApxelKit/HostedDownload.swift) streams downloads to disk.
- [apxrun.h](engine/apxrun/include/apxrun.h) defines the C boundary. Keep Metal work on the engine thread.
- Run the offline suite with `swift test --package-path app/ApxelKit`. Run `APXEL_LIVE_DOWNLOAD=1 swift test --package-path app/ApxelKit --filter CatalogTests` to test ModelScope resume and switching from Hugging Face with Qwen files (about 11 MB).
- For a signed device with Qwen3 installed, launch with `--model qwen3-0.6b --tab Chat --smoke-chat` for a short fixed prompt. A launch with `--model qwen3-0.6b --download` starts that catalog download with cellular disabled.
- For a Debug build with Omni installed, launch with `--model lfm3-omni-2b-q4-k-m --omni --smoke-omni` to ask about the icon. Add `--smoke-omni-audio` to include your own short `Documents/omni-sample.wav`. Use `--smoke-omni-followup` to recall a project name from the first question. These switches do not activate the microphone.
- Append `--bench-omni` to run 11 requests in one session. The benchmark disables preloading. The first request loads the model. The next 10 reuse the media prefix and independently compute the question and answer tokens. The app writes timing data to `Library/Caches/omni-benchmark.json` in its container. Time to first token includes queueing and model loading and excludes image resizing and audio resampling. Divide the tokens after the first by the remaining time for decode throughput. The process footprint is sampled roughly every 50 ms and may miss short peaks.

Contributions are welcome. Include a reproducible case, the model ID, the OS and hardware family and relevant test results. Remove personal identifiers, prompts, recordings and signing data.
