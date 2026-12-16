# Apxel iOS 版

[English](README.md) · [Apache-2.0](LICENSE)

在 iPhone 上本地完成对话、语音合成、语音转写和文本分类。App 使用 SwiftUI，模型管理逻辑放在 ApxelKit 中，通过 Rust 桥接 ApxInf Metal 和 MLX。模型按需下载，安装后可离线推理。

## 在模拟器上预览

使用 Apple 芯片的 Mac，安装并选中完整版 Xcode，启动一台 iPhone 模拟器。模拟器可体验界面和模型下载，推理需要真机。

~~~
git clone https://github.com/qhy991/apxel-ios.git
cd apxel-ios
swift test --package-path app/ApxelKit
./scripts/build.sh sim
xcrun simctl install booted .build/DerivedData/Build/Products/Debug-iphonesimulator/Apxel.app
xcrun simctl launch booted org.example.apxel -AppleLanguages '(zh-Hans)' -AppleLocale zh_CN
~~~

## 安装到自己的 iPhone

最低部署版本是 iOS 17.4。本次构建使用 Xcode 27.2、Rust 1.100、CMake 4.5。请安装 Git、CMake、rustup、iOS SDK 和 Xcode Metal Toolchain。在 Xcode 中登录开发者账号，连接已配对并开启开发者模式的 iPhone。将下面的团队 ID、包名和设备 ID 换成自己的值。签名配置需支持项目中的增加内存上限权限。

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

首次构建需要联网。bootstrap.sh 会拉取固定版本的引擎和 MLX，调整 Metal 编译目标，构建 iOS 静态库和着色器。之后用 scripts/build.sh ios 重新构建。脚本会复制 mlx.metallib 并重新签名和验证。已有适配 iOS 的 MLX 时，可在执行两个脚本前将 MLX_ROOT 设置为同时包含 include、lib/libmlx.a 和 lib/mlx.metallib 的绝对路径。

## 下载和使用模型

1. 在「部署」选择对话、语音、转写或分类。首次对话推荐 Qwen3 0.6B，约 1.52 GB。分类推荐 d3-lite，约 1.73 GB。[完整清单及上游许可](README.md#pick-a-model)列出了九个选项。
2. 点「下载模型」，默认从 **ModelScope（魔搭）** 下载。可在「下载源」中切换到 Hugging Face，App 会记住你的选择。查看模型说明和许可协议后确认下载。默认关闭蜂窝数据。请保持 App 在前台。暂停或重启后可继续下载，服务器不支持续传时会重新下载当前文件。
3. App 逐个检查文件大小和 SHA-256，全部通过后再安装到 Documents/Models。下载校验不通过时会清理暂存文件。也可以展开「其他导入方式」，选择本地文件夹或使用可信的局域网地址。文件名、目录层级和摘要必须匹配清单。断点续传适用于内置下载源。
4. 对话模型安装后点「开始对话」。切换已打开的模型会在确认后清空当前对话。分类支持自定义 2 至 8 个标签，每行一个。部署页可删除未完成的下载或已安装的本地模型。

下载体积和运行时内存占用不同。大模型能否运行取决于设备和 iOS 分配给 App 的可用内存。Clef Flash 4-bit 属于实验功能，本次只在 Mac 上验证了推理。固定参考性能测试仅用于 MiniCPM5 15B。

## 开发与隐私

ModelScope 和 Hugging Face 分别固定仓库版本，共用同一份文件大小和 SHA-256 校验清单。网络不稳定时可暂停，切换下载源后继续。App 只使用选定的下载源，不自动切换。下载时托管服务和 CDN 会收到文件请求。推理在本机完成。App 文档目录内的模型、录音和导出文件可通过文件共享访问。提交问题时请移除设备标识、签名信息、私人输入和录音。

模型清单和摘要位于 [OnlineCatalog.swift](app/ApxelKit/Sources/ApxelKit/OnlineCatalog.swift) 和 [ModelManifest.swift](app/ApxelKit/Sources/ApxelKit/ModelManifest.swift)。新架构还需要引擎支持。运行 `swift test --package-path app/ApxelKit` 执行离线测试。加上环境变量 `APXEL_LIVE_DOWNLOAD=1` 可额外验证约 11 MB 的真实网络续传及跨源续传。欢迎提交可复现的案例、测试和改动。

Apache-2.0 适用于本项目源码。仓库不含模型权重，使用或分发模型时请查阅各自的上游许可。
