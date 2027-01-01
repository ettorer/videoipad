# videoipad

`videoipad` is an iPad video player plus a small LAN streamer. The iPad app can open local films from Files or a USB drive, and it can also browse and play films shared by the streamer over HTTP.

The streamer is a Python 3 service. It waits for a USB drive, lists the videos on that drive, and serves them to the iPad. It advertises itself on the local network with DLNA/UPnP SSDP so the app can find it.

## What the iPad app does

The app is a Flutter iPad player. Playback uses `media_kit`, so it can open `.avi`, `.mkv`, and `.mp4` files, including alternate audio tracks and embedded captions.

Local playback:

- Open a video from Files, including a USB drive attached to the iPad.
- Appear in **Open with** for supported video formats.
- Double-tap the left or right side of the picture to skip 10 seconds.
- Show controls on tap, then hide them after a few seconds of no touch.
- Save playback position every 30 seconds. For a local file, the progress is stored next to the video in a file named with a leading dot plus the original filename.
- Remember the last opened local video. On the next start, reopen it, seek to the saved position, and pause.
- Remember the chosen caption language, including **Off**.

Network playback:

- Tap **Network** to discover streamers on the LAN.
- Show each streamer as `videoipad streamer` plus its hostname.
- If more than one streamer is found, choose which one to open.
- After a streamer is open, **Network** shows the cached folder list. Use refresh to reload that streamer.
- Browse the USB library by folder. Folders are treated as TV series or compilations, for example by director or genre.
- If a chosen film already has saved progress, ask whether to continue or start over.
- Save progress, caption choice, and speech language back to the streamer. Network progress is stored on the Pi USB drive next to the video as `.<filename>.json`, with the same milliseconds also written to `.<filename>`. Refresh is not required for resume; the app reloads that saved state when the video is opened.

The iPad asks for Local Network access the first time it searches for a streamer.

## What the streamer does

`server/video_streamer.py` is a standard-library Python service. It:

- Waits until the video USB drive is mounted.
- Scans the drive for video files and reads duration plus available audio and caption languages from MKV and MP4 files.
- Serves a JSON library and HTTP streams with Range support, so the iPad can seek.
- Stores playback state on the USB drive.
- Answers SSDP searches and publishes a UPnP MediaServer description at `/device.xml`.
- Lets DLNA clients such as smart TVs browse the folders and play the files. Files are sent as they are, without transcoding, so the TV must support their video and audio codecs.
- Can close open video handles and unmount the drive so it can be swapped.
- Suspends the video USB after 5 minutes of no list or stream requests, then wakes it when the app asks for the library or a video.

Folders on the USB drive are kept in each video `path`, so the app can rebuild the folder tree. A file in a series folder looks like:

```text
The Expanse/Serie1/01-The.Expanse.1x01.Dulcinea.mkv
```

Playback state is written next to each video as `.<filename>.json`. Progress is also written to the older `.<filename>` file.

## Repository layout

```text
lib/                 Flutter iPad app
ios/                 iPad Xcode project
server/video_streamer.py
server/videoipad-streamer.service
server/README.md     streamer notes and REST API
```

## Requirements

iPad app:

- Flutter 3.50 or compatible
- Xcode
- An iPad, or the iOS toolchain for a device build
- Local Network permission on the iPad

Streamer:

- Python 3.9 or newer
- A mounted USB drive with video files
- On Linux, `udisksctl` is used when available for mount and unmount

The streamer listens on TCP port `8765` and UDP port `1900`.

## Run the iPad app

```bash
flutter pub get
flutter run --release
```

Install to a connected iPad from Xcode or Flutter, then trust the developer profile on the device if iPadOS asks.

## Run the streamer

On a Mac, with a USB drive already mounted:

```bash
python3 server/video_streamer.py
```

The service prints its LAN URL, for example `http://192.168.1.10:8765/`. Open that page to confirm the drive and video list.

Useful options:

```bash
python3 server/video_streamer.py --port 8765
python3 server/video_streamer.py --mount "/Volumes/MyVideos"
python3 server/video_streamer.py --device /dev/sdb1
```

`--device` is the Linux mode used on the Raspberry Pi. The service waits until that block device exists and is mounted, then serves only that drive.

## Raspberry Pi

The current Pi setup keeps a music disk on `/dev/sda1` and expects the video disk on the other USB 3 port as `/dev/sdb1`.

Copy the streamer and unit, then adjust the user, paths, and device if needed:

```bash
mkdir -p /home/navipi/videoipad
cp server/video_streamer.py server/videoipad-streamer.service /home/navipi/videoipad/
sudo cp server/videoipad-streamer.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now videoipad-streamer.service
```

The unit runs:

```bash
/usr/bin/python3 /home/navipi/videoipad/video_streamer.py --device /dev/sdb1
```

Check it with:

```bash
systemctl status videoipad-streamer.service
curl http://127.0.0.1:8765/api/status
```

Unmount and release operate on `/dev/sdb1` only, so the music disk stays mounted. After unmount, the streamer waits until that USB drive is plugged in again.

The video USB is suspended after 5 minutes without a library or stream request. `GET /api/status` leaves it suspended. The next `/api/videos` or `/media/` request wakes it.

If the iPad finds more than one streamer, pick the Pi from the list.

## REST API

| Method | Path | Purpose |
| --- | --- | --- |
| `GET` | `/api/status` | Mount state, device, and video count |
| `GET` | `/api/videos` | JSON list of videos |
| `GET` | `/api/videos/<id>` | One video |
| `GET` | `/api/videos/<id>/state` | Saved progress, captions, and speech |
| `PUT` | `/api/videos/<id>/state` | Update saved playback state |
| `POST` | `/api/release` | Close open video handles |
| `POST` | `/api/unmount` | Close handles and unmount the video drive |
| `GET` | `/media/<id>` | HTTP video stream with Range support |
| `GET` | `/device.xml` | UPnP device description |

Each video object includes `id`, `name`, `path`, `format`, `lengthMs`, `progressMs`, `captionOff`, `captionLanguage`, `speechLanguage`, and `url`.

## Notes

- Keep the iPad and the streamer on the same LAN.
- Pause playback before unmounting the USB drive, then use **Unmount** in the app or `POST /api/release` before ejecting from the file manager.
- The streamer UUID is created next to the script in `.streamer_uuid` on first start.
