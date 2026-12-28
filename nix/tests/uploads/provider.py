"""Sends Macus's recorded uploads through the router, once each, and prints the answers.

    provider.py REQUESTS ROUTER

Nothing stands in for core or the provider here, so each assertion is good for one request
and only while it is fresh. The clock has to be at the time of the recording.
"""

import json
from pathlib import Path
import socket
import sys

from uploads import TIMEOUT, Upload


def send(path, wire):
    with socket.socket(socket.AF_UNIX) as connection:
        connection.settimeout(TIMEOUT)
        connection.connect(path)
        try:
            connection.sendall(wire)
        except (BrokenPipeError, ConnectionResetError):
            pass  # Refused early. The answer is still there.
        with connection.makefile("rb") as stream:
            status = int(stream.readline().split()[1])
            length = 0
            while (line := stream.readline()) not in (b"\r\n", b""):
                name, _, value = line.decode().partition(":")
                if name.lower() == "content-length":
                    length = int(value)
            body = stream.read(length)
    return [status, json.loads(body)["error"]["code"] if body else None]


def main(requests, router):
    fixture = json.loads(Path(requests).read_text())
    uploads = {r["name"]: Upload(r, fixture["chunk"]) for r in fixture["requests"]}
    changed = uploads.pop("over-limit-again")
    answers = {name: send(router, upload.wire) for name, upload in uploads.items()}
    answers["changed byte"] = send(router, changed.streamed(b"\x00" + changed.body[1:]))
    answers["sent again"] = send(router, uploads["over-limit"].wire)
    print(json.dumps(answers))


if __name__ == "__main__":
    main(*sys.argv[1:])
