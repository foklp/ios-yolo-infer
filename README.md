# ios_infer — iPhone 14 Pro 当局域网推理端

把 iPhone 14 Pro (A16) 当前台推理服务器：平板通过热点把 **320x320 ROI** 发过来，
iPhone 跑**原版 320 ONNX**（不量化/不降分辨率）后回检测框。
没有 Mac 也能出包：GitHub Actions 用 `macos-latest` 编译 **unsigned IPA**，本地自签安装。

```
平板 (iPad / 小米)                        iPhone 14 Pro
┌──────────────────┐   TCP 9000     ┌──────────────────────────┐
│ 相机帧 → 裁 320  │  ───────────►  │ TCPInferServer           │
│ JPEG(80) 编码    │  长度前缀帧     │  ↓ InferCore             │
│ 画框 + RTT       │  ◄───────────  │ Core ML / ONNX Runtime   │
└──────────────────┘   检测坐标      │ 2100 anchors, 9 class    │
                                    └──────────────────────────┘
```

## 快速开始

```bash
# 1. 放模型：CI 会自动转 Core ML 并注入 IPA（无需手工转换）
cp "烨_八宝粥_1113_320x320.onnx" ios_infer/Models/
#    或入库 Secret MODEL_URL 指向模型直链；本地手工转换见 docs/MODEL_AND_SIGNING.md
#    （coremltools 7+ 无 ONNX 前端，脚本改用 onnxsim>=0.8.1 + coremltools 后端）

# 注意：*.onnx 被 .gitignore 忽略，需 git lfs / git add -f，或改用 Secret MODEL_URL
git add -A && git commit -m "add ios infer server" && git push
```

2. Actions 里等 `iOS Build (unsigned IPA)` 跑完，下 artifact 里的 `.ipa`
3. 用 Sideloadly / AltStore / Feather 自签装机 → 手机开热点 → App 面板看「本机 IP」
4. 先切 **Echo** 验证 RTT，再切 **推理**；平板连 `<手机IP>:9000`

PC 侧不用装机也能先验证链路：

```bash
python3 tools/verify_protocol.py --selftest
python3 tools/verify_protocol.py --host 172.20.10.2 --mode echo --count 20
python3 tools/verify_protocol.py --host 172.20.10.2 --mode infer --image frame.jpg
```

## 目录

```
ios_infer/
├── project.yml              # xcodegen：Core ML / Echo 构建（无三方依赖）
├── project-ort.yml          # xcodegen：ONNX Runtime 构建（NuGet xcframework）
├── Models/README.md         # 模型放置路径与真实模型信息
├── Sources/
│   ├── App.swift            # 前台常亮 + 前后台生命周期
│   ├── Protocol/            # 二进制协议 + 后处理（2100 anchors 与 [1,N,6] end2end）
│   ├── Transport/           # TCP 9000（长度前缀）+ UDP 9000（echo）
│   ├── Inference/           # InferenceEngine 抽象 / Core ML / ORT 包装
│   ├── Support/             # JPEG→320 pixelBuffer、本机 IP
│   └── UI/                  # 面板：状态/收包数/infer_ms/回包 ms/对端 IP
└── SourcesORT/              # ORTEngineCore.mm（C API，Core ML EP 失败自动回退 CPU）

.github/workflows/ios-build.yml   # Release 模型下载 → 转换 / ORT IPA + 自签说明
.github/scripts/fetch_model.sh    # 从 Release model-v1 下载原版 ONNX
tools/convert_onnx_to_coreml.py   # 原样 320 转换，不量化（onnxsim + coremltools）
tools/verify_protocol.py          # 协议参考实现 + echo/infer 压测 + mock 服务端
android/                          # 最小 Android App（USE_IOS_INFER 默认关）
├── app/src/main/java/com/example/yolo/infer/
│   ├── IosProtocol.kt            # 纯 Kotlin 协议编解码 + Roi 映射（可单测）
│   ├── IosInferClient.kt         # TCP 9000：Echo 1KB / 推理 JPEG80 + RTT
│   ├── PreviewOverlayView.kt     # 320 坐标 -> 源图 -> 屏幕画框
│   └── MainActivity.kt           # 面板：开关/IP/端口/连接状态/RTT/infer_ms/收包数
└── app/src/test/                 # 8 条 JVM 单测（协议字节 + 本地 socket Echo）
docs/PROTOCOL.md                  # 逐字节协议表
docs/MODEL_AND_SIGNING.md         # 模型路径 + 签名安装
docs/ANDROID_INTEGRATION.md       # 安卓接入与一致性核对
```

