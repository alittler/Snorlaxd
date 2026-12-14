#!/usr/bin/env python3
import argparse
from collections import defaultdict
from dataclasses import dataclass, replace
from datetime import datetime
from fractions import Fraction
import json
import math
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time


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
FFMPEG_TIMEOUT_SECONDS = 60
FRAME_FINGERPRINT_TIMEOUT_SECONDS = 120


class ScanError(Exception):
    pass


@dataclass(frozen=True)
class VideoFile:
    path: Path
    size: int
    mtime_ns: int
    duration: float = 0.0
    width: int = 0
    height: int = 0
    frame_rate: float = 0.0
    fingerprints: tuple = ()
    device: int = 0
    inode: int = 0
    ctime_ns: int = 0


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


def default_history_path():
    explicit_path = os.environ.get("SNORLAXD_DUPLICATE_HISTORY_FILE")
    if explicit_path:
        return Path(explicit_path)
    state_dir = os.environ.get("SNORLAXD_STATE_DIR")
    if state_dir:
        return Path(state_dir) / "duplicate-scan-history.json"
    state_root = Path(os.environ.get("XDG_STATE_HOME", Path.home() / ".local" / "state"))
    return state_root / "snorlaxd" / "duplicate-scan-history.json"


def load_scan_history(history_path, root):
    if history_path.is_symlink():
        raise ScanError(f"Refusing to use a symlink for scan history: {history_path}")
    if not history_path.exists():
        return {"schema_version": 1, "roots": {}}, {}
    try:
        history = json.loads(history_path.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as error:
        raise ScanError(f"Could not read duplicate scan history {history_path}: {error}") from error
    if not isinstance(history, dict) or history.get("schema_version") != 1:
        raise ScanError(f"Unsupported or invalid duplicate scan history: {history_path}")

    roots = history.get("roots")
    if not isinstance(roots, dict):
        raise ScanError(f"Invalid roots section in duplicate scan history: {history_path}")
    root_history = roots.get(str(root), {})
    if not isinstance(root_history, dict):
        raise ScanError(f"Invalid history for media folder {root}: {history_path}")
    cache = root_history.get("cache", {})
    if not isinstance(cache, dict):
        raise ScanError(f"Invalid file cache for media folder {root}: {history_path}")
    scans_by_date = root_history.get("scans_by_date", {})
    if not isinstance(scans_by_date, dict):
        raise ScanError(f"Invalid date groups for media folder {root}: {history_path}")
    for date_key, day_record in scans_by_date.items():
        if (
            not isinstance(date_key, str)
            or not re.fullmatch(r"\d{4}-\d{2}-\d{2}", date_key)
            or not isinstance(day_record, dict)
            or not isinstance(day_record.get("files"), list)
            or any(
                not isinstance(record, dict)
                or not isinstance(record.get("path"), str)
                for record in day_record["files"]
            )
        ):
            raise ScanError(f"Invalid dated scan record in {history_path}")
        for record in day_record["files"]:
            record.pop("sha256", None)
            record.pop("sample_sha256", None)
    for relative_path, record in cache.items():
        if not isinstance(relative_path, str) or not isinstance(record, dict):
            raise ScanError(f"Invalid cached file record in {history_path}")
    return history, cache


def save_scan_history(history_path, history, root, files, outcomes, scanned_at):
    root_key = str(root)
    root_history = history["roots"].setdefault(root_key, {})
    current_cache = {}
    daily_files = []
    for media_file in sorted(files, key=lambda item: item.path.relative_to(root).as_posix()):
        relative_path = media_file.path.relative_to(root).as_posix()
        outcome = outcomes.get(relative_path, "scanned")
        daily_files.append({
            "path": relative_path,
            "size": media_file.size,
            "mtime_ns": media_file.mtime_ns,
            "duration": media_file.duration,
            "width": media_file.width,
            "height": media_file.height,
            "frame_rate": media_file.frame_rate,
            "result": outcome,
        })
        if outcome.startswith("deleted_"):
            continue
        current_cache[relative_path] = {
            "size": media_file.size,
            "mtime_ns": media_file.mtime_ns,
            "ctime_ns": media_file.ctime_ns,
            "device": media_file.device,
            "inode": media_file.inode,
            "duration": media_file.duration,
            "width": media_file.width,
            "height": media_file.height,
            "frame_rate": media_file.frame_rate,
            "fingerprints": list(media_file.fingerprints),
        }

    date_key = scanned_at.date().isoformat()
    root_history["cache"] = current_cache
    scans_by_date = root_history.setdefault("scans_by_date", {})
    day_record = scans_by_date.get(date_key, {})
    previous_files = day_record.get("files", []) if isinstance(day_record, dict) else []
    daily_files_by_path = {
        record["path"]: record
        for record in previous_files
        if isinstance(record, dict) and isinstance(record.get("path"), str)
    }
    daily_files_by_path.update({record["path"]: record for record in daily_files})
    scans_by_date[date_key] = {
        "scanned_at": scanned_at.isoformat(timespec="seconds"),
        "files": sorted(daily_files_by_path.values(), key=lambda record: record["path"]),
    }

    temporary_path = None
    try:
        history_path.parent.mkdir(parents=True, exist_ok=True)
        if history_path.is_symlink():
            raise ScanError(f"Refusing to overwrite a symlink for scan history: {history_path}")
        with tempfile.NamedTemporaryFile(
            mode="w",
            encoding="utf-8",
            dir=history_path.parent,
            prefix=f".{history_path.name}.",
            delete=False,
        ) as history_file:
            temporary_path = Path(history_file.name)
            os.fchmod(history_file.fileno(), 0o600)
            json.dump(history, history_file, indent=2, sort_keys=True)
            history_file.write("\n")
            history_file.flush()
            os.fsync(history_file.fileno())
        os.replace(temporary_path, history_path)
    except (OSError, TypeError, ValueError) as error:
        if temporary_path is not None:
            temporary_path.unlink(missing_ok=True)
        raise ScanError(f"Could not save duplicate scan history {history_path}: {error}") from error


def make_video_file(path, root, cache):
    stat_result = path.lstat()
    if not stat.S_ISREG(stat_result.st_mode):
        raise ScanError(f"Not a regular file: {path}")
    relative_path = path.relative_to(root).as_posix()
    cached = cache.get(relative_path)
    if (
        isinstance(cached, dict)
        and cached.get("size") == stat_result.st_size
        and cached.get("mtime_ns") == stat_result.st_mtime_ns
        and cached.get("ctime_ns") == stat_result.st_ctime_ns
        and cached.get("device") == stat_result.st_dev
        and cached.get("inode") == stat_result.st_ino
    ):
        try:
            fingerprints = tuple(int(value) for value in cached.get("fingerprints", []))
            if any(value < 0 or value >= 2**64 for value in fingerprints):
                raise ValueError("invalid frame fingerprint")
            duration = float(cached.get("duration", 0))
            frame_rate = float(cached.get("frame_rate", 0))
            width = int(cached.get("width", 0))
            height = int(cached.get("height", 0))
            if (
                not math.isfinite(duration)
                or not math.isfinite(frame_rate)
                or duration < 0
                or frame_rate < 0
                or width < 0
                or height < 0
            ):
                raise ValueError("invalid cached media metadata")
            return VideoFile(
                path=path,
                size=stat_result.st_size,
                mtime_ns=stat_result.st_mtime_ns,
                duration=duration,
                width=width,
                height=height,
                frame_rate=frame_rate,
                fingerprints=fingerprints,
                device=stat_result.st_dev,
                inode=stat_result.st_ino,
                ctime_ns=stat_result.st_ctime_ns,
            ), True
        except (TypeError, ValueError):
            pass
    return VideoFile(
        path=path,
        size=stat_result.st_size,
        mtime_ns=stat_result.st_mtime_ns,
        device=stat_result.st_dev,
        inode=stat_result.st_ino,
        ctime_ns=stat_result.st_ctime_ns,
    ), False


def file_signature_matches(media_file):
    try:
        current = media_file.path.lstat()
    except OSError:
        return False
    return (
        stat.S_ISREG(current.st_mode)
        and current.st_size == media_file.size
        and current.st_mtime_ns == media_file.mtime_ns
        and current.st_ctime_ns == media_file.ctime_ns
        and current.st_dev == media_file.device
        and current.st_ino == media_file.inode
    )


def preferred_path_order(media_file):
    has_copy_suffix = COPY_SUFFIX.search(media_file.path.stem) is not None
    return has_copy_suffix, str(media_file.path)


def quality_path_order(media_file):
    resolution = media_file.width * media_file.height
    return -resolution, -media_file.frame_rate, -media_file.size, preferred_path_order(media_file)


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
        "-show_entries", "stream=width,height,avg_frame_rate,r_frame_rate:format=duration",
        "-of", "json", str(path),
    ]
    try:
        result = subprocess.run(
            command,
            check=True,
            capture_output=True,
            text=True,
            timeout=FFMPEG_TIMEOUT_SECONDS,
        )
        if getattr(result, "stderr", "").strip():
            raise ScanError(f"ffprobe reported an error: {result.stderr.strip()}")
        metadata = json.loads(result.stdout)
        stream = metadata["streams"][0]
        duration = float(metadata["format"]["duration"])
        width = int(stream["width"])
        height = int(stream["height"])
        frame_rate = 0.0
        for frame_rate_text in (
            stream.get("avg_frame_rate"),
            stream.get("r_frame_rate"),
        ):
            try:
                candidate_rate = float(Fraction(frame_rate_text))
            except (TypeError, ValueError, ZeroDivisionError):
                continue
            if math.isfinite(candidate_rate) and candidate_rate > 0:
                frame_rate = candidate_rate
                break
    except (
        subprocess.CalledProcessError,
        subprocess.TimeoutExpired,
        OSError,
        KeyError,
        IndexError,
        ValueError,
        json.JSONDecodeError,
    ) as error:
        detail = getattr(error, "stderr", "") or str(error)
        if isinstance(detail, bytes):
            detail = detail.decode("utf-8", errors="replace")
        raise ScanError(f"Could not read video metadata: {detail.strip()}") from error
    if (
        not math.isfinite(duration)
        or duration <= 0
        or width <= 0
        or height <= 0
        or not math.isfinite(frame_rate)
        or frame_rate < 0
    ):
        raise ScanError("Video metadata has an invalid duration or resolution.")
    return duration, width, height, frame_rate


