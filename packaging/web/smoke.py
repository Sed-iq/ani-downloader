"""Offline check of the web package: a synthetic HLS stream through the real downloader and
remux (the saved .mp4 must have sound, a silent stream must be refused), then the server
under a sub-path: page, redirect, URL allow-list and file download. Needs ffmpeg.

    python packaging/web/smoke.py
"""
import functools
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT))

from kotodl import hls  # noqa: E402
from kotodl.web.service import audio_packets, remux  # noqa: E402


def ffmpeg(*args):
    subprocess.run(["ffmpeg", "-nostdin", "-loglevel", "error", "-y", *args], check=True)


def stream(folder, audio):
    """A 4-segment HLS stream like the dub CDNs': H.264 + AAC in MPEG-TS, segments disguised as PNGs."""
    sources = ["-f", "lavfi", "-i", "testsrc=duration=8:size=320x240:rate=25"]
    if audio:
        sources += ["-f", "lavfi", "-i", "sine=frequency=440:duration=8"]
    ffmpeg(*sources, "-c:v", "libx264", "-preset", "ultrafast", "-g", "25", *(["-c:a", "aac"] if audio else []),
           "-f", "hls", "-hls_time", "2", "-hls_list_size", "0", "-hls_segment_filename", f"{folder}/s%d.ts",
           f"{folder}/index.m3u8")
    png = b"\x89PNG\r\n\x1a\n" + b"\0" * 20 + b"IEND" + b"\xae\x42\x60\x82"
    for segment in Path(folder).glob("s*.ts"):
        segment.write_bytes(png + segment.read_bytes())


def serve_folder(folder):
    handler = functools.partial(type("Quiet", (SimpleHTTPRequestHandler,), {"log_message": lambda *a: None}),
                                directory=folder)
    server = ThreadingHTTPServer(("127.0.0.1", 0), handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


def get(url, headers=None):
    request = urllib.request.Request(url, headers=headers or {})
    opener = urllib.request.build_opener(NoRedirect)
    try:
        with opener.open(request, timeout=10) as r:
            return r.status, dict(r.headers), r.read()
    except urllib.error.HTTPError as e:
        return e.code, dict(e.headers), e.read()


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


def check(ok, what):
    print(("ok:   " if ok else "FAIL: ") + what)
    if not ok:
        sys.exit(1)


def main(tmp):

    # 1. Downloader + remux: sound is kept, silence is refused.
    for audio in (True, False):
        folder = tmp / ("av" if audio else "v")
        folder.mkdir()
        stream(folder, audio)
        cdn = serve_folder(folder)
        dest = str(tmp / f"{folder.name}.mp4")
        try:
            hls.download(f"http://127.0.0.1:{cdn.server_port}/index.m3u8", "http://127.0.0.1/", dest, remux=remux)
            saved = True
        except RuntimeError as e:
            saved, error = False, str(e)
        finally:
            cdn.shutdown()
        if audio:
            check(saved and audio_packets(dest) > 0, "a stream with audio is saved with its audio track")
        else:
            check(not saved and error == "Stream has no audio" and not os.path.exists(dest),
                  "a stream without audio is refused, not saved silent")

    # 2. The server, under a sub-path.
    data = tmp / "data"
    (data / "Show").mkdir(parents=True)
    episode = data / "Show" / "Show - 1 - Pilot.mp4"
    episode.write_bytes((tmp / "av.mp4").read_bytes())
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    server = subprocess.Popen([sys.executable, "-m", "kotodl.web", "--port", str(port), "--base", "/anime",
                               "--data", str(data)], cwd=ROOT)
    base = f"http://127.0.0.1:{port}/anime"
    try:
        for _ in range(50):
            try:
                if get(f"{base}/healthz")[0] == 200:
                    break
            except OSError:
                time.sleep(0.2)
        status, headers, _ = get(base)
        check(status == 301 and headers.get("location") == "/anime/", "/anime redirects to /anime/")
        status, _, body = get(f"{base}/")
        check(status == 200 and b"<title>Anikoto Downloader</title>" in body, "page is served under the sub-path")
        check(all(get(f"{base}/{name}")[0] == 200 for name in ("app.js", "app.css", "icon.svg")), "assets load")
        status, _, body = get(f"{base}/api/anime?url=" + urllib.request.quote("http://169.254.169.254/watch/x"))
        check(status == 502 and json.loads(body)["error"] == "Not an Anikoto watch URL", "only Anikoto URLs are fetched")
        url = f"{base}/files/Show/" + urllib.request.quote(episode.name)
        status, headers, body = get(url)
        check(status == 200 and body == episode.read_bytes() and headers["content-disposition"].startswith("attachment"),
              "a finished episode downloads as an attachment")
        status, headers, body = get(url, {"range": "bytes=10-19"})
        check(status == 206 and len(body) == 10 and headers["content-range"].startswith("bytes 10-19/"),
              "byte ranges work (resumable downloads, seeking in Play)")
        check(get(f"{base}/files/..%2F..%2Fetc%2Fpasswd")[0] == 404, "no paths outside the store")
    finally:
        server.terminate()
        server.wait(10)
    print("web smoke test passed")


work = Path(tempfile.mkdtemp(prefix="kotodl-web-smoke-"))
try:
    main(work)
finally:
    shutil.rmtree(work, ignore_errors=True)
