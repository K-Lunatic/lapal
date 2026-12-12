#!/bin/sh
# Publishes the committed development tree as a Twill release on the public repository: a source snapshot commit,
# a v<version> tag and a GitHub Release with the .dmg, .pkg, their SHA-256 files and the signed update.json.
# Development history stays in the private repository; the public one gets one commit per release, authored with
# the GitHub noreply address. See RELEASE.md.
set -eu
cd "$(dirname "$0")/../.."
repo="K-Lunatic/twill"
[ -z "$(git status --porcelain)" ] || { echo 'Commit your changes first: a release is built from the committed tree.' >&2; exit 1; }
version="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' macos/Info.plist)"
tag="v$version"
if gh release view "$tag" -R "$repo" >/dev/null 2>&1; then echo "$tag is already released; raise the version." >&2; exit 1; fi
grep -q "^## $version " CHANGELOG.md || { echo "CHANGELOG.md has no section for $version." >&2; exit 1; }

export PEER_NOTES_UPDATE_FEED="https://github.com/$repo/releases/latest/download/update.json"
export PEER_NOTES_DOWNLOAD_URL="https://github.com/$repo/releases/download/$tag/Twill-$version.dmg"
bash macos/package.sh
dist="$PWD/macos/dist"
(cd "$dist" && for f in "Twill-$version.dmg" "Twill-$version.pkg"; do shasum -a 256 "$f" > "$f.sha256"; done)

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
if git ls-remote "https://github.com/$repo.git" HEAD 2>/dev/null | grep -q .; then
    gh repo clone "$repo" "$work/twill" -- -q
else
    git init -q -b main "$work/twill"
    git -C "$work/twill" remote add origin "https://github.com/$repo.git"
fi
git -C "$work/twill" rm -rq --ignore-unmatch .
git archive HEAD | tar -x -C "$work/twill"
login="$(gh api user --jq .login)"
id="$(gh api user --jq .id)"
git -C "$work/twill" add -A
git -C "$work/twill" -c user.name="$login" -c user.email="$id+$login@users.noreply.github.com" commit -q -m "Twill $version"
git -C "$work/twill" -c user.name="$login" -c user.email="$id+$login@users.noreply.github.com" tag -a "$tag" -m "Twill $version"
git -C "$work/twill" push -q origin main "$tag"

notes="$work/notes.md"
awk -v v="## $version " 'index($0, v) == 1 {on = 1; next} /^## / {on = 0} on' CHANGELOG.md > "$notes"
cat >> "$notes" <<EOF

**설치:** \`Twill-$version.dmg\`를 열고 Twill을 Applications로 끌어다 놓으세요. 아직 Apple 공증 전이라 처음 열 때 Finder에서 우클릭 → 열기를 눌러야 해요. 받은 파일은 \`.sha256\`으로 확인할 수 있어요.
EOF
gh release create "$tag" -R "$repo" --title "Twill $version" --notes-file "$notes" \
    "$dist/Twill-$version.dmg" "$dist/Twill-$version.pkg" "$dist/Twill-$version.dmg.sha256" "$dist/Twill-$version.pkg.sha256" \
    "$dist/update.json"
echo "https://github.com/$repo/releases/tag/$tag"
