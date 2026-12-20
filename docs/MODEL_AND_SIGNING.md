# 模型放置与签名安装

## 1. 模型放置路径（源文件）

App 启动时自动扫描，**不需要改代码**，查找顺序：**Bundle 根目录 → 沙盒 Documents**。

| 构建 | 找什么 | 源文件放哪里 |
|------|--------|--------------|
| Core ML（`project.yml`） | `*.mlmodelc` | 由 `Yolo320.mlpackage` 用 `xcrun coremlcompiler compile` 编译得到 |
| ORT（`project-ort.yml`，当前可用） | `*.onnx` | `ios_infer/Models/_._1113_320x320.onnx` |

真实模型信息（来自 ONNX metadata，已核对）：

- 文件名：仓库 Release `model-v1` 的资产 `_._1113_320x320.onnx`（81,620,280 字节 ≈ 77.8 MiB）
  - sha256 `bf78e2ede0db26afd3170e22ec64e0b29e35585f93a9e21bfe5fd8bfc028af51`
  - GitHub 上传时中文名被替换为 `_._`；脚本按 `*1113_320x320.onnx` 匹配，不用手改
- 输入：`images` `1x3x320x320` float32
- 输出：`output0` `[1,300,6]`，每行 `x1,y1,x2,y2,score,class_id`，坐标已在 320 像素空间
  - Ultralytics YOLO26m，`task=detect`、`imgsz=320`、`end2end=True`，9 类
  - 模型内部已做 2100 anchors（40²+20²+10²）+ 9 类 + 端到端筛选，外部无需再按 2100 行解码
- 后处理：`YoloPostprocessor` **同时兼容** `[1,N,6]` end2end 输出与经典 `1x2100x13/14` 输出，
  统一做 conf 0.25、NMS 0.45（类别内抑制）——见 `Sources/Protocol/YoloPostprocessor.swift`
- 硬性约束不变：**不量化、不降分辨率、不改模型结构**

### 1.1 CI 自动下载（GitHub Release）

`.github/scripts/fetch_model.sh` 按以下优先级获取模型：

1. `ios_infer/Models/*.onnx` 已存在
2. Secret `MODEL_URL`（直链）
3. GitHub Release：tag `model-v1` → 资产 `_._1113_320x320.onnx`
   （通过 GitHub API 解析资产 URL，自动兼容 `__1113_320x320.onnx` / 中文名等写法）

```bash
# 本地模拟 CI 下载（需要 token 可读仓库）
GITHUB_TOKEN=<token> bash .github/scripts/fetch_model.sh ios_infer/Models
```

## 2. ONNX -> Core ML 转换（重要：coremltools 7+ 已移除 ONNX 前端）

当前 `coremltools`（8.x / 9.x）执行 `ct.convert(..., source="onnx")` 会直接报：

```
Unrecognized value of argument "source": onnx. It must be one of ["auto", "tensorflow", "pytorch", "milinternal"].
```

所以 `tools/convert_onnx_to_coreml.py` 改用 **onnxsim >= 0.8.1 自带的 ONNX→MIL 翻译器**，
再交给 **coremltools 的 MIL→Core ML 后端** 落盘为 `.mlpackage`；模型本身不 simplify、不量化、不改结构。

```bash
# 需要 Python 3.11 / 3.12（coremltools 无 3.13/3.14 wheel 时请用 venv）
python3.12 -m venv .venv-model
.venv-model/bin/pip install -U pip
.venv-model/bin/pip install -U "onnxsim>=0.8.1" "coremltools>=8,<10" onnx numpy

.venv-model/bin/python tools/convert_onnx_to_coreml.py \
  --onnx "ios_infer/Models/_._1113_320x320.onnx" \
  --out  "ios_infer/Models/Yolo320.mlpackage"

# macOS 上额外编译成 .mlmodelc（Linux 容器里没有 coremlcompiler，必须在 Mac / CI 上做）：
.venv-model/bin/python tools/convert_onnx_to_coreml.py \
  --onnx "ios_infer/Models/_._1113_320x320.onnx" \
  --out  "ios_infer/Models/Yolo320.mlpackage" --compile
```

脚本会打印并校验：

