# 安卓端接入（USE_IOS_INFER）

> 说明：原仓库里没有你的安卓识别端源码，所以这里建了一个**最小可编译的 Android App**
> （`android/`，包名 `com.example.yolo.infer`），已实现开关、Echo、推理、坐标回映射和面板。
> 可以单独装机先验证链路，也可以把 `IosProtocol.kt` / `IosInferClient.kt` / `PreviewOverlayView.kt`
> 直接拷进你现有的识别端。

## 1. 工程结构

```
android/
├── settings.gradle.kts / build.gradle.kts / gradle.properties
├── gradlew                      # ./gradlew :app:assembleDebug
└── app/src/main/java/com/example/yolo/infer/
    ├── IosProtocol.kt           # 纯 Kotlin 协议编解码 + Roi 映射（无 Android 依赖，可单测）
    ├── IosInferClient.kt        # TCP 9000 客户端 + IosInferConfig（USE_IOS_INFER 默认关）
    ├── PreviewOverlayView.kt    # 320 坐标 -> 源图 -> 屏幕 fitCenter 画框
    └── MainActivity.kt          # 面板：开关 / IP / 端口 / Echo / 选图 / 推理 / 指标
```

只依赖 Android 自带 API（`Bitmap`、`Log`、`java.net`、系统 `Theme.Material.Light`），
**没有 AndroidX / 第三方库**，`minSdk 26`，`targetSdk 35`。

```bash
cd android && ./gradlew :app:assembleDebug :app:testDebugUnitTest
# APK: android/app/build/outputs/apk/debug/app-debug.apk
```

## 2. 开关与配置

```kotlin
object IosInferConfig {
    const val USE_IOS_INFER = false   // 默认关；界面 Switch 可在运行时切换并持久化
    const val DEFAULT_HOST = "172.20.10.1"  // 热点网关；直连手机 IP 时改成 172.20.10.2
    const val DEFAULT_PORT = 9000
    const val INPUT_SIZE = 320
    const val JPEG_QUALITY = 80
}
```

面板上直接可改 IP/端口（默认 `172.20.10.1:9000`，TCP），改完写进 SharedPreferences。

## 3. Echo 测试（先保证通路）

- 点「Echo 测试」：TCP 连接 9000，发 **1KB 测试包**（协议变体 `fmt=3 FMT_ECHO`），
  收到 `RESP` 后校验 `seq` 和回填的 `ts_ms`，用客户端 `System.nanoTime()` 计算 RTT
- 说明：iOS 端 Echo 不会把 1KB 原样回传（协议响应体结构里没有 payload 字段），
  而是原样回填 `seq/ts_ms` 作为「同包」确认；这与已经打好的 IPA 完全兼容
- 面板显示：`iOS 连接状态`、`RTT`、`iOS infer_ms`（Echo 为 0）、`收包数`
- Echo **不依赖 `USE_IOS_INFER` 开关**（开关默认关也能先测链路）

对应的 shell 参考实现：`python3 tools/verify_protocol.py --host <手机IP> --mode echo --count 5`

## 4. 推理模式

1. 打开 `USE_IOS_INFER`
2. 点「选图」选一张照片 → `PreviewOverlayView` 显示整图与中心正方形 ROI（白色虚线）
3. 点「推理」：裁剪 ROI → 缩放到 320x320 → JPEG(80) → 按协议发送
   （`YOLO` + seq + ts_ms + 320 + 320 + fmt=1 + len + payload，前置 4 字节大端长度）
4. 收到 `RESP` 解析 320 空间的检测框 → 面板更新 `RTT / iOS infer_ms / 收包数 / 最近 N 框`
   → 画框路径：`320 空间 -> Roi.mapRect() 映射回源图 -> fitCenter 映射回屏幕`
5. 推理需开关打开；开关关闭时按钮置灰并断开连接

## 5. 接进你现有识别端

把 `IosProtocol.kt`、`IosInferClient.kt` 拷过去，在原有检测流程里套一层：

