"""HTTP front of the web downloader: the page, a small JSON API and the finished files.

Every URL the page uses is relative, so the app works under any sub-path (`--base /anime`)
behind a reverse proxy, whether or not the proxy strips that prefix.

  GET  api/search?q=          search results
  GET  api/anime?url=         title, poster and episode list
  GET  api/qualities?url=     resolutions the dub servers offer
  GET  api/config             how long saved episodes are kept
  POST api/jobs               {"url", "episodes": [index, ...], "height"} -> job
  GET  api/jobs/<id>          job progress
  POST api/jobs/<id>/stop
  GET  files/<anime>/<file>   a finished episode (?play=1 opens it inline)
  GET  healthz
"""
import json
import mimetypes
import re
import shutil
from email.utils import formatdate
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from importlib import resources
from urllib.parse import parse_qs, quote, unquote, urlsplit

from ..scraper import SiteError, brief

STATIC = resources.files(__package__) / "static"
PAGES = {"": "index.html", "index.html": "index.html", "app.js": "app.js", "app.css": "app.css",
         "icon.svg": "icon.svg"}


class BadRequest(Exception):
    pass


def make_handler(service, base):
    class Handler(BaseHTTPRequestHandler):
        server_version = "kotodl"
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt, *args):
            pass  # quiet: the reverse proxy keeps the access log

        # -- routing -----------------------------------------------------------

        def route(self):
            """The request path relative to the app root, or None after redirecting to it."""
            path = unquote(urlsplit(self.path).path)
            if base and path == base:
                self.redirect(base + "/")
                return None
            if base and path.startswith(base + "/"):
                path = path[len(base):]  # proxy kept the prefix
            return path.lstrip("/")

        def do_GET(self):
            self.dispatch("GET")

        def do_HEAD(self):
            self.dispatch("HEAD")

        def do_POST(self):
            self.dispatch("POST")

        def dispatch(self, method):
            path = self.route()
            if path is None:
                return
            query = {k: v[0] for k, v in parse_qs(urlsplit(self.path).query).items()}
            try:
                if method == "POST":
                    self.post(path)
                elif path.startswith("api/"):
                    self.api(path, query)
                elif path.startswith("files/"):
                    self.file(path.removeprefix("files/"), query.get("play") == "1", method == "HEAD")
                elif path == "healthz":
                    self.send_json({"ok": True})
                elif path in PAGES:
                    self.static(PAGES[path], method == "HEAD")
                else:
                    self.send_json({"error": "Not found"}, HTTPStatus.NOT_FOUND)
            except BadRequest as e:
                self.send_json({"error": str(e)}, HTTPStatus.BAD_REQUEST)
            except SiteError as e:
                self.send_json({"error": str(e)}, HTTPStatus.BAD_GATEWAY)
            except (BrokenPipeError, ConnectionResetError):
                pass  # the browser went away mid-response
            except Exception as e:
                self.send_json({"error": brief(e)}, HTTPStatus.BAD_GATEWAY)

        def api(self, path, query):
            if path == "api/search":
                self.send_json({"results": service.search(query.get("q", ""))})
            elif path == "api/anime":
                self.send_json(service.anime_view(query.get("url", "")))
            elif path == "api/config":
                self.send_json({"keep_hours": service.keep / 3600})
            elif path == "api/qualities":
                self.send_json({"heights": service.qualities(query.get("url", ""))})
            elif m := re.fullmatch(r"api/jobs/([\w-]+)", path):
                job = service.job(m[1])
                if job is None:
                    return self.send_json({"error": "No such download"}, HTTPStatus.NOT_FOUND)
                self.send_json(job.view())
            else:
                self.send_json({"error": "Not found"}, HTTPStatus.NOT_FOUND)

        def post(self, path):
            size = int(self.headers.get("content-length") or 0)
            if size > 64 * 1024:
                raise BadRequest("Request too large")
            try:
                body = json.loads(self.rfile.read(size) or b"{}")
            except ValueError:
                raise BadRequest("Bad JSON") from None
            if path == "api/jobs":
                try:
                    job = service.start(body.get("url", ""), body.get("episodes") or [], body.get("height") or 0)
                except (TypeError, ValueError, AttributeError):
                    raise BadRequest("Bad download request") from None
                self.send_json(job.view(), HTTPStatus.CREATED)
            elif m := re.fullmatch(r"api/jobs/([\w-]+)/stop", path):
                job = service.job(m[1])
                if job is None:
                    return self.send_json({"error": "No such download"}, HTTPStatus.NOT_FOUND)
                job.cancel.set()
                self.send_json(job.view())
            else:
                self.send_json({"error": "Not found"}, HTTPStatus.NOT_FOUND)

        # -- responses ---------------------------------------------------------

        def redirect(self, location):
            self.send_response(HTTPStatus.MOVED_PERMANENTLY)
            self.send_header("location", location)
            self.send_header("content-length", "0")
            self.end_headers()

        def send_json(self, data, status=HTTPStatus.OK):
            body = json.dumps(data).encode()
            self.send_response(status)
            self.send_header("content-type", "application/json")
            self.send_header("content-length", str(len(body)))
            self.send_header("cache-control", "no-store")
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(body)

        def static(self, name, head):
            body = (STATIC / name).read_bytes()
            kind = mimetypes.guess_type(name)[0] or "application/octet-stream"
            self.send_response(HTTPStatus.OK)
            self.send_header("content-type", kind + ("; charset=utf-8" if kind.startswith("text/") else ""))
            self.send_header("content-length", str(len(body)))
            self.send_header("cache-control", "no-cache")
            self.send_header("x-content-type-options", "nosniff")
            self.end_headers()
            if not head:
                self.wfile.write(body)

        def file(self, relative, play, head):
            path = service.file(relative)
            if path is None:
                return self.send_json({"error": "File not found (it may have expired)"}, HTTPStatus.NOT_FOUND)
            size = path.stat().st_size
            start, end = 0, size - 1
            ranged = re.fullmatch(r"bytes=(\d*)-(\d*)", self.headers.get("range", "").strip())
            if ranged and (ranged[1] or ranged[2]):
                if ranged[1]:
                    start, end = int(ranged[1]), min(int(ranged[2]) if ranged[2] else size - 1, size - 1)
                else:  # suffix range: the last N bytes
                    start = max(size - int(ranged[2]), 0)
                if start > end:
                    self.send_response(HTTPStatus.REQUESTED_RANGE_NOT_SATISFIABLE)
                    self.send_header("content-range", f"bytes */{size}")
                    self.send_header("content-length", "0")
                    self.end_headers()
                    return
            self.send_response(HTTPStatus.PARTIAL_CONTENT if ranged and (ranged[1] or ranged[2]) else HTTPStatus.OK)
            self.send_header("content-type", "video/mp4")
            self.send_header("content-length", str(end - start + 1))
            self.send_header("accept-ranges", "bytes")
            if ranged and (ranged[1] or ranged[2]):
                self.send_header("content-range", f"bytes {start}-{end}/{size}")
            self.send_header("last-modified", formatdate(path.stat().st_mtime, usegmt=True))
            disposition = "inline" if play else "attachment"
            ascii_name = path.name.encode("ascii", "replace").decode().replace('"', "'")
            self.send_header("content-disposition",
                             f"{disposition}; filename=\"{ascii_name}\"; filename*=UTF-8''{quote(path.name)}")
            self.end_headers()
            if head:
                return
            with open(path, "rb") as f:
                f.seek(start)
                left = end - start + 1
                while left > 0:
                    chunk = f.read(min(1 << 20, left))
                    if not chunk:
                        break
                    self.wfile.write(chunk)
                    left -= len(chunk)

    return Handler


def serve(service, host="127.0.0.1", port=8080, base=""):
    base = "/" + base.strip("/") if base.strip("/") else ""
    httpd = ThreadingHTTPServer((host, port), make_handler(service, base))
    httpd.daemon_threads = True
    for tool in ("ffmpeg", "ffprobe"):
        if not shutil.which(tool):
            print(f"warning: {tool} not found on PATH; downloads will fail")
    print(f"Anikoto Downloader web: http://{host}:{port}{base}/  (files in {service.data})", flush=True)
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        httpd.server_close()
