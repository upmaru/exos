"""Sends one request to the router as a gateway would, and prints the answer as JSON.

    router_client.py OPENSSL KEY SOCKET REQUEST

REQUEST is a JSON object. Everything in it is optional:

    method, host, path, headers, body  the request line, pairs of headers, and the body
    signed                             false sends no assertion
    assertion                          an assertion to send instead of a new one
    claims                             changes to the claims of the new assertion
    claims_size                        another scope fills the claims up to this many bytes
    size                               a body of this many letters
    pause                              "body" waits before it sends the body, "answer"
                                       before it reads the answer, longer than a minute
    read                               "event" stops after the first event,
                                       "websocket" sends a Phoenix heartbeat after 101
"""

import contextlib
import hashlib
import json
import os
import re
import secrets
import socket
import sys
import time

from service_gateway import sign

COVERED = ("content-type", "sec-websocket-protocol", "upgrade")
SCOPES = ["catalog.read", "docker.engine"]
WEBSOCKET = [
    ("connection", "Upgrade"), ("upgrade", "websocket"), ("sec-websocket-version", "13"),
    ("sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ=="),
]


def assertion(openssl, key, request, headers, body):
    covered = sorted((name, value) for name, value in headers if name in COVERED)
    canonical = "".join(f"{name}:{value}\n" for name, value in covered)
    claims = {
        "host": request["host"], "method": request["method"], "path": request["path"],
        "scopes": SCOPES, "headers_sha256": hashlib.sha256(canonical.encode()).hexdigest(),
        "body": {"length": len(body), "sha256": hashlib.sha256(body).hexdigest()},
        **request.get("claims", {}),
    }
    signed = sign(openssl, key, secrets.token_hex(16), changes=claims)
    if size := request.get("claims_size"):
        # 4 characters for 3 bytes. The new scope also needs a comma and two quotes.
        missing = size - len(signed.split(".")[1]) * 3 // 4
        claims["scopes"] = [*claims["scopes"], "z" * (missing - 3)]
        signed = sign(openssl, key, secrets.token_hex(16), changes=claims)
    return signed


def frame(text):
    """A masked text frame, as a client has to send it."""
    data, mask = text.encode(), os.urandom(4)
    return bytes([0x81, 0x80 | len(data)]) + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(data))


def exchange(path, head, body, read, pause):
    with socket.socket(socket.AF_UNIX) as client:
        client.settimeout(20)
        client.connect(path)
        client.sendall(head)
        if pause == "body":
            time.sleep(70)
        # A refusal can come before the body has been read.
        with contextlib.suppress(BrokenPipeError, ConnectionResetError):
            client.sendall(body)
        if pause == "answer":
            time.sleep(70)
        with client.makefile("rb") as stream:
            status = int(stream.readline().split()[1])
            headers = {}
            while (line := stream.readline()) not in (b"\r\n", b""):
                name, _, value = line.decode().partition(":")
                headers[name.lower()] = value.strip()
            if read == "websocket" and status == 101:
                client.sendall(frame('[null,"1","phoenix","heartbeat",{}]'))
                _, size = stream.read(2)
                body = stream.read(size)
            elif read == "event":
                body = next(line for line in stream if line == b"first\n")
            else:
                body = stream.read(int(headers.get("content-length", -1)))
    if headers.get("transfer-encoding") == "chunked" and read != "event":
        body = b"".join(chunks(body))
    return {"status": status, "headers": headers, "body": body.decode()}


def chunks(body):
    while match := re.match(rb"([0-9a-fA-F]+)\r\n", body):
        size, start = int(match[1], 16), match.end()
        yield body[start : start + size]
        body = body[start + size + 2 :]


def main(openssl, key, path, request):
    request = {"method": "GET", "host": "macus.internal", "path": "/catalog", **json.loads(request)}
    body = request.get("body", "a" * request.get("size", 0)).encode()
    headers = [(name, value) for name, value in request.get("headers", [])]
    headers += WEBSOCKET if request.get("read") == "websocket" else [("connection", "close")]
    if body:
        headers.append(("content-length", str(len(body))))
    signed = None
    if request.get("signed", True):
        signed = request.get("assertion") or assertion(openssl, key, request, headers, body)
        headers.append(("exos-assertion", signed))
    lines = [f"{request['method']} {request['path']} HTTP/1.1", f"host: {request['host']}"]
    lines += [f"{name}: {value}" for name, value in headers]
    head = ("\r\n".join(lines) + "\r\n\r\n").encode()
    answer = exchange(path, head, body, request.get("read"), request.get("pause"))
    print(json.dumps({**answer, "assertion": signed}))


if __name__ == "__main__":
    main(*sys.argv[1:])