```kotlin
private val iosClient = IosInferClient()

// 相机分析线程里执行（阻塞调用，不能放主线程）
fun analyze(frame: Bitmap) {
    if (IosInferConfig.USE_IOS_INFER) {
        val roi = Roi.centerSquare(frame.width, frame.height)
        val roiBitmap = cropRoiTo320(frame, roi)          // 320x320
        val result = iosClient.infer(roiBitmap)            // 含网络往返
        roiBitmap.recycle()

        if (result != null) {
            overlay.setDetections(result.detections, roi, frame) // 320 -> 屏幕
            statsView.text = "RTT ${result.rttMs}ms  infer ${result.inferMs}ms  ${result.detections.size}框"
            return
        }
        // iPhone 不可达：回退到原来的本机推理
        Log.w("IosInfer", "iOS 不可用: ${iosClient.lastError}")
    }
    localDetector.detect(frame)
}
```

要点：

- `infer()` / `echo()` 都是**阻塞**的，放 `Dispatchers.IO` 或分析线程
- 只传 **320x320 ROI**，别传整帧
- `Roi` 记录的是源图上的真实裁剪区域（`left/top/width/height`），映射时不要写死 320
- `RTT` 由客户端测，不依赖 iPhone 时钟；`infer_ms` 是 iPhone 纯推理耗时，差值 = 网络 + 排队

## 6. 回包字段

| 字段 | 含义 |
|------|------|
| `seq` | 与请求对应，便于丢弃过期回包（流水线多帧时有用） |
| `inferMs` | iPhone 端纯推理毫秒 |
| `rttMs` | 客户端测的完整往返 |
| `detections[]` | `x1,y1,x2,y2`（320 空间）、`score`、`classId`，已按 score 降序、已 NMS |
| `control`（仅 `fmt=5`） | `targetIndex / cx / cy / dx / dy / crosshairX / crosshairY / flags`，见 `docs/PROTOCOL.md` 4.2 |

## 6.1 拿到控制结果需要做什么（下一轮 Android 改动）

本轮只改了 iOS，Android 仍发 `fmt=1`，因此拿不到控制块，识别链路不受影响。要接控制：

1. 请求的 `fmt` 从 `1` 改成 `5`（payload 仍是 320 JPEG，其它字段不变）
2. 裁剪 ROI 的边长必须等于 iPhone 端设置（`InputSizeStore`，320 或 416），并在请求头把 `w/h` 写成同一个值，否则会被直接拒收
3. 解析时用长度判断：`22 + count*24` 是旧包，`+40` 才是带 CTRL 的包
4. 校验 `"CTRL"` + `ver=1`，按 4.2 偏移读 `targetIndex / cx / cy / dx / dy / flags`
5. **只有 `flags & 0x10` 为真才执行位移**，`dx>0` 表示目标在准星左侧（需要右移）
6. 只保留最新一包，不要排队；`seq` 用来丢旧包
7. `detections[targetIndex]` 可用于画调试框；`targetIndex = -1` 表示本帧无目标
8. 协议里没有任何开火字段，不要自行扩展自动开火

## 7. 与安卓端"完全一致"的核对清单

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

## 8. 调试顺序

1. 手机开热点，iPhone 面板显示「监听中」，记下面板上的「本机 IP」
2. Android 面板填 IP/端口 9000 → 点「Echo 测试」→ 看 `iOS 连接状态` 变成「已连接」且 `RTT` 有值
3. 通不了：确认 iPhone 允许了本地网络权限、App 在前台亮屏、IP 不是热点网关而是面板上的「本机 IP」
   （常见 172.20.10.2）；也可用 `python3 tools/verify_protocol.py --host <IP> --mode echo` 对照
4. Echo 通了但推理为空：iPhone 面板切「推理」模式，确认引擎名不是「未加载模型」（需先放模型）
5. 有框但位置偏：按上面第 7 节逐条核对
