from contextlib import redirect_stderr, redirect_stdout
import io
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "modules"))
from media_validation import ScanError, probe_media_duration, scan


class MediaValidationTests(unittest.TestCase):
    def setUp(self):
        self.temp_dir = tempfile.TemporaryDirectory()
        self.root = Path(self.temp_dir.name)

    def tearDown(self):
        self.temp_dir.cleanup()

    def video_file(self, relative_path, content=b"video data"):
        path = self.root / relative_path
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(content)
        return path

    def test_probe_uses_ffprobe_duration_command(self):
        with patch(
            "media_validation.subprocess.run",
            return_value=subprocess.CompletedProcess(
                args=["ffprobe"],
                returncode=0,
                stdout="2582.125\n",
                stderr="",
            ),
        ) as run:
            duration = probe_media_duration(Path("video.mp4"))

        self.assertEqual(2582.125, duration)
        command = run.call_args.args[0]
        self.assertEqual(
            [
                "ffprobe", "-v", "error",
                "-show_entries", "format=duration",
                "-of", "default=noprint_wrappers=1:nokey=1",
                "video.mp4",
            ],
            command,
        )

    def test_probe_ignores_nonfatal_qt_chapter_diagnostic(self):
        with patch(
            "media_validation.subprocess.run",
            return_value=subprocess.CompletedProcess(
                args=["ffprobe"],
                returncode=0,
                stdout="120\n",
                stderr="Referenced QT chapter track not found",
            ),
        ):
            self.assertEqual(120.0, probe_media_duration(Path("video.mp4")))

    def test_probe_rejects_ffprobe_errors_and_invalid_durations(self):
        with patch(
            "media_validation.subprocess.run",
            return_value=subprocess.CompletedProcess(
                args=["ffprobe"],
                returncode=0,
                stdout="120\n",
                stderr="Permission denied",
            ),
        ):
            with self.assertRaisesRegex(ScanError, "Permission denied"):
                probe_media_duration(Path("video.mp4"))

        with patch(
            "media_validation.subprocess.run",
            return_value=subprocess.CompletedProcess(
                args=["ffprobe"],
                returncode=0,
                stdout="N/A\n",
                stderr="",
            ),
        ):
            with self.assertRaisesRegex(ScanError, "valid duration"):
                probe_media_duration(Path("video.mp4"))

    def test_scan_checks_nested_files_reports_durations_and_failures(self):
        valid = self.video_file("Movie One/video.mp4")
        incomplete = self.video_file("TV/Season 1/incomplete.mkv")
        self.video_file("TV/Season 1/readme.txt")

        def fake_probe(path):
            if path == incomplete.resolve():
                raise ScanError("Invalid data found when processing input")
            return 2582.125

        with (
            patch("media_validation.shutil.which", return_value="/usr/bin/ffprobe"),
            patch("media_validation.probe_media_duration", side_effect=fake_probe),
            redirect_stdout(io.StringIO()) as output,
            redirect_stderr(io.StringIO()) as errors,
        ):
            result = scan(self.root)

        self.assertEqual(1, result)
        self.assertIn("Movie One/video.mp4", output.getvalue())
        self.assertIn("00:43:02.125", output.getvalue())
        self.assertIn(str(incomplete), errors.getvalue())
        self.assertIn("1 failed", output.getvalue())
        self.assertTrue(valid.exists())
        self.assertTrue(incomplete.exists())

    def test_scan_reports_file_changed_during_probe(self):
        video = self.video_file("Movie/video.mp4")

        def change_during_probe(path):
            path.write_bytes(b"changed while reading")
            return 120.0

        with (
            patch("media_validation.shutil.which", return_value="/usr/bin/ffprobe"),
            patch("media_validation.probe_media_duration", side_effect=change_during_probe),
            redirect_stdout(io.StringIO()),
            redirect_stderr(io.StringIO()) as errors,
        ):
            result = scan(self.root)

        self.assertEqual(1, result)
        self.assertIn("changed while it was being checked", errors.getvalue())


if __name__ == "__main__":
    unittest.main()
