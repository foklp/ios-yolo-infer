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
# 1. 放模型（二选一）
#    A. 原版 ONNX（ORT 构建用）
cp "烨_八宝粥_1113_320x320.onnx" ios_infer/Models/
#    B. 转 Core ML（无 pod，最稳）
pip install coremltools onnx numpy
python3 tools/convert_onnx_to_coreml.py \
  --onnx ios_infer/Models/烨_八宝粥_1113_320x320.onnx \
  --out  ios_infer/Models/Yolo320.mlpackage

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
├── project-ort.yml          # xcodegen：ONNX Runtime 构建
├── Podfile                  # 仅 ORT 构建需要（onnxruntime-c）
├── Models/README.md         # 模型放置路径
├── Sources/
│   ├── App.swift            # 前台常亮 + 前后台生命周期
│   ├── Protocol/            # 二进制协议 + 2100 anchors 后处理
│   ├── Transport/           # TCP 9000（长度前缀）+ UDP 9000（echo）
│   ├── Inference/           # InferenceEngine 抽象 / Core ML / ORT 包装
│   ├── Support/             # JPEG→320 pixelBuffer、本机 IP
│   └── UI/                  # 面板：状态/收包数/infer_ms/回包 ms/对端 IP
└── SourcesORT/              # ORTEngineCore.mm（C API，运行时探测 Core ML EP）

.github/workflows/ios-build.yml   # unsigned IPA + 自签说明
tools/convert_onnx_to_coreml.py   # 原样 320 转换，不量化
tools/verify_protocol.py          # 协议参考实现 + echo/infer 压测 + mock 服务端
android/IosInferClient.kt         # 安卓端 USE_IOS_INFER 客户端
docs/PROTOCOL.md                  # 逐字节协议表
docs/MODEL_AND_SIGNING.md         # 模型路径 + 签名安装
docs/ANDROID_INTEGRATION.md       # 安卓接入与一致性核对
```

## 约束落实

| 要求 | 落点 |
|------|------|
| 原版 320 ONNX、不量化不改结构 | 模型原文件直接进 Bundle；Core ML 脚本 `compute_precision=FLOAT32` + 输入断言 320 |
| 前台亮屏运行 | `isIdleTimerDisabled = true`，进入后台主动释放端口并提示 |
| UDP 9000 或 TCP 9000 + 长度前缀 | 默认 TCP（4 字节大端长度前缀），UDP 保留作 echo |
| 协议字段 | `Sources/Protocol/Proto.swift`，25B 请求头 / 22B 响应头 |
| 推理优先级 A→B | 先试 ONNX Runtime（含 Core ML EP 探测），失败/不支持走 Core ML |
| 后处理 | 2100 anchors、9 类、conf 0.25、NMS 0.45、类别内抑制 |
| 面板指标 | 监听状态 / 收包数 / infer_ms / 回包 ms / 对端 IP / 本机 IP |
| 安卓开关 | `IosInferConfig.USE_IOS_INFER`，320 ROI + JPEG80 + 坐标回映射 + RTT |
| 无 Mac 出 unsigned IPA | `ios-build.yml`，`CODE_SIGNING_ALLOWED=NO` + `Payload` 打包 |
| 模型路径与签名说明 | `docs/MODEL_AND_SIGNING.md` |

## 验证状态（重要）

本机（Linux 容器）能验证的部分已经跑过：

- ✅ 协议编解码 + 后处理：用 `swiftc` 编译 `Sources/Protocol/*.swift` 跑了 24 条断言
  （magic/长度/小端/截断/坏帧/三种输出布局/NMS/归一化还原）全绿
- ✅ `tools/verify_protocol.py --selftest` 通过；mock 服务端与客户端实际跑通 TCP 长度前缀帧
- ⚠️ **iOS 工程、Xcode 编译、真机推理未在本机验证**（容器里没有 macOS/Xcode/真机）。
  CI 的 `macos-latest` 是唯一编译验证路径；首次跑请直接看 Actions 日志

## 需要你确认的两个假设

1. **安卓端后处理布局**：工作区里没有安卓源码，`YoloPostprocessor` 按 YOLOv5 导出惯例实现
   （`1x2100x14` 带 objectness、`xywh` 像素坐标、类别内 NMS）。若安卓端是 13 通道或已归一化，
   代码里已做自适应，但请按 `docs/ANDROID_INTEGRATION.md` 第 5 节核对一次
2. **ORT pod 版本/头文件**：`onnxruntime-c` 的版本与头文件路径在不同发布里不一样。
   `Podfile` 里默认 `1.20.0`（可用 `ORT_POD_VERSION` 覆盖），`ORTHeader.h` 做了三种路径兼容；
   若仍失败，用 Core ML 版本即可，功能等价
