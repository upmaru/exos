"""Replays Macus's signed uploads to a verifying receiver and counts effects.

    uploads.py OPENSSL REQUESTS WORKDIR RECEIVER [ROUTER]

The receiver listens on the Unix socket RECEIVER. Requests go to the Unix
socket ROUTER, which must proxy to it, or straight to the receiver without one.

The receiver stages each body, verifies it against the signed assertion and
commits only on a match, as `gateway-assertions` requires of a provider. A
commit is one file, so effects are counted and never inferred from a status.

A streamed body ends with a record of its length, digest and signature. The
records are the ones Macus wrote. Only the invalid cases change them.
"""

import base64
import hashlib
import json
from pathlib import Path
import queue
import socket
import subprocess
import sys
import threading

INLINE_LIMIT = 4 * 1024 * 1024
MAGIC = b"exos-body-end/1\x00"
SIGNATURE_BYTES = 3309
# The size the contract states, checked against the fields below.
RECORD_BYTES = 3365
LAST_CHUNK = b"0\r\n\r\n"
# SubjectPublicKeyInfo header of a raw ML-DSA-65 public key.
SPKI = bytes.fromhex("308207b2300b0609608648016503040312038207a100")
TIMEOUT = 20
# A sender's own copy of the key that core hands to the provider.
SPOOFED = b"exos-gateway-key: none\r\n"
COMMITTED = "committed"
INCOMPLETE = "incomplete"


def decode(text):
    return base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))


