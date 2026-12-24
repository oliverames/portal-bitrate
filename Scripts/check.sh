#!/bin/bash
# Fast pre-PR checks for portal-bitrate. Runs from a fresh clone on macOS and on Linux cloud sessions.
# App builds (Scripts/build.sh) are not run here; see .claude/skills/verify/SKILL.md.
set -uo pipefail
cd "$(dirname "$0")/.."
export PYTHONDONTWRITEBYTECODE=1

FAILED=()
run() { local name="$1"; shift; echo "== $name"; "$@" || FAILED+=("$name"); }
skip() { echo "== $1: skipped ($2)"; }
# With CHECK_BASE set, area checks run only when that area changed; without it, everything runs.
changed() { [ -z "${CHECK_BASE:-}" ] || [ -n "$( { git diff --name-only "$CHECK_BASE" -- "$@"; git ls-files --others --exclude-standard -- "$@"; } 2>/dev/null)" ]; }
SLOT="$HOME/Developer/Projects/personal-plugins/plugins/apple-development/skills/apple-dev/build-slots/scripts/slot-run.sh"
slot() { if [ -x "$SLOT" ]; then "$SLOT" portal-check "$@"; else "$@"; fi; }

run "shell syntax" bash -c 'git ls-files -z "*.sh" | xargs -0 -n1 bash -n'
run "python syntax" bash -c 'git ls-files -z "*.py" | xargs -0 python3 -c "import ast,sys; [ast.parse(open(f).read(), f) for f in sys.argv[1:]]"'
run "plists parse" bash -c 'git ls-files -z "*.plist" | xargs -0 python3 -c "import plistlib,sys; [plistlib.load(open(f,\"rb\")) for f in sys.argv[1:]]"'
run "app and relay builds match" python3 -c 'import plistlib,sys; sys.exit(len({plistlib.load(open(d + "/Info.plist", "rb"))["CFBundleVersion"] for d in ("PortalBitrate", "PortalBitrateRelay")}) != 1)'
run "json parses" bash -c 'git ls-files -z "*.json" | xargs -0 python3 -c "import json,sys; [json.load(open(f)) for f in sys.argv[1:]]"'

# PortalCore uses Darwin, CryptoKit and SystemConfiguration, so its tests only build on macOS.
if [ "$(uname)" != "Darwin" ]; then
  skip "PortalCore swift test" "needs macOS frameworks, skipped on Linux"
elif changed Packages/PortalCore; then
  run "PortalCore swift test" slot swift test --package-path Packages/PortalCore --scratch-path "${TMPDIR:-/tmp}/portal-check-spm"
else
  skip "PortalCore swift test" "PortalCore unchanged since $CHECK_BASE"
fi

if ! command -v xcodebuild >/dev/null 2>&1; then
  skip "app and relay builds" "xcodebuild not found, skipped on Linux"
fi

if [ ${#FAILED[@]} -gt 0 ]; then
  printf 'Failed checks:\n'; printf '  - %s\n' "${FAILED[@]}"; exit 1
fi
echo "All checks passed"
