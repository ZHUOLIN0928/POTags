#!/usr/bin/env bash
set -euo pipefail

BACKEND_DIR="$(cd "$(dirname "$0")/.." && pwd)"
MODEL_DIR="${POTAGS_MODEL_DIR:-$BACKEND_DIR/resources/models}"
mkdir -p "$MODEL_DIR"

fetch_model() {
  local filename="$1"
  local url="$2"
  local expected_sha256="$3"
  local target="$MODEL_DIR/$filename"
  local temporary="$target.download"
  local actual_sha256=""

  if [[ -f "$target" ]]; then
    actual_sha256="$(shasum -a 256 "$target" | awk '{print $1}')"
  fi
  if [[ "$actual_sha256" == "$expected_sha256" ]]; then
    return
  fi

  curl --fail --location --retry 3 --output "$temporary" "$url"
  actual_sha256="$(shasum -a 256 "$temporary" | awk '{print $1}')"
  if [[ "$actual_sha256" != "$expected_sha256" ]]; then
    echo "模型校验失败: $filename" >&2
    return 1
  fi
  mv "$temporary" "$target"
}

fetch_model "object_detection_yolox_2022nov.onnx" \
  "https://media.githubusercontent.com/media/opencv/opencv_zoo/main/models/object_detection_yolox/object_detection_yolox_2022nov.onnx" \
  "c5c2d13e59ae883e6af3b45daea64af4833a4951c92d116ec270d9ddbe998063"
fetch_model "face_detection_yunet_2023mar.onnx" \
  "https://media.githubusercontent.com/media/opencv/opencv_zoo/main/models/face_detection_yunet/face_detection_yunet_2023mar.onnx" \
  "8f2383e4dd3cfbb4553ea8718107fc0423210dc964f9f4280604804ed2552fa4"
fetch_model "face_recognition_sface_2021dec.onnx" \
  "https://media.githubusercontent.com/media/opencv/opencv_zoo/main/models/face_recognition_sface/face_recognition_sface_2021dec.onnx" \
  "0ba9fbfa01b5270c96627c4ef784da859931e02f04419c829e83484087c34e79"

if [[ "${1:-}" == "--with-siglip2" ]]; then
  mkdir -p "$MODEL_DIR/siglip2"
  for pair in \
    "vision_model_int8.onnx|onnx/vision_model_int8.onnx" \
    "text_model_int8.onnx|onnx/text_model_int8.onnx" \
    "tokenizer.json|tokenizer.json" \
    "preprocessor_config.json|preprocessor_config.json"; do
    local_name="${pair%%|*}"
    remote_path="${pair##*|}"
    target="$MODEL_DIR/siglip2/$local_name"
    if [[ ! -s "$target" ]]; then
      curl --fail --location --retry 3 --output "$target.download" \
        "https://huggingface.co/onnx-community/siglip2-base-patch16-224-ONNX/resolve/main/$remote_path"
      mv "$target.download" "$target"
    fi
  done
  echo "SigLIP2 语义模型已就绪: $MODEL_DIR/siglip2"
fi

if [[ "${1:-}" == "--with-nsfw" || "${2:-}" == "--with-nsfw" || "${1:-}" == "--all" ]]; then
  mkdir -p "$MODEL_DIR/nsfw"
  target="$MODEL_DIR/nsfw/nsfw_vit_int8.onnx"
  if [[ ! -s "$target" ]]; then
    curl --fail --location --retry 3 --output "$target.download" \
      "https://huggingface.co/onnx-community/nsfw_image_detection-ONNX/resolve/main/onnx/model_int8.onnx"
    mv "$target.download" "$target"
  fi
  echo "Falconsai NSFW INT8 专用分类模型已就绪: $target"
fi

echo "模型已就绪: $MODEL_DIR"
