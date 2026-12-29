#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Rebuild the small Apple ML packages with coremltools 9.0 and metal-package-builder.

Run with --out pointing to a new fixture directory. The default checks the
committed models in a temporary directory without overwriting the originals.
"""
import argparse
import subprocess
import tempfile
from pathlib import Path

import coremltools as ct
from coremltools.converters.mil import Builder as mb
from coremltools.converters.mil.mil import types


def tiny():
    @mb.program(input_specs=[mb.TensorSpec(shape=(1, 4), dtype=types.fp32)], opset_version=ct.target.iOS18)
    def graph(x):
        linear = mb.linear(x=x, weight=[[1., 2., 3., 4.], [4., 1., 2., 3.]], bias=[1., -1.])
        return mb.relu(x=linear, name="result")

    return graph


def broadcast(dtype):
    inputs = [mb.TensorSpec(shape=shape, dtype=dtype) for shape in ((1, 2, 3), (3,))]

    @mb.program(input_specs=inputs, opset_version=ct.target.iOS18)
    def graph(addLeft, addRight):
        return (mb.add(x=addLeft, y=addRight, name="third"),
                mb.mul(x=addLeft, y=addRight, name="fourth"))

    return graph


def grid(dtype):
    # The two singleton axes expand in different operands. Neither side
    # alone has the output shape, and the second input has lower rank.
    inputs = [mb.TensorSpec(shape=shape, dtype=dtype) for shape in ((2, 1, 3), (4, 1))]

    @mb.program(input_specs=inputs, opset_version=ct.target.iOS18)
    def graph(gridLeft, gridRight):
        return (mb.add(x=gridLeft, y=gridRight, name="sumGrid"),
                mb.mul(x=gridLeft, y=gridRight, name="productGrid"),
                mb.sub(x=gridLeft, y=gridRight, name="differenceGrid"),
                mb.real_div(x=gridLeft, y=gridRight, name="quotientGrid"),
                mb.maximum(x=gridLeft, y=gridRight, name="maxGrid"),
                mb.minimum(x=gridLeft, y=gridRight, name="minGrid"),
                mb.abs(x=gridLeft, name="magnitude"),
                mb.square(x=gridLeft, name="squared"),
                mb.sqrt(x=gridRight, name="root"),
                mb.floor(x=gridLeft, name="lower"),
                mb.ceil(x=gridLeft, name="upper"),
                mb.round(x=gridLeft, name="rounded"),
                mb.sign(x=gridLeft, name="polarity"))

    return graph


def math_graph(dtype):
    @mb.program(input_specs=[mb.TensorSpec(shape=(2, 3, 4), dtype=dtype)], opset_version=ct.target.iOS18)
    def graph(samples):
        return (mb.exp(x=samples, name="exponential"),
                mb.log(x=samples, epsilon=0., name="naturalLog"),
                mb.reduce_sum(x=samples, axes=[1], keep_dims=True, name="rowSum"),
                mb.reduce_mean(x=samples, axes=[2], keep_dims=True, name="channelMean"),
                mb.reduce_sum(x=samples, axes=[0, 2], keep_dims=True, name="windowSum"),
                mb.reduce_mean(x=samples, axes=[0, 2], keep_dims=True, name="windowMean"))

    return graph


def activation(dtype):
    @mb.program(input_specs=[mb.TensorSpec(shape=(2, 3, 4), dtype=dtype)], opset_version=ct.target.iOS18)
    def graph(features):
        return (mb.reduce_min(x=features, axes=[1], keep_dims=True, name="minimumRow"),
                mb.reduce_max(x=features, axes=[0, 2], keep_dims=True, name="maximumWindow"),
                mb.reduce_prod(x=features, axes=[2], keep_dims=True, name="productChannel"),
                mb.tanh(x=features, name="hyperbolic"),
                mb.sigmoid(x=features, name="logistic"),
                mb.rsqrt(x=mb.abs(x=features), epsilon=0., name="inverseRoot"),
                mb.inverse(x=features, epsilon=0., name="reciprocal"))

    return graph


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--builder", type=Path, help="Path to Apple's metal-package-builder")
    parser.add_argument("--out", type=Path, help="Create packages here instead of verifying them")
    args = parser.parse_args()
    command = [args.builder] if args.builder else ["xcrun", "metal-package-builder"]
    if args.out:
        args.out.mkdir(parents=True)
    with tempfile.TemporaryDirectory() as tmp:
        for name in ("Tiny", "fp16", "fp32", "grid16", "grid32", "math16", "math32",
                     "activation16", "activation32"):
            half = name.endswith("16")
            dtype = types.fp16 if half else types.fp32
            graph = (tiny() if name == "Tiny" else math_graph(dtype) if name.startswith("math")
                     else activation(dtype) if name.startswith("activation")
                     else grid(dtype) if name.startswith("grid") else broadcast(dtype))
            model = ct.convert(graph, convert_to="mlprogram", minimum_deployment_target=ct.target.iOS18,
                               compute_precision=ct.precision.FLOAT16 if half else ct.precision.FLOAT32,
                               skip_model_load=True)
            source = Path(tmp) / (name + ".mlpackage")
            target = (args.out or Path(tmp)) / (name + ".mtlpackage")
            model.save(str(source))
            subprocess.run([*command, "-ml", source, "--mtargetos", "macos26.0", "-o", target], check=True)
            if not args.out:
                expected = Path(__file__).parent / target.name
                files = {Path("manifest.json")}
                files.update(Path("library.mpsgraphpackage") / item for item in
                             ("manifest.plist", "original_model_0.mpsgraph", "reflection.fb"))
                for path in (target, expected):
                    if {p.relative_to(path) for p in path.rglob("*") if p.is_file()} != files:
                        raise SystemExit(f"Unexpected package members in {path}")
                for item in sorted(files):
                    if (expected / item).read_bytes() != (target / item).read_bytes():
                        raise SystemExit(f"Package mismatch at {expected / item}")
                print(f"PASS {target.name}")


if __name__ == "__main__":
    main()
