# Apxel 的 Apple Neural Engine 实验

目标是降低 iPhone 完成一次有效任务所消耗的电量。优先测自动截图记账和语音转写，再考虑对话模型的长文本预填充。现有 ApxInf Metal 引擎仍负责对话、Omni 和完整 Whisper 转写。下面的 Mac 实验没有测手机电量。

## 在 iPhone 上比较截图识别

普通启动沿用 Vision 默认调度。测试时可以让截图记账的正文、标题、金额复核和助手读图优先使用 ANE。每次先查询当前请求的主阶段是否支持该设备。若不支持就保留系统选择。若 Vision 执行时拒绝计算设备或阶段，清除指定设备后重试一次。图像损坏等其他错误直接返回。[Apple 的 Vision 设备选择说明](https://developer.apple.com/documentation/vision/vnrequest/setcomputedevice%3Aforcomputestage%3A)

在 Xcode 的 Scheme 中选择 Profile 和 Release 构建，在启动参数里分别使用下表的参数，每个参数单独一项。测试界面只使用在内存中生成的图片，不需相册或邮箱授权。点击「完成」可回到主界面。结束实验后移除这些启动参数。

| 条件 | 启动参数 |
| --- | --- |
| A，Vision 自动选择 | `--bench-ocr --ocr-sustained` |
| B，优先 ANE | `--bench-ocr --ocr-sustained --ocr-prefer-ane` |

- 每次预热 4 张图，随后计时 600 次。快速验证可去掉 `--ocr-sustained`，计时 60 次。4 张图覆盖浅色和深色、两笔成功付款、一次退款和一次失败。每次核对成功或失败标题、成功付款的金额及负例的拒绝结果。这个小样本不能代表真实支付页面。
- 每批结果显示在屏幕并覆盖应用缓存里的 `ocr-system.json` 或 `ocr-ane.json`。先看 `routes`。只有 `requestedANE` 表示请求成功接受指定设备。`unsupported` 和 `fallback` 均不能计作 ANE 样本。默认组可能也用了 ANE。请求成功不说明所有处理都在 ANE 上运行。
- 使用 iOS 26 或更高版本的 iPhone，在 Instruments 加入 Power Profiler 和 os_signpost。无线配对并拔掉充电线，移开 MagSafe。**充电时整机功耗读数会是 0**。固定亮度、网络和低电量模式，待温度恢复后按 A、B、B、A 的顺序测量，多轮复现。[Apple 的 Power Profiler 指南](https://developer.apple.com/documentation/xcode/measuring-your-app-s-power-use-with-power-profiler)
- 选择 `org.apxel.inference` 下的 `OCR benchmark` 区间。记录持续时间、整机功耗、热状态、正确数和 P95 延迟。若功耗以每小时消耗的电池百分比表示，按时间积分后除以 3600 和正确数，可得每次正确判定对应的整机电池百分点。另测同屏空闲基线并报告扣除基线后的差值。分组正确数不同、连续升温或缺少有效设备分配时，不能直接下节电结论。
- 真机复测还要去掉 `--bench-ocr`，用相同的受控截图集检查多次 OCR、Omni 复核和最终账本，避免漏记、错记。普通流程另有 `Text recognition`、`Receipt visual review`、`Voice transcription`、`Assistant inference` 区间。标记仅含任务类型、模型标识或路由，不含输入内容。

## Mac 上的 Vision 结果

2026 年 12 月 16 日，Apple M5 Ultra，macOS 27.2.1，Swift 优化构建。计时包含创建请求、第一次文字识别和凭据解析。图片生成、预热、相册读取和二次复核均在范围外。

| 顺序 | 路由 | 正确数 | 中位耗时 | P95 |
| --- | --- | ---: | ---: | ---: |
| A1 | 系统默认 | 60/60 | 59.04 ms | 69.03 ms |
| B1 | 指定 ANE | 60/60 | 57.93 ms | 66.74 ms |
| B2 | 指定 ANE | 60/60 | 58.12 ms | 66.74 ms |
| A2 | 系统默认 | 60/60 | 58.91 ms | 66.27 ms |

在该 Mac 上，精准中英文识别的主阶段列出了 ANE、GPU 和 CPU，快速识别只列出了 CPU。两种策略的耗时接近。模拟器上的 ANE 组全部走了不支持设备的回退路径。当前证据不足以改变手机默认策略。

## Whisper 的第一层前馈网络

使用 Whisper Large V3 Turbo 的 MLX 4 位权重，解包第一层的两组前馈矩阵为 FP16。沿用 1500 个编码位置，以固定形状 `[1, 1280, 1, 1500]` 输入两个 1×1 卷积，中间为 GELU。合成输入固定随机种子 42，先预热再测 20 次同步预测。参考值由相同的解包权重、FP32 矩阵乘法和 erf 计算。布局依据 [Apple 的 Transformer 部署研究](https://machinelearning.apple.com/research/neural-engine-transformers)。

| Core ML 配置 | 计算计划首选设备，三个算子 | 中位耗时 | P95 | 相对 L2 误差 |
| --- | --- | ---: | ---: | ---: |
| CPU_ONLY | CPU | 10.76 ms | 12.01 ms | 3.0944% |
| CPU_AND_NE | ANE | 4.44 ms | 4.50 ms | 0.1104% |
| ALL | GPU | 2.22 ms | 2.34 ms | 0.0211% |

[MLComputePlan](https://developer.apple.com/documentation/coreml/mlcomputeplan) 给出设备偏好，真机运行仍需跟踪。CPU 路径的相对误差较高，原因未确认。以上只比较同一 Core ML 子图，各行都没有测完整编码器、识别准确率、ApxInf Metal 耗时或能耗。

### 复现和导出

在 Apple silicon Mac 上使用 Python 3.11，提供本地 MLX 4 位、每组 64 个权重的检查点文件。以下命令生成只供本机测试的约 25 MiB 子图。脚本不下载模型，去掉 `--export` 可只打印测量结果。

```sh
python3.11 -m venv .build/ane
.build/ane/bin/python -m pip install coremltools==9.0 numpy==2.2.6 safetensors==0.8.0
.build/ane/bin/python scripts/whisper_ane.py "$WHISPER_DIR/model.safetensors" --export .build/WhisperMLP.mlpackage
```

在 Xcode 打开导出的模型，选择目标 iPhone，分别生成 CPU 与 Neural Engine、全部设备的性能报告，检查各算子的首选设备与预测时间。[Xcode 性能报告说明](https://developer.apple.com/documentation/coreml/analyzing-a-core-ml-model-s-performance-in-xcode)

## 完整 Whisper 编码器实验

现在可以从同一份 Whisper Large v3 Turbo MLX 4 位检查点导出整个编码器。图中包含两层卷积、位置编码、32 个带自注意力与前馈网络的残差块以及最终的归一化。输入是对数梅尔频谱，输出是送给解码器的语音特征。普通语音命令仍用原来的 ApxInf Metal 路径，应用包没有增加 Whisper 权重。

### 缩短语音窗口的收益和风险

Apple M5 Ultra，macOS 27.2.1。用系统 Tingting 与 Samantha 语音合成 15 条中文和 5 条英文指令，时长 1.54 到 5.43 秒，采样率 16 kHz。每条在三个固定输入长度的 FP16 图上测试。各组第 1 条作为预热，其余 19 条计算中位数。耗时包含 Core ML 同步预测和输出取回，未包含模型准备、音频前处理、解码和 Agent 调用。每个图的 583 个非恒定操作在 CPU_AND_NE 下首选 ANE，在 ALL 下首选 GPU。设备分配来自 Mac 的计算计划。

| 编码位置 | 输入窗口 | CPU_AND_NE 中位耗时 | ALL 中位耗时 | ANE 优先组明显循环 | 与 30 秒 ANE 优先组文本完全一致 |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 384 | 7.68 秒 | 65.93 ms | 16.93 ms | 3/20 | 7/20 |
| 512 | 10.24 秒 | 101.39 ms | 19.58 ms | 0/20 | 14/20 |
| 1500 | 30 秒 | 538.07 ms | 52.99 ms | 0/20 | 基准 |

将各组特征交给相同的 MLX Audio 解码器，预设语言，温度 0，关闭时间戳，短窗口绕过固定 1500 位置的输入检查。文本比较保留标点。30 秒的模型输出也会出错，表格最后一列不能当作准确率。三个窗口的 ANE 优先组相对同窗口 MLX 特征的 L2 误差中位数分别是 24.31%、27.96%、28.13%。这些偏差仍需排查。

在 384 位置实验中，“取消明晚八点的提醒”等指令出现长段循环。512 位置的结果中，“把第二条改到后天”出现过“把第二桥改到后签”。短窗口会改变注意力分布，不能仅按录音时长替换正式模型。长按说话现在会把明显重复的整句或循环开头留在输入框，供核对后发送。此保护不校正错别字，也无法检测全部误识别。

### 权重大小和加载时间

转换器默认将线性层展开为 FP16。可选的 `--q4` 路径使用 iOS 18 的分块 4 位权重存储，保留每组 64 个权重的缩放系数，将 MLX 偏置换算成 Core ML 的零点，存在舍入误差。两层输入卷积仍为 FP16。压缩文件大小不能代表实际内存或运算精度。

在同一台 Mac 上用 App 的 Swift 代码测 512 位置，输入固定为一条合成语音。每种配置单独编译、加载、预热一次，再测 20 次。首次观察到的模型加载时间会受到系统缓存和设备专用编译的影响。

| 存储 | 模型包大小 | 配置 | 一次加载 | 预热后中位耗时 |
| --- | ---: | --- | ---: | ---: |
| FP16 | 约 1.2 GiB | CPU + ANE | 9.22 s | 100.56 ms |
| 4 位 | 约 350 MiB | CPU + ANE | 66.95 s | 100.49 ms |
| FP16 | 约 1.2 GiB | 自动 | 1.86 s | 19.21 ms |
| 4 位 | 约 350 MiB | 自动 | 0.92 s | 25.68 ms |

4 位的体积优势明显，加载时间可能抵消短指令的推理收益。此表比较配置，两种存储的实际运行设备还应在目标手机上跟踪。

### 复用设备编译缓存

测试入口将编译产物保留在同一目录。缓存键覆盖系统版本、模型清单、模型结构和完整权重的 SHA-256。应用按块读文件，缓存损坏导致加载失败时重新编译一次。报告中的 `preparationMS` 包含校验和必要的编译，`loadMS` 单列模型加载时间。首次加载与缓存命中应分开比较，换模型或系统升级后可删除旧的 .mlmodelc 目录。

同一台 Mac 上的独立加载实验中，512 位置 FP16 模型在两个进程中复用同一编译路径，加载分别为 7.60 秒和 67 毫秒，4 位则为 72.30 秒和 35.93 秒。这一小组测试有并发编译干扰，只说明重复加载成本值得单独测量。App 的 Swift 基准在 FP16 缓存命中时仍用约 485 毫秒读取并校验整个包，加载另需 55 毫秒。模拟器上同一组 4 位样本连续启动两次，`cacheHit` 从 false 变成 true，参考误差保持一致，`aneAvailable` 为 false。

### 用紧凑的权重包复用 FP16 编译结果

在同一台 Mac 上复测时，即使应用找到了已有的 4 位编译缓存，Core ML 加载仍耗时约 29 秒。采样显示进程在等待 ANE 编译。为减少这种等待，新增了仅供测试的 `--packed` 选项。导出器逐字节比对 192 个矩阵，将可以精确还原的部分按原始 4 位编码、缩放和偏置保存，其余字节原样保存。首次运行时按块还原 FP16 权重，用 SHA-256 核对后编译。再次启动时校验小包，直接加载已编译模型。

下表使用同一段合成音频、512 个位置和 CPU + ANE 配置。每行对应一次独立进程，预热后各测 20 次。应用报告的缓存命中只表示找到了编译目录，系统仍可能重新编译。

| 存储和应用缓存 | 准备 | 加载 | 预测中位耗时 |
| --- | ---: | ---: | ---: |
| 原生 4 位，命中 | 142 ms | 28.96 s | 100.15 ms |
| 紧凑包，首次编译 | 927 ms | 9.35 s | 100.40 ms |
| 紧凑包，命中 | 140 ms | 60 ms | 100.53 ms |
| 紧凑包，再次命中 | 143 ms | 59 ms | 100.54 ms |

紧凑包为 350.4 MiB，编译缓存约 1.18 GiB。首次编译还需要约 1.2 GiB 临时空间。测试中清空编译目录后可自动重建，篡改权重包一个比特则在编译前被拒绝。Mac 上该样本相对 MLX 的特征 L2 误差为 27.56%，与原 FP16 图一致。模拟器两次运行的误差均为 28.30%，没有 ANE。特征误差仍需排查，不能由这些结果推算转写准确率或手机能耗。日常语音指令继续使用完整的 ApxInf 转写路径。

### 在本地生成真机测试文件

只用合成样本。输入频谱和参考输出含有语音信息，请当作音频数据保护。以下命令在项目根目录运行。转换环境沿用上面的 Core ML Tools 9.0。另用装有 MLX 与 MLX Audio 的 Python 生成参考值，实测版本为 Python 3.12、mlx 0.32.4、mlx-audio-plus 0.1.8。将 `MLX_PYTHON` 指向该环境中的 Python，将 `WHISPER_DIR` 指向已下载的 MLX 4 位模型目录。

```sh
mkdir -p .build
say -v Tingting -o .build/voice.aiff '明天下午三点提醒我去开会。'
afconvert -f WAVE -d LEI16@16000 -c 1 .build/voice.aiff .build/voice.wav
"$MLX_PYTHON" scripts/whisper_encoder.py prepare .build/voice.wav "$WHISPER_DIR" .build/WhisperBench --steps 512
.build/ane/bin/python scripts/whisper_encoder.py export "$WHISPER_DIR" .build/WhisperBench --q4
```

可选 `--steps 384`、`512` 和 `1500`。短窗口需留出至少半秒静音，超出时脚本拒绝生成。将最后一行的 `--q4` 换为 `--packed` 可测试紧凑包，省略存储选项可测试 FP16。每组使用新目录，复制同一组的 `mel.f16`、`reference.f16` 和一个模型目录（`Encoder.packed` 或 `Encoder.mlpackage`）到开发版的应用容器 `Library/Caches/WhisperBench/`。两个模型目录同时存在时测试会拒绝运行。测试缓存可随时删除，不需要相册和麦克风权限。

1. 在 Xcode 的 Profile 启动参数中加入 `--bench-whisper-encoder`，用 Release 在真机上运行。加上 `--whisper-prefer-ane` 可将可选设备限制为 CPU 和 ANE。模拟器只用于检查数据与界面。4 位模型在模拟器上完成了 20 次预测，报告的 `aneAvailable` 为 false。
2. 可选 `--whisper-plan` 在测量结束后生成计划，可能额外花费几分钟。检查 `plannedOperations` 中的各设备计数，`aneAvailable` 仅说明硬件是否可用。用 Instruments 检查实际执行。计划生成与耗电对比建议分开跑。
3. 通过 `--whisper-sustained` 将预热后的预测次数从 20 增至 120。在上文的无线测量条件下，用 `Whisper encoder` 区间比较同窗口、同权重、相同输入的两种配置。另计编译、加载、首次预测。热状态变化时重新测量。还需对比完整语音指令的耗电和转写质量。
4. 报告保存在 `Library/Caches/whisper-位置数-配置.json`，同名报告会覆盖，切换权重前先保留结果。点击「完成」返回助手，正常启动前移除参数。

这些测试没有测量 iPhone 续航，也没有将测试转写提交给日历、邮箱或提醒事项工具。
