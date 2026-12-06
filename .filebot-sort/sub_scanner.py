import os
import re
import requests
import subprocess

TMDB_API_KEY = os.environ.get("TMDB_API_KEY", "")
MOVIES_DIR = os.environ.get("MOVIES_DIR", "")
TARGET_FILE = os.environ.get("TARGET_FILE", "")
REPORT_FILE = os.environ.get("REPORT_FILE", "")

VIDEO_EXTS = ('.mkv', '.mp4', '.m4v', '.avi')
SUB_EXTS = ('.srt', '.sub', '.vtt', '.ass')

def query_tmdb(title, year=None, tmdb_id=None):
    if tmdb_id:
        url = f"https://api.themoviedb.org/3/movie/{tmdb_id}"
        params = {"api_key": TMDB_API_KEY}
        try:
            res = requests.get(url, params=params, timeout=10)
            if res.status_code == 200:
                data = res.json()
                return data.get("original_language", "en"), data.get("title", title), tmdb_id
        except Exception:
            pass

    search_url = "https://api.themoviedb.org/3/search/movie"
    params = {"api_key": TMDB_API_KEY, "query": title}
    if year:
        params["year"] = year

    try:
        res = requests.get(search_url, params=params, timeout=10)
        res.raise_for_status()
        results = res.json().get("results", [])
        if results:
            first = results[0]
            return first.get("original_language", "en"), first.get("title", title), first.get("id")
    except Exception:
        pass

    return "en", title, tmdb_id

def has_existing_subtitles(folder_path, video_file):
    base_name = os.path.splitext(video_file)[0]
    for root, _, files in os.walk(folder_path):
        for f in files:
            if f.lower().endswith(SUB_EXTS):
                if base_name.lower() in f.lower() or '.en.' in f.lower() or 'eng' in f.lower():
                    return True

    try:
        cmd = [
            "ffprobe", "-v", "error",
            "-select_streams", "s",
            "-show_entries", "stream=index:stream_tags=language",
            "-of", "csv=p=0",
            os.path.join(folder_path, video_file)
        ]
        out = subprocess.check_output(cmd, stderr=subprocess.DEVNULL, text=True)
        if "eng" in out.lower() or "en" in out.lower():
            return True
    except Exception:
        pass

    return False

def main():
    if not os.path.exists(MOVIES_DIR):
        print(f"[ ERROR ] Directory {MOVIES_DIR} does not exist.")
        return

    all_foreign_entries = []
    missing_sub_targets = []

    print(f"[ INFO ] Scanning {MOVIES_DIR} and querying TMDb...\n")

    for folder in sorted(os.listdir(MOVIES_DIR)):
        folder_path = os.path.join(MOVIES_DIR, folder)
        if not os.path.isdir(folder_path):
            continue

        tmdb_match = re.search(r'\{tmdb-(\d+)\}', folder, re.IGNORECASE)
        tmdb_id = tmdb_match.group(1) if tmdb_match else None

        year_match = re.search(r'^(.*?)\s*\((\d{4})\)', folder)
        if year_match:
            title = year_match.group(1).strip()
            year = year_match.group(2)
        else:
            title = re.sub(r'\s*\{tmdb-\d+\}', '', folder).strip()
            year = None

        orig_lang, _, _ = query_tmdb(title, year, tmdb_id)

        if orig_lang != "en":
            print(f"[ FOUND FOREIGN ] '{folder}' -> Language: [{orig_lang.upper()}]")
            for root, _, files in os.walk(folder_path):
                for file in files:
                    if file.lower().endswith(VIDEO_EXTS):
                        full_path = os.path.join(root, file)
                        sub_found = has_existing_subtitles(root, file)
                        status_tag = "[SUBTITLE OK]" if sub_found else "[NEEDS SUBTITLE]"
                        
                        all_foreign_entries.append(f"{status_tag} {full_path}")

                        if not sub_found:
                            missing_sub_targets.append(full_path)
        else:
            print(f"[ SKIP ENGLISH ] '{folder}' -> Language: [EN]")

    if TARGET_FILE:
        with open(TARGET_FILE, 'w', encoding='utf-8') as f:
            f.write("# Foreign Movie Subtitle Audit Manifest\n")
            f.write("# Updated automatically during Option 09 Foreign Subtitle Scan\n\n")
            for entry in all_foreign_entries:
                f.write(entry + "\n")
        print(f"\n[ OK ] Updated tracking file: {TARGET_FILE} ({len(all_foreign_entries)} entries recorded)")

    if missing_sub_targets:
        tmp_download_list = "/tmp/missing_subs.txt"
        with open(tmp_download_list, 'w', encoding='utf-8') as f:
            for path in missing_sub_targets:
                f.write(path + "\n")

        print(f"\n[ INFO ] Running FileBot subtitle fetch for {len(missing_sub_targets)} missing target(s)...")
        subprocess.run(["filebot", "-get-subtitles", f"@{tmp_download_list}", "--lang", "en", "-non-strict", "-no-xattr"])
        os.remove(tmp_download_list)
    else:
        print("[ INFO ] All foreign movies already have subtitles. Skipping FileBot download step.")

if __name__ == "__main__":
    main()
