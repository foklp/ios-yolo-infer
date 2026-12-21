# 模型放置目录

**模型不随 IPA 分发**：用户在 App 内点「导入模型」选本地 `.onnx`，
App 会把它复制到沙盒 `Documents/models/current.onnx` 并自动重载引擎。

启动时的查找顺序（`Sources/Inference/InferenceEngine.swift`）：

1. `Documents/models/current.onnx`（App 内导入的，推荐）
2. App Bundle 根目录 / `Models/` 子目录（CI 已不再注入，仅历史兼容）
3. `Documents/` 根目录（历史兼容）

输入边长支持 **320 或 416**：导入后到「模型」区把「输入边长」切到与模型一致的值。
硬性约束：fp32、**不量化、不改结构**；平板端必须按同一个边长裁 ROI 并在协议里声明。

## 真实模型（Release `model-v1`）

- 资产名：`_._1113_320x320.onnx`（GitHub 上传时中文名被替换，原名 `烨_八宝粥_1113_320x320.onnx`）
- 大小 / sha256：81,620,280 字节（≈77.8 MiB）/
  `bf78e2ede0db26afd3170e22ec64e0b29e35585f93a9e21bfe5fd8bfc028af51`
- 输入：`images` `1x3x320x320` fp32
- 输出：`output0` `[1,300,6]`（`x1,y1,x2,y2,score,class_id`，320 像素空间）
  - YOLO26m，`task=detect`、`imgsz=320`、`end2end=True`，9 类
  - 模型内部已完成 2100 anchors（40²+20²+10²）+ 9 类 + 端到端筛选
  - `YoloPostprocessor` 同时兼容 `[1,N,6]` 与经典 `1x2100x13/14`，统一 conf 0.25 / NMS 0.45

## 自动下载（CI 使用）

```bash
GITHUB_TOKEN=<token> bash .github/scripts/fetch_model.sh ios_infer/Models
# 优先级：已有 .onnx -> MODEL_URL -> GitHub Release model-v1 资产
# 下载后文件：ios_infer/Models/_._1113_320x320.onnx（被 .gitignore 忽略，不入库）
```

## Core ML 转换状态（已实测）

```bash
python3.12 -m venv .venv-model
.venv-model/bin/pip install -U "onnxsim>=0.8.1" "coremltools>=8,<10" onnx numpy
.venv-model/bin/python tools/convert_onnx_to_coreml.py \
  --onnx "ios_infer/Models/_._1113_320x320.onnx" \
  --out  "ios_infer/Models/Yolo320.mlpackage"
```

真实模型在此步骤失败：`ONNX op 'GatherElements' is not supported in Core ML`。
按约束不改模型结构/不量化，因此使用 **ONNX Runtime 版本 IPA**（`YoloInfer-ORT-unsigned`），
原版 `.onnx` 直接打进 `Payload/YoloInfer.app/`。详见 `docs/MODEL_AND_SIGNING.md`。
