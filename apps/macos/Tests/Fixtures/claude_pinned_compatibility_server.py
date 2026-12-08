#!/usr/bin/env python3
"""Synthetic Anthropic SSE peer for the opt-in pinned Claude compatibility test.

The unchanged Claude 2.1.133 process talks only to this loopback server.  The
server records each request, requires Fusion's exact four-read-tool catalog,
and emits one of five bounded response sequences: the complete 24-call budget,
text+tool or tool+text mixed messages, and thinking or opaque redacted-thinking
followed by final text.
"""

import http.server
import hashlib
import json
from pathlib import Path
import sys
import time


ROOT = Path(sys.argv[1])
MODE = sys.argv[2]
TOOLS = ["listDirectory", "readFile", "readFileRange", "searchFiles"]
ARGUMENTS = {
    "listDirectory": {"path": "."},
    "readFile": {"path": "sample.txt"},
    "readFileRange": {"path": "sample.txt", "startLine": 1, "maxLines": 1},
    "searchFiles": {"path": ".", "query": "needle"},
}
FIXTURE_TEXT = "needle in the pinned compatibility fixture\nsecond line\n"
MUTATIONS = ["createFile", "replaceFile", "editFile", "createDirectory", "movePath"]
LARGE_TEXT = "é🌱\x01\n" * 32768  # Exact 256 KiB native UTF-8 boundary.
REPLACEMENT = "replacement café 🌱\n"
EDITED = "edited café 🌱\n"
if MODE == "mutations":
    TOOLS += MUTATIONS
    ARGUMENTS.update({
        "createFile": {"path": "a.txt", "text": LARGE_TEXT},
        "replaceFile": {"path": "a.txt", "text": REPLACEMENT, "expectedHash": hashlib.sha256(LARGE_TEXT.encode()).hexdigest()},
        "editFile": {"path": "a.txt", "oldText": "replacement", "newText": "edited", "expectedHash": hashlib.sha256(REPLACEMENT.encode()).hexdigest()},
        "createDirectory": {"path": "folder"},
        "movePath": {"path": "a.txt", "destination": "folder/moved.txt"},
    })

requests = []


def event(kind, value):
    return f"event: {kind}\ndata: {json.dumps(value, separators=(',', ':'))}\n\n"


def message_start(number):
    return (
        "message_start",
        {
            "type": "message_start",
            "message": {
                "id": f"msg_compat_{number}",
                "type": "message",
                "role": "assistant",
                "content": [],
                "model": "claude-sonnet-4-6",
                "stop_reason": None,
                "stop_sequence": None,
                "usage": {"input_tokens": 1, "output_tokens": 0},
                # Real first-party responses carry metadata missing from the
                # original fixtures. Exercise its unchanged SDK mirror too.
                "context_management": None,
                "container": None,
                "stop_details": None,
                "diagnostics": {"cache_miss_reason": "synthetic-metadata"},
            },
        },
    )


def text_block_events(index, text):
    return [
        ("content_block_start", {"type": "content_block_start", "index": index,
          "content_block": {"type": "text", "text": ""}}),
        ("content_block_delta", {"type": "content_block_delta", "index": index,
          "delta": {"type": "text_delta", "text": text}}),
        ("content_block_stop", {"type": "content_block_stop", "index": index}),
    ]


def tool_events(number, mixed_text=None, text_first=True, override_tool=None):
    tool = override_tool or TOOLS[(number - 1) % len(TOOLS)]
    tool_id = f"toolu_compat_{number}"
    arguments = json.dumps(ARGUMENTS[tool], separators=(",", ":"))
    events = [message_start(number)]
    index = 0
    if mixed_text is not None and text_first:
        events.extend(text_block_events(0, mixed_text))
        index = 1
    events.extend(
        [
            ("content_block_start", {"type": "content_block_start", "index": index,
              "content_block": {"type": "tool_use", "id": tool_id,
                                "name": f"mcp__fusion__{tool}", "input": {},
                                "caller": {"type": "direct"}}}),
            ("content_block_delta", {"type": "content_block_delta", "index": index,
              "delta": {"type": "input_json_delta", "partial_json": arguments}}),
            ("content_block_stop", {"type": "content_block_stop", "index": index}),
        ]
    )
    if mixed_text is not None and not text_first:
        events.extend(text_block_events(index + 1, mixed_text))
    events.extend(
        [
            ("message_delta", {"type": "message_delta", "context_management": None,
              "delta": {"stop_reason": "tool_use", "stop_sequence": None,
                        "diagnostics": {}, "stop_details": None},
              "usage": {"output_tokens": 6}}),
            ("message_stop", {"type": "message_stop"}),
        ]
    )
    return events


