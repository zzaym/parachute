# Contributing to Parachute

Use macOS 15 or later with a Swift 6 toolchain. CI uses Xcode 26.2 on macOS 15.

```bash
swift build -c release
.build/release/cua-e2e-test --unit-test
.build/release/cua-e2e-test --benchmark-pr-stage1
```

These checks can run without screen recording permission or model downloads. For changes that affect live capture, verify a local packaged app with the [installed-app test](README.md#verify-the-installed-release). Report the macOS version, architecture, display setup, and capture mode you tested.

Keep changes focused and add regression coverage for behavior changes. Use synthetic values in bug reports, screenshots, clips, and test fixtures. For suspected vulnerabilities or exposure of private data, follow the [security reporting instructions](SECURITY.md).

## Repository layout

- `Sources/ParachuteCore`: Detection rules, OCR/Accessibility extractors, redaction engine, controller, and optional ONNX runtime wrapper. `ActionFirewall` and `WindowBlacklistEngine` also live here for library/test use, though they are not currently exposed in the menu bar app.
- `Sources/ParachuteApp`: Native macOS menu bar UI, Screen Recording setup panel, and custom rules editor.
- `Sources/CONNXRuntime`: Minimal C shim and vendored MIT-licensed ONNX Runtime headers (loaded only in local source builds when enabled).
- `Sources/CUAE2ETest`: Standalone unit tests, deterministic Stage 1 precision/recall audits, benchmarks, and live ScreenCaptureKit verification commands.
