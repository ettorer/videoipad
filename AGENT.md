# videoipad agent specification

This file is the working specification for agents continuing this project. The public overview is in [README.md](README.md). Keep both documents aligned when behavior changes.

## Purpose

`videoipad` is an iPad video player and a LAN USB streamer.

- The Flutter app plays local films from Files or a USB drive attached to the iPad.
- The Python streamer shares films from a USB drive over HTTP and is discoverable with DLNA/UPnP SSDP.
- The iPad app finds the streamer, shows the folder library, and plays the chosen film.

Prefer existing Flutter modules or Apple playback APIs when they already cover a feature. This project uses `media_kit` because Apple/`video_player` do not cover AVI/MKV plus audio and subtitle tracks.

## Product requirements

### Local iPad playback

- Open `.avi`, `.mkv`, or `.mp4` from Files or a plugged USB drive.
- Register as an **Open with** target for supported video formats.
- Let the user select captions and alternative audio languages when present.
- Double-tap the left or right side of the picture to skip ±10 seconds.
- Show controls on tap and hide them after a few seconds of no touch.
- Save playback position every 30 seconds.
- For a local file, write progress next to the video in a file named with a leading dot plus the original filename. The file contains milliseconds as plain text.
- Remember the last opened local video. On start, reopen it, seek to the saved position, and pause.
- Remember the chosen caption language, including **Off**. Match by language first, then title.
- Keep USB/Files access through security-scoped bookmarks. `file_picker` copies into the sandbox and cannot write sibling progress files, so document access is native.

### Network library

- **Network** sits immediately to the right of **Open video**, and the same action is in the player top bar.
- Discover streamers with SSDP. If SSDP finds none, scan the local `/24` for `GET /api/status` on port `8765`.
- After a streamer is found, show `videoipad streamer` and the streamer hostname from `/api/status`.
- If more than one streamer is found, ask which one to open. If only one is found, connect to it.
- After a streamer library is open, keep that list in memory. Tapping **Network** again shows the cached folders and videos, including the folder that was open.
- The refresh icon and pull-to-refresh reload the current streamer only. They browse the LAN again only when no streamer is connected.
- Show the USB library as folders plus videos. Folders represent TV series or compilations by director, genre, or similar.
- Folder rows use a yellow folder icon. Video rows use the movie icon.
- Each video JSON object must include `path`, the path inside the USB drive, so the UI can rebuild the folder tree.
- If the chosen video has progress greater than 0, ask **Continue** or **Start over**.
- Save progress, caption off/language/title, and speech language back to the streamer.
- Network progress lives on the streamer USB drive next to the video as `.<filename>.json` and `.<filename>`. Resume must reload that state instead of trusting a stale cached `progressMs` of 0.

### USB streamer

- Python 3, standard library only.
- Wait for the video USB drive to be mounted, then list videos.
- Provide REST APIs to:
  - unmount the video USB drive so it can be removed or swapped
  - list videos as JSON with format, length, playing progress, caption off/language, speech language, USB path, and stream URL
  - save caption and speech state, and progress
- Read PUT bodies sent with either `Content-Length` or `Transfer-Encoding: chunked`. The iPad HTTP client may omit Content-Length.
- Close open media handles before unmount. An open stream makes the drive busy.
- If unmount or release fails, resume USB detection. A leftover blocked refresh makes the iPad keep saying the drive is waiting after it is mounted again.
- After a successful unmount, leave `/dev/sdb1` unmounted until the drive is unplugged or mounted again. Do not remount it on the next refresh.
- After 300 seconds with no video list, stream, or playback-state request, suspend the video USB drive. Keep the cached library in memory. `GET /api/status` must not wake the drive.
- Wake the video USB as soon as the app requests `/api/videos`, a video stream, or playback state. Do not suspend or rewrite the music disk on `/dev/sda1`.
- If the iPad unmount request fails, recheck `/api/status`. Treat the unmount as successful when the video drive is no longer mounted.
- Advertise the service on the LAN as `videoipad streamer`.
- HTTP streams must support Range requests.