def text_events(number, text, thinking=False, redacted=False):
    events = [message_start(number)]
    index = 0
    if redacted:
        events.extend(
            [
                ("content_block_start", {"type": "content_block_start", "index": 0,
                  "content_block": {"type": "redacted_thinking", "data": "fixture-redacted-data"}}),
                ("content_block_stop", {"type": "content_block_stop", "index": 0}),
            ]
        )
        index = 1
    elif thinking:
        events.extend(
            [
                ("content_block_start", {"type": "content_block_start", "index": 0,
                  "content_block": {"type": "thinking", "thinking": "", "signature": ""}}),
                ("content_block_delta", {"type": "content_block_delta", "index": 0,
                  "delta": {"type": "thinking_delta", "thinking": "Synthetic reasoning."}}),
                ("content_block_delta", {"type": "content_block_delta", "index": 0,
                  "delta": {"type": "signature_delta", "signature": "fixture-signature"}}),
                ("content_block_stop", {"type": "content_block_stop", "index": 0}),
            ]
        )
        index = 1
    events.extend(
        [
            ("content_block_start", {"type": "content_block_start", "index": index,
              "content_block": {"type": "text", "text": ""}}),
            ("content_block_delta", {"type": "content_block_delta", "index": index,
              "delta": {"type": "text_delta", "text": text}}),
            ("content_block_stop", {"type": "content_block_stop", "index": index}),
            ("message_delta", {"type": "message_delta", "context_management": None,
              "delta": {"stop_reason": "end_turn", "stop_sequence": None,
                        "diagnostics": {}, "stop_details": None},
              "usage": {"output_tokens": 6}}),
            ("message_stop", {"type": "message_stop"}),
        ]
    )
    return events


def tool_results(body):
    result = []
    for message in body.get("messages", []):
        content = message.get("content", [])
        if not isinstance(content, list):
            continue
        result.extend(
            block
            for block in content
            if isinstance(block, dict) and block.get("type") == "tool_result"
        )
    return result


def valid_mutation_result(result, number):
    try:
        if result.get("is_error") or result.get("isError") or not 1 <= number <= 5:
            return False
        blocks = result["content"]
        if len(blocks) != 1 or blocks[0].get("type") != "text":
            return False
        receipt = json.loads(blocks[0]["text"])
        tool = MUTATIONS[number - 1]
        if not isinstance(receipt.get("recoveryPath"), str):
            return False
        if tool == "createDirectory":
            return receipt.get("path") == "folder"
        text = [LARGE_TEXT, REPLACEMENT, EDITED, "", EDITED][number - 1]
        return (receipt.get("byteCount") == len(text.encode())
                and receipt.get("sha256") == hashlib.sha256(text.encode()).hexdigest())
    except (KeyError, IndexError, TypeError, ValueError):
        return False


def valid_tool_result_content(result, number):
    try:
        tool = TOOLS[(number - 1) % len(TOOLS)]
        blocks = result["content"]
        if not isinstance(blocks, list) or not all(
            block.get("type") == "text" and isinstance(block.get("text"), str)
            for block in blocks
        ):
            return False
        if tool == "readFile":
            metadata = json.loads(blocks[0]["text"])
            return len(blocks) == 2 and metadata == {
                "path": "sample.txt",
                "byteCount": len(FIXTURE_TEXT.encode()),
                "sha256": hashlib.sha256(FIXTURE_TEXT.encode()).hexdigest(),
            } and blocks[1]["text"] == FIXTURE_TEXT
        if len(blocks) != 1:
            return False
        value = json.loads(blocks[0]["text"])
        if tool == "listDirectory":
            return value.get("path") == "." and value.get("totalEntries") == 1 and [
                entry.get("path") for entry in value.get("entries", [])
            ] == ["sample.txt"]
        if tool == "readFileRange":
            return value.get("path") == "sample.txt" and value.get("text") == FIXTURE_TEXT.splitlines(True)[0]
        return [entry.get("path") for entry in value.get("entries", [])] == ["sample.txt"]
    except (IndexError, KeyError, TypeError, ValueError, json.JSONDecodeError):
        return False


