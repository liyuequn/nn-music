#!/usr/bin/env python3
"""Sync local Mac music folders into FreeMusic iOS app sandbox via devicectl."""
from __future__ import annotations
import concurrent.futures
import datetime
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import urllib.parse
import urllib.request
import uuid

DEVICE_ID = os.environ.get("FREEMUSIC_DEVICE_ID", "57378F0B-55F4-5ED0-A544-B76600730122")
BUNDLE_ID = os.environ.get("FREEMUSIC_BUNDLE_ID", "com.liyuequn.freemusic")
DEFAULT_SOURCES = [
    Path.home() / "Music" / "YouTube",
    Path.home() / "Documents" / "文稿",
]

AUDIO_EXTS = {".mp3", ".m4a", ".aac", ".wav", ".flac", ".webm", ".m4s"}

KNOWN_METADATA = {
    "EKBrw8ccgVg": ("赤伶", "HITA"),
    "wp43OdtAAkM": ("Running Up That Hill", "Kate Bush"),
    "EgT_us6AsDg": ("Love You Like A Love Song", "Selena Gomez & The Scene"),
    "chb661WIIHM": ("Yesterday Once More", "Carpenters"),
    "WdT5k0-pj6Y": ("谪仙", "叶里 / 伊格赛听"),
    "HjCStuRoJSo": ("新贵妃醉酒", "李玉刚"),
    "mnNgFJksOWU": ("牵丝戏 (官录纯享版)", "银临"),
    "IbM3EfFFUCg": ("壁上观", "一棵小葱 / 张晓涵"),
    "fjXH5OfVNfY": ("九万字", "黄诗扶"),
    "kMdboXtlDm8": ("男儿志", "刘德华"),
    "2o_xB8k8LJY": ("卷珠帘", "霍尊"),
    "YgEOVbJkywA": ("长路漫漫任我闯", "林子祥"),
    "DYptgVvkVLQ": ("晴天", "周杰伦"),
    "s5Xl5MXboas": ("兰亭序", "周杰伦"),
    "Z8Mqw0b9ADs": ("青花瓷", "周杰伦"),
    "g0zdhwM6_l4": ("虞美人", "平生不晚"),
    "kUvx35Kh09g": ("探窗", "国风新语 / 浮生梦 / 汐音社"),
    "6PUIjE3vGVY": ("春庭雪", "等什么君"),
    "gaBjf9a4NTg": ("红色石头", "李智楠"),
    "i560xPq4TjQ": ("万疆", "李玉刚"),
    "RUqzxvY-viE": ("燕无歇", "蒋雪儿"),
    "2B2IX7yTFvg": ("心中的日月", "王力宏"),
    "EC42Pf6JEJw": ("心中的日月 (合唱版)", "王力宏 / 韩红"),
    "jbsrpqIu_oc": ("关山酒", "等什么君"),
    "lNL6cKEkU3o": ("落了白", "蒋雪儿"),
    "ZiJKTo64BPs": ("虞兮叹", "闻人听書_"),
    "uEzMuh7cKf0": ("辞九门回忆", "等什么君"),
    "ew52G7yfcE0": ("鸳鸯戏", "等什么君"),
    "Cbzr6QKicRc": ("锦鲤抄", "银临"),
    "6E5kMCmObBU": ("牵丝戏", "银临 / Aki阿杰"),
    "lVpY8Vfzim8": ("吹梦到西洲", "黄诗扶 / 妖扬"),
    "RUR49zy4XWE": ("武家坡2021", "龙猛寺宽度"),
}


def find_bin(name: str) -> str:
    found = shutil.which(name)
    if found:
        return found
    for d in ("/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"):
        cand = Path(d) / name
        if cand.is_file():
            return str(cand)
    raise RuntimeError(f"Missing binary: {name}")


FFMPEG = find_bin("ffmpeg")
FFPROBE = find_bin("ffprobe")


def probe_audio(path: Path) -> tuple[float, dict]:
    out = subprocess.check_output(
        [FFPROBE, "-v", "error", "-show_format", "-of", "json", str(path)],
        text=True,
    )
    fmt = json.loads(out).get("format", {})
    duration = float(fmt.get("duration") or 0.0)
    tags = fmt.get("tags") or {}
    return duration, {k.lower(): v for k, v in tags.items() if isinstance(v, str)}


def parse_video_id(stem: str) -> str | None:
    m = re.search(r"\[([A-Za-z0-9_-]{11})\]$", stem)
    return m.group(1) if m else None


