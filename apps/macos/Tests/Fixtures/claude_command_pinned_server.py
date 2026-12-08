#!/usr/bin/env python3
"""Loopback-only synthetic Anthropic peer; never executes model commands.

The pinned CLI receives only Fusion MCP tools. Swift owns the native command
host, authorization, execution, and exact receipt-byte comparisons.
"""
import hashlib
import http.server
import json
from pathlib import Path
import sys
import time

ROOT = Path(sys.argv[1])
MODE = sys.argv[2]
assert MODE in ("commands", "decline")
TOOLS = ["listDirectory", "readFile", "readFileRange", "searchFiles",
         "createFile", "replaceFile", "editFile", "createDirectory", "movePath", "runCommand"]
MARKER = "native-command-café-🌱\n"
STEPS = [
    ("runCommand", {"path": ".", "command": "printf 'native-command-café-🌱\\n' > marker.txt; cat marker.txt", "timeoutSeconds": 5}),
    ("readFile", {"path": "marker.txt"}),
    ("runCommand", {"path": ".", "command": "printf nonzero-output; exit 7"}),
    ("runCommand", {"path": ".", "command": "printf timeout-output; sleep 30", "timeoutSeconds": 1}),
    ("runCommand", {"path": ".", "command": "i=0; while [ $i -lt 2000 ]; do printf 0123456789; i=$((i + 1)); done; exit 7", "timeoutSeconds": 5}),
    ("runCommand", {"path": ".", "command": "while :; do printf 'abcdefghijklmnopqrstuvwxyz0123456789'; done", "timeoutSeconds": 5}),
]
if MODE == "decline":
    STEPS = [("runCommand", {"path": ".", "command": "printf forbidden > forbidden.txt"})]
requests = []


def start(number):
    return ("message_start", {"type": "message_start", "message": {
        "id": f"msg_command_{number}", "type": "message", "role": "assistant", "content": [],
        "model": "claude-sonnet-4-6", "stop_reason": None, "stop_sequence": None,
        "usage": {"input_tokens": 1, "output_tokens": 0}, "context_management": None,
        "container": None, "stop_details": None, "diagnostics": {}}})


def finish(reason):
    return [("message_delta", {"type": "message_delta", "context_management": None,
             "delta": {"stop_reason": reason, "stop_sequence": None, "diagnostics": {}, "stop_details": None},
             "usage": {"output_tokens": 6}}), ("message_stop", {"type": "message_stop"})]


def tool_events(number):
    name, arguments = STEPS[number - 1]
    return [start(number),
            ("content_block_start", {"type": "content_block_start", "index": 0,
             "content_block": {"type": "tool_use", "id": f"toolu_command_{number}",
                               "name": "mcp__fusion__" + name, "input": {}, "caller": {"type": "direct"}}}),
            ("content_block_delta", {"type": "content_block_delta", "index": 0,
             "delta": {"type": "input_json_delta", "partial_json": json.dumps(arguments, separators=(",", ":"))}}),
            ("content_block_stop", {"type": "content_block_stop", "index": 0})] + finish("tool_use")


def text_events(number, text):
    return [start(number),
            ("content_block_start", {"type": "content_block_start", "index": 0,
             "content_block": {"type": "text", "text": ""}}),
            ("content_block_delta", {"type": "content_block_delta", "index": 0,
             "delta": {"type": "text_delta", "text": text}}),
            ("content_block_stop", {"type": "content_block_stop", "index": 0})] + finish("end_turn")


def results(body):
    return [block for message in body.get("messages", []) if isinstance(message.get("content"), list)
            for block in message["content"] if isinstance(block, dict) and block.get("type") == "tool_result"]


