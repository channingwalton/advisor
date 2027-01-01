#!/bin/sh
# Assemble a self-contained Advisor.app from a release build.
# Uses a stable local signing identity when available; otherwise ad-hoc signs.
# Bundles: the Swift executable, the Node runtime, the built sidecar
# (dist + node_modules), and the licence texts of all three. Claude Code is not
# bundled: the sidecar runs the copy that the user installed. Transcription is
# Apple's on-device SpeechAnalyzer, so there are no model files or extra dylibs
# to ship.
#
# Output: App/dist/Advisor.app  (drag to /Applications)
set -e
cd "$(dirname "$0")"            # App/
ROOT=..                         # repo root
OUT=dist
APP=$OUT/Advisor.app

# The node on PATH is copied into the bundle, so it must be the one CI tests:
# .tool-versions pins it for both (mise installs it here).
want=$(awk '$1 == "node" { print $2 }' "$ROOT/.tool-versions")
if [ -z "$want" ]; then
    echo "error: .tool-versions has no node line to bundle" >&2
    exit 1
fi
have=$(node -p 'process.versions.node + " " + process.arch')
if [ "$have" != "$want arm64" ]; then
    echo "error: node $have is on PATH but .tool-versions pins $want arm64 — run: mise install" >&2
    exit 1
fi

echo "==> swift build (release)"
# Under the Xcode .xcode-version pins, the one CI tests with.
sh xcode.sh swift build -c release

echo "==> build sidecar"
# Dev deps (typescript) are needed to compile. Capture output to a log and print
# it on failure, so a broken install/build is diagnosable rather than swallowed
# by set -e with no message (issue #64).
SIDECAR_LOG=$(mktemp)
if ! ( cd "$ROOT/sidecar" && npm install --include=dev && npm run build ) >"$SIDECAR_LOG" 2>&1; then
  echo "sidecar build failed:"; cat "$SIDECAR_LOG"; rm -f "$SIDECAR_LOG"; exit 1
fi
rm -f "$SIDECAR_LOG"

echo "==> assemble $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cp .build/release/Advisor "$APP/Contents/MacOS/Advisor"
cp Resources/Info.plist   "$APP/Contents/Info.plist"

# Stamp the version: marketing version from the repo-root VERSION file, build
# number from the commit count (monotonic, no bookkeeping).
VERSION=$(tr -d '[:space:]' < "$ROOT/VERSION")
BUILD=$(git rev-list --count HEAD 2>/dev/null || echo 1)
echo "==> stamp version $VERSION ($BUILD)"
plutil -replace CFBundleShortVersionString -string "$VERSION" "$APP/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$BUILD" "$APP/Contents/Info.plist"

echo "==> compile app icon"
# AppIcon.iconset (the PNG source) -> AppIcon.icns in the bundle. Info.plist
# points at it via CFBundleIconFile/CFBundleIconName = AppIcon.
iconutil -c icns Resources/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"

echo "==> bundle node + sidecar"
NODE_BIN=$(node -e 'console.log(process.execPath)')
cp "$NODE_BIN" "$APP/Contents/Resources/node"
mkdir -p "$APP/Contents/Resources/sidecar"
cp -R "$ROOT/sidecar/dist" "$ROOT/sidecar/node_modules" "$ROOT/sidecar/package.json" \
      "$APP/Contents/Resources/sidecar/"
# Drop dev dependencies (typescript, @types) from the shipped copy — the dev
# checkout's node_modules is left intact for the next build (issue #64). Bloat
# only, so a prune failure warns rather than aborting the package.
PRUNE_LOG=$(mktemp)
if ! ( cd "$APP/Contents/Resources/sidecar" && npm prune --omit=dev ) >"$PRUNE_LOG" 2>&1; then
  echo "warning: could not prune dev deps from bundled sidecar (shipping full node_modules):"
  cat "$PRUNE_LOG"
fi
rm -f "$PRUNE_LOG"
# The Agent SDK's packages with the `claude` binary, one for each platform.
# Advisor ships and re-signs no copy of Claude Code (issue #179). The SDK lists
# them as optional, and the tests use the one in the dev checkout.
rm -rf "$APP/Contents/Resources/sidecar/node_modules/@anthropic-ai/claude-agent-sdk-"*
CLAUDE_COPIES=$(find "$APP/Contents" -type f \( -name claude -o -name claude.exe \))
if [ -n "$CLAUDE_COPIES" ]; then
    echo "error: the bundle holds a copy of Claude Code:" >&2
    echo "$CLAUDE_COPIES" >&2
    exit 1
fi

echo "==> licences"
# Advisor's own; Node's, from the install whose binary is bundled above; and
# each bundled package's. licences.sh supplies the texts some packages ship
# without, and stops the build if a package still has none.
cp "$ROOT/LICENSE" "$APP/Contents/Resources/LICENSE"
NODE_LICENSE=$(dirname "$(dirname "$NODE_BIN")")/LICENSE
if [ ! -f "$NODE_LICENSE" ]; then
    echo "error: no LICENSE beside the bundled node ($NODE_LICENSE)" >&2
    exit 1
fi
cp "$NODE_LICENSE" "$APP/Contents/Resources/LICENSE.node"
sh licences.sh "$APP/Contents/Resources/sidecar/node_modules" "$ROOT/sidecar/licences"

sh sign-local.sh "$APP"

echo "==> done: $APP"
echo "   First launch may need right-click > Open, or:"
echo "   xattr -dr com.apple.quarantine \"$APP\""
