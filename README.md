# Anikoto Downloader

Bulk-download the English dub of an Anikoto series through a classic Windows 2000 style window.

Type an anime name (or paste a watch URL) and press **Search**. The app opens on a grid of popular dubbed anime, and search results show in the same grid: three covers across in a narrow window, more when it is wider. Click a cover to open it; hold or right-click to enlarge it. Each anime screen shows the estimated size per episode and for the checked episodes before you press **Download**. Downloads run in the background, several anime at once, and the Downloads screen shows their progress. On an anime screen, leave the episodes you want checked, pick a resolution and a folder, then press **Download**.

## Run

```bash
bin/pip install -r requirements.txt   # once
bin/python -m kotodl
```

Needs `ffmpeg` on `PATH` (segments are remuxed to `.mp4`).

## Install

Debian/Ubuntu: build and install a self-contained package (no Python needed at runtime), then launch **Anikoto Downloader** from the app menu or run `kotodl`:

```bash
packaging/build-deb.sh                      # -> dist/kotodl_1.0.0_amd64.deb
sudo apt install ./dist/kotodl_1.0.0_amd64.deb
```

CI (`.github/workflows/build.yml`) builds every push for Linux (`.deb`), Windows (`.zip`), macOS (`.dmg`, Apple Silicon), Android (`.apk`) and the web server (`.tar.gz`). Each push to `main` publishes them as a new GitHub release (`v1.0.<run number>`); pushing a `v*` tag releases under that tag instead. Other branches only keep them as run artifacts. On Windows and macOS, install `ffmpeg` yourself and put it on `PATH`. The macOS app is unsigned, so open it with right-click → Open the first time.

## Android

`mobile/` is the same downloader as a Flutter app: search, pick a title, check episodes, pick a resolution, **Download**. Grab `kotodl-<version>-android.apk` from the latest GitHub release and open it on the phone (allow installs from your browser or file manager when asked).

- On first launch it asks for storage access ("All files access" on Android 11+), then creates `Anikoto Downloader/` at the root of the phone's storage. Each anime gets its own folder: `Anikoto Downloader/<Anime>/<Anime> - <ep> - <title>.mp4`.
- Downloads keep running with the screen off; progress shows in a notification.
- Tap a cover to open it, long-press to enlarge it. Pressing Back on the first screen while something is downloading puts the app away, and the downloads carry on.
- Segments are remuxed to `.mp4` with Android's MediaMuxer, so there is no ffmpeg in the APK. If a phone can't remux a stream, the episode is kept as `.ts`, which video players still open.
- Tap a finished episode to play it, long-press any episode for details.
- Known issue: some users report downloaded episodes with no sound. The streams do carry AAC audio (the desktop and web builds save it fine), so the loss happens in the on-phone MediaMuxer remux (`Remuxer.kt`). Not fixed yet.

```bash
cd mobile
flutter test                                # offline: crypto, parsing, downloader, screens
flutter test --tags live --run-skipped      # against the real site; needs ffmpeg
```

To sign every release with the same key (so a new APK installs over the old one), add these repo secrets. Without them CI signs with a throwaway debug key, and users have to uninstall before updating.

```bash
keytool -genkeypair -v -keystore kotodl.jks -alias kotodl -keyalg RSA -keysize 2048 -validity 10000
base64 -w0 kotodl.jks   # -> ANDROID_KEYSTORE_BASE64
```

`ANDROID_KEYSTORE_BASE64`, `ANDROID_KEYSTORE_PASSWORD`, `ANDROID_KEY_ALIAS` (`kotodl`), `ANDROID_KEY_PASSWORD`.

## Web

`kotodl/web/` is the same downloader as a web app, for hosting on a site under a sub-path such as `https://example.com/anime/`. A browser can't fetch the Anikoto pages or the CDN itself (cross-origin rules, `Referer` checks), so the work runs on the server. The server searches, downloads each episode, remuxes it to `.mp4` with ffmpeg, and keeps it in a file store. The page then shows **Save** and **Play** links for every finished episode.

- Sound is guaranteed: the remux maps the first video and the first audio track explicitly, then counts the audio packets in the saved file with ffprobe. A stream that would come out silent fails with "Stream has no audio" instead of being saved.
- Batches keep running on the server when the tab closes. Reopening the page in the same browser shows the batch again. Episodes already in the store (from any visitor) are ready to save at once.
- Stored episodes are deleted `--keep-hours` (5 by default) after they were saved, whether or not anyone fetched them. The page tells visitors how long they have.

Run it locally (needs `ffmpeg` and `ffprobe` on `PATH`):

```bash
bin/pip install -r requirements-web.txt
bin/python -m kotodl.web --port 8080 --base /anime     # -> http://127.0.0.1:8080/anime/
```

Host it with Docker, behind the site's reverse proxy:

```bash
docker build -f packaging/web/Dockerfile -t kotodl-web .
docker run -d --restart unless-stopped -p 127.0.0.1:8080:8080 -v kotodl-data:/data -e KOTODL_BASE=/anime kotodl-web
```

Then add the `location` blocks from `packaging/web/nginx.conf` to the site's nginx config. Without Docker, `packaging/build-web.sh` makes `dist/kotodl-<version>-web.tar.gz`, and `packaging/web/kotodl-web.service` runs it under systemd. CI also builds that tarball for each release.

| Option | Env | Default | |
|---|---|---|---|
| `--host` | `KOTODL_HOST` | `127.0.0.1` | address to listen on (`0.0.0.0` in Docker) |
| `--port` | `KOTODL_PORT` | `8080` | |
| `--base` | `KOTODL_BASE` | none | the sub-path, e.g. `/anime`. Works whether or not the proxy strips it |
| `--data` | `KOTODL_DATA` | `downloads` | the file store (`/data` in Docker) |
| `--workers` | `KOTODL_WORKERS` | `2` | episodes downloading at once, across all visitors |
| `--keep-hours` | `KOTODL_KEEP_HOURS` | `5` | delete stored episodes this long after they were saved |
| `--max-jobs` | `KOTODL_MAX_JOBS` | `50` | running batches allowed at once |

The server only fetches `anikoto.net/.cz/.tv/.bz` watch URLs, so it can't be used to reach other hosts. It has no login, so add one at the proxy (for example nginx `auth_basic`) if the site is public.

```bash
python packaging/web/smoke.py   # offline: a synthetic stream through download + remux, then the server under /anime
```

## Notes

- Search only lists titles that have an English dub. It fetches the site's first three result pages and re-ranks them: exact, then prefix, then whole-word matches, English or romaji title.
- Resolutions are checked in the background for the top 12 results, and for any other result when you pick it.
- Any `anikoto.net/.cz/.tv/.bz` watch URL works, including `/ep-N` links. If that host is down, the other mirrors are tried.
- Files are saved as `<folder>/<Anime>/<Anime> - <ep> - <title>.mp4`. Files that already exist are skipped, so re-running resumes a batch.
- The resolution list is whatever the dub servers offer for that title. Some titles have only 1080p, others 480p/720p/1080p. You can start downloading before the check finishes.
- Right-click the list to check or uncheck episodes in bulk. Double-click a finished episode to play it.
- Stream decryption reuses the [`anikoto`](https://github.com/testingbetaversion/anikoto) package's helpers. When the player changes, run `bin/pip install -U anikoto`.
