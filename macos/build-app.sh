#!/bin/sh
set -eu
cd "$(dirname "$0")"
output="$PWD/build/Lapal.app"
if [ "${1:-}" = "--output" ] && [ "$#" -eq 2 ]; then
    output="$2"
elif [ "$#" -ne 0 ]; then
    echo 'Usage: build-app.sh [--output /absolute/path/Lapal.app]' >&2
    exit 2
fi
case "$output" in /*) ;; *) echo 'Output must be an absolute path.' >&2; exit 2 ;; esac
case "$output" in */'Lapal.app') ;; *) echo 'Output must end in Lapal.app.' >&2; exit 2 ;; esac
if [ "$#" -eq 2 ] && [ -e "$output" ]; then
    echo 'Custom output already exists; choose a new folder.' >&2
    exit 2
fi
if [ "$(uname -s)" != Darwin ]; then
    echo 'Building Lapal.app requires macOS and the macOS SDK.' >&2
    exit 1
fi
swift build -c release -Xswiftc -Osize
swift_bin="$(swift build -c release -Xswiftc -Osize --show-bin-path)"
cargo build --release --locked --manifest-path ../core/Cargo.toml --target-dir "$PWD/build/rust"
# Assembled and signed outside the project: synced folders such as iCloud's ~/Documents keep adding Finder info,
# which codesign refuses. The signed app is then copied into build/.
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
bundle="$stage/Lapal.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
cp "$swift_bin/Lapal" "$bundle/Contents/MacOS/Lapal"
strip -x "$bundle/Contents/MacOS/Lapal"
cp build/rust/release/lapal-core "$bundle/Contents/Resources/lapal-core"
cp Info.plist "$bundle/Contents/Info.plist"
# Where it was built from and which source state, for the app's own update check (see revision.sh).
if [ -z "${LAPAL_PACKAGE:-}" ] && revision="$(./revision.sh 2>/dev/null)"; then
    plist="$bundle/Contents/Info.plist"
    plutil -replace LapalSource -string "$(cd .. && pwd)" "$plist"
    plutil -replace LapalRevision -string "$revision" "$plist"
    plutil -replace LapalBuiltAt -string "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$plist"
fi
# Release values from package.sh: the build number updates compare, where installed copies look for updates and
# the public key their downloads must be signed with.
plist="$bundle/Contents/Info.plist"
if [ -n "${LAPAL_BUILD_NUMBER:-}" ]; then plutil -replace CFBundleVersion -string "$LAPAL_BUILD_NUMBER" "$plist"; fi
if [ -n "${LAPAL_UPDATE_FEED:-}" ]; then plutil -replace LapalUpdateFeed -string "$LAPAL_UPDATE_FEED" "$plist"; fi
if [ -n "${LAPAL_UPDATE_KEY:-}" ]; then plutil -replace LapalUpdateKey -string "$LAPAL_UPDATE_KEY" "$plist"; fi
if [ -n "${LAPAL_EARLY_FEED:-}" ]; then plutil -replace LapalEarlyFeed -string "$LAPAL_EARLY_FEED" "$plist"; fi
if [ -n "${LAPAL_CHANNEL:-}" ]; then plutil -replace LapalChannel -string "$LAPAL_CHANNEL" "$plist"; fi
cp -R Resources/*.lproj "$bundle/Contents/Resources/"
cp -R Resources/AgentIcons "$bundle/Contents/Resources/AgentIcons"
cp Resources/cohere_transcribe.py "$bundle/Contents/Resources/"
cp icon/AppIcon.icns "$bundle/Contents/Resources/AppIcon.icns"
# Turtleneck ships inside the app (package.sh fetches the checked release); an installed Turtleneck still wins.
if [ -n "${LAPAL_TURTLENECK_BUNDLE:-}" ]; then ditto "$LAPAL_TURTLENECK_BUNDLE" "$bundle/Contents/Resources/Turtleneck"; fi
# Turtleneck's peer mesh daemon (optional): without it the Sharing settings say it is not installed.
if [ -n "${LAPAL_MESH_BIN:-}" ]; then cp "$LAPAL_MESH_BIN" "$bundle/Contents/Resources/turtleneck-mesh"; fi
xattr -cr "$bundle"
codesign --force --sign - "$bundle/Contents/Resources/lapal-core"
if [ -f "$bundle/Contents/Resources/turtleneck-mesh" ]; then codesign --force --sign - "$bundle/Contents/Resources/turtleneck-mesh"; fi
codesign --force --sign - "$bundle"
codesign --verify --deep --strict "$bundle"
if [ "$#" -eq 0 ]; then rm -rf "$output"; fi
ditto --norsrc --noextattr "$bundle" "$output"
codesign --verify --deep "$output"
printf '%s\n' "$output"
