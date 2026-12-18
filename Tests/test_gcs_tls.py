"""Real helper subprocesses talking only to local, dual-listener MQTT/HTTPS fixtures."""
import base64
import hashlib
import json
from pathlib import Path
import shutil
import ssl
import subprocess
import sys
import tempfile
import unittest

from gcs_tls_fixture import issue
from test_gcs_collect import BODY, REMOTE, SCRIPT, Simulator, UUID


class TLSGatewayTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.keys = tempfile.TemporaryDirectory()
        cls.ca, cls.server = issue(cls.keys.name, "trusted")
        cls.other_ca, cls.other_server = issue(cls.keys.name, "other")
        _, cls.different_name_server = issue(cls.keys.name, "wrong-name", "not-localhost.example", issuer=cls.ca.parent)

    @classmethod
    def tearDownClass(cls):
        cls.keys.cleanup()

    def cli(self, command, sim, folder, *, ca=None, host="localhost", success=True):
        args = [sys.executable, "-B", str(SCRIPT), command, "--host", host, "--port", str(sim.port),
                "--http-port", str(sim.http_port), "--uuid", UUID, "--destination", str(folder)]
        if command == "download":
            args.extend(["--remote", REMOTE, "--size", str(len(BODY))])
        if ca:
            der = ssl.PEM_cert_to_DER_cert(ca.read_text())
            args.extend(["--tls-ca-der", base64.b64encode(der).decode()])
        run = subprocess.run(args, capture_output=True, text=True, timeout=15)
        events = [json.loads(line) for line in run.stdout.splitlines()]
        self.assertEqual(run.returncode, 0 if success else 1, (events, run.stderr))
        if not success:
            self.assertEqual(events[-1]["event"], "error")
            self.assertFalse(events[-1]["retryable"])
        return events

    def test_cache_and_resume_require_the_selected_tls_peer(self):
        with tempfile.TemporaryDirectory() as tmp, Simulator(mqtt_tls=self.server, http_tls=self.server) as sim:
            dest = Path(tmp)
            legacy = self.cli("download", sim, dest)[-1]
            original = Path(legacy["localPath"])
            self.assertFalse(legacy["cached"])
            listing = self.cli("inventory", sim, dest, ca=self.ca)
            self.assertFalse(next(e for e in listing if e["event"] == "inventory_page")["files"][0]["isDownloaded"])
            fresh = self.cli("download", sim, dest, ca=self.ca)[-1]
            tls = Path(fresh["localPath"])
            self.assertNotEqual(tls, original)
            self.assertFalse(fresh["cached"])
            self.assertEqual(fresh["sha256"], hashlib.sha256(BODY).hexdigest())
            self.assertEqual(tls.read_bytes(), original.read_bytes())
            recorded = json.loads(Path(str(tls) + ".katalog.json").read_text())["source"]["tlsPeer"]
            self.assertEqual(recorded["caSHA256"], hashlib.sha256(ssl.PEM_cert_to_DER_cert(self.ca.read_text())).hexdigest())
            self.assertEqual(recorded["host"], "localhost")
            tls_requests = len(sim.http_requests)
            self.assertTrue(self.cli("download", sim, dest, ca=self.ca)[-1]["cached"])
            self.assertEqual(len(sim.http_requests), tls_requests)
            self.assertEqual(sim.http.wire_prefixes, [b"G", b"\x16"])

            # A legacy manifest copied into the trusted subtree cannot certify even identical bytes.
            shutil.copyfile(str(original) + ".katalog.json", str(tls) + ".katalog.json")
            self.cli("download", sim, dest, ca=self.ca, success=False)
            self.assertEqual(original.read_bytes(), tls.read_bytes())
            self.assertEqual(len(sim.http_requests), tls_requests)
            tls.unlink()
            Path(str(tls) + ".katalog.json").unlink()
            source = dict(host="localhost", port=sim.port, httpPort=sim.http_port, uuid=UUID, path=REMOTE, size=len(BODY))
            part = tls.with_name(tls.name + "." + "3" * 32 + ".part")
            part.write_bytes(BODY[:16])
            prefix = dict(version=1, source=source, staging="public/downloads/" + UUID + "_12_00_00.ulg",
                          part=part.name, device=part.stat().st_dev, inode=part.stat().st_ino, bytes=16,
                          sha256=hashlib.sha256(BODY[:16]).hexdigest(), etag='"stable"')
            journal = Path(str(tls) + ".katalog.resume.json")
            journal.write_text(json.dumps(prefix))
            self.cli("download", sim, dest, ca=self.ca, success=False)
            self.assertEqual(part.read_bytes(), BODY[:16])
            self.assertEqual(json.loads(journal.read_text()), prefix)
            self.assertEqual(len(sim.http_requests), tls_requests)

    def test_wrong_ca_and_wrong_hostname_stop_mqtt_without_plaintext_or_publications(self):
        for ca, host in ((self.other_ca, "localhost"), (self.ca, "127.0.0.1")):
            with self.subTest(host=host), tempfile.TemporaryDirectory() as dest, Simulator(mqtt_tls=self.server, http_tls=self.server) as sim:
                events = self.cli("download", sim, dest, ca=ca, host=host, success=False)
                self.assertIn("CERTIFICATE_VERIFY_FAILED", events[-1]["message"])
                self.assertEqual(sim.mqtt.wire_prefixes, [b"\x16"])
                self.assertEqual(sim.http.wire_prefixes, [])
                self.assertEqual(sim.requests, [])
                self.assertFalse(list(Path(dest).rglob("*.ulg")))

    def test_independent_https_verification_stops_after_authenticated_mqtt(self):
        for https in (self.other_server, self.different_name_server):
            with self.subTest(https=https), tempfile.TemporaryDirectory() as dest, Simulator(mqtt_tls=self.server, http_tls=https) as sim:
                events = self.cli("download", sim, dest, ca=self.ca, success=False)
                self.assertIn("CERTIFICATE_VERIFY_FAILED", events[-1]["message"])
                self.assertTrue(sim.requests)
                self.assertEqual(set(sim.mqtt.wire_prefixes), {b"\x16"})
                self.assertEqual(sim.http.wire_prefixes, [b"\x16"])
                self.assertFalse(sim.http_requests)
                self.assertFalse(list(Path(dest).rglob("*.ulg")))
