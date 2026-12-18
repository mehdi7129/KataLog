"""One read-only PX4 MAVFTP session for a user-selected GCS log.

TCP carries MAVLink frames, not a reliable file stream. The vehicle's gateway
can still drop frames. Never append bytes with an unverified offset, reset
another client's session or issue vehicle commands.
"""

from collections import deque
import contextlib
import ipaddress
import re
import secrets
import socket
import struct
import time

from pymavlink.dialects.v20 import common as mav
from pymavlink.mavftp_op import (FTP_OP, OP_Ack, OP_BurstReadFile, OP_CalcFileCRC32,
                               OP_Nack, OP_OpenFileRO, OP_ReadFile, OP_TerminateSession)


BLOCK = 239
MAX_OFFSET = (1 << 32) - 1
CLIENT = 248
COMPONENT = mav.MAV_COMP_ID_MISSIONPLANNER
READ_OPERATIONS = (OP_OpenFileRO, OP_ReadFile, OP_BurstReadFile, OP_TerminateSession, OP_CalcFileCRC32)


class DirectError(ValueError):
    """A protocol, address or identity error. Transport errors are separate."""


class CRCUnavailable(DirectError):
    """The remote FTP implementation doesn't implement CalcFileCRC32."""


class EndOfFileChanged(DirectError):
    """A burst crossed the advertised EOF. Confirm size by reopening the file."""


def require(condition, message):
    if not condition:
        raise DirectError(message)


def endpoint(address):
    try:
        ip = ipaddress.IPv4Address(address)
    except ipaddress.AddressValueError as error:
        raise DirectError("Indiquez l’adresse IPv4 locale du drone.") from error
    # RFC 1918 only. is_private also admits loopback, documentation and link-local addresses.
    first, second, third, last = ip.packed
    private = ((first == 10 and (second, third, last) not in ((0, 0, 0), (255, 255, 255)))
               or (first == 172 and 16 <= second <= 31 and (second, third, last) not in ((16, 0, 0), (31, 255, 255)))
               or (first == 192 and second == 168 and (third, last) not in ((0, 0), (255, 255))))
    require(isinstance(address, str) and private,
            "Le téléchargement direct nécessite une adresse IPv4 privée du drone.")
    return str(ip), 5760


