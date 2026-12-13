"""What the web API does: cached site lookups, download jobs, and the file store they fill.

Episodes are downloaded on the server, remuxed with ffmpeg and kept in the store for a
while, so the browser only ever fetches a finished .mp4. Every saved file is checked for
an audio track first: a stream that would come out silent fails instead of being kept.
"""
import os
import secrets
import subprocess
import threading
import time
from pathlib import Path
from urllib.parse import urlsplit

from .. import hls
from ..scraper import MIRRORS, Anikoto, SiteError, brief, clean_name, pick_variant

PROBE_TTL = 15 * 60  # seconds an episode list or resolution check stays cached


def site_url(url):
    """`url` as an absolute Anikoto watch URL, or SiteError. Only the mirrors are ever fetched."""
    url = (url or "").strip()
    parts = urlsplit(url if "://" in url else "https://" + url)
    host = (parts.hostname or "").removeprefix("www.")
    if parts.scheme not in ("http", "https") or host not in MIRRORS or not parts.path.startswith("/watch/"):
        raise SiteError("Not an Anikoto watch URL")
    return parts._replace(scheme="https", netloc=host).geturl()


def remux(src, dest):
    """MPEG-TS -> MP4 by stream copy, keeping the first video and first audio track.
    Fails, rather than saving a silent file, if the stream carries no audio."""
    part = dest + ".part"
    result = subprocess.run(
        ["ffmpeg", "-nostdin", "-loglevel", "error", "-y", "-i", src,
         "-map", "0:v:0", "-map", "0:a:0",  # mandatory: ffmpeg errors out when there is no audio
         "-c", "copy", "-bsf:a", "aac_adtstoasc", "-movflags", "+faststart", "-f", "mp4", part],
        capture_output=True, text=True,
    )
    try:
        if result.returncode:
            if "matches no streams" in result.stderr:
                raise RuntimeError("Stream has no audio")
            lines = result.stderr.strip().splitlines()
            raise RuntimeError(lines[-1] if lines else "ffmpeg failed")
        if audio_packets(part) == 0:
            raise RuntimeError("Stream has no audio")
    except BaseException:
        if os.path.exists(part):
            os.remove(part)
        raise
    os.replace(part, dest)


def audio_packets(path):
    """How many audio packets the first audio track of `path` holds (0 if none)."""
    result = subprocess.run(
        ["ffprobe", "-v", "error", "-select_streams", "a:0", "-count_packets",
         "-show_entries", "stream=nb_read_packets", "-of", "csv=p=0", path],
        capture_output=True, text=True,
    )
    try:
        return int(result.stdout.strip().split(",")[0])
    except ValueError:
        return 0


class Cache:
    """Results of slow lookups, kept for `ttl` seconds. Concurrent asks for one key share a fetch."""

    def __init__(self, ttl):
        self.ttl = ttl
        self._lock = threading.Lock()
        self._items = {}  # key -> (expires, value)
        self._busy = {}   # key -> Lock held while fetching

    def get(self, key, fetch):
        with self._lock:
            hit = self._items.get(key)
            if hit and hit[0] > time.monotonic():
                return hit[1]
            busy = self._busy.setdefault(key, threading.Lock())
        with busy:
            with self._lock:
                hit = self._items.get(key)
                if hit and hit[0] > time.monotonic():
                    return hit[1]
            value = fetch()
            with self._lock:
                self._items[key] = (time.monotonic() + self.ttl, value)
                self._busy.pop(key, None)
                for k in [k for k, (expires, _) in self._items.items() if expires <= time.monotonic()]:
                    del self._items[k]
            return value


class Job:
    """One anime's checked episodes, downloaded in order."""

    def __init__(self, anime, url, picks, height):
        self.id = secrets.token_urlsafe(12)
        self.anime, self.url, self.height = anime, url, height
        self.rows = [{"index": i, "num": anime.episodes[i].num, "title": anime.episodes[i].title,
                      "state": "queued", "percent": 0, "error": "", "file": None} for i in picks]
        self.cancel = threading.Event()
        self.message = "Queued"
        self.overall = 0.0
        self.running = True
        self.ended = None  # monotonic time the job finished

    def view(self):
        return {"id": self.id, "url": self.url, "title": self.anime.title, "height": self.height,
                "running": self.running, "stopping": self.running and self.cancel.is_set(),
                "message": self.message, "overall": self.overall, "rows": self.rows}