def parse_metadata(src: Path, root: Path, tags: dict, video_id: str | None) -> tuple[str, str]:
    stem = src.stem
    if video_id and video_id in KNOWN_METADATA:
        return KNOWN_METADATA[video_id]
    if "linkin park" in stem.lower() and "numb" in stem.lower():
        return ("Numb", "Linkin Park")

    # Handle Bilibili-style titles with 《歌名》
    if src.suffix.lower() == ".m4s" and "《" in stem and "》" in stem:
        m = re.search(r"《([^》]+)》", stem)
        song = m.group(1).strip() if m else stem
        artist = "周杰伦" if "周杰伦" in stem else (tags.get("artist") or "本地音乐")
        return song, artist

    # Prefer embedded ID3 tags if both title & artist are cleanly present
    tag_title = (tags.get("title") or "").strip()
    tag_artist = (tags.get("artist") or "").strip()

    # For "文稿" style files named "歌名 - 歌手.mp3"
    if not video_id and " - " in stem:
        left, right = stem.rsplit(" - ", 1)
        title = left.strip() or tag_title or stem
        artist = right.strip() or tag_artist or "本地音乐"
        return title, artist

    if tag_title and tag_artist:
        return tag_title, tag_artist

    base = re.sub(r"\s*\[[A-Za-z0-9_-]{11}\]$", "", stem).strip()
    base = re.sub(r"『[^』]*』", "", base)
    base = re.sub(r"【[^】]*】", "", base)
    base = re.sub(r"\((?:Official|官方)[^)]*\)", "", base, flags=re.I)
    base = re.sub(r"\[(?:4K|HD|Official)[^\]]*\]", "", base, flags=re.I)
    base = re.sub(r"\s+", " ", base).strip(" -–—|｜")

    if " - " in base:
        left, right = base.split(" - ", 1)
        return right.strip() or base, left.strip() or tag_artist or "本地音乐"
    return tag_title or base, tag_artist or "本地音乐"


