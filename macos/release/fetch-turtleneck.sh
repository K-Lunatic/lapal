#!/bin/sh
# Puts the latest Turtleneck release, checked against its published SHA-256, into <folder>/Turtleneck for bundling:
# skills/university-agent, LICENSE and VERSION. Usage: fetch-turtleneck.sh <empty folder>
set -eu
out="$1"
base="https://github.com/K-Lunatic/Turtleneck/releases/latest/download"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
curl -fsSL -o "$work/turtleneck-source.zip" "$base/turtleneck-source.zip"
curl -fsSL -o "$work/turtleneck-source.sha256" "$base/turtleneck-source.sha256"
expected="$(awk '{print $1; exit}' "$work/turtleneck-source.sha256")"
actual="$(shasum -a 256 "$work/turtleneck-source.zip" | awk '{print $1}')"
[ -n "$expected" ] && [ "$expected" = "$actual" ] || { echo "Turtleneck checksum mismatch" >&2; exit 1; }
ditto -x -k "$work/turtleneck-source.zip" "$work/src"
root="$(dirname "$(dirname "$(find "$work/src" -path '*/skills/university-agent/scripts/run_agent.py' | head -1)")")"
top="$(dirname "$(dirname "$root")")"
[ -f "$root/scripts/run_agent.py" ] || { echo "Turtleneck release has no skill folder" >&2; exit 1; }
mkdir -p "$out/Turtleneck/skills"
ditto "$root" "$out/Turtleneck/skills/university-agent"
rm -rf "$out/Turtleneck/skills/university-agent/tests"
find "$out/Turtleneck" -name __pycache__ -type d -prune -exec rm -rf {} +
version="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["version"])' "$top/plugin.json")"
printf '%s\n' "$version" > "$out/Turtleneck/VERSION"
# The source archive leaves the license out; it is taken from the same tag.
curl -fsSL -o "$out/Turtleneck/LICENSE" "https://raw.githubusercontent.com/K-Lunatic/Turtleneck/v$version/LICENSE"
cat "$out/Turtleneck/VERSION"