def body(length):
    """The body capture.exs gave to Macus."""
    blocks = (hashlib.sha256(str(n).encode()).digest() for n in range(length // 32 + 1))
    return b"".join(blocks)[:length]


def fields(text):
    pairs = (line.split(":", 1) for line in text.split("\r\n") if line)
    return {name.strip().lower(): value.strip() for name, value in pairs}


class Refused(Exception):
    """The body does not match its signature. Nothing is committed."""


class Incomplete(Exception):
    """The connection ended before the body did. Nothing is committed."""


class Receiver:
    def __init__(self, openssl, public_key, workdir, path):
        self.openssl = openssl
        self.workdir = workdir
        self.key = workdir / "key.der"
        self.key.write_bytes(SPKI + public_key)
        self.staging = workdir / "staging"
        self.committed = workdir / "committed"
        self.staging.mkdir()
        self.committed.mkdir()
        # What the router must add to each request, if there is one.
        self.expected_key = None
        self.lose_reply = False
        self.staged = threading.Event()
        self.deliveries = queue.Queue()
        self.count = 0
        self.listener = socket.socket(socket.AF_UNIX)
        self.listener.bind(str(path))
        Path(path).chmod(0o666)
        self.listener.listen(16)
        threading.Thread(target=self.accept, daemon=True).start()

    def accept(self):
        while True:
            connection, _ = self.listener.accept()
            threading.Thread(target=self.serve, args=(connection,), daemon=True).start()

    def serve(self, connection):
        # Connections stay open between requests, as a provider's would, so a
        # proxy that resends on a reused connection is seen.
        connection.settimeout(TIMEOUT)
        with connection, connection.makefile("rb") as stream:
            try:
                while self.request(connection, stream):
                    pass
            except OSError:
                pass

    def request(self, connection, stream):
        line = stream.readline(65536)
        if not line:
            return False
        method, path, _ = line.decode().split(" ")
        lines = []
        while (line := stream.readline(65536)) not in (b"\r\n", b""):
            lines.append(line.decode())
        headers = fields("".join(lines))
        self.count += 1
        staged = self.staging / str(self.count)
        seen = {}
        try:
            self.receive(method, path, headers, stream, staged)
            staged.rename(self.committed / staged.name)
            seen["result"] = COMMITTED
        except Refused as reason:
            seen["result"] = f"refused: {reason}"
        except (Incomplete, OSError):
            seen["result"] = INCOMPLETE
        finally:
            staged.unlink(missing_ok=True)
        lost = self.lose_reply
        self.deliveries.put(seen)
        if lost or seen["result"] == INCOMPLETE:
            return False
        status = "200 OK" if seen["result"] == COMMITTED else "403 Forbidden"
        connection.sendall(f"HTTP/1.1 {status}\r\ncontent-length: 0\r\n\r\n".encode())
        return True

    def receive(self, method, path, headers, stream, staged):
        if self.expected_key and headers.get("exos-gateway-key") != self.expected_key:
            raise Refused("gateway key")
        claims = self.assertion(headers.get("exos-assertion", ""))
        host = headers.get("host")
        if (claims["method"], claims["path"], claims["host"]) != (method, path, host):
            raise Refused("another request")
        streamed = claims["body"] == {"streamed": True}
        chunked = headers.get("transfer-encoding") == "chunked"
        if streamed != chunked:
            raise Refused("framing")
        parts = self.chunks(stream) if chunked else self.sized(stream, headers)
        if not streamed:
            length, digest = self.stage(parts, staged, 0)[:2]
            if claims["body"] != {"length": length, "sha256": digest}:
                raise Refused("inline body")
            return
        length, digest, tail = self.stage(parts, staged, RECORD_BYTES)
        signature = self.end(tail, length, digest)
        message = f"exos-body/1\0{claims['id']}\0{length}\0{digest}".encode()
        if not self.verify(message, signature):
            raise Refused("body signature")

    def end(self, tail, length, digest):
        """The signature, once the length and digest match what was received."""
        if len(tail) != RECORD_BYTES or not tail.startswith(MAGIC):
            raise Refused("no end record")
        at = len(MAGIC)
        claimed = int.from_bytes(tail[at : at + 8], "big"), tail[at + 8 : at + 40].hex()
        if claimed != (length, digest):
            raise Refused("length or digest")
        return tail[at + 40 :]

    def stage(self, parts, staged, hold):
        """Writes the body as it arrives, keeping back the last `hold` bytes."""
        digest = hashlib.sha256()
        length = 0
        tail = b""
        with staged.open("wb") as file:
            for part in parts:
                tail += part
                ready = tail[: max(len(tail) - hold, 0)]
                tail = tail[len(ready) :]
                file.write(ready)
                digest.update(ready)
                length += len(ready)
                if length >= INLINE_LIMIT // 4:
                    self.staged.set()
        return length, digest.hexdigest(), tail

    def sized(self, stream, headers):
        left = int(headers["content-length"])
        while left:
            part = stream.read1(min(left, 65536))
            if not part:
                raise Incomplete
            left -= len(part)
            yield part

    def chunks(self, stream):
        while True:
            line = stream.readline(65536)
            if not line.endswith(b"\r\n"):
                raise Incomplete
            size = int(line, 16)
            if size == 0:
                break
            part = stream.read(size + 2)
            if len(part) != size + 2:
                raise Incomplete
            yield part[:-2]
        if stream.readline(65536) != b"\r\n":
            raise Incomplete

    def assertion(self, value):
        try:
            version, payload, signature = value.split(".")
            payload = decode(payload)
            signed = b"exos-assertion/1\0" + payload
            if version == "v1" and self.verify(signed, decode(signature)):
                return json.loads(payload)
        except ValueError:
            pass
        raise Refused("assertion")

    def verify(self, message, signature):
        if len(signature) != SIGNATURE_BYTES:
            return False
        name = threading.get_ident()
        files = [self.workdir / f"{name}.message", self.workdir / f"{name}.signature"]
        for file, data in zip(files, (message, signature)):
            file.write_bytes(data)
        command = [self.openssl, "pkeyutl", "-verify", "-rawin", "-pubin", "-keyform", "DER"]
        command += ["-inkey", self.key, "-in", files[0], "-sigfile", files[1]]
        return subprocess.run(command, capture_output=True).returncode == 0


class Upload:
    """One request Macus wrote, rebuilt from its head, its body and its end record."""

    def __init__(self, request, chunk):
        self.head = request["head"].encode() + b"\r\n\r\n"
        self.body = body(request["body_length"])
        self.chunk = chunk
        self.record = decode(request["end_record"]) if request["end_record"] else None
        self.wire = self.streamed() if self.record else self.head + self.body
        digest = hashlib.sha256(self.wire).hexdigest()
        if (len(self.wire), digest) != (request["wire_length"], request["wire_sha256"]):
            raise SystemExit(f"{request['name']}: these are not the bytes Macus sent")

    def framed(self, data):
        parts = (data[at : at + self.chunk] for at in range(0, len(data), self.chunk))
        return b"".join(b"%X\r\n%s\r\n" % (len(part), part) for part in parts)

    def streamed(self, data=None, record=None):
        """The request as Macus framed it, or with another body or end record."""
        data = self.body if data is None else data
        record = self.record if record is None else record
        return self.head + self.framed(data) + self.framed(record) + LAST_CHUNK


def cases(uploads):
    """Yields (kind, name, wire, where to stop, reply lost, result).

    The result is the receiver's when the request arrives as it was sent.
    """
    empty, limit = uploads["empty"], uploads["inline-limit"]
    over, again = uploads["over-limit"], uploads["over-limit-again"]
    streams = [
        ("4 MiB + 1", over),
        ("unknown length", uploads["unknown-length"]),
        ("unknown length, empty", uploads["unknown-empty"]),
    ]
    changed = b"\x00" + over.body[1:]
    if changed == over.body:
        raise SystemExit("the changed body is not changed")
    at = len(MAGIC)
    short_length = (len(over.body) - 1).to_bytes(8, "big")
    half = len(limit.head) + INLINE_LIMIT // 2

    yield "inline", "empty", empty.wire, None, False, COMMITTED
    yield "inline", "4 MiB", limit.wire, None, False, COMMITTED
    yield "inline", "changed byte", (
        limit.head + b"\x00" + limit.body[1:]
    ), None, False, "refused: inline body"
    yield "inline", "interrupted", limit.wire, half, False, INCOMPLETE
    yield "inline", "lost reply", limit.wire, None, True, COMMITTED

    for name, upload in streams:
        yield "streamed", name, upload.wire, None, False, COMMITTED
    yield "streamed", "no record", over.streamed(
        record=b""
    ), None, False, "refused: no end record"
    yield "streamed", "record cut short", over.streamed(
        record=over.record[:-1]
    ), None, False, "refused: no end record"
    yield "streamed", "changed byte", over.streamed(
        changed
    ), None, False, "refused: length or digest"
    yield "streamed", "wrong length", over.streamed(
        record=MAGIC + short_length + over.record[at + 8 :]
    ), None, False, "refused: length or digest"
    # The same body, so only the signature differs.
    yield "streamed", "another record", over.streamed(
        record=again.record
    ), None, False, "refused: body signature"
    yield "streamed", "bytes after it", over.streamed(
        record=over.record + b"\x00"
    ), None, False, "refused: no end record"
    yield "streamed", "interrupted", over.wire, half, False, INCOMPLETE
    # The whole record arrived, but not the end of the request.
    unended = len(over.wire) - len(LAST_CHUNK)
    yield "streamed", "no last chunk", over.wire, unended, False, INCOMPLETE
    yield "streamed", "lost reply", over.wire, None, True, COMMITTED


def send(path, wire, stop, receiver):
    """Sends one request once. Returns the status, or None without an answer."""
    with socket.socket(socket.AF_UNIX) as connection:
        connection.settimeout(TIMEOUT)
        connection.connect(path)
        try:
            connection.sendall(wire[:stop])
            if stop is not None:
                # The body is being staged before the rest is known to be lost,
                # so the bytes were neither held back nor committed early.
                if not receiver.staged.wait(TIMEOUT):
                    raise SystemExit("the first part never reached the receiver")
                return None
        except (BrokenPipeError, ConnectionResetError):
            pass  # Refused early. The answer may still be there.
        try:
            answer = connection.recv(65536)
        except ConnectionResetError:
            return None
        return int(answer.split(b" ", 2)[1]) if answer else None


def expect(routed, case):
    """The receiver's result and the sender's status."""
    _, _, _, stop, lose_reply, result = case
    if stop:
        return result, None
    if lose_reply:
        return result, 502 if routed else None
    return result, 200 if result == COMMITTED else 403


def run(receiver, path, routed, case):
    kind, name, wire, stop, lose_reply, _ = case
    receiver.lose_reply = lose_reply
    receiver.staged.clear()
    if routed:
        at = wire.index(b"\r\n") + 2
        wire = wire[:at] + SPOOFED + wire[at:]
        stop = stop and stop + len(SPOOFED)
    before = len(list(receiver.committed.iterdir()))
    status = send(path, wire, stop, receiver)
    deliveries = []
    try:
        deliveries.append(receiver.deliveries.get(timeout=TIMEOUT))
        # Long enough for a proxy that would send the request again.
        while True:
            deliveries.append(receiver.deliveries.get(timeout=1))
    except queue.Empty:
        pass
    effects = len(list(receiver.committed.iterdir())) - before
    leftovers = len(list(receiver.staging.iterdir()))

    result, answer = expect(routed, case)
    seen = deliveries[0] if deliveries else {"result": "not delivered"}
    problems = []
    if len(deliveries) != 1:
        problems.append(f"delivered {len(deliveries)} times")
    if seen["result"] != result:
        problems.append(f"expected the receiver to say {result!r}")
    if status != answer:
        problems.append(f"expected status {answer}")
    if effects != (result == COMMITTED):
        problems.append(f"expected {int(result == COMMITTED)} effects")
    if leftovers:
        problems.append("staged bytes were kept")
    print(
        f"{kind:8} {name:22} status={status} deliveries={len(deliveries)} "
        f"effects={effects} receiver={seen['result']!r}"
        + "".join(f" PROBLEM: {problem}" for problem in problems),
        flush=True,
    )
    return not problems


def main(openssl, requests, workdir, receiver_path, router_path=None):
    fixture = json.loads(Path(requests).read_text())
    uploads = {r["name"]: Upload(r, fixture["chunk"]) for r in fixture["requests"]}
    workdir = Path(workdir)
    workdir.mkdir()
    key = decode(fixture["public_key"])
    receiver = Receiver(openssl, key, workdir, receiver_path)
    if router_path:
        receiver.expected_key = fixture["public_key"]
    path = router_path or receiver_path
    print(f"Macus {fixture['macus_commit']}, {'routed' if router_path else 'direct'}")
    results = [run(receiver, path, router_path is not None, case) for case in cases(uploads)]
    if not all(results):
        raise SystemExit(f"{results.count(False)} of {len(results)} cases failed")
    print(f"{len(results)} cases passed")


if __name__ == "__main__":
    main(*sys.argv[1:])