def frame_fingerprints(path, duration):
    deadline = time.monotonic() + FRAME_FINGERPRINT_TIMEOUT_SECONDS
    frame_size = FINGERPRINT_WIDTH * FINGERPRINT_HEIGHT
    fingerprints = []
    for sample_index in range(FINGERPRINT_SAMPLES):
        timestamp = duration * (sample_index + 0.5) / FINGERPRINT_SAMPLES
        remaining_time = deadline - time.monotonic()
        if remaining_time <= 0:
            raise ScanError(
                f"Sampling video frames exceeded {FRAME_FINGERPRINT_TIMEOUT_SECONDS} seconds."
            )
        print(
            f"[ INFO ] Sampling frame {sample_index + 1}/{FINGERPRINT_SAMPLES} "
            f"at {timestamp:.1f}s...",
            flush=True,
        )
        command = [
            "ffmpeg", "-v", "error", "-ss", f"{timestamp:.6f}", "-i", str(path),
            "-map", "0:v:0", "-frames:v", "1",
            "-vf",
            f"scale={FINGERPRINT_WIDTH}:{FINGERPRINT_HEIGHT}:flags=area,format=gray",
            "-f", "rawvideo", "-pix_fmt", "gray", "pipe:1",
        ]
        try:
            result = subprocess.run(
                command,
                check=True,
                capture_output=True,
                timeout=min(FFMPEG_TIMEOUT_SECONDS, remaining_time),
            )
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired, OSError) as error:
            stderr = getattr(error, "stderr", b"") or b""
            if isinstance(stderr, bytes):
                detail = stderr.decode("utf-8", errors="replace").strip()
            else:
                detail = stderr.strip()
            if isinstance(error, subprocess.TimeoutExpired):
                detail = detail or (
                    f"timed out while sampling frame {sample_index + 1}/"
                    f"{FINGERPRINT_SAMPLES}"
                )
            raise ScanError(f"Could not fingerprint video frames: {detail or error}") from error

        frame = result.stdout
        if len(frame) != frame_size:
            raise ScanError("ffmpeg did not return one complete sample frame.")
        fingerprint = 0
        for row in range(FINGERPRINT_HEIGHT):
            row_offset = row * FINGERPRINT_WIDTH
            for column in range(FINGERPRINT_WIDTH - 1):
                fingerprint <<= 1
                if frame[row_offset + column] > frame[row_offset + column + 1]:
                    fingerprint |= 1
        fingerprints.append(fingerprint)
    return tuple(fingerprints)