def valid_result_contents(body):
    results = [block for message in body.get("messages", [])
               if isinstance(message.get("content"), list)
               for block in message["content"]
               if isinstance(block, dict) and block.get("type") == "tool_result"]
    for index, result in enumerate(results):
        if result.get("is_error") or result.get("isError"):
            return False
        content = result.get("content", [])
        if not content or any(item.get("type") != "text" for item in content):
            return False
        try:
            metadata = json.loads(content[0]["text"])
            tool = TOOLS[index % 4]
            if tool in ("listDirectory", "searchFiles"):
                if [entry["path"] for entry in metadata["entries"]] != ["sample.txt"]:
                    return False
            elif tool == "readFile":
                if metadata["byteCount"] != 55 or content[1]["text"] != "needle in the pinned compatibility fixture\nsecond line\n":
                    return False
            elif tool == "readFileRange":
                if metadata["startLine"] != 1 or metadata["endLine"] != 1 or metadata["text"] != "needle in the pinned compatibility fixture\n":
                    return False
        except (KeyError, IndexError, TypeError, ValueError):
            return False
    return True


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_args):
        pass

    def do_POST(self):
        size = int(self.headers.get("Content-Length", "0"))
        if not 0 < size <= 16 * 1024 * 1024:
            self.send_error(413)
            return
        raw = self.rfile.read(size)
        body = json.loads(raw)
        record = {"path": self.path, "bytes": size, "file": f"http-{len(requests)}.json"}
        (ROOT / record["file"]).write_bytes(raw)
        requests.append(record)
        (ROOT / "requests.json").write_text(json.dumps(requests, separators=(",", ":")))

        if "count_tokens" in self.path:
            payload = b'{"input_tokens":1}'
            content_type = "application/json"
        else:
            actual = [item.get("name") for item in body.get("tools", [])]
            if sorted(actual) != sorted(f"mcp__fusion__{name}" for name in TOOLS):
                self.send_error(422, "unexpected tool catalog")
                return
            number = sum("count_tokens" not in item["path"] for item in requests)
            prior = tool_results(body)
            prior_results = [result.get("tool_use_id") for result in prior]
            if not all((valid_mutation_result(result, index) if MODE == "mutations" else valid_tool_result_content(result, 2 if MODE == "app-composition" else index)) for index, result in enumerate(prior, 1)):
                self.send_error(422, "altered tool result content")
                return
            if MODE == "mutations":
                if number > 6 or prior_results != [f"toolu_compat_{value}" for value in range(1, number)]:
                    self.send_error(422, "mutation continuation mismatch")
                    return
                events = tool_events(number, override_tool=MUTATIONS[number - 1]) if number <= 5 else text_events(number, "Five native mutations verified.")
            elif MODE == "app-composition":
                if not prior_results:
                    events = tool_events(number, override_tool="readFile")
                elif prior_results == [f"toolu_compat_{number - 1}"]:
                    events = text_events(number, "Read fixture content.")
                else:
                    self.send_error(422, "unexpected prior composition result")
                    return
                if number > 12:
                    self.send_error(500, "composition request budget")
                    return
            elif MODE == "full-budget":
                if prior_results != [f"toolu_compat_{value}" for value in range(1, number)] or not valid_result_contents(body):
                    self.send_error(422, "missing cumulative tool results")
                    return
                events = tool_events(number) if number <= 24 else text_events(number, "Twenty-four native reads completed.")
                if number > 25:
                    self.send_error(500)
                    return
            elif MODE in ("mixed", "tool-text"):
                if prior_results != (["toolu_compat_1"] if number == 2 else []):
                    self.send_error(422, "mixed tool result mismatch")
                    return
                if number == 1 and MODE == "mixed":
                    events = tool_events(number, "I will inspect the fixture. ")
                elif number == 1:
                    events = tool_events(number, "The fixture tool call is ready. ", text_first=False)
                else:
                    events = text_events(number, "Mixed block continuation completed.")
                if number > 2:
                    self.send_error(500)
                    return
            elif MODE == "thinking":
                events = text_events(number, "Thinking block completed.", thinking=True)
                if number > 1:
                    self.send_error(500)
                    return
            elif MODE == "redacted-thinking":
                events = text_events(number, "Redacted thinking block completed.", redacted=True)
                if number > 1:
                    self.send_error(500)
                    return
            else:
                self.send_error(500, "unknown mode")
                return
            payload = "".join(event(kind, value) for kind, value in events).encode()
            content_type = "text/event-stream"

        self.send_response(200)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)


server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
server.timeout = 0.1
# Existence is the parent's readiness signal; publish complete bytes atomically.
(ROOT / "port.pending").write_text(str(server.server_port))
(ROOT / "port.pending").replace(ROOT / "port")
deadline = time.monotonic() + 120
while time.monotonic() < deadline and not (ROOT / "stop-server").exists():
    server.handle_request()
server.server_close()
