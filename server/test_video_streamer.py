import http.client
import io
import json
import os
import tempfile
import threading
import unittest
import xml.etree.ElementTree as ElementTree

from video_streamer import (
    CONTENT_DIRECTORY,
    StreamerHandler,
    StreamerServer,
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


class DlnaTest(unittest.TestCase):
    """Browse and play over HTTP the way a TV does."""

    DIDL = "{urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/}"
    TITLE = "{http://purl.org/dc/elements/1.1/}title"

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        os.makedirs(os.path.join(folder.name, "Tom & Jerry", "Serie1"))
        for name in ("Film.avi", "Tom & Jerry/Serie1/01.mkv", "Tom & Jerry/Serie1/02.mkv"):
            with open(os.path.join(folder.name, name), "wb") as handle:
                handle.write(b"0123456789")
        library = UsbLibrary(forced_mount=folder.name)
        library.refresh()
        StreamerHandler.log_message = lambda *args: None
        self.server = StreamerServer(("127.0.0.1", 0), StreamerHandler, library, "test-uuid", 0)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)

    def request(self, method, path, body=None, headers=None):
        connection = http.client.HTTPConnection("127.0.0.1", self.server.server_address[1], timeout=5)
        self.addCleanup(connection.close)
        connection.request(method, path, body, headers or {})
        response = connection.getresponse()
        return response, response.read()

    def browse(self, object_id, flag="BrowseDirectChildren", start=0, count=0, agent="SEC_HHP_[TV] Samsung"):
        body = (
            '<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body>'
            f'<u:Browse xmlns:u="{CONTENT_DIRECTORY}"><ObjectID>{object_id}</ObjectID>'
            f"<BrowseFlag>{flag}</BrowseFlag><Filter>*</Filter><StartingIndex>{start}</StartingIndex>"
            f"<RequestedCount>{count}</RequestedCount><SortCriteria/></u:Browse></s:Body></s:Envelope>"
        )
        response, data = self.request(
            "POST", "/dlna/control/ContentDirectory", body, {"User-Agent": agent}
        )
        values = {element.tag: element.text for element in ElementTree.fromstring(data).iter()}
        return response.status, values

    def test_tv_can_browse_folders_and_play(self):
        status, values = self.browse("0")
        self.assertEqual((status, values["TotalMatches"]), (200, "2"))
        root = ElementTree.fromstring(values["Result"])
        self.assertEqual([child.find(self.TITLE).text for child in root], ["Tom & Jerry", "Film"])

        series = root.find(self.DIDL + "container")
        _, values = self.browse(series.get("id"))
        season = ElementTree.fromstring(values["Result"]).find(self.DIDL + "container")
        self.assertEqual(season.get("parentID"), series.get("id"))

        _, values = self.browse(season.get("id"), start=1, count=1)
        self.assertEqual((values["NumberReturned"], values["TotalMatches"]), ("1", "2"))
        episode = ElementTree.fromstring(values["Result"]).find(self.DIDL + "item")
        self.assertEqual(episode.find(self.TITLE).text, "02")
        resource = episode.find(self.DIDL + "res")
        self.assertEqual(resource.get("size"), "10")
        self.assertIn("video/x-mkv", resource.get("protocolInfo"))

        path = "/media/" + resource.text.rpartition("/")[2]
        response, data = self.request("GET", path, headers={"Range": "bytes=2-4", "User-Agent": "SEC_HHP"})
        self.assertEqual((response.status, data), (206, b"234"))
        self.assertEqual(response.getheader("Content-Type"), "video/x-mkv")
        self.assertIn("DLNA.ORG_OP=01", response.getheader("contentFeatures.dlna.org"))

        _, values = self.browse(episode.get("id"), flag="BrowseMetadata")
        self.assertEqual(values["NumberReturned"], "1")

    def test_other_clients_keep_the_standard_mkv_type(self):
        _, values = self.browse("0", agent="VLC")
        series = ElementTree.fromstring(values["Result"]).find(self.DIDL + "container")
        _, values = self.browse(series.get("id"), agent="VLC")
        season = ElementTree.fromstring(values["Result"]).find(self.DIDL + "container")
        _, values = self.browse(season.get("id"), agent="VLC")
        self.assertIn("video/x-matroska", values["Result"])

    def test_unknown_object_returns_upnp_error(self):
        status, values = self.browse("missing")
        self.assertEqual(status, 500)
        self.assertEqual(values["{urn:schemas-upnp-org:control-1-0}errorCode"], "701")

    def test_device_description_links_are_valid(self):
        namespace = "{urn:schemas-upnp-org:device-1-0}"
        _, data = self.request("GET", "/device.xml")
        services = list(ElementTree.fromstring(data).iter(namespace + "service"))
        self.assertEqual(len(services), 2)
        for service in services:
            response, data = self.request("GET", service.find(namespace + "SCPDURL").text)
            self.assertEqual(response.status, 200)
            self.assertTrue(ElementTree.fromstring(data).tag.endswith("scpd"))
            response, _ = self.request("SUBSCRIBE", service.find(namespace + "eventSubURL").text)
            self.assertEqual(response.status, 200)
            self.assertTrue(response.getheader("SID"))

    def test_ipad_api_still_works(self):
        response, data = self.request("GET", "/api/videos")
        videos = json.loads(data)["videos"]
        self.assertEqual((response.status, len(videos)), (200, 3))
        response, data = self.request("PUT", f"/api/videos/{videos[0]['id']}/state", '{"progressMs":5000}')
        self.assertEqual(json.loads(data)["progressMs"], 5000)
        response, data = self.request("GET", f"/media/{videos[0]['id']}")
        self.assertEqual(data, b"0123456789")


if __name__ == "__main__":
    unittest.main()
