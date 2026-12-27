"""Asks a provider one question, as whichever user runs this.

With a body it sends a POST, and the digest of an admitted plan if there is one.
Prints the JSON body of the answer, or the name of the error if the kernel does not
let this user connect.
"""

import socket
import sys
import time

path, route, *rest = sys.argv[1:]
body = rest[0].encode() if rest else b""
digest = f"exos-plan-digest: {rest[1]}\r\n" if rest[1:] else ""
client = socket.socket(socket.AF_UNIX)
client.settimeout(10)
try:
    client.connect(path)
except OSError as error:
    print(type(error).__name__)
    sys.exit()

deadline = int(time.time() * 1000) + 10_000
client.sendall(
    f"{'POST' if rest else 'GET'} {route} HTTP/1.1\r\nhost: provider\r\nconnection: close\r\n"
    f"exos-protocol: exos-provider/1\r\nexos-request-id: vm-test\r\n"
    f"exos-deadline: {deadline}\r\n{digest}"
    f"content-type: application/json\r\ncontent-length: {len(body)}\r\n\r\n".encode() + body
)
answer = b""
while part := client.recv(65536):
    answer += part
print(answer.split(b"\r\n\r\n", 1)[1].decode())
