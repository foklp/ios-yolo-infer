#!/usr/bin/env bash
# 获取原版 320x320 ONNX（不转换、不改结构）到指定目录。
#
# 优先级：
#   1. 目标目录里已有 *.onnx（例如本地手工放置 / LFS）
#   2. 环境变量 MODEL_URL（Secret，直链）
#   3. GitHub Release 资产：
#        仓库 GITHUB_REPOSITORY（默认 foklp/ios-yolo-infer）
#        tag  MODEL_RELEASE_TAG（默认 model-v1）
#        asset MODEL_ASSET（默认 _._1113_320x320.onnx；会按 *1113_320x320.onnx 模糊匹配，
#              因为 GitHub 上传时中文可能被替换，用户侧也可能写作 __1113_320x320.onnx）
#
# 用法：bash .github/scripts/fetch_model.sh [ios_infer/Models]
set -euo pipefail

DEST_DIR="${1:-ios_infer/Models}"
REPO="${GITHUB_REPOSITORY:-foklp/ios-yolo-infer}"
TAG="${MODEL_RELEASE_TAG:-model-v1}"
ASSET="${MODEL_ASSET:-_._1113_320x320.onnx}"
TOKEN="${GITHUB_TOKEN:-${GH_TOKEN:-}}"

mkdir -p "$DEST_DIR"

if ls "$DEST_DIR"/*.onnx >/dev/null 2>&1; then
  echo "[fetch] 已有 ONNX，跳过下载："
  ls -lh "$DEST_DIR"/*.onnx
  exit 0
fi

download() {
  local url="$1" out="$2" accept="$3"
  echo "[fetch] downloading $url"
  echo "        -> $out"
  if [ -n "$TOKEN" ]; then
    curl -fL --retry 3 --retry-delay 2 --connect-timeout 30 --max-time 900 \
      -H "Authorization: Bearer ${TOKEN}" \
      -H "Accept: ${accept}" \
      -o "$out" "$url"
  else
    curl -fL --retry 3 --retry-delay 2 --connect-timeout 30 --max-time 900 \
      -H "Accept: ${accept}" \
      -o "$out" "$url"
  fi
}

if [ -n "${MODEL_URL:-}" ]; then
  OUT="$DEST_DIR/${MODEL_NAME:-$ASSET}"
  echo "[fetch] 使用 MODEL_URL 下载 -> $OUT"
  download "$MODEL_URL" "$OUT" "application/octet-stream"
else
  echo "[fetch] 查找 GitHub Release: repo=${REPO} tag=${TAG} asset=${ASSET}"
  API_URL="https://api.github.com/repos/${REPO}/releases/tags/${TAG}"
  API_JSON="$(curl -fsSL --retry 2 --max-time 60 \
    -H "Accept: application/vnd.github+json" \
    -H "User-Agent: ios-yolo-infer-ci" \
    ${TOKEN:+-H "Authorization: Bearer ${TOKEN}"} \
    "$API_URL" 2>/dev/null || true)"

  RESOLVED=""
  if [ -n "$API_JSON" ]; then
    RESOLVED="$(printf '%s' "$API_JSON" | python3 -c '
import json, sys
preferred = sys.argv[1]
try:
    release = json.load(sys.stdin)
except Exception as exc:
    print(f"[fetch] release JSON 解析失败: {exc}", file=sys.stderr)
    raise SystemExit(0)
assets = release.get("assets") or []
print("[fetch] release assets: " + ", ".join(a.get("name", "?") for a in assets), file=sys.stderr)
def pick(pred):
    return next((a for a in assets if pred(a.get("name", ""))), None)
asset = (
    pick(lambda n: n == preferred)
    or pick(lambda n: n.endswith("1113_320x320.onnx"))
    or pick(lambda n: "320x320" in n and n.endswith(".onnx"))
)
if asset and asset.get("url"):
    print(asset["name"])
    print("application/octet-stream")
    print(asset["url"])
' "$ASSET")"
  fi

  if [ -n "$RESOLVED" ]; then
    ASSET_NAME="$(printf '%s\n' "$RESOLVED" | sed -n '1p')"
    ACCEPT="$(printf '%s\n' "$RESOLVED" | sed -n '2p')"
    ASSET_URL="$(printf '%s\n' "$RESOLVED" | sed -n '3p')"
    OUT="$DEST_DIR/$ASSET_NAME"
    download "$ASSET_URL" "$OUT" "$ACCEPT"
  else
    echo "[fetch] API 未解析到资产，尝试 Release 直链"
    OUT=""
    for name in "$ASSET" "_._1113_320x320.onnx" "__1113_320x320.onnx"; do
      url="https://github.com/${REPO}/releases/download/${TAG}/${name}"
      echo "[fetch] 尝试直链 $url"
      if curl -fL --retry 2 --retry-delay 2 --connect-timeout 30 --max-time 900 \
          -o "$DEST_DIR/$name" "$url"; then
        OUT="$DEST_DIR/$name"
        break
      fi
      rm -f "$DEST_DIR/$name"
    done
    if [ -z "$OUT" ]; then
      echo "[fetch] 无法下载模型：Release ${TAG} 中没有匹配的 320x320 ONNX，且未配置 MODEL_URL" >&2
      exit 1
    fi
  fi
fi

ls -lh "$OUT"
if command -v sha256sum >/dev/null 2>&1; then
  sha256sum "$OUT"
else
  shasum -a 256 "$OUT"
fi
