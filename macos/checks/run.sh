#!/bin/sh
set -eu
cd "$(dirname "$0")"
out="${TMPDIR:-/tmp}/lapal-checks"
swiftc -o "$out" ../Sources/Lapal/Blocks.swift ../Sources/Lapal/InkModel.swift main.swift
"$out"
# Lecture cues stand alone.
swiftc -o "$out-cues" ../Sources/Lapal/LectureCues.swift cues/main.swift
"$out-cues"
# The TLS feed decodes what Turtleneck really sends.
swiftc -o "$out-feed" ../Sources/Lapal/TLSFeed.swift feed/main.swift
"$out-feed"
# Encrypted backups: back up, refuse a wrong key, open, restore at launch (in a throwaway folder).
backup_dir="$(mktemp -d)"
swiftc -o "$out-backup" ../Sources/Lapal/Backup.swift backup/stub.swift backup/main.swift
LAPAL_DATA_DIR="$backup_dir/Lapal" "$out-backup" "$backup_dir"
rm -rf "$backup_dir"
defaults delete lapal-checks-backup >/dev/null 2>&1 || true
# The move from Peer Notes (folders and settings), in a throwaway folder.
migration_dir="$(mktemp -d)"
swiftc -o "$out-migration" ../Sources/Lapal/Migration.swift migration/main.swift
"$out-migration" "$migration_dir"
rm -rf "$migration_dir"
# Keychain-backed, AES-GCM encrypted session metadata round-trip.
session_dir="$(mktemp -d)"
swiftc -parse-as-library -o "$out-session" ../Sources/Lapal/SessionVault.swift session/main.swift
LAPAL_DATA_DIR="$session_dir/Lapal" "$out-session" "$session_dir/session"
rm -rf "$session_dir"
