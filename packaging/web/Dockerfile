# Anikoto Downloader, web. Build from the repo root:
#   docker build -f packaging/web/Dockerfile -t kotodl-web .
#   docker run -d -p 8080:8080 -v kotodl-data:/data -e KOTODL_BASE=/anime kotodl-web
FROM python:3.12-slim

RUN apt-get update \
 && apt-get install -y --no-install-recommends ffmpeg \
 && rm -rf /var/lib/apt/lists/*

WORKDIR /app
COPY requirements-web.txt .
RUN pip install --no-cache-dir -r requirements-web.txt
COPY kotodl ./kotodl

RUN useradd --system --uid 10001 kotodl && mkdir /data && chown kotodl /data
USER kotodl
VOLUME /data

ENV KOTODL_HOST=0.0.0.0 \
    KOTODL_PORT=8080 \
    KOTODL_DATA=/data \
    PYTHONUNBUFFERED=1
EXPOSE 8080
HEALTHCHECK --interval=30s --timeout=5s \
  CMD python -c "import os, urllib.request; urllib.request.urlopen(f'http://127.0.0.1:{os.environ[\"KOTODL_PORT\"]}/healthz', timeout=4)"
CMD ["python", "-m", "kotodl.web"]
