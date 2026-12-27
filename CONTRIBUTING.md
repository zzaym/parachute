# Contributing to Parachute

Use macOS 15 or later with a Swift 6 toolchain. CI uses Xcode 26.2 on macOS 15.

```bash
swift build -c release
.build/release/cua-e2e-test --unit-test
.build/release/cua-e2e-test --benchmark-pr-stage1
```

These checks can run without screen recording permission or model downloads. For changes that affect live capture, verify a local packaged app with the [installed-app test](README.md#verify-the-installed-release). Report the macOS version, architecture, display setup, and capture mode you tested.

Keep changes focused and add regression coverage for behavior changes. Use synthetic values in bug reports, screenshots, clips, and test fixtures. For suspected vulnerabilities or exposure of private data, follow the [security reporting instructions](SECURITY.md).