## 约束落实

| 要求 | 落点 |
|------|------|
| 原版 320 ONNX、不量化不改结构 | 模型原文件直接进 Bundle（ORT 版）；Core ML 脚本 `compute_precision=FLOAT32` + 输入断言 320 |
| 前台亮屏运行 | `isIdleTimerDisabled = true`，进入后台主动释放端口并提示 |
| UDP 9000 或 TCP 9000 + 长度前缀 | 默认 TCP（4 字节大端长度前缀），UDP 保留作 echo |
| 协议字段 | `Sources/Protocol/Proto.swift`，25B 请求头 / 22B 响应头 |
| 推理优先级 A→B | 先试 ONNX Runtime（含 Core ML EP 探测，失败回退 CPU），Core ML 作备选 |
| 后处理 | 9 类、conf 0.25、NMS 0.45、类别内抑制；兼容本模型 `[1,300,6]` end2end 与 2100 anchors |
| 面板指标 | 监听状态 / 收包数 / infer_ms / 回包 ms / 对端 IP / 本机 IP |
| 安卓开关 | `IosInferConfig.USE_IOS_INFER`，320 ROI + JPEG80 + 坐标回映射 + RTT |
| 无 Mac 出 unsigned IPA | `ios-build.yml`，`CODE_SIGNING_ALLOWED=NO` + `Payload` 打包 |
| 模型路径与签名说明 | `docs/MODEL_AND_SIGNING.md` |

## 验证状态（重要）

本机（Linux 容器）能验证的部分已经跑过：

- ✅ 协议编解码 + 后处理：`swiftc` 编译 `Sources/Protocol/*.swift`；新增 end2end `[1,300,6]` 与
  2100 anchors 双布局测试通过（`POSTPROCESSOR OK: e2e=2 norm=1 anchors=1`）
- ✅ `tools/verify_protocol.py --selftest` 通过；mock 服务端与客户端实际跑通 TCP 长度前缀帧
- ✅ Android 端：`gradle :app:assembleDebug :app:testDebugUnitTest` 通过，8 条 JVM 单测全绿
  （请求字节格式 / 响应解析 / 坏帧拒绝 / Echo payload 1KB / Roi 映射 / 本地 socket Echo 往返）
- ✅ 真实模型已从 Release `model-v1` 下载核对（`_._1113_320x320.onnx`，81,620,280 字节，
  sha256 `bf78e2…af51`）：输入 `1x3x320x320`，输出 `[1,300,6]`（YOLO26m end2end，9 类）；
  ONNX Runtime CPU 前向成功
- ❌ 真实模型 Core ML 转换失败：`ONNX op 'GatherElements' is not supported in Core ML`
  （模型结构不改，改走 ORT 版本 IPA）
- ✅ ORT iOS 方案：改用 NuGet `Microsoft.ML.OnnxRuntime 1.31.0` 的 `onnxruntime.xcframework`
  + 头文件静态链接（已下载解压核对，含 Core ML EP 符号），`GetAllocatorWithDefaultOptions`
  等 1.31 API 差异已修
- ⚠️ **Xcode 编译、真机推理未在本机验证**（容器里没有 macOS/Xcode/真机），由 Actions
  `macos-latest` 验证
- ⚠️ Android 端未在真机/模拟器上跑过 UI，Echo 需配合 iPhone 端实际联调

## 当前结论（以真实模型为准）

1. 真实 ONNX 是 **YOLO26 端到端导出**：输出 `[1,300,6]`（`x1,y1,x2,y2,score,class_id`），
   不是 `1x2100x14`。`YoloPostprocessor` 已兼容两种输出，参数仍是 9 类 / conf 0.25 / NMS 0.45
2. Core ML 转换被 `GatherElements` 阻断且不能改结构，因此**可用产物是 ORT 版 IPA**
   （`YoloInfer-ORT-unsigned`，原版 ONNX 打进 bundle）
3. ORT 不再走 CocoaPods（上游 CDN 404/证书问题），改用 NuGet 官方 xcframework 静态链接
