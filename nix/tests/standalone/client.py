"""Run an unmodified OpenCode CLI with a deterministic loopback model.

The model consumes actual tool messages, including the selected contract,
revision and plan digest. Emit only verified, allowlisted evidence.
"""

import base64
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import threading


HEAD = "72b1930baaa387ef03df18c020991b9ae2247b08"
TOOLS = ["standalone_execute", "standalone_search"]
WRITES = {"package.install", "git.clone", "process.echo"}


def check(condition):
    if not condition:
        raise ValueError("unexpected acceptance result")


def workflow(previous_generation=None):
    def invoke(op, arguments):
        result = yield "search", {"query": op}
        (contract,) = result["results"]
        check(contract["operation_id"] == op and contract["input_schema"] and contract["usage"])
        version = contract["contract_version"]
        check(version == ("2" if op in {"process.echo", "system.sample"} else "1"))
        print(f"agent search {op} v{version}", flush=True)
        if op in {"git.clone", "process.echo"}:
            field = "source" if op == "git.clone" else "sha256"
            pin = result["bindings"][field]
            check(re.fullmatch("[a-f0-9]{64}", pin))
            arguments[field] = pin
        step = {"operation": op, "version": version, "input": arguments}
        if op in WRITES:
            check(contract["approval"] == "required")
            denied = yield "execute", step
            check(denied["stage"] == "denied" and denied["error"]["code"] == "approval_required")
            print(f"agent execute {op} denied approval_required", flush=True)
            if previous_generation is not None:
                return
        receipt = yield "execute", step
        check(receipt["stage"] == "succeeded")
        correlation = receipt["execution_id"]
        check(
            re.fullmatch(
                r"[a-f0-9]{8}-[a-f0-9]{4}-7[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}", correlation
            )
        )
        print(f"agent execute {op} succeeded {correlation}", flush=True)
        return receipt["result"]

    if previous_generation is not None:
        git = yield from invoke("git.version", {"profile": "dev"})
        check(git["version"] == "2.54.0" and git["generation"] == previous_generation)
        print(f"agent reboot verified Git 2.54.0 generation {previous_generation}", flush=True)
    else:
        git = yield from invoke("package.search", {"profile": "dev", "query": "git"})
        check(git["names"] == ["git"] and re.fullmatch("[0-9a-f]{40}", git["revision"]))
        selection = {"profile": "dev", "name": "git", "revision": git["revision"]}
        plan = yield from invoke("package.plan", selection)
        check(plan["approval_required"] is True and plan["revision"] == git["revision"])
        install = yield from invoke(
            "package.install", {**selection, "plan_sha256": plan["plan_sha256"]}
        )
        check(install["name"] == "git" and install["version"] == "2.54.0")
        generation = install["generation"]
        check(generation != plan["base_generation"] and re.fullmatch("[0-9a-f]{64}", generation))
        print(f"agent Git 2.54.0 generation {generation}", flush=True)
        clone = yield from invoke(
            "git.clone",
            {
                "profile": "dev",
                "workspace": "project",
                "destination": "demo",
            },
        )
        check(clone["revision"] == HEAD and clone["destination"] == "demo")
    for path, expected in [("README.md", "ExOS offline fixture"), (".git/HEAD", HEAD)]:
        result = yield from invoke(
            "workspace.read", {"workspace": "project", "path": "demo/" + path}
        )
        check(
            base64.b64decode(result["content_base64"], validate=True) == (expected + "\n").encode()
        )
    print(f"agent verified README and revision {HEAD}", flush=True)
    sample = yield from invoke("system.sample", {})
    check(
        sample["service_state"] == "running"
        and all(sample[k] > 0 for k in ["memory_total_bytes", "uptime_ms", "beam_process_count"])
    )
    print("agent verified Linux, BEAM and service", flush=True)
    process = yield from invoke(
        "process.echo",
        {
            "workspace": "project",
            "directory": "demo",
            "first": "two words",
            "second": "*.txt",
        },
    )
    if previous_generation is None:
        check(
            process["reason"] == "exited"
            and process["exit_status"] == 0
            and base64.b64decode(process["stdout_base64"], validate=True) == b"two words *.txt\n"
        )
        print("agent verified literal operands and exit 0", flush=True)
    withdrawn = yield "search", {"query": "git.clone"}
    check(withdrawn["results"] == [] and "bindings" not in withdrawn)
    print("agent search git.clone hidden after withdrawal", flush=True)


