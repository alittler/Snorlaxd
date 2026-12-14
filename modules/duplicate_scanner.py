#!/usr/bin/env python3
import argparse
from collections import defaultdict
from dataclasses import dataclass
import hashlib
import json
import math
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys


VIDEO_EXTENSIONS = {
    ".3g2", ".3gp", ".avi", ".flv", ".m2ts", ".m4v", ".mkv", ".mov",
    ".mp4", ".mpeg", ".mpg", ".mts", ".ogv", ".ts", ".vob", ".webm",
    ".wmv",
}
FINGERPRINT_SAMPLES = 8
FINGERPRINT_WIDTH = 9
FINGERPRINT_HEIGHT = 8
MAX_FRAME_HASH_DISTANCE = 8
MIN_MATCHING_FRAME_RATIO = 0.875
COPY_SUFFIX = re.compile(r"(?:[- _]\d+|\s*\(\d+\))$")


class ScanError(Exception):
    pass


@dataclass(frozen=True)
class VideoFile:
    path: Path
    digest: str
    size: int
    mtime_ns: int
    duration: float = 0.0
    width: int = 0
    height: int = 0
    fingerprints: tuple = ()


def list_video_files(root):
    paths = []

    def raise_walk_error(error):
        raise error

    for current, directories, filenames in os.walk(root, followlinks=False, onerror=raise_walk_error):
        directories[:] = sorted(
            name for name in directories
            if not (Path(current) / name).is_symlink()
        )
        for filename in sorted(filenames):
            path = Path(current) / filename
            if path.suffix.lower() not in VIDEO_EXTENSIONS or path.is_symlink():
                continue
            if not path.is_file():
                continue
            paths.append(path)
    return sorted(paths)


