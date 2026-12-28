import json
import os
import tempfile
import unittest

from video_streamer import probe_mkv, read_state, video_id_for, write_state


USB_VIDEO = "/Volumes/UBUNTU 24_0/Sicario (2015).mkv"


class StreamerHelpersTest(unittest.TestCase):
    def test_video_id_is_stable(self):
        self.assertEqual(video_id_for("Sicario (2015).mkv"), video_id_for("Sicario (2015).mkv"))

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

    @unittest.skipUnless(os.path.exists(USB_VIDEO), "USB sample video is not mounted")
    def test_usb_mkv_probe(self):
        probe = probe_mkv(USB_VIDEO)
        self.assertGreater(probe["lengthMs"], 0)
        self.assertIn("ita", probe["speechLanguages"])
        self.assertIn("ita", probe["captionLanguages"])


if __name__ == "__main__":
    unittest.main()
