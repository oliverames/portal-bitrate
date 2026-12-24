---
name: verify
description: Run targeted local verification for portal-bitrate changes. Use before committing, when asked to verify or check a change, or before handoff in portal-bitrate (Portal Boost menu bar app, privileged relay, PortalCore package).
---

# Verify portal-bitrate

Run only the checks that cover what changed, then report them. Wrap heavy commands in `apple-development:apple-dev`'s `build-slots/scripts/slot-run.sh`:

```bash
SLOT=~/Developer/Projects/personal-plugins/plugins/apple-development/skills/apple-dev/build-slots/scripts/slot-run.sh
```

`Scripts/check.sh` is the pre-PR gate: run it before opening a PR (cloud sessions run it from the Stop hook).

## Steps

1. When `Packages/PortalCore` changes (engine, transports), run its tests, which include the golden tests against the Python implementation:
   ```bash
   "$SLOT" portal-bitrate swift test --package-path Packages/PortalCore
   ```
2. When the app, the relay, or `project.yml` changes, regenerate the ignored Xcode project and build an ad hoc copy:
   ```bash
   xcodegen generate
   "$SLOT" portal-bitrate ./Scripts/build.sh --adhoc
   ```
   The full `./Scripts/build.sh` signs with Developer ID, notarizes, and staples, so run it only for a release. The relay refuses an ad hoc app, so an ad hoc build checks compilation and packaging, not the relay handshake.
3. Report the exact commands, exit codes, and observed output.
