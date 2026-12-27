"""Asks a provider one question, as whichever user runs this.

Prints the JSON body of the answer, or the name of the error if the kernel does not
let this user connect.
"""

import socket
import sys
import time

path, route = sys.argv[1:]
client = socket.socket(socket.AF_UNIX)
client.settimeout(10)
try:
    client.connect(path)
except OSError as error:
    print(type(error).__name__)
    sys.exit()

deadline = int(time.time() * 1000) + 10_000
client.sendall(
    f"GET {route} HTTP/1.1\r\nhost: provider\r\nconnection: close\r\n"
    f"exos-protocol: exos-provider/1\r\nexos-request-id: vm-test\r\n"
    f"exos-deadline: {deadline}\r\n\r\n".encode()
)
answer = b""
while part := client.recv(65536):
    answer += part
print(answer.split(b"\r\n\r\n", 1)[1].decode())
