# 核视 CoreSight — iPhone 14 Pro 当局域网推理端

把 iPhone 14 Pro (A16) 当前台推理服务器：平板通过热点把 **320x320 ROI** 发过来，
iPhone 跑**原版 320 ONNX**（不量化/不降分辨率/不改结构）后回检测框，
并在回包里直接算出**准星到目标的 dx/dy**。
没有 Mac 也能出包：GitHub Actions 用 `macos-latest` 编译 **unsigned IPA**，本地自签安装。

```
平板 (iPad / 小米)  ←── 热点 172.20.10.x ──→  iPhone 14 Pro
┌──────────────────┐   TCP 9000     ┌──────────────────────────────────┐
│ 采集屏幕/相机     │  ───────────►  │ TCPInferServer                   │
│ 裁 320 ROI + JPEG │  长度前缀帧     │  ↓ InferCore（320 ONNX + CoreML EP）│
│ 收框 + 收 dx/dy   │  ◄───────────  │ 类目过滤 → 目标选择 → dx/dy       │
│ 本机 UDP 10001    │  框 + CTRL 块   │ ControlEngine（参数可热调）       │
└──────────────────┘                └──────────────────────────────────┘
```

**只有当一条链路**：TCP 9000。收图、回框、回控制结果都在同一个回包里，
没有 10002、没有 UDP 监听、没有键鼠界面、没有自动开火。

| 端口 | 方向 | 用途 |
|------|------|------|
| TCP 9000 | 平板 → iPhone → 平板 | 320 ROI 推理 + 回检测框 + 回控制结果（fmt=5） |
| UDP 10001 | 平板本机 127.0.0.1 | 平板自己的坐标广播，与本 App 无关 |

## 快速开始

1. Actions 跑完 `CoreSight Build (unsigned IPA + APK)`，下载 `CoreSight-unsigned` artifact
2. Sideloadly / AltStore / Feather / ESign 自签装机 → 手机开热点
3. 打开 App →「模型」区点「导入模型」→ 选本地 `.onnx`
   （复制到 `Documents/models/current.onnx`，自动重载引擎，面板显示文件名/大小/修改时间）
   - 模型是 416 输入的，把同区的「输入边长」切成 `416`；320 模型保持 `320`
   - 选错的表现是「收包正常、infer_ms 正常、检测数恒为 0」，日志会打印 ORT 原始报错
4. 面板显示「监听中 TCP :9000」，把「本机 IP」告诉平板
5. 平板连 `<手机IP>:9000` 发 320 JPEG（`fmt=5`），回包尾部就带控制结果
6. 想真的产生位移：打开「控制总开关」+「连续发送」（默认都关闭）

PC 侧不用装机也能先验证链路：

```bash
python3 tools/verify_protocol.py --selftest
python3 tools/verify_protocol.py --host 172.20.10.2 --mode infer --image frame.jpg
```

## 模型不内置

IPA 里**没有**模型文件（原版 ONNX 77.8MB 会让包体暴涨）。模型由用户在 App 内导入：

- 用 `UIDocumentPicker` 选本地 `.onnx`（也兼容 `.mlmodelc` / `.mlpackage`）
- 复制到沙盒固定路径 `Documents/models/current.onnx`
- 启动推理时优先加载它；没有就提示「未导入模型」，回包 `count=0`
- 支持删除 / 替换；**运行中替换会先安全停止监听与推理，再重建引擎**
- `Info.plist` 开了 `UIFileSharingEnabled`，也可以直接从「文件」App 往 `Documents/models` 拖

## 目录

```
ios_infer/
├── project.yml              # xcodegen：Core ML 构建（无三方依赖）
├── project-ort.yml          # xcodegen：ONNX Runtime 构建（NuGet xcframework）
├── Models/README.md         # 模型说明与真实模型信息
├── Sources/
│   ├── App.swift            # 前台常亮 + 前后台生命周期
│   ├── Protocol/            # 二进制协议（含 fmt=5 / CTRL 块）+ 后处理
│   ├── Transport/           # TCP 9000（长度前缀）
│   ├── Control/             # ControlSettings（持久化参数）+ ControlEngine（选目标 / dx dy）
│   ├── Model/               # ModelStore：Documents/models/current.onnx 导入 / 替换 / 删除
│   ├── Inference/           # InferenceEngine 抽象 / Core ML / ORT 包装 / InferCore
│   ├── Support/             # JPEG→320 pixelBuffer、本机 IP
│   └── UI/                  # 深色面板：状态 / 回显 / 控制 / 参数 / 模型 / 调试
└── SourcesORT/              # ORTEngineCore.mm（C API，Core ML EP 失败自动回退 CPU）

.github/workflows/ios-build.yml   # ORT unsigned IPA（不含模型）+ APK
tools/convert_onnx_to_coreml.py   # 原样 320 转换，不量化（onnxsim + coremltools）
tools/verify_protocol.py          # 协议参考实现 + infer 压测 + mock 服务端
docs/PROTOCOL.md                  # 逐字节协议表 + 控制参数表
docs/MODEL_AND_SIGNING.md         # 模型路径 + 签名安装
docs/ANDROID_INTEGRATION.md       # 安卓接入与一致性核对
android/                          # 平板采集端（本轮未改动）
```