def prepare_near_duplicate_candidates(files):
    by_directory = defaultdict(list)
    for media_file in files:
        by_directory[media_file.path.parent].append(media_file)

    prepared = []
    validation_failures = 0
    for directory_files in by_directory.values():
        metadata = {}
        for media_file in directory_files:
            if (
                media_file.duration > 0
                and media_file.width > 0
                and media_file.height > 0
            ):
                metadata[media_file.path] = media_file
                continue
            try:
                print(f"[ INFO ] Reading video properties: {media_file.path.name}")
                duration, width, height, frame_rate = probe_media(media_file.path)
                metadata[media_file.path] = replace(
                    media_file,
                    duration=duration,
                    width=width,
                    height=height,
                    frame_rate=frame_rate,
                )
            except ScanError as error:
                print(
                    f"[ ERROR ] Could not validate {media_file.path}: {error}",
                    file=sys.stderr,
                )
                validation_failures += 1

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
                    if candidate.fingerprints:
                        fingerprint_cache[candidate.path] = candidate.fingerprints
                        continue
                    try:
                        print(f"[ INFO ] Sampling video frames: {candidate.path.name}")
                        fingerprint_cache[candidate.path] = frame_fingerprints(
                            candidate.path, candidate.duration
                        )
                    except ScanError as error:
                        print(f"[ WARN ] {candidate.path}: {error}", file=sys.stderr)
                        fingerprint_cache[candidate.path] = None

        for media_file in directory_files:
            info = metadata.get(media_file.path)
            cached_fingerprints = info.fingerprints if info is not None else ()
            fingerprints = fingerprint_cache.get(media_file.path, cached_fingerprints)
            if info is not None:
                prepared.append(replace(info, fingerprints=fingerprints or ()))
    return prepared, validation_failures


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