- 输入必须是 `1,3,320,320`
- 输出若为 `[1,2100,14]` / `[1,2100,13]`（或转置）会标出 `2100 anchors, 9 类`；
  若为 `[1,N,6]`（如本模型 `[1,300,6]`）则按 end2end 输出交给 `YoloPostprocessor`
- 已用同形状合成 ONNX 在本机（Linux，coremltools 8.3 + onnxsim 0.8.1）实际跑通转换

### 2.1 真实模型遇到不支持的算子（已实测）

对 Release 里的 `_._1113_320x320.onnx` 实际转换失败：

```
ONNX op 'GatherElements' is not supported in Core ML
```

模型是 YOLO26 端到端导出（内部含 TopK / GatherElements / Mod 等），按约束**不改模型结构、不量化**，
因此改用 **ONNX Runtime 版本 IPA**：直接加载原版 ONNX，通过 NuGet 的 iOS xcframework 链接，
在 App 内优先尝试 Core ML EP（失败自动退回 CPU），输出 `[1,300,6]` 由 `YoloPostprocessor` 解码。

- `build-ort` job 已改为 **NuGet `Microsoft.ML.OnnxRuntime` 1.31.0** 的
  `runtimes/ios/native/onnxruntime.xcframework.zip` + 头文件，不再走 CocoaPods
  （CocoaPods 源 `download.onnxruntime.ai/pod-archive-onnxruntime-c-*.zip` 当前 404/证书不匹配）
- `project-ort.yml` 通过 `framework: Vendor/onnxruntime/onnxruntime.xcframework` 静态链接，
  `HEADER_SEARCH_PATHS` 指向 `Vendor/onnxruntime/include`
- 若 Core ML EP 建图失败，`ORTEngineCore.mm` 会自动重试纯 CPU 会话

## 3. CI 生成的 unsigned IPA 流程

`.github/workflows/ios-build.yml` 四个 job：

| Job | Runner | 产物 | 说明 |
|-----|--------|------|------|
| `convert-coreml` | ubuntu-latest | artifact `yolo320-mlpackage`（有产出时） | 下载 ONNX → onnxsim+coremltools 转 `.mlpackage`；失败不阻塞 |
| `build-coreml` | macos-latest | artifact `YoloInfer-CoreML-unsigned`（+ `yolo320-mlmodelc`） | 没模型时产出 Echo-only IPA |
| `build-ort` | macos-latest | artifact `YoloInfer-ORT-unsigned` | **可用模型版**：NuGet xcframework + 注入 `Payload/YoloInfer.app/_._1113_320x320.onnx` |
| `summary` | ubuntu-latest | — | 汇总自签说明 |

`Payload` 结构（ORT 版，带模型）：

```
Payload/YoloInfer.app/
├── YoloInfer                         # arm64
├── Info.plist
├── _._1113_320x320.onnx              # 原版 81.6MB 模型（不量化、不改结构）
└── PkgInfo
```

## 4. 模型放进 IPA（手工注入，适用于已有 IPA 或无 CI 时）

```bash
mkdir -p work && unzip -q YoloInfer-ORT-unsigned.ipa -d work

# ORT：原版 ONNX 直接拷到 .app 根目录
cp "_._1113_320x320.onnx" work/Payload/YoloInfer.app/
ls work/Payload/YoloInfer.app/          # 应看到 _._1113_320x320.onnx

# Core ML（若你已自行转出 mlpackage，需要 macOS 的 xcrun）：
# xcrun coremlcompiler compile Yolo320.mlpackage work/Payload/YoloInfer.app/
# ls work/Payload/YoloInfer.app/        # 应看到 Yolo320.mlmodelc

cd work
zip -qry ../YoloInfer-with-model-unsigned.ipa Payload
cd ..
```

然后按第 6 节重签安装。**不要**直接把 `.mlpackage` 拷进 `.app`（App 只找 `.mlmodelc`）。

## 5. 模型放进 iPhone 沙盒（无需重签 IPA）

新版 App 会先找 Bundle，再找沙盒 Documents。沙盒路径：

```
/var/mobile/Containers/Data/Application/<App-UUID>/Documents/_._1113_320x320.onnx  # ORT 版（当前可用）
/var/mobile/Containers/Data/Application/<App-UUID>/Documents/Yolo320.mlmodelc      # Core ML（若已转换）
```

