"""Acts as Macus's part in the VM test of the access to Incus: reads the status of the
program, or signs an access list for the present start and hands it over.

    incus_access.py status
    incus_access.py list OPENSSL KEY '{"revision": 1, ...}'

Prints the JSON body of the answer, `closed` if there was none, or the name of the error if
the kernel does not let this user connect.
"""

import base64
import json
import socket
import subprocess
import sys
import tempfile
import time

SOCKET = "/run/exos-incus-access/control.sock"
FORMAT = "exos-incus-access/1"


def encode(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def ask(method, path, body=b""):
    client = socket.socket(socket.AF_UNIX)
    client.settimeout(30)
    try:
        client.connect(SOCKET)
    except OSError as error:
        return type(error).__name__
    answer = b""
    try:
        client.sendall(
            f"{method} {path} HTTP/1.1\r\nhost: exos\r\ncontent-length: {len(body)}\r\n\r\n".encode() + body
        )
        while part := client.recv(65536):
            answer += part
    except (BrokenPipeError, ConnectionResetError):
        pass
    return answer.split(b"\r\n\r\n", 1)[1].decode() if answer else "closed"


def signed(openssl, key, changes):
    claims = {
        "format": FORMAT, "issuer": "macus", "target": "exos-test",
        "issued_at": time.time_ns() // 1_000_000, "start": json.loads(ask("GET", "/status"))["start"],
        "revision": 1, "generation": 1, "projects": [], "revoked": [],
    } | changes
    payload = json.dumps(claims, sort_keys=True, separators=(",", ":")).encode()
    with tempfile.NamedTemporaryFile() as message:
        message.write(FORMAT.encode() + b"\x00" + payload)
        message.flush()
        signature = subprocess.check_output(
            [openssl, "pkeyutl", "-sign", "-rawin", "-inkey", key, "-in", message.name]
        )
    return f"v1.{encode(payload)}.{encode(signature)}".encode()


command, *rest = sys.argv[1:]
if command == "status":
    print(ask("GET", "/status"))
else:
    openssl, key, changes = rest
    print(ask("PUT", "/list", signed(openssl, key, json.loads(changes))))
