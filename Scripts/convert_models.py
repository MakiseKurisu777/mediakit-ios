"""Build the four on-device Real-ESRGAN models from pinned upstream weights."""

import hashlib
import importlib.util
import os
import sys
import urllib.request
from pathlib import Path

import coremltools as ct
import torch


WORK = Path(sys.argv[1]).resolve()
TILE = 256
UPSTREAM = (
    "https://raw.githubusercontent.com/hanxiao/real-esrgan-coreml/"
    "15ab3bf80a577cecb93bb2b7ed48711ba7d894d5/convert.py"
)
UPSTREAM_SHA = "152404e3021958c6e51edcde9fd17f2757ccf15f0e0d4e5c485495fd852b4af4"
VARIANTS = {
    "PhotoDetail": ("x4plus", "4fa0d38905f75ac06eb49a7951b426670021be3018265fd191d2125df9d682f1"),
    "PhotoFast": ("general", "8dc7edb9ac80ccdc30c3a5dca6616509367f05fbc184ad95b731f05bece96292"),
    "AnimeDetail": ("anime_6B", "f872d837d3c90ed2e05227bed711af5671a6fd1c9f7d7e91c911a61f155e99da"),
    "AnimeFast": ("animevideo", "b8a8376811077954d82ca3fcf476f1ac3da3e8a68a4f4d71363008000a18b75d"),
}


def verified_file(url, path, sha256):
    if path.is_file() and hashlib.file_digest(path.open("rb"), "sha256").hexdigest() == sha256:
        return path
    temp = path.with_suffix(".download")
    urllib.request.urlretrieve(url, temp)
    with temp.open("rb") as stream:
        if hashlib.file_digest(stream, "sha256").hexdigest() != sha256:
            raise ValueError(f"Checksum mismatch for {path.name}")
    os.replace(temp, path)
    return path


class ImageOutput(torch.nn.Module):
    def __init__(self, network):
        super().__init__()
        self.network = network

    def forward(self, image):
        return self.network(image).clamp(0.0, 1.0) * 255.0


def main():
    WORK.mkdir(parents=True, exist_ok=True)
    source = verified_file(UPSTREAM, WORK / "upstream_convert.py", UPSTREAM_SHA)
    spec = importlib.util.spec_from_file_location("upstream_convert", source)
    upstream = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(upstream)
    torch.set_num_threads(min(4, os.cpu_count() or 1))
    for name, (variant, digest) in VARIANTS.items():
        print(f"Converting {name} ({variant})", flush=True)
        config = upstream.MODEL_CONFIGS[variant].copy()
        architecture = config.pop("arch")
        url = config.pop("url")
        weights = verified_file(url, WORK / (config.pop("pth_stem") + ".pth"), digest)
        make_network = upstream.build_torch_rrdb if architecture == "rrdb" else upstream.build_torch_srvgg
        network = make_network(**config)
        checkpoint = torch.load(weights, map_location="cpu", weights_only=True)
        network.load_state_dict(checkpoint.get("params_ema", checkpoint.get("params", checkpoint)))
        example = torch.rand(1, 3, TILE, TILE)
        with torch.inference_mode():
            traced = torch.jit.trace(ImageOutput(network).eval(), example, check_trace=False)
        model = ct.convert(
            traced,
            inputs=[ct.ImageType(name="image", shape=example.shape, scale=1 / 255.0, color_layout=ct.colorlayout.RGB)],
            outputs=[ct.ImageType(name="upscaled", color_layout=ct.colorlayout.RGB)],
            minimum_deployment_target=ct.target.iOS18,
            compute_precision=ct.precision.FLOAT16,
            skip_model_load=True,
        )
        model.author = "Xintao Wang et al. (Real-ESRGAN)"
        model.license = "BSD 3-Clause"
        model.save(WORK / f"{name}.mlpackage")


if __name__ == "__main__":
    main()
