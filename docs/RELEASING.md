# Releasing Jot

Releases are universal (Apple Silicon and Intel) ZIPs, built and signed on a
Mac. They are not notarized by Apple.

## Publish a release

1. Update `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in `project.yml`.
2. Run the tests, then build with the project's signing identity:

   ```bash
   ./scripts/test.sh
   JOT_SIGN_IDENTITY="Apple Development: …" ./scripts/release.sh
   ```

   `security find-identity -v -p codesigning` lists the identities. Use the same
   one every time: macOS ties the Accessibility grant to it. Without the
   variable the build is ad-hoc signed, and every such update looks like a new
   app that needs Accessibility again. The certificate's name is readable in the
   published app.
3. Install the build and smoke-test it, then commit, tag and upload:

   ```bash
   git push origin main
   git tag v0.4.0 && git push origin v0.4.0
   gh release create v0.4.0 build/release/Jot-0.4.0-UNNOTARIZED.zip --generate-notes
   ```

The Release workflow only runs by hand and signs ad-hoc. Use it on a branch for
a test artifact; running it on a tag replaces that release's ZIP. CI runs the
tests and a Debug build on pushes to `main` and on pull requests. For local
testing without a ZIP, use `./scripts/build.sh`.

## Install an unnotarized build

Unzip the archive and move `Jot.app` into **Applications** before opening it. Gatekeeper may block the first
launch. For a build from a source you trust, try opening it once, then use
**System Settings > Privacy & Security > Open Anyway**, if macOS offers it.
Managed Macs may prohibit this override. Do not disable Gatekeeper globally.

Grant microphone and Accessibility access when prompted. The fork's new bundle
ID requires its own permissions, and moving from an ad-hoc-signed version to a
certificate-signed one requires granting Accessibility once more. Avoid running the original Jot and this fork
together: both retain the Jot name and `jot://` URL scheme.

## Verify before distribution

Confirm CI tests pass, download the ZIP, and smoke-test installation,
onboarding, permissions, dictation, and History retry. The workflow's syntax
can be checked locally, but packaging and launch behavior need a successful
GitHub macOS runner build and an installation test.
