#!/bin/sh
# Builds Twill.app and wraps it for download: a .dmg (open, drag to Applications) and a .pkg (installer).
# Output: macos/dist/. For in-app updates of installed copies set PEER_NOTES_UPDATE_FEED (the https address of
# update.json) and PEER_NOTES_DOWNLOAD_URL (the https address the .dmg will have), after making a release key once
# with `swift release/sign-update.swift keygen`; dist/update.json is then written, signed, to upload beside the .dmg.
# The build number is the commit count, so commit before packaging a release. The app is signed ad hoc, so macOS warns on first open (right-click → Open); a Developer ID
# certificate and notarization (`xcrun notarytool`) are needed before sharing it widely.
set -eu
cd "$(dirname "$0")"
version="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Info.plist)"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage/dmg"
# A package for others carries no path to this source folder (it updates by a new package).
build="$(git rev-list --count HEAD)"
key=""
if [ -n "${PEER_NOTES_UPDATE_FEED:-}" ]; then
    key="$(swift release/sign-update.swift pubkey)" || { echo 'No release key: run swift release/sign-update.swift keygen' >&2; exit 1; }
fi
./release/fetch-turtleneck.sh "$stage" >/dev/null
PEER_NOTES_PACKAGE=1 PEER_NOTES_BUILD_NUMBER="$build" PEER_NOTES_UPDATE_KEY="$key" PEER_NOTES_TURTLENECK_BUNDLE="$stage/Turtleneck" \
    ./build-app.sh --output "$stage/dmg/Twill.app"
mkdir -p dist
ln -s /Applications "$stage/dmg/Applications"
rm -f "dist/Twill-$version.dmg" "dist/Twill-$version.pkg"
# The window inside: a background with the drag arrow, the two icons placed on it, and the app icon on the volume.
mkdir "$stage/dmg/.background"
cp icon/dmg-background.tiff "$stage/dmg/.background/background.tiff"
hdiutil create -volname "Twill" -srcfolder "$stage/dmg" -fs HFS+ -format UDRW -ov "$stage/rw.dmg" >/dev/null
volume="$(hdiutil attach -readwrite -noverify -noautoopen -nobrowse "$stage/rw.dmg" | awk -F'\t' '/\/Volumes\//{print $NF; exit}')"
# Finder writes the layout (.DS_Store); without permission to script Finder the dmg still works, just unstyled.
osascript <<OSA || echo 'Finder layout skipped (allow Terminal to control Finder for a styled window).' >&2
tell application "Finder"
    tell disk "$(basename "$volume")"
        open
        set current view of container window to icon view
        set toolbar visible of container window to false
        set statusbar visible of container window to false
        set the bounds of container window to {200, 120, 860, 568}
        set opts to the icon view options of container window
        set arrangement of opts to not arranged
        set icon size of opts to 128
        set text size of opts to 13
        set background picture of opts to file ".background:background.tiff"
        set position of item "Twill.app" of container window to {170, 215}
        set position of item "Applications" of container window to {490, 215}
        update without registering applications
        delay 1
        close
    end tell
end tell
OSA
# After Finder: its layout pass drops a volume icon set earlier.
cp icon/AppIcon.icns "$volume/.VolumeIcon.icns"
SetFile -c icnC "$volume/.VolumeIcon.icns"
SetFile -a C "$volume"
sync
hdiutil detach "$volume" >/dev/null
hdiutil convert "$stage/rw.dmg" -format UDZO -imagekey zlib-level=9 -o "dist/Twill-$version.dmg" >/dev/null
# Not relocatable: otherwise the installer finds any copy with the same bundle id (a development build, say) and
# replaces that one instead of installing into /Applications.
mkdir -p "$stage/pkgroot"
ditto "$stage/dmg/Twill.app" "$stage/pkgroot/Twill.app"
pkgbuild --analyze --root "$stage/pkgroot" "$stage/components.plist" >/dev/null
/usr/libexec/PlistBuddy -c 'Add :0:BundleIsRelocatable bool false' "$stage/components.plist"
pkgbuild --root "$stage/pkgroot" --component-plist "$stage/components.plist" --install-location /Applications \
    --identifier com.peernotes.mac --version "$version" "dist/Twill-$version.pkg" >/dev/null
if [ -n "${PEER_NOTES_UPDATE_FEED:-}" ] && [ -n "${PEER_NOTES_DOWNLOAD_URL:-}" ]; then
    swift release/sign-update.swift feed "dist/Twill-$version.dmg" "$PEER_NOTES_DOWNLOAD_URL" "$version" "$build" > dist/update.json
    printf '%s\n' "$PWD/dist/update.json"
fi
printf '%s\n' "$PWD/dist/Twill-$version.dmg" "$PWD/dist/Twill-$version.pkg"
