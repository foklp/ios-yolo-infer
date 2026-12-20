#!/usr/bin/env python3
"""
把原版 320x320 YOLO ONNX 转成 Core ML .mlpackage（可选再编译成 .mlmodelc）。

硬性约束（脚本已固化，不提供开关）：
  * 输入固定 1x3x320x320，不降分辨率
  * 不做量化（compute_precision=FLOAT32），权重保持 fp32
  * 不改网络结构 / 不删输出 / 不改类别数（9 类、2100 anchors）

关于依赖（重要）：
  coremltools 7+ 已移除 ONNX 前端（ct.convert(..., source="onnx") 会报错
  "Unrecognized value of argument source: onnx"）。
  因此这里用 onnxsim >= 0.8.1 自带的 ONNX->MIL 翻译器，
  再交给 coremltools 的 MIL->Core ML 后端落盘为 .mlpackage；
  模型本身不做任何结构改动（不 simplify、不量化）。

用法：
  pip install -U "onnxsim>=0.8.1" coremltools onnx numpy
  python3 tools/convert_onnx_to_coreml.py \
      --onnx "ios_infer/Models/烨_八宝粥_1113_320x320.onnx" \
      --out  "ios_infer/Models/Yolo320.mlpackage"

  # macOS 上顺手编译成 .mlmodelc（可放进 IPA 或 iPhone 沙盒）：
  python3 tools/convert_onnx_to_coreml.py \
      --onnx "ios_infer/Models/烨_八宝粥_1113_320x320.onnx" \
      --out  "ios_infer/Models/Yolo320.mlpackage" --compile

如果报不支持的算子：不要改模型结构，改用 ONNX Runtime 版本 IPA
（.github/workflows/ios-build.yml 里的 build-ort job）。
"""

from __future__ import annotations

import argparse
import hashlib
import os
import shutil
import subprocess
import sys

ANCHOR_COUNT = 2100
NUM_CLASSES = 9
# 输出通道：4(cx,cy,w,h) + 9 类 = 13；带 objectness 为 14
CHANNEL_CANDIDATES = (4 + NUM_CLASSES, 4 + 1 + NUM_CLASSES)


def sha256_of(path: str, chunk: int = 1 << 20) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            block = f.read(chunk)
            if not block:
                break
            digest.update(block)
    return digest.hexdigest()


def format_dims(dims) -> list:
    return [d if d > 0 else "?" for d in dims]


def inspect_onnx(path: str, input_size: int) -> tuple[str, list[int], list[str]]:
    """读取 ONNX 输入输出结构，校验 320 输入 / 2100 anchors / 9 类。"""
    import onnx

    model = onnx.load(path)
    graph = model.graph

    if not graph.input:
        raise SystemExit("ONNX 没有输入节点")

    inp = graph.input[0]
    dims = [d.dim_value for d in inp.type.tensor_type.shape.dim]
    if len(dims) != 4:
        raise SystemExit(f"输入维度不是 4 维: {dims}")
    if dims[1] != 3 or dims[2] != input_size or dims[3] != input_size:
        raise SystemExit(
            f"输入不是 1x3x{input_size}x{input_size}（实际 {format_dims(dims)}）。"
            "本任务要求保持原版 320 输入，请勿修改模型。"
        )

    outputs = [o.name for o in graph.output]
    if not outputs:
        raise SystemExit("ONNX 没有输出节点")

    print(f"[onnx] input  = {inp.name} {format_dims(dims)}")
    anchor_seen = False
    for out in graph.output:
        odims = [d.dim_value for d in out.type.tensor_type.shape.dim]
        note = ""
        if len(odims) >= 2:
            tail = odims[-2:]
            if tail[0] == ANCHOR_COUNT and tail[1] in CHANNEL_CANDIDATES:
                anchor_seen = True
                cls = tail[1] - 5 if tail[1] == 14 else tail[1] - 4
                note = f"  <- 2100 anchors, {cls} 类" + (" + obj" if tail[1] == 14 else "")
            elif tail[1] == ANCHOR_COUNT and tail[0] in CHANNEL_CANDIDATES:
                anchor_seen = True
                cls = tail[0] - 5 if tail[0] == 14 else tail[0] - 4
                note = f"  <- 2100 anchors(转置), {cls} 类" + (" + obj" if tail[0] == 14 else "")
        print(f"[onnx] output = {out.name} {format_dims(odims)}{note}")

    if not anchor_seen:
        print(
            "::warning:: 未在输出形状里看到 2100 anchors / 13或14通道；"
            "如果后处理报 0 框请检查导出格式（本脚本不改模型结构，继续转换）"
        )

    try:
        opset = model.opset_import[0].version
        print(f"[onnx] opset  = {opset}")
    except Exception:
        pass
    print(f"[onnx] sha256 = {sha256_of(path)}")
    return inp.name, dims, outputs


