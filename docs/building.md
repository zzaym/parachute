# Building Parachute for macOS

Use macOS 15 or later and the Swift 6 toolchain from Xcode or the Command Line Tools. The packaging script builds the architecture of the Mac running it. Run these commands from the checkout you want to package. Live screen-capture verification so far covers Apple Silicon (`arm64`) on macOS 27.0 (`26A428`) only; earlier macOS versions and Intel builds are untested.

## Build a local preview

```bash
swift --version
./scripts/package-macos.sh
```

Open `.build/dist/latest-local/Parachute.app` to run the latest successful local preview. The script updates `latest-local` to point to the new build directory after packaging succeeds. Each build’s `.app` and `.dmg` stay in their original folder under `.build/dist/`, and the script prints both exact paths. Quit a running older preview before opening a different build. `swift build -c release` is useful for compiling and running tests. The packaging script assembles the `.app` that Finder and macOS permission settings use.

You can supply a version and build number with `./scripts/package-macos.sh 0.1.0 2`. The defaults come from `packaging/macos/Info.plist`.

## How local bundle IDs work

Each local package has the display name **Parachute Local** and a bundle ID of the form `io.github.zzaym.parachute.local-<uuid>`. The script writes this ID before ad hoc signing. The `.app` printed by the script and the copy inside its DMG are the same build and share the same ID.

The unique ID keeps macOS from selecting a different build when it handles **Quit & Reopen**. Open and authorize the exact preview you built. Grant Screen Recording to each new preview, plus Accessibility if you want to use it. Reopening the same authorized build can reuse its grant. [Apple’s bundle identifier reference](https://developer.apple.com/documentation/bundleresources/information-property-list/cfbundleidentifier)

To inspect a particular artifact, assign the paths printed by the script and run:

```bash
app='/path/from/build/output/Parachute.app'
dmg='/path/from/build/output/Parachute-0.1.0-arm64-local.dmg'
plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist"
codesign --verify --strict "$app"
hdiutil verify "$dmg"
```

## First launch

1. Grant Screen Recording in System Settings and use **Quit & Reopen** if macOS asks.
2. Parachute warms up Apple Vision OCR using a synthetic image. This runs locally and can take tens of seconds on a cold start. The menu shows setup progress, then **Preparing** while it waits for redacted display output.
3. macOS may show an additional prompt about direct screen access and the private window picker. Parachute uses ScreenCaptureKit to capture each display directly for local redaction. Its stream uses screen frames and leaves audio capture disabled. If you want to enable this access, choose **Allow** and wait for **Ready** before starting a whole-display capture. [Apple’s ScreenCaptureKit overview](https://developer.apple.com/documentation/screencapturekit) · [Audio capture defaults](https://developer.apple.com/documentation/screencapturekit/scstreamconfiguration/capturesaudio)

Use the [synthetic capture walkthrough](../README.md#check-your-capture-in-10-seconds) to verify what your recorder sees. To check the build, run the [unit tests and deterministic audit](../README.md#development--tests). The [installed-app verification](../README.md#verify-the-installed-release) exercises whole-display capture, startup, and window movement against the packaged bundle.

## Build a public download

Use a **Developer ID Application** identity and a [notarytool Keychain profile](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow). Keep the signing team and the public bundle ID `io.github.zzaym.parachute` stable across releases. Increment the build number for a release.

```bash
PARACHUTE_SIGN_IDENTITY='Developer ID Application: Your Name (TEAMID)' \
PARACHUTE_NOTARY_PROFILE='Parachute' \
./scripts/package-macos.sh 0.1.0 1
```

The script compiles the release executable, assembles the bundle with its plist and icon, signs it, builds the DMG, and verifies both artifacts. For a Developer ID build, it enables Hardened Runtime, signs the DMG, submits it for notarization, staples and validates the ticket, and runs a Gatekeeper assessment on the DMG. The [release guide](releasing.md) covers verifying the exact download and publishing it on GitHub.
