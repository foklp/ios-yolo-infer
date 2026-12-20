# 模型放置目录

App 启动时会在 Bundle 里自动扫描模型，**不需要改代码**：

- ONNX Runtime 构建（`project-ort.yml`）：找 `*.onnx`
- Core ML 构建（`project.yml`）：找 `*.mlmodelc`

## 1. 原版 ONNX（推荐，ORT 构建）

把原始文件原样放进来，**不要改名后重新导出、不要量化**：

```
ios_infer/Models/烨_八宝粥_1113_320x320.onnx     # 81.6MB, fp32, 320x320, 2100 anchors, 9 类
```

两种入库方式（81.6MB 超过 GitHub 单文件建议值，别直接 `git add`）：

```bash
# A. Git LFS
git lfs track "ios_infer/Models/*.onnx"
git add .gitattributes
git add -f "ios_infer/Models/烨_八宝粥_1113_320x320.onnx"

# B. 不入库，交给 CI 下载（推荐，仓库更轻）
#    GitHub 仓库 Settings -> Secrets and variables -> Actions -> New secret
#    名称 MODEL_URL，值 = 可直接 curl 的直链
```

## 2. Core ML（备选，无需任何 pod）

```bash
pip install onnx coremltools
python3 tools/convert_onnx_to_coreml.py \
  --onnx "ios_infer/Models/烨_八宝粥_1113_320x320.onnx" \
  --out  "ios_infer/Models/Yolo320.mlpackage"
```

`tools/convert_onnx_to_coreml.py` 固定 `--input-shape 1,3,320,320`、不量化、不裁剪类别数。
Xcode 构建时会自动把 `.mlpackage` 编译成 `.mlmodelc` 打进 App。
