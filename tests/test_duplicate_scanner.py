from contextlib import redirect_stderr, redirect_stdout
import io
import json
import sys
import tempfile
from types import SimpleNamespace
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "modules"))
from duplicate_scanner import (
    VideoFile,
    find_near_duplicate_groups,
    group_exact_duplicates,
    scan,
)


class DuplicateScannerTests(unittest.TestCase):
    def setUp(self):
        self.temp_dir = tempfile.TemporaryDirectory()
        self.root = Path(self.temp_dir.name)

    def tearDown(self):
        self.temp_dir.cleanup()

    def media_file(
        self,
        name,
        digest,
        *,
        directory="Movie",
        size=100,
        duration=120.0,
        width=1920,
        height=1080,
        fingerprints=(0, 0, 0, 0, 0, 0, 0, 0),
    ):
        path = self.root / directory / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.touch()
        return VideoFile(
            path=path,
            digest=digest,
            size=size,
            mtime_ns=path.stat().st_mtime_ns,
            duration=duration,
            width=width,
            height=height,
            fingerprints=fingerprints,
        )

    def test_exact_groups_only_include_repeated_hashes(self):
        first = self.media_file("movie.mp4", "same")
        duplicate = self.media_file("movie-1.mp4", "same", size=120)
        unique = self.media_file("trailer.mp4", "other")
        same_content_other_folder = self.media_file("movie.mp4", "same", directory="Other")

        groups = group_exact_duplicates([unique, duplicate, first, same_content_other_folder])

        self.assertEqual([[first, duplicate]], groups)

    def test_near_matches_allow_different_size_and_resolution_in_same_folder(self):
        first = self.media_file("episode.mkv", "first")
        second = self.media_file(
            "episode-1.mp4",
            "second",
            size=55,
            width=1280,
            height=720,
            duration=121.0,
            fingerprints=(1, 0, 0, 0, 0, 0, 0, 0),
        )

        self.assertEqual([[first, second]], find_near_duplicate_groups([second, first]))

    def test_near_matches_exclude_other_folders_and_different_content(self):
        first = self.media_file("episode.mkv", "first")
        other_folder = self.media_file("episode-copy.mkv", "second", directory="Other")
        different_video = self.media_file(
            "trailer.mkv",
            "third",
            fingerprints=(2**64 - 1,) * 8,
        )
        different_duration = self.media_file(
            "extended.mkv",
            "fourth",
            duration=150.0,
        )

        self.assertEqual([], find_near_duplicate_groups([
            first, other_folder, different_video, different_duration,
        ]))

    def test_scan_deletes_confirmed_exact_copy_and_only_selected_similar_copy(self):
        movie = self.root / "Movie" / "episode.mkv"
        exact_copy = self.root / "Movie" / "episode-1.mkv"
        different_quality = self.root / "Movie" / "episode-low.mkv"
        movie.parent.mkdir(parents=True)
        movie.write_bytes(b"identical video bytes")
        exact_copy.write_bytes(b"identical video bytes")
        different_quality.write_bytes(b"re-encoded video bytes")

        def fake_media_command(command, **_kwargs):
            if command[0] == "ffprobe":
                resolution = (1280, 720) if "low" in command[-1] else (1920, 1080)
                return SimpleNamespace(stdout=json.dumps({
                    "streams": [{"width": resolution[0], "height": resolution[1]}],
                    "format": {"duration": "120"},
                }))
            frame = bytes([127]) * (9 * 8)
            return SimpleNamespace(stdout=frame * 8)

        with (
            patch("duplicate_scanner.shutil.which", return_value="/usr/bin/fake"),
            patch("duplicate_scanner.subprocess.run", side_effect=fake_media_command),
            patch("builtins.input", side_effect=["y", "2"]),
            redirect_stdout(io.StringIO()),
        ):
            result = scan(self.root / "Movie")

        self.assertEqual(0, result)
        self.assertTrue(movie.exists())
        self.assertFalse(exact_copy.exists())
        self.assertFalse(different_quality.exists())

    def test_exact_hash_cleanup_still_runs_without_ffmpeg(self):
        first = self.root / "Movie" / "episode.mkv"
        duplicate = self.root / "Movie" / "episode-1.mkv"
        first.parent.mkdir(parents=True)
        first.write_bytes(b"identical video bytes")
        duplicate.write_bytes(b"identical video bytes")

        with (
            patch("duplicate_scanner.shutil.which", return_value=None),
            patch("builtins.input", return_value="y"),
            redirect_stdout(io.StringIO()),
            redirect_stderr(io.StringIO()),
        ):
            result = scan(self.root / "Movie")

        self.assertEqual(1, result)
        self.assertTrue(first.exists())
        self.assertFalse(duplicate.exists())


if __name__ == "__main__":
    unittest.main()
