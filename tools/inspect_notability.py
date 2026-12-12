#!/usr/bin/env python3
"""Inspect a Notability export without extracting or loading its contents."""
from __future__ import annotations

import argparse
import json
import sys
import zipfile
from pathlib import Path, PurePosixPath

_MAX_ENTRIES = 100_000
_CANDIDATE_WORDS = ("metadata", "note", "ink", "audio", "record", "transcri", "pdf")


def _entry_kind(name: str) -> str:
    lower = name.lower()
    return "candidate" if any(word in lower for word in _CANDIDATE_WORDS) else "other"


def _unsafe_name(name: str) -> bool:
    path = PurePosixPath(name)
    return path.is_absolute() or ".." in path.parts


def inspect_ntb(path: Path) -> dict[str, object]:
    path = path.expanduser()
    stat = path.stat()
    result: dict[str, object] = {"fileName": path.name, "byteSize": stat.st_size, "format": "unknown"}
    if not zipfile.is_zipfile(path):
        return result
    entries: list[dict[str, object]] = []
    total_size = 0
    unsafe = False
    with zipfile.ZipFile(path) as archive:
        infos = archive.infolist()
        if len(infos) > _MAX_ENTRIES:
            raise ValueError(f"archive has too many entries: {len(infos)}")
        for info in infos:
            name = info.filename
            unsafe = unsafe or _unsafe_name(name)
            total_size += info.file_size
            entries.append({"name": name, "byteSize": info.file_size,
                            "compressedSize": info.compress_size,
                            "kind": _entry_kind(name), "directory": info.is_dir()})
    result.update({"format": "zip", "entryCount": len(entries),
                   "uncompressedByteSize": total_size, "unsafeEntryName": unsafe,
                   "entries": entries})
    return result


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("path", type=Path, help="local .ntb file")
    args = parser.parse_args(argv)
    try:
        print(json.dumps(inspect_ntb(args.path), ensure_ascii=False, indent=2))
    except (OSError, ValueError, zipfile.BadZipFile) as error:
        print(f"inspect failed: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
