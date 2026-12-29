"""Test gateway for the systemd-managed release on the reference VM."""

import base64
import hashlib
import http.client
import json
import secrets
import socket
import subprocess
import sys
import tempfile
import time
import uuid


def encode(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def sign(openssl, key, assertion_id, body=b"", changes=None):
    now = time.time_ns() // 1_000_000
    claims = {
        "gateway": "macus", "key_id": "k1", "id": assertion_id, "audience": "exos-test",
        "issued_at": now, "deadline": now + 120000, "principal": "owner",
        "target": "exos-test", "body": {"length": len(body), "sha256": hashlib.sha256(body).hexdigest()},
    }
    if body:
        claims.update(
            api_version="1", host="macus.internal", method="POST", path="/executions",
            scopes=["executions.read", "executions.submit", "host.inspect"],
            headers_sha256=hashlib.sha256(b"content-type:application/json\n").hexdigest(),
        )
    else:
        # The existing docker ps assertion exercises the replay window.
        claims.update(
            host="docker.macus.internal", method="GET", path="/containers/json",
            scopes=["docker.engine"], headers_sha256=hashlib.sha256(b"").hexdigest(),
        )
    claims.update(changes or {})
    payload = json.dumps(claims, sort_keys=True, separators=(",", ":")).encode()
    with tempfile.NamedTemporaryFile() as message:
        message.write(b"exos-assertion/1\x00" + payload)
        message.flush()
        signature = subprocess.check_output(
            [openssl, "pkeyutl", "-sign", "-rawin", "-inkey", key, "-in", message.name]
        )
    return f"v1.{encode(payload)}.{encode(signature)}"


def request(path, method, route, headers, expected, body=None):
    conn = http.client.HTTPConnection("macus.internal")
    try:
        conn.sock = socket.socket(socket.AF_UNIX)
        conn.sock.settimeout(10)
        conn.sock.connect(path)
        conn.request(method, route, body, headers)
        response = conn.getresponse()
        if response.status != expected:
            raise RuntimeError(f"{route} returned HTTP {response.status}")
        return response.headers, response.read()
    finally:
        conn.close()


def inspect(openssl, key, path):
    step = {"step_id": "one", "operation_id": "system.sample", "contract_version": "2", "input": {}}
    submission = {
        "dispatch_id": secrets.token_hex(16), "nonce": secrets.token_urlsafe(16), "steps": [step],
    }
    body = json.dumps(submission).encode()
    headers = {
        "content-type": "application/json",
        "exos-assertion": sign(openssl, key, secrets.token_hex(16), body),
    }
    forwarded = {
        "x-forwarded-method": "POST", "x-forwarded-host": "macus.internal",
        "x-forwarded-uri": "/executions",
    }
    admitted, _ = request(path, "GET", "/admission", {**headers, **forwarded}, 204)
    headers["exos-journal-sequence"] = admitted["exos-journal-sequence"]
    _, data = request(path, "POST", "/executions", headers, 202, body)
    receipt = json.loads(data)
    if receipt["stage"] != "succeeded":
        raise RuntimeError("inspection failed")
    sample = receipt["result"]
    metrics = ["memory_total_bytes", "uptime_ms", "beam_process_count", "beam_uptime_ms"]
    if sample["service_state"] != "running" or not all(sample[k] > 0 for k in metrics):
        raise RuntimeError("unhealthy release")
    return uuid.UUID(receipt["execution_id"])


# The fixed DER bytes before a raw ML-DSA-65 public key.
SPKI = bytes.fromhex("308207b2300b0609608648016503040312038207a100")


def checkpoint(openssl, key, path):
    """Reads a new checkpoint and verifies it with the public key that ExOS wrote."""
    changes = {
        "api_version": "1", "host": "macus.internal", "path": "/journal/checkpoint",
        "scopes": ["journal.read"],
    }
    headers = {"exos-assertion": sign(openssl, key, secrets.token_hex(16), changes=changes)}
    forwarded = {
        "x-forwarded-method": "GET", "x-forwarded-host": "macus.internal",
        "x-forwarded-uri": "/journal/checkpoint",
    }
    admitted, _ = request(path, "GET", "/admission", {**headers, **forwarded}, 204)
    headers["exos-journal-sequence"] = admitted["exos-journal-sequence"]
    _, data = request(path, "GET", "/journal/checkpoint", headers, 200)
    with open("/run/exos-checkpoint-key/public.key", "rb") as file:
        verify(openssl, file.read(), json.loads(data))


def verify(openssl, public, proof):
    if len(public) != 1952:
        raise RuntimeError("not a raw public key")
    signature = proof.pop("signature")
    message = b"exos-journal-checkpoint/1\x00" + json.dumps(
        proof, sort_keys=True, separators=(",", ":")
    ).encode()
    with tempfile.TemporaryDirectory() as directory:
        files = {
            "public": SPKI + public, "message": message,
            "signature": base64.urlsafe_b64decode(signature + "=" * (-len(signature) % 4)),
        }
        for name, content in files.items():
            with open(f"{directory}/{name}", "wb") as file:
                file.write(content)
        subprocess.check_output([
            openssl, "pkeyutl", "-verify", "-rawin", "-pubin", "-keyform", "DER",
            "-inkey", f"{directory}/public", "-in", f"{directory}/message",
            "-sigfile", f"{directory}/signature",
        ])


if __name__ == "__main__":
    openssl, key, action, value = sys.argv[1:]
    if action == "inspect":
        print(inspect(openssl, key, value))
    elif action == "checkpoint":
        checkpoint(openssl, key, value)
    elif action == "sign":
        print("exos-assertion:", sign(openssl, key, value))
    else:
        raise ValueError("unknown test action")
