# 模型放置与签名安装

## 1. 模型放置路径

App 启动时自动扫描 Bundle，**不需要改代码**：

| 构建 | 找什么 | 放哪里 |
|------|--------|--------|
| ORT（`project-ort.yml`） | `*.onnx` | `ios_infer/Models/烨_八宝粥_1113_320x320.onnx` |
| Core ML（`project.yml`） | `*.mlmodelc`（由 `.mlpackage` 编译而来） | `ios_infer/Models/Yolo320.mlpackage` |

硬性约束与代码一致：

- 输入 **1x3x320x320**，fp32，**不量化、不降分辨率、不改结构**
- 输出 2100 anchors（40² + 20² + 10²），9 类
- 后处理：conf 0.25，NMS 0.45，类别内抑制 —— 见 `Sources/Protocol/YoloPostprocessor.swift`

### 1.1 ONNX 入库的两种方式

81.6MB 超过 GitHub 单文件建议值，别直接 `git add`：

```bash
# A) Git LFS
git lfs track "ios_infer/Models/*.onnx"
git add .gitattributes
git add -f "ios_infer/Models/烨_八宝粥_1113_320x320.onnx"

# B) 不入库，CI 下载（推荐）
#    Settings -> Secrets and variables -> Actions -> New repository secret
#    MODEL_URL = 可 curl 的直链
```

`ios-build.yml` 两个 job 都会先跑 `Prepare model`：有 `MODEL_URL` 就下载，否则用仓库内已有文件，
都没有则打一条 `::warning::` 并继续（产出的 IPA 只能跑 Echo）。

### 1.2 Core ML 路线（不需要任何 pod）

```bash
pip install coremltools onnx numpy
python3 tools/convert_onnx_to_coreml.py \
  --onnx "ios_infer/Models/烨_八宝粥_1113_320x320.onnx" \
  --out  "ios_infer/Models/Yolo320.mlpackage"
```

脚本固化 `1x3x320x320` / `compute_precision=FLOAT32`（不量化）/ `mlprogram`(iOS16+)。
Xcode 构建时把 `.mlpackage` 自动编译成 `.mlmodelc`，`CoreMLEngine` 用 `computeUnits = .all`
（Neural Engine 优先，具体调度由系统决定）。

## 2. ORT 还是 Core ML

| | ONNX Runtime | Core ML |
|---|---|---|
| 依赖 | CocoaPods `onnxruntime-c` | 无 |
| 模型 | 原版 81.6MB ONNX 直接吃 | 需先转 mlpackage |
| 加速 | 尝试 Core ML EP，失败退回 CPU/XNNPACK | ANE/GPU 由系统调度 |
| 风险 | pod 版本/头文件路径可能不匹配 | 转换算子支持面 |

因此 `ios-build.yml` 里 **Core ML job 是保底**，ORT job 用 `continue-on-error: true`，
两个 artifact 都上传，谁成功用谁。

### 2.1 确认 Core ML EP 是否真的启用

`ORTEngineCore.mm` 有两条路径：

- 编译期：`__has_include(<coreml_provider_factory.h>)` 命中就直接调
  `OrtSessionOptionsAppendExecutionProvider_CoreML`
- 否则：`dlsym` 探测 `OrtSessionOptionsAppendExecutionProvider_CoreML` 符号，存在才挂

日志与面板表现：

- 成功 → `[ORT] 已启用 Core ML Execution Provider`，面板引擎名 `ONNX Runtime (Core ML EP)`
- 不含 EP → `[ORT] 该 onnxruntime 构建不含 Core ML EP，使用 CPU`，面板 `ONNX Runtime (CPU)`

看日志：Xcode 控制台，或 `log stream --predicate 'process == "YoloInfer"'`。
如果 pod 版本不带 EP，优先走 Core ML 路线（保证能跑，ANE 由系统调度）。

## 3. 编译产物

CI 产出（Actions -> 运行记录 -> Artifacts）：

- `YoloInfer-CoreML-unsigned` → `YoloInfer-CoreML-unsigned.ipa`
- `YoloInfer-ORT-unsigned` → `YoloInfer-ORT-unsigned.ipa`

IPA 结构就是 `Payload/YoloInfer.app`，**未签名**（`CODE_SIGNING_ALLOWED=NO`），
所以不需要付费开发者账号，但安装时必须用自己的证书重签。

## 4. 自签安装（iPhone 14 Pro / iOS 16+）

### 4.1 免费 Apple ID 方案（7 天有效期）

1. 下载 IPA 到电脑
2. 用 **Sideloadly**（Windows/macOS）：
   - 拖入 `.ipa`，填 Apple ID，点 Start（会向 Apple 申请免费的 7 天描述文件）
   - 手机 `设置 -> 通用 -> VPN与设备管理` 信任该开发者证书
3. 用 **AltStore / SideStore**：同理由电脑端 AltServer 安装，到期重签
4. 设备数限制：免费账号同时最多 3 个自签 App、每 App 最多 3 个 Bundle ID

### 4.2 已有付费/企业证书

1. 准备 `.p12` + `.mobileprovision`
2. **Feather / ESign / i4Tools**：导入证书 + 描述文件，选 IPA，签名安装
3. 注意 `mobileprovision` 里的 `application-identifier` 必须与 App 的 Bundle ID 匹配：
   默认是 `com.yolo.inferserver`（ORT 版 `com.yolo.inferserver.ort`）。
   冲突时改 `project.yml` 的 `PRODUCT_BUNDLE_IDENTIFIER` 重新出包。

### 4.3 TrollStore（仅限受支持系统版本）

直接把 IPA 丢给 TrollStore 安装，永久签名不掉签，无需证书。

## 5. 首次启动必做

1. 允许 **本地网络** 权限（`NSLocalNetworkUsageDescription`），拒绝会收不到任何包
2. `设置 -> 显示与亮度 -> 自动锁定` 建议设为「永不」；App 内已设 `isIdleTimerDisabled`，
   但进入后台 iOS 会挂起 socket，所以必须**前台亮屏**（面板日志会记录「已进入后台」）
3. iPhone 开个人热点：网关 `172.20.10.1`，iPhone 自己通常是 `172.20.10.2`，
   面板「本机 IP」显示的就是平板该连的地址

## 6. 已知限制

- 未签名 IPA 不能直接双击安装，必须重签
- 免费证书 7 天过期，重签后 App 数据保留
- iOS 后台不保活：锁屏/切后台即停服（设计如此，符合「前台亮屏运行」的约束）
- 81.6MB 模型让 IPA 涨到约 85MB，artifact 下载会慢一些
- ORT 版本依赖 CocoaPods 上的 `onnxruntime-c` 版本与头文件布局；失败时用 Core ML 版本兜底