## Current environment

These values describe the machine and devices used while building the project. Recheck them before deploying.

| Item | Value |
| --- | --- |
| Workspace | `/Users/ettorer/development/MyProjects/videoipad` |
| Flutter | `/Users/ettorer/development/flutter/bin/flutter` |
| App bundle ID | `com.ettorer.videoipad` |
| Display name | `videoipad` |
| Signing team | `KY7JX79JXJ` (personal team) |
| iPad | iPad Pro 12.9-inch 5th gen, UDID `00008103-001414223C53001E` |
| Pi host | `192.168.1.204`, user `navipi`, hostname `PI58` |
| Pi SSH key | `~/.ssh/id_ed25519_navipi` |
| Pi streamer dir | `/home/navipi/videoipad` |
| Pi music disk | `/dev/sda1`, label `Verbatim`, used by Navidrome, leave mounted |
| Pi video disk | `/dev/sdb1` on the other USB 3 port |
| Streamer ports | HTTP `8765`, SSDP `1900` |
| Mac LAN IP seen during development | `192.168.1.146` |

SSH example:

```bash
ssh -i ~/.ssh/id_ed25519_navipi -o IdentitiesOnly=yes navipi@192.168.1.204
```

Do not unmount or rewrite the music disk on `/dev/sda1`.

## Architecture

```text
iPad app
  PlayerScreen          local Files/USB playback and network playback
  LibraryScreen         discover streamer, browse folders, resume prompt, unmount
  StreamerClient        SSDP/LAN discovery and REST calls
  FileAccess            native iOS document picker, bookmarks, local progress
  DocumentAccessPlugin  Swift implementation of the document channel

Streamer
  video_streamer.py     wait for USB, scan, REST, Range streaming, SSDP
  videoipad-streamer.service
```

The iPad app is iPad-only (`TARGETED_DEVICE_FAMILY = 2`). UI uses `package:material_ui/material_ui.dart`.

Important Dart files:

- `lib/main.dart` — MediaKit init and dark Material app
- `lib/player_screen.dart` — player, local open, network open, caption/speech save
- `lib/library_screen.dart` — server choice, folder browser, resume dialog, unmount
- `lib/streamer_client.dart` — discovery, JSON models, folder listing helpers
- `lib/dlna_discovery.dart` — SSDP M-SEARCH and device XML parse
- `lib/file_access.dart` — method/event channels
- `lib/progress_store.dart` — local progress text format
- `lib/caption_preference.dart` — caption matching

Important native/iOS files:

- `ios/Runner/DocumentAccessPlugin.swift`
- `ios/Runner/AppDelegate.swift`
- `ios/Runner/SceneDelegate.swift`
- `ios/Runner/Info.plist` — document types, Local Network, Bonjour `_ssdp._udp`, local HTTP

Important server files:

- `server/video_streamer.py`
- `server/videoipad-streamer.service`
- `server/test_video_streamer.py`

## iPad app behavior details

### Startup

1. Handle an incoming **Open with** file if present.
2. Otherwise restore the last local video, seek to saved progress, and pause.
3. If nothing is restored, show the empty state with **Open video** and **Network**.

### Local progress and captions

SharedPreferences keys:

- `lastVideoBookmark`
- `lastFolderBookmark`
- `lastVideoName`
- `captionOff`
- `captionLanguage`
- `captionTitle`

If iPad cannot write beside the chosen file, ask for folder access and keep a folder bookmark.

### Player controls

`MaterialVideoControls` already provides tap-to-show/hide and double-tap seek. Current tuning:

- double-tap halves, ±10 seconds
- `controlsHoverDuration` 4 seconds
- raised seek bar: height 8, container 56, thumb 24
- seek bar stays above the home indicator

Top bar: folder open, network, captions/audio picker.

### Network playback

