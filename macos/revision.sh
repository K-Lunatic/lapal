#!/bin/sh
# Prints "<commit> <changes>" for the source tree: the app stamps it at build time and compares it to see an update.
set -eu
cd "$(dirname "$0")/.."
commit="$(git rev-parse HEAD)"
changes="$({ git diff HEAD --binary; git ls-files -o --exclude-standard -z | xargs -0 shasum 2>/dev/null || true; } | shasum | cut -c1-12)"
printf '%s %s\n' "$commit" "$changes"