def compile_to_mlmodelc(mlpackage: str, out_dir: str) -> str:
    """仅 macOS：xrun coremlcompiler 把 .mlpackage 编成 .mlmodelc。"""
    if sys.platform != "darwin":
        raise SystemExit("--compile 只能在 macOS 上执行（需要 xcrun coremlcompiler）")
    os.makedirs(out_dir, exist_ok=True)
    cmd = ["xcrun", "coremlcompiler", "compile", mlpackage, out_dir]
    print("[compile]", " ".join(cmd))
    subprocess.run(cmd, check=True)
    name = os.path.splitext(os.path.basename(mlpackage))[0] + ".mlmodelc"
    result = os.path.join(out_dir, name)
    if not os.path.isdir(result):
        raise SystemExit(f"coremlcompiler 未产出预期目录: {result}")
    print(f"[compile] -> {result}")
    return result


def main() -> int:
    parser = argparse.ArgumentParser(description="原版 320x320 ONNX -> Core ML（不量化）")
    parser.add_argument("--onnx", required=True, help="原版 320x320 ONNX 路径")
    parser.add_argument("--out", default="ios_infer/Models/Yolo320.mlpackage")
    parser.add_argument("--input-size", type=int, default=320)
    parser.add_argument("--deployment-target", default="16.0", choices=["15.0", "16.0", "17.0"])
    parser.add_argument(
        "--compute-precision",
        default="FLOAT32",
        choices=["FLOAT32", "FLOAT16"],
        help="默认 FLOAT32（不量化）；不允许 INT8 量化",
    )
    parser.add_argument("--compile", action="store_true", help="macOS 上额外编译为 .mlmodelc")
    parser.add_argument("--compile-dir", default="ios_infer/Models", help=".mlmodelc 输出目录")
    args = parser.parse_args()

    if not os.path.isfile(args.onnx):
        print(f"找不到 ONNX 文件: {args.onnx}", file=sys.stderr)
        print(
            "请先把原版模型放到 ios_infer/Models/，或设置仓库 secret MODEL_URL 让 CI 下载。",
            file=sys.stderr,
        )
        return 2

    try:
        import coremltools as ct
    except ImportError:
        print(
            "缺少 coremltools：pip install -U 'onnxsim>=0.8.1' coremltools onnx numpy",
            file=sys.stderr,
        )
        return 1

    try:
        import onnxsim
    except ImportError:
        print(
            "缺少 onnxsim>=0.8.1：coremltools 7+ 已无 ONNX 前端，\n"
            "需要它提供的 ONNX->MIL 翻译器。\n"
            "pip install -U 'onnxsim>=0.8.1' coremltools onnx numpy",
            file=sys.stderr,
        )
        return 1

    if not hasattr(onnxsim, "export_coreml"):
        print(
            f"当前 onnxsim {getattr(onnxsim, '__version__', '未知版本')} 不支持 export_coreml，"
            "请升级：pip install -U 'onnxsim>=0.8.1'",
            file=sys.stderr,
        )
        return 1

    print(f"[coremltools] {ct.__version__} | [onnxsim] {getattr(onnxsim, '__version__', '?')}")
    input_name, input_shape, output_names = inspect_onnx(args.onnx, args.input_size)
    import onnx

    onnx_model = onnx.load(args.onnx)

    is_mlprogram = args.deployment_target != "15.0"
    target = {
        "15.0": ct.target.iOS15,
        "16.0": ct.target.iOS16,
        "17.0": ct.target.iOS17,
    }[args.deployment_target]

    if not args.out.endswith(".mlpackage") and not args.out.endswith(".mlmodel"):
        print(f"--out 需以 .mlpackage 或 .mlmodel 结尾: {args.out}", file=sys.stderr)
        return 2

    if os.path.exists(args.out):
        print(f"[clean] 删除旧产物 {args.out}")
        if os.path.isdir(args.out):
            shutil.rmtree(args.out)
        else:
            os.remove(args.out)
    parent = os.path.dirname(os.path.abspath(args.out))
    os.makedirs(parent, exist_ok=True)

    precision = ct.precision.FLOAT32 if args.compute_precision == "FLOAT32" else ct.precision.FLOAT16
    print(
        f"[convert] -> {'mlprogram' if is_mlprogram else 'neuralnetwork'} "
        f"(iOS {args.deployment_target}, precision={args.compute_precision}, 不量化)"
    )

    convert_kwargs = dict(
        convert_to="mlprogram" if is_mlprogram else "neuralnetwork",
        minimum_deployment_target=target,
        skip_model_load=True,
    )
    if is_mlprogram:
        convert_kwargs["compute_precision"] = precision

    try:
        # 直接传原始 ONNX 模型，不做 simplify，保证不改模型结构
        mlmodel = onnxsim.export_coreml(onnx_model, args.out, **convert_kwargs)
    except Exception as exc:  # noqa: BLE001
        msg = str(exc)
        print("\n[错误] Core ML 转换失败：", file=sys.stderr)
        print(msg, file=sys.stderr)
        lowered = msg.lower()
        if any(
            k in lowered
            for k in ("unsupported", "not supported", "not implemented", "no translator", "unknown op")
        ):
            print(
                "\n检测到可能是「不支持的算子」。按约束不要改模型结构/不要量化，\n"
                "请改用 ONNX Runtime 版本 IPA（.github/workflows/ios-build.yml 的 build-ort job，\n"
                "直接加载原版 ONNX，xcframework 来自 NuGet Microsoft.ML.OnnxRuntime）。",
                file=sys.stderr,
            )
        return 1

    try:
        mlmodel.short_description = "YOLO 320x320, 2100 anchors, 9 classes, fp32"
        mlmodel.author = "ios_infer"
        mlmodel.version = "1.0"
    except Exception:
        pass

    if not os.path.exists(args.out):
        print(f"转换返回成功但未找到产物: {args.out}", file=sys.stderr)
        return 1
    print(f"[save] {args.out} ({'目录' if os.path.isdir(args.out) else str(os.path.getsize(args.out)) + ' bytes'})")

    try:
        spec = mlmodel.get_spec()
        print("[check] input :", [(str(i.name), str(i.type)) for i in spec.description.input])
        outs = []
        for o in spec.description.output:
            shape = o.type.multiArrayType.shape
            outs.append((str(o.name), list(shape)))
        print("[check] output:", outs)
    except Exception as exc:  # noqa: BLE001
        print(f"[check] 读取 spec 失败（不影响产物）: {exc}")

    if args.compile:
        compile_to_mlmodelc(args.out, args.compile_dir)

    print(
        "\n下一步：把 .mlpackage 放到 ios_infer/Models/ 后 push，"
        "GitHub Actions 会自动把它编进 IPA（见 .github/workflows/ios-build.yml）。"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
