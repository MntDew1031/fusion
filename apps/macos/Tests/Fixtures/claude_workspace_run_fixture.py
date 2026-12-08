#!/usr/bin/env python3
"""Deterministic local NDJSON peer for NativeClaudeWorkspaceRun tests."""

import json
import os
from pathlib import Path
import sys
import time
from copy import deepcopy

MODE = sys.argv[1]
ROOT = Path(sys.argv[2])
CAPTURE = ROOT / "stdin.jsonl"
SESSION = "11111111-1111-4111-8111-111111111111"
TOOLS = ["listDirectory", "readFile", "readFileRange", "searchFiles"]
if MODE == "mutation-success":
    TOOLS += ["createFile", "replaceFile", "editFile", "createDirectory", "movePath"]
if MODE == "browser-success":
    TOOLS += json.loads(sys.argv[3])
counter = 0


def uuid():
    global counter
    counter += 1
    return f"00000000-0000-4000-8000-{counter:012d}"


def send(value):
    os.write(1, json.dumps(value, ensure_ascii=False, separators=(",", ":")).encode() + b"\n")


def read_line():
    line = sys.stdin.buffer.readline()
    if not line:
        raise SystemExit(31)
    with CAPTURE.open("ab") as output:
        output.write(line)
        output.flush()
        os.fsync(output.fileno())
    return json.loads(line)


def control(request_id, message):
    send({"type": "control_request", "request_id": request_id,
          "request": {"subtype": "mcp_message", "server_name": "fusion", "message": message}})


def argv_value(flag, default):
    if flag in sys.argv:
        index = sys.argv.index(flag)
        if index + 1 < len(sys.argv):
            return sys.argv[index + 1]
    return default


def handshake():
    permission_mode = argv_value("--permission-mode", "dontAsk")
    send({"type": "control_response", "response": {"subtype": "success",
          "request_id": initialize_id, "response": {"commands": [], "agents": [],
          "output_style": "default", "available_output_styles": ["default"],
          "models": [{"value": "default", "displayName": "Default"}], "account": {}, "pid": os.getpid()}}})
    control("outer-init", {"method": "initialize", "params": {"protocolVersion": "2025-11-25",
            "capabilities": {}, "clientInfo": {"name": "claude-code", "title": "Claude Code",
            "version": "2.1.133", "description": "fixture", "websiteUrl": "https://claude.com/claude-code"}},
            "jsonrpc": "2.0", "id": 0})
    control("outer-initialized", {"method": "notifications/initialized", "jsonrpc": "2.0"})
    control("outer-list", {"method": "tools/list", "jsonrpc": "2.0", "id": 1})
    send({"type": "system", "subtype": "init", "cwd": str(ROOT), "session_id": SESSION,
          "tools": ["mcp__fusion__" + name for name in TOOLS],
          "mcp_servers": [{"name": "fusion", "status": "connected"}],
          "model": "claude-opus-4-7[1m]", "permissionMode": permission_mode, "slash_commands": [],
          "apiKeySource": "fixture", "claude_code_version": "2.1.133", "output_style": "default",
          "agents": [], "skills": [], "plugins": [], "analytics_disabled": True,
          "uuid": uuid(), "fast_mode_state": "off"})


def envelope(kind, **extra):
    value = {"type": kind, "session_id": SESSION, "parent_tool_use_id": None, "uuid": uuid()}
    value.update(extra)
    return value


def stream(event, start=False):
    value = envelope("stream_event", event=event)
    if start:
        value["ttft_ms"] = 1
    send(value)


def drain_setup():
    # User input plus initialize/initialized/list replies. The initial SDK
    # initialize request was consumed before the handshake.
    for _ in range(4):
        read_line()
    (ROOT / "setup-drained").write_text("ready")