def unchanged_since_scan(media_file):
    try:
        stat_result = media_file.path.lstat()
    except OSError as error:
        print(f"[ WARN ] Preserving {media_file.path}: {error}", file=sys.stderr)
        return False
    if (
        not stat.S_ISREG(stat_result.st_mode)
        or stat_result.st_size != media_file.size
        or stat_result.st_mtime_ns != media_file.mtime_ns
        or stat_result.st_ctime_ns != media_file.ctime_ns
        or stat_result.st_dev != media_file.device
        or stat_result.st_ino != media_file.inode
    ):
        print(f"[ WARN ] Preserving changed file: {media_file.path}", file=sys.stderr)
        return False
    return True


def delete_file(media_file, root, outcomes, result):
    relative_path = media_file.path.relative_to(root).as_posix()
    if not unchanged_since_scan(media_file):
        return False
    try:
        media_file.path.unlink()
    except OSError as error:
        print(f"[ ERROR ] Could not delete {media_file.path}: {error}", file=sys.stderr)
        return False
    print(f"[ DELETED ] {display_path(media_file.path, root)}")
    outcomes[relative_path] = result
    return True


def review_near_duplicate_groups(groups, root, outcomes):
    failures = 0
    for group_number, group in enumerate(groups, 1):
        print(f"\nPossible same video (metadata and sampled frames; group {group_number}):")
        for index, media_file in enumerate(group, 1):
            resolution = f"{media_file.width}x{media_file.height}"
            print(
                f"  [{index}] {display_path(media_file.path, root)}"
                f" | {format_size(media_file.size)} | {resolution}"
                f" | {media_file.duration:.1f}s | {media_file.frame_rate:.3g} fps"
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
                if not delete_file(group[index - 1], root, outcomes, "deleted_similar"):
                    failures += 1
            break
    return failures


def scan(root, history_path=None):
    try:
        root = root.resolve(strict=True)
    except OSError as error:
        raise ScanError(f"Media folder does not exist or cannot be accessed: {error}") from error
    if not root.is_dir():
        raise ScanError(f"Media path is not a directory: {root}")

    history_path = Path(history_path) if history_path else default_history_path()
    history, cache = load_scan_history(history_path, root)
    scanned_at = datetime.now().astimezone()
    print(f"[ INFO ] Scanning {root} for possible same-video files...")
    print(f"[ INFO ] Scan history: {history_path}")
    try:
        paths = list_video_files(root)
        paths.sort(key=lambda path: (
            path.relative_to(root).as_posix() not in cache,
            path.relative_to(root).as_posix(),
        ))
        files = []
        cached_count = 0
        for path in paths:
            media_file, cache_hit = make_video_file(path, root, cache)
            files.append(media_file)
            cached_count += int(cache_hit)
    except (OSError, ScanError) as error:
        raise ScanError(f"Could not scan media files: {error}") from error

    outcomes = {
        media_file.path.relative_to(root).as_posix(): "scanned"
        for media_file in files
    }
    if cached_count:
        print(
            f"[ INFO ] Reused cached scan metadata and prioritized "
            f"{cached_count} unchanged previously scanned file(s)."
        )
    if not files:
        print("[ INFO ] No video files found.")
        save_scan_history(history_path, history, root, files, outcomes, scanned_at)
        return 0

    by_directory = defaultdict(list)
    for media_file in files:
        by_directory[media_file.path.parent].append(media_file)
    has_comparison_pairs = any(len(group) > 1 for group in by_directory.values())
    needs_metadata_probe = any(
        media_file.duration <= 0
        or media_file.width <= 0
        or media_file.height <= 0
        for media_file in files
    )
    if needs_metadata_probe and shutil.which("ffprobe") is None:
        raise ScanError("Missing ffprobe; media validation requires FFprobe.")
    if has_comparison_pairs and shutil.which("ffmpeg") is None:
        raise ScanError(
            "Missing ffmpeg; property-based video comparison requires FFmpeg."
        )

    near_candidates, validation_failures = prepare_near_duplicate_candidates(files)
    prepared_by_path = {media_file.path: media_file for media_file in near_candidates}
    files = [prepared_by_path.get(media_file.path, media_file) for media_file in files]
    near_candidates = files
    near_groups = find_near_duplicate_groups(near_candidates)
    save_scan_history(history_path, history, root, files, outcomes, scanned_at)
    deletion_failures = 0
    if near_groups:
        deletion_failures += review_near_duplicate_groups(near_groups, root, outcomes)
    else:
        print("[ INFO ] No possible same-video matches found.")

    save_scan_history(history_path, history, root, files, outcomes, scanned_at)
    print(
        f"[ INFO ] Scan complete: {len(paths)} video file(s), "
        f"{len(near_groups)} possible same-video group(s), "
        f"{validation_failures} file(s) failed media validation."
    )
    return 1 if deletion_failures or validation_failures else 0


def main():
    parser = argparse.ArgumentParser(description="Find and review duplicate media files.")
    parser.add_argument("folder", type=Path, help="Movies or TV Shows folder to scan")
    parser.add_argument("--history-file", type=Path, help="Override the persistent scan-history file")
    args = parser.parse_args()
    try:
        return scan(args.folder, args.history_file)
    except ScanError as error:
        print(f"[ ERROR ] {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
