# Parachute

Parachute (`PIIShield`) is a local macOS menu bar shield for desktop AI / computer-use agents.

It sits between your screen and any screen-recording or automation agent: sensitive text is masked with typed placeholders like `[OPENAI_KEY_1]` or `[SSN_1]` in the video stream the agent sees, while your own view of the desktop stays clear. It also intercepts high-risk synthetic clicks and terminal commands until you manually approve them.

Everything runs locally on your Mac. No screenshots or text leave the machine.

## What it does

- **Dual-view screen redaction (`Screen Shield` + `See Original Text`)**: Draws an opaque redacted frame (`Layer 1`) with placeholder pills for screen capture, and composites a capture-excluded live pass-through (`Layer 2`, `preventsCapture = true`) on top so you keep reading the original text with thin green indicator frames. Uncheck `See Original Text` to preview the redacted view directly.
- **Standby mode when paused**: Turning `Screen Shield` off stops the `ScreenCaptureKit` capture stream immediately, returning the display to native rendering and restoring normal macOS notification banners.
- **Two-stage local PII detection**:
  - **Deterministic rules + OCR / Accessibility**: Fast local matching for API keys and secrets (OpenAI, Anthropic, AWS, Azure, GitHub, Stripe, JWT, DB/HTTPS auth URIs, PEM keys), payment/banking numbers (credit cards with Luhn + BIN check, IBAN, ABA routing, checking/brokerage/retirement accounts, CVV), government and identity IDs (SSN, EIN, ITIN, passport MRZ, driver's license, health ID), contact info, OTPs, and contextual passwords. Reads Accessibility text where available and uses Apple Vision `.accurate` OCR (`en-US`) for bitmaps, canvases, and moving windows.
  - **Optional local AI model (`AI Privacy Model`)**: Runs `knowledgator/gliner-pii-base-v1.0` (INT8 ONNX on CPU via `libonnxruntime.dylib`) in-process for open-vocabulary entities like salaries, client names, or addresses defined in your rules.
- **Sensitive app blackout (`Shield Sensitive Apps`)**: Immediately blacks out windows belonging to password managers (`1Password`, `Keychain Access`, `Passwords`, `Bitwarden`, `KeePassXC`, `Messages`) or window titles matching `.env`, `Password`, `Private Browsing`, `Incognito`, `Secret`, or `API Keys`.
- **Action Firewall (`Action Firewall`)**: Monitors synthetic HID events (`CGEventTap`, zero overhead on physical mouse/keyboard input) to block synthetic clicks on risky actions (`delete`, `send`, `transfer`, `pay`, `confirm`, `submit`, etc.), dangerous shell commands (`rm -rf`, `sudo `, `git push --force`, etc.), and synthetic input targeting Parachute's own controls.

## Requirements

- macOS 15 or newer (Apple Silicon recommended)
- Swift 6 toolchain (Xcode or Xcode Command Line Tools)
- Permissions in **System Settings → Privacy & Security**:
  - **Screen Recording** (required for `Screen Shield`)
  - **Accessibility** (required for `Action Firewall` and fast Accessibility text extraction)

## Build & Run

```bash
git clone https://github.com/zzaym/parachute.git
cd parachute
swift build -c release
.build/release/PIIShield
```

On first launch, macOS will prompt for **Screen Recording** access. Grant it (and **Accessibility** if you use the firewall), then relaunch `.build/release/PIIShield`.

## Optional: Enable the Local AI Model

Stage 1 rules, OCR, window blackout, and the Action Firewall all work out of the box without any model download.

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
  "aiThreshold": 0.6,
  "shieldedApps": [
    "1Password"
  ],
  "shieldedWindowKeywords": [
    ".env",
    "Private Browsing"
  ]
}
```

### Fields

- **`prompt`**: Plain-English rule compiled locally into exact keywords (quoted phrases like `'Project Titan'` or capitalized multi-word names like `Helios Engine`) and AI entity labels (supports phrases involving client companies, organizations, salaries, revenue/pricing, project codenames, medical conditions, person names, street addresses, passwords, dates of birth, usernames, bank accounts, and government IDs).
- **`keywords`**: Case-insensitive exact strings masked as `[CUSTOM_N]`.
- **`regexRules`**: Custom `{ "category": "...", "pattern": "..." }` regular expressions.
- **`aiLabels`**: Entity labels sent to the local AI model. Defaults to `["bank account number", "dob"]` (strictly validated by date and bank-account structure to avoid false positives on code, bookmarks, and documentation; `"password"`, `"name"`, and `"street address"` are opt-in via `prompt` or `aiLabels`). Set `"aiLabels": []` if you only want deterministic Stage 1 rules.
- **`aiThreshold`**: Confidence threshold clamped between `0.30` and `0.95` (default `0.60`).
- **`shieldedApps`** / **`shieldedWindowKeywords`**: Extra app names and window-title substrings merged into the default `Shield Sensitive Apps` list.

## Notes & Known Limitations

- **Notifications while `Screen Shield` is ON**: macOS treats any active `ScreenCaptureKit` stream as screen sharing and suppresses notification banners by default (**System Settings → Notifications → Allow notifications when mirroring or sharing the display**). When `Screen Shield` is ON and macOS is muting notifications, the panel displays a clickable `Banners muted by macOS sharing` link to that setting. Turning `Screen Shield` off enters Standby and restores normal notifications immediately.
- **Human pass-through (`See Original Text`)**: Depends on macOS honoring `AVSampleBufferDisplayLayer.preventsCapture = true` and `NSWindow.sharingType = .none` as transparent pass-through in `ScreenCaptureKit`. Tested on macOS 26/27 built-in displays; on older OS builds, AirPlay, Sidecar, or non-HDCP external monitors, protected layers may appear black—toggle `See Original Text` off in that case.
- **Protected system UI**: Touch ID, Apple Pay, Keychain sheets, TCC permission prompts, and Lock Screen dialogs sit above normal third-party window levels and cannot be covered by screen overlays.
- **Scope**: Currently covers the primary display and targets English (`en-US`) OCR/NER. Redacts visual/screen streams and guards synthetic HID actions; it does not block direct filesystem reads, clipboard access, or Accessibility queries by processes that already have OS permission.

## Development & Tests

All unit tests, precision/recall benchmarks, threshold matrices, and live `ScreenCaptureKit` / Action Firewall E2E suites live in [`Sources/CUAE2ETest/main.swift`](Sources/CUAE2ETest/main.swift) and compile as the standalone executable `cua-e2e-test` (this avoids requiring full Xcode `XCTest`/`Testing` frameworks on Command Line Tools-only setups):

```bash
swift build -c release
.build/release/cua-e2e-test --unit-test           # 157 deterministic rule, OCR, tokenizer, and filter assertions
.build/release/cua-e2e-test --benchmark-pr        # 70 negative + 41 positive strict full-span audit
.build/release/cua-e2e-test --benchmark-configs   # 9-profile threshold & config matrix
.build/release/cua-e2e-test --benchmark-batch     # ONNX batch chunk determinism & latency check
```

To verify `Screen Shield` active/standby `SCStream` transitions or run the full GUI E2E suite (requires Screen Recording access; local screenshot outputs are written under `artifacts/` and gitignored so desktop captures are never committed):

```bash
.build/release/cua-e2e-test --verify-shield-standby
```