def sha256_file(path):
    digest = hashlib.sha256()
    with path.open("rb") as media_file:
        for block in iter(lambda: media_file.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def make_video_file(path):
    stat_result = path.lstat()
    if not stat.S_ISREG(stat_result.st_mode):
        raise ScanError(f"Not a regular file: {path}")
    return VideoFile(
        path=path,
        digest=sha256_file(path),
        size=stat_result.st_size,
        mtime_ns=stat_result.st_mtime_ns,
    )


def group_exact_duplicates(files):
    groups = defaultdict(list)
    for media_file in files:
        groups[(media_file.path.parent, media_file.digest)].append(media_file)
    return [
        sorted(group, key=preferred_path_order)
        for group in groups.values()
        if len(group) > 1
    ]


def preferred_path_order(media_file):
    has_copy_suffix = COPY_SUFFIX.search(media_file.path.stem) is not None
    return has_copy_suffix, str(media_file.path)


def quality_path_order(media_file):
    resolution = media_file.width * media_file.height
    return -resolution, -media_file.size, preferred_path_order(media_file)


def duration_matches(first, second):
    tolerance = max(2.0, max(first.duration, second.duration) * 0.01)
    return abs(first.duration - second.duration) <= tolerance


def hash_distance(first, second):
    return bin(first ^ second).count("1")


def fingerprints_match(first, second):
    if len(first.fingerprints) < 4 or len(first.fingerprints) != len(second.fingerprints):
        return False
    distances = [
        hash_distance(left, right)
        for left, right in zip(first.fingerprints, second.fingerprints)
    ]
    matching = sum(distance <= MAX_FRAME_HASH_DISTANCE for distance in distances)
    return (
        matching / len(distances) >= MIN_MATCHING_FRAME_RATIO
        and sum(distances) / len(distances) <= MAX_FRAME_HASH_DISTANCE
    )


def find_near_duplicate_groups(files):
    by_directory = defaultdict(list)
    for media_file in files:
        by_directory[media_file.path.parent].append(media_file)

    groups = []
    for directory_files in by_directory.values():
        if len(directory_files) < 2:
            continue
        parents = list(range(len(directory_files)))

        def find(index):
            while parents[index] != index:
                parents[index] = parents[parents[index]]
                index = parents[index]
            return index

        def union(first, second):
            first_root = find(first)
            second_root = find(second)
            if first_root != second_root:
                parents[second_root] = first_root

        for first_index, first in enumerate(directory_files):
            for second_index in range(first_index + 1, len(directory_files)):
                second = directory_files[second_index]
                if duration_matches(first, second) and fingerprints_match(first, second):
                    union(first_index, second_index)

        components = defaultdict(list)
        for index, media_file in enumerate(directory_files):
            components[find(index)].append(media_file)
        groups.extend(
            sorted(group, key=quality_path_order)
            for group in components.values()
            if len(group) > 1
        )
    return sorted(groups, key=lambda group: quality_path_order(group[0]))


def probe_media(path):
    command = [
        "ffprobe", "-v", "error", "-select_streams", "v:0",
        "-show_entries", "stream=width,height:format=duration",
        "-of", "json", str(path),
    ]
    try:
        result = subprocess.run(command, check=True, capture_output=True, text=True)
        metadata = json.loads(result.stdout)
        stream = metadata["streams"][0]
        duration = float(metadata["format"]["duration"])
        width = int(stream["width"])
        height = int(stream["height"])
    except (
        subprocess.CalledProcessError,
        OSError,
        KeyError,
        IndexError,
        ValueError,
        json.JSONDecodeError,
    ) as error:
        detail = getattr(error, "stderr", "") or str(error)
        raise ScanError(f"Could not read video metadata: {detail.strip()}") from error
    if not math.isfinite(duration) or duration <= 0 or width <= 0 or height <= 0:
        raise ScanError("Video metadata has an invalid duration or resolution.")
    return duration, width, height


def frame_fingerprints(path, duration):
    sample_rate = FINGERPRINT_SAMPLES / duration
    filter_expression = (
        f"fps={sample_rate:.12f},"
        f"scale={FINGERPRINT_WIDTH}:{FINGERPRINT_HEIGHT}:flags=area,format=gray"
    )
    command = [
        "ffmpeg", "-v", "error", "-i", str(path),
        "-vf", filter_expression, "-frames:v", str(FINGERPRINT_SAMPLES),
        "-f", "rawvideo", "-pix_fmt", "gray", "pipe:1",
    ]
    try:
        result = subprocess.run(command, check=True, capture_output=True)
    except (subprocess.CalledProcessError, OSError) as error:
        stderr = getattr(error, "stderr", b"") or b""
        detail = stderr.decode("utf-8", errors="replace").strip()
        raise ScanError(f"Could not fingerprint video frames: {detail or error}") from error

    frame_size = FINGERPRINT_WIDTH * FINGERPRINT_HEIGHT
    fingerprints = []
    for offset in range(0, len(result.stdout), frame_size):
        frame = result.stdout[offset:offset + frame_size]
        if len(frame) != frame_size:
            raise ScanError("ffmpeg returned an incomplete video frame.")
        fingerprint = 0
        for row in range(FINGERPRINT_HEIGHT):
            row_offset = row * FINGERPRINT_WIDTH
            for column in range(FINGERPRINT_WIDTH - 1):
                fingerprint <<= 1
                if frame[row_offset + column] > frame[row_offset + column + 1]:
                    fingerprint |= 1
        fingerprints.append(fingerprint)
    if len(fingerprints) < 4:
        raise ScanError("ffmpeg could not extract enough sample frames.")
    return tuple(fingerprints)


def prepare_near_duplicate_candidates(files):
    by_directory = defaultdict(list)
    for media_file in files:
        by_directory[media_file.path.parent].append(media_file)

    prepared = []
    for directory_files in by_directory.values():
        if len(directory_files) < 2:
            prepared.extend(directory_files)
            continue
        metadata = {}
        for media_file in directory_files:
            try:
                duration, width, height = probe_media(media_file.path)
                metadata[media_file.path] = VideoFile(
                    path=media_file.path,
                    digest=media_file.digest,
                    size=media_file.size,
                    mtime_ns=media_file.mtime_ns,
                    duration=duration,
                    width=width,
                    height=height,
                )
            except ScanError as error:
                print(f"[ WARN ] {media_file.path}: {error}", file=sys.stderr)

        fingerprint_cache = {}
        for first_index, first in enumerate(directory_files):
            first_info = metadata.get(first.path)
            if first_info is None:
                continue
            for second in directory_files[first_index + 1:]:
                second_info = metadata.get(second.path)
                if second_info is None or not duration_matches(first_info, second_info):
                    continue
                for candidate in (first_info, second_info):
                    if candidate.path in fingerprint_cache:
                        continue
                    try:
                        fingerprint_cache[candidate.path] = frame_fingerprints(
                            candidate.path, candidate.duration
                        )
                    except ScanError as error:
                        print(f"[ WARN ] {candidate.path}: {error}", file=sys.stderr)
                        fingerprint_cache[candidate.path] = None

        for media_file in directory_files:
            info = metadata.get(media_file.path)
            fingerprints = fingerprint_cache.get(media_file.path)
            if info is not None and fingerprints is not None:
                prepared.append(VideoFile(
                    path=info.path,
                    digest=info.digest,
                    size=info.size,
                    mtime_ns=info.mtime_ns,
                    duration=info.duration,
                    width=info.width,
                    height=info.height,
                    fingerprints=fingerprints,
                ))
    return prepared


def display_path(path, root):
    try:
        return str(path.relative_to(root))
    except ValueError:
        return str(path)


def format_size(size):
    value = float(size)
    for unit in ("B", "KiB", "MiB", "GiB", "TiB"):
        if value < 1024 or unit == "TiB":
            return f"{value:.1f} {unit}" if unit != "B" else f"{int(value)} B"
        value /= 1024
    return f"{size} B"


def unchanged_since_scan(media_file, verify_digest=True):
    try:
        stat_result = media_file.path.lstat()
    except OSError as error:
        print(f"[ WARN ] Preserving {media_file.path}: {error}", file=sys.stderr)
        return False
    if (
        not stat.S_ISREG(stat_result.st_mode)
        or stat_result.st_size != media_file.size
        or stat_result.st_mtime_ns != media_file.mtime_ns
    ):
        print(f"[ WARN ] Preserving changed file: {media_file.path}", file=sys.stderr)
        return False
    if verify_digest:
        try:
            if sha256_file(media_file.path) != media_file.digest:
                print(f"[ WARN ] Preserving changed file: {media_file.path}", file=sys.stderr)
                return False
        except OSError as error:
            print(f"[ WARN ] Preserving {media_file.path}: {error}", file=sys.stderr)
            return False
        try:
            current_stat = media_file.path.lstat()
        except OSError as error:
            print(f"[ WARN ] Preserving {media_file.path}: {error}", file=sys.stderr)
            return False
        if (
            not stat.S_ISREG(current_stat.st_mode)
            or current_stat.st_size != stat_result.st_size
            or current_stat.st_mtime_ns != stat_result.st_mtime_ns
        ):
            print(f"[ WARN ] Preserving changed file: {media_file.path}", file=sys.stderr)
            return False
    return True


def delete_file(media_file, root, verify_digest=True):
    if not unchanged_since_scan(media_file, verify_digest=verify_digest):
        return False
    try:
        media_file.path.unlink()
    except OSError as error:
        print(f"[ ERROR ] Could not delete {media_file.path}: {error}", file=sys.stderr)
        return False
    print(f"[ DELETED ] {display_path(media_file.path, root)}")
    return True


def confirm_exact_deletions(groups, root):
    if not groups:
        return 0
    print(f"\nFound {sum(len(group) - 1 for group in groups)} exact SHA-256 duplicate file(s):")
    removals = []
    for group_number, group in enumerate(groups, 1):
        print(f"  Group {group_number} (keep: {display_path(group[0].path, root)})")
        for duplicate in group[1:]:
            print(f"    delete: {display_path(duplicate.path, root)} ({format_size(duplicate.size)})")
            removals.append(duplicate)
    try:
        answer = input("Delete all listed exact duplicates, keeping one copy per hash? [y/N]: ")
    except EOFError:
        answer = ""
    if answer.strip().lower() not in {"y", "yes"}:
        print("Exact duplicate files were left unchanged.")
        return 0

    failures = 0
    for duplicate in removals:
        if not delete_file(duplicate, root):
            failures += 1
    return failures


def review_near_duplicate_groups(groups, root):
    failures = 0
    for group_number, group in enumerate(groups, 1):
        print(f"\nLikely same video (similar sampled frames; group {group_number}):")
        for index, media_file in enumerate(group, 1):
            resolution = f"{media_file.width}x{media_file.height}"
            print(
                f"  [{index}] {display_path(media_file.path, root)}"
                f" | {format_size(media_file.size)} | {resolution}"
                f" | {media_file.duration:.1f}s"
            )
        while True:
            try:
                answer = input("Delete file number(s), comma-separated; Enter keeps all: ").strip()
            except EOFError:
                answer = ""
            if not answer or answer == "0":
                break
            try:
                selected = {int(part.strip()) for part in answer.split(",")}
            except ValueError:
                selected = set()
            if (
                not selected
                or min(selected) < 1
                or max(selected) > len(group)
                or len(selected) == len(group)
            ):
                print("Choose valid file numbers and keep at least one copy.")
                continue
            for index in sorted(selected):
                if not delete_file(group[index - 1], root):
                    failures += 1
            break
    return failures


def scan(root):
    try:
        root = root.resolve(strict=True)
    except OSError as error:
        raise ScanError(f"Media folder does not exist or cannot be accessed: {error}") from error
    if not root.is_dir():
        raise ScanError(f"Media path is not a directory: {root}")

    print(f"[ INFO ] Scanning {root} for exact and likely duplicate video files...")
    try:
        paths = list_video_files(root)
        files = [make_video_file(path) for path in paths]
    except (OSError, ScanError) as error:
        raise ScanError(f"Could not scan media files: {error}") from error

    if not files:
        print("[ INFO ] No video files found.")
        return 0

    exact_groups = group_exact_duplicates(files)
    exact_members = {item.path for group in exact_groups for item in group}
    representatives = [
        group[0] for group in exact_groups
    ] + [
        item for item in files if item.path not in exact_members
    ]
    deletion_failures = confirm_exact_deletions(exact_groups, root)

    missing_tools = [name for name in ("ffprobe", "ffmpeg") if shutil.which(name) is None]
    if missing_tools:
        print(
            f"[ ERROR ] Missing {', '.join(missing_tools)}; exact SHA-256 scanning is complete, "
            "but re-encoded copy matching was skipped. Install FFmpeg to enable it.",
            file=sys.stderr,
        )
        return 1

    near_candidates = prepare_near_duplicate_candidates(representatives)
    near_groups = find_near_duplicate_groups(near_candidates)
    if near_groups:
        deletion_failures += review_near_duplicate_groups(near_groups, root)
    else:
        print("[ INFO ] No likely re-encoded duplicates found.")

    print(
        f"[ INFO ] Scan complete: {len(paths)} video file(s), "
        f"{len(exact_groups)} exact duplicate group(s), "
        f"{len(near_groups)} likely re-encoded group(s)."
    )
    return 1 if deletion_failures else 0


def main():
    parser = argparse.ArgumentParser(description="Find and review duplicate media files.")
    parser.add_argument("folder", type=Path, help="Movies or TV Shows folder to scan")
    args = parser.parse_args()
    try:
        return scan(args.folder)
    except ScanError as error:
        print(f"[ ERROR ] {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
