#!/usr/bin/env bash
# Bundle the web server for hosting: dist/kotodl-<version>-web.tar.gz, unpacking to kotodl-web/.
#   packaging/build-web.sh
#   VERSION=1.2.0 packaging/build-web.sh
# Inside: the kotodl package (python -m kotodl.web), requirements-web.txt, the Dockerfile,
# an nginx sub-path example and a systemd unit. The host needs Python 3.10+ and ffmpeg.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
VERSION=${VERSION:-1.0.0}
STAGE=$ROOT/build/web/kotodl-web
OUT=$ROOT/dist/kotodl-$VERSION-web.tar.gz

rm -rf "$STAGE"
mkdir -p "$STAGE/packaging/web" "$ROOT/dist"
cp -r "$ROOT/kotodl" "$STAGE/"
rm -f "$STAGE/kotodl/ui.py" "$STAGE/kotodl/__main__.py"   # the desktop (Qt) front end
find "$STAGE" -name __pycache__ -prune -exec rm -rf {} +
cp "$ROOT/requirements-web.txt" "$STAGE/"
cp "$ROOT/packaging/web/"{Dockerfile,Dockerfile.dockerignore,nginx.conf,kotodl-web.service,smoke.py} "$STAGE/packaging/web/"
echo "$VERSION" > "$STAGE/VERSION"

tar -C "$(dirname "$STAGE")" -czf "$OUT" kotodl-web
echo "$OUT"
