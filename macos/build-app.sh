#!/bin/sh
set -eu
cd "$(dirname "$0")"
output="$PWD/build/Twill.app"
if [ "${1:-}" = "--output" ] && [ "$#" -eq 2 ]; then
    output="$2"
elif [ "$#" -ne 0 ]; then
    echo 'Usage: build-app.sh [--output /absolute/path/Twill.app]' >&2
    exit 2
fi
case "$output" in /*) ;; *) echo 'Output must be an absolute path.' >&2; exit 2 ;; esac
case "$output" in */'Twill.app') ;; *) echo 'Output must end in Twill.app.' >&2; exit 2 ;; esac
if [ "$#" -eq 2 ] && [ -e "$output" ]; then
    echo 'Custom output already exists; choose a new folder.' >&2
    exit 2
fi
if [ "$(uname -s)" != Darwin ]; then
    echo 'Building Twill.app requires macOS and the macOS SDK.' >&2
    exit 1
fi
swift build -c release -Xswiftc -Osize
swift_bin="$(swift build -c release -Xswiftc -Osize --show-bin-path)"
cargo build --release --locked --manifest-path ../core/Cargo.toml --target-dir "$PWD/build/rust"
# Assembled and signed outside the project: synced folders such as iCloud's ~/Documents keep adding Finder info,
# which codesign refuses. The signed app is then copied into build/.
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
bundle="$stage/Twill.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
cp "$swift_bin/PeerNotesMac" "$bundle/Contents/MacOS/PeerNotesMac"
strip -x "$bundle/Contents/MacOS/PeerNotesMac"
cp build/rust/release/peer-notes-core "$bundle/Contents/Resources/peer-notes-core"
cp Info.plist "$bundle/Contents/Info.plist"
# Where it was built from and which source state, for the app's own update check (see revision.sh).
if [ -z "${PEER_NOTES_PACKAGE:-}" ] && revision="$(./revision.sh 2>/dev/null)"; then
    plist="$bundle/Contents/Info.plist"
    plutil -replace PeerNotesSource -string "$(cd .. && pwd)" "$plist"
    plutil -replace PeerNotesRevision -string "$revision" "$plist"
    plutil -replace PeerNotesBuiltAt -string "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$plist"
fi
# Release values from package.sh: the build number updates compare, where installed copies look for updates and
# the public key their downloads must be signed with.
plist="$bundle/Contents/Info.plist"
if [ -n "${PEER_NOTES_BUILD_NUMBER:-}" ]; then plutil -replace CFBundleVersion -string "$PEER_NOTES_BUILD_NUMBER" "$plist"; fi
if [ -n "${PEER_NOTES_UPDATE_FEED:-}" ]; then plutil -replace PeerNotesUpdateFeed -string "$PEER_NOTES_UPDATE_FEED" "$plist"; fi
if [ -n "${PEER_NOTES_UPDATE_KEY:-}" ]; then plutil -replace PeerNotesUpdateKey -string "$PEER_NOTES_UPDATE_KEY" "$plist"; fi
cp -R Resources/*.lproj "$bundle/Contents/Resources/"
cp Resources/cohere_transcribe.py "$bundle/Contents/Resources/"
cp icon/AppIcon.icns "$bundle/Contents/Resources/AppIcon.icns"
# Turtleneck ships inside the app (package.sh fetches the checked release); an installed Turtleneck still wins.
if [ -n "${PEER_NOTES_TURTLENECK_BUNDLE:-}" ]; then ditto "$PEER_NOTES_TURTLENECK_BUNDLE" "$bundle/Contents/Resources/Turtleneck"; fi
xattr -cr "$bundle"
codesign --force --sign - "$bundle/Contents/Resources/peer-notes-core"
codesign --force --sign - "$bundle"
codesign --verify --deep --strict "$bundle"
if [ "$#" -eq 0 ]; then rm -rf "$output"; fi
ditto --norsrc --noextattr "$bundle" "$output"
codesign --verify --deep "$output"
printf '%s\n' "$output"
