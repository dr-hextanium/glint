#!/usr/bin/env python3
"""Tests how make-emoji.py and make-places.py check their downloads. Uses no network and writes only to a temporary folder."""

import contextlib
import hashlib
import importlib.util
import io
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.dont_write_bytecode = True


def script(name):
    spec = importlib.util.spec_from_file_location(name.replace("-", "_"), Path(__file__).with_name(f"{name}.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class Emoji(unittest.TestCase):
    URL = "https://example.invalid/data.txt"

    def setUp(self):
        self.emoji = script("make-emoji")

    def download(self, data, pinned, accept_new=False):
        with mock.patch.dict(self.emoji.SHA256, {self.URL: pinned}, clear=True), \
             mock.patch("urllib.request.urlopen", return_value=io.BytesIO(data)), \
             contextlib.redirect_stdout(io.StringIO()) as output:
            return self.emoji.download(self.URL, accept_new), output.getvalue()

    def test_every_download_is_pinned(self):
        self.assertEqual(set(self.emoji.SHA256), {
            self.emoji.EMOJI_TEST, self.emoji.ANNOTATIONS, self.emoji.DERIVED_ANNOTATIONS})
        for pinned in self.emoji.SHA256.values():
            self.assertRegex(pinned, "^[0-9a-f]{64}$")

    def test_the_pinned_file_is_used(self):
        self.assertEqual(self.download(b"good", hashlib.sha256(b"good").hexdigest()), ("good", ""))

    def test_another_file_is_refused(self):
        with self.assertRaises(SystemExit) as stop:
            self.download(b"bad", "0" * 64)
        for part in (self.URL, "0" * 64, hashlib.sha256(b"bad").hexdigest(), "--accept-new"):
            self.assertIn(part, str(stop.exception))

    def test_a_new_file_can_be_accepted(self):
        text, output = self.download(b"new", "0" * 64, accept_new=True)
        self.assertEqual(text, "new")
        self.assertIn(hashlib.sha256(b"new").hexdigest(), output)

    def test_a_refused_file_leaves_the_output_alone(self):
        with tempfile.TemporaryDirectory() as folder:
            output = Path(folder) / "emoji.json"
            output.write_text("old")
            with mock.patch.object(self.emoji, "OUTPUT", output), mock.patch.object(sys, "argv", ["make-emoji.py"]), \
                 mock.patch("urllib.request.urlopen", side_effect=lambda *_, **__: io.BytesIO(b"bad")), \
                 self.assertRaises(SystemExit):
                self.emoji.main()
            self.assertEqual(output.read_text(), "old")


class Places(unittest.TestCase):
    OLD = "source\nAsia/Tokyo,Europe/Paris\nTexas|Ohio\nLyon|1\nNara|0\nParis|1|0\n"

    def setUp(self):
        self.places = script("make-places")

    def test_the_hash_is_printed(self):
        with tempfile.TemporaryDirectory() as folder, contextlib.redirect_stdout(io.StringIO()) as output:
            (Path(folder) / "a.txt").write_bytes(b"data")
            self.assertEqual(self.places.load(Path(folder), "a.txt"), b"data")
        self.assertIn(f"{hashlib.sha256(b'data').hexdigest()}  a.txt", output.getvalue())

    def test_the_hash_of_a_download_is_printed(self):
        with mock.patch("urllib.request.urlopen", return_value=io.BytesIO(b"data")), \
             contextlib.redirect_stdout(io.StringIO()) as output:
            self.assertEqual(self.places.load(None, "a.txt"), b"data")
        self.assertIn(hashlib.sha256(b"data").hexdigest(), output.getvalue())

    def test_changes_are_by_meaning(self):
        # The numbers of the zones and states moved, which is no change by itself.
        new = "source\nAsia/Seoul,Asia/Tokyo,Europe/Paris\nOhio|Texas\nLyon|0\nParis|2|1\nSeoul|0\n"
        self.assertEqual(self.places.changes(self.OLD, new), [
            "1 added, 1 removed, 1 changed",
            "added: Seoul (Asia/Seoul)", "removed: Nara (Asia/Tokyo)",
            "changed: Lyon (Europe/Paris) to Lyon (Asia/Seoul)"])

    def test_no_changes(self):
        self.assertEqual(self.places.changes(self.OLD, self.OLD), ["0 added, 0 removed, 0 changed"])

    def test_without_an_old_file_everything_is_new(self):
        self.assertEqual(self.places.changes("", self.OLD)[0], "3 added, 0 removed, 0 changed")

    def test_many_changes_are_cut_short(self):
        new = self.OLD + "".join(f"Town {number:03}|0\n" for number in range(100))
        lines = self.places.changes(self.OLD, new)
        self.assertEqual(lines[0], "100 added, 0 removed, 0 changed")
        self.assertEqual(lines[-1], "added: 80 more")
        self.assertEqual(len(lines), 22)


if __name__ == "__main__":
    unittest.main()
