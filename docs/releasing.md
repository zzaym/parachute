# Publishing Parachute

## Open the source

1. Review the exact branch and commit to be published. Confirm the right to publish the code and assets under their documented terms. Parachute uses Apache-2.0, and the vendored ONNX Runtime headers retain their MIT notice. The optional GLiNER weights have their own Apache-2.0 license and are fetched separately. [Project license](../LICENSE) · [Third-party notices](../THIRD_PARTY_NOTICES) · [GLiNER model card](https://huggingface.co/knowledgator/gliner-pii-base-v1.0)
2. Review all repository branches and tags, including earlier versions of deleted files and commit author metadata. Run a local secret scan over all refs. Review issue and PR text, discussions, attachments, releases, and Actions logs and artifacts for credentials, personal data, desktop captures, and internal references. Treat secret scanner output as private and confirm which matches are known synthetic fixtures. Rotate or revoke any exposed credentials. [GitHub guidance on removing sensitive data](https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/removing-sensitive-data-from-a-repository)
3. Use the existing repository if its history and discussions are suitable for public access. If they contain material that needs to stay private, create a public repository from the reviewed source tree and carry over only reviewed issue summaries. Update the README and security reporting links if the repository URL changes. [GitHub visibility changes](https://docs.github.com/en/repositories/managing-your-repositorys-settings-and-features/managing-repository-settings/setting-repository-visibility)
4. Set the GitHub About description to “Local macOS menu bar app that masks detected secrets and personal data in whole-display captures.” When the repository is public, enable **Private vulnerability reporting** and confirm the private form linked in the security policy opens. [GitHub setup instructions](https://docs.github.com/en/code-security/how-tos/report-and-fix-vulnerabilities/configure-vulnerability-reporting/configure-for-a-repository) · [Parachute security policy](../SECURITY.md)

The reviewed source can be published while the installer is still in verification.

## Publish the macOS preview

1. Build from the reviewed commit with a Developer ID Application identity and a notarytool profile. The packaging script signs and notarizes the DMG and checks its stapled ticket. Keep the signing team and bundle identifier stable across updates. Verify that the installed app shows **AI Privacy Model (Local Preview Only)** and runs its OCR and deterministic rules even when external ONNX Runtime is installed. [Build a public download](building.md#build-a-public-download)
2. Prepare a draft GitHub prerelease for that commit and attach the notarized DMG for each architecture offered. Check the exact download on a clean Mac. Verify the [first-launch permission flow](#verify-first-launch-permissions), update from a previous signed build when one exists, and run the installed-app capture check using synthetic data. Record the tested OS, architecture, build, display, and capture mode. [Verify the installed release](../README.md#verify-the-installed-release)
3. Publish the prerelease after the installer passes. In the release notes, state which systems and capture modes were tested and link to the install steps, synthetic-data walkthrough, and security reporting process. [GitHub release instructions](https://docs.github.com/en/repositories/releasing-projects-on-github/managing-releases-in-a-repository)

### Verify first-launch permissions

Use an account with no prior Parachute grant. On each macOS version advertised for the preview, install the signed app from the DMG into Applications and verify these cases.

- Open System Settings from the setup panel. Drag the Parachute row into the recording list. Record whether that version accepts the drop.
- Use the system’s **+** button on a clean permission state. For an app that is already listed, turn on the existing switch. Check that **Quit & Reopen** or **Reopen** leaves one running app at the installed path, then wait for **Ready**.
- Cancel a drop or close the setup panel. Verify the menu bar can reopen setup and that the shield indicates permission is required. Revoke permission in System Settings and confirm that the app returns to setup on the next launch.

On a clean test desktop, record a short whole-display clip from the installed release. Show the synthetic TextEdit fixture in **Standby**, switch on Screen Shield, and drag the window once **Ready** appears. Check the exported clip for both `[OPENAI_KEY_…]` and `[SSN_…]` before and after the window moves while protected. Review the sampled frames for unmasked fixture text after **Ready**, then add the verified GIF or screenshot to the README. [Synthetic fixture and playback steps](../README.md#check-your-capture-in-10-seconds)
