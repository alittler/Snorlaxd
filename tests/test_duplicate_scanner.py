from contextlib import redirect_stderr, redirect_stdout
import io
import json
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "modules"))
from duplicate_scanner import (
    ScanError,
    VideoFile,
    frame_fingerprints,
    find_near_duplicate_groups,
    probe_media,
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
        *,
        directory="Movie",
        size=100,
        duration=120.0,
        width=1920,
        height=1080,
        frame_rate=24.0,
        fingerprints=(0, 0, 0, 0, 0, 0, 0, 0),
    ):
        path = self.root / directory / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.touch()
        return VideoFile(
            path=path,
            size=size,
            mtime_ns=path.stat().st_mtime_ns,
            duration=duration,
            width=width,
            height=height,
            frame_rate=frame_rate,
            fingerprints=fingerprints,
        )

    def test_possible_matches_use_duration_and_frames_not_size_or_resolution(self):
        first = self.media_file("episode.mkv")
        second = self.media_file(
            "episode-1.mp4",
            size=55,
            width=1280,
            height=720,
            frame_rate=25.0,
            duration=121.0,
            fingerprints=(1, 0, 0, 0, 0, 0, 0, 0),
        )

        self.assertEqual([[first, second]], find_near_duplicate_groups([second, first]))

    def test_possible_matches_exclude_other_folders_and_different_content(self):
        first = self.media_file("episode.mkv")
        other_folder = self.media_file("episode-copy.mkv", directory="Other")
        different_video = self.media_file(
            "trailer.mkv",
            fingerprints=(2**64 - 1,) * 8,
        )
        different_duration = self.media_file("extended.mkv", duration=150.0)

        self.assertEqual([], find_near_duplicate_groups([
            first, other_folder, different_video, different_duration,
        ]))

    def test_probe_media_reads_rational_frame_rate(self):
        metadata = {
            "streams": [{
                "width": 1280,
                "height": 720,
                "avg_frame_rate": "0/0",
                "r_frame_rate": "30000/1001",
            }],
            "format": {"duration": "120"},
        }
        with patch(
            "duplicate_scanner.subprocess.run",
            return_value=SimpleNamespace(stdout=json.dumps(metadata)),
        ):
            duration, width, height, frame_rate = probe_media(Path("video.mkv"))

        self.assertEqual((120.0, 1280, 720), (duration, width, height))
        self.assertAlmostEqual(30000 / 1001, frame_rate)

    def test_probe_media_rejects_ffprobe_reported_errors(self):
        metadata = {
            "streams": [{"width": 1280, "height": 720, "avg_frame_rate": "24/1"}],
            "format": {"duration": "120"},
        }
        with patch(
            "duplicate_scanner.subprocess.run",
            return_value=SimpleNamespace(
                stdout=json.dumps(metadata),
                stderr="Packet corrupt (stream = 0, dts = 42).",
            ),
        ):
            with self.assertRaisesRegex(ScanError, "Packet corrupt"):
                probe_media(Path("video.mkv"))

    def test_frame_fingerprints_seek_to_evenly_spaced_samples(self):
        frame = bytes(range(9 * 8))
        with patch(
            "duplicate_scanner.subprocess.run",
            return_value=SimpleNamespace(stdout=frame),
        ) as run:
            fingerprints = frame_fingerprints(Path("video.mkv"), 120)

        self.assertEqual(8, len(fingerprints))
        self.assertEqual(8, run.call_count)
        commands = [call.args[0] for call in run.call_args_list]
        self.assertEqual(
            ["7.500000", "22.500000", "37.500000", "52.500000",
             "67.500000", "82.500000", "97.500000", "112.500000"],
            [command[command.index("-ss") + 1] for command in commands],
        )
        self.assertTrue(all("-frames:v" in command for command in commands))

    def test_frame_fingerprints_stop_when_ffmpeg_times_out(self):
        with patch(
            "duplicate_scanner.subprocess.run",
            side_effect=subprocess.TimeoutExpired("ffmpeg", 60),
        ):
            with self.assertRaisesRegex(ScanError, "timed out while sampling frame 1/8"):
                frame_fingerprints(Path("video.mkv"), 120)

    def test_scan_reviews_matches_and_caches_metadata_without_sha(self):
        movie = self.root / "Movie" / "episode.mkv"
        duplicate = self.root / "Movie" / "episode-1.mkv"
        movie.parent.mkdir(parents=True)
        movie.write_bytes(b"same video data")
        duplicate.write_bytes(b"same video data")

        def fake_probe(path):
            width = 1280 if "episode-1" in path.name else 1920
            return 120.0, width, 720 if width == 1280 else 1080, 24000 / 1001

        with (
            patch("duplicate_scanner.shutil.which", return_value="/usr/bin/fake"),
            patch("duplicate_scanner.probe_media", side_effect=fake_probe),
            patch("duplicate_scanner.frame_fingerprints", return_value=(0,) * 8),
            patch("builtins.input", return_value="2"),
            redirect_stdout(io.StringIO()) as output,
        ):
            result = scan(self.root / "Movie", self.root / "history.json")

        self.assertEqual(0, result)
        self.assertTrue(movie.exists())
        self.assertFalse(duplicate.exists())
        self.assertIn("Possible same video", output.getvalue())

        history = json.loads((self.root / "history.json").read_text(encoding="utf-8"))
        root_history = history["roots"][str(movie.parent.resolve())]
        cache = root_history["cache"]
        self.assertIn("episode.mkv", cache)
        self.assertNotIn("sha256", cache["episode.mkv"])
        self.assertEqual(1920, cache["episode.mkv"]["width"])
        self.assertAlmostEqual(24000 / 1001, cache["episode.mkv"]["frame_rate"])
        self.assertEqual(8, len(cache["episode.mkv"]["fingerprints"]))
        daily_records = next(iter(root_history["scans_by_date"].values()))["files"]
        self.assertNotIn("sha256", daily_records[0])
        outcomes = {entry["path"]: entry["result"] for entry in daily_records}
        self.assertEqual("deleted_similar", outcomes["episode-1.mkv"])

        with (
            patch("duplicate_scanner.shutil.which", return_value=None),
            patch("duplicate_scanner.probe_media", side_effect=AssertionError("cache miss")),
            patch("duplicate_scanner.frame_fingerprints", side_effect=AssertionError("cache miss")),
            redirect_stdout(io.StringIO()) as output,
        ):
            result = scan(self.root / "Movie", self.root / "history.json")

        self.assertEqual(0, result)
        self.assertIn("prioritized 1 unchanged previously scanned file(s)", output.getvalue())

    def test_changed_file_reloads_only_its_cached_properties(self):
        first = self.root / "Movie" / "episode.mkv"
        second = self.root / "Movie" / "episode-1.mkv"
        first.parent.mkdir(parents=True)
        first.write_bytes(b"video version one")
        second.write_bytes(b"video version one copy")

        with (
            patch("duplicate_scanner.shutil.which", return_value="/usr/bin/fake"),
            patch("duplicate_scanner.probe_media", return_value=(120.0, 1920, 1080, 24.0)),
            patch("duplicate_scanner.frame_fingerprints", return_value=(0,) * 8),
            patch("builtins.input", return_value=""),
            redirect_stdout(io.StringIO()),
        ):
            self.assertEqual(0, scan(self.root / "Movie", self.root / "history.json"))

        second.write_bytes(b"changed video version with a new size")
        with (
            patch("duplicate_scanner.shutil.which", return_value="/usr/bin/fake"),
            patch(
                "duplicate_scanner.probe_media",
                return_value=(120.0, 1920, 1080, 24.0),
            ) as probe,
            patch(
                "duplicate_scanner.frame_fingerprints",
                return_value=(0,) * 8,
            ) as frame_scan,
            patch("builtins.input", return_value=""),
            redirect_stdout(io.StringIO()),
        ):
            self.assertEqual(0, scan(self.root / "Movie", self.root / "history.json"))

        probe.assert_called_once_with(second.resolve())
        frame_scan.assert_called_once_with(second.resolve(), 120.0)

    def test_comparison_requires_ffmpeg_tools_and_never_deletes_without_review(self):
        first = self.root / "Movie" / "episode.mkv"
        second = self.root / "Movie" / "episode-1.mkv"
        first.parent.mkdir(parents=True)
        first.write_bytes(b"same video data")
        second.write_bytes(b"same video data")

        with (
            patch(
                "duplicate_scanner.shutil.which",
                side_effect=lambda command: "/usr/bin/ffprobe" if command == "ffprobe" else None,
            ),
            redirect_stdout(io.StringIO()),
            redirect_stderr(io.StringIO()),
        ):
            with self.assertRaisesRegex(ScanError, "property-based video comparison"):
                scan(self.root / "Movie", self.root / "history.json")

        self.assertTrue(first.exists())
        self.assertTrue(second.exists())

    def test_scan_reports_unreadable_single_file_without_frame_comparison(self):
        video = self.root / "Movie" / "incomplete.mkv"
        video.parent.mkdir(parents=True)
        video.write_bytes(b"partial video")

        with (
            patch("duplicate_scanner.shutil.which", return_value="/usr/bin/ffprobe"),
            patch(
                "duplicate_scanner.probe_media",
                side_effect=ScanError("Invalid data found when processing input"),
            ),
            redirect_stdout(io.StringIO()) as output,
            redirect_stderr(io.StringIO()) as errors,
        ):
            result = scan(self.root / "Movie", self.root / "history.json")

        self.assertEqual(1, result)
        self.assertIn("incomplete.mkv", errors.getvalue())
        self.assertIn("failed media validation", output.getvalue())


if __name__ == "__main__":
    unittest.main()
