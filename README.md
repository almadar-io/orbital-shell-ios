<div align="center">

# orbital-shell-ios

**The native iOS shell: generates an Xcode project from a compiled Orbital program, its UI Rasm drawn natively on the GPU (Metal).**

[![CI](https://github.com/almadar-io/orbital-shell-ios/actions/workflows/ci.yml/badge.svg)](https://github.com/almadar-io/orbital-shell-ios/actions/workflows/ci.yml) [![License: FSL-1.1-ALv2](https://img.shields.io/badge/license-FSL--1.1--ALv2-blue)](LICENSE)

</div>

<p align="center"><sub>Part of <a href="https://github.com/almadar-io/orb"><b>Orb</b></a>: a programming language of composable state machines. <a href="https://orb.almadar.io">orb.almadar.io</a></sub></p>

The iOS shell turns a compiled Orbital program into an iOS app project whose UI is Rasm, drawn natively on the GPU through `orbital-canvas`; that is its only renderer (the SwiftUI renderer pack was archived on 2026-12-05). It copies the native template and links the prebuilt native GPU library, which carries the Almadar kernel and canvas.

## Where this fits

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/almadar-io/orb/main/static/img/readme/architecture/orbital-shell-ios-dark.svg">
  <img src="https://raw.githubusercontent.com/almadar-io/orb/main/static/img/readme/architecture/orbital-shell-ios-light.svg" width="100%" alt="Where orbital-shell-ios sits in the Almadar architecture">
</picture>

| Upstream (this repo depends on) | Downstream (depends on this repo) |
|---|---|
| [orbital-core](https://github.com/almadar-io/orbital-core): IR, evaluator and kernel (`orbital-core-base`, `orbital-core-eval`) | [orbital-cli](https://github.com/almadar-io/orbital-cli): the `orb` binary, which runs this shell as `orb-shell-ios` for `orb compile --shell ios` |
| [orbital-canvas](https://github.com/almadar-io/orbital-canvas): 2D/3D render primitives |  |
| [orbital-ffi](https://github.com/almadar-io/orbital-ffi): the C ABI library the generated app links (dev-dependency here) |  |

## Quick start

Build the native GPU bundle once from the `orbital-rust` workspace, then generate and build the app:

```bash
make ios-native-gpu-bundle      # in orbital-rust: target/native-gpu/ios/
ORBITAL_NATIVE_GPU_LIB_DIR=<orbital-rust>/target/native-gpu orb compile <program.orb> --shell ios -o <out-dir>
cd <out-dir> && ./orb-build.sh
```

`--backend-url <url>` points the app at a server instead of its embedded kernel.

## How `orb compile --shell ios` uses it

`orb` runs the `orb-shell-ios` program. It needs the resolved program, copies `renderers/native/template`, writes the program, the language data and `native-host.json`, and links the library from a bundle whose `manifest.json` (contract, shell version, feature set, SHA-256) `orbital-core` checks.

## Layout

| Path | Contents |
|---|---|
| `src/` | The crate: the native GPU project writer and the `orb-shell-ios` program |
| `renderers/native/` | The native contract, the Xcode app template and the host crate the bundle builds |
| `tests/device-bench/` | The kernel benchmark rows on a device, over the FFI |

## Development

The crate reads the Almadar language data (patterns, operators, themes, vocabularies) from the installed npm packages, so install those first (this is the CI recipe):

```bash
npm install --no-save --no-package-lock @almadar/core@^10 @almadar/std@^16 @almadar/lolo-ar@^1 @almadar/lolo-sl@^1
cargo test
```

Open gaps are tracked in [Almadar_Gaps.md](Almadar_Gaps.md). Work on `main`; never create a feature branch.


## Docs

- [Orb documentation](https://orb.almadar.io/docs): the language, the `orb` CLI and how the pieces fit

## License

[Functional Source License 1.1, Apache 2.0 future license](LICENSE) (FSL-1.1-ALv2): free for any use except a competing product or service; each release becomes Apache 2.0 two years after it ships.