def validate_result(result, number):
    content = result["content"]
    error = bool(result.get("is_error", False))
    if error:
        # The unchanged pinned CLI flattens native MCP failure text into the
        # Anthropic string form. Preserve its exact bytes, never parse a new call.
        assert isinstance(content, str)
        blocks = [{"type": "text", "text": content}]
    else:
        assert isinstance(content, list) and all(block.get("type") == "text" and isinstance(block.get("text"), str) for block in content)
        blocks = content
    assert "isError" not in result  # Anthropic HTTP field, distinct from MCP isError.
    if MODE == "decline":
        assert error and len(blocks) == 1 and blocks[0]["text"] == "The command was declined. No command was launched."
        return
    if number == 2:
        assert not error and len(blocks) == 2 and blocks[1]["text"] == MARKER
        assert json.loads(blocks[0]["text"]) == {"path": "marker.txt", "byteCount": len(MARKER.encode()),
                                                "sha256": hashlib.sha256(MARKER.encode()).hexdigest()}
        return
    assert len(blocks) == 1
    receipt = json.loads(blocks[0]["text"])
    assert receipt["launched"] is True and receipt["cleanupIncomplete"] is False and receipt["workspaceChanged"] is False
    if number == 1:
        assert not error and receipt["status"] == "completed" and receipt["exitCode"] == 0 and receipt["output"] == MARKER
    elif number == 3:
        assert error and receipt["status"] == "completed" and receipt["exitCode"] == 7 and receipt["output"] == "nonzero-output"
    elif number == 4:
        assert error and receipt["status"] == "timedOut" and receipt["timedOut"] is True and receipt["output"] == "timeout-output"
    elif number in (5, 6):
        assert error and receipt["representation"] == "fusion.commandFailurePreview"
        assert receipt["version"] == 1 and receipt["nativeSuccess"] is False and "output" not in receipt
        assert len(blocks[0]["text"].encode("utf-16-le")) // 2 <= 9000
        assert isinstance(receipt["sourceReceiptUTF8Bytes"], int) and receipt["sourceReceiptUTF8Bytes"] > 9000
        assert len(receipt["sourceReceiptSHA256"]) == 64 and all(c in "0123456789abcdef" for c in receipt["sourceReceiptSHA256"])
        assert isinstance(receipt["notice"], str) and "omitted" in receipt["notice"].lower() and "latest" in receipt["notice"].lower()
        expected = "0123456789" * 2000 if number == 5 else ("abcdefghijklmnopqrstuvwxyz0123456789" * 1821)[:65536]
        if number == 5:
            assert receipt["status"] == "completed" and receipt["exitCode"] == 7 and receipt["truncated"] is False
        else:
            assert receipt["status"] == "outputLimit" and receipt["truncated"] is True
        preview = receipt["outputPreview"]
        assert set(preview) == {"prefix", "suffix", "capturedUTF8Bytes", "includedUTF8Bytes", "omittedUTF8Bytes", "capturedSHA256", "previewTruncated"}
        prefix, suffix = preview["prefix"].encode(), preview["suffix"].encode()
        captured = expected.encode()
        assert captured.startswith(prefix) and captured.endswith(suffix)
        assert preview["capturedUTF8Bytes"] == len(captured)
        assert preview["includedUTF8Bytes"] == len(prefix) + len(suffix) <= len(captured)
        assert preview["omittedUTF8Bytes"] == len(captured) - len(prefix) - len(suffix) > 0
        assert preview["capturedSHA256"] == hashlib.sha256(captured).hexdigest()
        assert preview["previewTruncated"] is True
    else:
        raise AssertionError("unexpected result")


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_args):
        pass

    def do_POST(self):
        size = int(self.headers.get("Content-Length", "0"))
        if not 0 < size <= 16 * 1024 * 1024:
            self.send_error(413)
            return
        raw = self.rfile.read(size)
        try:
            body = json.loads(raw)
            record = {"path": self.path, "file": f"http-{len(requests)}.json"}
            (ROOT / record["file"]).write_bytes(raw)
            requests.append(record)
            (ROOT / "requests.json").write_text(json.dumps(requests, separators=(",", ":")))
            if "count_tokens" in self.path:
                payload = b'{"input_tokens":1}'
                content_type = "application/json"
            else:
                assert sorted(item["name"] for item in body["tools"]) == sorted("mcp__fusion__" + name for name in TOOLS)
                number = sum("count_tokens" not in item["path"] for item in requests)
                prior = results(body)
                if number == len(STEPS) + 2:
                    assert not prior and "Verify original account reuse." in json.dumps(body["messages"])
                    events = text_events(number, "Account reused.")
                else:
                    assert 1 <= number <= len(STEPS) + 1
                    assert [result["tool_use_id"] for result in prior] == [f"toolu_command_{value}" for value in range(1, number)]
                    for index, result in enumerate(prior, 1):
                        validate_result(result, index)
                    events = tool_events(number) if number <= len(STEPS) else text_events(number, "Native commands verified." if MODE == "commands" else "Command declined without execution.")
                payload = "".join(f"event: {kind}\ndata: {json.dumps(value, separators=(',', ':'))}\n\n" for kind, value in events).encode()
                content_type = "text/event-stream"
        except (AssertionError, KeyError, TypeError, ValueError) as error:
            # Only fixture requests are recorded, never credentials or headers.
            (ROOT / "fixture-error.txt").write_text(type(error).__name__ + " at request " + str(len(requests)))
            self.send_error(422, "fixture contract mismatch")
            return
        self.send_response(200)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)


server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
server.timeout = 0.1
(ROOT / "port.pending").write_text(str(server.server_port))
(ROOT / "port.pending").replace(ROOT / "port")
deadline = time.monotonic() + 120
while time.monotonic() < deadline and not (ROOT / "stop-server").exists():
    server.handle_request()
server.server_close()