- Open `Media(video.url)` directly. Do not copy network streams into the sandbox.
- Apply saved speech language and caption off/language from the streamer JSON.
- If the video has no saved caption choice, fall back to the app-wide caption preference.
- Save progress to `PUT /api/videos/<id>/state` every 30 seconds and when leaving playback.
- Save caption and speech changes immediately.

### Discovery

`StreamerClient.discoverAll()`:

1. SSDP search for MediaServer / ContentDirectory / root devices.
2. Probe `http://<host>:8765/api/status` and keep replies whose `service` is `videoipad-streamer`.
3. If SSDP finds no streamer, scan the local subnet for port `8765`.

A personal development team cannot sign Apple’s multicast entitlement. Local Network permission is still required. If discovery returns nothing, check **Settings → Privacy & Security → Local Network → videoipad**.

The Mac prototype streamer and the Pi streamer can both advertise. The app must not silently prefer the first SSDP reply when more than one streamer exists.

## Streamer behavior details

### USB selection

- Default Mac/Linux mode: wait for a removable USB mount and scan it.
- `--mount PATH`: use one mount point.
- `--device /dev/sdb1`: Pi mode. Ignore every other disk, including `/dev/sda1`. Wait until that device exists and is mounted. If it exists but is not mounted, try `udisksctl mount`.
- Prefer a `/media/...` mount point when the device has more than one mount.

Skip hidden files and directories such as `.Spotlight-V100`, `.fseventsd`, `System Volume Information`, and `FOUND.000`.

Supported extensions: `.mp4`, `.mkv`, `.avi`, `.m4v`, `.mov`, `.webm`, `.wmv`.

Video IDs are the first 16 hex chars of SHA-1 of the relative path.

### JSON video object

```json
{
  "id": "…",
  "name": "01-….mkv",
  "path": "The Expanse/Serie1/01-….mkv",
  "format": "mkv",
  "lengthMs": 10015224,
  "progressMs": 0,
  "captionOff": false,
  "captionLanguage": null,
  "captionTitle": null,
  "speechLanguage": null,
  "speechLanguages": ["ita", "eng"],
  "captionLanguages": ["ita", "eng"],
  "url": "http://192.168.1.204:8765/media/<id>"
}
```

`path` always uses `/` separators and is relative to the USB root.

### State files

For `The Expanse/Serie1/episode.mkv`:

- `The Expanse/Serie1/.episode.mkv.json` — progress, caption, speech
- `The Expanse/Serie1/.episode.mkv` — legacy progress milliseconds

### REST API

| Method | Path | Purpose |
| --- | --- | --- |
| `GET` | `/api/status` | `service`, `hostname`, mount state, `suspended`, `device`, `videoCount`, `baseUrl` |
| `GET` | `/api/videos` | `{ "videos": [ ... ] }` |
| `GET` | `/api/videos/<id>` | one video |
| `GET`/`PUT` | `/api/videos/<id>/state` | read or update playback state |
| `POST` | `/api/release` | close media handles, keep the drive mounted |
| `POST` | `/api/unmount` | close handles and unmount the video device |
| `GET` | `/media/<id>` | stream with `Range` / `206` |
| `GET` | `/device.xml` | UPnP MediaServer description |
| `GET` | `/dlna/ContentDirectory.xml`, `/dlna/ConnectionManager.xml` | UPnP service descriptions |
| `POST` | `/dlna/control/ContentDirectory`, `/dlna/control/ConnectionManager` | SOAP actions used by TVs, mainly `Browse` |

TVs use the SOAP services, the iPad app uses `/api/`. `Browse` answers from the cached library and does not wake the USB drive; playing a file does. Samsung clients get `video/x-mkv` for MKV files. Event subscriptions are accepted, but no change events are sent. There is no transcoding.

The streamer sends `ssdp:byebye` at startup and on SIGTERM, so TVs drop a cached `device.xml`. Keep this: TVs otherwise may use an old description for up to 30 minutes.

