#!/usr/bin/env python3
"""
把原版 320x320 YOLO ONNX 转成 Core ML .mlpackage。

硬性约束（脚本已固化，不提供开关）：
  * 输入固定 1x3x320x320，不降分辨率
  * 不做量化（compute_precision=FLOAT32，权重保持 fp32）
  * 不改网络结构 / 不删输出 / 不改类别数

用法：
  pip install coremltools onnx numpy
  python3 tools/convert_onnx_to_coreml.py \
      --onnx "ios_infer/Models/烨_八宝粥_1113_320x320.onnx" \
      --out  "ios_infer/Models/Yolo320.mlpackage"

产物放到 ios_infer/Models/ 下即可，Xcode 构建时自动编译进 App。
"""

from __future__ import annotations

import argparse
import sys


def read_onnx_io(path: str, input_size: int):
    import onnx

    model = onnx.load(path)
    graph = model.graph

    inp = graph.input[0]
    dims = [d.dim_value for d in inp.type.tensor_type.shape.dim]
    shape = [d if d > 0 else 1 for d in dims]
    if len(shape) != 4:
        raise SystemExit(f"输入维度不是 4 维: {shape}")
    if shape[1] != 3 or shape[2] != input_size or shape[3] != input_size:
        raise SystemExit(
            f"输入不是 1x3x{input_size}x{input_size}（实际 {shape}）。"
            "本任务要求保持原版 320 输入，请勿修改模型。"
        )

    outputs = [o.name for o in graph.output]
    return inp.name, shape, outputs


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--onnx", required=True, help="原版 320x320 ONNX 路径")
    parser.add_argument("--out", default="ios_infer/Models/Yolo320.mlpackage")
    parser.add_argument("--input-size", type=int, default=320)
    parser.add_argument("--deployment-target", default="16.0", choices=["15.0", "16.0", "17.0"])
    parser.add_argument("--model-name", default="Yolo320")
    args = parser.parse_args()

    try:
        import coremltools as ct
    except ImportError:
        print("缺少 coremltools：pip install coremltools onnx numpy", file=sys.stderr)
        return 1

    input_name, input_shape, output_names = read_onnx_io(args.onnx, args.input_size)
    print(f"[onnx] input={input_name} shape={input_shape}")
    print(f"[onnx] outputs={output_names}")

    is_mlprogram = args.deployment_target != "15.0"
    target = {
        "15.0": ct.target.iOS15,
        "16.0": ct.target.iOS16,
        "17.0": ct.target.iOS17,
    }[args.deployment_target]

    print(f"[convert] -> {'mlprogram' if is_mlprogram else 'neuralnetwork'} (iOS {args.deployment_target})")

    common_kwargs = dict(
        source="onnx",
        inputs=[ct.TensorType(name=input_name, shape=input_shape)],
        minimum_deployment_target=target,
        convert_to="mlprogram" if is_mlprogram else "neuralnetwork",
    )
    if is_mlprogram:
        # 不量化：权重保持 fp32
        common_kwargs["compute_precision"] = ct.precision.FLOAT32

    mlmodel = ct.convert(**common_kwargs)

    spec = mlmodel.get_spec()
    try:
        mlmodel.short_description = "YOLO 320x320, 2100 anchors, 9 classes, fp32"
        mlmodel.author = "ios_infer"
        mlmodel.version = "1.0"
    except Exception:  # pragma: no cover - 元数据失败不影响产物
        pass

    mlmodel.save(args.out)
    print(f"[save] {args.out}")
    print(f"[check] input: {[str(i.name) for i in spec.description.input]}")
    print(f"[check] output: {[str(o.name) for o in spec.description.output]}")

    print(
        "\n下一步：把 .mlpackage 放进 ios_infer/Models/，"
        "然后 push 触发 GitHub Actions 出 unsigned IPA（或本地 xcodegen + xcodebuild）。"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