class Reader:
    def __init__(self, address, remote):
        self.endpoint = endpoint(address)
        self.path = remote.encode("utf-8")
        require(len(self.path) <= BLOCK and remote.startswith("/fs/microsd/log/")
                and remote.lower().endswith(".ulg") and not set(remote.split("/")[1:]) & {"", ".", ".."}
                and not any(c in remote for c in ("\x00", "\\", "%")),
                "Chemin incompatible avec la lecture directe MAVFTP.")
        self.codec = mav.MAVLink(None, srcSystem=CLIENT, srcComponent=COMPONENT)
        self.codec.robust_parsing = True
        self.sequence = secrets.randbelow(65536)
        self.replies = deque()
        self.vehicle = self.last_heartbeat = self.session = self.size = None
        self.heartbeats = 0
        self.allowed = True

    def __enter__(self):
        self.sock = socket.create_connection(self.endpoint, timeout=6)
        try:
            self.sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            deadline = time.monotonic() + 10
            while self.heartbeats < 3:
                self._receive(deadline)
                require(not self.replies, "Un autre transfert est en cours sur ce drone.")
            return self
        except BaseException:
            self.sock.close()
            raise

    def __exit__(self, *_):
        try:
            if self.session is not None and self.allowed:
                with contextlib.suppress(OSError, DirectError):
                    self.close_file()
        finally:
            self.sock.close()

    def _fresh(self):
        require(self.allowed, "La lecture directe a été suspendue.")
        if self.last_heartbeat is None or time.monotonic() - self.last_heartbeat >= 4:
            raise TimeoutError("Signal du drone perdu. Reprise après vérification de sa disponibilité.")

    def _refresh_after_wait(self):
        """Revalidate the connection after a long local hash, sync or remote CRC."""
        require(self.allowed, "La lecture directe a été suspendue.")
        start = time.monotonic()
        if self.last_heartbeat is not None and start - self.last_heartbeat >= 4:
            self.heartbeats = 0
            # The socket may contain several buffered heartbeats after local
            # disk I/O. Require continuing telemetry beyond that initial batch.
            try:
                while self.heartbeats < 3 or self.last_heartbeat < start + 1:
                    self._receive(start + 10, passive=True)
            except BaseException:
                self.allowed = False
                raise
        self._fresh()

    def _heartbeat(self, message, sender):
        if sender[1] != mav.MAV_COMP_ID_AUTOPILOT1:
            return
        if (self.vehicle not in (None, sender) or not 1 <= sender[0] <= 254 or sender[0] == CLIENT
                or message.autopilot != mav.MAV_AUTOPILOT_PX4
                or message.base_mode & mav.MAV_MODE_FLAG_SAFETY_ARMED
                or message.system_status not in (mav.MAV_STATE_STANDBY, mav.MAV_STATE_ACTIVE)):
            self.allowed = False
            raise DirectError("Lecture suspendue. Vérifiez que l’adresse correspond à un seul drone PX4 désarmé.")
        self.vehicle = sender
        self.last_heartbeat = time.monotonic()
        self.heartbeats += 1

    def _receive(self, deadline, *, passive=False):
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError("Délai de réponse MAVFTP dépassé.")
        self.sock.settimeout(min(60 if passive else 4, remaining))
        data = self.sock.recv(65536)
        if not data:
            raise ConnectionError("Connexion directe interrompue.")
        for message in self.codec.parse_buffer(data) or ():
            sender = message.get_srcSystem(), message.get_srcComponent()
            if message.get_type() == "HEARTBEAT":
                self._heartbeat(message, sender)
            elif message.get_type() == "FILE_TRANSFER_PROTOCOL":
                if (sender != self.vehicle or message.target_system not in (0, CLIENT)
                        or message.target_component not in (0, COMPONENT)):
                    self.allowed = False
                    raise DirectError("Un autre client utilise la liaison de transfert du drone.")
                payload = bytes(message.payload)
                seq, session, op, size, request, done, _, offset = struct.unpack_from("<HBBBBBBI", payload)
                require(op in (OP_Ack, OP_Nack) and size <= BLOCK, "Trame MAVFTP invalide.")
                self.replies.append(FTP_OP(seq, session, op, size, request, done, offset, payload[12:12 + size]))
        if self.last_heartbeat is not None and not passive:
            self._fresh()

    def _reply(self, deadline, *, passive=False):
        while not self.replies:
            self._receive(deadline, passive=passive)
        if not passive:
            self._fresh()
        return self.replies.popleft()

    def _packet(self, operation, offset=0, length=0):
        require(operation in READ_OPERATIONS, "Opération MAVFTP non autorisée.")
        if operation in (OP_OpenFileRO, OP_CalcFileCRC32):
            require(self.session is None, "Un fichier est déjà ouvert.")
            data, length = self.path, len(self.path)
        else:
            require(self.session is not None, "Aucune session MAVFTP ouverte.")
            data = b""
        if operation in (OP_ReadFile, OP_BurstReadFile):
            require(0 <= offset < self.size and 0 < length <= BLOCK, "Lecture hors du fichier.")
        request = FTP_OP(self.sequence, self.session or 0, operation, length, 0, 0, offset, data)
        self.sequence = (self.sequence + 2) & 0xffff
        return request

    def _send(self, request):
        require(request.opcode in READ_OPERATIONS, "Opération MAVFTP non autorisée.")
        if request.opcode == OP_TerminateSession:
            self._fresh()  # Cleanup must never wait to re-establish a lost link.
        else:
            self._refresh_after_wait()
        payload = request.pack().ljust(251, b"\0")
        message = self.codec.file_transfer_protocol_encode(0, *self.vehicle, payload)
        frame = message.pack(self.codec)
        self.codec.seq = (self.codec.seq + 1) & 0xff
        self.sock.settimeout(2)
        self.sock.sendall(frame)

    @staticmethod
    def _check_ack(reply):
        if reply.opcode == OP_Nack:
            code = reply.payload[0] if reply.size else None
            if reply.req_opcode == OP_CalcFileCRC32 and code == 7:
                raise CRCUnavailable("Le drone ne propose pas le contrôle CRC.")
            if code in (4, 5):
                raise ConnectionError("Session de transfert du drone indisponible.")
            if code == 10:
                raise DirectError("Log introuvable sur le drone. Actualisez l’inventaire.")
            raise DirectError(f"Lecture directe refusée par le drone (MAVFTP {reply.req_opcode}, code {code}).")
        require(reply.opcode == OP_Ack, "Acquittement MAVFTP manquant.")

    def _request(self, operation, offset=0, length=0, *, attempts=3, timeout=2):
        request = self._packet(operation, offset, length)
        for attempt in range(attempts):
            self._send(request)
            deadline = time.monotonic() + timeout
            try:
                while True:
                    reply = self._reply(deadline, passive=operation == OP_CalcFileCRC32)
                    if reply.req_opcode != operation or reply.seq != (request.seq + 1) & 0xffff:
                        continue
                    self._check_ack(reply)
                    if operation == OP_ReadFile:
                        require(reply.session == self.session, "La session de lecture a changé.")
                    return reply
            except TimeoutError:
                if attempt == attempts - 1:
                    raise

    def open_file(self):
        reply = self._request(OP_OpenFileRO)
        self.session = reply.session
        require(reply.size == 4, "Taille distante absente.")
        self.size = struct.unpack("<I", reply.payload)[0]
        return self.size

    def close_file(self):
        try:
            self._request(OP_TerminateSession, attempts=1, timeout=1.5)
        finally:
            self.session = None

    def read(self, offset, length=BLOCK):
        length = min(length, self.size - offset)
        result = self._request(OP_ReadFile, offset, length)
        require(result.offset == offset and result.size == length, "Bloc reçu au mauvais emplacement.")
        return result.payload

    def crc32(self):
        # Reading a large SD card can delay the heartbeat on the same link.
        # Wait passively for this single reply, without retrying the CRC or
        # transmitting anything else until fresh disarmed telemetry returns.
        reply = self._request(OP_CalcFileCRC32, timeout=180, attempts=1)
        require(reply.size == 4, "Somme de contrôle du drone absente.")
        self._refresh_after_wait()
        return struct.unpack("<I", reply.payload)[0]

    def burst(self, start):
        """Return one contiguous block. Repair missing frames before committing."""
        request = self._packet(OP_BurstReadFile, start, BLOCK)
        self._send(request)
        deadline = time.monotonic() + 2.5
        data = bytearray()
        gaps = []
        while start + len(data) < self.size:
            try:
                reply = self._reply(deadline)
            except TimeoutError:
                if not data:
                    raise
                break
            if (reply.req_opcode != OP_BurstReadFile or reply.session != self.session
                    or (reply.seq - request.seq - 1) % 65536 >= 32768):
                continue
            self._check_ack(reply)
            end = start + len(data)
            if reply.offset == end and end < self.size < end + reply.size:
                raise EndOfFileChanged("Bloc de lecture au-delà de la taille annoncée.")
            require(0 < reply.size <= BLOCK and reply.offset + reply.size <= self.size
                    and reply.offset + reply.size - start <= 4 * 1024 * 1024,
                    "Bloc MAVFTP hors du fichier ou trop volumineux.")
            if reply.offset < end:
                continue
            if reply.offset > end:
                gaps.append((end, reply.offset))
                data.extend(bytes(reply.offset - end))
            data.extend(reply.payload)
            self.sequence = (reply.seq + 1) & 0xffff
            if reply.burst_complete:
                break
            deadline = time.monotonic() + 2
        for offset, stop in gaps:
            while offset < stop:
                block = self.read(offset, min(BLOCK, stop - offset))
                data[offset - start:offset - start + len(block)] = block
                offset += len(block)
        require(data, "Aucun octet reçu en lecture directe.")
        return data

    def verify_identity(self, uuid):
        """Cross-check the selected GCS device against the typed ULog INFO field."""
        prefix = bytearray()
        offset = 16
        while len(prefix) < min(self.size, 65536):
            prefix.extend(self.read(len(prefix)))
            require(prefix.startswith(b"ULog\x01\x12\x35"), "Signature ULog invalide.")
            while offset + 3 <= len(prefix):
                length, kind = struct.unpack_from("<HB", prefix, offset)
                end = offset + 3 + length
                if end > len(prefix):
                    break
                if kind in (ord("A"), ord("D")):
                    raise DirectError("Identité du drone absente de l’en-tête du log.")
                if kind == ord("I") and length > 0:
                    field = prefix[offset + 3:end]
                    key_end = 1 + field[0]
                    if re.fullmatch(rb"char\[(?:24|36)\] sys_uuid", field[1:key_end]):
                        recorded = bytes(field[key_end:]).upper()
                        suffix = bytes.fromhex(uuid)[::-1].hex().upper().encode("ascii")
                        require(re.fullmatch(rb"(?:[0-9A-F]{12})?[0-9A-F]{24}", recorded)
                                and recorded.endswith(suffix), "Ce log ne correspond pas au drone sélectionné.")
                        return
                offset = end
        raise DirectError("Identité du drone introuvable dans le log. Vérifiez l’adresse ou utilisez la GCS.")