def final_text(text):
    message_id = "message-final"
    stream({"type": "message_start", "message": {"id": message_id, "type": "message",
            "role": "assistant", "content": [], "model": "claude-sonnet-4-6",
            "stop_reason": None, "stop_sequence": None, "usage": {"input_tokens": 1, "output_tokens": 0}}}, True)
    stream({"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}})
    stream({"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": text}})
    send(envelope("assistant", message={"id": message_id, "type": "message", "role": "assistant",
         "content": [{"type": "text", "text": text}], "model": "claude-sonnet-4-6",
         "stop_reason": None, "stop_sequence": None, "usage": {"input_tokens": 1, "output_tokens": 0},
         "context_management": None}))
    stream({"type": "content_block_stop", "index": 0})
    stream({"type": "message_delta", "delta": {"stop_reason": "end_turn", "stop_sequence": None},
            "usage": {"output_tokens": 3}})
    stream({"type": "message_stop"})
    send({"type": "result", "subtype": "success", "is_error": False, "api_error_status": None,
          "duration_ms": 1, "duration_api_ms": 1, "num_turns": 1, "result": text,
          "stop_reason": "end_turn", "session_id": SESSION, "total_cost_usd": 0.0, "usage": {},
          "modelUsage": {"claude-opus-4-7[1m]": {}}, "permission_denials": [],
          "terminal_reason": "completed", "fast_mode_state": "off", "uuid": uuid()})


def one_read(name=None, arguments=None, step=0, finish=True):
    name = name or ("createFile" if MODE == "mutation-success" else "readFile")
    arguments = arguments if arguments is not None else ({"path": "created.txt", "text": "native Claude mutation 🌱\n"} if MODE == "mutation-success" else {"path": "sample.txt"})
    message_id = "message-tools" + (str(step) if step else "")
    tool_id = "tool-read" + (str(step) if step else "")
    stream({"type": "message_start", "message": {"id": message_id, "type": "message",
            "role": "assistant", "content": [], "model": "claude-sonnet-4-6",
            "stop_reason": None, "stop_sequence": None, "usage": {"input_tokens": 1, "output_tokens": 0}}}, True)
    stream({"type": "content_block_start", "index": 0, "content_block": {"type": "tool_use",
            "id": tool_id, "name": "mcp__fusion__" + name, "input": {}}})
    stream({"type": "content_block_delta", "index": 0,
            "delta": {"type": "input_json_delta", "partial_json": json.dumps(arguments)}})
    send(envelope("assistant", message={"id": message_id, "type": "message", "role": "assistant",
         "content": [{"type": "tool_use", "id": tool_id, "name": "mcp__fusion__" + name,
                      "input": arguments}], "model": "claude-sonnet-4-6",
         "stop_reason": None, "stop_sequence": None, "usage": {"input_tokens": 1, "output_tokens": 0},
         "context_management": None}))
    stream({"type": "content_block_stop", "index": 0})
    stream({"type": "message_delta", "delta": {"stop_reason": "tool_use", "stop_sequence": None},
            "usage": {"output_tokens": 3}})
    stream({"type": "message_stop"})
    control("outer-call" + (str(step) if step else ""), {"method": "tools/call", "params": {"name": name,
            "arguments": arguments,
            "_meta": {"claudecode/toolUseId": tool_id, "progressToken": 2 + step}},
            "jsonrpc": "2.0", "id": 2 + step})

    (ROOT / "callback-sent").write_text("ready")
    reply = read_line()
    mcp = reply["response"]["response"]["mcp_response"]
    result = mcp["result"]
    blocks = result["content"]
    send({"type": "user", "message": {"role": "user", "content": [{"tool_use_id": tool_id,
          "type": "tool_result", "content": blocks}]}, "parent_tool_use_id": None,
          "session_id": SESSION, "uuid": uuid(), "timestamp": "2026-09-06T00:00:00.000Z",
          "tool_use_result": blocks})
    if finish:
        final_text("Fresh native mutation completed." if MODE == "mutation-success" else "Fresh native read completed.")
    return result


def candidate_318_project_read(initialize_id):
    """Replay the checked-in 2.1.318 tool exchange against a real native host."""
    if MODE in ("candidate-318-exact", "candidate-318-thinking-after-tools") or MODE.startswith(("candidate-318-orphan-", "candidate-318-75j-", "candidate-318-75l-")):
        candidate_318_exact(initialize_id)
        return
    if MODE == "candidate-318-parallel-singletons":
        candidate_318_parallel_singletons(initialize_id)
        return
    transcript = Path(__file__).with_name("claude_2_1_318_synthetic_haiku_workspace.ndjson")
    frames = [json.loads(line) for line in transcript.read_text().splitlines()]
    frames[1]["response"]["request_id"] = initialize_id
    frames[4]["cwd"] = frames[4]["original_cwd"] = str(ROOT)

    for frame in frames[:5]:
        send(frame)
    drain_setup()
    send(frames[5])
    tools = (["listDirectory", "readFile"] if MODE == "candidate-318-list-then-read" else
             ["listDirectory"] if MODE == "candidate-318-list" else ["readFile"])
    for index, tool in enumerate(tools):
        turn = deepcopy(frames[6:16])
        arguments = {"path": "."} if tool == "listDirectory" else {"path": "synthetic.txt"}
        if index:
            old_tool, new_tool = "toolu_fixture_progress", "toolu_fixture_progress_2"
            for frame in turn:
                wire = json.dumps(frame).replace(old_tool, new_tool).replace("msg_fixture_1", "msg_fixture_3")
                frame.clear()
                frame.update(json.loads(wire))
                if "uuid" in frame:
                    frame["uuid"] = f"00000000-0000-4000-8000-{int(frame['uuid'][-12:]) + 20:012d}"
            turn[5]["request_id"] = "e1e2cf82-ed06-4e34-a67d-cd741261b6f7"
            turn[5]["request"]["message"]["id"] = 3
            turn[5]["request"]["message"]["params"]["_meta"]["progressToken"] = 3
        turn[2]["event"]["delta"]["partial_json"] = json.dumps(arguments, separators=(",", ":"))
        turn[1]["event"]["content_block"]["name"] = "mcp__fusion__" + tool
        turn[3]["message"]["content"][0]["name"] = "mcp__fusion__" + tool
        turn[3]["message"]["content"][0]["input"] = arguments
        turn[3]["tool_use_meta"][0]["tool_name"] = tool
        turn[3]["tool_use_meta"][0]["display_name"] = tool[0].upper() + tool[1:]
        turn[5]["request"]["message"]["params"]["name"] = tool
        turn[5]["request"]["message"]["params"]["arguments"] = arguments
        for frame in turn[:8]:
            send(frame)
        native_reply = read_line()
        result = native_reply["response"]["response"]["mcp_response"]["result"]
        assert result["isError"] is False, result
        blocks = result["content"]
        assert blocks and all(block["type"] == "text" for block in blocks)
        if tool == "readFile":
            assert any("Synthetic file content." in block["text"] for block in blocks), blocks
        else:
            assert any("synthetic.txt" in block["text"] for block in blocks), blocks
        turn[8]["message"]["content"][0]["content"] = blocks
        turn[8]["tool_use_result"] = blocks
        for frame in turn[8:]:
            send(frame)
    for frame in frames[16:]:
        send(frame)


def candidate_318_exact(initialize_id):
    """Replay the sanitized fake-only vendor capture, patching native echo bytes."""
    transcript = Path(__file__).with_name("claude_2_1_318_fake_haiku_list_read.ndjson")
    frames = [json.loads(line) for line in transcript.read_text().splitlines()]
    assert len(frames) == 34
    frames[1]["response"]["request_id"] = initialize_id
    frames[4]["cwd"] = frames[4]["original_cwd"] = str(ROOT)
    if MODE.startswith("candidate-318-75j-candidate_"):
        # Keep the synthetic Haiku conversation, using the exact fixed-profile
        # envelope outside the frame being tested.
        profile = MODE.split("-")[3]
        version = "2.1.301" if profile == "candidate_301" else "2.1.318"
        frames[0]["request"]["message"]["params"]["clientInfo"]["version"] = version
        frames[1]["response"]["response"]["claude_code_version"] = version
        if version == "2.1.318":
            frames[1]["response"]["pending_elicitation_requests"] = []
        frames[4]["claude_code_version"] = version
        for key in ("ultrathink_available", "ultrathink_typed_raises"):
            frames[4].pop(key)
        frames[-1].pop("model_usage_since_last_result")
    for frame in frames[:5]:
        send(frame)
    drain_setup()
    send(frames[5])
    for start, end in ((6, 16), (16, 26)):
        turn = frames[start:end]
        for offset, frame in enumerate(turn[:8]):
            send(frame)
            if MODE == "candidate-318-orphan-future_style" and start == 6 and offset == 1:
                overlap = deepcopy(turn[2])
                overlap["uuid"] = uuid()
                overlap["thinking_display"] = "future_style"
                overlap["event"]["delta"] = {"type": "thinking_delta", "thinking": "Not tool arguments."}
                send(overlap)
        native_reply = read_line()
        result = native_reply["response"]["response"]["mcp_response"]["result"]
        assert result["isError"] is False, result
        blocks = result["content"]
        tool = turn[5]["request"]["message"]["params"]["name"]
        assert blocks and all(block["type"] == "text" for block in blocks)
        assert any(("sample.txt" if tool == "listDirectory" else "replacement file") in block["text"]
                   for block in blocks), blocks
        turn[8]["message"]["content"][0]["content"] = blocks
        turn[8]["tool_use_result"] = blocks
        for frame in turn[8:]:
            send(frame)
    if MODE == "candidate-318-thinking-after-tools":
        # Reproduce the redacted diagnostic shape using only synthetic data.
        thinking = Path(__file__).with_name("claude_2_1_301_workspace_thinking.ndjson")
        prior = [json.loads(line) for line in thinking.read_text().splitlines()]
        session = frames[26]["session_id"]
        message = frames[26]["event"]["message"]["id"]
        for index in (27, 28, 30):
            frames[index]["event"]["index"] = 1
        frames[28]["thinking_display"] = "updates"
        for offset, index in enumerate((7, 9, 10, 11, 12)):
            frame = prior[index]
            frame["session_id"] = session
            if frame["type"] == "stream_event":
                frame["api_message_id"] = message
            else:
                frame["message"]["id"] = message
                frame["message"]["model"] = "claude-haiku-5-5"
                frame.pop("thinking_display")
            if index == 9:
                frame["thinking_display"] = "summary"
                frame["event"]["delta"]["estimated_tokens"] = 19
            frames.insert(27 + offset, frame)
        foreign = deepcopy(frames[28])
        foreign["uuid"] = uuid()
        foreign["api_message_id"] = "fixture_other_message"
        foreign["event"]["delta"]["thinking"] = "Unrelated reasoning."
        frames.insert(29, foreign)
    if MODE.startswith("candidate-318-orphan-"):
        label = MODE.removeprefix("candidate-318-orphan-")
        delta = deepcopy(frames[28])
        delta["uuid"] = uuid()
        delta["thinking_display"] = label
        delta["event"]["delta"] = {"type": "thinking_delta", "thinking": "Synthetic opaque reasoning.",
                                      "estimated_tokens": 19}
        signature = deepcopy(delta)
        signature["uuid"] = uuid()
        signature["event"]["delta"] = {"type": "signature_delta", "signature": "Synthetic signature."}
        overlapping = deepcopy(delta)
        overlapping["uuid"] = uuid()
        if label == "future_style":
            # Malformed optional telemetry is inert too.
            overlapping["event"]["delta"]["estimated_tokens"] = 19.5
            overlapping["thinking_display"] = None
        if label == "wrong_session":
            delta["session_id"] = uuid()
        if label == "replay":
            signature["uuid"] = delta["uuid"]
        # No thinking opener. One reasoning delta even overlaps the text block.
        frames[27:29] = [delta, signature, frames[27], overlapping, frames[28]]
    if MODE.startswith("candidate-318-75j-"):
        label = MODE.rsplit("-", 1)[-1]
        if label == "missing_text_id":
            frames[28].pop("api_message_id")
        else:
            corpus = Path(__file__).with_name("cli-corpus") / "claude" / "2.1.318" / "live-thinking.json"
            shape, = json.loads(corpus.read_text())["frames"]
            delta = {"type": shape["type"], "parent_tool_use_id": None,
                     "session_id": frames[26]["session_id"], "uuid": uuid(),
                     "thinking_display": label, "event": {"type": shape["event_type"], "index": 0,
                         "delta": {"type": shape["delta_type"], "thinking": "Synthetic reasoning."}}}
            assert sorted(delta) == shape["top_keys"]
            assert sorted(delta["event"]) == shape["event_keys"]
            assert sorted(delta["event"]["delta"]) == shape["delta_keys"]
            send(delta)
            signature = deepcopy(delta)
            signature["uuid"] = uuid()
            signature["event"]["delta"] = {"type": "signature_delta", "signature": "Synthetic signature."}
            send(signature)
    for frame in frames[26:]:
        send(frame)
    if MODE.startswith("candidate-318-75l-trailing-"):
        assert sys.stdin.read() == ""
    if MODE == "candidate-318-75l-trailing-info":
        send({"type": "future_notification", "session_id": frames[-1]["session_id"],
              "uuid": uuid(), "permission_report": {"future": True}})
    elif MODE == "candidate-318-75l-trailing-control":
        send({"type": "control_request", "request_id": "late-approval",
              "request": {"subtype": "can_use_tool", "tool_name": "unoffered_tool"}})


def candidate_318_parallel_singletons(initialize_id):
    """Two tool blocks in one message; each assistant mirror is one block."""
    transcript = Path(__file__).with_name("claude_2_1_318_fake_haiku_list_read.ndjson")
    frames = [json.loads(line) for line in transcript.read_text().splitlines()]
    frames[1]["response"]["request_id"] = initialize_id
    frames[4]["cwd"] = frames[4]["original_cwd"] = str(ROOT)
    for frame in frames[:5]:
        send(frame)
    drain_setup()
    send(frames[5])

    first = frames[6:16]
    second = frames[16:26]
    first_message_id = first[0]["event"]["message"]["id"]
    for frame in second:
        if frame.get("type") == "stream_event":
            frame["api_message_id"] = first_message_id
            if frame["event"].get("index") == 0:
                frame["event"]["index"] = 1
    second[3]["message"]["id"] = first_message_id
    # Complete both streamed blocks before either callback. This is still one
    # assistant message, so only one message_delta and message_stop follow.
    for frame in [first[0], first[1], first[2], first[3], first[4], second[1],
                  second[2], second[3], second[4], second[5], first[5], first[6], first[7]]:
        send(frame)
    for turn in (first, second):
        native_reply = read_line()
        result = native_reply["response"]["response"]["mcp_response"]["result"]
        assert result["isError"] is False, result
        blocks = result["content"]
        tool = turn[5]["request"]["message"]["params"]["name"]
        assert blocks and all(block["type"] == "text" for block in blocks)
        assert any(("sample.txt" if tool == "listDirectory" else "replacement file") in block["text"]
                   for block in blocks), blocks
        turn[8]["message"]["content"][0]["content"] = blocks
        turn[8]["tool_use_result"] = blocks
        send(turn[8])
        send(turn[9])
    for frame in frames[26:]:
        send(frame)


initialize_id = read_line()["request_id"]
if MODE.startswith("candidate-318-"):
    candidate_318_project_read(initialize_id)
    raise SystemExit(0)
handshake()

if MODE == "setup-block":
    (ROOT / "handshake-emitted").write_text("ready")
    partial = os.read(0, 1024)
    (ROOT / "setup-partial.bin").write_bytes(partial)
    (ROOT / "setup-read-started").write_text("ready")
    time.sleep(30)

drain_setup()

if MODE == "browser-success":
    first = one_read("browser_snapshot", {}, finish=False)
    snapshot = json.loads(first["content"][0]["text"])
    field = next(item for item in snapshot["controls"] if item["name"] == "Query")
    typed = one_read("browser_type", {"documentId": snapshot["documentId"], "ref": field["ref"], "text": "scripted replacement"}, step=1, finish=False)
    assert typed["isError"] is False
    receipt = json.loads(typed["content"][0]["text"])
    assert receipt["mode"] == "replace" and receipt["finalValueLength"] == 20
    final_text("Governed browser completed.")
elif MODE in ("pending-read", "read-success", "mutation-success"):
    one_read()
elif MODE == "post-terminal":
    final_text("Terminal before extra output.")
    send({"type": "system", "subtype": "status", "status": "requesting", "uuid": uuid(),
          "session_id": SESSION})
elif MODE == "eof-hold":
    final_text("Wait for the real leader exit.")
    os.close(1)
    (ROOT / "stdout-closed").write_text("ready")
    deadline = time.monotonic() + 10
    while not (ROOT / "release-exit").exists() and time.monotonic() < deadline:
        time.sleep(0.005)
    raise SystemExit(0 if (ROOT / "release-exit").exists() else 32)
else:
    final_text("Fixture completed.")