## 面板分区

| 分区 | 内容 |
|------|------|
| 状态 | 监听状态 / 收包数 / infer_ms / 回包 ms / 帧尺寸 / 检测数 / 收包 fps |
| 回显 | 320 ROI 画面 + 检测框 + 准星（位置可配）+ 当前目标高亮 |
| 控制 | 控制总开关 / 目标选择模式 / 只锁头·只锁身·头+身 / 锁定保持 / 连续发送 / 类目过滤 |
| 参数 | kp / 死区 / 限幅 / 平滑 / 加速度指数 / 最低置信度 / 超时 100·150·200ms / 预测补偿 / 锁定时间 / 切换距离 / 准星 XY |
| 模型 | 导入 / 替换 / 删除 / 文件名 / 大小 / 修改时间 / 输入边长 320·416 |
| 调试 | 当前目标 / 目标中心 / dx dy / 实际发送位移 / 控制 fps / 发送 fps / 手动测试 / 导入导出 JSON / 恢复默认 |

## 约束落实

| 要求 | 落点 |
|------|------|
| 原版 320 ONNX、不量化不改结构 | `ORTEngine` 直接吃原版 `.onnx`；Core ML 脚本 `compute_precision=FLOAT32` + 输入断言 320 |
| 模型不内置 | `Sources/Model/ModelStore.swift`，CI 打包前显式删除 `*.onnx` / `Models` |
| 保留 TCP 9000 协议兼容 | 新控制字段只在 `fmt=5` 尾部追加，`fmt=1/2/4` 回包字节不变 |
| 类目过滤只在推理后 | `ClassFilterStore.filter`，不重载模型、不改 Session；状态持久化 |
| 320/416 模型都能跑 | `InputSizeStore` + 协议按输入边长校验；切边长会重建引擎，全链路（解码/张量/后处理/准星/回显）跟着走 |
| 控制参数全部可热调 | `ControlSettings`（JSON 持久化）+ `ControlEngine.update`，下一帧生效 |
| 控制默认关闭 | `controlEnabled = false`、`continuousSend = false` |
| 只保留最新控制结果 | 回包与推理同一帧产生，天然不排队 |
| 前台亮屏运行 | `isIdleTimerDisabled = true`，进入后台主动释放端口并提示 |
| 不做横屏键鼠 / 自动开火 | 已删除 `Sources/Control` 旧键鼠模块，协议里没有开火字段 |
| 无 Mac 出 unsigned IPA | `ios-build.yml`，`CODE_SIGNING_ALLOWED=NO` + `Payload` 打包 |

## 验证状态（重要）

本机能验证的部分都跑过：

- ✅ 协议编解码：`swiftc` 编译 + 运行自测，覆盖
  旧格式（22+24N）与 fmt=5（22+24N+40）编解码、`"CTRL"` 位置、截断包拒绝
- ✅ 控制算法：中心目标 dx/dy=0、20px 误差 × kp0.5 = 10、死区、限幅、
  最高置信度 / 最近准星 / 只锁头 / 最低置信度、控制关闭无位移、手动脉冲
- ✅ 参数 JSON：持久化、缺字段回落、越界值 `sanitized()` 夹紧
- ✅ 320/416 双边长：320 模式拒收 416 帧、416 模式拒收 320 帧、416 空间下 dx 计算与限幅正确、回包结构不变
- ✅ `tools/verify_protocol.py --selftest` 通过
- ⚠️ **Xcode 编译与真机推理未在本机验证**（容器无 macOS/Xcode/真机），由 Actions
  `macos-latest` 验证；`swiftc -typecheck` 已覆盖所有纯 Foundation 逻辑文件
- ⚠️ Android 端本轮未改动，仍按旧协议；要拿控制结果需改成 `fmt=5`（见 `docs/PROTOCOL.md` 第 8 节）

## 当前结论（以真实模型为准）

1. 真实 ONNX 是 **YOLO26 端到端导出**：输出 `[1,300,6]`（`x1,y1,x2,y2,score,class_id`），
   `YoloPostprocessor` 同时兼容 `1x2100x14/13`，9 类 / conf 0.25 / NMS 0.45
2. Core ML 转换被 `GatherElements` 阻断且不能改结构，因此可用产物是 **ORT 版 IPA**，
   原版 ONNX 在运行时由用户导入（8~10ms 稳态）
3. ORT 不走 CocoaPods（上游 CDN 404/证书问题），改用 NuGet 官方 xcframework 静态链接