class Model(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        try:
            size = int(self.headers["content-length"])
            check(self.path == "/v1/chat/completions" and 0 < size <= 1_048_576)
            data = json.loads(self.rfile.read(size))
            delta, finish = self.server.next_turn(data)
            chunk = {
                "id": "chatcmpl-local",
                "object": "chat.completion.chunk",
                "created": 0,
                "model": "scripted",
            }
            stream = ""
            for content, reason in [({"role": "assistant", **delta}, None), ({}, finish)]:
                choice = {"index": 0, "delta": content, "finish_reason": reason}
                stream += "data: " + json.dumps({**chunk, "choices": [choice]}) + "\n\n"
            body = (stream + "data: [DONE]\n\n").encode()
        except Exception as exc:
            self.server.failed = True
            print(
                f"model check failed at turn {self.server.turn}: {type(exc).__name__}", flush=True
            )
            self.send_error(400)
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


class Session(HTTPServer):
    def __init__(self, previous_generation):
        super().__init__(("127.0.0.1", 0), Model)
        self.workflow = workflow(previous_generation)
        self.reboot = previous_generation is not None
        self.turn = 0
        self.failed = self.complete = False
        self.calls = []

    def next_turn(self, data):
        # The CLI separately asks for a conversation title without tools.
        if "tools" not in data:
            return {"content": "VM acceptance"}, "stop"
        check(all(t["type"] == "function" for t in data["tools"]))
        check(sorted(t["function"]["name"] for t in data["tools"]) == TOOLS)
        messages = [m for m in data["messages"] if m["role"] == "tool"]
        check(len(messages) == self.turn and not self.complete)
        result = None
        if self.turn:
            check(messages[-1]["tool_call_id"] == f"call_{self.turn}")
            result = json.loads(messages[-1]["content"])
        else:
            print("agent tools search execute", flush=True)
        try:
            name, args = self.workflow.send(result)
        except StopIteration:
            self.complete = True
            return {"content": "VERIFIED"}, "stop"
        self.turn += 1
        self.calls.append("standalone_" + name)
        call = {
            "index": 0,
            "id": f"call_{self.turn}",
            "type": "function",
            "function": {"name": self.calls[-1], "arguments": json.dumps(args)},
        }
        return {"tool_calls": [call]}, "tool_calls"


def run(home, channel, model):
    config = {
        "permission": {"*": "deny", "standalone_search": "allow", "standalone_execute": "allow"},
        "mcp": {
            "standalone": {
                "type": "local",
                "timeout": 60000,
                "command": [
                    sys.executable,
                    str(Path(__file__).with_name("gateway.py")),
                    str(channel),
                ],
            }
        },
        "provider": {
            "local": {
                "npm": "@ai-sdk/openai-compatible",
                "name": "Local",
                "options": {
                    "baseURL": f"http://127.0.0.1:{model.server_port}/v1",
                    "apiKey": "offline",
                },
                "models": {"scripted": {"name": "scripted", "tool_call": True}},
            }
        },
    }
    (home / "opencode.json").write_text(json.dumps(config))
    env = {
        "HOME": str(home),
        "PATH": os.environ["PATH"],
        "TMPDIR": str(home),
        "OPENCODE_DISABLE_MODELS_FETCH": "true",
        "OPENCODE_DISABLE_AUTOUPDATE": "true",
        "OPENCODE_DISABLE_DEFAULT_PLUGINS": "true",
        "OPENCODE_DISABLE_LSP_DOWNLOAD": "true",
    }
    version = subprocess.check_output(["opencode", "--version"], cwd=home, env=env).decode().strip()
    check(version == "1.19.3")
    print(f"agent OpenCode {version} standalone gateway 1", flush=True)
    threading.Thread(target=model.serve_forever, daemon=True).start()
    result = subprocess.run(
        [
            "opencode",
            "run",
            "--model",
            "local/scripted",
            "--format",
            "json",
            "Verify Git, the checkout, service health and denial of unapproved echo after reboot."
            if model.reboot
            else "Install and verify Git, clone the approved bundle, inspect Linux and BEAM and check echo.",
        ],
        cwd=home,
        env=env,
        capture_output=True,
        timeout=150,
    )
    check(result.returncode == 0 and model.complete and not model.failed)
    events = [json.loads(line) for line in result.stdout.splitlines()]
    calls = [e["part"] for e in events if e["type"] == "tool_use"]
    expected = 11 if model.reboot else 20
    check([c["tool"] for c in calls] == model.calls and len(calls) == expected)
    check(any(e["type"] == "text" and e["part"]["text"] == "VERIFIED" for e in events))
    print(f"agent complete {expected} calls", flush=True)


if __name__ == "__main__":
    exchange = Path(sys.argv[1]).resolve()
    generation = sys.argv[2] if len(sys.argv) == 3 else None
    with tempfile.TemporaryDirectory() as tmp, Session(generation) as session:
        run(Path(tmp), exchange, session)