（Bundle 路径是 `/var/containers/Bundle/Application/<UUID>/YoloInfer.app/`，只读且受签名校验，
要改它只能重打 IPA 再重签。）

推荐用 `ifuse` 挂载 Documents：

```bash
brew install libimobiledevice ifuse
mkdir -p /tmp/iphone-docs

# ORT 版 App（bundle id = com.yolo.inferserver.ort）
ifuse --documents com.yolo.inferserver.ort /tmp/iphone-docs
cp "_._1113_320x320.onnx" /tmp/iphone-docs/
umount /tmp/iphone-docs   # Linux 上是 fusermount -u；macOS 上是 umount

# Core ML 版（若已转换，bundle id = com.yolo.inferserver）
# ifuse --documents com.yolo.inferserver /tmp/iphone-docs
# cp -R Yolo320.mlmodelc /tmp/iphone-docs/
```

然后在 iPhone 上**杀进程重开 App**（模型只在启动时加载）。面板「引擎」一行会从
`未加载模型` 变成 `ONNX Runtime (Core ML EP)` / `ONNX Runtime (CPU)` / `Core ML` 并显示模型文件名。

> 说明：只有用新版代码重新构建的 IPA 才会查 Documents；旧版 IPA 只查 Bundle。
> 如果 `ifuse` 不可用，也可以把模型解压到手机后用文件 App 放到 App 的 Documents
> （需要 App 暴露文件共享时才可见，当前未开启 `UIFileSharingEnabled`，所以优先 ifuse）。

## 6. 自签安装（iPhone 14 Pro / iOS 16+）

### 6.1 免费 Apple ID 方案（7 天有效期）

1. 下载 `YoloInfer-ORT-unsigned.ipa`（带原版模型，推荐）；只验证链路可下 `YoloInfer-CoreML-unsigned.ipa`（Echo-only）
2. 用 **Sideloadly**（Windows/macOS）拖入 `.ipa`，填 Apple ID，Start
3. 手机 `设置 -> 通用 -> VPN与设备管理` 信任描述文件
4. 或用 **AltStore / SideStore**，到期重签；免费账号最多 3 个自签 App

### 6.2 已有付费/企业证书

1. 准备 `.p12` + `.mobileprovision`
2. **Feather / ESign / i4Tools** 导入证书 + 描述文件，选 IPA，签名安装
3. `mobileprovision` 的 Bundle ID 必须匹配：默认 Core ML 版 `com.yolo.inferserver`，ORT 版 `com.yolo.inferserver.ort`；
   冲突时改 `project.yml` / `project-ort.yml` 的 `PRODUCT_BUNDLE_IDENTIFIER` 重新构建

### 6.3 TrollStore（仅限受支持系统版本）

IPA 直接丢给 TrollStore 安装，永久签名不掉签。

## 7. 首次启动必做

1. 允许 **本地网络** 权限（`NSLocalNetworkUsageDescription`），拒绝会收不到包
2. 保持前台亮屏：App 内已设 `isIdleTimerDisabled`，进入后台 iOS 会挂起 socket
3. iPhone 开个人热点：网关 `172.20.10.1`，手机通常是 `172.20.10.2`，面板「本机 IP」会显示

## 8. 已知限制

- 未签名 IPA 必须重签才能装；免费证书 7 天过期
- iOS 后台不保活：锁屏/切后台即停服（符合「前台亮屏运行」约束）
- 本模型（YOLO26 end2end）含 `GatherElements`，Core ML 转换失败；可用产物是 **ORT 版 IPA**
- ORT 通过 NuGet `Microsoft.ML.OnnxRuntime` 的 `onnxruntime.xcframework` 静态链接（1.31.0），
  不依赖 CocoaPods；二进制较大（App 启动加载 77.8MB 模型可能需要几秒）
- Core ML 转换依赖 `onnxsim>=0.8.1`（coremltools 7+ 无 ONNX 前端）；PyPI 官方源才有 0.8.1
- 模型未内置时 IPA 只有 ~145KB 且只能跑 Echo / 验证 RTT
