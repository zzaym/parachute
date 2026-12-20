# Parachute

Parachute (`PIIShield`) is a local macOS menu bar shield for desktop AI / computer-use agents.

It masks sensitive text with placeholders such as `[OPENAI_KEY_1]` or `[SSN_1]` in whole-display recordings. On supported macOS releases you can keep a local view of the original text on the built-in display.

Everything runs locally on your Mac. No screenshots or text leave the machine.

## What it does

- **Screen redaction across displays** draws an opaque sanitized frame with placeholder pills on each extended display. A window spanning displays is covered on each screen because each OCR scan sees only one portion. `See Original Text` adds the protected original view on the built-in display where supported.
- **Standby mode** stops all capture streams and returns the displays to native rendering and normal macOS notification banners.
- **Two-stage local PII detection**:
  - **Deterministic rules + OCR / Accessibility**: Fast local matching for API keys and secrets (OpenAI, Anthropic, AWS, Azure, GitHub, Stripe, JWT, DB/HTTPS auth URIs, PEM keys), payment/banking numbers (credit cards with Luhn + BIN check, IBAN, ABA routing, checking/brokerage/retirement accounts, CVV), government and identity IDs (SSN, EIN, ITIN, passport MRZ, driver's license, health ID), contact info, OTPs, and contextual passwords. Reads Accessibility text where available and uses Apple Vision `.accurate` OCR (`en-US`) for bitmaps, canvases, and moving windows.
  - **Optional local AI model (`AI Privacy Model`)**: Runs `knowledgator/gliner-pii-base-v1.0` (INT8 ONNX on CPU via `libonnxruntime.dylib`) in-process for open-vocabulary entities like salaries, client names, or addresses defined in your rules.

## Requirements

- macOS 15 or newer (Apple Silicon recommended)
- Swift 6 toolchain (Xcode or Xcode Command Line Tools)
- Permissions in **System Settings → Privacy & Security**:
  - **Screen Recording** (required for `Screen Shield`)
  - **Accessibility** (optional; enables fast native Accessibility text extraction)

## Build & Run

```bash
git clone https://github.com/zzaym/parachute.git
cd parachute
swift build -c release
.build/release/PIIShield
```

On first launch, macOS will prompt for **Screen Recording** access. Grant it (and optionally **Accessibility** for faster native text extraction), then relaunch `.build/release/PIIShield`.

## Optional: Enable the Local AI Model

Stage 1 rules and OCR work out of the box without any model download.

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
- **Human pass-through (`See Original Text`)**: Renders live frames on the built-in display through a direct `CAMetalLayer` presenter (`MetalDirectPresenter`) inside an opaque `NSWindow` with `sharingType = .none` (falling back to `AVSampleBufferDisplayLayer.preventsCapture = true` if Metal is unavailable), keeping capture at native 60–120 FPS on the built-in display. External displays stay on the sanitized view (15 FPS capture). Note that Apple documents `NSWindow.SharingType.none` as legacy and does not guarantee it as a DRM boundary; empirically it is omitted by `ScreenCaptureKit` on macOS 27.0 testing, and you can uncheck `See Original Text` at any time to show only the sanitized frame.
- **Protected system UI**: Touch ID, Apple Pay, Keychain sheets, TCC permission prompts, and Lock Screen dialogs sit above normal third-party window levels and cannot be covered by screen overlays.
- **Scope** covers whole-display capture of the composited desktop on active displays and targets English (`en-US`) OCR/NER. A capture filtered to the target app's own windows can omit the separate Parachute overlay.

## Development & Tests

All unit tests, precision/recall benchmarks, threshold matrices, and live `ScreenCaptureKit` / experimental core E2E suites live in [`Sources/CUAE2ETest/main.swift`](Sources/CUAE2ETest/main.swift) and compile as the standalone executable `cua-e2e-test` (this avoids requiring full Xcode `XCTest`/`Testing` frameworks on Command Line Tools-only setups):

```bash
swift build -c release
.build/release/cua-e2e-test --unit-test           # 223 deterministic rule, OCR, tokenizer, engine, and filter assertions
.build/release/cua-e2e-test --benchmark-pr        # 72 negative + 41 positive strict full-span audit
.build/release/cua-e2e-test --benchmark-configs   # 9-profile threshold & config matrix
.build/release/cua-e2e-test --benchmark-batch     # ONNX batch chunk determinism & latency check
```

The live verification commands require Screen Recording access. Pause other running Parachute instances before the tests so the independent observer can establish a baseline. The full GUI E2E suite writes local screenshots under the ignored `artifacts/` directory.

```bash
.build/release/cua-e2e-test --verify-shield-standby
.build/release/cua-e2e-test --verify-multi-display   # checks captured transition frames on two or more extended displays
.build/release/cua-e2e-test --verify-display-lifecycle  # uses two displays and simulates capture failure and wake
```
