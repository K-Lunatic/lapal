import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parents[1] / "tools"))
from inspect_notability import inspect_ntb


class NotabilityInspectorTests(unittest.TestCase):
    def test_lists_zip_metadata_without_extracting(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "자료구조.ntb"
            with zipfile.ZipFile(path, "w") as archive:
                archive.writestr("metadata.json", b"private metadata")
                archive.writestr("audio/lecture.m4a", b"audio")
            result = inspect_ntb(path)
            self.assertEqual(result["format"], "zip")
            self.assertEqual(result["entryCount"], 2)
            self.assertTrue(all("private metadata" not in str(item) for item in result["entries"]))

    def test_marks_path_traversal_entries(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "bad.ntb"
            with zipfile.ZipFile(path, "w") as archive:
                archive.writestr("../outside.bin", b"x")
            self.assertTrue(inspect_ntb(path)["unsafeEntryName"])

    def test_non_archive_is_not_loaded_or_rejected(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "unknown.ntb"
            path.write_bytes(b"not an archive")
            result = inspect_ntb(path)
            self.assertEqual(result["format"], "unknown")


if __name__ == "__main__":
    unittest.main()
