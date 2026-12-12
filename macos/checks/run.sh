#!/bin/sh
set -eu
cd "$(dirname "$0")"
out="${TMPDIR:-/tmp}/peer-notes-checks"
swiftc -o "$out" ../Sources/PeerNotesMac/Blocks.swift ../Sources/PeerNotesMac/InkModel.swift main.swift
"$out"
# Lecture cues stand alone.
swiftc -o "$out-cues" ../Sources/PeerNotesMac/LectureCues.swift cues/main.swift
"$out-cues"
# The TLS feed decodes what Turtleneck really sends.
swiftc -o "$out-feed" ../Sources/PeerNotesMac/TLSFeed.swift feed/main.swift
"$out-feed"
