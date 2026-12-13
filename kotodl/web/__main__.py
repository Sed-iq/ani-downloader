"""python -m kotodl.web [--port 8080] [--base /anime] [--data DIR] ...

Every option can also come from the environment (KOTODL_HOST, KOTODL_PORT, KOTODL_BASE,
KOTODL_DATA, KOTODL_WORKERS, KOTODL_KEEP_HOURS, KOTODL_MAX_JOBS), which suits containers.
"""
import argparse
import os

from .server import serve
from .service import Service


def main():
    env = os.environ.get
    parser = argparse.ArgumentParser(prog="python -m kotodl.web", description="Anikoto Downloader web server")
    parser.add_argument("--host", default=env("KOTODL_HOST", "127.0.0.1"), help="address to listen on")
    parser.add_argument("--port", type=int, default=int(env("KOTODL_PORT", "8080")))
    parser.add_argument("--base", default=env("KOTODL_BASE", ""),
                        help="sub-path the site serves the app under, e.g. /anime")
    parser.add_argument("--data", default=env("KOTODL_DATA", "downloads"), help="where episodes are stored")
    parser.add_argument("--workers", type=int, default=int(env("KOTODL_WORKERS", "2")),
                        help="episodes downloading at once, across all visitors")
    parser.add_argument("--keep-hours", type=float, default=float(env("KOTODL_KEEP_HOURS", "5")),
                        help="delete stored episodes this long after they were saved")
    parser.add_argument("--max-jobs", type=int, default=int(env("KOTODL_MAX_JOBS", "50")),
                        help="running batches allowed at once")
    args = parser.parse_args()
    service = Service(args.data, workers=args.workers, keep_hours=args.keep_hours, max_jobs=args.max_jobs)
    serve(service, args.host, args.port, args.base)


main()
