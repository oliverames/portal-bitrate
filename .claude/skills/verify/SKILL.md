---
name: verify
description: Verify portal-bitrate changes with the tests on GitHub's macOS runners. Use before committing, when asked to verify or check a change, or before handoff in portal-bitrate (Portal Boost menu bar app, privileged relay, PortalCore package).
---

# Verify portal-bitrate

Tests and builds run on GitHub's macOS runners, not on Oliver's Macs. Don't run `swift test`, `xcodebuild test` or `Scripts/check.sh` on a local Mac.

## Steps

1. When `project.yml` changes, run `xcodegen generate` and commit the regenerated `PortalBitrate.xcodeproj` with it.
2. Commit on a branch, push it and open a pull request. `ci.yml` runs `Scripts/check.sh` (the PortalCore and PortalEngine tests, including the golden tests against the Python implementation) and builds the app and relay unsigned, on macOS 27 with the newest Xcode GitHub offers:
   ```bash
   gh pr create --repo oliverames/portal-bitrate --fill
   gh pr checks --repo oliverames/portal-bitrate --watch
   ```
   For a branch without a pull request, use `gh workflow run ci.yml --repo oliverames/portal-bitrate --ref <branch>`.
3. When a check fails, read it with `gh run view <run-id> --repo oliverames/portal-bitrate --log-failed`, fix it and push again.
4. `Scripts/build.sh` signs with Developer ID, notarizes and staples, so run it only for a release. The unsigned build doesn't check the relay handshake.
5. Report the run link, its result and the test counts.