def fetch_cover(src_audio: Path, dest_cover: Path, video_id: str | None) -> bool:
    # 1. Try embedded artwork from audio file first
    res = subprocess.run(
        [FFMPEG, "-y", "-v", "error", "-i", str(src_audio), "-an", "-vcodec", "mjpeg", "-frames:v", "1", str(dest_cover)],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    if res.returncode == 0 and dest_cover.is_file() and dest_cover.stat().st_size > 1000:
        return True
    dest_cover.unlink(missing_ok=True)

    # 2. Fetch YouTube thumbnail if we have a real 11-char videoId
    if video_id and re.fullmatch(r"[A-Za-z0-9_-]{11}", video_id):
        for variant in ("hqdefault.jpg", "mqdefault.jpg"):
            url = f"https://i.ytimg.com/vi/{video_id}/{variant}"
            try:
                req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"})
                with urllib.request.urlopen(req, timeout=10) as resp:
                    data = resp.read()
                if len(data) > 2000:
                    dest_cover.write_bytes(data)
                    return True
            except Exception:
                continue
    return False


def strip_decorators(text: str) -> str:
    text = re.sub(r"\([^)]*\)|（[^）]*）|\[[^\]]*\]|【[^】]*】", "", text)
    return text.strip()


def fetch_lrc_for_track(src_audio: Path, dest_lrc: Path, title: str, artist: str, duration: float) -> bool:
    # 1. Reuse sibling .lrc file if present alongside the Mac audio file
    sibling = src_audio.with_suffix(".lrc")
    if sibling.is_file():
        try:
            raw = sibling.read_text("utf-8", errors="ignore").strip()
            if raw:
                dest_lrc.write_text(raw, encoding="utf-8")
                return True
        except Exception:
            pass

    clean_title = strip_decorators(title)
    clean_artist = strip_decorators(re.split(r"[/、,&]", artist)[0])

    # 2. Query LRCLIB /api/get
    try:
        params = {"track_name": clean_title, "artist_name": clean_artist}
        if duration > 10:
            params["duration"] = str(int(round(duration)))
        url = "https://lrclib.net/api/get?" + urllib.parse.urlencode(params)
        req = urllib.request.Request(url, headers={"User-Agent": "NiuNiuMusic/0.2"})
        with urllib.request.urlopen(req, timeout=8) as resp:
            obj = json.loads(resp.read().decode("utf-8"))
        text = (obj.get("syncedLyrics") or obj.get("plainLyrics") or "").strip()
        if text:
            dest_lrc.write_text(text, encoding="utf-8")
            return True
    except Exception:
        pass

    # 3. Fallback LRCLIB /api/search
    for q in (f"{clean_title} {clean_artist}".strip(), clean_title):
        if not q:
            continue
        try:
            url = "https://lrclib.net/api/search?" + urllib.parse.urlencode({"q": q})
            req = urllib.request.Request(url, headers={"User-Agent": "NiuNiuMusic/0.2"})
            with urllib.request.urlopen(req, timeout=8) as resp:
                arr = json.loads(resp.read().decode("utf-8"))
            if not isinstance(arr, list) or not arr:
                continue
            best_score = -999
            best_text = ""
            for item in arr:
                synced = (item.get("syncedLyrics") or "").strip()
                plain = (item.get("plainLyrics") or "").strip()
                if not synced and not plain:
                    continue
                score = 50 if synced else 0
                name = (item.get("trackName") or "").lower()
                if clean_title.lower() in name or name in clean_title.lower():
                    score += 30
                dur = item.get("duration")
                if isinstance(dur, (int, float)) and duration > 10:
                    diff = abs(dur - duration)
                    if diff <= 6:
                        score += 25
                    elif diff <= 15:
                        score += 10
                    elif diff > 45:
                        score -= 25
                if score > best_score:
                    best_score = score
                    best_text = synced or plain
            if best_text:
                dest_lrc.write_text(best_text, encoding="utf-8")
                return True
        except Exception:
            continue
    return False


def main() -> None:
    source_dirs = [Path(arg).expanduser() for arg in sys.argv[1:]] if len(sys.argv) > 1 else [d for d in DEFAULT_SOURCES if d.is_dir()]
    if not source_dirs:
        raise SystemExit("No valid source directories provided.")

    items: list[tuple[Path, Path]] = []
    for root in source_dirs:
        if not root.is_dir():
            print(f"Skipping missing dir: {root}")
            continue
        found = sorted(
            p for p in root.rglob("*")
            if p.is_file() and p.suffix.lower() in AUDIO_EXTS and not p.name.startswith(".")
        )
        print(f"Found {len(found)} audio files in {root}")
        items.extend((p, root) for p in found)

    if not items:
        raise SystemExit("No audio files found to sync.")

    with tempfile.TemporaryDirectory(prefix="freemusic-sync-") as tmp:
        stage_root = Path(tmp) / "FreeMusic"
        tracks_dir = stage_root / "Media" / "Tracks"
        covers_dir = stage_root / "Media" / "Covers"
        lyrics_dir = stage_root / "Media" / "Lyrics"
        tracks_dir.mkdir(parents=True)
        covers_dir.mkdir(parents=True)
        lyrics_dir.mkdir(parents=True)

        # Pull existing library.json from iPhone to merge without losing phone-downloaded tracks
        existing_snapshot = {"tracks": [], "playlists": []}
        existing_json_local = Path(tmp) / "existing_library.json"
        pull = subprocess.run(
            [
                "xcrun", "devicectl", "device", "copy", "from",
                "--device", DEVICE_ID,
                "--domain-type", "appDataContainer",
                "--domain-identifier", BUNDLE_ID,
                "--source", "Documents/FreeMusic/library.json",
                "--destination", str(existing_json_local),
            ],
            capture_output=True,
            text=True,
        )
        if pull.returncode == 0 and existing_json_local.is_file():
            try:
                existing_snapshot = json.loads(existing_json_local.read_text("utf-8"))
                print(f"Loaded existing iPhone library ({len(existing_snapshot.get('tracks', []))} tracks)")
            except Exception:
                pass

        tracks_by_id: dict[str, dict] = {
            t["videoId"]: t for t in existing_snapshot.get("tracks", []) if "videoId" in t
        }
        playlists_by_name: dict[str, dict] = {
            pl["name"]: pl for pl in existing_snapshot.get("playlists", []) if "name" in pl
        }

        cover_jobs: list[tuple[Path, Path, str | None, str]] = []
        lyrics_jobs: list[tuple[Path, Path, str, str, float, str]] = []
        now_iso = datetime.datetime.now(tz=datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

        for src, root in items:
            vid = parse_video_id(src.stem)
            rel_key = str(src.relative_to(root))
            track_id = vid or ("local-" + hashlib.sha1(rel_key.encode("utf-8")).hexdigest()[:11])

            try:
                duration, tags = probe_audio(src)
            except Exception as exc:
                print(f"  Skipping unreadable file {src.name}: {exc}")
                continue

            title, artist = parse_metadata(src, root, tags, vid)
            ext_lower = src.suffix.lower()

            if ext_lower == ".m4s":
                dest_name = f"{track_id}.m4a"
                dest_audio = tracks_dir / dest_name
                print(f"  Remuxing .m4s -> .m4a (lossless): {title} — {artist}")
                subprocess.check_call(
                    [FFMPEG, "-y", "-v", "error", "-i", str(src), "-vn", "-c:a", "copy", "-movflags", "+faststart", str(dest_audio)]
                )
            elif ext_lower == ".webm":
                dest_name = f"{track_id}.m4a"
                dest_audio = tracks_dir / dest_name
                print(f"  Converting .webm -> .m4a: {title} — {artist}")
                subprocess.check_call(
                    [FFMPEG, "-y", "-v", "error", "-i", str(src), "-vn", "-c:a", "aac", "-b:a", "256k", "-movflags", "+faststart", str(dest_audio)]
                )
            else:
                ext = ext_lower.lstrip(".")
                dest_name = f"{track_id}.{ext}"
                dest_audio = tracks_dir / dest_name
                shutil.copy2(src, dest_audio)

            mtime = datetime.datetime.fromtimestamp(src.stat().st_mtime, tz=datetime.timezone.utc)
            created_iso = mtime.strftime("%Y-%m-%dT%H:%M:%SZ")

            entry = {
                "videoId": track_id,
                "title": title,
                "artist": artist,
                "duration": round(duration, 2),
                "audioRelativePath": f"Media/Tracks/{dest_name}",
                "sourceURL": f"https://www.youtube.com/watch?v={vid}" if vid else f"local://{rel_key}",
                "fileSizeBytes": dest_audio.stat().st_size,
                "createdAt": created_iso,
                "playCount": tracks_by_id.get(track_id, {}).get("playCount", 0),
            }
            if existing_cover := tracks_by_id.get(track_id, {}).get("coverRelativePath"):
                entry["coverRelativePath"] = existing_cover
            if existing_lrc := tracks_by_id.get(track_id, {}).get("lyricsRelativePath"):
                entry["lyricsRelativePath"] = existing_lrc
            tracks_by_id[track_id] = entry
            cover_jobs.append((src, covers_dir / f"{track_id}.jpg", vid, track_id))
            lyrics_jobs.append((src, lyrics_dir / f"{track_id}.lrc", title, artist, duration, track_id))

            # If the track lives inside a subfolder (e.g. 人声 / 高音 / dj / 试听列表), map it into a matching playlist
            rel_parts = src.relative_to(root).parts
            if len(rel_parts) >= 2:
                pl_name = rel_parts[0]
                pl = playlists_by_name.get(pl_name)
                if pl is None:
                    pl = {
                        "id": str(uuid.uuid4()),
                        "name": pl_name,
                        "trackIds": [],
                        "createdByAgent": False,
                        "createdAt": now_iso,
                    }
                    playlists_by_name[pl_name] = pl
                if track_id not in pl["trackIds"]:
                    pl["trackIds"].append(track_id)

        print(f"Extracting/fetching cover art for {len(cover_jobs)} tracks...")
        cover_ok = 0
        with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
            futs = {pool.submit(fetch_cover, src, dst, vid): tid for src, dst, vid, tid in cover_jobs}
            for fut in concurrent.futures.as_completed(futs):
                tid = futs[fut]
                if fut.result():
                    tracks_by_id[tid]["coverRelativePath"] = f"Media/Covers/{tid}.jpg"
                    cover_ok += 1
        print(f"Prepared covers for {cover_ok}/{len(cover_jobs)} tracks.")

        print(f"Matching LRC lyrics (local .lrc + LRCLIB) for {len(lyrics_jobs)} tracks...")
        lrc_ok = 0
        with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
            futs = {
                pool.submit(fetch_lrc_for_track, src, dst, title, artist, dur): tid
                for src, dst, title, artist, dur, tid in lyrics_jobs
            }
            for fut in concurrent.futures.as_completed(futs):
                tid = futs[fut]
                if fut.result():
                    tracks_by_id[tid]["lyricsRelativePath"] = f"Media/Lyrics/{tid}.lrc"
                    lrc_ok += 1
        print(f"Matched lyrics for {lrc_ok}/{len(lyrics_jobs)} tracks.")

        merged_tracks = sorted(tracks_by_id.values(), key=lambda t: t.get("createdAt", ""), reverse=True)
        merged_playlists = sorted(playlists_by_name.values(), key=lambda p: p.get("name", ""))
        snapshot = {
            "tracks": merged_tracks,
            "playlists": merged_playlists,
        }
        (stage_root / "library.json").write_text(
            json.dumps(snapshot, ensure_ascii=False, indent=2, sort_keys=True),
            encoding="utf-8",
        )

        print(f"Syncing {len(items)} staged files + library.json ({len(merged_tracks)} total tracks, {len(merged_playlists)} playlists) to iPhone...")
        subprocess.check_call(
            [
                "xcrun", "devicectl", "device", "copy", "to",
                "--device", DEVICE_ID,
                "--domain-type", "appDataContainer",
                "--domain-identifier", BUNDLE_ID,
                "--source", str(stage_root),
                "--destination", "Documents/FreeMusic",
            ]
        )

        print("Relaunching FreeMusic on iPhone to reload synced library...")
        subprocess.run(
            [
                "xcrun", "devicectl", "device", "process", "launch",
                "--terminate-existing",
                "--device", DEVICE_ID,
                BUNDLE_ID,
            ],
            check=False,
        )
        print(f"✅ Done! Total tracks on iPhone: {len(merged_tracks)}, playlists: {[p['name'] for p in merged_playlists]}")


if __name__ == "__main__":
    main()
