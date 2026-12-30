# videoipad USB streamer

This folder contains the LAN video streamer used by the iPad app. The project overview is in the repository [README](../README.md).

## Run

```bash
python3 server/video_streamer.py
python3 server/video_streamer.py --device /dev/sdb1
```

On the Raspberry Pi, `videoipad-streamer.service` runs the `--device /dev/sdb1` form and waits until that partition is mounted.

`--idle-suspend-seconds` defaults to 300. After that idle time the video USB is suspended. A video list or stream request wakes it. Install `server/99-videoipad-usb.rules` into `/etc/udev/rules.d/` so the Pi video USB port can autosuspend.

## REST API

- `GET /api/status` mount state
- `GET /api/videos` JSON list with USB path, format, length, progress, caption, speech, and stream URL
- `GET /api/videos/<id>` one video
- `GET|PUT /api/videos/<id>/state` playback progress, caption, and speech
- `POST /api/release` close open video handles so the drive can be ejected
- `POST /api/unmount` close handles, then unmount the video drive and leave it unmounted until it is plugged in again
- `GET /media/<id>` HTTP stream with Range support
- `GET /device.xml` UPnP device description

Playback state is stored on the USB drive next to each video as `.<filename>.json`, and progress is also written to the older `.<filename>` file.
