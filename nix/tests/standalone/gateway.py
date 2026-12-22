"""Single-session stdio MCP gateway for the isolated NixOS acceptance run.

The operator launches one client on a private pipe for the agent principal.
No TCP listener. Key, routing, scopes and dispatch IDs are never tool arguments.
"""

import base64
import hashlib
import json
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile
import time
import socket


def encode(value):
    return base64.urlsafe_b64encode(value).rstrip(b"=").decode()


def digest(value):
    return hashlib.sha256(value).hexdigest()


def publish(stream, data):
    stream.write(json.dumps(data).encode() + b"\n")
    stream.flush()


def take(stream):
    line = stream.readline(131_073)
    if not line.endswith(b"\n"):
        raise ValueError
    return json.loads(line)


def tool(name, description, **fields):
    return {
        "name": name,
        "description": description,
        "inputSchema": {
            "type": "object",
            "required": list(fields),
            "additionalProperties": False,
            "properties": {key: {"type": value} for key, value in fields.items()},
        },
    }


TOOLS = [
    tool("search", "Find permitted ExOS contracts.", query="string"),
    tool(
        "execute",
        "Submit one discovered ExOS operation.",
        operation="string",
        version="string",
        input="object",
    ),
]
WRITES = {"package.install", "git.clone", "process.echo"}
ALLOWED = WRITES | {"package.search", "package.plan", "workspace.read", "system.sample", "git.version"}


class Gateway:
    def __init__(self, exchange, key):
        self.exchange, self.key = exchange, key
        self.initialized = False

    def post(self, path, scopes, payload):
        body = json.dumps(payload, separators=(",", ":"), sort_keys=True).encode()
        now = time.time_ns() // 1_000_000
        claims = {
            "id": secrets.token_hex(16),
            "gateway": "local",
            "key_id": "external",
            "principal": "agent",
            "target": "vm",
            "audience": "vm",
            "method": "POST",
            "host": "fixture.internal",
            "path": path,
            "api_version": "1",
            "issued_at": now,
            "deadline": now + 30_000,
            "scopes": sorted(scopes),
            "headers_sha256": digest(b"content-type:application/json\n"),
            "body": {"length": len(body), "sha256": digest(body)},
        }
        data = json.dumps(claims, sort_keys=True, separators=(",", ":")).encode()
        with tempfile.NamedTemporaryFile() as message:
            message.write(b"exos-assertion/1\x00" + data)
            message.flush()
            signature = subprocess.check_output(
                [
                    "openssl",
                    "pkeyutl",
                    "-sign",
                    "-rawin",
                    "-inkey",
                    self.key,
                    "-in",
                    message.name,
                ]
            )
        publish(
            self.exchange,
            {
                "path": path,
                "body": body.decode(),
                "assertion": f"v1.{encode(data)}.{encode(signature)}",
            },
        )
        response = take(self.exchange)
        return response["status"], response["body"]

    def call(self, name, args):
        search = name == "search"
        if search and set(args) == {"query"}:
            op = args["query"]
        elif (
            name == "execute"
            and set(args) == {"operation", "version", "input"}
            and isinstance(args["version"], str)
            and isinstance(args["input"], dict)
        ):
            op = args["operation"]
        else:
            raise ValueError
        if op not in ALLOWED:
            raise ValueError
        scopes = ["host.inspect" if op == "system.sample" else op]
        ticket = take(self.exchange)
        if search:
            status, body = self.post("/catalog/search", scopes, {**args, "nonce": secrets.token_urlsafe(16)})
            # Supply only the operator's public resource pin, and only after
            # ExOS has disclosed that exact contract to this principal.
            if status == 200 and op in {"git.clone", "process.echo"}:
                if [r["operation_id"] for r in body["results"]] == [op]:
                    field = "source" if op == "git.clone" else "sha256"
                    body["bindings"] = {field: ticket["pins"][field]}
            return status, body
        scopes += ["executions.read", "executions.submit"]
        if op in WRITES:
            scopes.append("executions.mutate")
        step = {
            "step_id": "one",
            "operation_id": op,
            "contract_version": args["version"],
            "input": args["input"],
        }
        payload = {
            "dispatch_id": ticket["dispatch_id"],
            "nonce": secrets.token_urlsafe(16),
            "steps": [step],
        }
        status, body = self.post("/executions", scopes, payload)
        if op in WRITES and status == 202 and body["stage"] == "succeeded":
            # Exercise lost-response recovery under a fresh signature.
            if take(self.exchange)["dispatch_id"] != payload["dispatch_id"]:
                raise ValueError
            code, retry = self.post("/executions", scopes, payload)
            if code != 202 or retry != {k: v for k, v in body.items() if k != "result"}:
                raise ValueError
        return status, body

    def handle(self, method, params):
        if method == "initialize":
            protocol = params["protocolVersion"]
            if protocol not in {"2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25"}:
                protocol = "2025-11-25"
            return {
                "protocolVersion": protocol,
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "standalone", "version": "1"},
            }
        if method == "notifications/initialized":
            self.initialized = True
            return
        if method == "ping":
            return {}
        if self.initialized and method == "tools/list" and not params.get("cursor"):
            return {"tools": TOOLS}
        if self.initialized and method == "tools/call":
            status, result = self.call(params["name"], params["arguments"])
            return {
                "content": [{"type": "text", "text": json.dumps(result)}],
                "isError": status >= 400,
            }
        raise LookupError

    def serve(self):
        for line in sys.stdin:
            message = json.loads(line)
            reply = {"jsonrpc": "2.0", "id": message.get("id")}
            try:
                reply["result"] = self.handle(message["method"], message.get("params", {}))
            except (ValueError, TypeError, KeyError):
                reply["error"] = {"code": -32602, "message": "Invalid tool request"}
            except LookupError:
                reply["error"] = {"code": -32601, "message": "Method not found"}
            if "id" in message:
                print(json.dumps(reply), flush=True)


if __name__ == "__main__":
    # The driver retains one disposable identity across both gateway sessions.
    key = Path(sys.argv[1]).with_suffix(".pem")
    der = subprocess.check_output(["openssl", "pkey", "-in", key, "-pubout", "-outform", "DER"])
    with socket.socket(socket.AF_UNIX) as sock:
        sock.settimeout(60)
        sock.connect(sys.argv[1])
        Path(sys.argv[1] + ".connected").touch()
        with sock.makefile("rwb") as stream:
            if take(stream) != {"ready": True}:
                raise ValueError
            publish(stream, {"public_key": encode(der[-1952:])})
            Gateway(stream, key).serve()
