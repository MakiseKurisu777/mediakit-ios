#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

models=(PhotoDetail PhotoFast AnimeDetail AnimeFast)
if [[ "${1:-}" == "--convert" ]]; then
  python3 -m venv .build/coreml-env
  .build/coreml-env/bin/python -m pip install 'coremltools==8.3.0' 'torch==2.5.1' 'numpy==1.26.4'
  .build/coreml-env/bin/python Scripts/convert_models.py .build/models
  exit
fi

for model in "${models[@]}"; do
  test -f ".build/models/$model.mlpackage/Manifest.json"
  xcrun coremlc compile ".build/models/$model.mlpackage" HLSDownload/Models
  test -f "HLSDownload/Models/$model.mlmodelc/metadata.json"
done
