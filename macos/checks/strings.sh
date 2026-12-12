#!/bin/sh
# Lists UI strings that have no Korean entry in Resources/ko.lproj/Localizable.strings.
set -eu
cd "$(dirname "$0")/.."
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
swift build -Xswiftc -emit-localized-strings -Xswiftc -emit-localized-strings-path -Xswiftc "$out" >/dev/null
python3 - "$out" <<'PY'
import glob, json, re, subprocess, sys
keys = {e["key"] for f in glob.glob(sys.argv[1] + "/*.stringsdata") for e in json.load(open(f))["tables"].get("Localizable", [])}
# The shortcuts sheet looks its strings up at run time.
src = open("Sources/PeerNotesMac/DocumentView.swift").read()
block = src[src.index("let groups"):src.index("var body", src.index("let groups"))]
keys |= set(re.findall(r'"((?:[^"\\]|\\.)*)"\)', block)) | set(re.findall(r'\("([A-Z][a-z]+)", \[', block))
ko = json.loads(subprocess.run(["plutil", "-convert", "json", "-o", "-", "Resources/ko.lproj/Localizable.strings"], capture_output=True, check=True).stdout)
# Strings that read the same in every language.
missing = sorted(k for k in keys - ko.keys() if re.search(r"[A-Za-z]{2}", k.replace("%lld", "").replace("%@", "")) and k != "Twill")
for k in missing: print("missing Korean:", k)
sys.exit(1 if missing else 0)
PY
echo "every UI string has a Korean entry"
