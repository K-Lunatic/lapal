#!/bin/sh
# Publishes a Lapal release on the public repository: a source snapshot commit, a v<version> tag and a GitHub Release
# with the .dmg, .pkg, their SHA-256 files and the signed update.json. Development history stays in the private
# repository; the public one gets one commit per release, authored with the GitHub noreply address. See RELEASE.md.
#
#   publish.sh            the committed HEAD
#   publish.sh <commit>   an earlier commit: Supporter builds get features first (publish-early.sh), and the public
#                         release catches up later from the commit those builds had
set -eu
cd "$(dirname "$0")/../.."
repo="K-Lunatic/lapal"
[ -z "$(git status --porcelain)" ] || { echo 'Commit your changes first: a release is built from the committed tree.' >&2; exit 1; }
ref="${1:-HEAD}"
commit="$(git rev-parse --verify "$ref^{commit}")"
work="$(mktemp -d)"
trap 'git worktree remove --force "$work/src" 2>/dev/null || true; rm -rf "$work"' EXIT
git worktree add -q --detach "$work/src" "$commit"
src="$work/src"
version="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$src/macos/Info.plist")"
tag="v$version"
if gh release view "$tag" -R "$repo" >/dev/null 2>&1; then echo "$tag is already released; raise the version." >&2; exit 1; fi
grep -q "^## $version " "$src/CHANGELOG.md" || { echo "CHANGELOG.md has no section for $version." >&2; exit 1; }

export LAPAL_UPDATE_FEED="https://github.com/$repo/releases/latest/download/update.json"
export LAPAL_DOWNLOAD_URL="https://github.com/$repo/releases/download/$tag/Lapal-$version.dmg"
export LAPAL_EARLY_FEED="https://github.com/$repo/releases/download/early-channel/early.json"
bash "$src/macos/package.sh"
dist="$src/macos/dist"
(cd "$dist" && for f in "Lapal-$version.dmg" "Lapal-$version.pkg"; do shasum -a 256 "$f" > "$f.sha256"; done)

if git ls-remote "https://github.com/$repo.git" HEAD 2>/dev/null | grep -q .; then
    gh repo clone "$repo" "$work/lapal" -- -q
else
    git init -q -b main "$work/lapal"
    git -C "$work/lapal" remote add origin "https://github.com/$repo.git"
fi
git -C "$work/lapal" rm -rq --ignore-unmatch .
git archive "$commit" | tar -x -C "$work/lapal"
login="$(gh api user --jq .login)"
id="$(gh api user --jq .id)"
git -C "$work/lapal" add -A
git -C "$work/lapal" -c user.name="$login" -c user.email="$id+$login@users.noreply.github.com" commit -q -m "Lapal $version"
git -C "$work/lapal" -c user.name="$login" -c user.email="$id+$login@users.noreply.github.com" tag -a "$tag" -m "Lapal $version"
git -C "$work/lapal" push -q origin main "$tag"

notes="$work/notes.md"
awk -v v="## $version " 'index($0, v) == 1 {on = 1; next} /^## / {on = 0} on' "$src/CHANGELOG.md" > "$notes"
cat >> "$notes" <<EOF

**설치:** \`Lapal-$version.dmg\`를 열고 Lapal을 Applications로 끌어다 놓으세요. 아직 Apple 공증 전이라 처음 열 때 Finder에서 우클릭 → 열기를 눌러야 해요. 받은 파일은 \`.sha256\`으로 확인할 수 있어요.
EOF
gh release create "$tag" -R "$repo" --title "Lapal $version" --notes-file "$notes" \
    "$dist/Lapal-$version.dmg" "$dist/Lapal-$version.pkg" "$dist/Lapal-$version.dmg.sha256" "$dist/Lapal-$version.pkg.sha256" \
    "$dist/update.json"
echo "https://github.com/$repo/releases/tag/$tag"
