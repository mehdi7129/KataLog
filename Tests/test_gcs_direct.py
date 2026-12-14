"""Exercise the real MAVLink codec without contacting a vehicle or broker."""

from collections import deque
import contextlib
import hashlib
import io
import json
from pathlib import Path
import socket
import struct
import sys
import tempfile
import unittest
from unittest.mock import patch
import zlib

from test_gcs_collect import REMOTE, SCRIPT, UUID, OTHER, gcs

sys.path.insert(0, str(SCRIPT.parent))
import gcs_direct as direct
from pymavlink.dialects.v20 import common as mav
from pymavlink.mavftp_op import (FTP_OP, OP_Ack, OP_BurstReadFile, OP_CalcFileCRC32,
                               OP_Nack, OP_OpenFileRO, OP_ReadFile, OP_TerminateSession)

IP = socket.inet_ntoa(bytes([10, 1, 2, 3]))


def synthetic_log(uuid):
    field = b"char[36] sys_uuid"
    value = b"000600000000" + bytes.fromhex(uuid)[::-1].hex().encode()
    header = gcs.MAGIC + b"\x01" + bytes(8)
    info = bytes([len(field)]) + field + value
    return header + struct.pack("<Hc", len(info), b"I") + info + bytes(range(256)) * 13


BODY = synthetic_log(UUID)


class Vehicle:
    """Synthetic TCP socket dropping the second packet of each burst."""
    def __init__(self, data=BODY, mode=None):
        self.codec = mav.MAVLink(None, srcSystem=17, srcComponent=mav.MAV_COMP_ID_AUTOPILOT1)
        self.data, self.mode = data, mode
        self.incoming, self.ops, self.bursts, self.reads = deque(), [], [], []
        self.opens = 0
        for _ in range(3):
            self.heartbeat(armed=mode == "armed")

    def heartbeat(self, *, armed=False):
        flags = mav.MAV_MODE_FLAG_SAFETY_ARMED if armed else 0
        self.incoming.append(self.codec.heartbeat_encode(mav.MAV_TYPE_SURFACE_BOAT, mav.MAV_AUTOPILOT_PX4,
                                                         flags, 0, mav.MAV_STATE_STANDBY).pack(self.codec))

    def settimeout(self, value):
        pass

    def setsockopt(self, *args):
        pass

    def close(self):
        pass

    def recv(self, count):
        if not self.incoming:
            raise socket.timeout()
        return self.incoming.popleft()

    def sendall(self, frame):
        request = self.codec.parse_char(frame)
        assert request.get_type() == "FILE_TRANSFER_PROTOCOL"
        assert (request.target_system, request.target_component) == (17, 1)
        raw = bytes(request.payload)
        seq, session, op, length, _, _, _, offset = struct.unpack_from("<HBBBBBBI", raw)
        self.ops.append(op)

        def answer(payload, start=0, index=1, done=0, nack=False):
            part = FTP_OP((seq + index) % 65536, 7, OP_Nack if nack else OP_Ack,
                          len(payload), op, done, start, payload).pack().ljust(251, b"\0")
            reply = self.codec.file_transfer_protocol_encode(0, request.get_srcSystem(),
                                                             request.get_srcComponent(), part)
            self.incoming.append(reply.pack(self.codec))

        if op in (OP_OpenFileRO, OP_CalcFileCRC32):
            assert raw[12:12 + length].decode() == REMOTE
        else:
            assert session == 7
        if op == OP_OpenFileRO:
            self.opens += 1
            grown = self.mode in ("grown", "grown-crc") and self.opens > 1
            shorter = self.mode == "appending" and self.opens == 1
            answer(struct.pack("<I", len(self.data) + int(grown) - int(shorter)))
        elif op == OP_ReadFile:
            self.reads.append(offset)
            answer(self.data[offset:offset + length], offset + int(self.mode == "offset"))
        elif op == OP_TerminateSession:
            answer(b"")
        elif op == OP_BurstReadFile:
            self.bursts.append(offset)
            if self.mode == "lost-verification" and self.opens == 2 and offset > direct.BLOCK * 5:
                self.incoming.append(b"")
                return
            if self.mode == "interrupt" and len(self.bursts) == 2:
                self.incoming.append(b"")
                return
            if self.mode == "armed-during":
                self.heartbeat(armed=True)
                return
            if self.mode == "cancel" and len(self.bursts) == 2:
                raise gcs.Cancelled("interrupted")
            stop = min(len(self.data), offset + 5 * length)
            for index, start in enumerate(range(offset, stop, length), 1):
                if index == 2 and start + length < stop:
                    continue
                payload = self.data[start:start + length]
                if self.mode == "different" and self.opens == 2 and start == 5 * direct.BLOCK:
                    payload = bytes([payload[0] ^ 1]) + payload[1:]
                answer(payload, start, index, int(start + length >= stop))
        elif op == OP_CalcFileCRC32:
            if self.mode in ("unsupported", "different", "lost-verification"):
                answer(b"\x07", nack=True)
                return
            if self.mode == "nack-crc":
                answer(b"\x01", nack=True)
                return
            value = zlib.crc32(self.data, 0xffffffff) ^ 0xffffffff
            answer(struct.pack("<I", value ^ int(self.mode in ("bad-crc", "grown-crc"))))
        else:
            raise AssertionError(f"Forbidden operation {op}")


class DirectTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.target = self.root / UUID / "2026-09-01/12_00_00.ulg"
        self.journal = Path(str(self.target) + ".katalog.direct.resume.json")
        self.output = io.StringIO()

    def collect(self, vehicle, expected=len(BODY), ip=IP):
        with (patch.object(socket, "create_connection", return_value=vehicle) as connect,
              patch.object(gcs, "MQTT", side_effect=AssertionError("unexpected GCS staging")),
              patch.object(gcs, "copy_http", side_effect=AssertionError("unexpected HTTP")),
              contextlib.redirect_stdout(self.output)):
            gcs.download("gateway.local", 1999, 8080, UUID, REMOTE, expected, self.root, direct_ip=ip)
        if connect.called:
            connect.assert_called_once_with((ip, 5760), timeout=6)
        return [json.loads(line) for line in self.output.getvalue().splitlines()]

    def test_missing_frames_crc_and_cache(self):
        vehicle = Vehicle()
        with patch.object(direct.secrets, "randbelow", return_value=65530):
            events = self.collect(vehicle)
        self.assertIn(direct.BLOCK, vehicle.reads)
        self.assertEqual(set(vehicle.ops), {1, 4, 5, 14, 15})
        self.assertEqual(vehicle.opens, 2)
        self.assertEqual(self.target.read_bytes(), BODY)
        self.assertEqual(events[-1]["sha256"], hashlib.sha256(BODY).hexdigest())
        self.assertEqual(events[-1]["bytes"], len(BODY))
        self.assertEqual([e["phase"] for e in events if e["event"] == "phase"], ["direct", "verification"])
        manifest = json.loads(Path(str(self.target) + ".katalog.json").read_text())
        self.assertEqual(manifest["source"]["directIP"], IP)
        self.assertEqual(manifest["crc32"], f"{zlib.crc32(BODY, 0xffffffff) ^ 0xffffffff:08x}")
        self.assertFalse(self.journal.exists())
        self.assertFalse(list(self.root.rglob("*.part")))
        cached = Vehicle()
        self.assertTrue(self.collect(cached)[-1]["cached"])
        self.assertEqual(cached.ops, [])

    def test_checkpoint_survives_connection_failure(self):
        with self.assertRaises(ConnectionError):
            self.collect(Vehicle(mode="interrupt"))
        self.assertFalse(self.target.exists())
        checkpoint = json.loads(self.journal.read_text())
        self.assertEqual(checkpoint["bytes"], 5 * direct.BLOCK)
        part = self.target.with_name(checkpoint["part"])
        self.assertEqual(part.read_bytes(), BODY[:checkpoint["bytes"]])
        with part.open("ab") as stream:
            stream.write(b"uncommitted tail")
        vehicle = Vehicle()
        self.collect(vehicle)
        self.assertEqual(vehicle.bursts[0], checkpoint["bytes"])
        self.assertEqual(self.target.read_bytes(), BODY)

    def test_unsupported_crc_requires_independent_exact_second_read(self):
        vehicle = Vehicle(mode="unsupported")
        self.collect(vehicle)
        self.assertEqual(vehicle.bursts.count(0), 2)
        self.assertEqual(vehicle.ops.count(OP_CalcFileCRC32), 1)
        manifest = json.loads(Path(str(self.target) + ".katalog.json").read_text())
        self.assertEqual(manifest["verifiedBy"], "readback")
        self.assertEqual(self.target.read_bytes(), BODY)

    def test_large_files_use_resumable_readback_without_blocking_remote_crc(self):
        vehicle = Vehicle()
        with patch.object(gcs, "DIRECT_CRC_MAX_BYTES", len(BODY) - 1):
            events = self.collect(vehicle)
        self.assertEqual(vehicle.bursts.count(0), 2)
        self.assertNotIn(OP_CalcFileCRC32, vehicle.ops)
        self.assertEqual(vehicle.opens, 3)
        self.assertTrue(all(event["readback"] for event in events if event["event"] == "phase"))
        verification = [event["bytes"] for event in events if event.get("phase") == "verification"]
        self.assertEqual(verification[0], 0)
        self.assertEqual(verification[-1], len(BODY))
        manifest = json.loads(Path(str(self.target) + ".katalog.json").read_text())
        self.assertEqual(manifest["verifiedBy"], "readback")
        self.assertEqual(self.target.read_bytes(), BODY)

    def test_timeout_during_first_burst_is_retryable_with_a_local_proof(self):
        with patch.object(direct.Reader, "burst", side_effect=TimeoutError("timed out")), \
                self.assertRaisesRegex(gcs.CollectionError, "Délai de réponse") as failure:
            self.collect(Vehicle())
        self.assertTrue(failure.exception.retryable)
        self.assertEqual(json.loads(self.journal.read_text())["bytes"], 0)
        self.assertFalse(self.target.exists())
        self.collect(Vehicle())
        self.assertEqual(self.target.read_bytes(), BODY)

    def test_corrupt_verification_proof_cannot_skip_blocks_or_destroy_download(self):
        with self.assertRaises(ConnectionError):
            self.collect(Vehicle(mode="lost-verification"))
        proof = json.loads(self.journal.read_text())
        part = self.target.with_name(proof["part"])
        for replacement in (True, -1, 0, len(BODY), "3"):
            with self.subTest(offset=replacement):
                self.journal.write_text(json.dumps(dict(proof, verifiedBytes=replacement)))
                vehicle = Vehicle()
                with self.assertRaisesRegex(gcs.CollectionError, "Preuve"):
                    self.collect(vehicle)
                self.assertEqual(vehicle.ops, [])
                self.assertFalse(self.target.exists())
                self.assertEqual(part.read_bytes(), BODY)
        self.journal.write_text(json.dumps(dict(proof, verifiedSHA256="0" * 64)))
        with self.assertRaisesRegex(gcs.LocalResumeConflict, "a changé"):
            self.collect(Vehicle())
        self.assertFalse(self.target.exists())
        self.assertEqual(part.read_bytes(), BODY)
        self.journal.write_text(json.dumps(proof))
        self.collect(Vehicle())
        self.assertEqual(self.target.read_bytes(), BODY)

    def test_different_second_read_never_publishes(self):
        with self.assertRaisesRegex(gcs.CollectionError, "relecture"):
            self.collect(Vehicle(mode="different"))
        self.assertFalse(self.target.exists())
        self.assertFalse(self.journal.exists())

    def test_crc_timeout_leaves_full_checkpoint_and_switches_to_readback(self):
        with patch.object(direct.Reader, "crc32", side_effect=TimeoutError()), self.assertRaises(gcs.CollectionError) as caught:
            self.collect(Vehicle())
        self.assertTrue(caught.exception.retryable)
        self.assertFalse(self.target.exists())
        self.assertEqual(json.loads(self.journal.read_text())["bytes"], len(BODY))
        vehicle = Vehicle()
        self.collect(vehicle)
        self.assertNotIn(OP_CalcFileCRC32, vehicle.ops)
        self.assertEqual(vehicle.bursts.count(0), 1)
        self.assertEqual(self.target.read_bytes(), BODY)

    def test_full_checkpoint_resumes_verification_at_last_verified_byte(self):
        with self.assertRaises(ConnectionError):
            self.collect(Vehicle(mode="lost-verification"))
        proof = json.loads(self.journal.read_text())
        self.assertEqual(proof["bytes"], len(BODY))
        self.assertGreater(proof["verifiedBytes"], 0)
        self.assertLess(proof["verifiedBytes"], len(BODY))
        vehicle = Vehicle()
        self.output = io.StringIO()
        resumed = self.collect(vehicle)
        self.assertEqual(resumed[0]["phase"], "verification")
        self.assertTrue(resumed[0]["readback"])
        self.assertEqual(resumed[0]["bytes"], proof["verifiedBytes"])
        self.assertNotIn(OP_CalcFileCRC32, vehicle.ops)
        self.assertEqual(vehicle.bursts[0], proof["verifiedBytes"])
        self.assertEqual(self.target.read_bytes(), BODY)

    def test_wrong_device_or_armed_state_cannot_discard_a_prefix(self):
        with self.assertRaises(ConnectionError):
            self.collect(Vehicle(mode="interrupt"))
        proof = json.loads(self.journal.read_text())
        part = self.target.with_name(proof["part"])
        for vehicle in (Vehicle(mode="armed"), Vehicle(synthetic_log(OTHER))):
            with self.assertRaises(gcs.LocalResumeConflict):
                self.collect(vehicle)
            self.assertEqual(json.loads(self.journal.read_text()), proof)
            self.assertEqual(part.read_bytes(), BODY[:proof["bytes"]])
        self.collect(Vehicle())
        self.assertEqual(self.target.read_bytes(), BODY)

    def test_crc_wait_does_not_issue_another_command_without_fresh_telemetry(self):
        vehicle = Vehicle()
        with patch.object(socket, "create_connection", return_value=vehicle), direct.Reader(IP, REMOTE) as reader:
            send = vehicle.sendall
            receive = vehicle.recv
            now = [direct.time.monotonic()]

            def timed_receive(count):
                now[0] += 0.6
                return receive(count)

            def slow_crc(frame):
                send(frame)
                reader.last_heartbeat -= 10
                for _ in range(3):
                    vehicle.heartbeat()

            with (patch.object(vehicle, "sendall", slow_crc), patch.object(vehicle, "recv", timed_receive),
                  patch.object(direct.time, "monotonic", side_effect=lambda: now[0])):
                self.assertEqual(reader.crc32(), zlib.crc32(BODY, 0xffffffff) ^ 0xffffffff)
            self.assertEqual(vehicle.ops, [OP_CalcFileCRC32])
            self.assertFalse(vehicle.incoming)

    def test_buffered_telemetry_after_slow_local_hash_does_not_allow_another_request(self):
        vehicle = Vehicle()
        with patch.object(socket, "create_connection", return_value=vehicle), direct.Reader(IP, REMOTE) as reader:
            reader.open_file()
            reader.last_heartbeat -= 12
            for _ in range(3):
                vehicle.heartbeat()
            # Three stale packets already buffered on a quiet link do not suffice.
            with self.assertRaises(TimeoutError):
                reader.read(0)
        self.assertEqual(vehicle.ops, [OP_OpenFileRO])

    def test_slow_local_disk_waits_for_current_telemetry_before_resuming(self):
        vehicle = Vehicle()
        with patch.object(socket, "create_connection", return_value=vehicle), direct.Reader(IP, REMOTE) as reader:
            reader.open_file()
            reader.last_heartbeat -= 12
            receive = vehicle.recv
            now = [direct.time.monotonic()]
            def timed_receive(count):
                now[0] += 0.5
                return receive(count)
            for _ in range(3):
                vehicle.heartbeat()
            with (patch.object(vehicle, "recv", timed_receive),
                  patch.object(direct.time, "monotonic", side_effect=lambda: now[0])):
                self.assertEqual(reader.read(0), BODY[:direct.BLOCK])
            self.assertEqual(vehicle.ops, [OP_OpenFileRO, OP_ReadFile])

    def test_state_change_while_analyzing_local_bytes_prevents_any_more_read(self):
        vehicle = Vehicle()
        with patch.object(socket, "create_connection", return_value=vehicle), direct.Reader(IP, REMOTE) as reader:
            reader.open_file()
            reader.last_heartbeat -= 8
            vehicle.heartbeat(armed=True)
            with self.assertRaises(direct.DirectError):
                reader.read(0)
        self.assertEqual(vehicle.ops, [OP_OpenFileRO])

    def test_manual_cancel_keeps_prefix_and_rejects_local_changes(self):
        with self.assertRaises(gcs.Cancelled):
            self.collect(Vehicle(mode="cancel"))
        proof = json.loads(self.journal.read_text())
        part = self.target.with_name(proof["part"])
        part.write_bytes(bytes(proof["bytes"]))
        vehicle = Vehicle()
        with self.assertRaisesRegex(gcs.CollectionError, "Preuve"):
            self.collect(vehicle)
        self.assertEqual(vehicle.ops, [])
        self.assertEqual(part.read_bytes(), bytes(proof["bytes"]))
        self.assertTrue(self.journal.exists())

    def test_never_publish_on_wrong_drone_unsafe_state_bad_offset_or_bad_crc(self):
        for mode in ("wrong-id", "armed", "armed-during", "offset", "bad-crc", "nack-crc"):
            with self.subTest(mode=mode):
                vehicle = Vehicle(synthetic_log(OTHER) if mode == "wrong-id" else BODY, mode=mode)
                with self.assertRaises((gcs.CollectionError, direct.DirectError)):
                    self.collect(vehicle)
                if mode == "armed":
                    self.assertEqual(vehicle.ops, [])
                if mode == "armed-during":
                    self.assertEqual(vehicle.ops[-1], OP_BurstReadFile)
                if mode in ("wrong-id", "offset"):
                    self.assertEqual(vehicle.bursts, [])
                self.assertFalse(self.target.exists())
                self.assertFalse(Path(str(self.target) + ".katalog.json").exists())

    def test_growth_before_and_after_never_publishes(self):
        for expected, mode in ((len(BODY) - 1, None), (len(BODY), "grown")):
            with self.assertRaises(gcs.LogGrowing) as error:
                self.collect(Vehicle(mode=mode), expected)
            self.assertEqual(error.exception.actual, expected + 1)
            self.assertFalse(self.target.exists())
            self.assertEqual(self.journal.exists(), mode == "grown")
        appended = Vehicle(BODY + b"!")
        self.collect(appended, len(BODY) + 1)
        self.assertEqual(appended.bursts, [len(BODY)])
        self.assertEqual(self.target.read_bytes(), BODY + b"!")
        self.assertFalse(self.journal.exists())

    def test_address_change_requires_the_same_drone_and_restarts_verification_only(self):
        with self.assertRaises(ConnectionError):
            self.collect(Vehicle(mode="lost-verification"))
        checkpoint = self.journal.read_bytes()
        other_ip = socket.inet_ntoa(bytes([10, 1, 2, 4]))
        with self.assertRaises(gcs.LocalResumeConflict):
            self.collect(Vehicle(synthetic_log(OTHER)), ip=other_ip)
        self.assertEqual(self.journal.read_bytes(), checkpoint)
        moved = Vehicle()
        self.collect(moved, ip=other_ip)
        self.assertEqual(moved.bursts[0], 0)
        self.assertNotIn(OP_CalcFileCRC32, moved.ops)
        manifest = json.loads(Path(str(self.target) + ".katalog.json").read_text())
        self.assertEqual(manifest["source"]["directIP"], other_ip)
        self.assertEqual(self.target.read_bytes(), BODY)

    def test_preflight_growth_preserves_the_previous_contiguous_prefix(self):
        with self.assertRaises(ConnectionError):
            self.collect(Vehicle(mode="interrupt"))
        original = self.journal.read_bytes()
        appended = BODY + b"more bytes"
        with self.assertRaises(gcs.LogGrowing):
            self.collect(Vehicle(appended))
        self.assertEqual(self.journal.read_bytes(), original)
        vehicle = Vehicle(appended)
        self.collect(vehicle, len(appended))
        self.assertEqual(vehicle.bursts[0], json.loads(original)["bytes"])
        self.assertEqual(self.target.read_bytes(), appended)

    def test_appending_at_eof_requires_confirmed_growth_then_finishes_the_last_burst(self):
        with self.assertRaises(gcs.LogGrowing) as error:
            self.collect(Vehicle(mode="appending"), len(BODY) - 1)
        self.assertEqual(error.exception.actual, len(BODY))
        self.assertFalse(self.target.exists())
        checkpoint = json.loads(self.journal.read_text())
        self.assertGreater(checkpoint["bytes"], 0)
        self.assertLess(checkpoint["bytes"], len(BODY) - 1)
        stable = Vehicle()
        self.collect(stable)
        self.assertEqual(stable.bursts[0], checkpoint["bytes"])
        self.assertEqual(self.target.read_bytes(), BODY)

    def test_changed_crc_only_reschedules_when_a_fresh_size_is_larger(self):
        with self.assertRaises(gcs.LogGrowing):
            self.collect(Vehicle(mode="grown-crc"))
        self.assertFalse(self.target.exists())
        self.assertTrue(self.journal.exists())
        stable = Vehicle(BODY + b"!")
        self.collect(stable, len(BODY) + 1)
        self.assertEqual(self.target.read_bytes(), BODY + b"!")

    def test_large_file_rechecks_size_before_starting_readback(self):
        growing = Vehicle(mode="grown")
        with patch.object(gcs, "DIRECT_CRC_MAX_BYTES", len(BODY) - 1), self.assertRaises(gcs.LogGrowing):
            self.collect(growing)
        self.assertNotIn(OP_CalcFileCRC32, growing.ops)
        self.assertEqual(growing.bursts.count(0), 1)
        self.assertFalse(self.target.exists())
        self.assertTrue(self.journal.exists())

    def test_later_growth_preserves_earlier_verified_copy_and_finds_new_one_in_inventory(self):
        self.collect(Vehicle())
        original = Path(str(self.target) + ".katalog.json").read_bytes()
        final = BODY + b"new recording data"
        result = self.collect(Vehicle(final), len(final))[-1]
        new_target = Path(result["localPath"])
        self.assertNotEqual(new_target, self.target)
        self.assertEqual(new_target.read_bytes(), final)
        self.assertEqual(self.target.read_bytes(), BODY)
        self.assertEqual(Path(str(self.target) + ".katalog.json").read_bytes(), original)
        for relocate in (False, True):
            if relocate:
                self.target.rename(self.target.with_suffix(".old"))
            listing = [{"path": REMOTE, "size": len(final)}]
            with patch.object(gcs, "list_directory", return_value=([], listing)):
                item, = gcs.inventory("gateway.local", 1999, UUID, self.root)
            self.assertTrue(item["isDownloaded"])
            self.assertEqual(item["localPath"], str(new_target))
            self.assertEqual(item["sha256"], hashlib.sha256(final).hexdigest())
            cached = Vehicle(final)
            self.assertTrue(self.collect(cached, len(final))[-1]["cached"])
            self.assertEqual(cached.ops, [])

    def test_a_smaller_manual_file_does_not_authorize_a_new_version(self):
        self.target.parent.mkdir(parents=True)
        self.target.write_bytes(BODY[:80])
        vehicle = Vehicle()
        with self.assertRaisesRegex(gcs.CollectionError, "non vérifié"):
            self.collect(vehicle)
        self.assertEqual(vehicle.ops, [])
        self.assertEqual(self.target.read_bytes(), BODY[:80])
        self.assertEqual(list(self.root.rglob("*.ulg")), [self.target])

    def test_refuse_public_hosts_tls_downgrade_and_32bit_overflow(self):
        for address in ("127.0.0.1", "example.org", "8.8.8.8", IP + ":80", socket.inet_ntoa(bytes([169, 254, 1, 1])), "::1"):
            with self.assertRaises(direct.DirectError):
                self.collect(Vehicle(), ip=address)
        with self.assertRaisesRegex(gcs.CollectionError, "4 Gio"):
            self.collect(Vehicle(), 2 ** 32)
        token = gcs.TLS_PEER.set(object())
        try:
            with self.assertRaisesRegex(gcs.CollectionError, "authentifiée"):
                self.collect(Vehicle())
        finally:
            gcs.TLS_PEER.reset(token)