class Service:
    def __init__(self, data, workers=2, keep_hours=5, max_jobs=50):
        self.site = Anikoto()
        self.data = Path(data).resolve()
        self.data.mkdir(parents=True, exist_ok=True)
        self.keep = keep_hours * 3600  # seconds a saved episode stays, counted from when it was saved
        self.max_jobs = max_jobs
        self.slots = threading.Semaphore(workers)  # episodes downloading at once, server-wide
        self.animes = Cache(PROBE_TTL)
        self.heights = Cache(PROBE_TTL)
        self.jobs = {}
        self._lock = threading.Lock()
        self._files = {}  # dest path -> Lock, so two jobs never write one file
        threading.Thread(target=self._janitor, daemon=True).start()

    # -- lookups ---------------------------------------------------------------

    def search(self, query):
        query = (query or "").strip()
        if not query:
            return []
        return [{"title": r.title, "url": r.url, "kind": r.kind, "dub": r.dub, "poster": r.poster, "jp": r.jp}
                for r in self.site.search(query)]

    def anime(self, url):
        url = site_url(url)
        return url, self.animes.get(url, lambda: self.site.anime(url))

    def anime_view(self, url):
        url, anime = self.anime(url)
        return {"url": url, "title": anime.title, "poster": anime.poster, "episodes": [
            {"num": e.num, "title": e.title, "dub": e.dub, "file": self._saved(anime, e)} for e in anime.episodes]}

    def qualities(self, url):
        """Every height the dub servers offer for the first dubbed episode, tallest first."""
        url, anime = self.anime(url)

        def probe():
            first = next((e for e in anime.episodes if e.dub), None)
            if first is None:
                raise SiteError("No English dub")
            heights = set()
            for stream in self.site.dub_streams(anime, first):
                heights.update(stream.variants)
            return sorted(heights, reverse=True)

        return self.heights.get(url, probe)

    # -- files -----------------------------------------------------------------

    def _name(self, anime, ep):
        width = max(len(e.num) for e in anime.episodes)  # zero-pad so files sort
        return " - ".join(filter(None, [clean_name(anime.title), ep.num.zfill(width), clean_name(ep.title)]))

    def _dest(self, anime, ep):
        return self.data / clean_name(anime.title) / f"{self._name(anime, ep)}.mp4"

    def _saved(self, anime, ep):
        """The store path (relative, '/'-separated) of an episode already on the server."""
        path = self._dest(anime, ep)
        return path.relative_to(self.data).as_posix() if path.is_file() else None

    def file(self, relative):
        """An absolute store path for `relative`, or None if it isn't a finished file in the store."""
        path = (self.data / relative).resolve()
        if not path.is_relative_to(self.data) or path.suffix != ".mp4" or not path.is_file():
            return None
        return path

    def _janitor(self):
        while True:
            time.sleep(60)
            try:
                self.sweep()
            except Exception:
                pass

    def sweep(self):
        """Delete store files saved (or, for unfinished parts, last written) over `keep` seconds ago,
        then empty folders and old jobs. Fetching a file doesn't extend its time."""
        cutoff = time.time() - self.keep
        with self._lock:
            busy = {str(p) for p, lock in self._files.items() if lock.locked()}
        for path in self.data.rglob("*"):
            if path.is_file() and not any(str(path).startswith(b) for b in busy) and path.stat().st_mtime < cutoff:
                path.unlink(missing_ok=True)
        for folder in sorted((p for p in self.data.rglob("*") if p.is_dir()), reverse=True):
            if not any(folder.iterdir()):
                folder.rmdir()
        with self._lock:
            for job_id in [j.id for j in self.jobs.values() if j.ended and j.ended < time.monotonic() - self.keep]:
                del self.jobs[job_id]

    # -- jobs ------------------------------------------------------------------

    def start(self, url, picks, height):
        url, anime = self.anime(url)
        picks = sorted({int(i) for i in picks if 0 <= int(i) < len(anime.episodes) and anime.episodes[int(i)].dub})
        if not picks:
            raise SiteError("Nothing checked")
        with self._lock:
            if sum(j.running for j in self.jobs.values()) >= self.max_jobs:
                raise SiteError("The server is busy, try again in a few minutes")
            job = Job(anime, url, picks, max(int(height or 0), 0))
            self.jobs[job.id] = job
        threading.Thread(target=self._run, args=(job,), daemon=True).start()
        return job

    def job(self, job_id):
        return self.jobs.get(job_id)

    def _file_lock(self, path):
        with self._lock:
            return self._files.setdefault(str(path), threading.Lock())

    def _run(self, job):
        saved = failed = 0
        try:
            for n, row in enumerate(job.rows):
                if job.cancel.is_set():
                    break
                ep = job.anime.episodes[row["index"]]
                dest = self._dest(job.anime, ep)
                job.message = f"Episode {n + 1} of {len(job.rows)}: waiting for a free slot"
                row["state"] = "waiting"
                with self.slots, self._file_lock(dest):
                    if job.cancel.is_set():
                        break
                    ok = self._episode(job, n, row, ep, dest)
                if ok is None:
                    break
                saved += ok
                failed += not ok
        finally:
            for row in job.rows:
                if row["state"] in ("queued", "waiting"):
                    row["state"] = "idle"
                elif row["state"] in ("resolving", "downloading"):
                    row["state"] = "stopped"
            parts = [f"{saved} saved"] + ([f"{failed} failed"] if failed else []) + (
                ["stopped"] if job.cancel.is_set() else [])
            job.message = ",  ".join(parts)
            job.overall = 1.0 if not job.cancel.is_set() else job.overall
            job.running = False
            job.ended = time.monotonic()

    def _episode(self, job, n, row, ep, dest):
        """Download one episode. True when saved, False when it failed, None when stopped."""
        total = len(job.rows)
        if dest.is_file():  # already in the store, from this or another visitor's batch
            row.update(state="done", percent=100, file=dest.relative_to(self.data).as_posix())
            return True
        row["state"] = "resolving"
        job.message = f"Episode {n + 1} of {total}: resolving"
        job.overall = n / total
        started, shown = time.monotonic(), -1

        def progress(done, count, size):
            nonlocal shown
            percent = done * 100 // count
            if percent != shown:
                shown = percent
                row.update(state="downloading", percent=percent)
                speed = size / max(time.monotonic() - started, 0.001)
                job.overall = (n + done / count) / total
                job.message = f"Episode {n + 1} of {total}  ·  {speed / 1e6:.1f} MB/s"

        try:
            stream = self.site.dub_stream(job.anime, ep, job.height)
            dest.parent.mkdir(parents=True, exist_ok=True)
            started = time.monotonic()  # speed excludes resolving
            hls.download(pick_variant(stream.variants, job.height), stream.referer, str(dest),
                         progress, job.cancel, remux=remux)
        except hls.Cancelled:
            row["state"] = "stopped"
            return None
        except Exception as e:
            if job.cancel.is_set():
                row["state"] = "stopped"
                return None
            row.update(state="failed", error=brief(e))
            return False
        row.update(state="done", percent=100, file=dest.relative_to(self.data).as_posix())
        return True
