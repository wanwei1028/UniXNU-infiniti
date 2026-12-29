# xMetal on OnePlus 15

This source snapshot contains the board's Metal client implementation, the Adreno
submission transport, Metal shaders, and host test sources. The device version
is built for the SM8850 Adreno A840 and iOS 27.0.1 (24A446).

## Host checks

Use macOS with Xcode's iOS 27 SDK and Metal 4.1 tools. The host scripts use the
local `UniXNU` checkout for the Adreno client and `UniXNU-sm8850-common` for
GPU definitions. Run the transport and SDK entry checks from the board root.

```sh
python3 scripts/check-xMetal.py \
  --framework ../UniXNU \
  --soc ../UniXNU-sm8850-common \
  --out ../.cache/xmetal-host/24A446/check

python3 scripts/check-xMetal-entry.py \
  --framework ../UniXNU \
  --soc ../UniXNU-sm8850-common \
  --out ../.cache/xmetal-host/24A446/entry
```

Both commands passed with the Xcode 27.3 SDKs. The transport tests use a
sanitized host channel and build and inspect arm64e iOS readback executables.
The entry test audits the compiled declarations and symbols for its selected
SDK classes. Physical A840 execution and full Metal protocol coverage are
separate checks.

The full graphics checks use the xMetal compiler from `UniXNU-sm8850-common`.
Pass a verified compiler build directory as `--compiler` and keep that directory
separate from the host check output. The `--apple-reference` option includes
reference work on the Mac's Metal GPU.

Surface imports that require exact write-combined mode or writable cache
coherence use the board's GPU mapping extensions. The corresponding kernel
driver must support those flags for these imports to succeed.

## Test inputs

The repository carries shader and fixture-generator source. For the ML check,
install `coremltools` 9.0 and use Xcode's `metal-package-builder` to generate
the optional packages into a new local directory.

```sh
python3 drivers/xMetal/tests/ml/generate.py --out /path/to/ml-fixtures
```

Supply that directory as `--ml-fixtures` to the host check. Three additional
render test cases run when a compatible local fixture is present in the
generated `metal-fixtures/iphoneos` directory. The expected names are
`wave3-render.metallib`, `wave3-render-descriptors.metallib` and
`optional-null-texture.metallib`. Each test reports a skip when its fixture is
unavailable.

Optional comparisons against system shaders take paths to locally authorized
files. The host scripts generate shaders and transient fixtures under the
requested output directory. Device recordings, system binaries, firmware,
deployment tooling and secure-mode telemetry tests are outside this source
snapshot.
