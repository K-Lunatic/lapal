#!/bin/sh
# Publishes a Supporter build (features first, public about eight weeks later; see RELEASE.md). It is built from the
# committed HEAD and uploaded to the private repository K-Lunatic/lapal-early, which a GitHub Sponsors tier opens to
# supporters. The public, signed early.json (a pre-release named early-channel on the public repository) only says a
# new build exists and where; installed copies with "Show Supporter builds" on point the student there.
#
#   publish-early.sh "<what is new, one line>"
set -eu
cd "$(dirname "$0")/../.."
public="K-Lunatic/lapal"
early="K-Lunatic/lapal-early"
notes="${1:?Say in one line what is new in this Supporter build.}"
[ -z "$(git status --porcelain)" ] || { echo 'Commit your changes first: a build is made from the committed tree.' >&2; exit 1; }
gh repo view "$early" >/dev/null 2>&1 || { echo "Create the private repository $early first and give a Sponsors tier access to it." >&2; exit 1; }
[ "$(gh repo view "$early" --json visibility --jq .visibility)" = PRIVATE ] || { echo "$early must be private." >&2; exit 1; }
version="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' macos/Info.plist)"
build="$(git rev-list --count HEAD)"
tag="early-$build"
if gh release view "$tag" -R "$early" >/dev/null 2>&1; then echo "$tag already exists; commit something new first." >&2; exit 1; fi

export LAPAL_UPDATE_FEED="https://github.com/$public/releases/latest/download/update.json"
export LAPAL_EARLY_FEED="https://github.com/$public/releases/download/early-channel/early.json"
export LAPAL_CHANNEL=early
bash macos/package.sh >/dev/null
dist="$PWD/macos/dist"
name="Lapal-$version-supporter-$build"
mv "$dist/Lapal-$version.dmg" "$dist/$name.dmg"
mv "$dist/Lapal-$version.pkg" "$dist/$name.pkg"
(cd "$dist" && for f in "$name.dmg" "$name.pkg"; do shasum -a 256 "$f" > "$f.sha256"; done)

gh release create "$tag" -R "$early" --title "Lapal $version · Supporter build $build" --notes "$notes" \
    "$dist/$name.dmg" "$dist/$name.pkg" "$dist/$name.dmg.sha256" "$dist/$name.pkg.sha256"
page="https://github.com/$early/releases/tag/$tag"
swift macos/release/sign-update.swift early "$version" "$build" "$page" "$notes" > "$dist/early.json"

if ! gh release view early-channel -R "$public" >/dev/null 2>&1; then
    gh release create early-channel -R "$public" --prerelease --title "Supporter channel" \
        --notes "Lapal이 Supporter 빌드가 나왔는지 확인하는 파일(early.json)만 있어요. 설치 파일은 일반 릴리스에서 받으세요." >/dev/null
fi
gh release upload early-channel -R "$public" --clobber "$dist/early.json"
echo "$page"
