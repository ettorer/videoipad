import io
import json
import os
import tempfile
import unittest

from video_streamer import (
    UsbLibrary,
    probe_mkv,
    read_chunked_body,
    read_state,
    video_id_for,
    write_state,
)


USB_VIDEO = "/Volumes/UBUNTU 24_0/Sicario (2015).mkv"


class StreamerHelpersTest(unittest.TestCase):
    def test_video_id_is_stable(self):
        self.assertEqual(video_id_for("Sicario (2015).mkv"), video_id_for("Sicario (2015).mkv"))

    def test_chunked_put_body_is_decoded(self):
        body = b'{"progressMs":54321}'
        raw = b"%X\r\n%s\r\n0\r\n\r\n" % (len(body), body)
        self.assertEqual(read_chunked_body(io.BytesIO(raw)), body)

    def test_state_round_trip(self):
        with tempfile.TemporaryDirectory() as folder:
            video = os.path.join(folder, "movie.mkv")
            open(video, "wb").close()
            saved = write_state(
                video,
                {
                    "progressMs": 15000,
                    "captionOff": False,
                    "captionLanguage": "ita",
                    "speechLanguage": "eng",
                },
            )
            self.assertEqual(saved["progressMs"], 15000)
            loaded = read_state(video)
            self.assertEqual(loaded["captionLanguage"], "ita")
            self.assertEqual(loaded["speechLanguage"], "eng")
            with open(os.path.join(folder, ".movie.mkv.json"), encoding="utf-8") as handle:
                payload = json.load(handle)
            self.assertEqual(payload["progressMs"], 15000)

    def test_failed_unmount_does_not_block_later_refresh(self):
        library = UsbLibrary()
        library.release_media()
        self.assertTrue(library.media_blocked)
        with self.assertRaises(RuntimeError):
            library.unmount()
        self.assertFalse(library.media_blocked)
        self.assertFalse(library.hold_unmounted)

    def test_suspended_refresh_keeps_cached_library(self):
        library = UsbLibrary(idle_suspend_seconds=300)
        library.mount_point = "/media/navipi/120GB"
        library.volume_name = "120GB"
        library.videos = {"abc": {"id": "abc", "path": "/media/navipi/120GB/movie.mkv"}}
        library.suspended = True
        library.refresh()
        self.assertTrue(library.status()["mounted"])
        self.assertTrue(library.status()["suspended"])
        self.assertEqual(library.status()["videoCount"], 1)

    def test_idle_suspend_waits_for_timeout(self):
        library = UsbLibrary(idle_suspend_seconds=300)
        library.mount_point = "/media/navipi/120GB"
        library.maybe_suspend()
        self.assertFalse(library.suspended)

    def test_unmount_hold_skips_linux_remount_until_device_returns(self):
        library = UsbLibrary(device="/dev/null")
        library.hold_unmounted = True
        self.assertIsNone(library._find_linux_device_mount("/dev/null"))
        self.assertTrue(library.hold_unmounted)
        self.assertIsNone(library._find_linux_device_mount("/dev/videoipad-missing-usb"))
        self.assertFalse(library.hold_unmounted)

        with tempfile.TemporaryDirectory() as folder:
            library.forced_mount = folder
            library.refresh()
            self.assertEqual(library.mount_point, folder)
            self.assertTrue(library.status()["mounted"])

    @unittest.skipUnless(os.path.exists(USB_VIDEO), "USB sample video is not mounted")
    def test_usb_mkv_probe(self):
        probe = probe_mkv(USB_VIDEO)
        self.assertGreater(probe["lengthMs"], 0)
        self.assertIn("ita", probe["speechLanguages"])
        self.assertIn("ita", probe["captionLanguages"])


if __name__ == "__main__":
    unittest.main()
