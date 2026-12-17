<p align="center">
  <img src="app/Assets.xcassets/ApxelMark.imageset/Apxel.png" width="108" alt="Apxel">
</p>
<h1 align="center">Apxel</h1>
<p align="center"><strong>Plan your day, draft mail and track expenses with models running on your iPhone.</strong></p>
<p align="center"><a href="README.zh-CN.md">简体中文</a> · <a href="docs/install-iphone.md">Install on iPhone</a> · <a href="#pick-a-model">11 models</a> · <a href="LICENSE">Apache-2.0</a></p>

Apxel is an iPhone personal assistant built on **[ApxInf](https://github.com/infinigence/ApxInf)**. The iOS build uses [ApxInf Metal](https://github.com/qhy991/apxinf-metal) for on-device inference. It includes the causal depthwise convolution and half-split RoPE shaders shared with **[MetalInfer](https://github.com/qhy991/metalinfer)**. No separate MetalInfer checkout is needed.

<p align="center">
  <img src="docs/assistant-en.png" width="238" alt="Apxel · Assistant">
  &nbsp;&nbsp;
  <img src="docs/omni-en.png" width="238" alt="Apxel · Omni">
  &nbsp;&nbsp;
  <img src="docs/talk-en.png" width="238" alt="Apxel · Voice chat">
</p>

Apxel is a SwiftUI app for local inference on iOS 17.4+. Download a model once and use it offline. Alongside multimodal questions, you can chat, synthesize speech, transcribe recordings and classify text. The screenshots above show the simulator UI.

[Model selection, streaming and inference measurements (Chinese)](docs/inference.zh-CN.md) · [Vision and Whisper ANE experiments and iPhone power profiling (Chinese)](docs/ane.zh-CN.md)

## Weather

Tap Weather forecast or ask “Will it rain in Shanghai tomorrow?” or “What’s the weather this week?”. “Open Weather” attempts to launch the system app using `weather://` with no query parameters. The in-app forecast works independently of that URL scheme.

The forecast uses [Open-Meteo](https://open-meteo.com/) and its [geocoding API](https://open-meteo.com/en/docs/geocoding-api) with place names from [GeoNames](https://www.geonames.org/). Confirm a city or choose current location for the first query. City search sends the confirmed name and selects the first match. Check the region for ambiguous names. Location is optional and only requested during use. Forecast requests round coordinates to 0.1°. The provider sees the network address, while audio, conversation text and precise location stay on the device. Opting into automatic lookup stores the default city or location preference locally. Clear it on the weather card.

Dates use the forecast location's time zone. Peak precipitation chance is the maximum hourly probability for the day. Conditions may differ from Apple Weather. The free endpoint is for non-commercial use under the [provider terms](https://open-meteo.com/en/terms). Data is licensed under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/). Apxel translates weather codes and rounds displayed values.

## Omni calls and long-term memory

Install Omni in Deploy, then tap Voice call or Video call in Assistant. Allow the microphone and, for video, the camera. The microphone stays on during calls. Pause for about half a second to finish a turn. Omni transcribes the question and generates a short spoken answer locally. Speak to interrupt. Pause stops capture. Tap the red End button or background the app to end the call. If echo cancellation is unavailable, the mic reopens after each answer and the conversation pauses after eight seconds without speech.

Video starts with the front camera and follows the camera’s rotation coordinator. Switch cameras to show a nearby object. Omni uses one frame per question at the end of your turn. No video is saved. Transcription and speech synthesis can make mistakes. Spoken output covers up to the first 80 characters.

1. Open Long-term memory in Assistant and enable it. Add a preference manually or say “Remember that I like oolong tea” in a call or Assistant.
2. Optionally enable Learn preferences during calls. Omni classifies short user statements separately to distinguish persistent preferences, habits and names from temporary requests. Automatic learning pauses in Low Power Mode or under thermal pressure. Review mistakes and avoid sharing sensitive information.
3. Ask “What tea do I like?” in a new call. Assistant chat and calls launched from Assistant use up to three memories ranked by relevance, mentions and recency. Tool selection, email processing and proactive alerts receive no memories.
4. Tap to edit, swipe to delete or clear the list. Turning memory off pauses saving and recall and leaves existing entries in place. Up to 100 entries are kept in a protected on-device app directory excluded from backups. The memory store keeps no call archive, audio or pictures. Model weights are unchanged.

## Conversation and task reviews

Install Omni, open Assistant → Long-term memory and turn on both memory and Review conversations and tasks. Calls additionally require Learn preferences during calls. Reviews start off. Existing JSON preferences and settings migrate into local SQLite on first use. The old file is removed only after the transaction commits.

- When Assistant is idle after a chat reply, Omni checks the user's statement for durable preferences or project progress. Calls reuse Omni with a separate, empty inference context. The model can skip, add, reinforce, update or propose a correction. Stored quotes must come from the user. Classification can be wrong.
- Recent reviews groups selected excerpts by conversation and records task results, up to six items per group and 60 groups. New task starts another chat group. Only outcome labels enter tool reviews. Calendar writes require receipts. Assistant's email draft card distinguishes a saved draft from mail queued by the system. Delivery is unknown.
- For manual memories, choose whether to keep the original or accept a correction. Swipe to delete a review without removing independent preferences. Deleting a preference removes its references. Clearing all memories also removes reviews.
- Assistant chat and calls retrieve up to three relevant preferences and excerpts. Calendar writes, mail delivery, shortcuts and weather requests receive no memory context. Heat, low power, leaving the app or an unavailable model can interrupt reviews. Unsaved task inputs are discarded on backgrounding.

### Semantic memory search

Save “I dislike working in crowded places” and ask “Find a café where I can work.” Search can match the preference even with different wording. Ranking combines keyword overlap, vector similarity, repetition and recency. Matches can be wrong. Chinese and English use separate vector spaces. The default build uses [Apple sentence embeddings](https://developer.apple.com/documentation/naturallanguage/nlembedding/sentenceembedding%28for%3A%29) when available. Keyword lookup remains available in Low Power Mode, under serious thermal pressure or without an encoder.

SQLite caches vectors for saved preferences and project excerpts from enabled reviews. Query vectors stay in memory. Each lookup fills up to 12 missing entries, so older memories may take several queries to index. Edits and deletions invalidate associated vectors. Disabling memory keeps existing data. Clearing memory also deletes summaries and the index.

**Optional Chinese Core ML encoder**. Complete the device setup below including dependencies and signing variables, then run these commands at the repository root. The converter checks the pinned [BAAI/bge-small-zh-v1.5](https://huggingface.co/BAAI/bge-small-zh-v1.5) weights and vocabulary and produces about 45 MiB of FP16 assets. Chinese input uses the first 62 WordPieces plus two special tokens. Core ML can schedule work on CPU and Neural Engine. The app includes these assets at signing time and never downloads them. Pass MEMORY_ENCODER on each build or omit it to return to the system encoder.

~~~
python3 -m venv .build/memory-env
.build/memory-env/bin/pip install 'coremltools==9.0' numpy
src=.build/bge-small-zh
mkdir -p "$src"
rev=7999e1d3359715c523056ef9478215996d62a620
for f in model.safetensors vocab.txt; do
  curl -fL "https://huggingface.co/BAAI/bge-small-zh-v1.5/resolve/$rev/$f" -o "$src/$f"
done
.build/memory-env/bin/python scripts/memory_encoder.py "$src" .build/memory-encoder
MEMORY_ENCODER="$PWD/.build/memory-encoder" ./scripts/build.sh ios
~~~

## Proactive alerts

Tap the bell in Assistant. Both options start off and require notification permission and a local BotPsy installation. Decisions pause in Low Power Mode, under thermal pressure or when the model is unavailable.

- **Cooling alerts** use the city you enter and Open-Meteo. The service receives the city query and coarse city coordinates. No background location is needed. The Agent compares adjacent daily highs and chooses whether to suggest an extra layer. The app verifies an actual drop before scheduling. Alerts can be scheduled three days ahead for 8 AM on the phone, with a same-morning check before noon.
- **Important unread mail** requires a connected 163 inbox. The Agent sees only unread subjects from the last 48 hours among the latest 20 messages. Its only choices are to flag for attention locally or stay quiet. Notifications show a count. Tap to review the selection. The app remembers message IDs and decisions, groups alerts at least four hours apart and defers overnight delivery from 9 PM to 8 AM.

An idle Assistant home screen checks on entry and about every 15 minutes thereafter. Forecast checks normally run every four hours. Tap Check now to refresh. Model decisions may be wrong or incomplete. Check original forecasts and messages for anything critical.

iOS delivers scheduled local notifications. Opportunistic background refresh can withdraw obsolete alerts. Metal inference runs in the foreground. Mail credentials remain unavailable while locked. Newly arrived messages wait for a foreground check.

## Maps, contacts and shortcuts

Try “Walk to Central Park”, “Find nearby coffee shops”, “Call Alex” or “Run shortcut Morning Briefing”. Review places and travel mode before opening Apple Maps. Search and select a contact in the system picker, then choose to call or draft an email. Verify the name of an existing shortcut before confirming. It may run immediately. Apxel attaches no clipboard or conversation input.

## Choose an assistant model

Install [BotPsy-0.8B](https://huggingface.co/qvac/BotPsy-0.8B) under **Deploy → Chat**. Tap the model name above the Assistant input to choose a planner independently of Chat. Automatic mode prefers an installed BotPsy. Under low power or serious thermal pressure it uses an installed Qwen3 0.6B or falls back to Quick mode.

The local ApxInf extension loads the text network from the original Qwen3.5 checkpoint and quantizes linear weights to four bits at load time. The combined text limit is 8,192 tokens. The assistant reuses one system and tool prefix in memory. BotPsy selects ledger queries and time slots directly with a 64-token limit. General planning allows 384 to 768 tokens for reasoning and arguments. The app validates a single proposed call. Review events, reminders and outgoing mail before confirming.

In **Auto expenses · Reports**, tap **Enable screenshot tracking** once and grant Photos access. Vision reads payment screenshots first. When Omni is installed and power and temperature allow, the foreground app can check an uncertain amount using a crop of the payment area. An Omni answer alone cannot add an expense. Refunds, failed payments and ambiguous amounts stay out of automatic totals.

## Hold to talk

Install Whisper or Omni in Deploy. Hold the center button at the bottom of Assistant, speak when it says **Release to send**, then release to transcribe locally and submit. Slide up and release to cancel. After granting microphone permission the first time, hold again. Recordings are limited to 30 seconds. Use the keyboard button for text entry. Saving reminders and sending emails still require confirmation.

If a transcript looks repetitive or the model reports a cutoff, review the text before sending. For clips up to 10 seconds, Whisper can try once more on device. It skips this extra pass in Low Power Mode, under serious thermal pressure or when available memory is low. If a new reading appears, tap **Use first transcript** before editing to restore the original text.

## Connect 163 Mail

Open **Assistant → 163 Inbox** and enter your personal @163.com address and a client authorization code. The phone connects directly to NetEase over TLS to read up to 20 recent message headers and flags. Search sender or subject, or ask “Summarize today’s unread emails.” The list summary uses titles only. Open a message to analyze a text excerpt on device. Sending still requires confirmation in Apple Mail. [Setup, privacy and disconnect instructions](docs/install-iphone.md#connect-163-mail)

**Turn mail into reminders.** Try “Find tasks in today’s email and free time tomorrow afternoon.” Review the excerpts selected on device, tap a subject to check the source, edit the titles and choose a shared time. Confirm to save the batch to Reminders. Your calendar stays unchanged.

<img src="docs/mail-follow-up-en.png" width="260" alt="Review two tasks from email and choose a free slot tomorrow afternoon">

This iOS Simulator example uses synthetic mail and a simulated calendar. It replays the selections made by MiniCPM5-2B on a Mac.

## Try an email draft

Ask “Email demo@example.org saying I would like some fish.” Review the recipient, subject and message. Use your own sending account to confirm in Apple Mail.

## Ask the assistant about spending

With Photos access, Apxel checks new payment screenshots locally when the app becomes active or iOS grants background refresh time. Monthly charts include confirmed CNY expenses only. Allow notifications to open last month’s report from a reminder scheduled for 9 AM local time on the first of each month.

Ask “How much did I spend on coffee this month?” or “Where did I spend the most over the last three months?” In Agent mode a local model selects a read-only tool. The ledger calculates amounts in cents. Coffee matches merchant names, so a café purchase may include food. Reports flag unusually large payments and possible recurring charges. These are patterns in the recorded payments, not proof of a subscription.

## Try Omni

1. On a physical iPhone, choose **Deploy → Omni → Download model**. The three files total 1.41 GB. ModelScope is the default. You can switch to Hugging Face before downloading or after pausing.
2. Tap **Open Omni → Explore the Apxel logo**, then send the suggested question. This example uses the bundled icon, so you can try it without opening your photo library.
3. Choose a photo and record or import up to 30 seconds of audio. Try asking *Which part of the photo does the speaker describe?* Reuse the attachments for a new question, or tap **Follow up** to carry over up to six recent exchanges. The app indicates when older pairs no longer fit. Expand **Included messages** to review them. Changing attachments resets this history.
4. Open **Camera** and choose **Use frame** to attach a still. **Describe live** samples the scene and skips similar frames. Enable **Compare successive frames** before starting to compare the last described frame with the current one. No video is saved. Video files and continuous motion tracking are unsupported.
5. Tap the speaker for the full answer with iOS speech synthesis. **Omni voice preview** uses the existing model to synthesize up to 80 characters or six seconds from the start of an English or Chinese answer. This experimental preview may change words. Qwen3-TTS remains available in the separate Speech tab.
6. Tap the waveform at the top left, choose English or Chinese and tap **Start voice chat**. Pause for about a second. By default, the mic reopens after the short spoken reply. Tap **Interrupt and speak** to return to listening or **End** to stop. Eight seconds without detected speech or serious thermal pressure ends the loop.

**Interrupt by speaking** · Enable this option before starting voice chat to keep the microphone on during replies. The app uses system echo cancellation, stops playback when it detects sustained speech and keeps the start of your question. This requires an audio route with voice processing. If background noise or residual echo triggers false interruptions, turn the option off and use the manual button.

Voice chat keeps up to six text exchanges in its own session. It transcribes each question, generates a short answer and streams speech in chunks. Each recording lasts up to 30 seconds and each spoken reply up to six seconds. The app removes temporary recordings after conversion.

**Photos and audio** · Omni handles one image, mono audio and text together and returns up to 192 text tokens. Choose a canvas before attaching an image. Detailed (384 px, 144 visual tokens) is the default for small text and fine details. Fast (256 px, 64 tokens) and Compact (192 px, 36 tokens) work best for colors and broad scene descriptions. Live descriptions use Fast. Use a physical iPhone for inference and the simulator for import and UI checks.

**8-bit media cache** · This optional setting in the top-right Omni menu compresses the read-only KV snapshot used for follow-ups when the media prefix reaches 256 positions. With scales and biases, groups of 64 values take about 53% of the original BF16 storage. Active decoding and convolution history retain their original precision. Quantization can change follow-up answers, so this option is off by default.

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

Start with the [step-by-step installation guide](docs/install-iphone.md) for pairing, signing, setup, Mail and troubleshooting. Run the commands below from the root of the public checkout.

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

The iOS build stages a copy of the Rust crates under .build/cargo/apxel-source and applies engine/whisper/attention.patch there. The ApxInf checkout stays intact. Building the original engine/apxrun manifest directly uses reference attention.

Use scripts/build.sh ios after edits. It rebuilds the bridge, links the app, copies mlx.metallib beside the executable, signs with the app’s own entitlements and verifies the signature. Opening the Xcode project alone skips these steps. If signing fails, check the team, bundle ID and profile in Xcode. No provisioning profile, distribution certificate or prebuilt app is included.

## Pick a model

Open **Deploy**, choose a task and select a model. Tap **Download model**. The default source is **ModelScope**. You can select **Hugging Face** under **Download source**. The app remembers your choice. Review the linked model card and terms, then confirm. Cellular downloads are off by default. Keep the app in the foreground. Pause saves the partial file, and Resume requests the missing bytes even after restarting the app. If the server ignores Range, that file starts over. A failed digest discards the staged set. You can remove a partial download or delete an installed model in Deploy.

| Task | Model and upstream terms | Download |
| --- | --- | ---: |
| **Omni** | [LFM3 Omni 2B Q4_K_M](https://modelscope.cn/models/LiquidAI/LFM3-Omni-2B-GGUF) · [tokenizer](https://modelscope.cn/models/LiquidAI/LFM3-Omni-2B-MLX-4bit) | **1.41 GB** |
| Chat | [Qwen3 0.6B](https://huggingface.co/Qwen/Qwen3-0.6B) · recommended first run | 1.52 GB |
| Agent, chat | [BotPsy 0.8B](https://huggingface.co/qvac/BotPsy-0.8B) · Q4 | 1.73 GB |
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

Swift prepares the photo and 16 kHz audio locally. [OmniSession](app/Apxel/OmniSession.swift) sends them to the [Rust bridge](engine/apxrun/src/omni) on the same engine thread used for chat. The bridge reads GGUF through [ApxInf Metal](https://github.com/qhy991/apxinf-metal), maps quantized matrices and uses its Q4_K and Q6_K kernels with [MLX](https://github.com/ml-explore/mlx). It maps the projector on demand for media or speech.

The pinned engine already includes the causal depthwise convolution and half-split RoPE shader bodies shared with [MetalInfer](https://github.com/qhy991/metalinfer). No extra checkout is required. The [fused QK kernel](engine/apxrun/src/omni/fused.rs) combines RMS normalization and rotation for 16 query and 4 key heads. Its tests compare BF16 output with the original ApxInf operations.

Omni warms the text weights on open and can prepare one selected photo while you type. Each request checks the attachment bytes before using the media prefix. The history budget of 1,280 tokens includes the current question and template. Sliding attention keeps only the final 255 prefill positions during decode. Global attention keeps the complete KV cache. For single-token decoding, a Metal kernel uses ApxInf Q4_K dot products to fuse gate and up projections with SwiGLU. The vision encoder also fuses the SwiGLU activation steps. A single Metal dispatch computes Q, K, V and the per-head attention gate for each decode step while preserving their Q4_K or Q6_K formats.

Chat, Omni, transcription, speech synthesis and classification share one ApxInf engine thread. Switching models trims unused MLX allocations. Eligible GGUF weights use background read-ahead. Each model keeps separate session state and KV data.

When the growing WAV is readable, the app computes spectra, convolutional downsampling, causal audio encoding and projection for each complete block of 512 frames. It checks the final PCM prefix before reuse and recomputes on mismatch. Files and growing recordings use the same block sizes and final padding to keep matrix shapes independent of recording progress. Low Power Mode and elevated thermal pressure disable speculative work. Dismissing Omni or backgrounding the app releases the model and attachment cache.

The [native voice path](engine/apxrun/src/omni/voice.rs) follows [LiquidAI’s TTS prompt format](https://huggingface.co/LiquidAI/LFM3-Omni-2B). It generates 12 codebooks and decodes 24 kHz mono audio with the waveform decoder in the projector. Speech streams in batches of eight frames. The decoder retains convolution history, local attention and the overlap between inverse transform windows. Previews stay in memory and need no extra weights.

## Development

- [ModelManifest.swift](app/ApxelKit/Sources/ApxelKit/ModelManifest.swift) and [OnlineCatalog.swift](app/ApxelKit/Sources/ApxelKit/OnlineCatalog.swift) define supported files, pinned revisions and digests. A new architecture also needs engine support.
- [ModelStore.swift](app/ApxelKit/Sources/ApxelKit/ModelStore.swift) handles verification and placement. [HostedDownload.swift](app/ApxelKit/Sources/ApxelKit/HostedDownload.swift) streams downloads to disk.
- [apxrun.h](engine/apxrun/include/apxrun.h) defines the C boundary. Keep Metal work on the engine thread.
- Run the offline suite with `swift test --package-path app/ApxelKit`. Run `APXEL_LIVE_DOWNLOAD=1 swift test --package-path app/ApxelKit --filter CatalogTests` to test ModelScope resume and switching from Hugging Face with Qwen files (about 11 MB).
- For a signed device with Qwen3 installed, launch with `--model qwen3-0.6b --tab Chat --smoke-chat` for a short fixed prompt. A launch with `--model qwen3-0.6b --download` starts that catalog download with cellular disabled.
- For a Debug build with Omni installed, launch with `--model lfm3-omni-2b-q4-k-m --omni --smoke-omni` to ask about the icon. Add `--smoke-omni-audio` to include your own short `Documents/omni-sample.wav`. Use `--smoke-omni-followup` to recall a project name from the first question. These switches do not activate the microphone.
- Append `--bench-omni` to run 11 requests in one session. The benchmark disables preloading. The first request loads the model. The next 10 reuse the media prefix and independently compute the question and answer tokens. The app writes timing data to `Library/Caches/omni-benchmark.json` in its container. Time to first token includes queueing and model loading and excludes image resizing and audio resampling. Divide the tokens after the first by the remaining time for decode throughput. The process footprint is sampled roughly every 50 ms and may miss short peaks.

### Release checks on iPhone

With signing configured, run `CONFIGURATION=Release OMNI_BENCH=1 ./scripts/build.sh ios` and install the product in `Release-iphoneos`. Start with the Omni smoke arguments above. Omit `OMNI_BENCH` for an ordinary Release build without the automated checks.

| Extra arguments | What they exercise |
| --- | --- |
| `--bench-omni --bench-new-photos` | Change a corner pixel on each request to force encoding. Add `--bench-fast` for 256 px or `--bench-compact` for 192 px |
| `--bench-omni --bench-stage` | Prepare each new photo ahead of time. Add `preparationSeconds` to `firstSeconds` for the combined time |
| `--bench-omni --bench-sustained` | Up to 100 requests, stopping at serious thermal pressure |
| `--smoke-omni-audio --smoke-stream` | Feed growing prefixes of an existing WAV. Use a clip of at least six seconds |
| `--smoke-dialog --smoke-interrupt` | Feed synthetic speech into the interruption detector before transcription, answer generation and speech round-trip. Add `--zh-voice` for Chinese. Leaves the mic and speaker off |
| `--bench-omni --bench-endurance` | Up to 72 requests. Records thermal state, elapsed time, process footprint, battery level and power connection. Keeps the screen awake during the run. Battery readings alone cannot measure inference power |
| `--bench-omni --bench-paced` | Up to 40 requests with delays based on heat and Low Power Mode. After 20 seconds at fair, pauses grow gradually. Serious heat stops the run. Manual requests have no delay |
| `--smoke-frames` | Describe red and blue frames in order without using the camera |
| `--smoke-dialog` | Synthesize and transcribe a question, answer, synthesize and transcribe the reply. Add `--zh-voice` for Chinese. No mic or playback |
| `--smoke-voice` | Synthesize and transcribe a short sentence without playback. Add `--zh-voice` for Chinese |

Contributions are welcome. Include a reproducible case, the model ID, the OS and hardware family and relevant test results. Remove personal identifiers, prompts, recordings and signing data.
