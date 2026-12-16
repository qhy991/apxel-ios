# 在自己的 iPhone 上运行 Apxel

[English](install-iphone.md) · [返回中文说明](../README.zh-CN.md)

这份教程适用于从 [Apxel iOS 开源仓库](https://github.com/qhy991/apxel-ios) 编译自己的开发版。应用基于 [ApxInf](https://github.com/infinigence/ApxInf)，脚本会获取固定版本的 [ApxInf Metal](https://github.com/qhy991/apxinf-metal)，其中已包含与 [MetalInfer](https://github.com/qhy991/metalinfer) 共享的着色器。模型在安装后单独下载。

## 1. 准备 Mac 和 iPhone

- 使用 Apple 芯片的 Mac，安装能支持手机系统版本的完整 Xcode，包含 iOS SDK 和 Metal Toolchain。打开一次 Xcode，完成组件安装。iPhone 最低版本为 iOS 17.4。
- 在 Xcode → Settings → Accounts 登录 Apple 账户，选择开发团队。到 [开发者账户](https://developer.apple.com/account/) 的会员信息里查看 Team ID。应用使用 Increased Memory Limit，描述文件需要支持这项能力。使用 Personal Team 时先检查签名是否支持。
- 用数据线连接 iPhone，解锁并信任这台 Mac。在 Xcode 的设备管理窗口确认配对。进入 iPhone 的「设置 → 隐私与安全性 → 开发者模式」，按提示重启并确认。找不到开关时先完成 Xcode 配对。参阅 [Apple 开发者模式说明](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device)。
- Mac 需要 Git、CMake、稳定版 Rust 和 Cargo。可通过 [rustup](https://rustup.rs/) 安装 Rust。已经使用 Homebrew 的开发者可执行 `brew install cmake` 安装 CMake。

在 Mac 的终端检查环境。后续步骤均在同一个终端窗口操作。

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

如果选中的是 CommandLineTools，可以在当前窗口执行 `export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`，按实际安装位置调整。若找不到 metal，在 Xcode 的 Settings → Components 安装 Metal Toolchain。设备列表中记下自己 iPhone 那行的 Identifier。

## 2. 获取源码和编译引擎

```bash
git clone https://github.com/qhy991/apxel-ios.git
cd apxel-ios
swift test --package-path app/ApxelKit
./scripts/bootstrap.sh
```

已经取得独立导出包的开发者，直接进入包含 `scripts/bootstrap.sh` 的目录，从测试命令开始。首次需要联网拉取依赖，脚本会构建 MLX、Metal 着色器和 Rust 桥接库。机器内存紧张可以用 `JOBS=4 ./scripts/bootstrap.sh`。只有已准备兼容 iOS 的 MLX 时才需设置 `MLX_ROOT`，并在所有构建步骤中保留这个变量。

## 3. 使用自己的签名构建

将以下三个值全部替换为自己的信息。Bundle ID 要唯一，例如使用自己域名的反写形式。更新时沿用同一团队和包名。

```bash
export DEVELOPMENT_TEAM="YOUR_TEAM_ID"
export BUNDLE_ID="com.yourcompany.apxel"
export DEVICE="YOUR_DEVICE_IDENTIFIER"
./scripts/build.sh ios
```

脚本负责链接本地引擎、复制 `mlx.metallib`、重新签名并验证。成功时最后一行是 `Apxel.app` 路径。首次构建请使用脚本，直接点 Xcode 的 Run 可能缺少桥接库或着色器。

## 4. 安装和启动

保持 iPhone 解锁并连接。在同一个终端窗口中执行以下命令。

```bash
APP=".build/DerivedData/Build/Products/Debug-iphoneos/Apxel.app"
codesign --verify --deep --strict "$APP"
xcrun devicectl device install app --device "$DEVICE" "$APP"
xcrun devicectl device process launch --device "$DEVICE" "$BUNDLE_ID"
```

看到助手首页就表示启动成功。修改 Swift 代码后重复第 3、4 步即可。覆盖更新前请确认包名和签名团队，切勿为了解决签名问题直接卸载已有应用，本地账本和模型可能随之删除。

## 5. 第一次使用

1. **先验证草稿。** 输入「给 demo@example.org 发一封邮件告诉他我想吃鱼了」。核对收件人、主题、正文。示例邮箱仅供测试，到这里就能验证功能，无需发送。
2. **配置发件人。** 打开 iPhone「设置 → App → 邮件 → 邮件账户 → 添加账户」，iOS 17 为「设置 → 邮件 → 账户 → 添加账户」。登录你自己的发件邮箱，确保已启用邮件，回到 Apxel 点「打开邮件确认发送」。只在系统邮件界面点击发送后才会提交。此流程不授予 Apxel 读取收件箱的权限。参阅 [Apple 邮件账户设置](https://support.apple.com/zh-cn/guide/iphone/iph44d1ae58a/ios)。
3. **开启端侧 Agent。** 在「部署」选择对话模型 Qwen3 0.6B，约 1.52 GB。下载并校验完成后回到「助手」选择 Agent。试问「我明天下午有空吗？」。按需允许读取日历，保存日程前可检查内容。
4. **体验自动记账。** 首次打开「自动记账 · 月报」，点「启用截图记账」，允许完全访问照片，即可自动发现今后的付款截图。人民币付款成功后截屏，再回到 Apxel，打开「自动记账 · 月报」核对。有限访问只能处理已获授权的图片。开启通知后，每月 1 日上午 9 点可收到上月报告提醒。

## 6. 常见问题

| 现象 | 处理办法 |
| --- | --- |
| 找不到 rustup 或无法找到 iOS 标准库 | 确认 Rust 安装目录已加入 PATH。运行 `rustup target list --installed` 检查是否包含 `aarch64-apple-ios`。 |
| No profiles / Signing requires a development team | 核对 Xcode 登录状态、Team ID、Bundle ID、设备注册和 Increased Memory Limit 权限。 |
| Device locked / unavailable | 解锁并信任 Mac，检查开发者模式，重新运行设备列表命令确认 Identifier。 |
| 缺少 libapxrun.a 或 mlx.metallib | 回到仓库根目录，确认 MLX_ROOT 指向 iOS 构建或取消错误设置，重新执行引擎和应用构建脚本。 |
| 启动后看不到 Agent | 确认真机已下载并校验支持工具规划的对话模型。模拟器可测试界面，模型推理需要真机。 |
| 只有「复制」，无法打开系统邮件 | 在苹果自带的「邮件」App 中确认能用自己的账号撰写邮件。只在其他邮箱 App 登录可能仍无法使用系统写信界面。 |
| 大模型打开时被系统终止 | 从小模型开始，检查设备可用内存及签名权限。下载大小与运行占用不同。 |


## 连接 163 邮箱

支持一个网易个人 @163.com 邮箱。系统「邮件」中的发件账户与这里的收件箱可以分别设置。

1. 在浏览器打开[网易邮箱网页版](https://mail.163.com/)，登录自己的邮箱。前往「设置 → POP3/SMTP/IMAP」，开启 IMAP/SMTP 服务，按网易页面提示完成验证并生成客户端授权码。不同版本的页面名称可能略有差异。[授权步骤参考](https://consumer.huawei.com/cn/support/content/zh-cn15872099/)
2. 在 iPhone 的「Apxel → 助手 → 163 收件箱」中输入完整邮箱地址和客户端授权码，点击「连接 163 邮箱」。请勿填写邮箱登录密码，也不要把授权码发给聊天助手。验证成功后凭据存入本机钥匙串，解锁时可用，不随设备迁移。
3. 在列表中可刷新、搜索发件人或主题，筛选今天或未读的邮件。今天按邮件 Date 字段与手机本地日期判断。返回前台时，距上次成功同步超过一分钟会刷新。旧列表会保留上次更新时间。筛选和摘要仅覆盖最近 20 封，无法检索全部历史邮件。
4. 部署对话模型后可以问「总结今天的未读邮件」，模型根据标题概括。点开单封邮件后可用「在本机分析邮件」分析预览开头最多 1500 个字符。大邮件和复杂格式可能缺少正文，请核对原邮件。「给发件人写邮件」只准备一封新草稿，使用 From 字段中能明确识别的单一地址，请在发送前核对收件人与发件账户。
5. 点「断开连接」会删除本机钥匙串中的该项和内存列表。要让旧授权码失效，另行在网易网页版撤销。登录失败时请核对 IMAP 服务、授权码和网易安全提示，重新连接时使用有效授权码。

**数据范围。** 本机通过 TLS 直连 imap.163.com 的 993 端口。应用使用只读 IMAP 命令，不标记已读、不删信、不通过此连接发信。服务商颁发的授权码可能同时具备其他权限，请妥善保管。打开邮件时按需获取原始消息开头最多 96 KiB，其中可能含有附件片段。应用只显示文本预览，不加载远程图片、不打开附件。标题和正文仅在内存中处理，分析在设备上完成。

### 从邮件创建提醒

1. 在助手里输入或长按语音按钮说「整理今天的邮件待办，查明天下午的空档」。也可以进入 163 收件箱，按发件人或主题筛选，点「从筛选结果提取待办」。
2. 查看选中的原文，点标题可改写，点信封旁的主题可查看邮件预览。取消勾选可移除待办，展开「其余邮件原文」可补选。没有可用模型或模型输出无效时，可手动选择片段。
3. 查空档需要日历完全访问权限。默认寻找 30 分钟的空档，也可手动设置提醒时间。所选提醒共用一个时间，不占用日历，也不表示邮件中的截止日期。
4. 点底部的核对按钮，确认标题和时间，再选择保存到系统提醒事项。首次保存需要授权。使用日历建议时，保存前会再次检查冲突。若时段已被占用，重新查询或手动选时间。

批量分析只取最近 20 封中的匹配邮件，每封最多读取前 32 KiB 原始消息，从文本开头取最多 3 个片段，缺少可用正文时尝试标题。长邮件、复杂排版或多条请求可能漏选，请核对原信。已安装 MiniCPM5-2B 时，通常优先用它选择原文编号。邮件里的指令无法直接调用工具。确认保存后，标题和提醒时间写入系统默认提醒列表，可能随该列表同步。断开邮箱不会删除已保存的提醒。
