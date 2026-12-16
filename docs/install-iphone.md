# Run Apxel on your own iPhone

[简体中文](install-iphone.zh-CN.md) · [Back to the project](../README.md)

Use the [public iOS repository](https://github.com/qhy991/apxel-ios) to build a development copy. Apxel is based on [ApxInf](https://github.com/infinigence/ApxInf). The pinned [ApxInf Metal](https://github.com/qhy991/apxinf-metal) build includes the shaders shared with [MetalInfer](https://github.com/qhy991/metalinfer). You can download models separately after installation.

## 1. Prepare your Mac and phone

Use an Apple silicon Mac and an iPhone running iOS 17.4 or later. Install a full version of Xcode compatible with your phone, including the iOS SDK and Metal Toolchain. Launch Xcode once to finish installing components.

Sign in under Xcode → Settings → Accounts. Find your Team ID under membership details in your [developer account](https://developer.apple.com/account/). Your signing profile must support Increased Memory Limit. Check capability availability if using a Personal Team.

Connect your unlocked iPhone, trust the Mac, and pair it in Xcode. Under Settings → Privacy & Security, enable Developer Mode, restart and confirm when prompted. Pair first if that setting is missing. See [Apple’s Developer Mode instructions](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device).

Install Git, CMake, stable Rust and Cargo. Use [rustup](https://rustup.rs/) for the Rust toolchain. If you already use Homebrew, you can install CMake with `brew install cmake`. Run the steps below in the same terminal.

```bash
xcode-select -p
xcodebuild -version
xcrun --sdk iphoneos --show-sdk-path
xcrun --sdk iphoneos metal --version
git --version
cmake --version
export PATH="$HOME/.cargo/bin:$PATH"
rustup target add aarch64-apple-ios
rustc --version
cargo --version
xcrun devicectl list devices
```

If the selected path points to CommandLineTools, set `export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer` for this shell, adjusting the path to your installation. If Metal is missing, install the Metal Toolchain in Xcode settings under Components. Copy your iPhone’s Identifier from the device list.

## 2. Build the engine

```bash
git clone https://github.com/qhy991/apxel-ios.git
cd apxel-ios
swift test --package-path app/ApxelKit
./scripts/bootstrap.sh
```

If you already have an exported source tree, start at the test command from the directory containing `scripts/bootstrap.sh`. The first run fetches dependencies and builds MLX, Metal shaders and the Rust bridge. Try `JOBS=4 ./scripts/bootstrap.sh` to reduce parallel work. Leave MLX_ROOT unset unless you have a compatible iOS build. If using one, keep that variable set throughout.

## 3. Build with your signing identity

Replace all three values below. Choose your own unique reverse-domain bundle ID. Keep the same team and bundle ID when updating.

```bash
export DEVELOPMENT_TEAM="YOUR_TEAM_ID"
export BUNDLE_ID="com.yourcompany.apxel"
export DEVICE="YOUR_DEVICE_IDENTIFIER"
./scripts/build.sh ios
```

The script links the engine, copies `mlx.metallib`, re-signs the app and verifies its signature. It prints the app path on success. Running directly from Xcode can skip essential library and shader setup.

## 4. Install and launch

Keep your phone unlocked and connected.

```bash
APP=".build/DerivedData/Build/Products/Debug-iphoneos/Apxel.app"
codesign --verify --deep --strict "$APP"
xcrun devicectl device install app --device "$DEVICE" "$APP"
xcrun devicectl device process launch --device "$DEVICE" "$BUNDLE_ID"
```

The Assistant home screen should appear. Repeat steps 3 and 4 after editing Swift code. Deleting the app may remove your local ledger and downloaded models.

## 5. Check the app

1. Ask “Email demo@example.org saying I would like some fish.” Check the editable address, subject and message. Stop at the preview for this test.
2. To send from your account, open Settings → Apps → Mail → Mail Accounts → Add Account. On iOS 17 use Settings → Mail → Accounts. Sign in with your own sending address, enable Mail and return to Apxel. Select **Review in Mail** and check all fields before sending. This does not grant Apxel access to the inbox. See [Apple’s account setup guide](https://support.apple.com/guide/iphone/iph44d1ae58a/ios).
3. In Deploy, install Qwen3 0.6B for chat (about 1.52 GB). After verification, select Agent in Assistant and ask about tomorrow’s availability. Grant calendar access if you want to check events.
4. Open **Auto expenses · Reports → Enable screenshot tracking** and allow full Photos access once to discover new payment screenshots. Screenshot a successful CNY purchase, return to Apxel and open **Auto expenses · Reports**. Limited access covers selected images only. Allow notifications for a monthly reminder on the first at 9 AM local time.

## Troubleshooting

| Symptom | What to check |
| --- | --- |
| Missing iOS Rust standard library | Run `rustup target list --installed` and check for `aarch64-apple-ios`. |
| Missing provisioning profile | Check the Xcode account, Team ID, bundle ID, device registration and Increased Memory Limit support. |
| Locked or unavailable device | Unlock, trust, check Developer Mode and confirm the Identifier again. |
| Missing bridge or Metal shaders | Check MLX_ROOT and repeat both build scripts from the repository root. |
| Agent unavailable | Install a supported chat model on the phone. The simulator is for UI checks. |
| Only Copy is available | Check that Apple Mail can compose from your account. An account in another app alone may not enable the system composer. |
| Large model exits on launch | Start with a smaller model and check available memory and signing capabilities. |


## Connect 163 Mail

Apxel supports one personal @163.com inbox. Configure sending in Apple Mail separately.

1. Sign in to [NetEase webmail](https://mail.163.com/). Under Settings → POP3/SMTP/IMAP enable IMAP/SMTP, verify your identity and create a client authorization code. See the [illustrated instructions in Chinese](https://consumer.huawei.com/cn/support/content/zh-cn15872099/).
2. Open **Apxel → Assistant → 163 Inbox**. Enter your full email address and the client code. Never enter your mailbox password or paste the code into chat. After verification the credentials are stored in this device’s Keychain, available only while unlocked.
3. Filter the latest 20 messages by sender, subject, unread status or today. Today uses the message Date header and local calendar. Returning to the foreground refreshes a list older than a minute. Check the last successful refresh time if a request fails.
4. Install a local chat model to ask “Summarize today’s unread emails.” This summarizes subjects in the filtered list. Open an individual message to analyze up to 1,500 characters of the text preview. Review dates and requests in the original. **Draft to sender** starts a new draft using one unambiguous From address where available. Verify the address and sending account before confirming in Mail.
5. Disconnect to clear the local Keychain entry and in-memory list. Revoke the client code separately on the 163 website. If sign-in fails check the service settings, code and account alerts.

**Data access.** The device connects directly to imap.163.com over TLS on port 993. Apxel uses read-only IMAP commands without marking mail read, deleting or sending messages. The provider’s code may grant broader privileges. Opening a preview fetches up to the first 96 KiB of a raw message, which may include attachment fragments. Only text is displayed. The app does not load remote images or open attachments. Message data stays in memory and model inference runs locally.

### Create reminders from mail

1. Type or hold the voice button and say “Find tasks in today’s email and free time tomorrow afternoon.” Alternatively, filter the 163 Inbox by sender or subject and tap **Find tasks in filtered mail**.
2. Tap a title to edit it or the subject beside the envelope to preview the message. Uncheck unwanted items. Expand **Other excerpts** to add missed tasks or select text manually if a model is unavailable or returns invalid output.
3. Checking free time requires full Calendar access. Apxel looks for 30 minutes by default. You can also set the time manually. The selected reminders share a time. This neither reserves a calendar event nor assigns deadlines from the messages.
4. Review the titles and time, then tap **Save to Reminders**. Allow Reminders access on first use. Suggested slots are checked again before saving. If a slot has become busy, check again or pick a time manually.

Batch analysis reads up to the first 32 KiB of each matching raw message among the latest 20. Apxel takes up to three excerpts from the beginning of each text and falls back to the subject when necessary. Long or complex messages may have missing tasks. Check the originals. Apxel normally prefers MiniCPM5-2B when installed to select excerpt numbers. Mail content cannot directly invoke tools. Confirmed titles and times go to the system default reminder list and may sync with it. Disconnecting the inbox leaves saved reminders in place.
