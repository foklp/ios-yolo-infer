# 安卓端接入（USE_IOS_INFER）

> 说明：本工作区里没有现成的安卓工程源码，所以这里提供的是**可直接拖进去的单文件客户端**
> `android/IosInferClient.kt`。你只需要把它放到自己的模块里，把原来的推理调用外面套一层开关。

## 1. 放文件

```
app/src/main/java/<你的包名>/IosInferClient.kt     # 来自 android/IosInferClient.kt
```

改包名：把文件第 1 行 `package com.example.yolo.infer` 改成你自己的包名。
它只依赖 Android 自带的 `Bitmap` / `Log` / `java.net`，**不需要任何第三方库**。

## 2. 开关：`USE_IOS_INFER`

```kotlin
object IosInferConfig {
    const val USE_IOS_INFER = false   // false = 原来的本机推理；true = 走 iPhone
    const val HOST = "172.20.10.1"    // 热点网关；直连手机 IP 时改成 172.20.10.2
    const val PORT = 9000
    const val INPUT_SIZE = 320
    const val JPEG_QUALITY = 80
    const val FALLBACK_TO_LOCAL = true // iPhone 掉线自动回退本机
}
```

更方便的做法是接到 `BuildConfig`，这样不用改源码就能切：

```kotlin
// app/build.gradle(.kts)
android {
    buildFeatures { buildConfig = true }
    defaultConfig {
        buildConfigField "boolean", "USE_IOS_INFER", "false"
    }
}
```

## 3. 接进现有检测流程

原来大概是「拿相机帧 -> 预处理 -> 模型推理 -> 画框」。改成：

```kotlin
private val iosClient = IosInferClient()

// 在相机的分析线程 / Dispatchers.Default 里执行（不能放主线程）
fun analyze(frame: Bitmap) {
    val useIos = IosInferConfig.USE_IOS_INFER

    if (useIos) {
        val (roiBitmap, roi) = cropSquareRoi(frame, frame.width / 2, frame.height / 2)
        val result = iosClient.infer(roiBitmap)      // 阻塞，含网络往返

        if (result != null) {
            overlayView.setDetections(
                result.detections.map { it to it.toScreenRect(roi) }
            )
            tvStats.text =
                "RTT ${result.rttMs}ms  infer ${result.inferMs}ms  ${result.detections.size}框"
            return
        }
        if (!IosInferConfig.FALLBACK_TO_LOCAL) {
            tvStats.text = "iPhone 不可达：${iosClient.lastError}"
            return
        }
    }

    // 原来的本机推理路径（保持不动）
    val local = localDetector.detect(frame)
    overlayView.setDetections(local)
}
```

要点：

- `infer()` 是**阻塞**的，放在 `Dispatchers.IO` / 分析线程里
- 只传 **320x320 ROI**，不要传整帧（带宽 + 延迟都会爆）
- 检测框坐标在 320 空间，用 `toScreenRect(roi)` 映射回屏幕；`Roi` 记的是**裁剪时的左上角与真实宽高**
  （裁到边界时 w/h 可能小于 320，映射会按真实尺寸缩放，别写死 320）
- `RTT` 由客户端用自己 `System.nanoTime()` 测，不依赖 iPhone 时钟；`infer_ms` 是 iPhone 纯推理耗时，
  两者差值是网络 + 排队开销

## 4. 回包字段

| 字段 | 含义 |
|------|------|
| `seq` | 与请求对应，便于丢弃过期回包（流水线多帧时有用） |
| `inferMs` | iPhone 端纯推理毫秒 |
| `rttMs` | 客户端测的完整往返 |
| `detections[]` | `x1,y1,x2,y2`（320 空间）、`score`、`classId`，已按 score 降序、已 NMS |

## 5. 与安卓端"完全一致"的核对清单

后处理参数已对齐：**2100 anchors（40²+20²+10²）、9 类、conf 0.25、NMS 0.45、类别内抑制**。
但输出张量布局是从 ONNX 惯例推断的，接上后请用同一张图核对一次：

1. **通道数**：`YoloPostprocessor` 自动识别 14 通道（带 objectness）或 13 通道（无 objectness）。
   如果安卓端是 14 通道而 iOS 解出来框明显偏移/全丢，先打印第一个 anchor 的原始值确认
2. **坐标单位**：默认按 YOLOv5 导出惯例当作 **320 像素**；若最大值 ≤ 2 会自动按归一化处理（`0~1`）
3. **框格式**：按 `cx,cy,w,h` 解码；如果模型导出的是 `x1,y1,x2,y2`，需要改
   `YoloPostprocessor.candidates` 里那 4 行
4. **NMS**：安卓端若是 class-agnostic NMS，iOS 的类别内 NMS 会多留几个重叠框，按需统一
5. 用同一张 320 图分别跑安卓本机与 iPhone，逐个比对 `score` 与 `classId`，差异应 < 1e-3

前 3 条都能在 `Sources/Protocol/YoloPostprocessor.swift` 一处改完，参数集中在 init 里。

## 6. 调试顺序

1. `IosInferConfig.USE_IOS_INFER = true`，先用 `echo()` 看 RTT 通不通
2. 通不了：确认手机热点已开、面板显示「监听中」、允许了本地网络权限、IP 填的是面板上的「本机 IP」
3. 通了但推理为空：面板切「推理」模式，确认引擎名不是「未加载模型」
4. 有框但位置偏：按上面第 5 节逐条核对
