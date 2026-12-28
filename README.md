# Parachute

Parachute is a local macOS menu bar app that masks detected English secrets and personal information in captures of the **whole composited display**. Parachute runs Vision OCR and deterministic rules on your Mac, and shows the redacted view by default.

![Parachute whole-display capture demo using synthetic data: Standby unprotected, Ready with in-place placeholders, a newly appearing GitHub token masked live, and window movement while protected.](docs/assets/demo.gif)

*Real ScreenCaptureKit whole-display captures on Apple Silicon (macOS 27.0) with synthetic developer and billing windows (no real secrets); crossfade transitions connect the four captured states.*

Coverage is limited to that display capture path. App- and window-only capture can omit the Parachute overlay. Direct Accessibility reads, clipboard and file access, and protected system UI are outside this coverage. Detection is best effort and starts when the menu bar reports **Ready** for the display.

## What it does

- **Screen redaction across displays** draws a redacted frame with placeholders such as `[OPENAI_KEY_1]` or `[SSN_1]` on each active extended display. The menu reports **Preparing** before the first redacted frame, **Ready** once all displays are covered, **Partial coverage** when only some are covered, and **Unavailable** when none can be covered.
- **Standby mode** stops all capture streams and returns the displays to native rendering and normal macOS notification banners.
- **Two-stage local PII detection**:
  - **Deterministic rules + OCR / Accessibility**: Fast local matching for API keys and secrets (OpenAI, Anthropic, AWS, Azure, GitHub, Stripe, JWT, DB/HTTPS auth URIs, PEM keys), payment/banking numbers (credit cards with Luhn + BIN check, IBAN, ABA routing, checking/brokerage/retirement accounts, CVV), government and identity IDs (SSN, EIN, ITIN, passport MRZ, driver's license, health ID), contact info, OTPs, and contextual passwords. Reads Accessibility text where available and uses Apple Vision `.accurate` OCR (`en-US`) for bitmaps, canvases, and moving windows.
  - **Optional AI model for local source builds (`AI Privacy Model`)**: Runs `knowledgator/gliner-pii-base-v1.0` (INT8 ONNX on CPU via `libonnxruntime.dylib`) in-process for open-vocabulary entities like salaries, client names, or addresses defined in your rules.

## Install on macOS

The bundle targets macOS 15 or newer, and CI builds and runs deterministic tests on macOS 15. Live screen-capture verification has only been performed on Apple Silicon (`arm64`) running macOS 27.0 (`26A428`); earlier macOS versions and Intel (`x86_64`) Macs have not yet been verified live.

1. Open the disk image and drag **Parachute** to **Applications**. Open it from Applications.
2. Choose **Open System Settings** on the setup panel. In **Privacy & Security → Screen & System Audio Recording**, drag the Parachute row from the setup panel into the list if the system accepts it, or use **+** to select `/Applications/Parachute.app`. If Parachute is listed, turn on its switch. Choose **Quit & Reopen** if macOS offers it, or click **Reopen** in the setup panel after turning the switch on. Use **Set Up Screen Recording…** from the menu bar to return to setup later. [Apple’s Screen Recording settings guide](https://support.apple.com/guide/mac-help/control-access-screen-system-audio-recording-mchld6aa7d23/mac)
3. Optionally enable Parachute under **Privacy & Security → Accessibility** for faster native text extraction. Screen Shield can also run with Vision OCR alone.

On first launch, Parachute prepares the local Vision OCR model before turning on Screen Shield. You can use your desktop during setup. If preparation takes more than a few seconds, the menu bar panel opens with a **Set Up Later** option. To resume, choose **Turn On Screen Shield**. If macOS asks to allow direct screen access, choose **Allow** to continue. Wait for **Ready** before starting a whole-display recording. [First-launch permission and startup details](docs/building.md#first-launch)

### Check your capture in 10 seconds

1. Open a blank TextEdit document on a desktop with no real secrets. Paste these synthetic values.

   ```text
   Customer SSN: 123-45-6789
   OPENAI_API_KEY=sk-proj-9876543210XYZ
   ```

2. Turn on **Screen Shield** and wait for **Ready**. Press **Shift–Command–5** and select **Record Entire Screen** on the display with TextEdit, or select whole-display capture in the app you intend to use.
3. Record a few seconds, then play it back. Check that both sample values are replaced with placeholders. For a comparison using only the synthetic document, record once in **Standby** and once with the shield on. Stop the recording before going back to any real data.

## Build the app

Run on macOS with the Swift 6 toolchain from Xcode or Command Line Tools:

```bash
git clone https://github.com/zzaym/parachute.git
cd parachute
./scripts/package-macos.sh
```

The latest successful local build is available at `.build/dist/latest-local/Parachute.app`. The script also prints the exact paths to this build’s `.app` and disk image. The [build guide](docs/building.md) covers bundle assembly, signed artifacts, and why each **Parachute Local** preview has a separate Bundle ID.

### Build a public download

See the [Developer ID packaging commands](docs/building.md#build-a-public-download) and the [maintainer release guide](docs/releasing.md) for notarization and download verification.

## Optional: Enable the Local AI Model

Stage 1 rules and OCR work out of the box. The **AI Privacy Model** is available in local source builds and starts off. Official Developer ID downloads keep Hardened Runtime library validation enabled and do not load external ONNX Runtime libraries. The menu identifies the AI model as **Local Preview Only** in those builds.

To enable `AI Privacy Model`, install `onnxruntime` and download `knowledgator/gliner-pii-base-v1.0`:

```bash
# 1. Install ONNX Runtime
brew install onnxruntime

# 2. Download the quantized GLiNER PII model (~197 MB) and tokenizer
MODEL_DIR="$HOME/Library/Application Support/Parachute/models/gliner-pii-base-v1.0"
mkdir -p "$MODEL_DIR/onnx"
curl -L "https://huggingface.co/knowledgator/gliner-pii-base-v1.0/resolve/main/onnx/model_quint8.onnx" -o "$MODEL_DIR/onnx/model_quint8.onnx"
curl -L "https://huggingface.co/knowledgator/gliner-pii-base-v1.0/resolve/main/tokenizer.json" -o "$MODEL_DIR/tokenizer.json"
curl -L "https://huggingface.co/knowledgator/gliner-pii-base-v1.0/resolve/main/gliner_config.json" -o "$MODEL_DIR/gliner_config.json"
```

If you store them elsewhere, Parachute also checks:
- `PARACHUTE_ORT_DYLIB` or `~/Library/Application Support/Parachute/lib/libonnxruntime.dylib` or Homebrew (`/opt/homebrew/opt/onnxruntime/lib/libonnxruntime.dylib`, `/usr/local/opt/onnxruntime/lib/libonnxruntime.dylib`)
- `PARACHUTE_ONNX_MODEL_DIR` or `~/.cache/huggingface/hub/models--knowledgator--gliner-pii-base-v1.0/snapshots/`

Earlier local previews used `PIISHIELD_ORT_DYLIB`, `PIISHIELD_ONNX_MODEL_DIR`, and `~/Library/Application Support/PIIShield/`. The old Application Support path remains a fallback, while environment variables now use the `PARACHUTE_` prefix.

## Configuration (`~/.config/parachute/rules.json`)

Stop any screen sharing before editing sensitive rules. Open **Edit Custom Rules…** from the menu bar to edit JSON and apply it with **Save Rules**. The editor opens in Standby. If Screen Shield is active, the menu panel shows **Switch to Standby and Edit** and **Cancel**. Invalid JSON or regular expressions are reported and the last valid rules stay active. External saves are picked up while Screen Shield is running. On first use, Parachute copies an existing `~/.config/piishield/rules.json` if the new path is empty. The original file stays on disk.

Example:

```json
{
  "prompt": "Hide 'Project Titan', Helios Engine, client companies, and salary figures",
  "keywords": [
    "internal-codename"
  ],
  "regexRules": [
    {
      "category": "TICKET",
      "pattern": "SEC-\\d{4,6}"
    }
  ],
  "aiLabels": [
    "bank account number",
    "dob"
  ],
  "aiThreshold": 0.6
}
```

### Fields

- **`prompt`**: Plain-English rule compiled locally into exact keywords (quoted phrases like `'Project Titan'` or capitalized multi-word names like `Helios Engine`) and AI entity labels (supports phrases involving client companies, organizations, salaries, revenue/pricing, project codenames, medical conditions, person names, street addresses, passwords, dates of birth, usernames, bank accounts, and government IDs).
- **`keywords`**: Case-insensitive exact strings masked as `[CUSTOM_N]`.
- **`regexRules`**: Custom `{ "category": "...", "pattern": "..." }` regular expressions.
- **`aiLabels`**: Entity labels sent to the local AI model. Defaults to `["bank account number", "dob"]` (strictly validated by date and bank-account structure to avoid false positives on code, bookmarks, and documentation; `"password"`, `"name"`, and `"street address"` are opt-in via `prompt` or `aiLabels`). Set `"aiLabels": []` if you only want deterministic Stage 1 rules.
- **`aiThreshold`**: Confidence threshold clamped between `0.30` and `0.95` (default `0.60`).

## Notes & Known Limitations

- **Notifications while `Screen Shield` is ON**: macOS treats any active `ScreenCaptureKit` stream as screen sharing and suppresses notification banners by default (**System Settings → Notifications → Allow notifications when mirroring or sharing the display**). When `Screen Shield` is ON and macOS is muting notifications, the panel displays a clickable `Banners muted by macOS sharing` link to that setting. Turning `Screen Shield` off enters Standby and restores normal notifications immediately.
- **See Original Text** is opt-in on the built-in display of Apple Silicon Macs running macOS 27.0. The original view uses direct Metal presentation and [macOS’s legacy window-sharing setting](https://developer.apple.com/documentation/appkit/nswindow/sharingtype-swift.enum/none). With the option on, the tested native region screenshot, ScreenCaptureKit screenshot, and ongoing whole-display stream showed the redacted view. Verify the capture path you plan to use. External displays show the redacted view.
- **Protected system UI**: Touch ID, Apple Pay, Keychain sheets, TCC permission prompts, and Lock Screen dialogs sit above normal third-party window levels and cannot be covered by screen overlays.
- **Coverage can stop** during a permission change or app exit. ScreenCaptureKit connection interruptions retry automatically. Stop sharing if the menu remains Unavailable after the retries. The recorder check exercises the supplied fixtures at its configured sampling rate.
- **Companion overlays** are opt-in. Launch with `PARACHUTE_COMPANION_OVERLAY_BUNDLE_IDS` set to a comma-separated list of trusted companion app bundle IDs to exclude their on-screen high-layer overlays from Parachute’s capture. Ordinary windows stay in the capture.

## Development & Tests

The tests and benchmarks in [`Sources/CUAE2ETest`](Sources/CUAE2ETest) compile as `cua-e2e-test` and run with the Swift Command Line Tools.

```bash
swift build -c release
.build/release/cua-e2e-test --unit-test           # rule, OCR, engine, and coverage state assertions
.build/release/cua-e2e-test --benchmark-pr-stage1 # strict full-span audit without a model
.build/release/cua-e2e-test --benchmark-pr        # the same audit with the optional model
.build/release/cua-e2e-test --benchmark-configs   # 9-profile threshold & config matrix
.build/release/cua-e2e-test --benchmark-batch     # ONNX batch chunk determinism & latency check
```

GitHub Actions runs the build, unit tests, and Stage 1 audit. See the [contribution guide](CONTRIBUTING.md) for the local workflow. The live verification commands require Screen Recording access. Pause other running Parachute instances before the tests so the independent observer can establish a baseline. The full GUI E2E suite writes local screenshots under the ignored `artifacts/` directory.

```bash
.build/release/cua-e2e-test --verify-shield-standby
.build/release/cua-e2e-test --verify-multi-display   # checks captured transition frames on two or more extended displays
.build/release/cua-e2e-test --verify-original-view-screenshot  # checks live Metal output and independent whole-display captures
.build/release/cua-e2e-test --verify-display-lifecycle  # checks Vision warmup, stream recovery, failure rollback and sleep recovery
```

### Verify the installed release

Use a clean test desktop with synthetic data. Open the final DMG, drag Parachute to Applications, grant Screen Recording and quit the app. Grant Screen Recording to the terminal running the independent observer, then run:

```bash
.build/release/cua-e2e-test --verify-app /Applications/Parachute.app
```

The observer uses ScreenCaptureKit whole-display capture on the main display, cropped to the fixture and its drag path at up to 10 FPS. It checks all five baseline values and audits buffered frames for exposed values once protection begins. It allows up to 60 seconds for a cold launch and checks for both OpenAI key and SSN placeholders in the first accepted redacted frame and after the fixture moves. It also checks that original text returns in a new frame after the app exits. It prints checked frames and raw samples before the first observed cover. Run the menu-bar check above to exercise Standby and resume on the installed bundle, and the lifecycle command to verify that coverage updates before a failed stream finishes teardown. Record the app build, macOS version, display, status, and frame observations. The results apply to the sampled frames and the tested capture path.

## License

Parachute's code uses Apache-2.0. The vendored ONNX Runtime headers retain their MIT license. [Project license](LICENSE) · [Third-party notices](THIRD_PARTY_NOTICES)

## Security

Use private reporting for suspected vulnerabilities. The security policy explains what to include and how to request a private contact. [Security policy](SECURITY.md)
