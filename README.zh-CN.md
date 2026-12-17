<p align="center">
  <img src="app/Assets.xcassets/ApxelMark.imageset/Apxel.png" width="108" alt="Apxel">
</p>
<h1 align="center">Apxel</h1>
<p align="center"><strong>用 iPhone 上的本地模型安排日程、起草邮件、记录支出。</strong></p>
<p align="center"><a href="README.md">English</a> · <a href="docs/install-iphone.zh-CN.md">在自己的 iPhone 上安装</a> · <a href="#模型清单">11 个模型</a> · <a href="LICENSE">Apache-2.0</a></p>

Apxel 是一款基于 **[ApxInf](https://github.com/infinigence/ApxInf)** 构建的 iPhone 个人助手。iOS 版使用 [ApxInf Metal](https://github.com/qhy991/apxinf-metal) 在设备上运行模型。引擎已集成与 **[MetalInfer](https://github.com/qhy991/metalinfer)** 共用的因果深度卷积和半维配对 RoPE 着色器，构建时无需单独下载 MetalInfer。

<p align="center">
  <img src="docs/assistant-zh-Hans.png" width="238" alt="Apxel · 助手">
  &nbsp;&nbsp;
  <img src="docs/omni-zh-Hans.png" width="238" alt="Apxel · Omni">
  &nbsp;&nbsp;
  <img src="docs/talk-zh-Hans.png" width="238" alt="Apxel · 语音对话">
</p>

Apxel 是一款用 SwiftUI 开发的本地推理应用，支持 iOS 17.4 及以上版本。按需下载模型后，可以离线进行多模态问答、对话、语音合成、转写和文本分类。上图来自模拟器。

[查看模型选择、长回复、转写和分类实测](docs/inference.zh-CN.md) · [ANE 实验与 iPhone 耗电测量指南](docs/ane.zh-CN.md)

## 天气

在助手首页点「天气预报」，或试试「明天上海会下雨吗」「北京未来七天天气」「打开天气」。后者会尝试通过 `weather://` 打开系统天气 App。跳转不传入城市或对话内容，系统未提供该入口时仍可使用应用内预报。

应用内预报使用 [Open-Meteo](https://open-meteo.com/)，城市搜索使用其 [地理编码服务](https://open-meteo.com/en/docs/geocoding-api)（地名数据来自 [GeoNames](https://www.geonames.org/)）。第一次查询需确认城市或选择当前位置。前者会提交城市名，后者会申请使用期间的定位权限。预报请求仅使用四舍五入到 0.1° 的坐标，不传原始对话、音频和精确位置。服务端可看到网络请求的 IP 地址。拒绝定位仍可按城市查询。城市搜索显示首个匹配，遇到重名请核对地区。

预报按查询地时区展示。最高降水概率为当天逐小时降水概率的最大值。选择自动使用后，助手仅在设备上保存默认城市名或使用当前位置的偏好，后续查询可自动联网。可在天气卡片中清除默认位置。定位仅在查询时使用。天气数据来自在线服务，可能与 Apple 天气不同。免费接口仅供符合[服务条款](https://open-meteo.com/en/terms)的非商业使用。数据采用 [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) 许可，界面以中文或英文展示天气代码并对数值取整。

## 与 Omni 通话和长期记忆

在「部署」中安装 Omni，在「助手」首页点「语音通话」或「视频通话」。首次使用请允许麦克风，视频还需要相机权限。通话期间麦克风持续开启。说完停顿约半秒即可自动发出这一轮问题，Omni 随后在本机识别、生成并朗读短答。回答时可以直接开口打断。点「暂停」停止采集，点红色「结束」退出。切到后台也会停止通话。若音频设备无法启用回声消除，则自动改为轮流说话，回答后再开启麦克风，八秒内没有检测到人声会暂停。

视频根据相机和设备姿态校正方向，默认前置镜头，点「翻转镜头」可让助手看眼前的物品。每轮在你说完时取一帧给模型，没有连续视频推理或视频存档。语音识别和合成可能出现误差，短答的语音最多使用前 80 个字符。

1. 在「助手 → 长期记忆」打开「使用长期记忆」。可手动添加，或在助手输入、通话中说「记住我喜欢喝乌龙茶」。
2. 可另行开启「通话时自动学习偏好」。Omni 会对你自己的简短陈述单独分类，尝试区分长期偏好、习惯、称呼和临时需求。低电量模式或设备过热时跳过自动学习。识别和分类可能出错，避免分享敏感信息。
3. 再次通话时可以问「我平时喜欢喝什么茶？」。助手聊天和首页发起的通话会按相关性、重复次数和最近使用顺序选取最多三条记忆。记忆不进入工具选择、邮件处理或主动提醒。
4. 点击记忆可修改，左滑可删除，也可全部清空。关闭记忆会暂停保存和读取，已存内容保留。最多保存 100 条，仅在本机受保护的应用目录中存储，排除系统备份。记忆库不保存完整通话记录、录音或照片，也不会更新模型权重。

## 对话与任务复盘

选择「助手 → 长期记忆 → 使用长期记忆 → 对话与任务复盘」。此选项默认关闭，需已安装 Omni。通话还要单独打开「通话时自动学习偏好」。升级时旧版 JSON 记忆和原有开关自动迁移到本机 SQLite，事务提交后删除旧文件，升级不会自动开启新权限。

- 助手聊天回答完成后，Omni 在设备空闲时判断这一轮是否包含稳定偏好或项目进展。通话使用已有的 Omni 会话，在独立的空白上下文中判断。模型可以跳过、增加、合并、更新或提议更正记忆。自动记录来自用户原话，可能误判。不会用模型编造的文本替换你的原话。
- 「最近复盘」显示按会话归并的摘录和任务结果，每组最多六项，最多保留最近 60 组。使用「新任务」开始一组新对话。工具只提供执行状态。日程和提醒以保存回执为准，助手邮件卡片区分草稿保存和交给系统排队发送，无法确认送达。打开地图卡片不会记录成已到达。
- 确认偏好变化时可保留旧记忆或接受新说法。手动保存的偏好不会被复盘自动改写。左滑删除摘要不会删除独立保存的偏好，删除偏好会一并移除引用。清空全部记忆会同时清除摘要。
- 助手与通话按问题匹配历史摘录和偏好，回答时最多引用三条。不会把记忆直接传给日历写入、邮件发送、快捷指令或天气请求。复盘可能因设备过热、低电量、切换应用或缺少模型而跳过。离开应用会丢弃尚未保存的任务输入，无法保证每次交互都保留记录。

### 按语义查找记忆

启用长期记忆后，试着保存「我不太喜欢在人多的地方工作」，再问「附近有没有适合我办公的咖啡馆？」。即使措辞不同，这条偏好也有机会进入回答上下文。检索结合关键词、向量相似度、提及次数和新近程度，结果可能有误。中文和英文分别检索。默认使用设备可用的 [Apple 句向量](https://developer.apple.com/documentation/naturallanguage/nlembedding/sentenceembedding%28for%3A%29)。系统模型不可用、低电量模式或设备严重发热时，仍可按关键词查找。

SQLite 仅缓存已保存的偏好和已启用复盘中的项目摘录向量，查询向量不入库。首次使用每次查询最多补建 12 条，旧记忆可能需要几次查询才能全部覆盖。修改或删除内容时同步清除旧向量，关闭记忆保留已有数据。清空记忆会同时删除摘要和索引。

**可选的中文 Core ML 模型**。按下方真机教程准备好开发环境、签名变量和依赖后，在仓库根目录执行以下命令。脚本校验 [BAAI/bge-small-zh-v1.5](https://huggingface.co/BAAI/bge-small-zh-v1.5) 的固定版本及词表，生成约 45 MiB 的 FP16 资源。中文使用前 62 个 WordPiece，另留两个特殊标记。Core ML 可在 CPU 和神经网络引擎之间调度。模型随开发版签名安装，应用不会自行下载。每次构建需传入 MEMORY_ENCODER，省略即可恢复系统方案。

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

## 主动提醒

在「助手」右上角点铃铛。两个开关默认关闭，开启时请允许系统通知。需要已安装的 BotPsy。低电量模式、设备温度过高或模型不可用时暂停判断。

- **降温添衣**。输入城市并开启提醒。Open-Meteo 接收城市查询及约 0.1° 的城市坐标，不使用后台定位。模型根据相邻两天的最高温和变化幅度选择提醒或保持安静。设备会核对数据，只安排有实际降温的提醒。可提前安排未来三天的通知，按手机时间早上 8 点送达，上午错过时可在中午前补查。
- **重要未读邮件**。先连接 163 邮箱。助手只将最新 20 封中近 48 小时的未读主题逐条交给本地模型。每次只允许选择关注或忽略，不能操作邮件。通知只显示数量，点开后可以查看筛选结果。设备会缓存邮件编号和判断，合并提醒，间隔至少 4 小时。晚上 9 点到早上 8 点的邮件提醒延后发送。

助手首页空闲时检查，停留时约每 15 分钟再检查一次。预报通常每 4 小时更新。点「立即检查」可主动刷新。模型有误判和漏报的可能，重要事项请以原始预报和收件箱为准。

iOS 负责发送已经排好的本地通知。后台刷新有机会撤回失效的提醒，不会在后台常驻 Metal 模型。锁屏时钥匙串中的邮箱授权码不可读。新邮件需要等下次前台检查，无法保证实时送达。

## 地图、通讯录与快捷指令

可语音或键盘输入「步行去北京南站」「帮我找附近的咖啡店」「给小李打电话」「运行快捷指令 回家模式」。地图卡片允许修改起点、终点和出行方式，确认后交给 Apple 地图。通讯录由系统选择器提供，需自己搜索并选中联系人，再选择拨号或起草邮件。运行已有快捷指令前请核对名称，确认后可能立即执行。Apxel 不会将剪贴板或对话作为输入附加到快捷指令。

## 选择助手模型

在「部署 → 对话」安装 [BotPsy-0.8B](https://huggingface.co/qvac/BotPsy-0.8B)，再点助手输入栏的模型名，在自动选择和指定模型间切换。普通对话的模型可以单独选。自动模式会优先用已安装的 BotPsy，低电量模式或设备过热时改用已安装的 Qwen3 0.6B，否则退回快捷模式。

BotPsy 通过 ApxInf 本地扩展运行 Qwen3.5 文本网络。下载的是原始权重，加载时将线性层量化为 4 位，仅支持文本，输入和输出合计最多 8192 个 token。助手在内存中复用一份系统提示和工具定义的计算结果。BotPsy 直接选择账本查询和候选时段，最多生成 64 个 token。通用规划保留思考，按输入长度分配 384 至 768 个 token。工具名和参数需要通过校验，日程、提醒和发信仍需本人确认。

截图记账优先使用系统 Vision。已安装 Omni 且设备状态允许时，应用在前台用付款区域复核不确定的金额。模型无法单独创建消费记录。退款、失败和有歧义的金额不会自动计入支出。

## 按住说话

在「部署」中安装 Whisper 或 Omni。长按助手底部正中的「按住说话」，看到「松开发送」后说出指令，例如「明天下午三点提醒我取快递」。松开后会在本机转写并自动提交给助手。上滑后松开可取消。首次授权麦克风后请重新按住，单次录音最长 30 秒。右侧键盘按钮可切回文字输入。保存提醒和发送邮件仍需确认。

如果识别结果明显重复，或模型报告转写未完成，助手会把文字留在输入框，等你核对后发送。对于不超过 10 秒的这类录音，Whisper 可以在本机再试一次。低电量模式、发热严重或可用内存不足时跳过重试。出现新结果时，可以在编辑前点「恢复首次识别结果」。

## 连接 163 邮箱

在「助手 → 163 收件箱」输入个人 @163.com 地址和客户端授权码。手机通过加密连接直接向网易读取最近 20 封邮件的标题、发件人、时间和已读状态。可以按发件人或主题搜索，也可以问「总结今天的未读邮件」。摘要基于列表标题，打开单封后可点「在本机分析邮件」查看正文片段的要点。发信仍由系统邮件确认。[授权步骤、隐私范围与断开连接](docs/install-iphone.zh-CN.md#连接-163-邮箱)

**从邮件安排待办**。试试「整理今天的邮件待办，查明天下午的空档」。本机模型从邮件片段中挑出待办。点主题查看来源，改好标题、选好时间，确认后批量写入系统提醒事项。所有提醒共用一个时间，不会创建日历事件。

<img src="docs/mail-follow-up-zh-Hans.png" width="260" alt="核对两条邮件待办并选择明天下午的空档">

示例使用 iOS 模拟器、合成邮件和模拟日历，回放 MiniCPM5-2B 在 Mac 上的实际选择结果。

## 试写一封邮件

在助手中输入「给 demo@example.org 发一封邮件告诉他我想吃鱼了」，检查草稿中的收件人、主题和正文。使用自己的发件账户在系统邮件中确认发送。

## 用助手查账

首次在「自动记账 · 月报」点「启用截图记账」并允许访问照片后，助手会在应用回到前台或 iOS 允许后台刷新时，在本机识别新保存的付款截图。月报展示已入账的人民币支出、每日趋势和分类变化，待确认的记录不计入统计。允许通知后，每月 1 日当地时间 9 点收到提醒，点开即可查看上月报告。

试着问「我这个月喝咖啡花了多少钱？」「过去三个月在哪家店花得最多？」或「列出可能的自动续费」。Agent 模式由端侧模型选择只读工具，账本按分计算。咖啡按商户名匹配，可能包含同一商户出售的食品。异常大额和疑似周期扣款仅供核对，无法确认是否开通了订阅。

## 第一次使用 Omni

1. 在 iPhone 的「部署」页选择 **Omni → 下载模型**。三份文件共 1.41 GB，默认使用魔搭 ModelScope，也可以切换到 Hugging Face。
2. 点击「打开 Omni」，选择「让 Omni 看看 Apxel 的图标」，然后发送预填的问题。示例使用内置图标，无需打开相册。
3. 选择照片，再录制或导入一段最长 30 秒的音频。试着问「录音里说的是照片中的哪个部分？」保留附件可直接发起独立提问。点击「追问」最多带上最近六轮问答，超出上下文预算时会提示已省略早期消息，展开「查看上下文」即可核对。更换附件会清空上下文。
4. 点「相机」后，可用「选取此帧」把静态画面带回问答。点「连续描述」后，应用会定期取样，跳过相近画面。还可在开始前打开「对比前后画面」，比较上次描述的画面与当前画面。应用不保存视频，不支持视频文件或连续动作追踪。
5. 对回答点扬声器可用 iOS 朗读全文。点「Omni 原声试听」可用现有 GGUF 合成开头一小段中英文语音，最多 80 个字符、6 秒，生成内容可能有出入。此功能为实验性，另有独立的 Qwen3-TTS 页面。
6. 点 Omni 左上角的波形图标，选择中文或英语，点「开始语音对话」。说完停顿约一秒会自动发送。默认在模型短答后重新打开麦克风。点「打断并说话」可切回聆听，点「结束」可停止。连续八秒未检测到人声或手机过热时会停止。

**开口打断** · 默认轮流说话。开始前打开「开口打断」，模型朗读时麦克风会保持开启。系统启用回声消除，检测到持续人声后停止播放，保留开头的语音并继续收音。需要支持语音处理的音频设备。嘈杂环境或残余回声可能触发误判，遇到问题可关闭此功能，改用按钮打断。

语音对话单独保留最近六轮文字。每次录音最长 30 秒，模型先转写问题，再生成短答并分批合成语音，语音回复最长 6 秒。处理下一轮时会删除临时录音文件。

**图片与录音** · Omni 每次可同时处理一张图片、一段音频和文字，最多生成 192 个文本 token。添加图片前可选择画布尺寸。高清 384 像素保留 144 个视觉 token，适合小字和细节。快速 256 像素使用 64 个，轻量 192 像素使用 36 个，适合颜色和大致场景。连续描述使用快速模式。模拟器用于检查安装流程和界面，推理需要真机。

**8 位媒体缓存** · 在 Omni 右上角的设置菜单中按需打开。媒体前缀达到 256 个位置后，应用会把用于追问的只读 KV 缓存按每组 64 个数值量化。包含缩放与偏置后，KV 数据大小约为 BF16 的 53%。当前推理和卷积历史仍使用原精度。压缩会产生误差，可能改变追问答案，默认关闭。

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

第一次构建请看[完整真机教程](docs/install-iphone.zh-CN.md)，包括环境准备、设备配对、签名、安装、邮件配置和故障排查。以下命令在已克隆的开源仓库根目录运行。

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

iOS 构建会将 Rust 依赖复制到 .build/cargo/apxel-source，只在副本上应用 engine/whisper/attention.patch。ApxInf 源码保持原样。直接编译原始 engine/apxrun 清单可使用原版注意力进行对照。

首次构建需要联网。bootstrap.sh 会拉取固定版本的引擎和 MLX，调整 Metal 编译目标，构建 iOS 静态库和着色器。之后用 scripts/build.sh ios 重新构建。脚本会复制 mlx.metallib 并重新签名和验证。已有适配 iOS 的 MLX 时，可在执行两个脚本前将 MLX_ROOT 设置为同时包含 include、lib/libmlx.a 和 lib/mlx.metallib 的绝对路径。

## 下载和使用模型

1. 在「部署」选择Omni、对话、语音、转写或分类。首次对话推荐 Qwen3 0.6B，约 1.52 GB。分类推荐 d3-lite，约 1.73 GB。
2. 点「下载模型」，默认从 **ModelScope（魔搭）** 下载。可在「下载源」中切换到 Hugging Face，App 会记住你的选择。查看模型说明和许可协议后确认下载。默认关闭蜂窝数据。请保持 App 在前台。暂停或重启后可继续下载，服务器不支持续传时会重新下载当前文件。
3. App 逐个检查文件大小和 SHA-256，全部通过后再安装到 Documents/Models。下载校验不通过时会清理暂存文件。也可以展开「其他导入方式」，选择本地文件夹或使用可信的局域网地址。文件名、目录层级和摘要必须匹配清单。断点续传适用于内置下载源。
4. 对话模型安装后点「开始对话」。切换已打开的模型会在确认后清空当前对话。分类支持自定义 2 至 8 个标签，每行一个。部署页可删除未完成的下载或已安装的本地模型。

下载体积和运行时内存占用不同。大模型能否运行取决于设备和 iOS 分配给 App 的可用内存。Clef Flash 4-bit 属于实验功能，本次只在 Mac 上验证了推理。固定参考性能测试仅用于 MiniCPM5 15B。

## 模型清单

| 用途 | 模型和上游条款 | 下载量 |
| --- | --- | ---: |
| **Omni** | [LFM3 Omni 2B Q4_K_M](https://modelscope.cn/models/LiquidAI/LFM3-Omni-2B-GGUF) · [分词器](https://modelscope.cn/models/LiquidAI/LFM3-Omni-2B-MLX-4bit) | **1.41 GB** |
| 对话 | [Qwen3 0.6B](https://huggingface.co/Qwen/Qwen3-0.6B) · 首次体验推荐 | 1.52 GB |
| 助手、对话 | [BotPsy 0.8B](https://huggingface.co/qvac/BotPsy-0.8B) · Q4 | 1.73 GB |
| 对话 | [LFM3 1.7B MLX 4-bit](https://huggingface.co/LiquidAI/LFM3-1.7B-MLX-4bit) | 0.99 GB |
| 对话 | [LFM3 1.7B](https://huggingface.co/LiquidAI/LFM3-1.7B) | 3.48 GB |
| 对话 | [MiniCPM5 2B](https://huggingface.co/openbmb/MiniCPM5-2B) | 5.04 GB |
| 对话 | [MiniCPM5 15B Q3](https://huggingface.co/openbmb/MiniCPM5-15B-A2.5B-Q3_gud-LCO-GGUF) · [分词器和模板](https://huggingface.co/openbmb/MiniCPM5-15B-A2.5B) | 6.83 GB |
| 语音合成 | [Qwen3 TTS 1.7B CustomVoice](https://huggingface.co/Qwen/Qwen3-TTS-12Hz-1.7B-CustomVoice) | 4.52 GB |
| 转写 | [Whisper Large v3 Turbo 4-bit](https://huggingface.co/mlx-community/whisper-large-v3-turbo-4bit) | 0.46 GB |
| 分类 | [d3-lite](https://huggingface.co/vllm-sr/d3-lite) | 1.73 GB |
| 分类 | [Clef Flash 4-bit](https://huggingface.co/mlx-community/clef-flash-4bit) · 实验性 | 6.21 GB |

## Omni 推理实现

Swift 在本地准备照片和 16 kHz 单声道音频。[OmniSession](app/Apxel/OmniSession.swift) 使用对话模型共用的引擎线程调用 [Rust 桥接层](engine/apxrun/src/omni)。[ApxInf Metal](https://github.com/qhy991/apxinf-metal) 负责 GGUF 读取、权重映射和 Q4_K、Q6_K 计算。首次使用媒体或原声试听时按需映射多模态投影文件。

固定版本的 ApxInf 已有与 [MetalInfer](https://github.com/qhy991/metalinfer) 共用的因果深度卷积和半维配对 RoPE 着色器，构建时无需额外拉取算子仓库。[QK 融合算子](engine/apxrun/src/omni/fused.rs) 为 16 个查询头和 4 个键头合并了 RMS 归一化与旋转位置编码。测试逐字节对比其 BF16 输出与原始 ApxInf 算子的结果。

打开 Omni 时预加载文本权重。选定单张照片后，应用可在输入问题时提前处理图片。每次提交都会核对附件字节，只有内容一致才复用媒体前缀。历史文字最多使用 1280 个 token，包含本轮问题和模板。生成时滑动注意力层只需保留预填充末尾的 255 个位置，全局层仍保留完整 KV。单 token 解码复用 ApxInf 的 Q4_K 点积，将前馈层的门控、上投影和 SwiGLU 合并为一次 Metal 调用。视觉编码器也合并了 SwiGLU 激活步骤。解码时，Q、K、V 和注意力门控共用一次 Metal 调用，保留各自的 Q4_K 或 Q6_K 权重格式。

聊天、Omni、转写、合成与分类共用 ApxInf 引擎线程。切换模型时清理 MLX 的空闲分配，符合条件的 GGUF 使用后台预读。不同模型的会话和 KV 缓存保持独立。

录音中的 WAV 如果可读，应用会分批处理每 512 帧的频谱、卷积降采样、因果音频编码和投影。录音结束后核对实际音频字节，复用有效片段并补齐尾部，内容不符时重新计算。导入的文件和实时录音采用相同的分块大小与尾部填充方式，避免录音进度改变矩阵形状。低电量模式或设备温度过高时，应用跳过提前处理。关闭页面或进入后台时释放模型和附件缓存。

[原生语音实现](engine/apxrun/src/omni/voice.rs) 按 [LiquidAI 的语音合成格式](https://huggingface.co/LiquidAI/LFM3-Omni-2B) 生成 12 路码本，再用同一份投影文件中的波形解码器合成 24 kHz 单声道音频。每 8 个语音帧输出一批音频，解码器保留卷积历史、局部注意力和逆变换窗口的重叠部分。试听在内存中完成，无需下载额外权重。

在真机 Debug 版中，安装模型后使用启动参数 `--model lfm3-omni-2b-q4-k-m --omni --smoke-omni` 可以自动询问图标内容。准备好自己的 `Documents/omni-sample.wav` 后再加上 `--smoke-omni-audio` 就能验证图音联合输入。使用 `--smoke-omni-followup` 可测试能否在追问中记住首个问题提及的项目名。测试不会启动麦克风。

追加 `--bench-omni` 可在同一会话运行 11 次。测试期间禁用预加载，第一轮包含模型加载，后续 10 轮复用附件前缀，每轮独立计算问题和回答。结果保存在应用容器的 `Library/Caches/omni-benchmark.json`。首个 token 计时从提交推理请求开始，包含排队和模型加载，不含图片缩放与音频重采样。解码速度按首个 token 后生成的 token 数除以剩余用时计算。每隔约 50 毫秒采样一次进程的 `phys_footprint`，短时峰值可能被漏掉。

### Release 真机验证

签名变量设置完成后，运行 `CONFIGURATION=Release OMNI_BENCH=1 ./scripts/build.sh ios`。安装 `Release-iphoneos` 目录中的应用，沿用上面的启动参数。常规 Release 构建省略 `OMNI_BENCH`，不含自动测试入口。

| 追加参数 | 验证内容 |
| --- | --- |
| `--bench-omni --bench-new-photos` | 每次改动图标角落的一个像素，强制重新编码。再加 `--bench-fast` 使用 256 像素，或加 `--bench-compact` 使用 192 像素 |
| `--bench-omni --bench-stage` | 单图提前准备。把 `preparationSeconds` 与 `firstSeconds` 相加可得两段合计时间 |
| `--bench-omni --bench-sustained` | 最多 100 轮，达到 serious 热状态即停止后续轮次 |
| `--smoke-omni-audio --smoke-stream` | 使用已有 WAV 模拟逐步到达的录音，建议至少 6 秒 |
| `--smoke-dialog --smoke-interrupt` | 把合成语音分批送入打断检测，再转写问题、回答并回转写。追加 `--zh-voice` 使用中文。此项不启用麦克风或扬声器 |
| `--bench-omni --bench-endurance` | 最多 72 轮，记录温度等级、累计时间、进程内存、电量与供电状态。测试时保持屏幕点亮，结束后恢复。电量读数无法换算成推理功耗 |
| `--bench-omni --bench-paced` | 最多 40 轮，按热状态和低电量模式调整间隔。持续处于 fair 超过 20 秒后逐步延长等待，达到 serious 停止。手动提问不增加等待 |
| `--smoke-frames` | 按顺序分析红、蓝两帧，无需相机 |
| `--smoke-dialog` | 合成问句、转写、回答、合成答句并回转写。加 `--zh-voice` 验证中文，全程不收音也不外放 |
| `--smoke-voice` | 生成英文短句并转写，不播放。加 `--zh-voice` 改用中文 |

## 开发与隐私

ModelScope 和 Hugging Face 分别固定仓库版本，共用同一份文件大小和 SHA-256 校验清单。网络不稳定时可暂停，切换下载源后继续。App 只使用选定的下载源，不自动切换。下载时托管服务和 CDN 会收到文件请求。推理在本机完成。App 文档目录内的模型、录音和导出文件可通过文件共享访问。提交问题时请移除设备标识、签名信息、私人输入和录音。

模型清单和摘要位于 [OnlineCatalog.swift](app/ApxelKit/Sources/ApxelKit/OnlineCatalog.swift) 和 [ModelManifest.swift](app/ApxelKit/Sources/ApxelKit/ModelManifest.swift)。新架构还需要引擎支持。运行 `swift test --package-path app/ApxelKit` 执行离线测试。加上环境变量 `APXEL_LIVE_DOWNLOAD=1` 可额外验证约 11 MB 的真实网络续传及跨源续传。欢迎提交可复现的案例、测试和改动。

Apache-2.0 适用于本项目源码。仓库不含模型权重，使用或分发模型时请查阅各自的上游许可。
