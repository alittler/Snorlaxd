#!/usr/bin/env python3
import argparse
import math
import os
from pathlib import Path
import shutil
import subprocess
import sys


VIDEO_EXTENSIONS = {
    ".3g2", ".3gp", ".avi", ".flv", ".m2ts", ".m4v", ".mkv", ".mov",
    ".mp4", ".mpeg", ".mpg", ".mts", ".ogv", ".ts", ".vob", ".webm",
    ".wmv",
}
FFPROBE_TIMEOUT_SECONDS = 60
IGNORED_FFPROBE_DIAGNOSTIC = "Referenced QT chapter track not found"


class ScanError(Exception):
    pass


def list_video_files(root):
    paths = []

    def raise_walk_error(error):
        raise error

    for current, directories, filenames in os.walk(
        root,
        followlinks=False,
        onerror=raise_walk_error,
    ):
        directories[:] = sorted(
            name for name in directories
            if not (Path(current) / name).is_symlink()
        )
        for filename in sorted(filenames):
            path = Path(current) / filename
            if path.suffix.lower() not in VIDEO_EXTENSIONS or path.is_symlink():
                continue
            if path.is_file():
                paths.append(path)
    return sorted(paths)


def file_signature(path):
    stat_result = path.stat()
    return (
        stat_result.st_dev,
        stat_result.st_ino,
        stat_result.st_size,
        stat_result.st_mtime_ns,
        stat_result.st_ctime_ns,
    )


def format_duration(duration):
    hours = int(duration // 3600)
    minutes = int((duration % 3600) // 60)
    seconds = duration % 60
    return f"{hours:02d}:{minutes:02d}:{seconds:06.3f}"


def probe_media_duration(path):
    command = [
        "ffprobe", "-v", "error",
        "-show_entries", "format=duration",
        "-of", "default=noprint_wrappers=1:nokey=1",
        str(path),
    ]
    try:
        result = subprocess.run(
            command,
            check=True,
            capture_output=True,
            text=True,
            timeout=FFPROBE_TIMEOUT_SECONDS,
        )
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired, OSError) as error:
        detail = getattr(error, "stderr", "") or str(error)
        if isinstance(detail, bytes):
            detail = detail.decode("utf-8", errors="replace")
        raise ScanError(f"ffprobe could not read the file: {detail.strip()}") from error

    diagnostics = result.stderr or ""
    errors = [
        line for line in diagnostics.splitlines()
        if IGNORED_FFPROBE_DIAGNOSTIC not in line
    ]
    if errors:
        raise ScanError(f"ffprobe reported an error: {' '.join(errors).strip()}")

    try:
        duration = float(result.stdout.strip())
    except ValueError as error:
        raise ScanError("ffprobe did not return a valid duration.") from error
    if not math.isfinite(duration) or duration <= 0:
        raise ScanError("ffprobe returned a non-positive or invalid duration.")
    return duration


def scan(root):
    try:
        root = Path(root).resolve(strict=True)
    except OSError as error:
        raise ScanError(f"Media folder does not exist or cannot be accessed: {error}") from error
    if not root.is_dir():
        raise ScanError(f"Media path is not a directory: {root}")

    print(f"[ INFO ] Checking media files in {root} with ffprobe...")
    try:
        paths = list_video_files(root)
    except OSError as error:
        raise ScanError(f"Could not list media files: {error}") from error

    if not paths:
        print("[ INFO ] No video files found.")
        return 0
    if shutil.which("ffprobe") is None:
        raise ScanError("ffprobe is required to check media files.")

    valid_count = 0
    failed_count = 0
    for path in paths:
        try:
            signature_before = file_signature(path)
            duration = probe_media_duration(path)
            if file_signature(path) != signature_before:
                raise ScanError("File changed while it was being checked.")
        except (OSError, ScanError) as error:
            print(f"[ ERROR ] {path}: {error}", file=sys.stderr)
            failed_count += 1
            continue

        print(
            f"[  OK  ] {path.relative_to(root)}"
            f" | Duration: {format_duration(duration)} ({duration:.3f}s)"
        )
        valid_count += 1

    print(
        f"[ INFO ] Check complete: {len(paths)} video file(s), "
        f"{valid_count} readable with a duration, {failed_count} failed."
    )
    print("[ INFO ] This checks container metadata and duration; it does not decode every packet.")
    return 1 if failed_count else 0


def main():
    parser = argparse.ArgumentParser(description="Check video file metadata and duration with ffprobe.")
    parser.add_argument("folder", type=Path, help="Movies or TV Shows folder to check")
    args = parser.parse_args()
    try:
        return scan(args.folder)
    except ScanError as error:
        print(f"[ ERROR ] {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
