# Parachute

Parachute is a local macOS menu bar app that masks detected English secrets and personal information in captures of the **whole composited display**. Parachute runs Vision OCR and deterministic rules on your Mac, and shows the redacted view by default.

Coverage is limited to that display capture path. App- and window-only capture can omit the Parachute overlay. Direct Accessibility reads, clipboard and file access, and protected system UI are outside this coverage. Detection is best effort and starts when the menu bar reports **Ready** for the display.

## What it does

- **Screen redaction across displays** draws a redacted frame with placeholders such as `[OPENAI_KEY_1]` or `[SSN_1]` on each active extended display. The menu reports **Preparing** before the first redacted frame, **Ready** once all displays are covered, **Partial coverage** when only some are covered, and **Unavailable** when none can be covered.
- **Standby mode** stops all capture streams and returns the displays to native rendering and normal macOS notification banners.
- **Two-stage local PII detection**:
  - **Deterministic rules + OCR / Accessibility**: Fast local matching for API keys and secrets (OpenAI, Anthropic, AWS, Azure, GitHub, Stripe, JWT, DB/HTTPS auth URIs, PEM keys), payment/banking numbers (credit cards with Luhn + BIN check, IBAN, ABA routing, checking/brokerage/retirement accounts, CVV), government and identity IDs (SSN, EIN, ITIN, passport MRZ, driver's license, health ID), contact info, OTPs, and contextual passwords. Reads Accessibility text where available and uses Apple Vision `.accurate` OCR (`en-US`) for bitmaps, canvases, and moving windows.
  - **Optional local AI model (`AI Privacy Model`)**: Runs `knowledgator/gliner-pii-base-v1.0` (INT8 ONNX on CPU via `libonnxruntime.dylib`) in-process for open-vocabulary entities like salaries, client names, or addresses defined in your rules.

## Install on macOS

The bundle requires macOS 15 or newer. The preview validation target is Apple Silicon on macOS 27.0. Choose a disk image for your Mac's architecture.

1. Open the disk image and drag **Parachute** to **Applications**. Open it from Applications.
2. Choose **Request Access** on first launch, then enable Parachute in **System Settings → Privacy & Security → Screen & System Audio Recording** and reopen it. Look for the shield icon in the menu bar.
3. Optionally enable Parachute under **Privacy & Security → Accessibility** for faster native text extraction. Screen Shield can also run with Vision OCR alone.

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

The script prints paths to `Parachute.app` and a disk image under `.build/dist/`. By default it builds an ad hoc-signed local preview for your Mac's architecture. Local builds need no Apple Developer account. macOS may ask for screen recording permission again after rebuilding with an ad hoc signature.

### Build a public download

Use a **Developer ID Application** identity and a [notarytool Keychain profile](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow). Keep the bundle ID `io.github.zzaym.parachute` and signing team stable across releases and increment the build number.

```bash
PARACHUTE_SIGN_IDENTITY='Developer ID Application: Your Name (TEAMID)' \
PARACHUTE_NOTARY_PROFILE='Parachute' \
./scripts/package-macos.sh 0.1.0 1
```

The script signs the app with Hardened Runtime, signs and notarizes the disk image, then staples and validates its ticket. Attach the disk image to a draft GitHub prerelease and verify the download before publishing. [Maintainer release guide](docs/releasing.md)

## Optional: Enable the Local AI Model

Stage 1 rules and OCR work out of the box without any model download. The menu's **AI Privacy Model** switch is off on launch. The optional model instructions below are for local builds. Developer ID builds use Hardened Runtime library validation, which may reject an externally installed ONNX Runtime library.

To enable `AI Privacy Model`, install `onnxruntime` and download `knowledgator/gliner-pii-base-v1.0`:

```bash
# 1. Install ONNX Runtime
brew install onnxruntime

# 2. Download the quantized GLiNER PII model (~197 MB) and tokenizer
MODEL_DIR="$HOME/Library/Application Support/PIIShield/models/gliner-pii-base-v1.0"
mkdir -p "$MODEL_DIR/onnx"
curl -L "https://huggingface.co/knowledgator/gliner-pii-base-v1.0/resolve/main/onnx/model_quint8.onnx" -o "$MODEL_DIR/onnx/model_quint8.onnx"
curl -L "https://huggingface.co/knowledgator/gliner-pii-base-v1.0/resolve/main/tokenizer.json" -o "$MODEL_DIR/tokenizer.json"
curl -L "https://huggingface.co/knowledgator/gliner-pii-base-v1.0/resolve/main/gliner_config.json" -o "$MODEL_DIR/gliner_config.json"
```

If you store them elsewhere, Parachute also checks:
- `PIISHIELD_ORT_DYLIB` or `~/Library/Application Support/PIIShield/lib/libonnxruntime.dylib` or Homebrew (`/opt/homebrew/opt/onnxruntime/lib/libonnxruntime.dylib`, `/usr/local/opt/onnxruntime/lib/libonnxruntime.dylib`)
- `PIISHIELD_ONNX_MODEL_DIR` or `~/.cache/huggingface/hub/models--knowledgator--gliner-pii-base-v1.0/snapshots/`

## Configuration (`~/.config/piishield/rules.json`)

Parachute creates `~/.config/piishield/rules.json` on first run and reloads it automatically every 2 seconds when saved (invalid JSON is ignored safely without overwriting your file). You can open it directly from the menu bar panel via **Edit Custom Rules...**.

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
- **See Original Text (Experimental)** is opt-in on the built-in display of Apple Silicon Macs running macOS 27.0. The original frames use [Apple's capture-protected video layer](https://developer.apple.com/documentation/avfoundation/avsamplebufferdisplaylayer/preventscapture) above the redacted view. Verify the result with the whole-display screenshot or recording tool you intend to use. External displays show the redacted view.
- **Protected system UI**: Touch ID, Apple Pay, Keychain sheets, TCC permission prompts, and Lock Screen dialogs sit above normal third-party window levels and cannot be covered by screen overlays.
- **Coverage can stop** during a permission change, capture failure, or app exit. Stop sharing when the menu no longer reports coverage for the display. The recorder check exercises the supplied fixtures at its configured sampling rate.

## Development & Tests

All unit tests, precision/recall benchmarks, threshold matrices, and live `ScreenCaptureKit` / experimental core E2E suites live in [`Sources/CUAE2ETest/main.swift`](Sources/CUAE2ETest/main.swift) and compile as the standalone executable `cua-e2e-test` (this avoids requiring full Xcode `XCTest`/`Testing` frameworks on Command Line Tools-only setups):

```bash
swift build -c release
.build/release/cua-e2e-test --unit-test           # rule, OCR, engine, and coverage state assertions
.build/release/cua-e2e-test --benchmark-pr        # 72 negative + 41 positive strict full-span audit
.build/release/cua-e2e-test --benchmark-configs   # 9-profile threshold & config matrix
.build/release/cua-e2e-test --benchmark-batch     # ONNX batch chunk determinism & latency check
```

The live verification commands require Screen Recording access. Pause other running Parachute instances before the tests so the independent observer can establish a baseline. The full GUI E2E suite writes local screenshots under the ignored `artifacts/` directory.

```bash
.build/release/cua-e2e-test --verify-shield-standby
.build/release/cua-e2e-test --verify-multi-display   # checks captured transition frames on two or more extended displays
.build/release/cua-e2e-test --verify-display-lifecycle  # simulates capture failure and wake
.build/release/cua-e2e-test --verify-original-view-screenshot  # checks the protected overlay with macOS screenshots and ScreenCaptureKit
```

### Verify the installed release

Use a clean test desktop with synthetic data. Open the final DMG, drag Parachute to Applications, grant Screen Recording and quit the app. Grant Screen Recording to the terminal running the independent observer, then run:

```bash
.build/release/cua-e2e-test --verify-app /Applications/Parachute.app
```

The observer uses ScreenCaptureKit whole-display capture on the main display, cropped to the fixture and its drag path at up to 10 FPS. It checks all five baseline values, including both API keys, and audits buffered frames for exposed values once protection begins. It confirms movement from the fixture's position in a frame captured after the drag starts, and checks that original text returns in a new frame after the app exits. It prints checked frames and raw samples before the first observed cover. Run the menu-bar check above to exercise Standby and resume on the installed bundle, and the lifecycle command to verify that coverage updates before a failed stream finishes teardown. Record the app build, macOS version, display, status, and frame observations. The results apply to the sampled frames and the tested capture path.

For the local `0.1.0` build 2 on Apple Silicon (macOS 27.0, build 26A428), 270 regression assertions, the five Standby phases, and simulated capture failure and recovery passed. The independent observer verified the synthetic baseline on the main display with a 10 FPS cap. The remaining installed-app capture phases are pending the app's Screen Recording grant.

## License

Parachute's code uses Apache-2.0. The vendored ONNX Runtime headers retain their MIT license. [Project license](LICENSE) · [Third-party notices](THIRD_PARTY_NOTICES)

## Security

Use private reporting for suspected vulnerabilities. The security policy explains what to include and how to request a private contact. [Security policy](SECURITY.md)