To trace a TV, create an empty `dlna_trace.log` next to `video_streamer.py`. Discovery, SOAP and media requests are then logged with their headers and XML bodies, up to about 5 MB. Delete the file to stop. No restart is needed. Tested with a Samsung UE65KS8000 (2016).

`POST /api/unmount` on the Pi must unmount `/dev/sdb1` only.

### SSDP

- Friendly name: `videoipad streamer`
- Service marker: `videoipad-streamer`
- Device type: `urn:schemas-upnp-org:device:MediaServer:1`
- Location: `http://<lan-ip>:8765/device.xml`
- UUID stored in `.streamer_uuid` beside the script

## Raspberry Pi service

The installed unit is `/etc/systemd/system/videoipad-streamer.service`:

```ini
User=navipi
WorkingDirectory=/home/navipi/videoipad
ExecStart=/usr/bin/python3 /home/navipi/videoipad/video_streamer.py --device /dev/sdb1
```

After changing `server/video_streamer.py`, copy it to the Pi and restart the unit:

```bash
scp -i ~/.ssh/id_ed25519_navipi -o IdentitiesOnly=yes \
  server/video_streamer.py navipi@192.168.1.204:/home/navipi/videoipad/
ssh -i ~/.ssh/id_ed25519_navipi -o IdentitiesOnly=yes navipi@192.168.1.204 \
  'sudo -n systemctl restart videoipad-streamer.service'
```

Useful checks:

```bash
curl http://192.168.1.204:8765/api/status
curl http://192.168.1.204:8765/api/videos
ssh -i ~/.ssh/id_ed25519_navipi -o IdentitiesOnly=yes navipi@192.168.1.204 \
  'systemctl status videoipad-streamer.service; lsblk -o NAME,LABEL,MOUNTPOINT'
```

The Pi service waits while `/dev/sdb1` is absent. That is normal until the video USB is plugged in.

## Build and deploy

Flutter is not always on `PATH`. Use:

```bash
export PATH="/Users/ettorer/development/flutter/bin:$PATH"
flutter analyze
flutter test
flutter build ios --release
flutter install -d 00008103-001414223C53001E
```

If launch fails with an untrusted developer profile, the user must trust it in **Settings → General → VPN & Device Management**.

Do not add `com.apple.developer.networking.multicast`. The personal team cannot sign that entitlement.

`media_kit_video` and `media_kit_libs_ios_video` currently warn that they do not support Swift Package Manager. That warning is expected.

## Tests

- `test/widget_test.dart` — progress text, caption match, streamer JSON, folder listing, home buttons
- `test/dlna_discovery_test.dart` — SSDP header and device XML parse
- `server/test_video_streamer.py` — state files and optional MKV probe

Keep tests updated when JSON fields or library grouping change.

## Constraints for later work

- Write progress and track choices onto the USB drive through the streamer or native bookmarks. Do not switch local USB writes to a copy-only picker.
- Keep local Files/USB playback working when changing network features.
- Keep folder browsing based on `path`. Do not flatten the library.
- Keep the Pi service bound to `/dev/sdb1` unless the user changes the disk layout.
- Before unmount or eject, close stream handles. A leftover open file makes Finder or Linux report the disk as busy.
- Stop a leftover Mac prototype streamer if the iPad should talk only to the Pi, or leave server choice in place when more than one streamer is running.
- Do not commit `server/.streamer_uuid`, `.tmp/`, build products, or secrets.
- Commit only when the user asks.

## Suggested continuation order

1. Read this file and [README.md](README.md).
2. Check whether the Pi service is running and whether `/dev/sdb1` is mounted.
3. Check whether a Mac prototype streamer is also listening on port `8765`.
4. Make the code change, then run analyzer and tests.
5. If the streamer changed, copy it to the Pi and restart `videoipad-streamer.service`.
6. If the app changed, rebuild and install on the iPad.
7. Verify Network discovery, folder browsing, resume prompt, and playback against the mounted video USB.
