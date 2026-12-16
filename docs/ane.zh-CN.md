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

下一步应将包含注意力和归一化的连续编码器层放入同一计算图，保留 Metal 解码器，测量一次完整语音指令的冷启动、跨设备拷贝、峰值内存、转写错误率和耗电。逐层切换设备以及将全部 4 位权重展开成 FP16 都有额外成本。在同等质量下确认整条链路节电后，再调整默认调度。
